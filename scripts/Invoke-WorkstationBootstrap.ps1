<#
.SYNOPSIS
    Safe, reversible, idempotent Windows Workstation Bootstrapper ("Fresh-PC / Brother Pack").
    Installs portable developer/media tools, applies official Brave ADMX debloat policies,
    sets High Performance power plan, configures clean reversible HKCU UI/privacy defaults,
    and wires a productive PowerShell $PROFILE — with ZERO service deletions and full rollback receipts.

.EXAMPLE
    .\scripts\Invoke-WorkstationBootstrap.ps1 -Plan
    .\scripts\Invoke-WorkstationBootstrap.ps1 -Apply -Components @('SafeUiTweaks','ProfilePack')
    .\scripts\Invoke-WorkstationBootstrap.ps1 -Gui
#>

[CmdletBinding()]
param(
    [switch]$Plan,
    [switch]$Apply,
    [switch]$Gui,
    [ValidateSet('PortablePwsh','Everything','Ffmpeg','YtDlp','DeskPalette','BravePolicy','PowerPlan','SafeUiTweaks','ProfilePack')]
    [string[]]$Components = @('PortablePwsh','Everything','Ffmpeg','YtDlp','DeskPalette','BravePolicy','PowerPlan','SafeUiTweaks','ProfilePack'),
    [string]$BackupRoot = "C:\Temp\Backup",
    [string]$RepoRoot = (Split-Path $PSScriptRoot -Parent),
    [string]$ProfilePath = $PROFILE,
    [string]$SafeUiRegistryRoot = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:ComponentMeta = [ordered]@{
    PortablePwsh = @{
        Title       = "Portable PowerShell 7 (C:\pwsh)"
        Description = "Downloads official Windows x64 ZIP, verifies SHA-256, backs up existing C:\pwsh, ensures single User PATH entry."
        NeedsAdmin  = $false
    }
    Everything = @{
        Title       = "Voidtools Everything + es.exe CLI (C:\Tools\Everything)"
        Description = "Portable 0-VRAM NTFS instant file search + es.exe CLI + User PATH."
        NeedsAdmin  = $true
    }
    Ffmpeg = @{
        Title       = "Portable FFmpeg + FFprobe (C:\Tools\ffmpeg)"
        Description = "Static Windows x64 FFmpeg/FFprobe binaries + User PATH (no installer bloat)."
        NeedsAdmin  = $false
    }
    YtDlp = @{
        Title       = "Portable yt-dlp (C:\Tools\yt-dlp)"
        Description = "Latest official yt-dlp.exe standalone binary + User PATH."
        NeedsAdmin  = $false
    }
    DeskPalette = @{
        Title       = "GodBrain Desk Palette (Alt+Space, 0.0 MB VRAM)"
        Description = "Installs/starts native Win32/GDI launcher (desk-palette.exe) + optional logon shortcut."
        NeedsAdmin  = $false
    }
    BravePolicy = @{
        Title       = "Brave 23 Official ADMX Debloat Policies (HKLM)"
        Description = "Strips Wallet, Rewards, Leo AI, VPN, News, Talk, Tor & telemetry via official policies (backs up existing key first)."
        NeedsAdmin  = $true
    }
    PowerPlan = @{
        Title       = "High Performance Power Plan"
        Description = "Activates Windows High Performance power scheme and records previous GUID for instant rollback."
        NeedsAdmin  = $false
    }
    SafeUiTweaks = @{
        Title       = "Safe Windows UI & Privacy Defaults (Reversible HKCU)"
        Description = "Show file extensions & hidden files, dark mode, disable Start Bing search/widgets/tips (zero service deletions)."
        NeedsAdmin  = $false
    }
    ProfilePack = @{
        Title       = "PowerShell Profile Productivity Pack"
        Description = "Idempotent marker block in `$PROFILE adding ytdl, ffcut, fftrim, and es helpers (backs up existing profile)."
        NeedsAdmin  = $false
    }
}

function Test-IsAdministrator {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Add-UserPathEntryOnce([string]$Dir) {
    $norm = $Dir.Trim().TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($norm)) { return $false }
    $cur = [Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @($cur -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($p in $parts) {
        if ($p.Trim().TrimEnd('\') -ieq $norm) { return $false }
    }
    [Environment]::SetEnvironmentVariable("Path", (($parts + $norm) -join ';'), "User")
    return $true
}

function Get-BootstrapPlan([string[]]$Selected) {
    $isAdmin = Test-IsAdministrator
    $steps = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($id in $Selected) {
        $m = $script:ComponentMeta[$id]
        $status = switch ($id) {
            'PortablePwsh' { if (Test-Path -LiteralPath 'C:\pwsh\pwsh.exe' -PathType Leaf) { 'installed' } else { 'will_install' } }
            'Everything'   { if (Test-Path -LiteralPath 'C:\Tools\Everything\es.exe' -PathType Leaf) { 'installed' } else { 'will_install' } }
            'Ffmpeg'       { if (Test-Path -LiteralPath 'C:\Tools\ffmpeg\ffmpeg.exe' -PathType Leaf) { 'installed' } else { 'will_install' } }
            'YtDlp'        { if ((Get-Command yt-dlp.exe -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath 'C:\Tools\yt-dlp\yt-dlp.exe' -PathType Leaf)) { 'installed' } else { 'will_install' } }
            'DeskPalette'  { if (Test-Path -LiteralPath (Join-Path $RepoRoot 'godbrain_core\cpp_tools\desk-palette.exe') -PathType Leaf) { 'ready' } else { 'needs_build_or_release' } }
            'BravePolicy'  { if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave') { 'will_update_with_backup' } else { 'will_create' } }
            'PowerPlan'    { 'will_activate_high_perf' }
            'SafeUiTweaks' { 'will_apply_hkcu_with_backup' }
            'ProfilePack'  { 'will_update_idempotent_block' }
        }
        $steps.Add(@{
            id          = $id
            title       = $m.Title
            description = $m.Description
            needs_admin = [bool]$m.NeedsAdmin
            can_run     = (-not $m.NeedsAdmin) -or $isAdmin
            status      = $status
        })
    }
    return [pscustomobject]@{
        schema_version = 1
        mode           = 'plan'
        is_admin       = $isAdmin
        backup_root    = $BackupRoot
        steps          = @($steps)
    }
}

function Set-RegistryValueWithBackup {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Value,
        [ValidateSet('DWord', 'String')][string]$Type = 'DWord',
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[hashtable]]$RollbackList
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
    $prevProp = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    $hadPrev = ($null -ne $prevProp -and $null -ne $prevProp.PSObject.Properties[$Name])
    $RollbackList.Add(@{
        path     = $Path
        name     = $Name
        existed  = $hadPrev
        previous = if ($hadPrev) { $prevProp.$Name } else { $null }
        type     = $Type
    })
    New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}

function Restore-BootstrapRegistryRollback([array]$RollbackList) {
    foreach ($entry in $RollbackList) {
        if ($entry.existed) {
            if (-not (Test-Path -LiteralPath $entry.path)) { New-Item -Path $entry.path -Force | Out-Null }
            New-ItemProperty -LiteralPath $entry.path -Name $entry.name -Value $entry.previous -PropertyType $entry.type -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $entry.path -Name $entry.name -ErrorAction SilentlyContinue
        }
    }
}

function Install-SafeUiTweaks([string]$Root, [System.Collections.Generic.List[hashtable]]$RollbackList) {
    $adv = Join-Path $Root "Explorer\Advanced"
    $search = Join-Path $Root "Search"
    $theme = Join-Path $Root "Themes\Personalize"
    $cdm = Join-Path $Root "ContentDeliveryManager"

    Set-RegistryValueWithBackup -Path $adv -Name "HideFileExt" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $adv -Name "Hidden" -Value 1 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $adv -Name "TaskbarDa" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $adv -Name "TaskbarMn" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $adv -Name "ShowSyncProviderNotifications" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $search -Name "BingSearchEnabled" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $theme -Name "AppsUseLightTheme" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $theme -Name "SystemUsesLightTheme" -Value 0 -Type DWord -RollbackList $RollbackList
    Set-RegistryValueWithBackup -Path $cdm -Name "SubscribedContent-338389Enabled" -Value 0 -Type DWord -RollbackList $RollbackList
    return "Applied 9 reversible HKCU UI/privacy defaults under $Root"
}

function Install-BraveAdmxPolicies([System.Collections.Generic.List[hashtable]]$RollbackList) {
    if (-not (Test-IsAdministrator)) { throw "BravePolicy requires Administrator rights (HKLM)." }
    $base = "HKLM:\SOFTWARE\Policies\BraveSoftware\Brave"
    $policies = [ordered]@{
        BraveRewardsDisabled               = 1
        BraveWalletDisabled                = 1
        BraveVPNDisabled                   = 1
        BraveAIChatEnabled                 = 0
        BraveNewsDisabled                  = 1
        BraveTalkDisabled                  = 1
        TorDisabled                        = 1
        MetricsReportingEnabled            = 0
        UrlKeyedAnonymizedDataCollectionEnabled = 0
        FeedbackSurveysEnabled             = 0
        DefaultNotificationsSetting        = 2
        PasswordManagerEnabled             = 0
        AutofillCreditCardEnabled          = 0
        PaymentMethodQueryEnabled          = 0
        BackgroundModeEnabled              = 0
        ShoppingListEnabled                = 0
        PromotionsEnabled                  = 0
        DefaultGeolocationSetting          = 2
        WebRtcIPHandling                   = "disable_non_proxied_udp"
        DnsOverHttpsMode                   = "automatic"
        BlockThirdPartyCookies             = 1
        HardwareAccelerationModeEnabled    = 1
    }
    foreach ($kv in $policies.GetEnumerator()) {
        $t = if ($kv.Value -is [string]) { 'String' } else { 'DWord' }
        Set-RegistryValueWithBackup -Path $base -Name $kv.Key -Value $kv.Value -Type $t -RollbackList $RollbackList
    }
    return "Applied $($policies.Count) official Brave ADMX policies under $base"
}

function Install-ProfilePack([string]$TargetProfile, [string]$BackupDir) {
    $dir = Split-Path $TargetProfile -Parent
    if ($dir) { [void][IO.Directory]::CreateDirectory($dir) }
    $existing = if (Test-Path -LiteralPath $TargetProfile -PathType Leaf) {
        Get-Content -LiteralPath $TargetProfile -Raw
    } else { "" }
    if ($existing) {
        [IO.File]::WriteAllText((Join-Path $BackupDir "profile.backup.ps1"), $existing, [Text.UTF8Encoding]::new($false))
    }
    $begin = "# >>> GODBRAIN BOOTSTRAP START >>>"
    $end = "# <<< GODBRAIN BOOTSTRAP END <<<"
    $mediaPath = (Join-Path $RepoRoot "scripts\Media-Tools.ps1").Replace("'", "''")
    $block = @(
        $begin
        "if (Test-Path -LiteralPath '$mediaPath' -PathType Leaf) { . '$mediaPath' }"
        "if (Test-Path -LiteralPath 'C:\Tools\Everything\es.exe' -PathType Leaf) { Set-Alias -Name es -Value 'C:\Tools\Everything\es.exe' -ErrorAction SilentlyContinue }"
        $end
    ) -join "`r`n"

    $updated = if ($existing -match [regex]::Escape($begin)) {
        [regex]::Replace($existing, "(?s)$([regex]::Escape($begin)).*?$([regex]::Escape($end))", [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $block })
    } else {
        if ([string]::IsNullOrWhiteSpace($existing)) { $block + "`r`n" }
        else { $existing.TrimEnd() + "`r`n`r`n" + $block + "`r`n" }
    }
    [IO.File]::WriteAllText($TargetProfile, $updated, [Text.UTF8Encoding]::new($false))
    return "Updated $TargetProfile idempotently (backup saved if file existed)."
}

function Install-PortableTool([string]$Id, [string]$BackupDir) {
    switch ($Id) {
        'PortablePwsh' {
            if (Test-Path -LiteralPath 'C:\pwsh\pwsh.exe' -PathType Leaf) {
                [void](Add-UserPathEntryOnce 'C:\pwsh')
                return "C:\pwsh\pwsh.exe already present; verified single User PATH entry."
            }
            $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/PowerShell/PowerShell/releases/latest" -Headers @{ "User-Agent" = "GodBrainBootstrap/1.0" } -TimeoutSec 20
            $zipAsset = @($rel.assets | Where-Object { $_.name -match '^PowerShell-\d+\.\d+\.\d+-win-x64\.zip$' } | Select-Object -First 1)[0]
            $hashAsset = @($rel.assets | Where-Object { $_.name -eq 'hashes.sha256' } | Select-Object -First 1)[0]
            if (-not $zipAsset -or -not $hashAsset) { throw "Could not locate official PowerShell win-x64 ZIP or hashes.sha256." }
            $stage = Join-Path $BackupDir ("pwsh-stage-" + [guid]::NewGuid().ToString("N"))
            [void][IO.Directory]::CreateDirectory($stage)
            try {
                $zipPath = Join-Path $stage $zipAsset.name
                $hashPath = Join-Path $stage "hashes.sha256"
                Invoke-WebRequest -Uri $zipAsset.browser_download_url -OutFile $zipPath -TimeoutSec 120
                Invoke-WebRequest -Uri $hashAsset.browser_download_url -OutFile $hashPath -TimeoutSec 30
                $expectedLine = (Get-Content -LiteralPath $hashPath | Where-Object { $_ -like "*$($zipAsset.name)*" } | Select-Object -First 1)
                $expectedHash = ($expectedLine -replace '[^\x20-\x7E]', '').Trim().Split(' ')[0]
                $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
                if ([string]::IsNullOrWhiteSpace($expectedHash) -or $actualHash -ine $expectedHash) {
                    throw "SHA-256 mismatch for $($zipAsset.name): expected=$expectedHash actual=$actualHash"
                }
                $extractDir = Join-Path $stage "extracted"
                Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
                $verCheck = & (Join-Path $extractDir "pwsh.exe") -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
                if ($LASTEXITCODE -or [string]::IsNullOrWhiteSpace($verCheck)) { throw "Staged pwsh.exe failed version check." }
                if (Test-Path -LiteralPath 'C:\pwsh') {
                    Move-Item -LiteralPath 'C:\pwsh' -Destination (Join-Path $BackupDir 'pwsh-prev')
                }
                Move-Item -LiteralPath $extractDir -Destination 'C:\pwsh'
                [void](Add-UserPathEntryOnce 'C:\pwsh')
                return "Installed verified portable PowerShell $verCheck to C:\pwsh (SHA-256 verified)."
            } finally {
                Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        'Everything' {
            $dest = 'C:\Tools\Everything'
            if (Test-Path -LiteralPath "$dest\es.exe" -PathType Leaf) {
                [void](Add-UserPathEntryOnce $dest)
                return "Everything + es.exe already installed at $dest."
            }
            $stage = Join-Path $env:TEMP ("ev-stage-" + [guid]::NewGuid().ToString("N"))
            [void][IO.Directory]::CreateDirectory($stage); [void][IO.Directory]::CreateDirectory($dest)
            try {
                $evZip = Join-Path $stage "Everything-1.4.1.1032.x64.zip"
                $shaFile = Join-Path $stage "Everything-1.4.1.1032.sha256"
                $esZip = Join-Path $stage "ES-1.1.1.40.x64.zip"
                Invoke-WebRequest -Uri "https://www.voidtools.com/Everything-1.4.1.1032.x64.zip" -OutFile $evZip -TimeoutSec 60
                Invoke-WebRequest -Uri "https://www.voidtools.com/Everything-1.4.1.1032.sha256" -OutFile $shaFile -TimeoutSec 30
                Invoke-WebRequest -Uri "https://www.voidtools.com/ES-1.1.1.40.x64.zip" -OutFile $esZip -TimeoutSec 60
                $expected = ((Get-Content -LiteralPath $shaFile | Where-Object { $_ -match 'Everything-1\.4\.1\.1032\.x64\.zip$' } | Select-Object -First 1) -split '\s+')[0]
                $actual = (Get-FileHash -LiteralPath $evZip -Algorithm SHA256).Hash
                if ($actual -ine $expected) { throw "SHA-256 mismatch for Everything ZIP." }
                Expand-Archive -LiteralPath $evZip -DestinationPath $dest -Force
                Expand-Archive -LiteralPath $esZip -DestinationPath $dest -Force
                if (Test-IsAdministrator) {
                    & "$dest\Everything.exe" -install-service
                    Start-Service Everything -ErrorAction SilentlyContinue
                }
                Start-Process -FilePath "$dest\Everything.exe" -ArgumentList "-startup"
                [void](Add-UserPathEntryOnce $dest)
                return "Installed SHA-256 verified Everything + es.exe into $dest."
            } finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        }
        'Ffmpeg' {
            $dest = 'C:\Tools\ffmpeg'
            if (Test-Path -LiteralPath "$dest\ffmpeg.exe" -PathType Leaf) {
                [void](Add-UserPathEntryOnce $dest)
                return "FFmpeg already installed at $dest."
            }
            $stage = Join-Path $env:TEMP ("ffmpeg-stage-" + [guid]::NewGuid().ToString("N"))
            [void][IO.Directory]::CreateDirectory($stage); [void][IO.Directory]::CreateDirectory($dest)
            try {
                $zip = Join-Path $stage "ffmpeg.zip"
                Invoke-WebRequest -Uri "https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip" -OutFile $zip -TimeoutSec 180
                Expand-Archive -LiteralPath $zip -DestinationPath $stage -Force
                foreach ($bin in @('ffmpeg.exe', 'ffprobe.exe')) {
                    $found = Get-ChildItem -Path $stage -Filter $bin -Recurse -File | Select-Object -First 1
                    if (-not $found) { throw "Missing $bin in downloaded archive." }
                    Copy-Item -LiteralPath $found.FullName -Destination (Join-Path $dest $bin) -Force
                }
                [void](Add-UserPathEntryOnce $dest)
                return "Installed portable FFmpeg + FFprobe into $dest."
            } finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        }
        'YtDlp' {
            $dest = 'C:\Tools\yt-dlp'
            if ((Get-Command yt-dlp.exe -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath "$dest\yt-dlp.exe" -PathType Leaf)) {
                if (Test-Path -LiteralPath "$dest\yt-dlp.exe" -PathType Leaf) { [void](Add-UserPathEntryOnce $dest) }
                return "yt-dlp already installed."
            }
            [void][IO.Directory]::CreateDirectory($dest)
            Invoke-WebRequest -Uri "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe" -OutFile "$dest\yt-dlp.exe" -TimeoutSec 90
            [void](Add-UserPathEntryOnce $dest)
            return "Installed portable yt-dlp.exe into $dest."
        }
        'DeskPalette' {
            $exe = Join-Path $RepoRoot 'godbrain_core\cpp_tools\desk-palette.exe'
            if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
                $buildScript = Join-Path $RepoRoot 'scripts\Build-DeskPalette.ps1'
                if (Test-Path -LiteralPath $buildScript -PathType Leaf) {
                    & $buildScript -RepoRoot $RepoRoot | Out-Null
                } else {
                    throw "desk-palette.exe not built and Build-DeskPalette.ps1 missing."
                }
            }
            if (-not (Get-Process -Name 'desk-palette' -ErrorAction SilentlyContinue)) {
                Start-Process -FilePath $exe
            }
            return "Desk Palette ready and running (Alt+Space, 0.0 MB VRAM)."
        }
        'PowerPlan' {
            $prevLine = (& powercfg.exe /getactivescheme) -join " "
            $prevGuid = if ($prevLine -match '([0-9a-fA-F-]{36})') { $Matches[1] } else { "" }
            [IO.File]::WriteAllText((Join-Path $BackupDir "powerplan-previous.txt"), $prevGuid, [Text.UTF8Encoding]::new($false))
            & powercfg.exe /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) {
                return "Activated High Performance power plan (previous GUID saved: $prevGuid)."
            }
            $dupOut = (& powercfg.exe /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1) -join " "
            if ($LASTEXITCODE -ne 0 -or $dupOut -notmatch '([0-9a-fA-F-]{36})') {
                throw "Could not activate High Performance or duplicate Ultimate Performance power scheme: $dupOut"
            }
            $newGuid = $Matches[1]
            & powercfg.exe /setactive $newGuid 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Duplicated Ultimate Performance scheme $newGuid but activation failed (exit $LASTEXITCODE)."
            }
            return "Activated Ultimate Performance power plan $newGuid (previous GUID saved: $prevGuid)."
        }
    }
}

function Invoke-BootstrapApply([string[]]$Selected, [scriptblock]$OnLog = $null) {
    $stamp = (Get-Date -Format "yyyyMMdd-HHmmss") + "-" + [guid]::NewGuid().ToString("N").Substring(0, 6)
    $backupDir = Join-Path $BackupRoot "WorkstationBootstrap-$stamp"
    [void][IO.Directory]::CreateDirectory($backupDir)
    $rollback = [System.Collections.Generic.List[hashtable]]::new()
    $results = [System.Collections.Generic.List[hashtable]]::new()

    foreach ($id in $Selected) {
        if ($OnLog) { & $OnLog "[RUN] $id..." }
        try {
            $msg = switch ($id) {
                'SafeUiTweaks' { Install-SafeUiTweaks -Root $SafeUiRegistryRoot -RollbackList $rollback }
                'BravePolicy'  { Install-BraveAdmxPolicies -RollbackList $rollback }
                'ProfilePack'  { Install-ProfilePack -TargetProfile $ProfilePath -BackupDir $backupDir }
                default        { Install-PortableTool -Id $id -BackupDir $backupDir }
            }
            $results.Add(@{ id = $id; ok = $true; detail = $msg })
            if ($OnLog) { & $OnLog "[OK]  ${id}: $msg" }
        } catch {
            $err = $_.Exception.Message
            $results.Add(@{ id = $id; ok = $false; detail = $err })
            if ($OnLog) { & $OnLog "[ERR] ${id}: $err" }
        }
    }

    $receipt = [ordered]@{
        schema_version    = 1
        created_at        = (Get-Date).ToUniversalTime().ToString("o")
        backup_dir        = $backupDir
        registry_rollback = @($rollback)
        results           = @($results)
    }
    [IO.File]::WriteAllText((Join-Path $backupDir "rollback.json"), ($receipt | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    return [pscustomobject]$receipt
}

function Show-BootstrapGui {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $bg = [Drawing.Color]::FromArgb(10, 17, 28)
    $panel = [Drawing.Color]::FromArgb(18, 32, 51)
    $field = [Drawing.Color]::FromArgb(7, 13, 22)
    $ink = [Drawing.Color]::FromArgb(244, 246, 248)
    $mute = [Drawing.Color]::FromArgb(143, 164, 196)
    $accent = [Drawing.Color]::FromArgb(191, 10, 48)

    $form = [Windows.Forms.Form]::new()
    $form.Text = "Autom8edIT Workstation Bootstrapper (Safe & Reversible)"
    $form.ClientSize = [Drawing.Size]::new(640, 560)
    $form.StartPosition = "CenterScreen"
    $form.BackColor = $bg
    $form.ForeColor = $ink
    $form.Font = [Drawing.Font]::new("Segoe UI", 9.5)

    $head = [Windows.Forms.Label]::new()
    $head.Text = "Workstation Bootstrapper — One-Click Fresh PC Pack"
    $head.Font = [Drawing.Font]::new("Segoe UI", 13, [Drawing.FontStyle]::Bold)
    $head.Location = [Drawing.Point]::new(20, 16)
    $head.AutoSize = $true
    $form.Controls.Add($head)

    $sub = [Windows.Forms.Label]::new()
    $sub.Text = "Portable tools + official policies + reversible HKCU defaults. Zero service deletions; backups saved under C:\Temp\Backup."
    $sub.ForeColor = $mute
    $sub.Location = [Drawing.Point]::new(20, 46)
    $sub.Size = [Drawing.Size]::new(600, 34)
    $form.Controls.Add($sub)

    $boxes = [ordered]@{}
    $y = 88
    foreach ($kv in $script:ComponentMeta.GetEnumerator()) {
        $cb = [Windows.Forms.CheckBox]::new()
        $tag = if ($kv.Value.NeedsAdmin) { " [Admin]" } else { "" }
        $cb.Text = "$($kv.Value.Title)$tag"
        $cb.Checked = ($kv.Key -in $Components)
        $cb.ForeColor = $ink
        $cb.BackColor = $bg
        $cb.Location = [Drawing.Point]::new(20, $y)
        $cb.Size = [Drawing.Size]::new(600, 24)
        $form.Controls.Add($cb)
        $boxes[$kv.Key] = $cb
        $y += 26
    }

    $log = [Windows.Forms.TextBox]::new()
    $log.Multiline = $true
    $log.ReadOnly = $true
    $log.ScrollBars = "Vertical"
    $log.BackColor = $field
    $log.ForeColor = $ink
    $log.Font = [Drawing.Font]::new("Consolas", 9)
    $log.Location = [Drawing.Point]::new(20, 372)
    $log.Size = [Drawing.Size]::new(600, 170)
    $log.Text = "Select components and click Preview Plan or Apply Selected.`r`n"
    $form.Controls.Add($log)

    $btnPlan = [Windows.Forms.Button]::new()
    $btnPlan.Text = "Preview Plan"
    $btnPlan.FlatStyle = "Flat"; $btnPlan.FlatAppearance.BorderSize = 0
    $btnPlan.BackColor = $panel; $btnPlan.ForeColor = $ink
    $btnPlan.Location = [Drawing.Point]::new(380, 334); $btnPlan.Size = [Drawing.Size]::new(114, 28)
    $btnPlan.Add_Click({
        $sel = @($boxes.Keys | Where-Object { $boxes[$_].Checked })
        $p = Get-BootstrapPlan $sel
        $log.Clear()
        $log.AppendText("Admin=$($p.is_admin) | BackupRoot=$($p.backup_root)`r`n")
        foreach ($s in $p.steps) {
            $log.AppendText(" - [$($s.status)] $($s.id): $($s.title) (can_run=$($s.can_run))`r`n")
        }
    })
    $form.Controls.Add($btnPlan)

    $btnApply = [Windows.Forms.Button]::new()
    $btnApply.Text = "Apply Selected"
    $btnApply.FlatStyle = "Flat"; $btnApply.FlatAppearance.BorderSize = 0
    $btnApply.BackColor = $accent; $btnApply.ForeColor = [Drawing.Color]::White
    $btnApply.Location = [Drawing.Point]::new(502, 334); $btnApply.Size = [Drawing.Size]::new(118, 28)
    $btnApply.Add_Click({
        $sel = @($boxes.Keys | Where-Object { $boxes[$_].Checked })
        if ($sel.Count -eq 0) { $log.AppendText("Select at least one component.`r`n"); return }
        $btnApply.Enabled = $false; $btnPlan.Enabled = $false
        try {
            $rec = Invoke-BootstrapApply -Selected $sel -OnLog {
                param($line)
                $log.AppendText("$line`r`n")
                [Windows.Forms.Application]::DoEvents()
            }
            $log.AppendText("Done. Rollback receipt: $($rec.backup_dir)\rollback.json`r`n")
        } finally { $btnApply.Enabled = $true; $btnPlan.Enabled = $true }
    })
    $form.Controls.Add($btnApply)

    [void]$form.ShowDialog()
    $form.Dispose()
}

if ($Plan) {
    Get-BootstrapPlan $Components | ConvertTo-Json -Depth 5
    exit 0
}
if ($Apply) {
    $receipt = Invoke-BootstrapApply -Selected $Components
    $receipt | ConvertTo-Json -Depth 6
    exit 0
}
Show-BootstrapGui
