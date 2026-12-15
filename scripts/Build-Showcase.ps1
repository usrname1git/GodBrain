[CmdletBinding()]
param([string]$RepoRoot = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$out = Join-Path $RepoRoot 'build\showcase'
[void][IO.Directory]::CreateDirectory($out)
$source = Join-Path $RepoRoot 'godbrain_core\cpp_tools\showcase.cpp'
$exe = Join-Path $out 'showcase.exe'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = if (Test-Path -LiteralPath $vswhere) {
    & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
} else { $null }
$vcvars = if ($vs) { Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat' } else { $null }
if (-not $vcvars -or -not (Test-Path -LiteralPath $vcvars)) {
    $vcvars = Get-ChildItem 'C:\Program Files\Microsoft Visual Studio', 'C:\Program Files (x86)\Microsoft Visual Studio' -Recurse -Filter 'vcvars64.bat' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $vcvars -or -not (Test-Path -LiteralPath $vcvars)) { throw 'Visual Studio x64 C++ tools are required.' }
$installer = Split-Path $vswhere -Parent
& cmd.exe /d /c "set `"PATH=$installer;%PATH%`" && call `"$vcvars`" >nul && cl /nologo /std:c++17 /EHsc /W4 /WX /O2 /Fe:`"$exe`" /Fo:`"$out\showcase.obj`" `"$source`" /link bcrypt.lib"
if ($LASTEXITCODE) { throw 'Native showcase build failed.' }
& $exe --self-test
if ($LASTEXITCODE) { throw 'Native showcase self-test failed.' }
