[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path $PSScriptRoot -Parent),
    [string]$OutZip = "",
    [switch]$IncludeEs,
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

if (-not $OutZip) {
    $OutZip = Join-Path $RepoRoot "build\dist\DeskPalette-win64.zip"
}

if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot "Build-DeskMonitor.ps1") -RepoRoot $RepoRoot
    & (Join-Path $PSScriptRoot "Build-DisplayProfiles.ps1") -RepoRoot $RepoRoot
    & (Join-Path $PSScriptRoot "Build-DeskPalette.ps1") -RepoRoot $RepoRoot
}

$toolsDir = Join-Path $RepoRoot "godbrain_core\cpp_tools"
$required = @(
    (Join-Path $toolsDir "desk-palette.exe"),
    (Join-Path $toolsDir "desk-monitor.exe"),
    (Join-Path $toolsDir "display-profiles.exe")
)
foreach ($f in $required) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Missing required binary: $f" }
}

$stage = Join-Path ([IO.Path]::GetTempPath()) ("DeskPalette-stage-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $stage -Force | Out-Null

try {
    foreach ($f in $required) {
        Copy-Item -LiteralPath $f -Destination (Join-Path $stage (Split-Path $f -Leaf))
    }

    if ($IncludeEs) {
        $esCandidates = @(
            (Join-Path $toolsDir "es.exe"),
            "C:\Tools\Everything\es.exe",
            "C:\Program Files\Everything\es.exe"
        )
        $esSrc = $esCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $esSrc) { throw "-IncludeEs requested, but es.exe was not found." }
        Copy-Item -LiteralPath $esSrc -Destination (Join-Path $stage "es.exe")
    }

    $readme = @'
Desk Palette (Windows x64 Standalone)
=====================================

Zero-VRAM native Win32/GDI command palette on Alt+Space (~8-11 MB RAM, 0.0 MB VRAM).
Runs completely unelevated as a standard user. Zero registry/service mutations,
zero telemetry, zero Electron/WebView2 runtime.

Quick Start
-----------
1. Run desk-palette.exe (sits quietly in the system tray; press Alt+Space anytime).
2. Instant NTFS file search:
   - Install Voidtools Everything (https://www.voidtools.com/) and place es.exe
     beside desk-palette.exe, in C:\Tools\Everything\, or on PATH.
   - Start typing any filename (e.g. "q4 budget xlsx") -> Enter opens,
     Shift+Enter reveals in Explorer, Ctrl+C copies the full path.

Universal Hardware Monitor & Scene Controls (ANY DDC/CI Monitor)
----------------------------------------------------------------
Type "mon" after pressing Alt+Space:
  - mon 50              Set brightness/contrast to 50% on any discovered monitor
  - mon 2 40            Target monitor #2 directly (or by brand: "mon lg 40")
  - mon save Sleep      Snapshots your CURRENT active display layout (whichever
                        monitors are on/off) + every active monitor's live DDC/CI
                        brightness and contrast into:
                        %LOCALAPPDATA%\DeskPalette\monitor-scenes.json
  - mon delete Sleep    Remove a saved scene
  - mon refresh         Re-scan connected displays via EDID + DDC/CI

Want the OTHER monitor to be your "Sleep" monitor?
  1. Set Windows display mode to whichever monitor you want awake.
  2. Dim that monitor to your preferred brightness/contrast (e.g. "mon 10").
  3. Type "mon save Sleep" and press Enter. Done -- zero JSON editing required.

Other Built-In Modes
--------------------
  - svc <name>          Read-only Windows Services search (status + live PID)
  - ssh <host>          Launch hosts from %USERPROFILE%\.ssh\config in Windows Terminal
  - err <code|text>     Win32 / HRESULT / NTSTATUS decoder (or paste bare 0x80070424)

Security & IT-Department Summary
--------------------------------
  - Unelevated standard-user execution (no UAC prompt, no drivers, no kernel hooks)
  - Read-only SCM service inspection (cannot start/stop/modify services)
  - Hardened child process spawning (Win32 Job Objects, exact handle lists,
    timeouts, double-quoted user tokens preventing CLI switch injection)
  - Offline verification built into every binary:
      desk-palette.exe --self-test
      desk-monitor.exe --self-test
      display-profiles.exe --self-test
'@
    Set-Content -LiteralPath (Join-Path $stage "README.txt") -Value $readme -Encoding UTF8

    $hashLines = Get-ChildItem -LiteralPath $stage -File | Sort-Object Name | ForEach-Object {
        $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        "$h  $($_.Name)"
    }
    Set-Content -LiteralPath (Join-Path $stage "SHA256SUMS.txt") -Value ($hashLines -join "`r`n") -Encoding ASCII

    $outDir = Split-Path -Parent $OutZip
    if ($outDir) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    if (Test-Path -LiteralPath $OutZip) { Remove-Item -LiteralPath $OutZip -Force }
    Compress-Archive -Path (Join-Path $stage "*") -DestinationPath $OutZip -CompressionLevel Optimal

    $zipHash = (Get-FileHash -LiteralPath $OutZip -Algorithm SHA256).Hash.ToLowerInvariant()
    $zipSize = (Get-Item -LiteralPath $OutZip).Length
    Write-Output "Packaged $OutZip ($([math]::Round($zipSize / 1KB, 1)) KiB, sha256=$zipHash)"
}
finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
