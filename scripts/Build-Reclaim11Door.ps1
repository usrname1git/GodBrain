[CmdletBinding()]
param([string]$RepoRoot = (Split-Path $PSScriptRoot -Parent))

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$source = Join-Path $RepoRoot "godbrain_core\reclaim11\native\reclaim11_door.cpp"
$exe = Join-Path $RepoRoot "godbrain_core\reclaim11\reclaim11-door.exe"
$objects = Join-Path $RepoRoot "build\reclaim11_door"
if (-not (Test-Path -LiteralPath $source)) { throw "Missing native door source: $source" }
New-Item -ItemType Directory -Path $objects -Force | Out-Null

$vcvars = $null
$vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
    $vsPath = $null
    if (Test-Path -LiteralPath $vswhere) {
        $vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    }
    if (-not [string]::IsNullOrWhiteSpace($vsPath)) {
        $vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"
    }
    if (-not $vcvars -or -not (Test-Path -LiteralPath $vcvars)) {
        $vcvars = Get-ChildItem "C:\Program Files\Microsoft Visual Studio", "C:\Program Files (x86)\Microsoft Visual Studio" -Recurse -Filter "vcvars64.bat" -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $vcvars -or -not (Test-Path -LiteralPath $vcvars)) { throw "Visual Studio x64 C++ tools (vcvars64.bat) were not found." }
}

$compile = "cl /nologo /utf-8 /std:c++17 /EHsc /W4 /WX /O2 /Fe:`"$exe`" /Fo:`"$objects\reclaim11_door.obj`" `"$source`" /link /SUBSYSTEM:WINDOWS user32.lib gdi32.lib shell32.lib advapi32.lib dwmapi.lib"
if ($vcvars) {
    $installer = Split-Path $vswhere -Parent
    & cmd.exe /d /c "set `"PATH=$installer;%PATH%`" && call `"$vcvars`" >nul && $compile"
} else {
    & cmd.exe /d /c $compile
}
if ($LASTEXITCODE -ne 0) { throw "Reclaim11 native door build failed: exit $LASTEXITCODE" }

$testOut = (& $exe --self-test | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $testOut -notmatch '^PASS reclaim11-door self-test') {
    throw "Reclaim11 native door self-test failed (exit=$LASTEXITCODE): $testOut"
}
Write-Host "Built $exe"
Write-Host "Self-test: $testOut"
