# Model- and harness-agnostic client helpers for GodBrain's loopback /api/exec boundary.
# Source from any shell or agent: . .\scripts\GodBrain-PrivExec.ps1

function Invoke-GodBrainPrivRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet("Get", "Post")][string]$Method = "Post",
        [hashtable]$Payload = $null,
        [int]$TimeoutSec = 310
    )
    $headers = @{}
    if ($Method -eq "Post") {
        if ([string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
            throw "GodBrain /api/exec writes require GODBRAIN_API_TOKEN in this process."
        }
        $headers.Authorization = "Bearer " + $env:GODBRAIN_API_TOKEN
    }
    $params = @{
        Uri = "http://127.0.0.1:8083$Path"
        Method = $Method
        Headers = $headers
        TimeoutSec = $TimeoutSec
        ErrorAction = "Stop"
    }
    if ($Method -eq "Post") {
        $params.ContentType = "application/json; charset=utf-8"
        $params.Body = [Text.Encoding]::UTF8.GetBytes((($Payload ?? @{}) | ConvertTo-Json -Depth 8 -Compress))
    }
    try {
        return Invoke-RestMethod @params
    } catch {
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            try { return ($_.ErrorDetails.Message | ConvertFrom-Json) } catch {}
            throw "GodBrain $Path failed: $($_.ErrorDetails.Message)"
        }
        throw
    }
}

function Get-GodBrainExecStatus {
    return Invoke-GodBrainPrivRequest -Path "/api/exec/status" -Method Get -TimeoutSec 15
}

function Grant-GodBrainLease {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("admin", "ti")][string]$Privilege,
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Reasoning,
        [ValidateRange(1, 240)][int]$Minutes = 0,
        [ValidateRange(1, 500)][int]$MaxRuns = 0,
        [string]$Caller = ""
    )
    $body = @{
        action = "grant"
        privilege = $Privilege
        reasoning = $Reasoning
    }
    if ($Minutes -gt 0) { $body.minutes = $Minutes }
    if ($MaxRuns -gt 0) { $body.max_runs = $MaxRuns }
    if (-not [string]::IsNullOrWhiteSpace($Caller)) { $body.caller = $Caller }
    return Invoke-GodBrainPrivRequest -Path "/api/exec/lease" -Method Post -Payload $body -TimeoutSec 15
}

function Revoke-GodBrainLease {
    param([string]$LeaseId = "")
    $body = @{ action = "revoke" }
    if (-not [string]::IsNullOrWhiteSpace($LeaseId)) { $body.lease_id = $LeaseId }
    return Invoke-GodBrainPrivRequest -Path "/api/exec/lease" -Method Post -Payload $body -TimeoutSec 15
}

function Invoke-GodBrainExec {
    param(
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Command,
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Reasoning,
        [ValidateSet("user", "admin", "ti")][string]$Privilege = "user",
        [ValidateSet("pwsh", "cmd")][string]$Shell = "pwsh",
        [string]$Caller = "powershell",
        [ValidateRange(1000, 300000)][int]$TimeoutMs = 60000
    )
    $body = @{
        command = $Command
        privilege = $Privilege
        shell = $Shell
        reasoning = $Reasoning
        caller = $Caller
        timeout_ms = $TimeoutMs
    }
    return Invoke-GodBrainPrivRequest -Path "/api/exec" -Method Post -Payload $body -TimeoutSec ([int][Math]::Ceiling($TimeoutMs / 1000.0) + 15)
}

function Approve-GodBrainTicket {
    param(
        [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$TicketId,
        [string]$Sha256 = ""
    )
    $body = @{ action = "approve"; ticket_id = $TicketId }
    if (-not [string]::IsNullOrWhiteSpace($Sha256)) { $body.sha256 = $Sha256 }
    return Invoke-GodBrainPrivRequest -Path "/api/exec/approve" -Method Post -Payload $body
}

function Reject-GodBrainTicket {
    param([Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$TicketId)
    return Invoke-GodBrainPrivRequest -Path "/api/exec/approve" -Method Post -Payload @{
        action = "reject"
        ticket_id = $TicketId
    } -TimeoutSec 15
}
