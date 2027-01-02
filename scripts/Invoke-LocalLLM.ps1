[CmdletBinding()]
param(
    [Parameter(Mandatory = $false, Position = 0)]
    [string]$Prompt,
    [string]$SystemPrompt = "You are a helpful, concise local assistant. For shell questions, give the exact command first, then at most a few sentences explaining it. Do not repeat the question or add unrelated alternatives.",
    [ValidateSet("technical", "personal")][string]$Scope = "technical",
    [switch]$NoSharedMemory,
    [switch]$AllowExec,
    [switch]$Gpu,
    [switch]$Ansi,
    [switch]$Stats,
    [string]$Steer,
    [string]$Speaker = "",
    [ValidatePattern('^[A-Za-z0-9._:-]{1,128}$')][string]$ThreadId = "desk"
)

$ErrorActionPreference = "Stop"

if ($PSBoundParameters.ContainsKey("Steer")) {
    if ([string]::IsNullOrWhiteSpace($Steer)) {
        throw "Steer note cannot be empty."
    }
    if ([string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
        throw "Steering requires GODBRAIN_API_TOKEN in this process."
    }
    $steerBody = [Text.Encoding]::UTF8.GetBytes((@{ note = $Steer } | ConvertTo-Json -Compress))
    try {
        $steerRes = Invoke-RestMethod -Uri "http://127.0.0.1:8083/api/steer" -Method Post `
            -Headers @{ Authorization = "Bearer " + $env:GODBRAIN_API_TOKEN } `
            -ContentType "application/json; charset=utf-8" -Body $steerBody -TimeoutSec 10 -ErrorAction Stop
    } catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "aai steer failed: $detail"
    }
    return "Steered task $($steerRes.task_id) (queued #$($steerRes.queued))"
}
if ([string]::IsNullOrWhiteSpace($Prompt)) {
    throw "Prompt is required unless -Steer is provided."
}

function Write-AaiTelemetryFooter {
    param($Telemetry, [array]$Attempts, [array]$SteeredNotes)
    if (-not $Telemetry) { return }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($Telemetry.usage_available -eq $true) {
        $ptok = [int64]$Telemetry.prompt_tokens
        $ctok = [int64]$Telemetry.completion_tokens
        $pFmt = if ($ptok -ge 1000) { [string]::Format($inv, "{0:F1}k", ($ptok / 1000.0)) } else { "$ptok" }
        $parts.Add("${pFmt}->${ctok} tok")
    }
    $wallMs = [int64]$Telemetry.wall_ms
    $parts.Add([string]::Format($inv, "{0:F2}s", ($wallMs / 1000.0)))
    if ($Telemetry.usage_available -eq $true -and [double]$Telemetry.tok_per_sec -gt 0) {
        $parts.Add([string]::Format($inv, "{0:F1} tok/s", [double]$Telemetry.tok_per_sec))
    }
    $toolCount = if ($Attempts) { $Attempts.Count } else { 0 }
    if ($toolCount -gt 0) {
        $toolWall = [int64]$Telemetry.tool_wall_ms
        $parts.Add([string]::Format($inv, "tools: {0} ({1:F2}s)", $toolCount, ($toolWall / 1000.0)))
        $artifacts = @($Attempts | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.artifact_path) })
        if ($artifacts.Count -gt 0) {
            $parts.Add(("artifacts: {0} ({1})" -f $artifacts.Count, [System.IO.Path]::GetFileName([string]$artifacts[-1].artifact_path)))
        }
    }
    if ($SteeredNotes -and $SteeredNotes.Count -gt 0) {
        $parts.Add(("steered: {0}" -f $SteeredNotes.Count))
    }
    if ($parts.Count -gt 0) {
        Write-Host ("[" + ($parts -join " | ") + "]") -ForegroundColor DarkGray
    }
}

function Format-SafeAnsiSgr {
    param([string]$Text, [bool]$Enable)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $esc = [char]27
    # Strip any raw non-SGR terminal control sequences (OSC, DCS, APC, CSI cursor/erase/etc.)
    # regardless of -Ansi so untrusted model bytes can never inject title/clipboard/terminal controls.
    $clean = [regex]::Replace($Text, "\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "")
    $clean = [regex]::Replace($clean, "\x1b(?:\[(?![0-9;]{0,24}m)[0-?]*[ -/]*[@-~]|[^\[])", "")
    if (-not $Enable) {
        return ([regex]::Replace($clean, "\x1b\[[0-9;]{0,24}m", ""))
    }
    # Render ONLY safe SGR color/style escapes (\x1b[...m, \033[...m, \u001b[...m, \e[...m, `e[...m).
    $rendered = [regex]::Replace(
        $clean,
        '(?:\\x1b|\\033|\\u001b|\\e|`e)\[([0-9;]{0,24})m',
        { param($m) "$esc[$($m.Groups[1].Value)m" }
    )
    if ($rendered.IndexOf($esc) -ge 0 -and -not $rendered.EndsWith("$esc[0m")) {
        $rendered += "$esc[0m"
    }
    return $rendered
}

$hasCustomSystem = $PSBoundParameters.ContainsKey("SystemPrompt")
$wantAnsi = $Ansi.IsPresent -or ((-not $hasCustomSystem) -and ($Prompt -match '(?i)\b(old\s*glory|ansi|colou?r(?:ed|s|ize)?)\b'))
if ($wantAnsi -and (-not $hasCustomSystem) -and $Prompt -match '(?i)\b(ascii|banner|art|rtfm)\b') {
    $SystemPrompt = "Output ONLY the requested colored ASCII/Unicode art directly using \x1b[38;2;R;G;Bm and \x1b[0m ANSI escapes. Do not write a script file, do not wrap in code fences, and do not add commentary."
}
. (Join-Path $PSScriptRoot "GodBrain-SharedMemory.ps1")
if ($Prompt.Trim() -match '^(?i)/?index$') {
    $index = Update-GodBrainContextIndex
    return $index.response
}
if (-not $NoSharedMemory -and $Prompt -notmatch '^\s*(?i)no tools\b') {
    if ([string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
        throw "Shared memory requires GODBRAIN_API_TOKEN in this process."
    }
    $requestBody = @{
        message = $Prompt; system_prompt = $SystemPrompt; scope = $Scope; thread_id = $ThreadId
    }
    $resolvedSpeaker = if (-not [string]::IsNullOrWhiteSpace($Speaker)) {
        $Speaker.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($env:GODBRAIN_SPEAKER)) {
        $env:GODBRAIN_SPEAKER.Trim()
    } else {
        ""
    }
    if (-not [string]::IsNullOrWhiteSpace($resolvedSpeaker)) { $requestBody.speaker = $resolvedSpeaker }
    if ($AllowExec) { $requestBody.allow_exec = $true }
    if ($Gpu) { $requestBody.force_gpu = $true }
    $request = @{
        Uri = "http://127.0.0.1:8083/api/aai"; Method = "Post"
        Headers = @{ Authorization = "Bearer " + $env:GODBRAIN_API_TOKEN }
        ContentType = "application/json; charset=utf-8"
        Body = [Text.Encoding]::UTF8.GetBytes(($requestBody | ConvertTo-Json -Compress))
        TimeoutSec = 600; ErrorAction = "Stop"
    }
    try { $result = Invoke-RestMethod @request }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "aai kernel request failed: $detail"
    }
    if ($result.error) { throw "aai failed: $($result.error)" }
    $isZeroGpu = ($result.zero_gpu -eq $true -and ($result.route -cmatch '^zero_gpu_'))
    $hasValidSave = ($result.shared_saved -eq $true -and $result.shared_record_id -cmatch '^[a-f0-9]{64}$')
    if ($result.response -isnot [string] -or [string]::IsNullOrWhiteSpace($result.response) -or
        ((-not $isZeroGpu) -and (-not $hasValidSave)) -or
        $result.scope -cne $Scope -or $result.thread_id -cne $ThreadId -or
        $result.request_receipt.tool_attempts -isnot [array]) {
        throw "aai did not return a complete answer with confirmed shared-memory persistence."
    }
    foreach ($attempt in $result.request_receipt.tool_attempts) {
        if ($attempt.executor_ok -isnot [bool]) {
            throw "aai reported a failed or invalid tool receipt: $($result.response)"
        }
    }
    if ($Stats -and $result.request_receipt.telemetry) {
        $steeredClean = @($result.request_receipt.steered_notes | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        Write-AaiTelemetryFooter -Telemetry $result.request_receipt.telemetry -Attempts @($result.request_receipt.tool_attempts) -SteeredNotes $steeredClean
    }
    return (Format-SafeAnsiSgr -Text $result.response -Enable $wantAnsi)
}
$uri = "http://127.0.0.1:8888"
$health = Invoke-RestMethod -Uri "$uri/health" -TimeoutSec 3
if ($health.backend -cne "exl3" -or $health.busy) {
    throw "The EXL3 service must already be running and idle. No model was started."
}
$models = Invoke-RestMethod -Uri "$uri/v1/models" -TimeoutSec 3
$model = [string]$models.data[0].id
if ([string]::IsNullOrWhiteSpace($model) -or $model -cne $health.model) {
    throw "Qwen model discovery was invalid or the active model changed. Try again."
}
$body = @{
    model = $model
    messages = @(
        @{ role = "system"; content = $SystemPrompt },
        @{ role = "user"; content = $Prompt }
    )
    temperature = 0.7
    max_tokens = 2048
    chat_template_kwargs = @{ enable_thinking = $false }
    stream = $false
    tool_choice = "none"
} | ConvertTo-Json -Depth 10
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$response = Invoke-RestMethod -Uri "$uri/v1/chat/completions" -Method Post `
    -ContentType "application/json; charset=utf-8" -Body $body -TimeoutSec 180
$sw.Stop()
if ($response.error -or @($response.choices).Count -ne 1) {
    throw "Qwen returned an invalid completion or an API error."
}
$choice = $response.choices[0]
if ($choice.finish_reason -cne "stop") {
    throw "Qwen did not finish the answer (finish_reason='$($choice.finish_reason)', completion_tokens=$($response.usage.completion_tokens), requested_max_tokens=2048)."
}
$answer = $choice.message.content
if ($choice.message.tool_calls -or $answer -isnot [string] -or [string]::IsNullOrWhiteSpace($answer)) {
    throw "Qwen returned no plain-text answer."
}
if ($Stats) {
    $hasUsage = ($null -ne $response.usage)
    $ptok = if ($hasUsage -and $null -ne $response.usage.prompt_tokens) { [int64]$response.usage.prompt_tokens } else { 0 }
    $ctok = if ($hasUsage -and $null -ne $response.usage.completion_tokens) { [int64]$response.usage.completion_tokens } else { 0 }
    $wallMs = [int64]$sw.ElapsedMilliseconds
    $tps = if ($hasUsage -and $ctok -gt 0 -and $wallMs -gt 0) { [math]::Round(($ctok * 1000.0) / $wallMs, 1) } else { 0.0 }
    Write-AaiTelemetryFooter -Telemetry ([pscustomobject]@{
        usage_available   = $hasUsage
        prompt_tokens     = $ptok
        completion_tokens = $ctok
        wall_ms           = $wallMs
        tok_per_sec       = $tps
        tool_wall_ms      = 0
    }) -Attempts @()
}
return (Format-SafeAnsiSgr -Text $answer -Enable $wantAnsi)
