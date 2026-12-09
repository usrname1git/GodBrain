# Deterministic Carmack-style C++17 pre-pass over GodBrain's native tree ($0 cloud cost).
# Runs MSVC /W4 /analyze (PREfast), MSVC /Zi /fsanitize=address (ASan) on offline kernel tests,
# VS LLVM clang-tidy, and optional bounded per-function triage on the local :8888 model.
#
# Examples:
#   .\scripts\Invoke-CppAudit.ps1
#   .\scripts\Invoke-CppAudit.ps1 -WithLocalReview -MaxReview 10
#   .\scripts\Invoke-CppAudit.ps1 -SkipTidy -Files "local_tools.cpp,phone_desk.cpp"

[CmdletBinding()]
param(
    [switch]$SkipAnalyze,
    [switch]$SkipAsan,
    [switch]$SkipTidy,
    [switch]$WithLocalReview,
    [ValidateRange(1, 50)][int]$MaxReview = 8,
    [string]$Files = '',
    [string]$Endpoint = '',
    [string]$Model = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$scriptPath = Join-Path $repoRoot 'godbrain_core\skill_lab\cpp-audit.mjs'

$nodeArgs = @($scriptPath, '--max-review', "$MaxReview")
if ($SkipAnalyze) { $nodeArgs += '--skip-analyze' }
if ($SkipAsan) { $nodeArgs += '--skip-asan' }
if ($SkipTidy) { $nodeArgs += '--skip-tidy' }
if ($WithLocalReview) { $nodeArgs += '--with-local-review' }
if ($Files) { $nodeArgs += @('--files', $Files) }
if ($Endpoint) { $nodeArgs += @('--endpoint', $Endpoint) }
if ($Model) { $nodeArgs += @('--model', $Model) }
if ($Json) { $nodeArgs += '--json' }

& node @nodeArgs
exit $LASTEXITCODE
