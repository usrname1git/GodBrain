# Break-glass Tailscale revival helper (safe to run over WireGuard SSH :2222 or VPS TCP fallback :22222).
# Clears the Desk manual-stop hold file, ensures the Tailscale service is running, and reconnects
# the existing node unattended without logout, --reset, or modifying node preferences.
[CmdletBinding()]
param(
    [string]$RepoRoot = ""
)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

$pauseFile = Join-Path $RepoRoot "logs\tailscale-pause.txt"
if (Test-Path -LiteralPath $pauseFile) {
    Remove-Item -LiteralPath $pauseFile -Force
    Write-Host "Cleared manual hold: $pauseFile"
}

$svc = Get-Service -Name "Tailscale" -ErrorAction Stop
if ($svc.Status -ne "Running") {
    Start-Service -Name "Tailscale"
    $svc.WaitForStatus("Running", [TimeSpan]::FromSeconds(15))
    Write-Host "Started Tailscale Windows service."
}

$tsExe = "C:\Program Files\Tailscale\tailscale.exe"
if (-not (Test-Path -LiteralPath $tsExe)) {
    $cmd = Get-Command tailscale.exe -ErrorAction Stop
    $tsExe = $cmd.Source
}

& $tsExe set --unattended
if ($LASTEXITCODE -ne 0) { throw "tailscale set --unattended failed (exit $LASTEXITCODE)" }

& $tsExe up
if ($LASTEXITCODE -ne 0) { throw "tailscale up failed (exit $LASTEXITCODE)" }

$ip4 = (& $tsExe ip -4 2>$null | Select-Object -First 1)
Write-Host ("Tailscale revived: " + $(if ($ip4) { $ip4.Trim() } else { "connected (check status)" }))
& $tsExe status
