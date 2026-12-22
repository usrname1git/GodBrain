# Deterministic winget App-Pack installer with pre-install diff and rollback.
# Writes restore.json BEFORE installing; rollback ONLY uninstalls newly_installed packages.
# Refuses WinPE (MiniNT). Validates exact package IDs against catalog / strict regex.

[CmdletBinding()]
param(
    [string]$Profile = "sre-essentials",
    [string[]]$PackageIds = @(),
    [string]$ImportProfile = "",
    [string]$ExportProfile = "",
    [string]$Restore = "",
    [Alias("T", "Test")]
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Reclaim11Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$invBoot = Join-Path $script:Reclaim11Here "inventory.ps1"
if (Test-Path -LiteralPath $invBoot) { . $invBoot }

function Test-Reclaim11AppPackageId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    [bool]($Id -cmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{1,127}$')
}

function Get-Reclaim11AppsCatalog {
    param([string]$Root = "")
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Get-Reclaim11Root }
    $path = Join-Path $Root "apps.json"
    if (-not (Test-Path -LiteralPath $path)) {
        $parent = Split-Path -Parent $Root
        if ($parent -and (Test-Path -LiteralPath (Join-Path $parent "apps.json"))) {
            $path = Join-Path $parent "apps.json"
        } elseif (Test-Path -LiteralPath (Join-Path $Root "godbrain_core\reclaim11\apps.json")) {
            $path = Join-Path $Root "godbrain_core\reclaim11\apps.json"
        } else {
            throw "Get-Reclaim11AppsCatalog: missing apps.json under $Root"
        }
    }
    Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Find-Reclaim11Winget {
    $candidates = @()
    if ($env:LOCALAPPDATA) {
        $candidates += (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\winget.exe")
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }
    $null
}

function Invoke-Reclaim11Winget {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $WingetPath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    [pscustomobject]@{
        exit_code = [int]$code
        output    = (($output | ForEach-Object { [string]$_ }) -join "`n")
    }
}

function Test-Reclaim11AppInstalled {
    param(
        [Parameter(Mandatory)][string]$WingetPath,
        [Parameter(Mandatory)][string]$PackageId
    )
    if (-not (Test-Reclaim11AppPackageId -Id $PackageId)) {
        throw "Invalid package id: $PackageId"
    }
    $res = Invoke-Reclaim11Winget -WingetPath $WingetPath -Arguments @(
        "list", "--exact", "--id", $PackageId, "--source", "winget", "--accept-source-agreements"
    )
    if ($res.exit_code -ne 0) { return $false }
    [bool]($res.output -match [regex]::Escape($PackageId))
}

function Resolve-Reclaim11AppSelection {
    param(
        [string]$Profile = "",
        [string[]]$PackageIds = @(),
        [string]$ImportProfile = "",
        [string]$Root = ""
    )
    $cat = Get-Reclaim11AppsCatalog -Root $Root
    $selected = New-Object System.Collections.Generic.List[string]
    $seen = @{}

    if (-not [string]::IsNullOrWhiteSpace($ImportProfile)) {
        if (-not (Test-Path -LiteralPath $ImportProfile)) {
            throw "ImportProfile not found: $ImportProfile"
        }
        $imported = Get-Content -LiteralPath $ImportProfile -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $imported.PSObject.Properties["packages"] -or @($imported.packages).Count -eq 0) {
            throw "ImportProfile missing non-empty packages array: $ImportProfile"
        }
        foreach ($id in @($imported.packages)) {
            $s = [string]$id
            if (-not (Test-Reclaim11AppPackageId -Id $s)) {
                throw "Invalid package id in imported profile: $s"
            }
            if (-not $seen.ContainsKey($s)) { $seen[$s] = $true; [void]$selected.Add($s) }
        }
    } elseif (@($PackageIds).Count -gt 0) {
        foreach ($id in @($PackageIds)) {
            $s = [string]$id
            if (-not (Test-Reclaim11AppPackageId -Id $s)) {
                throw "Invalid package id: $s"
            }
            if (-not $seen.ContainsKey($s)) { $seen[$s] = $true; [void]$selected.Add($s) }
        }
    } else {
        $profName = if ([string]::IsNullOrWhiteSpace($Profile)) { "sre-essentials" } else { $Profile }
        $prop = $cat.profiles.PSObject.Properties[$profName]
        if ($null -eq $prop) {
            throw "Unknown app profile: $profName"
        }
        foreach ($id in @($prop.Value)) {
            $s = [string]$id
            if (-not (Test-Reclaim11AppPackageId -Id $s)) {
                throw "Invalid catalog package id: $s"
            }
            if (-not $seen.ContainsKey($s)) { $seen[$s] = $true; [void]$selected.Add($s) }
        }
    }

    @($selected)
}

function Export-Reclaim11AppsProfile {
    param(
        [Parameter(Mandatory)][string]$OutPath,
        [string]$Name = "custom",
        [Parameter(Mandatory)][string[]]$PackageIds
    )
    $clean = @()
    foreach ($id in @($PackageIds)) {
        $s = [string]$id
        if (-not (Test-Reclaim11AppPackageId -Id $s)) {
            throw "Cannot export invalid package id: $s"
        }
        if ($clean -notcontains $s) { $clean += $s }
    }
    $doc = [pscustomobject]@{
        id       = "reclaim11-apps-profile-v1"
        name     = $Name
        at       = [datetime]::UtcNow.ToString("o")
        source   = "winget"
        packages = @($clean)
    }
    $dir = Split-Path -Parent $OutPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    ($doc | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $OutPath -Encoding UTF8
    $doc
}

function Write-Reclaim11AppsManifest {
    param($Manifest, [string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    ($Manifest | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Invoke-Reclaim11AppsPack {
    param(
        [string]$Profile = "sre-essentials",
        [string[]]$PackageIds = @(),
        [string]$ImportProfile = "",
        [string]$Root = "",
        [switch]$WhatIf
    )
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $script:Reclaim11Here }
    $pe = Test-Reclaim11PeHost
    if ($pe -and -not $WhatIf) {
        throw "Refuse: WinPE (MiniNT). App-Pack install is in-Windows only."
    }

    $winget = Find-Reclaim11Winget
    $selected = @(Resolve-Reclaim11AppSelection -Profile $Profile -PackageIds $PackageIds -ImportProfile $ImportProfile -Root $Root)

    $alreadyPresent = @()
    $toInstall = @()
    if ($winget) {
        foreach ($id in $selected) {
            if (Test-Reclaim11AppInstalled -WingetPath $winget -PackageId $id) {
                $alreadyPresent += $id
            } else {
                $toInstall += $id
            }
        }
    } else {
        $toInstall = @($selected)
    }

    $checks = @(
        (New-Reclaim11Check -Name "winpe" -Ok (-not $pe) -Detail $(if ($pe) { "MiniNT would refuse" } else { "not WinPE" })),
        (New-Reclaim11Check -Name "winget" -Ok ([bool]$winget) -Detail $(if ($winget) { $winget } else { "winget.exe missing" })),
        (New-Reclaim11Check -Name "selection" -Ok ($selected.Count -gt 0) -Detail ("selected={0} already={1} install={2}" -f $selected.Count, $alreadyPresent.Count, $toInstall.Count))
    )
    $refuse = ""
    if ($pe) { $refuse = "WinPE (MiniNT)" }
    elseif (-not $winget) { $refuse = "winget.exe not found" }
    elseif ($selected.Count -eq 0) { $refuse = "no packages selected" }

    $stamp = New-Reclaim11BackupStamp
    $backupRoot = Join-Path $env:SystemDrive.TrimEnd("\") ("reclaim11\backup\" + $stamp)
    $manPath = Join-Path $backupRoot "restore.json"

    $would = @()
    foreach ($id in $alreadyPresent) { $would += ("keep already-installed {0}" -f $id) }
    foreach ($id in $toInstall) { $would += ("winget install --exact --id {0} --source winget --silent" -f $id) }

    $manifest = [pscustomobject]@{
        id              = "reclaim11-apps-v1"
        at              = [datetime]::UtcNow.ToString("o")
        profile         = $(if ($ImportProfile) { "import:$ImportProfile" } elseif (@($PackageIds).Count -gt 0) { "custom" } else { $Profile })
        selected        = @($selected)
        already_present = @($alreadyPresent)
        planned_install = @($toInstall)
        newly_installed = @()
        backup_root     = $backupRoot
        note            = "Restore with pwsh -File apps_pack.ps1 -Restore restore.json. Only newly_installed packages are uninstalled on rollback; pre-existing apps are preserved."
    }

    if ($WhatIf) {
        $manifest | Add-Member -NotePropertyName what_if -NotePropertyValue $true
        $manifest | Add-Member -NotePropertyName mutate -NotePropertyValue $false
        $manifest | Add-Member -NotePropertyName checks -NotePropertyValue $checks
        $manifest | Add-Member -NotePropertyName would -NotePropertyValue $would
        $manifest | Add-Member -NotePropertyName would_refuse -NotePropertyValue $refuse
        $manifest | Add-Member -NotePropertyName manifest_path -NotePropertyValue $manPath
        return $manifest
    }
    if ($refuse) { throw ("Refuse: {0}" -f $refuse) }

    $manifest | Add-Member -NotePropertyName what_if -NotePropertyValue $false
    $manifest | Add-Member -NotePropertyName mutate -NotePropertyValue $true
    $manifest | Add-Member -NotePropertyName manifest_path -NotePropertyValue $manPath
    $manifest | Add-Member -NotePropertyName applied -NotePropertyValue @()
    $manifest | Add-Member -NotePropertyName failed -NotePropertyValue @()
    Write-Reclaim11AppsManifest -Manifest $manifest -Path $manPath

    $newly = @()
    $applied = @()
    $failed = @()
    foreach ($id in $toInstall) {
        try {
            $res = Invoke-Reclaim11Winget -WingetPath $winget -Arguments @(
                "install", "--exact", "--id", $id, "--source", "winget",
                "--silent", "--accept-package-agreements", "--accept-source-agreements"
            )
            if ($res.exit_code -ne 0) {
                throw ("winget exit {0}: {1}" -f $res.exit_code, $res.output)
            }
            $newly += $id
            $applied += ("install:{0}" -f $id)
        } catch {
            $failed += ("install:{0}:{1}" -f $id, $_.Exception.Message)
        }
        $manifest.newly_installed = @($newly)
        $manifest.applied = @($applied)
        $manifest.failed = @($failed)
        Write-Reclaim11AppsManifest -Manifest $manifest -Path $manPath
    }
    $manifest
}

function Restore-Reclaim11AppsBackup {
    param([string]$Manifest)
    if (-not (Test-Path -LiteralPath $Manifest)) {
        throw "Restore-Reclaim11AppsBackup: missing $Manifest"
    }
    $m = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$m.id -notlike "reclaim11-apps*") {
        throw "Restore-Reclaim11AppsBackup: not an apps manifest"
    }
    if (Test-Reclaim11PeHost) {
        throw "Refuse: WinPE (MiniNT). App-Pack restore is in-Windows only."
    }
    $winget = Find-Reclaim11Winget
    $targets = @($m.newly_installed)
    if ($targets.Count -eq 0) {
        return [pscustomobject]@{
            manifest = $Manifest
            restored = @()
            failed   = @()
        }
    }
    if (-not $winget) {
        throw "Restore-Reclaim11AppsBackup: winget.exe not found"
    }
    $restored = @()
    $failed = @()
    foreach ($rawId in $targets) {
        $id = [string]$rawId
        if (-not (Test-Reclaim11AppPackageId -Id $id)) {
            $failed += ("uninstall:{0} invalid package id in manifest" -f $id)
            continue
        }
        try {
            $res = Invoke-Reclaim11Winget -WingetPath $winget -Arguments @(
                "uninstall", "--exact", "--id", $id, "--silent", "--accept-source-agreements"
            )
            if ($res.exit_code -ne 0) {
                throw ("winget exit {0}: {1}" -f $res.exit_code, $res.output)
            }
            $restored += ("uninstall:{0}" -f $id)
        } catch {
            $failed += ("uninstall:{0} {1}" -f $id, $_.Exception.Message)
        }
    }
    [pscustomobject]@{
        manifest = $Manifest
        restored = @($restored)
        failed   = @($failed)
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    if ($Restore) {
        $res = Restore-Reclaim11AppsBackup -Manifest $Restore
        $res | ConvertTo-Json -Depth 6
        if (@($res.failed).Count -gt 0) { exit 1 }
        return
    }
    if ($ExportProfile) {
        $ids = @(Resolve-Reclaim11AppSelection -Profile $Profile -PackageIds $PackageIds -ImportProfile $ImportProfile -Root $script:Reclaim11Here)
        $doc = Export-Reclaim11AppsProfile -OutPath $ExportProfile -Name $Profile -PackageIds $ids
        $doc | ConvertTo-Json -Depth 6
        return
    }
    $plan = Invoke-Reclaim11AppsPack -Profile $Profile -PackageIds $PackageIds -ImportProfile $ImportProfile -Root $script:Reclaim11Here -WhatIf:$WhatIf
    $plan | ConvertTo-Json -Depth 8
}
