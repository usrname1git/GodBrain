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

function Format-WinArg([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -match '[\s"]') {
        $escaped = ($v -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
        return "`"$escaped`""
    }
    return $v
}

function Get-RunningTunnelSupervisor([string]$PidFilePath) {
    if (-not (Test-Path -LiteralPath $PidFilePath)) { return $null }
    $saved = (Get-Content -LiteralPath $PidFilePath -Raw -ErrorAction SilentlyContinue)
    if (-not $saved -or $saved.Trim() -notmatch '^\d+$') { return $null }
    $targetPid = [int]$saved.Trim()
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$targetPid" -ErrorAction SilentlyContinue
    if ($proc -and $proc.CommandLine -and $proc.CommandLine -match 'Start-GuestRelayTunnel\.ps1') {
        return $proc
    }
    return $null
}

if ($Stop) {
    $sup = Get-RunningTunnelSupervisor $pidFile
    if ($sup) {
        $supPid = [int]$sup.ProcessId
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$supPid" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq 'ssh.exe' })
        # Stop supervisor FIRST so it cannot respawn ssh.exe before children are reaped
        Stop-Process -Id $supPid -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 150
        $extraChildren = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$supPid" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq 'ssh.exe' })
        $allChildPids = @($children + $extraChildren | ForEach-Object { [int]$_.ProcessId } | Sort-Object -Unique)
        foreach ($cpid in $allChildPids) { Stop-Process -Id $cpid -Force -ErrorAction SilentlyContinue }
        Write-Host "Stopped guest relay tunnel (PID $supPid)."
    } else {
        Write-Host "Guest relay tunnel is not running."
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    return
}

$already = Get-RunningTunnelSupervisor $pidFile
if ($already) {
    Write-Host "Guest relay tunnel is already running (PID $($already.ProcessId)). Use -Stop first to restart."
    return
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Missing $ConfigPath (create JSON with host, user, key_path, remote_port, local_port, public_url)."
}
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$hostIp = [string]$cfg.host
if ([string]::IsNullOrWhiteSpace($hostIp)) { throw "Missing 'host' in $ConfigPath." }
$user = if ($cfg.user) { [string]$cfg.user } else { "root" }
$keyPath = [Environment]::ExpandEnvironmentVariables([string]$cfg.key_path)
$remotePort = if ($null -ne $cfg.remote_port) { [int]$cfg.remote_port } else { 8890 }
$localPort = if ($null -ne $cfg.local_port) { [int]$cfg.local_port } else { 8890 }
if ($remotePort -lt 1 -or $remotePort -gt 65535 -or $localPort -lt 1 -or $localPort -gt 65535) {
    throw "Invalid remote_port ($remotePort) or local_port ($localPort); expected 1..65535."
}
$sshReversePort = if ($cfg.PSObject.Properties['ssh_reverse_port'] -and $null -ne $cfg.ssh_reverse_port) { [int]$cfg.ssh_reverse_port } else { 0 }
$sshLocalPort = if ($cfg.PSObject.Properties['ssh_local_port'] -and $null -ne $cfg.ssh_local_port) { [int]$cfg.ssh_local_port } else { 2222 }
if ($sshReversePort -lt 0 -or $sshReversePort -gt 65535) {
    throw "Invalid ssh_reverse_port ($sshReversePort); expected 0 (disabled) or 1..65535."
}
if ($sshReversePort -gt 0) {
    if ($sshLocalPort -lt 1 -or $sshLocalPort -gt 65535) {
        throw "Invalid ssh_local_port ($sshLocalPort); expected 1..65535."
    }
    if ($sshReversePort -eq $remotePort) {
        throw "ssh_reverse_port ($sshReversePort) cannot equal remote_port ($remotePort)."
    }
}
$ssh = "C:\Program Files\OpenSSH\ssh.exe"
if (-not (Test-Path -LiteralPath $ssh)) { $ssh = (Get-Command ssh -ErrorAction Stop).Source }
if (-not (Test-Path -LiteralPath $keyPath)) { throw "SSH key not found: $keyPath" }

if ($Background) {
    $pwsh = if (Test-Path "C:\pwsh\pwsh.exe") { "C:\pwsh\pwsh.exe" } else { (Get-Command pwsh).Source }
    $argStr = (@("-NoProfile", "-File", $PSCommandPath, "-ConfigPath", $ConfigPath) | ForEach-Object { Format-WinArg $_ }) -join ' '
    $p = Start-Process -FilePath $pwsh -ArgumentList $argStr -WindowStyle Hidden -PassThru
    Write-Host "Guest relay tunnel supervisor started in background (PID $($p.Id))."
    return
}

Set-Content -LiteralPath $pidFile -Value "$PID" -Encoding ASCII
$forwardArgs = @("-R", "127.0.0.1:${remotePort}:127.0.0.1:${localPort}")
$forwardLabel = "127.0.0.1:${remotePort}:127.0.0.1:${localPort}"
if ($sshReversePort -gt 0) {
    $sshForward = "127.0.0.1:${sshReversePort}:127.0.0.1:${sshLocalPort}"
    $forwardArgs += @("-R", $sshForward)
    $forwardLabel += ", $sshForward"
}
try {
    while ($true) {
        $ts = (Get-Date).ToString("s")
        Add-Content -LiteralPath $logFile -Value "[$ts] connecting $user@$hostIp ($forwardLabel)"
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $ssh -N -i $keyPath `
                -o BatchMode=yes `
                -o StrictHostKeyChecking=accept-new `
                -o ServerAliveInterval=15 `
                -o ServerAliveCountMax=3 `
                -o ExitOnForwardFailure=yes `
                @forwardArgs `
                -- "$user@$hostIp" 2>> $logFile
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }
        $ts2 = (Get-Date).ToString("s")
        Add-Content -LiteralPath $logFile -Value "[$ts2] tunnel exited ($exitCode); reconnecting in 3s"
        Start-Sleep -Seconds 3
    }
} finally {
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
}
