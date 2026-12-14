# Unmount I: iCloud. Does not touch Tailscale, RustDesk, Qwen, or gym.
[CmdletBinding()]
param([string]$Drive = "I:")
$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false

# Test-Path I: is not enough: a dead WinFsp letter / \\server\iCloud mapping
# still needs cleanup even when Explorer shows "I:\ is unavailable".
$hadRclone = [bool](Get-Process rclone -ErrorAction SilentlyContinue)
$hadShare = [bool]((cmd /c "net use") -match '\\server\\iCloud')
if (-not $hadRclone -and -not $hadShare) {
    Write-Output "not mounted $Drive"
    exit 0
}

function Test-LoopbackPort([int]$Port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ok = $client.ConnectAsync("127.0.0.1", $Port).Wait(200)
        $client.Close()
        return [bool]$ok
    } catch { return $false }
}

if (Test-LoopbackPort 5572) {
    rclone rc vfs/forget *>$null
}
& rclone unmount $Drive *>$null
$exe = "${env:ProgramFiles}\WinFsp\bin\fsptool-x64.exe"
if (Test-Path -LiteralPath $exe) { & $exe umount $Drive 2>$null }
cmd /c "net use $Drive /delete /y" 2>$null | Out-Null
cmd /c "net use \\server\iCloud /delete /y" 2>$null | Out-Null
$stillShare = [bool]((cmd /c "net use") -match '\\server\\iCloud')
if ($stillShare -or (Get-Process rclone -ErrorAction SilentlyContinue)) {
    Get-Process rclone -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
}
Write-Output "unmounted $Drive"
