# Export verified Systems University trajectories + C++ Specialist courses into SFT/DPO JSONL
# ready for local RTX 4080 16GB QLoRA (7B-14B) or Vast.ai A100/H100 QLoRA (27B-35B -> merge -> EXL3).
# Examples:
#   .\scripts\Export-SpecialistDataset.ps1
#   .\scripts\Export-SpecialistDataset.ps1 -Track cpp -LessonsOnly

[CmdletBinding()]
param(
    [ValidateSet('all', 'powershell', 'cpp', 'rust')]
    [string]$Track = 'all',
    [switch]$LessonsOnly,
    [switch]$NoRepoModules,
    [string[]]$ExtraRepo = @(),
    [switch]$IncludeHeldOut,
    [string]$OutDir = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$exporter = Join-Path $repoRoot 'godbrain_core\skill_lab\export-training-data.mjs'

$nodeArgs = @($exporter, '--track', $Track)
if ($LessonsOnly) { $nodeArgs += '--lessons-only' }
if ($NoRepoModules) { $nodeArgs += '--no-repo-modules' }
foreach ($r in $ExtraRepo) { if ($r) { $nodeArgs += @('--extra-repo', $r) } }
if ($IncludeHeldOut) { $nodeArgs += '--include-heldout' }
if ($OutDir) { $nodeArgs += @('--out-dir', $OutDir) }
if ($Json) { $nodeArgs += '--json' }

& node @nodeArgs
exit $LASTEXITCODE
