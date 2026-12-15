[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptPath = Join-Path $PSScriptRoot "Invoke-WorkstationBootstrap.ps1"
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("gb-bootstrap-test-" + [guid]::NewGuid().ToString("N"))
$regTestRoot = "HKCU:\Software\GodBrainBootstrapTest-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
[void][IO.Directory]::CreateDirectory($tmp)

try {
    # 1. Dry-run -Plan must be read-only and return structured JSON for all 9 components.
    $planJson = (& $scriptPath -Plan) -join "`n"
    $plan = $planJson | ConvertFrom-Json
    if ($plan.schema_version -ne 1 -or $plan.mode -ne 'plan' -or $plan.steps.Count -ne 9) {
        throw "Unexpected -Plan payload: count=$($plan.steps.Count)"
    }

    # 2. Isolated Apply + Rollback test on temporary HKCU key and temp $PROFILE file (zero host impact).
    $fakeProfile = Join-Path $tmp "Microsoft.PowerShell_profile.ps1"
    [IO.File]::WriteAllText($fakeProfile, "# existing user line`r`nSet-Alias ll Get-ChildItem`r`n", [Text.UTF8Encoding]::new($false))

    # Seed one pre-existing HKCU value to verify rollback restores exact prior value and deletes newly added ones.
    $advTest = Join-Path $regTestRoot "Explorer\Advanced"
    New-Item -Path $advTest -Force | Out-Null
    New-ItemProperty -Path $advTest -Name "HideFileExt" -Value 1 -PropertyType DWord -Force | Out-Null

    $applyRaw = (& $scriptPath -Apply `
        -Components @('SafeUiTweaks', 'ProfilePack') `
        -BackupRoot $tmp `
        -ProfilePath $fakeProfile `
        -SafeUiRegistryRoot $regTestRoot) -join "`n"
    $receipt = $applyRaw | ConvertFrom-Json
    if (@($receipt.results | Where-Object { -not $_.ok }).Count -ne 0) {
        throw "Isolated apply reported failures: $($receipt.results | ConvertTo-Json -Compress)"
    }
    if ((Get-ItemProperty -LiteralPath $advTest -Name "HideFileExt").HideFileExt -ne 0) {
        throw "SafeUiTweaks did not set HideFileExt=0"
    }
    $profText = Get-Content -LiteralPath $fakeProfile -Raw
    if ($profText -notmatch 'existing user line' -or $profText -notmatch 'GODBRAIN BOOTSTRAP START') {
        throw "ProfilePack did not preserve existing content or add marker block."
    }

    # Second ProfilePack run must be idempotent (exactly one start marker).
    & $scriptPath -Apply -Components @('ProfilePack') -BackupRoot $tmp -ProfilePath $fakeProfile | Out-Null
    $profText2 = Get-Content -LiteralPath $fakeProfile -Raw
    if (([regex]::Matches($profText2, 'GODBRAIN BOOTSTRAP START')).Count -ne 1) {
        throw "ProfilePack duplicated its marker block on re-run."
    }

    # Verify rollback receipt restores HideFileExt=1 and removes newly created keys cleanly.
    $savedRollback = Get-Content -LiteralPath (Join-Path $receipt.backup_dir "rollback.json") -Raw | ConvertFrom-Json
    foreach ($entry in $savedRollback.registry_rollback) {
        if ($entry.existed) {
            New-ItemProperty -LiteralPath $entry.path -Name $entry.name -Value $entry.previous -PropertyType $entry.type -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $entry.path -Name $entry.name -ErrorAction SilentlyContinue
        }
    }
    if ((Get-ItemProperty -LiteralPath $advTest -Name "HideFileExt").HideFileExt -ne 1) {
        throw "Rollback did not restore original HideFileExt=1"
    }
    if ($null -ne (Get-ItemProperty -LiteralPath $advTest -Name "Hidden" -ErrorAction SilentlyContinue)) {
        throw "Rollback did not remove newly added Hidden value"
    }

    Write-Output "PASS: WorkstationBootstrap -Plan, isolated HKCU apply + rollback restore, and idempotent `$PROFILE pack."
} finally {
    if (Test-Path -LiteralPath $regTestRoot) { Remove-Item -LiteralPath $regTestRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
