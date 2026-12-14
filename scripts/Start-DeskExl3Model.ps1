# Generic EXL3 OpenAI server launcher for any model entry in scripts\desk-models.json.
# Shares the existing ExLlamaV3 venv under C:\nvme\Qwen3.8-27B-16gb\.venv.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ModelDir,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$ModelId,
    [ValidateRange(256, 262144)][int]$CacheSize = 65536,
    [ValidateSet("fp16", "4", "8", "8,4")][string]$CacheQuant = "4",
    [ValidateSet("None", "Mtp")][string]$DraftMode = "None",
    [ValidateRange(1, 12)][int]$NumDraftTokens = 4,
    [ValidateRange(1, 64)][double]$GpuMemoryGB = 14.5,
    [ValidateRange(0, 64)][double]$CpuCacheSizeGB = 4,
    [ValidateRange(0, 64)][int]$MoeCpuOffload = 0,
    [ValidateSet("off", "auto")][string]$Vision = "off"
)

$ErrorActionPreference = "Stop"
if ($CacheSize % 256) { throw "CacheSize must be a multiple of 256." }
if ($DraftMode -eq "None" -and $PSBoundParameters.ContainsKey("NumDraftTokens")) {
    throw "NumDraftTokens requires DraftMode Mtp."
}

$Kit = "C:\nvme\Qwen3.8-27B-16gb"
Set-Location -LiteralPath $Kit

$busy = Get-NetTCPConnection -LocalPort 8000 -State Listen -ErrorAction SilentlyContinue
if ($busy) {
    foreach ($binding in $busy) {
        $listener = Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f $binding.OwningProcess)
        if (-not $listener -or $listener.Name -notmatch '^python(?:3)?\.exe$' -or
            $listener.CommandLine -notmatch '(?i)python(?:3)?(?:\.exe)?["\s].*\s-m\s+http\.server\b') {
            throw ":8000 is occupied by another listener. Stop it first; one GPU slot."
        }
    }
}
$image = Get-NetTCPConnection -LocalPort 8871 -State Listen -ErrorAction SilentlyContinue
if ($image) { throw ":8871 is still listening. One GPU slot." }
$already = Get-NetTCPConnection -LocalPort 8888 -State Listen -ErrorAction SilentlyContinue
if ($already) { throw ":8888 already listening pid=$($already.OwningProcess)" }

if (-not (Test-Path -LiteralPath (Join-Path $ModelDir "config.json"))) {
    throw "Model weights missing config.json under $ModelDir"
}

$py = Join-Path $Kit ".venv\Scripts\python.exe"
if (-not (Test-Path -LiteralPath $py -PathType Leaf)) {
    throw "ExLlamaV3 venv python not found at $py"
}

Remove-Item Env:CUDA_HOME -ErrorAction SilentlyContinue
foreach ($cudaVer in @("v13.4", "v13.3")) {
    $ptxas = "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\$cudaVer\bin\ptxas.exe"
    if (Test-Path -LiteralPath $ptxas) { $env:TRITON_PTXAS_PATH = $ptxas; break }
}
$env:PYTHONIOENCODING = "utf-8"
$env:PYTHONUTF8 = "1"
$env:TRITON_CACHE_DIR = Join-Path $Kit "triton-cache"
if ($MoeCpuOffload -gt 0) {
    $env:EXL3_MOE_CPU_OFFLOAD = [string]$MoeCpuOffload
    $env:EXL3_MOE_CPU_THREADS = "16"
    $env:PYTORCH_CUDA_ALLOC_CONF = "max_split_size_mb:128"
    $env:EXL3_AUTOSPLIT_MARGIN_MB = "128"
} else {
    Remove-Item Env:EXL3_MOE_CPU_OFFLOAD, Env:EXL3_MOE_CPU_THREADS -ErrorAction SilentlyContinue
}
try { $Host.UI.RawUI.WindowTitle = $ModelId } catch {}

$log = Join-Path $ModelDir "serve.log"
$serverArgs = @(
    "-u", "tools\serve_openai.py",
    "--model", $ModelDir,
    "--model_id", $ModelId,
    "--host", "127.0.0.1",
    "--port", "8888",
    "--cache_size", [string]$CacheSize,
    "--grid_size", $GpuMemoryGB.ToString([Globalization.CultureInfo]::InvariantCulture),
    "--draft_model", $DraftMode.ToLowerInvariant(),
    "--vision", $Vision,
    "--ui", "off"
)
if ($CacheQuant -ne "fp16") { $serverArgs += @("--cache_quant", $CacheQuant) }
if ($CpuCacheSizeGB -gt 0) {
    $serverArgs += @("--cpu_cache_size", $CpuCacheSizeGB.ToString([Globalization.CultureInfo]::InvariantCulture))
}
if ($DraftMode -eq "Mtp") {
    $serverArgs += @("--num_draft_tokens", [string]$NumDraftTokens)
}

& $py @serverArgs *>&1 | Tee-Object -FilePath $log
if ($LASTEXITCODE -ne 0) { throw "EXL3 server ($ModelId) exited with code $LASTEXITCODE." }
