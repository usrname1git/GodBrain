# Phone-friendly MongoDB vault recall (no GPU, never starts a model).
# Reads query from -Query or stdin (for iOS Shortcuts "Run Script Over SSH" with Input = Provided Input).
# Formats verified Golden Records + full Research/Discussion hits cleanly for a mobile screen.

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Query = "",
    [ValidateSet("technical", "personal")]
    [string]$Scope = "technical",
    [int]$MaxResearch = 5,
    [int]$MaxCharsPerRecord = 1500,
    [string]$KernelUrl = "http://127.0.0.1:8083"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Query) -and [Console]::IsInputRedirected) {
    $Query = [Console]::In.ReadToEnd()
}
$Query = ($Query ?? "").Trim()
if ([string]::IsNullOrWhiteSpace($Query)) {
    throw "No query provided. Pass -Query or pipe text via stdin."
}

$token = $env:GODBRAIN_API_TOKEN
if ([string]::IsNullOrWhiteSpace($token)) {
    $token = [Environment]::GetEnvironmentVariable("GODBRAIN_API_TOKEN", "User")
}
if ([string]::IsNullOrWhiteSpace($token)) {
    throw "GODBRAIN_API_TOKEN is not set in process or User environment."
}

$body = @{
    query     = $Query
    scope     = $Scope
    thread_id = "iphone-recall"
} | ConvertTo-Json -Compress

try {
    $resp = Invoke-RestMethod -Uri "$KernelUrl/api/context" -Method Post `
        -Headers @{ Authorization = "Bearer $token" } `
        -ContentType "application/json; charset=utf-8" `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
        -TimeoutSec 15 -ErrorAction Stop
} catch {
    $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
    throw "Vault recall failed: $detail"
}

$lines = [System.Collections.Generic.List[string]]::new()
$foundAny = $false

# 1. Verified Golden Records (technical scope)
if ($resp.PSObject.Properties.Name -contains "verified_manual" -and
    $resp.verified_manual -is [string] -and
    -not [string]::IsNullOrWhiteSpace($resp.verified_manual) -and
    $resp.verified_manual.Trim() -ne "no_matches") {
    $foundAny = $true
    $lines.Add("=== VERIFIED GOLDEN RECORDS ===")
    $lines.Add($resp.verified_manual.Trim())
    $lines.Add("")
}

# 2. Research shelf hits (untrusted working research)
$researchRecs = @()
if ($resp.PSObject.Properties.Name -contains "research" -and $resp.research -and
    $resp.research.PSObject.Properties.Name -contains "records") {
    $researchRecs = @($resp.research.records | Select-Object -First $MaxResearch)
}
if ($researchRecs.Count -gt 0) {
    $foundAny = $true
    $lines.Add("=== RESEARCH ($($researchRecs.Count) hit$(if ($researchRecs.Count -ne 1) {'s'})) ===")
    $idx = 1
    foreach ($rec in $researchRecs) {
        $title = if ($rec.PSObject.Properties.Name -contains "title" -and $rec.title) { [string]$rec.title } else { "(untitled)" }
        $created = if ($rec.PSObject.Properties.Name -contains "created_at" -and $rec.created_at) { [string]$rec.created_at } else { "" }
        $text = if ($rec.PSObject.Properties.Name -contains "text" -and $rec.text) { ([string]$rec.text).Trim() } else { "" }
        if ($text.Length -gt $MaxCharsPerRecord) {
            $text = $text.Substring(0, $MaxCharsPerRecord).TrimEnd() + " ..."
        }
        $header = if ($created) { "[$idx] $title ($created)" } else { "[$idx] $title" }
        $lines.Add($header)
        if ($text) { $lines.Add($text) }
        $lines.Add("")
        $idx++
    }
}

# 3. Discussion hits (only if no verified/research hits, or as brief tail)
$discRecs = @()
if ($resp.PSObject.Properties.Name -contains "discussion" -and $resp.discussion -and
    $resp.discussion.PSObject.Properties.Name -contains "records") {
    $discRecs = @($resp.discussion.records | Select-Object -First 3)
}
if (-not $foundAny -and $discRecs.Count -gt 0) {
    $foundAny = $true
    $lines.Add("=== DISCUSSION ($($discRecs.Count)) ===")
    foreach ($rec in $discRecs) {
        $speaker = if ($rec.PSObject.Properties.Name -contains "speaker" -and $rec.speaker) { [string]$rec.speaker } else { "turn" }
        $text = if ($rec.PSObject.Properties.Name -contains "text" -and $rec.text) { ([string]$rec.text).Trim() } else { "" }
        if ($text.Length -gt 600) { $text = $text.Substring(0, 600).TrimEnd() + " ..." }
        $lines.Add("[$speaker] $text")
        $lines.Add("")
    }
}

if (-not $foundAny) {
    Write-Output "No vault matches for: $Query"
} else {
    Write-Output ($lines -join "`n").TrimEnd()
}
