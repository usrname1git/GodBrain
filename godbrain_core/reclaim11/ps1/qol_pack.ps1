# Anti-OEM bloat + Windows 11 QoL pack v2 + System Restore Point + Desk Palette launcher.
# Typed restore.json backup before write; -WhatIf dry-run; full rollback via Restore-Reclaim11QolBackup.
# Refuses WinPE (MiniNT). Never touches BFE, mpssvc, Defender, or Windows Update.

[CmdletBinding()]
param(
    [string]$Restore = "",
    [switch]$CreateRestorePoint,
    [string]$RestorePointDescription = "Reclaim11 Pre-Tune Checkpoint",
    [Alias("T", "Test")]
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Reclaim11Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$invBoot = Join-Path $script:Reclaim11Here "inventory.ps1"
if (Test-Path -LiteralPath $invBoot) { . $invBoot }

$script:QolClassicCtxClsid = "HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}"
$script:QolClassicCtxInproc = "$script:QolClassicCtxClsid\InprocServer32"

$script:QolRegBake = @(
    @{
        Path   = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
        Name   = "DisableWpbtExecution"
        Kind   = "DWord"
        Wanted = 1  # Block BIOS WPBT from silently injecting OEM bloatware (Armoury Crate, MSI Center, etc.)
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"
        Name   = "DisableWindowsConsumerFeatures"
        Kind   = "DWord"
        Wanted = 1
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI"
        Name   = "DisableAIDataAnalysis"
        Kind   = "DWord"
        Wanted = 1  # Disable Windows Recall / AI snapshot indexing
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot"
        Name   = "TurnOffWindowsCopilot"
        Kind   = "DWord"
        Wanted = 1
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "EnableActivityFeed"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "PublishUserActivities"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "UploadUserActivities"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings"
        Name   = "TaskbarEndTask"
        Kind   = "DWord"
        Wanted = 1  # Enable End Task directly on taskbar right-click
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "LaunchTo"
        Kind   = "DWord"
        Wanted = 1  # Open File Explorer to This PC instead of Home
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "HideFileExt"
        Kind   = "DWord"
        Wanted = 0  # Show known file extensions
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "ShowSyncProviderNotifications"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "Start_IrisRecommendations"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "Start_AccountNotifications"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer"
        Name   = "ShowRecent"
        Kind   = "DWord"
        Wanted = 0  # Remove Recent files clutter from Explorer Home/Quick Access
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer"
        Name   = "ShowFrequent"
        Kind   = "DWord"
        Wanted = 0  # Remove Frequent folders clutter from Explorer Home/Quick Access
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer"
        Name   = "ShowCloudFilesInQuickAccess"
        Kind   = "DWord"
        Wanted = 0  # Keep OneDrive/cloud promos out of Quick Access
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
        Name   = "SoftLandingEnabled"
        Kind   = "DWord"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell"
        Name   = "FolderType"
        Kind   = "String"
        Wanted = "NotSpecified"  # Disable Explorer automatic folder-type sniffing lag
    },
    @{
        Path   = $script:QolClassicCtxInproc
        Name   = ""
        Kind   = "String"
        Wanted = ""  # Classic Windows 10 right-click context menu (reversible key cleanup)
    },
    @{
        Path   = "HKCU:\Control Panel\Accessibility\StickyKeys"
        Name   = "Flags"
        Kind   = "String"
        Wanted = "506"  # Disable 5x-Shift Sticky Keys popup nag
    },
    @{
        Path   = "HKCU:\Control Panel\Accessibility\Keyboard Response"
        Name   = "Flags"
        Kind   = "String"
        Wanted = "122"  # Disable 8s-Right-Shift Filter Keys popup nag
    }
)

function Test-Reclaim11QolPeHost {
    Test-Reclaim11PeHost
}

function Write-Reclaim11QolManifest {
    param($Manifest, [string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    ($Manifest | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Get-Reclaim11QolCreatedKeyChain {
    param([string]$Path)
    # Track absent leaf (and parent CLSID for classic context menu) so rollback leaves zero empty shells.
    $chain = @()
    $probe = Get-Reclaim11RegistryKey -Path $Path
    if ($null -ne $probe) {
        $probe.Dispose()
        return $chain
    }
    if ($Path -ieq $script:QolClassicCtxInproc) {
        $parent = Get-Reclaim11RegistryKey -Path $script:QolClassicCtxClsid
        if ($null -eq $parent) {
            $chain += $script:QolClassicCtxClsid
        } else {
            $parent.Dispose()
        }
    }
    $chain += $Path
    $chain
}

function New-Reclaim11RestorePoint {
    param(
        [string]$Description = "Reclaim11 Pre-Tune Checkpoint",
        [switch]$WhatIf
    )
    $pe = Test-Reclaim11QolPeHost
    $admin = $false
    if (Get-Command Test-Reclaim11Admin -ErrorAction SilentlyContinue) {
        $admin = Test-Reclaim11Admin
    }
    $refuse = ""
    if ($pe) { $refuse = "WinPE (MiniNT)" }
    elseif (-not $admin) { $refuse = "needs elevation" }
    elseif ([string]::IsNullOrWhiteSpace($Description)) { $refuse = "empty description" }

    $cmd = Get-Command Checkpoint-Computer -ErrorAction SilentlyContinue
    $checks = @(
        (New-Reclaim11Check -Name "admin" -Ok $admin -Detail "Checkpoint-Computer requires admin"),
        (New-Reclaim11Check -Name "winpe" -Ok (-not $pe) -Detail $(if ($pe) { "MiniNT would refuse" } else { "not WinPE" })),
        (New-Reclaim11Check -Name "checkpoint_cmd" -Ok ($null -ne $cmd) -Detail $(if ($cmd) { "Checkpoint-Computer available" } else { "Checkpoint-Computer missing" }))
    )

    if ($WhatIf) {
        return [pscustomobject]@{
            id           = "reclaim11-restorepoint-v1"
            at           = [datetime]::UtcNow.ToString("o")
            what_if      = $true
            mutate       = $false
            description  = $Description
            checks       = $checks
            would_refuse = $(if ($refuse) { $refuse } elseif ($null -eq $cmd) { "Checkpoint-Computer unavailable" } else { "" })
            would        = @("Checkpoint-Computer -Description `"$Description`" -RestorePointType MODIFY_SETTINGS")
        }
    }
    if ($refuse) { throw ("Refuse: {0}" -f $refuse) }
    if ($null -eq $cmd) { throw "Refuse: Checkpoint-Computer cmdlet unavailable on this host." }

    Checkpoint-Computer -Description $Description -RestorePointType "MODIFY_SETTINGS" -ErrorAction Stop
    [pscustomobject]@{
        id          = "reclaim11-restorepoint-v1"
        at          = [datetime]::UtcNow.ToString("o")
        what_if     = $false
        mutate      = $true
        created     = $true
        description = $Description
    }
}

function Invoke-Reclaim11QolPack {
    param(
        [string]$Root = "",
        [switch]$WhatIf
    )
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $script:Reclaim11Here }
    $pe = Test-Reclaim11QolPeHost
    if ($pe -and -not $WhatIf) {
        throw "Refuse: WinPE (MiniNT). QoL pack is in-Windows only."
    }
    $admin = $false
    if (Get-Command Test-Reclaim11Admin -ErrorAction SilentlyContinue) {
        $admin = Test-Reclaim11Admin
    }

    $regs = @()
    $createdKeys = @()
    $seenCreated = @{}
    foreach ($row in $script:QolRegBake) {
        $kind = if ($row.ContainsKey("Kind")) { [string]$row.Kind } else { "DWord" }
        $before = Get-Reclaim11RegistrySnapshot -Path $row.Path -Name $row.Name
        $regs += [pscustomobject]@{
            path            = [string]$row.Path
            name            = [string]$row.Name
            before          = $before.value
            before_snapshot = $before
            wanted          = $row.Wanted
            wanted_kind     = $kind
            binding         = $null
        }
        foreach ($ck in @(Get-Reclaim11QolCreatedKeyChain -Path $row.Path)) {
            if (-not $seenCreated.ContainsKey($ck)) {
                $seenCreated[$ck] = $true
                $createdKeys += [pscustomobject]@{ path = $ck }
            }
        }
    }

    $stamp = New-Reclaim11BackupStamp
    $backupRoot = Join-Path $env:SystemDrive.TrimEnd("\") ("reclaim11\backup\" + $stamp)
    $manPath = Join-Path $backupRoot "restore.json"
    $would = @()
    foreach ($x in $regs) {
        $label = if ([string]::IsNullOrEmpty($x.name)) { "(Default)" } else { $x.name }
        $would += ("reg {0} {1} ({2}) {3}->{4}" -f $x.path, $label, $x.wanted_kind, $x.before, $x.wanted)
    }

    $checks = @(
        (New-Reclaim11Check -Name "admin" -Ok $admin -Detail "HKLM policies require admin"),
        (New-Reclaim11Check -Name "winpe" -Ok (-not $pe) -Detail $(if ($pe) { "MiniNT would refuse" } else { "not WinPE" }))
    )
    $refuse = ""
    if ($pe) { $refuse = "WinPE (MiniNT)" }
    elseif (-not $admin) { $refuse = "needs elevation" }

    $manifest = [pscustomobject]@{
        id           = "reclaim11-qol-v2"
        at           = [datetime]::UtcNow.ToString("o")
        registry     = @($regs)
        created_keys = @($createdKeys)
        backup_root  = $backupRoot
        note         = "Restore with pwsh -File qol_pack.ps1 -Restore restore.json. Anti-OEM WPBT, Windows AI/Recall/Copilot off, Activity Feed off, Classic W10 context menu, Explorer This PC/no folder-sniffing/no Recent-Frequent/file extensions, Taskbar End Task, Sticky/Filter Keys nag off. Reversible."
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
    Write-Reclaim11QolManifest -Manifest $manifest -Path $manPath

    $applied = @()
    $failed = @()
    foreach ($x in $regs) {
        try {
            $wantedKind = if ($x.PSObject.Properties["wanted_kind"] -and $x.wanted_kind) { [string]$x.wanted_kind } else { "DWord" }
            $snap = [pscustomobject]@{
                exists = $true
                kind   = $wantedKind
                value  = $(if ($wantedKind -eq "DWord") { [int]$x.wanted } else { [string]$x.wanted })
            }
            Set-Reclaim11RegistrySnapshot -Path $x.path -Name $x.name -Snapshot $snap
            $applied += ("reg:{0}:{1}" -f $x.path, $x.name)
        } catch {
            $failed += ("reg:{0}:{1}:{2}" -f $x.path, $x.name, $_.Exception.Message)
        }
    }
    $manifest | Add-Member -NotePropertyName applied -NotePropertyValue $applied
    $manifest | Add-Member -NotePropertyName failed -NotePropertyValue $failed
    Write-Reclaim11QolManifest -Manifest $manifest -Path $manPath
    $manifest
}

function Restore-Reclaim11QolBackup {
    param([string]$Manifest)
    if (-not (Test-Path -LiteralPath $Manifest)) {
        throw "Restore-Reclaim11QolBackup: missing $Manifest"
    }
    $m = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$m.id -notlike "reclaim11-qol*") {
        throw "Restore-Reclaim11QolBackup: not a qol manifest"
    }
    if (Test-Reclaim11QolPeHost) {
        throw "Refuse: WinPE (MiniNT). QoL restore is in-Windows only."
    }
    $restored = @()
    $failed = @()
    foreach ($x in @($m.registry)) {
        try {
            Restore-Reclaim11RegistryWrite -Row $x
            $restored += ("reg:{0}:{1}" -f $x.path, $x.name)
        } catch {
            $failed += ("reg:{0}:{1} {2}" -f $x.path, $x.name, $_.Exception.Message)
        }
    }
    if ($m.PSObject.Properties["created_keys"] -and $failed.Count -eq 0) {
        foreach ($entry in @($m.created_keys | Sort-Object { ([string]$_.path).Length } -Descending)) {
            $p = [string]$entry.path
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            try {
                $key = Get-Reclaim11RegistryKey -Path $p
                if ($null -eq $key) { continue }
                try {
                    $empty = ($key.GetValueNames().Count -eq 0) -and ($key.GetSubKeyNames().Count -eq 0)
                } finally {
                    $key.Dispose()
                }
                if (-not $empty) { continue }
                Remove-Item -LiteralPath $p -ErrorAction Stop
                $restored += ("empty-key:{0}" -f $p)
            } catch {
                $failed += ("empty-key:{0} {1}" -f $p, $_.Exception.Message)
            }
        }
    }
    [pscustomobject]@{
        manifest = $Manifest
        restored = @($restored)
        failed   = @($failed)
    }
}

function Find-Reclaim11DeskPalette {
    param([string]$Root = "")
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Get-Reclaim11Root }
    $candidates = @(
        (Join-Path $Root "desk-palette.exe"),
        (Join-Path $Root "tools\desk-palette.exe"),
        (Join-Path $Root "..\..\build\cpp_tools\Release\desk-palette.exe"),
        (Join-Path $Root "..\..\build\cpp_tools\desk-palette.exe"),
        (Join-Path $Root "..\..\godbrain_core\cpp_tools\desk-palette.exe")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    $null
}

function Start-Reclaim11DeskPalette {
    param(
        [string]$Root = "",
        [switch]$WhatIf
    )
    $exe = Find-Reclaim11DeskPalette -Root $Root
    if ($WhatIf) {
        return [pscustomobject]@{
            what_if   = $true
            mutate    = $false
            found     = [bool](-not [string]::IsNullOrWhiteSpace($exe))
            exe_path  = $exe
            would     = $(if ($exe) { @("launch $exe (Alt+Space 0-VRAM Win32 search)") } else { @("missing desk-palette.exe; build with .\scripts\Build-DeskPalette.ps1") })
        }
    }
    if ([string]::IsNullOrWhiteSpace($exe)) {
        throw "desk-palette.exe not found next to Reclaim11 or in build\cpp_tools. Build it first with .\scripts\Build-DeskPalette.ps1."
    }
    Start-Process -FilePath $exe -WindowStyle Hidden
    [pscustomobject]@{
        what_if  = $false
        launched = $true
        exe_path = $exe
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    if ($Restore) {
        $res = Restore-Reclaim11QolBackup -Manifest $Restore
        $res | ConvertTo-Json -Depth 6
        if (@($res.failed).Count -gt 0) { exit 1 }
        return
    }
    if ($CreateRestorePoint) {
        $rp = New-Reclaim11RestorePoint -Description $RestorePointDescription -WhatIf:$WhatIf
        $rp | ConvertTo-Json -Depth 6
        return
    }
    $plan = Invoke-Reclaim11QolPack -Root $script:Reclaim11Here -WhatIf:$WhatIf
    $plan | ConvertTo-Json -Depth 8
}
