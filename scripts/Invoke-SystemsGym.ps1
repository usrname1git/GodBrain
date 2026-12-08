# Systems & Script University door (PowerShell 7, C++17 /W4 /WX, Rust 2021 -D warnings).
# Uses the already-running local OpenAI mouth (:8888 / :8000); honors CS2 pause.
# Examples:
#   .\scripts\Invoke-SystemsGym.ps1 -Command status
#   .\scripts\Invoke-SystemsGym.ps1 -Command verify-refs
#   .\scripts\Invoke-SystemsGym.ps1 -Rounds 3 -Track cpp
#   .\scripts\Invoke-SystemsGym.ps1 -Continuous

[CmdletBinding()]
param(
    [ValidateSet('run', 'status', 'tasks', 'lessons', 'verify-refs')]
    [string]$Command = 'run',

    [ValidateSet('all', 'powershell', 'cpp', 'rust')]
    [string]$Track = 'all',

    [string]$Course = '',

    [switch]$Continuous,

    [ValidateRange(1, 500)]
    [int]$Rounds = 1,

    [ValidateRange(1, 10)]
    [int]$MaxAttempts = 4,

    [string]$Endpoint = '',
    [string]$Model = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$gymScript = Join-Path $repoRoot 'godbrain_core\skill_lab\systems-gym.mjs'

$nodeArgs = @($gymScript, $Command, '--track', $Track)
if ($Command -eq 'run') {
    if ($Continuous) { $nodeArgs += '--continuous' }
    else { $nodeArgs += @('--rounds', "$Rounds") }
    $nodeArgs += @('--max-attempts', "$MaxAttempts")
    if ($Course) { $nodeArgs += @('--course', $Course) }
    if ($Endpoint) { $nodeArgs += @('--endpoint', $Endpoint) }
    if ($Model) { $nodeArgs += @('--model', $Model) }
}
if ($Json) { $nodeArgs += '--json' }

& node @nodeArgs
exit $LASTEXITCODE
