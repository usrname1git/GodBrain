# Mount iCloud Drive root as I: (CS Edits, CS2, CSGO, CSGO Highlights, CS2 Highlights).
# Quiet: no extra console flash. Does not steal CS2 if already running — mount stays.
# If trust token expired: rclone config reconnect iCloud:
[CmdletBinding()]
param(
    [string]$Remote = "iCloud:",
    [string]$Drive = "I:"
)
$ErrorActionPreference = "Stop"

function Test-LoopbackPort([int]$Port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ok = $client.ConnectAsync("127.0.0.1", $Port).Wait(200)
        $client.Close()
        return [bool]$ok
    } catch { return $false }
}

# Test-Path I: is a false positive: WinFsp/rclone can leave a DOS letter or
# disconnected \\server\iCloud mapping that Explorer cannot open.
function Test-ICloudWinFspShare {
    $out = cmd /c "net use"
    return [bool]($out -match '\\server\\iCloud')
}

function Test-ICloudMountHealthy {
    param(
        [Parameter(Mandatory)][string]$Drive,
        [int]$TimeoutMs = 2500
    )
    $root = $Drive.TrimEnd('\') + '\'
    $ps = [PowerShell]::Create()
    try {
        [void]$ps.AddScript({
            param($p)
            $info = [System.IO.DriveInfo]::new($p.TrimEnd('\'))
            if (-not $info.IsReady) { return $false }
            [System.IO.Directory]::Exists($p) -and
                $null -ne [System.IO.Directory]::GetFileSystemEntries($p)
        }).AddArgument($root)
        $async = $ps.BeginInvoke()
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $ps.Stop()
            return $false
        }
        try {
            $result = $ps.EndInvoke($async)
            return [bool]($result | Select-Object -First 1)
        } catch {
            return $false
        }
    } finally {
        $ps.Dispose()
    }
}

function Test-ICloudGhostPresent {
    param([Parameter(Mandatory)][string]$Drive)
    if (Get-Process rclone -ErrorAction SilentlyContinue) { return $true }
    if (Test-ICloudWinFspShare) { return $true }
    return $false
}

function Clear-ICloudGhostMount {
    param([Parameter(Mandatory)][string]$Drive)
    $prevNative = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        $rcloneCmd = Get-Command rclone -ErrorAction SilentlyContinue
        if ($rcloneCmd) {
            # RC is opt-in (--rc); a ghost rclone has nothing on :5572.
            if (Test-LoopbackPort 5572) {
                & $rcloneCmd.Source rc vfs/forget *>$null
            }
            & $rcloneCmd.Source unmount $Drive *>$null
        }
        $fsptool = Join-Path ${env:ProgramFiles} "WinFsp\bin\fsptool-x64.exe"
        if (Test-Path -LiteralPath $fsptool) {
            & $fsptool umount $Drive 2>$null
        }
        cmd /c "net use $Drive /delete /y" 2>$null | Out-Null
        cmd /c "net use \\server\iCloud /delete /y" 2>$null | Out-Null
        if (Test-ICloudGhostPresent -Drive $Drive) {
            Get-Process rclone -ErrorAction SilentlyContinue |
                Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 400
        }
    } finally {
        $PSNativeCommandUseErrorActionPreference = $prevNative
    }
}

$rclone = (Get-Command rclone -ErrorAction Stop).Source
if (Test-ICloudMountHealthy -Drive $Drive) {
    Write-Output "already mounted $Drive"
    exit 0
}
if (Test-ICloudGhostPresent -Drive $Drive) {
    Write-Output "stale $Drive (letter/share/rclone alive, Explorer cannot use it); clearing ghost"
    Clear-ICloudGhostMount -Drive $Drive
}

$probe = & $rclone lsd $Remote --max-depth 1 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Output $probe
    throw "iCloud remote not ready. Run: rclone config reconnect iCloud:"
}

$cache = Join-Path $env:LOCALAPPDATA "rclone\vfs\iCloud"
New-Item -ItemType Directory -Path $cache -Force | Out-Null

# full cache: 400-800MB 60fps clips need random access. 64G working set, not the whole TB.
$args = @(
    "mount", $Remote, $Drive,
    "--vfs-cache-mode", "full",
    "--vfs-cache-max-size", "64G",
    "--vfs-cache-max-age", "168h",
    "--vfs-read-ahead", "128M",
    "--dir-cache-time", "10m",
    "--poll-interval", "1m",
    "--skip-links",
    "--attr-timeout", "10s",
    "--volname", "iCloud",
    "--network-mode",
    "--cache-dir", $cache
)

Write-Output "Mounting $Remote -> $Drive (CS folders live at the drive root)"
& $rclone @args
