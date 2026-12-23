# Pack a standalone Reclaim11 download (GitHub Releases). Not the GodBrain tree.
# Includes the WinPE ISO builder so PREP MEDIA works without the repo.
# Does not include a 600 MB ISO. Does not irm|iex.
[CmdletBinding()]
param(
    [string]$RepoRoot = $PSScriptRoot,
    [string]$OutZip = "C:\nvme\reclaim11\Reclaim11-kit-v15.zip",
    [switch]$BuildNative,
    [string]$DeskPalettePath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "Resolve-Reclaim11Kit.ps1")

function Assert-Reclaim11MzBinary {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Label)
    $fs = [IO.File]::OpenRead($Path)
    try {
        $mz = New-Object byte[] 2
        $n = $fs.Read($mz, 0, 2)
        if ($n -ne 2 -or $mz[0] -ne 0x4D -or $mz[1] -ne 0x5A) {
            throw "New-Reclaim11KitZip: $Label is not a valid MZ executable"
        }
    } finally { $fs.Close() }
}

$kit = $Reclaim11Root
$cat = Get-Content -LiteralPath (Join-Path $kit "catalog.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$ver = "10"
if ($cat.PSObject.Properties["kit_version"] -and -not [string]::IsNullOrWhiteSpace([string]$cat.kit_version)) {
    $ver = [string]$cat.kit_version
}
if ($OutZip -match 'Reclaim11-kit-v\d+\.zip$' -and $OutZip -notmatch ("Reclaim11-kit-v{0}\.zip$" -f [regex]::Escape($ver))) {
    $OutZip = Join-Path (Split-Path -Parent $OutZip) ("Reclaim11-kit-v{0}.zip" -f $ver)
}

if ($BuildNative) {
    $buildDoor = Join-Path $PSScriptRoot "Build-Reclaim11Door.ps1"
    if (-not (Test-Path -LiteralPath $buildDoor)) { throw "New-Reclaim11KitZip: missing $buildDoor" }
    & $buildDoor -RepoRoot $RepoRoot
    if ($LASTEXITCODE -ne 0) { throw "New-Reclaim11KitZip: Build-Reclaim11Door.ps1 failed" }
}

$need = @(
    (Join-Path $kit "Reclaim11.cmd"),
    (Join-Path $kit "Reclaim11.vbs"),
    (Join-Path $kit "catalog.json"),
    (Join-Path $kit "apps.json"),
    (Join-Path $kit "README.md"),
    (Join-Path $kit "native\reclaim11_door.cpp"),
    (Join-Path $kit "ps1\Reclaim11.ps1"),
    (Join-Path $kit "ps1\xbox_cleanse.ps1"),
    (Join-Path $kit "ps1\qol_pack.ps1"),
    (Join-Path $kit "ps1\dns_tune.ps1"),
    (Join-Path $kit "ps1\apps_pack.ps1"),
    (Join-Path $kit "ps1\audit_report.ps1"),
    (Join-Path $kit "ui\MainWindow.xaml"),
    (Join-Path $kit "winpe\offline.ps1"),
    (Join-Path $kit "winpe\Apply-Reclaim11Offline.ps1"),
    (Join-Path $kit "winpe\Start-Reclaim11Pe.ps1"),
    (Join-Path $kit "winpe\Skip-Reclaim11WinRe.ps1"),
    (Join-Path $kit "winpe\startnet.cmd"),
    (Join-Path $kit "winpe\stub.c"),
    (Join-Path $kit "winpe\reclaim11-stub.exe"),
    (Join-Path $PSScriptRoot "New-Reclaim11WinPeIso.ps1"),
    (Join-Path $PSScriptRoot "Resolve-Reclaim11Kit.ps1"),
    (Join-Path $PSScriptRoot "Build-Reclaim11Door.ps1")
)
foreach ($p in $need) {
    if (-not (Test-Path -LiteralPath $p)) { throw "New-Reclaim11KitZip: missing $p" }
}

$stageRoot = Join-Path $env:TEMP ("reclaim11-kit-stage-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$stage = Join-Path $stageRoot "Reclaim11"
New-Item -ItemType Directory -Path (Join-Path $stage "ps1") | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage "ui") | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage "native") | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage "winpe") | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage "scripts") | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage "brave-policy") | Out-Null

Copy-Item -LiteralPath (Join-Path $kit "Reclaim11.cmd") -Destination (Join-Path $stage "Reclaim11.cmd") -Force
Copy-Item -LiteralPath (Join-Path $kit "Reclaim11.vbs") -Destination (Join-Path $stage "Reclaim11.vbs") -Force
Copy-Item -LiteralPath (Join-Path $kit "catalog.json") -Destination (Join-Path $stage "catalog.json") -Force
Copy-Item -LiteralPath (Join-Path $kit "apps.json") -Destination (Join-Path $stage "apps.json") -Force
Copy-Item -LiteralPath (Join-Path $kit "README.md") -Destination (Join-Path $stage "README.md") -Force
Copy-Item -LiteralPath (Join-Path $kit "native\reclaim11_door.cpp") -Destination (Join-Path $stage "native\reclaim11_door.cpp") -Force

$doorExe = Join-Path $kit "reclaim11-door.exe"
if ($BuildNative -and -not (Test-Path -LiteralPath $doorExe)) {
    throw "New-Reclaim11KitZip: -BuildNative was set but missing $doorExe"
}
if (Test-Path -LiteralPath $doorExe) {
    Assert-Reclaim11MzBinary -Path $doorExe -Label "reclaim11-door.exe"
    Copy-Item -LiteralPath $doorExe -Destination (Join-Path $stage "reclaim11-door.exe") -Force
}

if ($DeskPalettePath) {
    if (-not (Test-Path -LiteralPath $DeskPalettePath)) { throw "New-Reclaim11KitZip: missing DeskPalettePath $DeskPalettePath" }
    Assert-Reclaim11MzBinary -Path $DeskPalettePath -Label "desk-palette.exe"
    Copy-Item -LiteralPath $DeskPalettePath -Destination (Join-Path $stage "desk-palette.exe") -Force
}

Get-ChildItem -LiteralPath (Join-Path $kit "ps1") -Filter *.ps1 | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stage "ps1\$($_.Name)") -Force
}
foreach ($n in @("MainWindow.xaml", "DoorChooser.jpg", "Power_User_UI.jpg", "Beginner_UI.jpg", "Power_User_UI_Maximized.jpg")) {
    $s = Join-Path $kit "ui\$n"
    if (-not (Test-Path -LiteralPath $s)) { throw "New-Reclaim11KitZip: missing $s" }
    Copy-Item -LiteralPath $s -Destination (Join-Path $stage "ui\$n") -Force
}
foreach ($n in @("offline.ps1", "Apply-Reclaim11Offline.ps1", "Start-Reclaim11Pe.ps1", "Skip-Reclaim11WinRe.ps1", "startnet.cmd", "stub.c", "reclaim11-stub.exe")) {
    $s = Join-Path $kit "winpe\$n"
    if (-not (Test-Path -LiteralPath $s)) { throw "New-Reclaim11KitZip: missing $s" }
    Copy-Item -LiteralPath $s -Destination (Join-Path $stage "winpe\$n") -Force
}
Assert-Reclaim11MzBinary -Path (Join-Path $stage "winpe\reclaim11-stub.exe") -Label "winpe\reclaim11-stub.exe"
foreach ($n in @("New-Reclaim11WinPeIso.ps1", "New-Reclaim11WinPeUsb.ps1", "Resolve-Reclaim11Kit.ps1", "Build-Reclaim11Door.ps1")) {
    $s = Join-Path $PSScriptRoot $n
    if (Test-Path -LiteralPath $s) {
        Copy-Item -LiteralPath $s -Destination (Join-Path $stage "scripts\$n") -Force
    }
}
$brave = Join-Path $kit "brave-policy"
if (Test-Path -LiteralPath $brave) {
    Get-ChildItem -LiteralPath $brave -File | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $stage "brave-policy\$($_.Name)") -Force
    }
}

$scriptEncoding = New-Object System.Text.UTF8Encoding $true
Get-ChildItem -LiteralPath $stage -Recurse -File -Filter *.ps1 | ForEach-Object {
    $text = [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8)
    [IO.File]::WriteAllText($_.FullName, $text, $scriptEncoding)
}

$outParent = Split-Path -Parent $OutZip
if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
    New-Item -ItemType Directory -Path $outParent | Out-Null
}
if (Test-Path -LiteralPath $OutZip) { Remove-Item -LiteralPath $OutZip -Force }

Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($stageRoot, $OutZip)
Remove-Item -LiteralPath $stageRoot -Recurse -Force

$hash = (Get-FileHash -LiteralPath $OutZip -Algorithm SHA256).Hash.ToLowerInvariant()
$shaPath = $OutZip + ".sha256"
Set-Content -LiteralPath $shaPath -Value ("{0}  {1}" -f $hash, (Split-Path -Leaf $OutZip)) -Encoding ASCII

[pscustomobject]@{
    zip         = $OutZip
    sha256      = $hash
    sha_file    = $shaPath
    kit_version = $ver
    bytes       = (Get-Item -LiteralPath $OutZip).Length
} | ConvertTo-Json -Compress
Write-Host ("Reclaim11 kit zip: {0} ({1:N0} bytes) sha256={2}" -f $OutZip, (Get-Item -LiteralPath $OutZip).Length, $hash)
