# Auto-reconnecting Ed25519 SSH reverse tunnel for GodBrain Guest Proxy (127.0.0.1:8890).
# Reads local VPS config from logs\guest-relay.json (gitignored) so host IPs stay out of git.
[CmdletBinding()]
param(
    [string]$ConfigPath = "",
    [switch]$Background,
    [switch]$Stop
)
$ErrorActionPreference = "Stop"
$Repo = Split-Path -Parent $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $Repo "logs\guest-relay.json" }
$pidFile = Join-Path $Repo "logs\guest-relay-tunnel.pid"
$logFile = Join-Path $Repo "logs\guest-relay-tunnel.log"

if ($Stop) {
    if (Test-Path -LiteralPath $pidFile) {
        $savedPid = (Get-Content -LiteralPath $pidFile -Raw).Trim()
        if ($savedPid -match '^\d+$') {
            $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$savedPid" -ErrorAction SilentlyContinue)
            foreach ($c in $children) { Stop-Process -Id ([int]$c.ProcessId) -Force -ErrorAction SilentlyContinue }
            Stop-Process -Id ([int]$savedPid) -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped guest relay tunnel (PID $savedPid)."
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host "Guest relay tunnel is not running."
    }
    return
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Missing $ConfigPath (create JSON with host, user, key_path, remote_port, local_port, public_url)."
}
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$hostIp = [string]$cfg.host
$user = if ($cfg.user) { [string]$cfg.user } else { "root" }
$keyPath = [Environment]::ExpandEnvironmentVariables([string]$cfg.key_path)
$remotePort = if ($cfg.remote_port) { [int]$cfg.remote_port } else { 8890 }
$localPort = if ($cfg.local_port) { [int]$cfg.local_port } else { 8890 }
$ssh = "C:\Program Files\OpenSSH\ssh.exe"
if (-not (Test-Path -LiteralPath $ssh)) { $ssh = (Get-Command ssh -ErrorAction Stop).Source }
if (-not (Test-Path -LiteralPath $keyPath)) { throw "SSH key not found: $keyPath" }

if ($Background) {
    $pwsh = if (Test-Path "C:\pwsh\pwsh.exe") { "C:\pwsh\pwsh.exe" } else { (Get-Command pwsh).Source }
    $p = Start-Process -FilePath $pwsh -ArgumentList @("-NoProfile", "-File", $PSCommandPath, "-ConfigPath", $ConfigPath) -WindowStyle Hidden -PassThru
    Write-Host "Guest relay tunnel supervisor started in background (PID $($p.Id))."
    return
}

Set-Content -LiteralPath $pidFile -Value "$PID" -Encoding ASCII
$forward = "127.0.0.1:${remotePort}:127.0.0.1:${localPort}"
try {
    while ($true) {
        $ts = (Get-Date).ToString("s")
        Add-Content -LiteralPath $logFile -Value "[$ts] connecting $user@$hostIp ($forward)"
        & $ssh -N -i $keyPath `
            -o BatchMode=yes `
            -o StrictHostKeyChecking=accept-new `
            -o ServerAliveInterval=15 `
            -o ServerAliveCountMax=3 `
            -o ExitOnForwardFailure=yes `
            -R $forward `
            "$user@$hostIp" 2>> $logFile
        $ts2 = (Get-Date).ToString("s")
        Add-Content -LiteralPath $logFile -Value "[$ts2] tunnel exited ($LASTEXITCODE); reconnecting in 3s"
        Start-Sleep -Seconds 3
    }
} finally {
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}
