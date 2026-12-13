# Phone-friendly aai wrapper for iOS Shortcuts ("Run Script Over SSH").
# Reads prompt from -Prompt or stdin (zero shell-quoting issues with pipes/quotes/newlines).
# Calls Invoke-LocalLLM.ps1 (never -AllowExec). If EXL3/aai is down or errors, falls back cleanly
# to Invoke-PhoneRecall.ps1 (no-GPU MongoDB vault lookup) unless -NoFallback is passed.

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Prompt = "",
    [ValidateSet("technical", "personal")]
    [string]$Scope = "technical",
    [string]$ThreadId = "iphone",
    [switch]$NoFallback
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Prompt) -and [Console]::IsInputRedirected) {
    $Prompt = [Console]::In.ReadToEnd()
}
$Prompt = ($Prompt ?? "").Trim()
if ([string]::IsNullOrWhiteSpace($Prompt)) {
    throw "No prompt provided. Pass -Prompt or pipe text via stdin."
}

if ([string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
    $userToken = [Environment]::GetEnvironmentVariable("GODBRAIN_API_TOKEN", "User")
    if (-not [string]::IsNullOrWhiteSpace($userToken)) {
        $env:GODBRAIN_API_TOKEN = $userToken
    }
}

$aaiScript = Join-Path $PSScriptRoot "Invoke-LocalLLM.ps1"
$recallScript = Join-Path $PSScriptRoot "Invoke-PhoneRecall.ps1"

try {
    $answer = & $aaiScript -Prompt $Prompt -Scope $Scope -ThreadId $ThreadId
    Write-Output $answer
} catch {
    $errMsg = $_.Exception.Message
    if ($NoFallback) {
        throw
    }
    Write-Output "[Model unavailable: $errMsg]"
    Write-Output "[Falling back to MongoDB vault recall]"
    Write-Output ""
    try {
        & $recallScript -Query $Prompt -Scope $Scope
    } catch {
        Write-Output "[Vault recall also failed: $($_.Exception.Message)]"
        exit 1
    }
}
