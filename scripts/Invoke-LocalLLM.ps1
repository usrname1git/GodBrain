[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Prompt,
    [string]$SystemPrompt = "You are a helpful, concise local assistant. For shell questions, give the exact command first, then at most a few sentences explaining it. Do not repeat the question or add unrelated alternatives.",
    [ValidateSet("technical", "personal")][string]$Scope = "technical",
    [switch]$NoSharedMemory,
    [switch]$AllowExec,
    [switch]$Gpu,
    [switch]$Ansi,
    [ValidatePattern('^[A-Za-z0-9._:-]{1,128}$')][string]$ThreadId = "desk"
)

$ErrorActionPreference = "Stop"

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
$response = Invoke-RestMethod -Uri "$uri/v1/chat/completions" -Method Post `
    -ContentType "application/json; charset=utf-8" -Body $body -TimeoutSec 180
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
return (Format-SafeAnsiSgr -Text $answer -Enable $wantAnsi)
