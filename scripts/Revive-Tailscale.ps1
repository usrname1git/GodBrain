# Break-glass Tailscale revival helper (safe to run over WireGuard SSH :2222 or VPS TCP fallback :22222).
# Clears the Desk manual-stop hold file, ensures the Tailscale service is running, and reconnects
# the existing node unattended without logout, --reset, or modifying node preferences.
[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [ValidateRange(5, 60)][int]$TimeoutSeconds = 15
)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}

function Invoke-BoundedTailscale {
    param([string]$ExePath, [string[]]$Arguments, [int]$TimeoutSec)
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $ExePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add($arg) }
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill($true) } catch {}
            throw "tailscale $($Arguments -join ' ') timed out after ${TimeoutSec}s."
        }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdout
            StdErr   = $stderr
        }
    } finally {
        $proc.Dispose()
    }
}

$tsExe = "C:\Program Files\Tailscale\tailscale.exe"
if (-not (Test-Path -LiteralPath $tsExe)) {
    $cmd = Get-Command tailscale.exe -ErrorAction Stop
    $tsExe = $cmd.Source
}

$svc = Get-Service -Name "Tailscale" -ErrorAction Stop
if ($svc.Status -ne "Running") {
    Start-Service -Name "Tailscale"
    $svc.WaitForStatus("Running", [TimeSpan]::FromSeconds($TimeoutSeconds))
    Write-Host "Started Tailscale Windows service."
}

$pauseFile = Join-Path $RepoRoot "logs\tailscale-pause.txt"
if (Test-Path -LiteralPath $pauseFile) {
    Remove-Item -LiteralPath $pauseFile -Force
    Write-Host "Cleared manual hold: $pauseFile"
}

$setRes = Invoke-BoundedTailscale -ExePath $tsExe -Arguments @("set", "--unattended") -TimeoutSec $TimeoutSeconds
if ($setRes.ExitCode -ne 0) {
    throw "tailscale set --unattended failed (exit $($setRes.ExitCode)): $($setRes.StdErr.Trim())"
}

$upRes = Invoke-BoundedTailscale -ExePath $tsExe -Arguments @("up") -TimeoutSec $TimeoutSeconds
if ($upRes.ExitCode -ne 0) {
    throw "tailscale up failed (exit $($upRes.ExitCode)): $($upRes.StdErr.Trim())"
}

$ipRes = Invoke-BoundedTailscale -ExePath $tsExe -Arguments @("ip", "-4") -TimeoutSec $TimeoutSeconds
$ip4 = ($ipRes.StdOut -split "`r?`n" | Where-Object { $_ -match '^100\.\d+\.\d+\.\d+$' } | Select-Object -First 1)
if ([string]::IsNullOrWhiteSpace($ip4)) {
    throw "Tailscale reconnect completed without a 100.x tailnet IPv4 address (check login/control plane)."
}

Write-Host "Tailscale revived: $($ip4.Trim())"
$statusRes = Invoke-BoundedTailscale -ExePath $tsExe -Arguments @("status") -TimeoutSec $TimeoutSeconds
if (-not [string]::IsNullOrWhiteSpace($statusRes.StdOut)) {
    Write-Host $statusRes.StdOut.TrimEnd()
}
