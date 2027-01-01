# Unified EXL3 & LoRA model list and hot-switcher for PowerShell CLI, Desk UI, and iOS Shortcuts over SSH.
# Respects CS2 pause gate, single GPU slot (:8888 / :8871 / :8000), busy check, and detached hidden launch.
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Model = "",
    [switch]$List,
    [switch]$Stop,
    [switch]$NoWait,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$Json,
    [ValidateRange(0, 262144)]
    [int]$Context = 0,
    [ValidateSet("", "4", "8", "8,4", "fp16")]
    [string]$CacheQuant = "",
    [ValidateSet("", "on", "off")]
    [string]$Mtp = "",
    [ValidateRange(0, 12)]
    [int]$NumDraftTokens = 0,
    [ValidateRange(10, 600)]
    [int]$TimeoutSeconds = 180,
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Model) -and -not $List -and -not $Stop -and [Console]::IsInputRedirected) {
    $stdinVal = ([Console]::In.ReadToEnd() ?? "").Trim()
    if (-not [string]::IsNullOrWhiteSpace($stdinVal)) { $Model = $stdinVal }
}

. (Join-Path $PSScriptRoot "GodBrain-DeskModel.ps1")
$cs2Helper = Join-Path (Split-Path -Parent $PSScriptRoot) "GodBrain-Cs2.ps1"
if (Test-Path -LiteralPath $cs2Helper -PathType Leaf) { . $cs2Helper }

$settingsPath = Join-Path $RepoRoot "logs\desk-model-settings.json"
$stopScript = "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Stop-Qwen.ps1"
$pwsh = if (Test-Path -LiteralPath "C:\pwsh\pwsh.exe" -PathType Leaf) { "C:\pwsh\pwsh.exe" } else { (Get-Command pwsh -ErrorAction Stop).Source }

function Test-LocalPortListening([int]$Port) {
    return $null -ne (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Format-ModelListText($Inventory, [string]$LiveId) {
    $lines = [System.Collections.Generic.List[string]]::new()
    if ($LiveId) {
        $lines.Add("Active (:8888): $LiveId")
    } else {
        $lines.Add("Active (:8888): stopped")
    }
    $lines.Add("")
    foreach ($item in @($Inventory)) {
        $mark = if ($item.Active) { "*" } elseif ($item.Selected) { ">" } else { " " }
        $tags = [System.Collections.Generic.List[string]]::new()
        if ($item.Mtp) { $tags.Add("MTP") }
        if ($item.Specialty) { $tags.Add($item.Specialty) }
        if ($item.Discovered) { $tags.Add("auto") }
        $tagStr = if ($tags.Count -gt 0) { " [" + ($tags -join ", ") + "]" } else { "" }
        $lines.Add(("{0} {1}. {2}  ({3}){4}" -f $mark, $item.Index, $item.Label, $item.Id, $tagStr))
    }
    $lines.Add("")
    $lines.Add("Switch: .\scripts\Switch-GodBrainModel.ps1 <id|number>")
    return ($lines -join "`n")
}

$liveId = if ($DryRun) { "" } else { Get-DeskLiveModelId }
$inventory = @(Get-DeskModelInventory -SettingsPath $settingsPath -LiveModelId $liveId -NoProbe:$DryRun)

if ($List -or ([string]::IsNullOrWhiteSpace($Model) -and -not $Stop)) {
    if ($Json) {
        $jsonModels = @()
        foreach ($item in @($inventory)) {
            $def = $null
            if ($item.Kind -eq "exl3") {
                try {
                    $d = Get-DeskModelDefaults $item.Id
                    $def = [ordered]@{
                        context     = [int]$d.Context
                        cache_quant = [string]$d.CacheQuant
                        mtp         = [bool]$d.Mtp
                    }
                } catch {}
            }
            $jsonModels += [ordered]@{
                Index      = $item.Index
                Id         = $item.Id
                Label      = $item.Label
                Kind       = $item.Kind
                ModelId    = $item.ModelId
                Mtp        = [bool]$item.Mtp
                Discovered = [bool]$item.Discovered
                Specialty  = $item.Specialty
                Active     = [bool]$item.Active
                Selected   = [bool]$item.Selected
                ModelDir   = $item.ModelDir
                Defaults   = $def
            }
        }
        $out = [ordered]@{
            active_model = $liveId
            models       = $jsonModels
        }
        Write-Output ($out | ConvertTo-Json -Depth 6)
    } else {
        Write-Output (Format-ModelListText $inventory $liveId)
    }
    exit 0
}

if ($Stop) {
    if ($DryRun) {
        $plan = [ordered]@{ action = "stop"; dry_run = $true; stop_script = $stopScript }
        Write-Output ($(if ($Json) { $plan | ConvertTo-Json -Depth 4 } else { "[DryRun] Would stop :8888 via $stopScript" }))
        exit 0
    }
    if (-not (Test-LocalPortListening 8888)) {
        Write-Output "Model :8888 is already stopped."
        exit 0
    }
    if (-not $Force) {
        try {
            $h = Invoke-RestMethod -Uri "http://127.0.0.1:8888/health" -TimeoutSec 2 -ErrorAction Stop
            if ($h.busy) { throw "Model on :8888 is busy generating. Pass -Force to stop anyway." }
        } catch {
            if ($_.Exception.Message -like "*busy*") { throw }
        }
    }
    if (-not (Test-Path -LiteralPath $stopScript -PathType Leaf)) {
        throw "Stop script missing: $stopScript"
    }
    & $pwsh -NoProfile -File $stopScript
    if ($LASTEXITCODE -ne 0) { throw "Stop-Qwen.ps1 failed with exit code $LASTEXITCODE." }
    Write-Output "Stopped model on :8888."
    exit 0
}

$target = Resolve-DeskModelTarget -Query $Model -Inventory $inventory
if ($target.Kind -ne "exl3") {
    throw "Model '$($target.Id)' has kind '$($target.Kind)'; Switch-GodBrainModel.ps1 switches EXL3 text models on :8888."
}

# Respect CS2 pause hold (fail-closed)
if (Get-Command Test-Cs2Running -ErrorAction SilentlyContinue) {
    if (Test-Cs2Running) { throw "CS2 is currently running. Refusing to start model '$($target.Id)'." }
}
if (Get-Command Test-GodBrainColiShouldSleep -ErrorAction SilentlyContinue) {
    if (Test-GodBrainColiShouldSleep $RepoRoot) {
        throw "CS2 pause hold is active. Resume from Desk before starting model '$($target.Id)'."
    }
}

# Resolve saved or default profile + validate launcher before touching any running process
$profiles = @{}
if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
    $profiles = Read-DeskModelProfiles $settingsPath
}
$baseProfile = if ($profiles.ContainsKey($target.Id)) {
    $profiles[$target.Id]
} else {
    Get-DeskModelDefaults $target.Id
}
$profile = @{}
foreach ($k in $baseProfile.Keys) { $profile[$k] = $baseProfile[$k] }
$hasOverride = $false
if ($Context -gt 0) {
    $profile.Context = $Context
    $hasOverride = $true
}
if (-not [string]::IsNullOrWhiteSpace($CacheQuant)) {
    $profile.CacheQuant = $CacheQuant
    $hasOverride = $true
}
if (-not [string]::IsNullOrWhiteSpace($Mtp)) {
    $profile.Mtp = ($Mtp -ceq "on")
    $hasOverride = $true
}
if ($NumDraftTokens -gt 0) {
    $profile.NumDraftTokens = $NumDraftTokens
    $hasOverride = $true
}
$launcher = $target.Launcher
if ([string]::IsNullOrWhiteSpace($launcher)) {
    throw "No launcher configured for model '$($target.Id)'."
}
$options = Get-DeskModelLaunchOptions $target.Id $profile
Test-DeskModelLauncher $launcher $options

if ($DryRun) {
    $plan = [ordered]@{
        action      = "switch"
        dry_run     = $true
        id          = $target.Id
        label       = $target.Label
        model_id    = $target.ModelId
        model_dir   = $target.ModelDir
        launcher    = $launcher
        options     = @($options)
        discovered  = $target.Discovered
    }
    if ($Json) {
        Write-Output ($plan | ConvertTo-Json -Depth 5)
    } else {
        Write-Output ("[DryRun] Switch -> {0} ({1})`nLauncher: {2}`nOptions: {3}" -f $target.Label, $target.ModelId, $launcher, ($options -join " "))
    }
    exit 0
}

# Single GPU slot guards
if (Test-LocalPortListening 8871) {
    throw "Qwen-Image is running on :8871. Stop it first (one GPU slot)."
}
$p8000 = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue
if ($p8000) {
    foreach ($binding in $p8000) {
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f $binding.OwningProcess) -ErrorAction SilentlyContinue
        if (-not $proc -or $proc.Name -notmatch '^python(?:3)?\.exe$' -or $proc.CommandLine -notmatch '(?i)python(?:3)?(?:\.exe)?["\s].*\s-m\s+http\.server\b') {
            throw ":8000 is occupied by another model listener. Stop it first (one GPU slot)."
        }
    }
}

# Short-circuit if requested model (and any requested runtime overrides) are already active on :8888
if ($target.Active) {
    $liveHealth = $null
    try { $liveHealth = Invoke-RestMethod -Uri "http://127.0.0.1:8888/health" -TimeoutSec 2 -ErrorAction Stop } catch {}
    $liveMtp = [bool]($liveHealth -and $liveHealth.PSObject.Properties["drafting"] -and $liveHealth.drafting -and $liveHealth.drafting.mode -eq "mtp")
    $liveCtx = if ($liveHealth -and $liveHealth.PSObject.Properties["context_length"]) { [int]$liveHealth.context_length } else { 0 }
    $liveKv = if ($liveHealth -and $liveHealth.PSObject.Properties["cache_quant"]) { [string]$liveHealth.cache_quant } else { "" }
    $liveDraft = if ($liveHealth -and $liveHealth.PSObject.Properties["drafting"] -and $liveHealth.drafting) { [int]$liveHealth.drafting.num_draft_tokens } else { 0 }

    $configMatches = $true
    if ($hasOverride) {
        if (-not $liveHealth) { $configMatches = $false }
        if ($Context -gt 0 -and $liveCtx -ne $Context) { $configMatches = $false }
        if (-not [string]::IsNullOrWhiteSpace($CacheQuant) -and $liveKv -ine $CacheQuant) { $configMatches = $false }
        if (-not [string]::IsNullOrWhiteSpace($Mtp) -and $liveMtp -ne ($Mtp -ceq "on")) { $configMatches = $false }
        if ($NumDraftTokens -gt 0 -and $profile.Mtp -and $liveDraft -ne $NumDraftTokens) { $configMatches = $false }
    }
    if ($configMatches) {
        Write-DeskSelectedModel $settingsPath $target.Id
        $msg = "Already running: $($target.Label) ($($target.ModelId)) on :8888."
        if ($Json) {
            Write-Output ([ordered]@{
                status         = "already_running"
                id             = $target.Id
                label          = $target.Label
                model_id       = $target.ModelId
                context_length = $liveCtx
                cache_quant    = $liveKv
                mtp            = $liveMtp
            } | ConvertTo-Json -Compress)
        } else {
            Write-Output $msg
        }
        exit 0
    }
}

# Stop existing :8888 listener if running
if (Test-LocalPortListening 8888) {
    if (-not $Force) {
        try {
            $h = Invoke-RestMethod -Uri "http://127.0.0.1:8888/health" -TimeoutSec 2 -ErrorAction Stop
            if ($h.busy) { throw "Active model on :8888 is busy generating. Pass -Force to switch anyway." }
        } catch {
            if ($_.Exception.Message -like "*busy*") { throw }
        }
    }
    if (-not (Test-Path -LiteralPath $stopScript -PathType Leaf)) {
        throw "Stop script missing: $stopScript"
    }
    & $pwsh -NoProfile -File $stopScript | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Stop-Qwen.ps1 failed with exit code $LASTEXITCODE." }
}

# Persist selected model so Desk UI stays in sync
Write-DeskSelectedModel $settingsPath $target.Id

# Launch detached via run_hidden.exe so SSH disconnect never kills the EXL3 server
$runHidden = Join-Path $RepoRoot "godbrain_core\cpp_tools\run_hidden.exe"
$argList = @("-NoProfile", "-File", $launcher) + @($options)
if (Test-Path -LiteralPath $runHidden -PathType Leaf) {
    $psi = [Diagnostics.ProcessStartInfo]::new($runHidden)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.ArgumentList.Add($pwsh)
    foreach ($a in $argList) { $psi.ArgumentList.Add([string]$a) }
    [void][Diagnostics.Process]::Start($psi)
} else {
    $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($a in $argList) { $psi.ArgumentList.Add([string]$a) }
    [void][Diagnostics.Process]::Start($psi)
}

if ($NoWait) {
    $msg = "Launching: $($target.Label) ($($target.ModelId)) on :8888."
    if ($Json) {
        Write-Output (@{ status = "launching"; id = $target.Id; label = $target.Label; model_id = $target.ModelId } | ConvertTo-Json -Compress)
    } else {
        Write-Output $msg
    }
    exit 0
}

# Poll /health and /v1/models until ready
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
$readyInfo = $null
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 1000
    try {
        $health = Invoke-RestMethod -Uri "http://127.0.0.1:8888/health" -TimeoutSec 2 -ErrorAction Stop
        $models = Invoke-RestMethod -Uri "http://127.0.0.1:8888/v1/models" -TimeoutSec 2 -ErrorAction Stop
        $loadedId = if ($models.data -and $models.data.Count -gt 0) { [string]$models.data[0].id } else { "" }
        if ($loadedId -and ($loadedId -ieq $target.ModelId -or $loadedId -ieq $target.Id)) {
            $readyMtp = [bool]($health.PSObject.Properties["drafting"] -and $health.drafting -and $health.drafting.mode -eq "mtp")
            $readyInfo = [ordered]@{
                status         = "ready"
                id             = $target.Id
                label          = $target.Label
                model_id       = $loadedId
                context_length = $health.context_length
                cache_quant    = $health.cache_quant
                mtp            = $readyMtp
            }
            break
        }
    } catch {}
}

if (-not $readyInfo) {
    $logHint = Join-Path $target.ModelDir "serve.log"
    throw "Timed out after ${TimeoutSeconds}s waiting for $($target.Label) on :8888. Check $logHint"
}

if ($Json) {
    Write-Output ($readyInfo | ConvertTo-Json -Compress)
} else {
    Write-Output ("Switched :8888 -> {0} ({1}) | ctx={2} KV={3}" -f $readyInfo.label, $readyInfo.model_id, $readyInfo.context_length, $readyInfo.cache_quant)
}
