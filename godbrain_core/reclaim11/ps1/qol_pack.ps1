# Anti-OEM bloat + Windows 11 QoL pack + Desk Palette launcher helper.
# Typed restore.json backup before write; -WhatIf dry-run; full rollback via Restore-Reclaim11QolBackup.
# Refuses WinPE (MiniNT). Never touches BFE, mpssvc, Defender, or Windows Update.

[CmdletBinding()]
param(
    [string]$Restore = "",
    [Alias("T", "Test")]
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Reclaim11Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$invBoot = Join-Path $script:Reclaim11Here "inventory.ps1"
if (Test-Path -LiteralPath $invBoot) { . $invBoot }

$script:QolRegBake = @(
    @{
        Path   = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
        Name   = "DisableWpbtExecution"
        Wanted = 1  # Block BIOS WPBT from silently injecting OEM bloatware (Armoury Crate, MSI Center, etc.)
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"
        Name   = "DisableWindowsConsumerFeatures"
        Wanted = 1
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI"
        Name   = "DisableAIDataAnalysis"
        Wanted = 1  # Disable Windows Recall / AI snapshot indexing
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot"
        Name   = "TurnOffWindowsCopilot"
        Wanted = 1
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "EnableActivityFeed"
        Wanted = 0
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "PublishUserActivities"
        Wanted = 0
    },
    @{
        Path   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"
        Name   = "UploadUserActivities"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings"
        Name   = "TaskbarEndTask"
        Wanted = 1  # Enable End Task directly on taskbar right-click
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "LaunchTo"
        Wanted = 1  # Open File Explorer to This PC instead of Home
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "ShowSyncProviderNotifications"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "Start_IrisRecommendations"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        Name   = "Start_AccountNotifications"
        Wanted = 0
    },
    @{
        Path   = "HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
        Name   = "SoftLandingEnabled"
        Wanted = 0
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
    foreach ($row in $script:QolRegBake) {
        $regs += New-Reclaim11RegistryWrite -Path $row.Path -Name $row.Name -Wanted $row.Wanted
    }

    $stamp = New-Reclaim11BackupStamp
    $backupRoot = Join-Path $env:SystemDrive.TrimEnd("\") ("reclaim11\backup\" + $stamp)
    $manPath = Join-Path $backupRoot "restore.json"
    $would = @()
    foreach ($x in $regs) {
        $would += ("reg {0} {1} {2}->{3}" -f $x.path, $x.name, $x.before, $x.wanted)
    }

    $checks = @(
        (New-Reclaim11Check -Name "admin" -Ok $admin -Detail "HKLM policies require admin"),
        (New-Reclaim11Check -Name "winpe" -Ok (-not $pe) -Detail $(if ($pe) { "MiniNT would refuse" } else { "not WinPE" }))
    )
    $refuse = ""
    if ($pe) { $refuse = "WinPE (MiniNT)" }
    elseif (-not $admin) { $refuse = "needs elevation" }

    $manifest = [pscustomobject]@{
        id          = "reclaim11-qol-v1"
        at          = [datetime]::UtcNow.ToString("o")
        registry    = @($regs)
        backup_root = $backupRoot
        note        = "Restore with pwsh -File qol_pack.ps1 -Restore restore.json. Anti-OEM WPBT, Windows AI/Recall/Copilot off, Activity Feed off, Taskbar End Task, Explorer This PC/ads off. Reversible."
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
            Set-Reclaim11RegistryDword -Path $x.path -Name $x.name -Value ([int]$x.wanted)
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
            $action = Restore-Reclaim11RegistryWrite -Row $x
            $restored += ("{0}:{1}:{2}" -f $action, $x.path, $x.name)
        } catch {
            $failed += ("reg:{0}:{1} {2}" -f $x.path, $x.name, $_.Exception.Message)
        }
    }
    [pscustomobject]@{
        manifest = $Manifest
        restored = $restored
        failed   = $failed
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
    $plan = Invoke-Reclaim11QolPack -Root $script:Reclaim11Here -WhatIf:$WhatIf
    $plan | ConvertTo-Json -Depth 8
}
