<#
.SYNOPSIS
    Native 48 kHz Windows WASAPI voice recorder via desk-voice.exe.

.DESCRIPTION
    Records your default microphone cleanly at 48 kHz (zero third-party apps, zero VRAM)
    until you press Enter (or hit -MaxSeconds). Ideal for rehearsing pitches and
    recording a 10-15s native Swedish voice-clone reference clip for ZONOS3-Mini.

.EXAMPLE
    rec
    rec pitch -Play
    rec myvoice -MaxSeconds 20 -Play
    rec -Devices
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Name = 'clip',
    [ValidateRange(1, 600)][int]$MaxSeconds = 300,
    [ValidateSet(16000, 24000, 44100, 48000)][int]$Rate = 48000,
    [string]$Device = 'default',
    [string]$OutDir = 'C:\nvme\stt\recordings',
    [string]$OutFile = '',
    [switch]$Play,
    [switch]$Devices
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$deskVoice = Join-Path $repoRoot 'godbrain_core\cpp_tools\desk-voice.exe'
if (-not (Test-Path -LiteralPath $deskVoice -PathType Leaf)) {
    throw "desk-voice.exe not found at $deskVoice. Run scripts\Build-DeskVoice.ps1 first."
}

if ($Devices) {
    $raw = & $deskVoice devices
    if ($LASTEXITCODE -ne 0) { throw "desk-voice devices failed: $raw" }
    $info = $raw | ConvertFrom-Json
    $info.devices | Select-Object @{N='Default';E={if ($_.is_default) {'*'} else {''}}}, name, muted, id | Format-Table -AutoSize
    return
}

if ([string]::IsNullOrWhiteSpace($OutFile)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $safeName = [regex]::Replace($Name.Trim(), '[^A-Za-z0-9._-]+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($safeName)) { $safeName = 'clip' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutFile = Join-Path $OutDir "$safeName-$stamp.wav"
} else {
    $OutFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
    $parent = Split-Path -Parent $OutFile
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
}

$stopFile = Join-Path ([IO.Path]::GetTempPath()) ("godbrain-rec-stop-" + [guid]::NewGuid().ToString('N') + '.flag')
$argsList = @(
    'record',
    '--out', $OutFile,
    '--device', $Device,
    '--max-sec', "$MaxSeconds",
    '--silence-ms', '0',
    '--start-timeout-ms', '0',
    '--rate', "$Rate",
    '--stop-file', $stopFile
)

$psi = [System.Diagnostics.ProcessStartInfo]::new($deskVoice)
foreach ($a in $argsList) { [void]$psi.ArgumentList.Add($a) }
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true

Write-Host ("[REC] Recording ({0} Hz, max {1}s) -> {2}" -f $Rate, $MaxSeconds, $OutFile) -ForegroundColor Red
Write-Host "[REC] Speak now... Press ENTER to stop." -ForegroundColor Yellow

$proc = [System.Diagnostics.Process]::Start($psi)
try {
    [void][Console]::ReadLine()
    Set-Content -LiteralPath $stopFile -Value 'stop' -Encoding ascii
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        throw "Recording failed (exit $($proc.ExitCode)): $stderr $stdout"
    }
    $receipt = $stdout | ConvertFrom-Json
    $sec = [math]::Round(([double]$receipt.duration_ms) / 1000.0, 2)
    Write-Host ("[REC] Saved {0}s ({1} Hz, peak_rms={2:F3}, device='{3}')" -f $sec, $receipt.sample_rate, $receipt.peak_rms, $receipt.device_name) -ForegroundColor Green
    if ($receipt.muted) {
        Write-Warning "Your microphone appears to be MUTED in Windows!"
    } elseif ([double]$receipt.peak_rms -lt 0.005) {
        Write-Warning "Very low mic level detected (peak_rms=$($receipt.peak_rms)). Check input volume/mic selection."
    }
    Write-Output $receipt.path

    if ($Play -and (Test-Path -LiteralPath $receipt.path -PathType Leaf)) {
        Write-Host "[REC] Playing back recording..." -ForegroundColor Cyan
        & $deskVoice play --in $receipt.path | Out-Null
    }
} finally {
    if (-not $proc.HasExited) {
        try { Set-Content -LiteralPath $stopFile -Value 'stop' -Encoding ascii -ErrorAction SilentlyContinue } catch {}
        if (-not $proc.WaitForExit(1500)) { try { $proc.Kill() } catch {} }
    }
    $proc.Dispose()
    Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue
}
