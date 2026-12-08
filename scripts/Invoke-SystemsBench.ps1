# Deterministic before-vs-after coding benchmark for any local model (:8888 / :8000).
# Uses a held-out 6-task suite (2 PowerShell 7, 2 C++17 /W4 /WX, 2 Rust 2021) unseen during training.
# Examples:
#   .\scripts\Invoke-SystemsBench.ps1 -Mode baseline
#   .\scripts\Invoke-SystemsBench.ps1 -Mode trained
#   .\scripts\Invoke-SystemsBench.ps1 -Command compare -Before <before.json> -After <after.json>
#   .\scripts\Invoke-SystemsBench.ps1 -Command verify-refs

[CmdletBinding()]
param(
    [ValidateSet('run', 'compare', 'verify-refs')]
    [string]$Command = 'run',

    [ValidateSet('baseline', 'trained')]
    [string]$Mode = 'baseline',

    [ValidateSet('heldout', 'curriculum')]
    [string]$Suite = 'heldout',

    [ValidateSet('all', 'powershell', 'cpp', 'rust')]
    [string]$Track = 'all',

    [ValidateRange(1, 10)]
    [int]$MaxAttempts = 2,

    [string]$Endpoint = '',
    [string]$Model = '',
    [string]$Before = '',
    [string]$After = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$benchScript = Join-Path $repoRoot 'godbrain_core\skill_lab\systems-bench.mjs'

$nodeArgs = @($benchScript, $Command)
if ($Command -eq 'run') {
    $nodeArgs += @('--mode', $Mode, '--suite', $Suite, '--track', $Track, '--max-attempts', "$MaxAttempts")
    if ($Endpoint) { $nodeArgs += @('--endpoint', $Endpoint) }
    if ($Model) { $nodeArgs += @('--model', $Model) }
} elseif ($Command -eq 'compare') {
    if (-not $Before -or -not $After) { throw "Specify -Before and -After JSON report paths." }
    $nodeArgs += @('--before', $Before, '--after', $After)
}
if ($Json) { $nodeArgs += '--json' }

& node @nodeArgs
exit $LASTEXITCODE
