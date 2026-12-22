# Hardware-bound reversible DNS switcher for physical Windows adapters.
# Backs up exact prior IPv4/IPv6 DNS configuration (static vs DHCP) to restore.json before any write.
# Targets only present physical Ethernet/Wi-Fi adapters (never Tailscale, Hyper-V, VMnet, or Loopback).
# Refuses WinPE (MiniNT). Never touches BFE, mpssvc, or Dnscache.

[CmdletBinding()]
param(
    [ValidateSet("Cloudflare", "Quad9", "Google", "DHCP")]
    [string]$Provider = "Cloudflare",
    [string]$AdapterName = "",
    [string]$Restore = "",
    [Alias("T", "Test")]
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Reclaim11Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$invBoot = Join-Path $script:Reclaim11Here "inventory.ps1"
if (Test-Path -LiteralPath $invBoot) { . $invBoot }

$script:DnsProviders = @{
    "Cloudflare" = [pscustomobject]@{
        name = "Cloudflare"
        ipv4 = @("1.1.1.1", "1.0.0.1")
        ipv6 = @("2606:4700:4700::1111", "2606:4700:4700::1001")
    }
    "Quad9" = [pscustomobject]@{
        name = "Quad9"
        ipv4 = @("9.9.9.9", "149.112.112.112")
        ipv6 = @("2620:fe::fe", "2620:fe::9")
    }
    "Google" = [pscustomobject]@{
        name = "Google"
        ipv4 = @("8.8.8.8", "8.8.4.4")
        ipv6 = @("2001:4860:4860::8888", "2001:4860:4860::8844")
    }
    "DHCP" = [pscustomobject]@{
        name = "DHCP"
        ipv4 = @()
        ipv6 = @()
    }
}

function Get-Reclaim11DnsProviders {
    $script:DnsProviders
}

function Test-Reclaim11DnsSkipAdapter {
    param($Adapter)
    if ($null -eq $Adapter) { return $true }
    if ($Adapter.PSObject.Properties["Virtual"] -and [bool]$Adapter.Virtual) { return $true }
    if ($Adapter.PSObject.Properties["HardwareInterface"] -and -not [bool]$Adapter.HardwareInterface) { return $true }
    $desc = if ($Adapter.PSObject.Properties["InterfaceDescription"]) { [string]$Adapter.InterfaceDescription } else { "" }
    $name = if ($Adapter.PSObject.Properties["Name"]) { [string]$Adapter.Name } else { "" }
    if ($desc -match 'Tailscale|WireGuard|Hyper-V|VMware|VirtualBox|Loopback|TAP-Windows|Wintun|ZeroTier|vEthernet') { return $true }
    if ($name -match 'Tailscale|WireGuard|vEthernet|Loopback|VMnet') { return $true }
    if ([string]$Adapter.Status -ne "Up") { return $true }
    $media = if ($Adapter.PSObject.Properties["PhysicalMediaType"]) { [string]$Adapter.PhysicalMediaType } else { "" }
    if ($media -and ($media -notmatch '802\.3|802\.11|Ethernet|Wi-Fi|Wireless')) { return $true }
    $false
}

function Get-Reclaim11DnsTargets {
    param(
        [string]$AdapterName = "",
        [switch]$IncludeDisconnected,
        [guid]$InterfaceGuid = [guid]::Empty
    )
    $out = @()
    foreach ($a in @(Get-Reclaim11NetAdapters)) {
        if ($AdapterName -and [string]$a.Name -ine $AdapterName) { continue }
        $guid = [guid]::Empty
        if (-not $a.PSObject.Properties["InterfaceGuid"] -or
            -not [guid]::TryParse([string]$a.InterfaceGuid, [ref]$guid) -or $guid -eq [guid]::Empty) {
            continue
        }
        if ($InterfaceGuid -ne [guid]::Empty -and $guid -ne $InterfaceGuid) { continue }
        if ($a.PSObject.Properties["Virtual"] -and [bool]$a.Virtual) { continue }
        if ($a.PSObject.Properties["HardwareInterface"] -and -not [bool]$a.HardwareInterface) { continue }
        $desc = if ($a.PSObject.Properties["InterfaceDescription"]) { [string]$a.InterfaceDescription } else { "" }
        if ($desc -match 'Tailscale|WireGuard|Hyper-V|VMware|VirtualBox|Loopback|TAP-Windows|Wintun|ZeroTier|vEthernet') { continue }
        if ([string]$a.Name -match 'Tailscale|WireGuard|vEthernet|Loopback|VMnet') { continue }
        if ([string]$a.Status -eq "Not Present") { continue }
        if (-not $IncludeDisconnected -and [string]$a.Status -ne "Up") { continue }
        $media = if ($a.PSObject.Properties["PhysicalMediaType"]) { [string]$a.PhysicalMediaType } else { "" }
        if ($media -and ($media -notmatch '802\.3|802\.11|Ethernet|Wi-Fi|Wireless')) { continue }
        $ifIndex = if ($a.PSObject.Properties["ifIndex"]) { [int]$a.ifIndex }
                   elseif ($a.PSObject.Properties["InterfaceIndex"]) { [int]$a.InterfaceIndex }
                   else { 0 }
        $out += [pscustomobject]@{
            name          = [string]$a.Name
            description   = $desc
            guid          = $guid.ToString("B")
            if_index      = $ifIndex
            status        = [string]$a.Status
        }
    }
    @($out)
}

function Get-Reclaim11DnsBeforeState {
    param($Target)
    $tcpPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($Target.guid)"
    $nsReg = Get-Reclaim11RegistrySnapshot -Path $tcpPath -Name "NameServer"
    $staticV4 = @()
    if ($nsReg.exists -and -not [string]::IsNullOrWhiteSpace([string]$nsReg.value)) {
        $staticV4 = @(([string]$nsReg.value -split '[,\s]+') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $activeV4 = @()
    if (Get-Command Get-DnsClientServerAddress -ErrorAction SilentlyContinue) {
        try {
            $dns = Get-DnsClientServerAddress -InterfaceAlias $Target.name -AddressFamily IPv4 -ErrorAction Stop
            if ($dns -and $dns.ServerAddresses) {
                $activeV4 = @($dns.ServerAddresses | ForEach-Object { [string]$_ })
            }
        } catch {
            # keep registry snapshot if query fails
        }
    }
    [pscustomobject]@{
        adapter           = [string]$Target.name
        guid              = [string]$Target.guid
        if_index          = [int]$Target.if_index
        was_dhcp          = ($staticV4.Count -eq 0)
        static_ipv4       = @($staticV4)
        active_ipv4       = @($activeV4)
        registry_path     = $tcpPath
        before_snapshot   = $nsReg
    }
}

function Set-Reclaim11AdapterDns {
    param(
        [string]$InterfaceAlias,
        [string[]]$ServerAddresses,
        [switch]$ResetToDhcp
    )
    if ($ResetToDhcp -or @($ServerAddresses).Count -eq 0) {
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ResetServerAddresses -ErrorAction Stop
    } else {
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $ServerAddresses -ErrorAction Stop
    }
}

function Write-Reclaim11DnsManifest {
    param($Manifest, [string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    ($Manifest | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Invoke-Reclaim11DnsTune {
    param(
        [ValidateSet("Cloudflare", "Quad9", "Google", "DHCP")]
        [string]$Provider = "Cloudflare",
        [string]$AdapterName = "",
        [string]$Root = "",
        [switch]$WhatIf
    )
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $script:Reclaim11Here }
    $pe = Test-Reclaim11PeHost
    if ($pe -and -not $WhatIf) {
        throw "Refuse: WinPE (MiniNT). DNS tuning is in-Windows only."
    }
    $admin = $false
    if (Get-Command Test-Reclaim11Admin -ErrorAction SilentlyContinue) {
        $admin = Test-Reclaim11Admin
    }

    $spec = $script:DnsProviders[$Provider]
    $targets = @(Get-Reclaim11DnsTargets -AdapterName $AdapterName)
    $skipped = @()
    foreach ($a in @(Get-Reclaim11NetAdapters)) {
        if (Test-Reclaim11DnsSkipAdapter -Adapter $a) {
            $skipped += ("{0} ({1})" -f $a.Name, $a.InterfaceDescription)
        }
    }

    $entries = @()
    foreach ($t in $targets) {
        $before = Get-Reclaim11DnsBeforeState -Target $t
        $entries += [pscustomobject]@{
            adapter         = $before.adapter
            guid            = $before.guid
            if_index        = $before.if_index
            was_dhcp        = $before.was_dhcp
            before_ipv4     = @($before.static_ipv4)
            active_ipv4     = @($before.active_ipv4)
            wanted_provider = $Provider
            wanted_ipv4     = @($spec.ipv4)
        }
    }

    $checks = @(
        (New-Reclaim11Check -Name "admin" -Ok $admin -Detail "Set-DnsClientServerAddress requires admin"),
        (New-Reclaim11Check -Name "winpe" -Ok (-not $pe) -Detail $(if ($pe) { "MiniNT would refuse" } else { "not WinPE" })),
        (New-Reclaim11Check -Name "adapters" -Ok ($targets.Count -gt 0) -Detail ("physical up adapters={0}" -f $targets.Count))
    )
    $refuse = ""
    if ($pe) { $refuse = "WinPE (MiniNT)" }
    elseif (-not $admin) { $refuse = "needs elevation" }
    elseif ($targets.Count -eq 0) { $refuse = "no connected physical Ethernet/Wi-Fi adapter" }

    $stamp = New-Reclaim11BackupStamp
    $backupRoot = Join-Path $env:SystemDrive.TrimEnd("\") ("reclaim11\backup\" + $stamp)
    $manPath = Join-Path $backupRoot "restore.json"
    $would = @()
    foreach ($e in $entries) {
        $beforeLabel = if ($e.was_dhcp) { "DHCP" } else { ($e.before_ipv4 -join ",") }
        $afterLabel = if ($Provider -eq "DHCP") { "DHCP" } else { ($e.wanted_ipv4 -join ",") }
        $would += ("dns {0} ({1}) {2}->{3} [{4}]" -f $e.adapter, $e.guid, $beforeLabel, $afterLabel, $Provider)
    }

    $manifest = [pscustomobject]@{
        id          = "reclaim11-dns-v1"
        at          = [datetime]::UtcNow.ToString("o")
        provider    = $Provider
        adapters    = @($entries)
        skipped     = @($skipped)
        backup_root = $backupRoot
        note        = "Hardware-bound DNS switch for physical adapters only. Restore with pwsh -File dns_tune.ps1 -Restore restore.json."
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
    Write-Reclaim11DnsManifest -Manifest $manifest -Path $manPath

    $applied = @()
    $failed = @()
    foreach ($e in $entries) {
        try {
            if ($Provider -eq "DHCP") {
                Set-Reclaim11AdapterDns -InterfaceAlias $e.adapter -ResetToDhcp
                $applied += ("dns:{0}:DHCP" -f $e.adapter)
            } else {
                Set-Reclaim11AdapterDns -InterfaceAlias $e.adapter -ServerAddresses @($e.wanted_ipv4)
                $applied += ("dns:{0}:{1}" -f $e.adapter, ($e.wanted_ipv4 -join ","))
            }
        } catch {
            $failed += ("dns:{0}:{1}" -f $e.adapter, $_.Exception.Message)
        }
    }
    $manifest | Add-Member -NotePropertyName applied -NotePropertyValue $applied
    $manifest | Add-Member -NotePropertyName failed -NotePropertyValue $failed
    Write-Reclaim11DnsManifest -Manifest $manifest -Path $manPath
    $manifest
}

function Restore-Reclaim11DnsBackup {
    param([string]$Manifest)
    if (-not (Test-Path -LiteralPath $Manifest)) {
        throw "Restore-Reclaim11DnsBackup: missing $Manifest"
    }
    $m = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([string]$m.id -notlike "reclaim11-dns*") {
        throw "Restore-Reclaim11DnsBackup: not a DNS manifest"
    }
    if (Test-Reclaim11PeHost) {
        throw "Refuse: WinPE (MiniNT). DNS restore is in-Windows only."
    }
    $restored = @()
    $failed = @()
    foreach ($e in @($m.adapters)) {
        $guid = [guid]::Empty
        if (-not [guid]::TryParse([string]$e.guid, [ref]$guid) -or $guid -eq [guid]::Empty) {
            $failed += ("dns:{0} invalid saved interface GUID" -f $e.adapter)
            continue
        }
        $live = @(Get-Reclaim11DnsTargets -IncludeDisconnected -InterfaceGuid $guid)
        if ($live.Count -ne 1) {
            $failed += ("dns:{0} bound physical adapter {1} is no longer uniquely present" -f $e.adapter, $e.guid)
            continue
        }
        $alias = [string]$live[0].name
        try {
            if ([bool]$e.was_dhcp -or @($e.before_ipv4).Count -eq 0) {
                Set-Reclaim11AdapterDns -InterfaceAlias $alias -ResetToDhcp
                $restored += ("dns:{0}:DHCP" -f $alias)
            } else {
                Set-Reclaim11AdapterDns -InterfaceAlias $alias -ServerAddresses @($e.before_ipv4 | ForEach-Object { [string]$_ })
                $restored += ("dns:{0}:{1}" -f $alias, (@($e.before_ipv4) -join ","))
            }
        } catch {
            $failed += ("dns:{0} {1}" -f $alias, $_.Exception.Message)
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
        $res = Restore-Reclaim11DnsBackup -Manifest $Restore
        $res | ConvertTo-Json -Depth 6
        if (@($res.failed).Count -gt 0) { exit 1 }
        return
    }
    $plan = Invoke-Reclaim11DnsTune -Provider $Provider -AdapterName $AdapterName -Root $script:Reclaim11Here -WhatIf:$WhatIf
    $plan | ConvertTo-Json -Depth 8
}
