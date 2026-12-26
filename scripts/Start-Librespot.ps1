# Native Rust Spotify Connect receiver (zero Electron/CEF, 320 kbps Ogg Vorbis).
# Appears as "GodBrain" in your iPhone Spotify app -> Devices menu.
# Isolates audio inside librespot.exe for glitch-free per-process WASAPI capture.
[CmdletBinding()]
param(
    [string]$Name = "GodBrain",
    [ValidateSet("96", "160", "320")][string]$Bitrate = "320",
    [ValidateSet("wasapi", "rodio")][string]$Backend = "wasapi",
    [string]$CacheDir = "C:\nvme\librespot-cache",
    [string]$ExePath = "C:\Tools\librespot\bin\librespot.exe",
    [int]$InitialVolume = 100,
    [int]$ZeroconfPort = 57621,
    [switch]$DisableGapless,
    [switch]$OAuth,
    [switch]$Background,
    [switch]$Restart,
    [switch]$Stop
)
$ErrorActionPreference = "Stop"
if (-not (Test-Path -LiteralPath $ExePath)) {
    throw "librespot.exe not found at $ExePath"
}

$existing = @(Get-CimInstance Win32_Process -Filter "Name='librespot.exe'" -ErrorAction SilentlyContinue |
    Where-Object { -not $_.ExecutablePath -or $_.ExecutablePath -ieq $ExePath })

if ($Stop) {
    if ($existing.Count -eq 0) {
        Write-Host "librespot is not running."
        return
    }
    $failed = @()
    foreach ($p in $existing) {
        $targetPid = [int]$p.ProcessId
        try {
            Stop-Process -Id $targetPid -Force -ErrorAction Stop
            Write-Host "Stopped librespot (PID $targetPid)."
        } catch {
            $failed += "PID $targetPid ($($_.Exception.Message))"
        }
    }
    if ($failed.Count -gt 0) {
        throw ("Failed to stop librespot: " + ($failed -join "; ") + ". If it was launched from an elevated shell, run 'spotify -Stop' from an elevated terminal, then start it from Command Center.")
    }
    return
}

if ($existing.Count -gt 0) {
    if (-not $Restart -and -not $OAuth) {
        $pids = ($existing | ForEach-Object { $_.ProcessId }) -join ", "
        Write-Host "Spotify Connect speaker '$Name' is ALREADY running (PID $pids, port $ZeroconfPort)."
        Write-Host "Open Spotify on your iPhone -> Devices -> select '$Name'."
        Write-Host "Tips: 'spotify -Restart' to relaunch, 'spotify -OAuth' for cloud login, 'spotify -Stop' to stop."
        return
    }
    foreach ($p in $existing) {
        Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction Stop
    }
    Start-Sleep -Milliseconds 300
}
[void][IO.Directory]::CreateDirectory($CacheDir)
$py = (Get-Command python -ErrorAction SilentlyContinue).Source
$eventScript = Join-Path $PSScriptRoot "librespot_event.py"
$repoRoot = Split-Path -Parent $PSScriptRoot
$wasapiSinkExe = Join-Path $repoRoot "godbrain_core\cpp_tools\wasapi-sink.exe"
$useWasapiSink = ($Backend -eq "wasapi") -and (Test-Path -LiteralPath $wasapiSinkExe)

$args = @(
    "--name", $Name,
    "--device-type", "computer",
    "--bitrate", $Bitrate
)
if ($useWasapiSink) {
    $shellSink = "'" + ($wasapiSinkExe -replace "'", "'\''") + "' --format f32 --rate 44100 --channels 2"
    $args += @("--backend", "subprocess", "--format", "F32", "--device", $shellSink)
} else {
    $args += @("--backend", "rodio")
}
$args += @(
    "--cache", $CacheDir,
    "--cache-size-limit", "2G",
    "--zeroconf-backend", "libmdns",
    "--zeroconf-port", "$ZeroconfPort",
    "--autoplay", "off",
    "--enable-volume-normalisation",
    "--initial-volume", "$InitialVolume"
)
if ($DisableGapless) { $args += "--disable-gapless" }
if ($OAuth) { $args += "--enable-oauth" }
$eventCmd = Join-Path (Split-Path -Parent $ExePath) "librespot-event.cmd"
if (Test-Path -LiteralPath $eventCmd) {
    $args += @("--onevent", $eventCmd)
}

function Format-WinArg([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -match '[\s"]') {
        $escaped = ($v -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
        return "`"$escaped`""
    }
    return $v
}

if ($Background) {
    $log = Join-Path $CacheDir "librespot.log"
    $err = Join-Path $CacheDir "librespot.err.log"
    $quotedArgs = ($args | ForEach-Object { Format-WinArg ([string]$_) }) -join ' '
    $p = Start-Process -FilePath $ExePath -ArgumentList $quotedArgs -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden -PassThru
    Write-Host "librespot started in background: PID=$($p.Id) name='$Name' bitrate=${Bitrate}kbps log=$log"
} else {
    Write-Host "Starting Spotify Connect speaker '$Name' (${Bitrate}kbps, native Rust WASAPI)..."
    Write-Host "Open Spotify on your iPhone -> Devices -> select '$Name'."
    & $ExePath @args
}
