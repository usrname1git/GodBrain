# Offline fixtures only: no real registry, adapter, BCD or power mutations.
[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [string]$ReceiptPath = "",
    [switch]$CaptureUi,
    [switch]$IntelOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
$ps1 = Join-Path $RepoRoot "godbrain_core\reclaim11\ps1"
foreach ($name in @("nic_tune.ps1", "latency_bake.ps1", "qol_pack.ps1", "dns_tune.ps1", "apps_pack.ps1", "audit_report.ps1", "restore.ps1")) {
    . (Join-Path $ps1 $name)
}
$script:ReadRestoreManifests = ${function:Get-Reclaim11RestoreManifests}
$script:NativeBcdEdit = ${function:Invoke-Reclaim11BcdEdit}
$script:Cases = [System.Collections.Generic.List[string]]::new()
$script:Temp = Join-Path ([IO.Path]::GetTempPath()) ("reclaim11-offline-" + [guid]::NewGuid().ToString("N"))
$null = [IO.Directory]::CreateDirectory($script:Temp)
$script:Manifest = Join-Path $script:Temp "restore.json"
$script:TcpGuid = "{11111111-1111-4111-8111-111111111111}"
$script:TcpPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$script:TcpGuid"
$script:Device = "PCI\VEN_10DE&DEV_1234&SUBSYS_11111111&REV_A1\4&11111111&0&0008"
$script:Driver = "{4d36e968-e325-11ce-bfc1-08002be10318}\0007"
$script:ClassPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$script:Driver"
$script:VideoPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Video\{22222222-2222-4222-8222-222222222222}\0000"
$script:IntelDevice = "PCI\VEN_8086&DEV_125C&SUBSYS_11111111&REV_06\FIXTURE"
$script:IntelDriver = "{4d36e972-e325-11ce-bfc1-08002be10318}\0017"
$script:IntelPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$script:IntelDriver"

class Reclaim11FixtureKey {
    [hashtable]$State
    [string]$Path
    [bool]$Writable
    Reclaim11FixtureKey([hashtable]$state, [string]$path, [bool]$writable) {
        $this.State = $state
        $this.Path = $path
        $this.Writable = $writable
    }
    [string[]] GetValueNames() { return [string[]]@($this.State.Registry[$this.Path].Keys) }
    [string[]] GetSubKeyNames() {
        $prefix = $this.Path + "\"
        $names = @($this.State.Registry.Keys | Where-Object { $_.StartsWith($prefix) } |
            ForEach-Object { $_.Substring($prefix.Length).Split("\")[0] } | Select-Object -Unique)
        return [string[]]$names
    }
    [Microsoft.Win32.RegistryValueKind] GetValueKind([string]$name) {
        return [Microsoft.Win32.RegistryValueKind]$this.State.Registry[$this.Path][$name].kind
    }
    [object] GetValue([string]$name, [object]$fallback, [Microsoft.Win32.RegistryValueOptions]$options) {
        if ($options -ne [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) {
            throw "Snapshot expanded registry data"
        }
        if (-not $this.State.Registry[$this.Path].ContainsKey($name)) { return $fallback }
        return $this.State.Registry[$this.Path][$name].value
    }
    [void] SetValue([string]$name, [object]$value, [Microsoft.Win32.RegistryValueKind]$kind) {
        if (-not $this.Writable) { throw "Read-only handle used for a write" }
        if ($this.State.RequireBackup -and $this.State.Backups -eq 0) { throw "Write preceded backup" }
        if (-not [string]::IsNullOrEmpty($this.State.FailWrite) -and $this.State.FailWrite -eq $name) { throw "Synthetic write refusal: $name" }
        $this.State.Events.Add("reg:$($this.Path):$name")
        if (-not [string]::IsNullOrEmpty($this.State.IgnoreWrite) -and $this.State.IgnoreWrite -eq $name) { return }
        $this.State.Registry[$this.Path][$name] = @{ kind = [string]$kind; value = $value }
    }
    [void] DeleteValue([string]$name, [bool]$throwOnMissing) {
        if (-not $this.Writable) { throw "Read-only handle used for a delete" }
        if ($this.State.RequireBackup -and $this.State.Backups -eq 0) { throw "Delete preceded backup" }
        if (-not [string]::IsNullOrEmpty($this.State.FailDelete) -and $this.State.FailDelete -eq $name) { throw "Synthetic restore refusal: $name" }
        $this.State.Events.Add("delete:$($this.Path):$name")
        $this.State.Registry[$this.Path].Remove($name)
    }
    [void] Dispose() { }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Add-FixtureValue {
    param([string]$Path, [string]$Name, [string]$Kind, $Value)
    if (-not $script:F.Registry.ContainsKey($Path)) { $script:F.Registry[$Path] = @{} }
    $script:F.Registry[$Path][$Name] = @{ kind = $Kind; value = $Value }
}
function Add-FixtureGpu {
    param([string]$Id, [string]$DriverKey, [string]$VideoId)
    $script:F.Devices += [pscustomobject]@{ InstanceId = $Id; Present = $true }
    $script:F.Drivers[$Id] = $DriverKey
    $root = "HKLM:\SYSTEM\CurrentControlSet\Enum\$Id"
    Add-FixtureValue $root "Driver" "String" $DriverKey
    Add-FixtureValue "$root\Device Parameters" "VideoID" "String" $VideoId
    $class = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$DriverKey"
    $video = "HKLM:\SYSTEM\CurrentControlSet\Control\Video\$VideoId\0000"
    foreach ($path in @($class, $video)) {
        Add-FixtureValue $path "MatchingDeviceId" "String" "PCI\VEN_10DE&DEV_1234"
        Add-FixtureValue $path "PowerMizerEnable" "DWord" 1
        Add-FixtureValue $path "PerfLevelSrc" "String" "original-mode"
    }
}
function Reset-Fixture {
    $script:F = @{
        Registry = @{}; Devices = @(); Drivers = @{}; Events = [System.Collections.Generic.List[string]]::new()
        Backups = 0; Saved = @{}; RequireBackup = $true; FailBackup = $false
        FailWrite = ""; IgnoreWrite = ""; FailDelete = ""; DeniedPath = ""; FailDiscovery = $false
        NoDisplayClass = $false; NoAdapterObjects = $false; Advanced = @{}
        FailAdvanced = $false; FailAdapter = $false; RemapIntelAfterBackup = $false
        Admin = $true; Pe = $false; Active = "381b4222-f694-41f0-9685-ff5bb260df2e"
        PowerMissing = $false; HpPresent = $true; RestoreItems = @()
        Bcd = @{ "{current}" = @{}; "{bootmgr}" = @{} }
        FailBcdRead = $false; FailBcdDelete = $false; BcdQueries = 0
        Dns = @{}; WingetPresent = $true; InstalledApps = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Adapters = @(
            [pscustomobject]@{ Name = "Ethernet"; InterfaceDescription = "Physical Ethernet"; PhysicalMediaType = "802.3"; Status = "Up"; HardwareInterface = $true; Virtual = $false; InterfaceGuid = $script:TcpGuid },
            [pscustomobject]@{ Name = "Ethernet down"; InterfaceDescription = "Physical Ethernet"; PhysicalMediaType = "802.3"; Status = "Disconnected"; HardwareInterface = $true; Virtual = $false; InterfaceGuid = "{33333333-3333-4333-8333-333333333333}" },
            [pscustomobject]@{ Name = "Tailscale"; InterfaceDescription = "Virtual"; PhysicalMediaType = "802.3"; Status = "Up"; HardwareInterface = $false; Virtual = $true; InterfaceGuid = "{44444444-4444-4444-8444-444444444444}" },
            [pscustomobject]@{ Name = "Wi-Fi"; InterfaceDescription = "Wireless"; PhysicalMediaType = "802.11"; Status = "Up"; HardwareInterface = $true; Virtual = $false; InterfaceGuid = "{55555555-5555-4555-8555-555555555555}" }
        )
    }
    foreach ($row in $script:BcdCurrent) { $script:F.Bcd["{current}"][$row.Name] = "old" }
    foreach ($row in $script:BcdBootmgr) { $script:F.Bcd["{bootmgr}"][$row.Name] = "old" }
    foreach ($row in $script:RegBake) { Add-FixtureValue $row.Path $row.Name "DWord" 100 }
    Add-FixtureValue $script:TcpPath "TcpAckFrequency" "String" "original-ack"
    Add-FixtureGpu $script:Device $script:Driver "{22222222-2222-4222-8222-222222222222}"
    $script:F.Devices += [pscustomobject]@{ InstanceId = "PCI\VEN_1002&DEV_1234\AMD"; Present = $true }
    $script:F.Devices += [pscustomobject]@{ InstanceId = "PCI\VEN_10DE&DEV_1234\STALE"; Present = $false }
    $games = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"
    Add-FixtureValue $games "GPU Priority" "DWord" 8
    Add-FixtureValue $games "Priority" "DWord" 6
    Add-FixtureValue $games "Scheduling Category" "String" "High"
    Add-FixtureValue $games "SFIO Priority" "String" "High"
    Add-FixtureValue "HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters" "KeyboardDataQueueSize" "DWord" 100
}
function Add-FixtureIntel {
    $script:F.Adapters[0] | Add-Member -NotePropertyName PnPDeviceID -NotePropertyValue $script:IntelDevice -Force
    $script:F.Drivers[$script:IntelDevice] = $script:IntelDriver
    Add-FixtureValue "HKLM:\SYSTEM\CurrentControlSet\Enum\$script:IntelDevice" "Driver" "String" $script:IntelDriver
    Add-FixtureValue $script:IntelPath "NetCfgInstanceId" "String" $script:TcpGuid
    Add-FixtureValue $script:IntelPath "MatchingDeviceId" "String" "PCI\VEN_8086&DEV_125C"
    $script:F.Registry["$script:IntelPath\Ndi\Params"] = @{}
}
function Invoke-FixtureCase {
    param([string]$Name, [scriptblock]$Body)
    if ($IntelOnly -and $Name -notmatch '^(Intel |Both Intel |Hidden advanced |Failed NoRestart )') { return }
    Reset-Fixture
    try { & $Body } catch { throw "$Name -- $($_.Exception.Message)" }
    $script:Cases.Add($Name)
}
function Get-Reclaim11RegistryKey {
    param([string]$Path, [switch]$RequireKey, [switch]$Writable)
    if ($script:F.DeniedPath -eq $Path) { throw [UnauthorizedAccessException]::new("Synthetic registry access denied") }
    if (-not $script:F.Registry.ContainsKey($Path)) {
        if ($RequireKey) { throw "Registry target is missing: $Path" }
        return $null
    }
    [Reclaim11FixtureKey]::new($script:F, $Path, [bool]$Writable)
}
function New-Item {
    [CmdletBinding()]
    param([string]$Path, [switch]$Force)
    if (-not $Path.StartsWith("HKLM:\", [StringComparison]::OrdinalIgnoreCase) -and
        -not $Path.StartsWith("HKCU:\", [StringComparison]::OrdinalIgnoreCase)) { throw "Unexpected fixture create: $Path" }
    if ($script:F.RequireBackup -and $script:F.Backups -eq 0) { throw "Create preceded backup" }
    if ($Force -and $Path -eq $script:QolClassicCtxInproc -and -not $script:F.Registry.ContainsKey($script:QolClassicCtxClsid)) {
        $script:F.Registry[$script:QolClassicCtxClsid] = @{}
    }
    $script:F.Registry[$Path] = @{}
    $script:F.Events.Add("create:$Path")
}
function Get-NetAdapter {
    [CmdletBinding()]
    param([switch]$Physical, [switch]$IncludeHidden)
    if ($script:F.NoAdapterObjects) {
        $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
            [Exception]::new("No network adapters"), "CmdletizationQuery_NotFound",
            [Management.Automation.ErrorCategory]::ObjectNotFound, $null))
    }
    $script:F.Adapters
}
function Get-NetAdapterAdvancedProperty {
    [CmdletBinding()]
    param([string]$Name, [switch]$AllProperties)
    Assert-True ([bool]$AllProperties) "Hidden advanced properties were not requested"
    if ($script:F.FailAdvanced) { throw "Synthetic advanced discovery refusal" }
    if ($script:F.Advanced.ContainsKey($Name)) { $script:F.Advanced[$Name] }
}
function Set-NetAdapterAdvancedProperty {
    [CmdletBinding()]
    param($Name, $RegistryKeyword, $RegistryValue, [switch]$NoRestart)
    if ($script:F.Backups -eq 0) { throw "Adapter mutation preceded backup" }
    Assert-True ([bool]$NoRestart) "Adapter restart was allowed"
    $script:F.Events.Add("adapter:$RegistryKeyword")
    if ($script:F.FailAdapter) { throw "Synthetic NoRestart refusal" }
}
function Remove-Item {
    [CmdletBinding()]
    param([string]$LiteralPath)
    Assert-True (($LiteralPath.StartsWith("HKLM:\") -or $LiteralPath.StartsWith("HKCU:\")) -and $script:F.Registry.ContainsKey($LiteralPath)) "Unexpected fixture removal: $LiteralPath"
    $key = [Reclaim11FixtureKey]::new($script:F, $LiteralPath, $true)
    Assert-True ($key.GetValueNames().Count -eq 0 -and $key.GetSubKeyNames().Count -eq 0) "Nonempty metadata removal"
    $script:F.Registry.Remove($LiteralPath)
    $script:F.Events.Add("remove-empty:$LiteralPath")
}
function Get-PnpDevice {
    [CmdletBinding()]
    param([string]$Class, [switch]$PresentOnly)
    if ($script:F.FailDiscovery) { throw "Synthetic device discovery failure" }
    if ($script:F.NoDisplayClass) {
        $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
            [Exception]::new("No Display class"), "CmdletizationQuery_NotFound_Class",
            [Management.Automation.ErrorCategory]::ObjectNotFound, "Display"))
    }
    Assert-True ($Class -eq "Display" -and $PresentOnly) "Non-present display enumeration requested"
    $script:F.Devices | Where-Object { $_.Present }
}
function Get-PnpDeviceProperty {
    [CmdletBinding()]
    param([string]$InstanceId, [string]$KeyName)
    Assert-True ($KeyName -eq "DEVPKEY_Device_Driver" -and $script:F.Drivers.ContainsKey($InstanceId)) "Unexpected device-property lookup"
    [pscustomobject]@{ Data = $script:F.Drivers[$InstanceId] }
}
function Test-Reclaim11Admin { $script:F.Admin }
function Test-Reclaim11PeHost { $script:F.Pe }
function Invoke-Reclaim11BcdEdit {
    param($BcdArgs)
    if ($BcdArgs[0] -eq "/enum") {
        $script:F.BcdQueries++
        if ($script:F.FailBcdRead) { throw "Synthetic BCD enumeration failure" }
        return @($script:F.Bcd[$BcdArgs[1]].GetEnumerator() | ForEach-Object { "$($_.Key) $($_.Value)" }) -join "`n"
    }
    if ($script:F.Backups -eq 0) { throw "BCD mutation preceded backup" }
    $script:F.Events.Add("bcd:" + ($BcdArgs -join " "))
    switch ($BcdArgs[0]) {
        "/set" { $script:F.Bcd[$BcdArgs[1]][$BcdArgs[2]] = $BcdArgs[3] }
        "/deletevalue" {
            if ($script:F.FailBcdDelete) { throw "Synthetic BCD access denied" }
            if (-not $script:F.Bcd[$BcdArgs[1]].ContainsKey($BcdArgs[2])) { throw "Element not found" }
            $script:F.Bcd[$BcdArgs[1]].Remove($BcdArgs[2])
        }
        default { throw "Unapproved BCD operation: $($BcdArgs -join ' ')" }
    }
}
function Invoke-Reclaim11PowerCfg {
    param([string[]]$PowerArgs, [switch]$AllowFail)
    switch ($PowerArgs[0]) {
        "/getactivescheme" { return "Omdopt: $($script:F.Active)" }
        "/list" {
            if ($script:F.HpPresent) { return "$($script:F.Active)`n$script:PowerHighPerfGuid (Omdopt)" }
            return $script:F.Active
        }
        "/qh" {
            if ($script:F.PowerMissing) { return "Unavailable" }
            Assert-True (@($script:PowerAcBake | Where-Object { $_.Sub -eq $PowerArgs[2] -and $_.Setting -eq $PowerArgs[3] }).Count -eq 1) "Wrong power identifiers"
            return "Current AC Power Setting Index: 0x00000001"
        }
        { $_ -in @("/setacvalueindex", "/setactive") } {
            if ($script:F.Backups -eq 0) { throw "Power mutation preceded backup" }
            $script:F.Events.Add("power:" + ($PowerArgs -join " "))
            return ""
        }
        default { throw "Unapproved power operation: $($PowerArgs -join ' ')" }
    }
}
function Write-FixtureManifest {
    param($Manifest, [string]$Path)
    if ($script:F.FailBackup) { throw "Synthetic backup refusal" }
    $script:F.Saved[$Path] = $Manifest | ConvertTo-Json -Depth 12
    $script:F.Backups++
    $script:F.Events.Add("backup")
    if ($script:F.RemapIntelAfterBackup) { $script:F.Drivers[$script:IntelDevice] = "{4d36e972-e325-11ce-bfc1-08002be10318}\0018" }
}
function Write-Reclaim11NicManifest { param($Manifest, $Path) Write-FixtureManifest $Manifest $Path }
function Write-Reclaim11LatencyManifest { param($Manifest, $Path) Write-FixtureManifest $Manifest $Path }
function Write-Reclaim11QolManifest { param($Manifest, $Path) Write-FixtureManifest $Manifest $Path }
function Write-Reclaim11DnsManifest { param($Manifest, $Path) Write-FixtureManifest $Manifest $Path }
function Write-Reclaim11AppsManifest { param($Manifest, $Path) Write-FixtureManifest $Manifest $Path }
function Get-DnsClientServerAddress {
    param([string]$InterfaceAlias, [string]$AddressFamily = "IPv4")
    $key = "${InterfaceAlias}|${AddressFamily}"
    $addrs = if ($script:F.Dns.ContainsKey($key)) { @($script:F.Dns[$key]) } else { @() }
    [pscustomobject]@{ InterfaceAlias = $InterfaceAlias; AddressFamily = $AddressFamily; ServerAddresses = $addrs }
}
function Set-DnsClientServerAddress {
    param(
        [Parameter(ValueFromPipeline = $true)]$InputObject,
        [string]$InterfaceAlias = "",
        [string[]]$ServerAddresses,
        [switch]$ResetServerAddresses
    )
    process {
        if ($script:F.RequireBackup -and $script:F.Backups -eq 0) { throw "DNS mutation preceded backup" }
        $alias = if ($InputObject -and $InputObject.PSObject.Properties["InterfaceAlias"]) { [string]$InputObject.InterfaceAlias } else { $InterfaceAlias }
        $fam = if ($InputObject -and $InputObject.PSObject.Properties["AddressFamily"]) { [string]$InputObject.AddressFamily } else { "IPv4" }
        $key = "${alias}|${fam}"
        if ($ResetServerAddresses) {
            $script:F.Dns[$key] = @()
            $script:F.Events.Add("dns-reset:${key}")
        } else {
            $script:F.Dns[$key] = @($ServerAddresses)
            $script:F.Events.Add("dns-set:${key}:$($ServerAddresses -join ',')")
        }
    }
}
function Find-Reclaim11Winget {
    if ($script:F.WingetPresent) { return "C:\fixture\winget.exe" }
    $null
}
function Invoke-Reclaim11Winget {
    param([string]$WingetPath, [string[]]$Arguments)
    $verb = $Arguments[0]
    $idIdx = [array]::IndexOf($Arguments, "--id")
    $pkg = if ($idIdx -ge 0 -and ($idIdx + 1) -lt $Arguments.Count) { [string]$Arguments[$idIdx + 1] } else { "" }
    switch ($verb) {
        "list" {
            if ($script:F.InstalledApps.Contains($pkg)) {
                return [pscustomobject]@{ exit_code = 0; output = "Name Id Version`nPkg $pkg 1.0" }
            }
            return [pscustomobject]@{ exit_code = 0; output = "No installed package found matching input criteria." }
        }
        "install" {
            if ($script:F.RequireBackup -and $script:F.Backups -eq 0) { throw "App install preceded backup" }
            [void]$script:F.InstalledApps.Add($pkg)
            $script:F.Events.Add("winget-install:$pkg")
            return [pscustomobject]@{ exit_code = 0; output = "Successfully installed $pkg" }
        }
        "uninstall" {
            [void]$script:F.InstalledApps.Remove($pkg)
            $script:F.Events.Add("winget-uninstall:$pkg")
            return [pscustomobject]@{ exit_code = 0; output = "Successfully uninstalled $pkg" }
        }
        default { throw "Unexpected winget verb: $verb" }
    }
}
function Save-FixtureRestore {
    param($Plan)
    [IO.File]::WriteAllText($script:Manifest, $script:F.Saved[$Plan.manifest_path])
}
function Get-Reclaim11RestoreManifests { $script:F.RestoreItems }
function Get-Reclaim11BackupRoot { $script:Temp }

try {
    Invoke-FixtureCase "Intel TEST exposes recovered controls with no mutations or guessed queues" {
        Add-FixtureIntel
        $plan = Invoke-Reclaim11IntelNicTune -AdapterName "Ethernet" -WhatIf
        Assert-True ($plan.registry.Count -eq 21 -and $plan.created_keys.Count -eq 4 -and -not $plan.would_refuse) "Incomplete recovered Intel profile"
        Assert-True (@($plan.registry | Where-Object name -EQ "*NumRssQueues").Count -eq 0) "Invented queue override"
        Assert-True ($script:F.Backups -eq 0 -and $script:F.Events.Count -eq 0) "Intel TEST mutated"
    }
    Invoke-FixtureCase "Intel apply backs up first and restores exact absence including owned metadata keys" {
        Add-FixtureIntel
        $plan = Invoke-Reclaim11IntelNicTune -AdapterName "Ethernet"
        Assert-True ($plan.failed.Count -eq 0 -and $plan.applied.Count -eq 21 -and $script:F.Events[0] -eq "backup") "Intel apply failed"
        foreach ($name in @("*RSS", "*ReceiveBuffers", "*TransmitBuffers")) {
            $want = if ($name -eq "*RSS") { "1" } else { "256" }
            Assert-True ($script:F.Registry[$script:IntelPath][$name].kind -eq "String" -and $script:F.Registry[$script:IntelPath][$name].value -ceq $want) "Wrong Intel value/type: $name"
        }
        Assert-True ($script:F.Registry[$script:IntelPath].PnPCapabilities.kind -eq "DWord" -and $script:F.Registry[$script:IntelPath].PnPCapabilities.value -eq 24) "Power flag missing"
        Save-FixtureRestore $plan
        foreach ($attempt in 1..2) {
            $restored = Restore-Reclaim11NicBackup -Manifest $script:Manifest
            Assert-True ($restored.failed.Count -eq 0 -and -not $script:F.Registry[$script:IntelPath].ContainsKey("*RSS")) "Intel absence restore failed"
            Assert-True (-not $script:F.Registry.ContainsKey("$script:IntelPath\Ndi\Params\*RSS")) "Owned metadata retained"
        }
        Assert-True ($script:F.Registry.ContainsKey("$script:IntelPath\Ndi\Params")) "Pre-existing parent removed"
    }
    Invoke-FixtureCase "Intel preserves driver metadata and restores original types and values" {
        Add-FixtureIntel
        Add-FixtureValue $script:IntelPath "*RSS" "DWord" 0
        Add-FixtureValue $script:IntelPath "PnPCapabilities" "DWord" 16
        Add-FixtureValue "$script:IntelPath\Ndi\Params\*ReceiveBuffers" "ParamDesc" "String" "Driver receive label"
        $plan = Invoke-Reclaim11IntelNicTune
        Assert-True ($plan.failed.Count -eq 0 -and $script:F.Registry["$script:IntelPath\Ndi\Params\*ReceiveBuffers"].ParamDesc.value -ceq "Driver receive label") "Driver metadata overwritten"
        Save-FixtureRestore $plan
        $restored = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($restored.failed.Count -eq 0 -and $script:F.Registry[$script:IntelPath]["*RSS"].kind -eq "DWord" -and $script:F.Registry[$script:IntelPath]["*RSS"].value -eq 0) "Original RSS type lost"
        Assert-True ($script:F.Registry[$script:IntelPath].PnPCapabilities.value -eq 16) "Original power flag lost"
    }
    Invoke-FixtureCase "Intel refuses conflicting driver ranges before any backup or write" {
        Add-FixtureIntel
        Add-FixtureValue "$script:IntelPath\Ndi\Params\*ReceiveBuffers" "Min" "String" "512"
        $errorText = ""
        try { Invoke-Reclaim11IntelNicTune | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "does not allow buffer256" -and $script:F.Events.Count -eq 0) "Incompatible buffer range accepted"
    }
    Invoke-FixtureCase "Intel backup refusal and remapping prevent writes" {
        Add-FixtureIntel
        $script:F.FailBackup = $true
        $errorText = ""
        try { Invoke-Reclaim11IntelNicTune | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "backup refusal" -and $script:F.Events.Count -eq 0) "Intel write after failed backup"
        $script:F.FailBackup = $false
        $script:F.RemapIntelAfterBackup = $true
        $plan = Invoke-Reclaim11IntelNicTune
        Assert-True ($plan.failed.Count -eq 1 -and $plan.applied.Count -eq 0 -and $script:F.Events.Count -eq 2) "Intel write after remapping"
    }
    Invoke-FixtureCase "Intel restore rejects changed identity and keeps unrelated metadata" {
        Add-FixtureIntel
        $plan = Invoke-Reclaim11IntelNicTune
        Save-FixtureRestore $plan
        $script:F.Adapters[0].InterfaceGuid = "{77777777-7777-4777-8777-777777777777}"
        $restored = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($restored.failed.Count -eq 21 -and $script:F.Registry[$script:IntelPath]["*RSS"].value -eq "1") "Changed Intel identity restored"
        $script:F.Adapters[0].InterfaceGuid = $script:TcpGuid
        Add-FixtureValue "$script:IntelPath\Ndi\Params\*RSS" "Unrelated" "String" "keep"
        $restored = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($restored.failed.Count -eq 1 -and $restored.failed[0] -match "unrelated" -and $script:F.Registry["$script:IntelPath\Ndi\Params\*RSS"].Unrelated.value -eq "keep") "Foreign metadata deleted or hidden"
    }
    Invoke-FixtureCase "Intel readback failure stops further writes and cannot claim applied RSS" {
        Add-FixtureIntel
        $script:F.IgnoreWrite = "*RSS"
        $plan = Invoke-Reclaim11IntelNicTune
        Assert-True ($plan.failed.Count -eq 1 -and $plan.failed[0] -match "readback mismatch" -and @($plan.applied | Where-Object { $_ -like '*:*RSS=*' }).Count -eq 0) "Intel failed readback reported as success"
        Assert-True (-not $script:F.Registry[$script:IntelPath].ContainsKey("*ReceiveBuffers")) "Intel continued after failure"
    }
    Invoke-FixtureCase "Intel missing or foreign hardware is explicit and never injected" {
        $dry = Invoke-Reclaim11IntelNicTune -WhatIf
        Assert-True ($dry.would_refuse -match "no matching" -and $dry.registry.Count -eq 0) "Missing Intel hardware hidden"
        Add-FixtureIntel
        $script:F.Adapters[0].PnPDeviceID = "PCI\VEN_10EC&DEV_8125&SUBSYS_11111111\REALTEK"
        $dry = Invoke-Reclaim11IntelNicTune -WhatIf
        Assert-True ($dry.registry.Count -eq 0 -and $script:F.Events.Count -eq 0) "Intel profile injected into Realtek"
    }
    Invoke-FixtureCase "Hidden advanced discovery is explicit and Rx cannot become Tx or queue8" {
        $script:F.Advanced.Ethernet = @(
            [pscustomobject]@{ RegistryKeyword = "*RSS"; DisplayName = ""; RegistryValue = @("0") },
            [pscustomobject]@{ RegistryKeyword = "ReceiveOnly"; DisplayName = "Receive Buffers"; RegistryValue = @("256") },
            [pscustomobject]@{ RegistryKeyword = "*NumRssQueues"; DisplayName = ""; RegistryValue = @("4") }
        )
        $plan = Invoke-Reclaim11NicTune -WhatIf
        Assert-True (@($plan.actions | Where-Object keyword -EQ "*RSS").Count -eq 1) "Hidden RSS not discovered"
        Assert-True (@($plan.actions | Where-Object kind -EQ "buffer").Count -eq 1) "Rx was also matched as Tx"
        Assert-True (@($plan.actions | Where-Object { $_.kind -eq "rssq" -and $_.wanted -eq "4" }).Count -eq 1) "Queue8 invented"
        $script:F.FailAdvanced = $true
        $errorText = ""
        try { Invoke-Reclaim11NicTune -WhatIf | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "discovery refusal") "Advanced discovery failure hidden"
    }
    Invoke-FixtureCase "Failed NoRestart is not retried as a live adapter restart" {
        $script:F.Advanced.Ethernet = @([pscustomobject]@{ RegistryKeyword = "*RSS"; DisplayName = ""; RegistryValue = @("0") })
        $script:F.FailAdapter = $true
        $plan = Invoke-Reclaim11NicTune
        Assert-True ($plan.failed.Count -eq 1 -and @($script:F.Events | Where-Object { $_ -like "adapter:*" }).Count -eq 1) "Unsafe adapter retry"
    }
    Invoke-FixtureCase "Intel admin and WinPE gates remain mutation-free" {
        Add-FixtureIntel
        foreach ($gate in @("admin", "pe")) {
            $script:F.Admin = $gate -ne "admin"; $script:F.Pe = $gate -eq "pe"
            $errorText = ""
            try { Invoke-Reclaim11IntelNicTune | Out-Null } catch { $errorText = $_.Exception.Message }
            Assert-True ($errorText -match "^Refuse:" -and $script:F.Events.Count -eq 0) "Intel $gate guard failed"
        }
    }
    Invoke-FixtureCase "Both Intel UI routes preview first, require consent and cannot apply in restore mode" {
        Add-FixtureIntel
        $source = Get-Content -LiteralPath (Join-Path $ps1 "Reclaim11.ps1") -Raw -Encoding UTF8
        foreach ($button in @('btnIntelNic', 'btnNoobIntelNic')) {
            Assert-True ($source.Contains('$' + $button + '.Add_Click({ Invoke-Reclaim11IntelNicUi })')) "Intel UI route is disconnected: $button"
        }
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
        $helper = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Invoke-Reclaim11IntelNicUi"
        }, $true)
        # Replace only the modal error sink so a regression fails instead of blocking unattended fixtures.
        . ([scriptblock]::Create($helper.Extent.Text.Replace(
            '[System.Windows.MessageBox]::Show($message, "Reclaim11 Intel NIC") | Out-Null', 'throw $message')))
        function Confirm-Reclaim11IntelNic { $script:IntelConsent }
        function Add-Log { param([string]$Line) $script:UiMessages.Add($Line) }
        function Add-NoobLog { param([string]$Line) $script:UiMessages.Add($Line) }
        $here = $RepoRoot
        $script:ProcessRunning = $false; $script:UiRestore = $false; $script:IntelConsent = $false
        $script:UiMessages = [Collections.Generic.List[string]]::new()
        foreach ($door in @("expert", "noob")) {
            $script:UiDoor = $door
            Invoke-Reclaim11IntelNicUi
        }
        Assert-True ($script:UiMessages.Count -eq 2 -and $script:F.Backups -eq 0 -and -not $script:ProcessRunning) "Preview/cancel mutated or left busy"
        $script:IntelConsent = $true
        Invoke-Reclaim11IntelNicUi
        Assert-True ($script:F.Backups -eq 2 -and $script:F.Registry[$script:IntelPath]["*RSS"].value -eq "1") "Confirmed UI did not apply"
        $before = $script:F.Events.Count
        $script:UiRestore = $true
        Invoke-Reclaim11IntelNicUi
        Assert-True ($script:F.Events.Count -eq $before) "Intel apply ran in restore mode"
    }
    Invoke-FixtureCase "TCP discovery excludes disconnected, virtual and wireless adapters" {
        $targets = @(Get-Reclaim11TcpInterfaceTargets -Adapters $script:F.Adapters)
        Assert-True ($targets.Count -eq 1 -and $targets[0].path -eq $script:TcpPath) "Wrong TCP targets"
    }
    Invoke-FixtureCase "NVIDIA discovery follows present device to class 0007 and its VideoID" {
        $targets = @(Get-Reclaim11NvidiaRegistryTargets)
        Assert-True ($targets.Count -eq 1 -and $targets[0].class_path -eq $script:ClassPath -and $targets[0].video_path -eq $script:VideoPath) "Wrong NVIDIA mapping"
    }
    Invoke-FixtureCase "Multiple NVIDIA cards are mapped independently" {
        Add-FixtureGpu "PCI\VEN_10DE&DEV_1234\SECOND" "{4d36e968-e325-11ce-bfc1-08002be10318}\0008" "{66666666-6666-4666-8666-666666666666}"
        $targets = @(Get-Reclaim11NvidiaRegistryTargets)
        Assert-True ($targets.Count -eq 2) "Lost second GPU"
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf
        foreach ($target in $targets) {
            $rows = @($plan.registry | Where-Object { $_.path -eq $target.class_path })
            Assert-True ($rows.Count -eq 3) "NVIDIA values were not grouped in each card's Class key"
        }
    }
    Invoke-FixtureCase "NIC TEST lists both TCP writes even without advanced-property actions" {
        $plan = Invoke-Reclaim11NicTune -Root $RepoRoot -WhatIf
        Assert-True ($plan.registry.Count -eq 2 -and $plan.actions.Count -eq 0) "Missing TCP rows"
        Assert-True (@($plan.would | Where-Object { $_ -like "reg *" }).Count -eq 2) "Missing TCP TEST lines"
        Assert-True ($script:F.Backups -eq 0 -and $script:F.Events.Count -eq 0) "TEST mutated"
    }
    Invoke-FixtureCase "Latency TEST includes NVIDIA, mouse and every read-only inspection" {
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf
        Assert-True ($plan.registry.Count -eq 7 -and $plan.inspection.Count -eq 7) "Incomplete latency plan"
        Assert-True (@($plan.would | Where-Object { $_ -like "inspect *" }).Count -eq 7) "Missing inspections"
        Assert-True (@($plan.registry | Where-Object { $_.name -eq "PerfLevelSrc" -and $_.wanted -eq 3322 }).Count -eq 1) "PerfLevelSrc changed base"
        $nvidia = @($plan.registry | Where-Object { $_.name -in @("DisableLinesetting", "PowerMizerEnable", "PerfLevelSrc") })
        Assert-True ($nvidia.Count -eq 3 -and @($nvidia | Where-Object { $_.path -ne $script:ClassPath }).Count -eq 0) "NVIDIA writes did not share the resolved Class key"
        Assert-True ($script:F.Backups -eq 0 -and $script:F.Events.Count -eq 0 -and -not $plan.power_switch_high_performance) "TEST mutated or implicitly switched"
    }
    Invoke-FixtureCase "TCP apply backs up first, reads back DWORDs and restores type/absence" {
        $plan = Invoke-Reclaim11NicTune -Root $RepoRoot
        Assert-True ($plan.failed.Count -eq 0 -and $plan.applied.Count -eq 2 -and $script:F.Events[0] -eq "backup") "TCP apply failed: $($plan.failed -join '; ')"
        Assert-True ($script:F.Registry[$script:TcpPath].TcpAckFrequency.kind -eq "DWord" -and $script:F.Registry[$script:TcpPath].TcpAckFrequency.value -eq 1) "TCP not stored as DWORD1"
        Save-FixtureRestore $plan
        $restore = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($restore.failed.Count -eq 0 -and $script:F.Registry[$script:TcpPath].TcpAckFrequency.kind -eq "String" -and $script:F.Registry[$script:TcpPath].TcpAckFrequency.value -eq "original-ack") "TCP original type/data not restored"
        Assert-True (-not $script:F.Registry[$script:TcpPath].ContainsKey("TCPNoDelay")) "Originally absent TCP value retained"
    }
    Invoke-FixtureCase "NVIDIA/mouse apply and restore preserve exact values, types and absence" {
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Assert-True ($plan.failed.Count -eq 0 -and $script:F.Events[0] -eq "backup") "Latency apply failed: $($plan.failed -join '; ')"
        Assert-True ($script:F.Registry[$script:ClassPath].DisableLinesetting.value -eq 1 -and $script:F.Registry[$script:ClassPath].PowerMizerEnable.value -eq 0 -and $script:F.Registry[$script:ClassPath].PerfLevelSrc.value -eq 3322) "Wrong NVIDIA values"
        Assert-True (@($script:F.Events | Where-Object { $_ -like "reg:HKLM:\SYSTEM\CurrentControlSet\Control\Video\*" }).Count -eq 0) "New profile wrote through a Video path"
        Assert-True (@($script:F.Events | Where-Object { $_ -match ':(GPU Priority|Priority|Scheduling Category|SFIO Priority|KeyboardDataQueueSize)$' }).Count -eq 0) "Inspection caused a write"
        Save-FixtureRestore $plan
        $restore = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
        Assert-True ($restore.failed.Count -eq 0 -and -not $script:F.Registry[$script:ClassPath].ContainsKey("DisableLinesetting")) "Absent NVIDIA value not restored"
        Assert-True ($script:F.Registry[$script:ClassPath].PowerMizerEnable.kind -eq "DWord" -and $script:F.Registry[$script:ClassPath].PowerMizerEnable.value -eq 1) "NVIDIA original DWORD lost"
        Assert-True ($script:F.Registry[$script:ClassPath].PerfLevelSrc.kind -eq "String" -and $script:F.Registry[$script:ClassPath].PerfLevelSrc.value -eq "original-mode") "NVIDIA original type/data lost"
    }
    Invoke-FixtureCase "Legacy Video-path NVIDIA backups still restore exact types and values" {
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        $legacy = $script:F.Saved[$plan.manifest_path] | ConvertFrom-Json
        foreach ($row in $legacy.registry) {
            if ($row.name -in @("PowerMizerEnable", "PerfLevelSrc")) { $row.path = $script:VideoPath }
        }
        Add-FixtureValue $script:VideoPath "PowerMizerEnable" "DWord" 0
        Add-FixtureValue $script:VideoPath "PerfLevelSrc" "DWord" 3322
        $script:F.Saved[$plan.manifest_path] = $legacy | ConvertTo-Json -Depth 12
        Save-FixtureRestore $plan
        $restore = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
        Assert-True ($restore.failed.Count -eq 0) "Legacy NVIDIA restore failed: $($restore.failed -join '; ')"
        Assert-True ($script:F.Registry[$script:VideoPath].PowerMizerEnable.kind -eq "DWord" -and $script:F.Registry[$script:VideoPath].PowerMizerEnable.value -eq 1) "Legacy NVIDIA DWORD lost"
        Assert-True ($script:F.Registry[$script:VideoPath].PerfLevelSrc.kind -eq "String" -and $script:F.Registry[$script:VideoPath].PerfLevelSrc.value -eq "original-mode") "Legacy NVIDIA original type/data lost"
    }
    Invoke-FixtureCase "NVIDIA backups reject unrelated Class and Video paths" {
        foreach ($path in @(
            "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0000",
            "HKLM:\SYSTEM\CurrentControlSet\Control\Video\{99999999-9999-4999-8999-999999999999}\0000"
        )) {
            foreach ($name in @("DisableLinesetting", "PowerMizerEnable", "PerfLevelSrc")) {
                $row = [pscustomobject]@{
                    path = $path; name = $name
                    binding = [pscustomobject]@{ kind = "nvidia"; instance_id = $script:Device }
                }
                $errorText = ""
                try { Assert-Reclaim11RegistryBinding -Row $row } catch { $errorText = $_.Exception.Message }
                Assert-True ($errorText -match "registry target changed") "Unbound NVIDIA path accepted: $path"
            }
        }
    }
    Invoke-FixtureCase "Repeated direct and aggregate restores preserve originally absent BCD elements" {
        $script:F.Bcd["{current}"].Remove("useplatformclock")
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Save-FixtureRestore $plan
        foreach ($attempt in 1..2) {
            $result = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
            Assert-True ($result.failed.Count -eq 0 -and -not $script:F.Bcd["{current}"].ContainsKey("useplatformclock")) "Repeated BCD restore failed on attempt $attempt"
        }
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "latency"; path = $script:Manifest; id = $plan.id })
        $result = Restore-Reclaim11Selected -Kinds @("latency") -Root $RepoRoot
        Assert-True ($result.failed.Count -eq 0) "Aggregate replay reported an already restored BCD element as failed"
        Assert-True (@($script:F.Events | Where-Object { $_ -eq "bcd:/deletevalue {current} useplatformclock" }).Count -eq 1) "Already absent BCD element was deleted again"
        Assert-True ($script:F.BcdQueries -gt 0) "BCD absence was not confirmed through the production reader"
    }
    Invoke-FixtureCase "BCD delete refusal remains an aggregate restore failure" {
        $script:F.Bcd["{current}"].Remove("useplatformclock")
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.FailBcdDelete = $true
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "latency"; path = $script:Manifest; id = $plan.id })
        $result = Restore-Reclaim11Selected -Kinds @("latency") -Root $RepoRoot
        Assert-True ($result.failed.Count -eq 1 -and $result.failed[0] -match "BCD access denied") "Genuine BCD delete failure was hidden"
        Assert-True ($script:F.Bcd["{current}"].useplatformclock -eq "No") "Failed BCD deletion mutated the element"
    }
    Invoke-FixtureCase "Failed BCD enumeration cannot confirm restore absence" {
        $script:F.Bcd["{current}"].Remove("useplatformclock")
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.FailBcdRead = $true
        $result = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
        Assert-True ($result.failed.Count -eq 1 -and $result.failed[0] -match "BCD enumeration failure") "Failed BCD read was mistaken for absence"
        Assert-True (@($script:F.Events | Where-Object { $_ -like "bcd:/deletevalue*" }).Count -eq 0) "Deletion followed an unsuccessful BCD read"
    }
    Invoke-FixtureCase "BCD backup read failure prevents tuning mutations" {
        $script:F.FailBcdRead = $true
        $errorText = ""
        try { Invoke-Reclaim11LatencyBake -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "BCD enumeration failure" -and $script:F.Backups -eq 0 -and $script:F.Events.Count -eq 0) "Unread BCD state became an absent-before backup"
    }
    Invoke-FixtureCase "Unavailable BCD executable fails despite a stale successful exit code" {
        $oldRoot = $env:SystemRoot
        $oldPreference = $ErrorActionPreference
        $errorText = ""
        try {
            $env:SystemRoot = $script:Temp
            $global:LASTEXITCODE = 0
            try { & $script:NativeBcdEdit -BcdArgs @("/enum", "{current}") | Out-Null } catch { $errorText = $_.Exception.Message }
        } finally {
            $env:SystemRoot = $oldRoot
        }
        Assert-True (-not [string]::IsNullOrWhiteSpace($errorText) -and $ErrorActionPreference -eq $oldPreference) "Failed invocation became a successful empty BCD read or changed error handling"
    }
    Invoke-FixtureCase "QoL Pack v2 TEST previews all 21 Anti-OEM, Classic Menu, Explorer, and Accessibility keys without mutating" {
        $plan = Invoke-Reclaim11QolPack -Root $RepoRoot -WhatIf
        Assert-True ($plan.registry.Count -eq 21 -and $plan.would.Count -eq 21) "Unexpected QoL v2 plan size: $($plan.registry.Count)"
        Assert-True (@($plan.registry | Where-Object { $_.name -eq "DisableWpbtExecution" -and $_.wanted -eq 1 }).Count -eq 1) "Missing WPBT block"
        Assert-True (@($plan.registry | Where-Object { $_.name -eq "DisableAIDataAnalysis" -and $_.wanted -eq 1 }).Count -eq 1) "Missing Windows AI/Recall block"
        Assert-True (@($plan.registry | Where-Object { $_.name -eq "TaskbarEndTask" -and $_.wanted -eq 1 }).Count -eq 1) "Missing Taskbar End Task"
        Assert-True (@($plan.registry | Where-Object { $_.name -eq "FolderType" -and $_.wanted -ceq "NotSpecified" -and $_.wanted_kind -eq "String" }).Count -eq 1) "Missing Explorer FolderType NotSpecified"
        Assert-True (@($plan.registry | Where-Object { $_.path -eq $script:QolClassicCtxInproc -and $_.name -eq "" -and $_.wanted_kind -eq "String" }).Count -eq 1) "Missing Classic W10 context menu CLSID"
        Assert-True ($script:F.Backups -eq 0 -and $script:F.Events.Count -eq 0) "QoL v2 TEST mutated fixture"
    }
    Invoke-FixtureCase "QoL Pack v2 apply backs up first and restores exact original values, types, and empty Classic Menu CLSID keys" {
        $wpbtPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
        $expPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
        $stickyPath = "HKCU:\Control Panel\Accessibility\StickyKeys"
        Add-FixtureValue $wpbtPath "DisableWpbtExecution" "DWord" 0
        Add-FixtureValue $expPath "LaunchTo" "DWord" 2
        Add-FixtureValue $stickyPath "Flags" "String" "510"
        $plan = Invoke-Reclaim11QolPack -Root $RepoRoot
        Assert-True ($plan.failed.Count -eq 0 -and $plan.applied.Count -eq 21 -and $script:F.Events[0] -eq "backup") "QoL v2 apply failed: $($plan.failed -join '; ')"
        Assert-True ($script:F.Registry[$wpbtPath].DisableWpbtExecution.value -eq 1) "WPBT not enabled"
        Assert-True ($script:F.Registry[$expPath].LaunchTo.value -eq 1) "Explorer LaunchTo not set to This PC"
        Assert-True ($script:F.Registry[$stickyPath].Flags.kind -eq "String" -and $script:F.Registry[$stickyPath].Flags.value -ceq "506") "StickyKeys Flags String not set"
        Assert-True ($script:F.Registry.ContainsKey($script:QolClassicCtxInproc) -and $script:F.Registry[$script:QolClassicCtxInproc][""].value -ceq "") "Classic W10 context menu not created"
        Save-FixtureRestore $plan
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "qol"; path = $script:Manifest; id = $plan.id })
        $restore = Restore-Reclaim11Selected -Kinds @("qol") -Root $RepoRoot
        Assert-True ($restore.failed.Count -eq 0) "QoL v2 aggregate restore failed: $($restore.failed -join '; ')"
        Assert-True ($script:F.Registry[$wpbtPath].DisableWpbtExecution.value -eq 0) "WPBT original value not restored"
        Assert-True ($script:F.Registry[$expPath].LaunchTo.value -eq 2) "Explorer LaunchTo original value not restored"
        Assert-True ($script:F.Registry[$stickyPath].Flags.value -ceq "510") "StickyKeys String original value not restored"
        Assert-True (-not $script:F.Registry.ContainsKey($script:QolClassicCtxInproc)) "Classic W10 InprocServer32 empty key not removed on rollback"
        Assert-True (-not $script:F.Registry.ContainsKey($script:QolClassicCtxClsid)) "Classic W10 CLSID parent empty key not removed on rollback"
    }
    Invoke-FixtureCase "QoL Pack v2 refuses WinPE MiniNT, Restore Point WhatIf works, and Desk Palette preview reports cleanly" {
        $rpPreview = New-Reclaim11RestorePoint -Description "Pre-Test" -WhatIf
        Assert-True ($rpPreview.what_if -and -not $rpPreview.mutate -and $rpPreview.description -eq "Pre-Test") "RestorePoint WhatIf failed"
        $script:F.Pe = $true
        $errorText = ""
        try { Invoke-Reclaim11QolPack -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "WinPE") "QoL did not refuse WinPE"
        $rpErr = ""
        try { New-Reclaim11RestorePoint -Description "Pre-Test" | Out-Null } catch { $rpErr = $_.Exception.Message }
        Assert-True ($rpErr -match "WinPE") "RestorePoint did not refuse WinPE"
        $pal = Start-Reclaim11DeskPalette -Root $script:Temp -WhatIf
        Assert-True ($pal.what_if -and -not $pal.mutate -and -not $pal.found) "Desk Palette WhatIf should report missing cleanly"
    }
    Invoke-FixtureCase "DNS Switcher targets physical Up adapters only, applies IPv4+IPv6, skips Tailscale/disconnected, and restores static+DHCP independently per family" {
        Add-FixtureValue $script:TcpPath "NameServer" "String" "192.168.1.1"
        $tcp6Path = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces\$script:TcpGuid"
        Add-FixtureValue $tcp6Path "NameServer" "String" "2001:db8::53"
        $wifiPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{55555555-5555-4555-8555-555555555555}"
        Add-FixtureValue $wifiPath "NameServer" "String" ""
        $wifi6Path = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces\{55555555-5555-4555-8555-555555555555}"
        Add-FixtureValue $wifi6Path "NameServer" "String" "2001:db8::99"
        $preview = Invoke-Reclaim11DnsTune -Provider Cloudflare -Root $RepoRoot -WhatIf
        Assert-True ($preview.adapters.Count -eq 2 -and $preview.skipped.Count -eq 2 -and $script:F.Events.Count -eq 0) "DNS preview adapter filtering wrong"
        $plan = Invoke-Reclaim11DnsTune -Provider Cloudflare -Root $RepoRoot
        Assert-True ($plan.failed.Count -eq 0 -and $plan.applied.Count -eq 2 -and $script:F.Events[0] -eq "backup") "DNS apply failed"
        Assert-True (($script:F.Dns["Ethernet|IPv4"] -join ",") -eq "1.1.1.1,1.0.0.1") "Ethernet IPv4 DNS not switched to Cloudflare"
        Assert-True (($script:F.Dns["Ethernet|IPv6"] -join ",") -eq "2606:4700:4700::1111,2606:4700:4700::1001") "Ethernet IPv6 DNS not switched to Cloudflare"
        Assert-True (-not $script:F.Dns.ContainsKey("Tailscale|IPv4") -and -not $script:F.Dns.ContainsKey("Tailscale|IPv6")) "Tailscale virtual adapter was mutated"
        Save-FixtureRestore $plan
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "dns"; path = $script:Manifest; id = $plan.id })
        $restore = Restore-Reclaim11Selected -Kinds @("dns") -Root $RepoRoot
        Assert-True ($restore.failed.Count -eq 0) "DNS aggregate restore failed: $($restore.failed -join '; ')"
        Assert-True (($script:F.Dns["Ethernet|IPv4"] -join ",") -eq "192.168.1.1") "Prior static IPv4 DNS not restored on Ethernet"
        Assert-True (($script:F.Dns["Ethernet|IPv6"] -join ",") -eq "2001:db8::53") "Prior static IPv6 DNS not restored on Ethernet"
        Assert-True (@($script:F.Dns["Wi-Fi|IPv4"]).Count -eq 0) "Prior DHCP IPv4 DNS not restored on Wi-Fi"
        Assert-True (($script:F.Dns["Wi-Fi|IPv6"] -join ",") -eq "2001:db8::99") "Prior static IPv6 DNS on Wi-Fi was wiped by IPv4 DHCP reset!"
    }
    Invoke-FixtureCase "DNS Switcher refuses WinPE and non-admin execution" {
        $script:F.Pe = $true
        $err = ""
        try { Invoke-Reclaim11DnsTune -Provider Quad9 -Root $RepoRoot | Out-Null } catch { $err = $_.Exception.Message }
        Assert-True ($err -match "WinPE") "DNS did not refuse WinPE"
        $script:F.Pe = $false; $script:F.Admin = $false; $err = ""
        try { Invoke-Reclaim11DnsTune -Provider Quad9 -Root $RepoRoot | Out-Null } catch { $err = $_.Exception.Message }
        Assert-True ($err -match "elevation") "DNS did not refuse non-admin"
    }
    Invoke-FixtureCase "App-Pack detects pre-existing installs, writes restore.json first, and rollback only removes newly installed apps" {
        [void]$script:F.InstalledApps.Add("7zip.7zip")
        $preview = Invoke-Reclaim11AppsPack -Profile sre-essentials -Root (Join-Path $RepoRoot "godbrain_core\reclaim11") -WhatIf
        Assert-True ($preview.already_present -contains "7zip.7zip" -and $preview.planned_install -notcontains "7zip.7zip" -and $script:F.Events.Count -eq 0) "App-Pack preview failed to preserve pre-existing app"
        $plan = Invoke-Reclaim11AppsPack -Profile sre-essentials -Root (Join-Path $RepoRoot "godbrain_core\reclaim11")
        Assert-True ($plan.failed.Count -eq 0 -and $script:F.Events[0] -eq "backup") "App-Pack apply failed"
        Assert-True ($plan.newly_installed -notcontains "7zip.7zip" -and $plan.newly_installed -contains "voidtools.Everything") "App-Pack newly_installed tracking wrong"
        Save-FixtureRestore $plan
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "apps"; path = $script:Manifest; id = $plan.id })
        $restore = Restore-Reclaim11Selected -Kinds @("apps") -Root $RepoRoot
        Assert-True ($restore.failed.Count -eq 0) "App-Pack rollback failed: $($restore.failed -join '; ')"
        Assert-True ($script:F.InstalledApps.Contains("7zip.7zip")) "Rollback removed pre-existing app!"
        Assert-True (-not $script:F.InstalledApps.Contains("voidtools.Everything")) "Rollback failed to uninstall newly installed app"
    }
    Invoke-FixtureCase "App-Pack rejects invalid package IDs, refuses missing winget/WinPE, and round-trips profile export/import" {
        $badErr = ""
        try { Invoke-Reclaim11AppsPack -PackageIds @("ok.app; calc.exe") -Root (Join-Path $RepoRoot "godbrain_core\reclaim11") -WhatIf | Out-Null } catch { $badErr = $_.Exception.Message }
        Assert-True ($badErr -match "Invalid package id") "Unsafe package id was accepted"
        $profPath = Join-Path $script:Temp "custom-apps.json"
        try {
            Export-Reclaim11AppsProfile -OutPath $profPath -Name "my-rig" -PackageIds @("7zip.7zip", "Brave.Brave") | Out-Null
            $imp = Invoke-Reclaim11AppsPack -ImportProfile $profPath -Root (Join-Path $RepoRoot "godbrain_core\reclaim11") -WhatIf
            Assert-True ($imp.selected.Count -eq 2 -and $imp.selected -contains "Brave.Brave") "Profile export/import round-trip failed"
        } finally {
            if ([IO.File]::Exists($profPath)) { [IO.File]::Delete($profPath) }
        }
        $script:F.WingetPresent = $false
        $wErr = ""
        try { Invoke-Reclaim11AppsPack -Profile sre-essentials -Root (Join-Path $RepoRoot "godbrain_core\reclaim11") | Out-Null } catch { $wErr = $_.Exception.Message }
        Assert-True ($wErr -match "winget") "Missing winget was not refused"
    }
    Invoke-FixtureCase "Audit Report is read-only, computes SHA-256 + before/after delta, and HTML-encodes untrusted strings" {
        $rRoot = Join-Path $RepoRoot "godbrain_core\reclaim11"
        $before = Get-Reclaim11AuditSnapshot -Root $rRoot
        Assert-True (-not $before.mutate -and $before.sha256 -match '^[0-9a-f]{64}$' -and $script:F.Events.Count -eq 0) "Audit before snapshot mutated or bad sha256"
        $script:F.RequireBackup = $false
        $qolPlan = Invoke-Reclaim11QolPack -Root $rRoot
        $after = Get-Reclaim11AuditSnapshot -Root $rRoot
        $diff = Compare-Reclaim11AuditSnapshots -Before $before -After $after
        Assert-True ($diff.change_count -ge 21 -and $diff.qol_delta -eq 21) "Audit diff missed QoL v2 delta: count=$($diff.change_count) qol=$($diff.qol_delta)"
        $after.os.computer = '<script>alert("xss")</script>'
        $html = ConvertTo-Reclaim11AuditHtml -Snapshot $after -Diff $diff
        Assert-True ($html -notmatch '<script>' -and $html -match '&lt;script&gt;' -and $html -match [regex]::Escape($after.sha256)) "Audit HTML failed XSS encoding or sha256 stamp"
        $auditDir = Join-Path $script:Temp "audit-out"
        try {
            $first = Export-Reclaim11AuditReport -Root $rRoot -OutDir $auditDir
            $second = Export-Reclaim11AuditReport -Root $rRoot -OutDir $auditDir -BaselinePath $first.json_path
            Assert-True ([IO.File]::Exists($second.html_path) -and [IO.File]::Exists($second.json_path)) "Exported audit artifacts missing"
        } finally {
            if ([IO.Directory]::Exists($auditDir)) { [IO.Directory]::Delete($auditDir, $true) }
        }
    }
    Invoke-FixtureCase "Snapshots round-trip all supported registry kinds through JSON" {
        $script:F.RequireBackup = $false
        $path = "HKLM:\RECLAIM11_FIXTURE\Types"
        foreach ($spec in @(
            @{ kind = "DWord"; value = -1 }, @{ kind = "QWord"; value = [long]9223372036854775806 },
            @{ kind = "String"; value = "" }, @{ kind = "ExpandString"; value = "%UNCHANGED%\file" },
            @{ kind = "MultiString"; value = @("A", "b") }, @{ kind = "Binary"; value = [byte[]]@(0, 128, 255) },
            @{ kind = "None"; value = [byte[]]@(1, 2) }
        )) {
            Add-FixtureValue $path "Typed" $spec.kind $spec.value
            $before = Get-Reclaim11RegistrySnapshot -Path $path -Name "Typed"
            $roundTrip = $before | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            Set-Reclaim11RegistryDword -Path $path -Name "Typed" -Value 1
            Set-Reclaim11RegistrySnapshot -Path $path -Name "Typed" -Snapshot $roundTrip
            Assert-True (Test-Reclaim11RegistrySnapshotEqual $before (Get-Reclaim11RegistrySnapshot $path "Typed")) "Typed round trip failed: $($spec.kind)"
        }
    }
    Invoke-FixtureCase "Missing hardware produces explicit skips rather than phantom keys" {
        $script:F.Devices = @()
        $script:F.Adapters = @()
        $nic = Invoke-Reclaim11NicTune -Root $RepoRoot -WhatIf
        $latency = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf
        Assert-True ($nic.registry.Count -eq 0 -and $nic.skipped.Count -gt 0 -and $latency.registry.Count -eq 4 -and $latency.skipped.Count -gt 0) "Missing hardware not reported"
        Assert-True ($script:F.Events.Count -eq 0) "Missing hardware created keys"
    }
    Invoke-FixtureCase "Native no-object errors are hardware absence, not discovery success or writes" {
        $script:F.NoDisplayClass = $true
        $script:F.NoAdapterObjects = $true
        $nic = Invoke-Reclaim11NicTune -Root $RepoRoot -WhatIf
        $latency = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf
        Assert-True ($nic.registry.Count -eq 0 -and $nic.would_refuse -eq "no physical Ethernet" -and $latency.skipped.Count -gt 0 -and $script:F.Events.Count -eq 0) "Native missing-hardware result mishandled"
    }
    Invoke-FixtureCase "Missing inspection values are reported without guessed replacements" {
        $path = "HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters"
        $script:F.Registry.Remove($path)
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf
        $item = @($plan.inspection | Where-Object { $_.name -eq "KeyboardDataQueueSize" })
        Assert-True ($item.Count -eq 1 -and -not $item[0].snapshot.exists -and @($plan.registry | Where-Object { $_.name -eq "KeyboardDataQueueSize" }).Count -eq 0) "Missing inspection became a write"
    }
    Invoke-FixtureCase "Backup failure prevents all profile mutations" {
        $script:F.FailBackup = $true
        foreach ($command in @("Invoke-Reclaim11NicTune", "Invoke-Reclaim11LatencyBake")) {
            $errorText = ""
            try { & $command -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
            Assert-True ($errorText -eq "Synthetic backup refusal" -and $script:F.Events.Count -eq 0) "Mutation after failed backup"
        }
    }
    Invoke-FixtureCase "Read denial and malformed device identity fail before backup" {
        $script:F.DeniedPath = $script:VideoPath
        $errorText = ""
        try { Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "access denied" -and $script:F.Events.Count -eq 0) "Denied read became absent data"
        $script:F.DeniedPath = ""
        $script:F.Registry["HKLM:\SYSTEM\CurrentControlSet\Enum\$script:Device\Device Parameters"].VideoID.value = "not-a-guid"
        $errorText = ""
        try { Invoke-Reclaim11LatencyBake -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "VideoID" -and $script:F.Backups -eq 0) "Bad VideoID was accepted"
    }
    Invoke-FixtureCase "Discovery failure is not converted to a no-GPU skip" {
        $script:F.FailDiscovery = $true
        $errorText = ""
        try { Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "discovery failure" -and $script:F.Events.Count -eq 0) "Discovery failure hidden"
    }
    Invoke-FixtureCase "Foreign-vendor and ambiguous video targets are rejected" {
        $script:F.Registry[$script:VideoPath].MatchingDeviceId.value = "PCI\VEN_1002&DEV_1234"
        $errorText = ""
        try { Get-Reclaim11NvidiaRegistryTargets | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "does not match") "Foreign vendor accepted"
        $script:F.Registry[$script:VideoPath].MatchingDeviceId.value = "PCI\VEN_10DE&DEV_1234"
        Add-FixtureGpu "PCI\VEN_10DE&DEV_1234\SECOND" "{4d36e968-e325-11ce-bfc1-08002be10318}\0008" "{22222222-2222-4222-8222-222222222222}"
        $errorText = ""
        try { Get-Reclaim11NvidiaRegistryTargets | Out-Null } catch { $errorText = $_.Exception.Message }
        Assert-True ($errorText -match "Ambiguous") "Ambiguous video mapping accepted"
    }
    Invoke-FixtureCase "Registry write errors are explicit failures, not applied receipts" {
        $script:F.FailWrite = "PerfLevelSrc"
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Assert-True (@($plan.failed | Where-Object { $_ -match "PerfLevelSrc.*Synthetic write refusal" }).Count -eq 1 -and @($plan.applied | Where-Object { $_ -match "PerfLevelSrc" }).Count -eq 0) "Write failure misreported"
        Assert-True ((Format-Reclaim11ActionReport $plan "Latency") -match "FAIL.*PerfLevelSrc") "GUI report hides failure"
    }
    Invoke-FixtureCase "Successful calls with wrong readback cannot claim TCP success" {
        $script:F.IgnoreWrite = "TcpAckFrequency"
        $plan = Invoke-Reclaim11NicTune -Root $RepoRoot
        Assert-True (@($plan.failed | Where-Object { $_ -match "readback mismatch" }).Count -eq 1 -and @($plan.applied | Where-Object { $_ -match "TcpAckFrequency" }).Count -eq 0) "Readback mismatch ignored"
    }
    Invoke-FixtureCase "Restore failure reaches the aggregate restore result" {
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.FailDelete = "DisableLinesetting"
        $script:F.RestoreItems = @([pscustomobject]@{ kind = "latency"; path = $script:Manifest; id = $plan.id })
        $result = Restore-Reclaim11Selected -Kinds @("latency") -Root $RepoRoot
        Assert-True ($result.failed.Count -eq 1 -and $result.failed[0] -match "Synthetic restore refusal") "Aggregate restore hid failure"
    }
    Invoke-FixtureCase "Changed NVIDIA identity blocks old-target restoration" {
        $plan = Invoke-Reclaim11LatencyBake -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.Drivers[$script:Device] = "{4d36e968-e325-11ce-bfc1-08002be10318}\0009"
        $result = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
        Assert-True (@($result.failed | Where-Object { $_ -match "reg:.*(DisableLinesetting|PowerMizerEnable|PerfLevelSrc)" }).Count -eq 3 -and $script:F.Registry[$script:ClassPath].DisableLinesetting.value -eq 1) "Changed GPU target was modified"
    }
    Invoke-FixtureCase "Changed NIC identity blocks old-interface restoration" {
        $plan = Invoke-Reclaim11NicTune -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.Adapters[0].InterfaceGuid = "{77777777-7777-4777-8777-777777777777}"
        $newPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($script:F.Adapters[0].InterfaceGuid)"
        Add-FixtureValue $newPath "TcpAckFrequency" "DWord" 9
        $result = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($result.failed.Count -eq 2 -and $script:F.Registry[$newPath].TcpAckFrequency.value -eq 9) "Changed NIC target was modified"
    }
    Invoke-FixtureCase "The original physical interface can be restored while disconnected" {
        $plan = Invoke-Reclaim11NicTune -Root $RepoRoot
        Save-FixtureRestore $plan
        $script:F.Adapters[0].Status = "Disconnected"
        $result = Restore-Reclaim11NicBackup -Manifest $script:Manifest
        Assert-True ($result.failed.Count -eq 0 -and $script:F.Registry[$script:TcpPath].TcpAckFrequency.value -eq "original-ack") "Disconnected original NIC could not be restored"
    }
    Invoke-FixtureCase "Older NIC and latency restore manifests remain supported" {
        [IO.File]::WriteAllText($script:Manifest, '{"id":"reclaim11-nic-v1","actions":[]}')
        Assert-True ((Restore-Reclaim11NicBackup -Manifest $script:Manifest).failed.Count -eq 0) "Old NIC restore failed"
        $script:F.RequireBackup = $false
        $old = @{ id = "reclaim11-latency-v1"; bcd = @(); power = @(); power_active = ""; registry = @(@{ path = $script:ClassPath; name = "Legacy"; before = 123 }, @{ path = $script:ClassPath; name = "OriginallyAbsent"; before = $null }) }
        [IO.File]::WriteAllText($script:Manifest, ($old | ConvertTo-Json -Depth 8))
        $result = Restore-Reclaim11LatencyBackup -Manifest $script:Manifest
        Assert-True ($result.failed.Count -eq 0 -and $script:F.Registry[$script:ClassPath].Legacy.value -eq 123 -and -not $script:F.Registry[$script:ClassPath].ContainsKey("OriginallyAbsent")) "Old latency restore failed"
    }
    Invoke-FixtureCase "Admin, WinPE and protected-plan gates stay mutation-free" {
        foreach ($gate in @("admin", "pe")) {
            $script:F.Admin = ($gate -ne "admin")
            $script:F.Pe = ($gate -eq "pe")
            foreach ($command in @("Invoke-Reclaim11NicTune", "Invoke-Reclaim11LatencyBake")) {
                $errorText = ""
                try { & $command -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
                Assert-True ($errorText -match "^Refuse:" -and $script:F.Events.Count -eq 0) "$gate guard failed"
            }
        }
        $script:F.Admin = $true
        $script:F.Pe = $false
        foreach ($guid in $script:PowerForbiddenGuid) {
            $script:F.Active = $guid
            $errorText = ""
            try { Invoke-Reclaim11LatencyBake -Root $RepoRoot | Out-Null } catch { $errorText = $_.Exception.Message }
            Assert-True ($errorText -match "^Refuse:" -and $script:F.Events.Count -eq 0) "Protected plan mutated"
        }
    }
    Invoke-FixtureCase "Power selection, missing settings and unique backups remain bounded" {
        $dry = Invoke-Reclaim11LatencyBake -Root $RepoRoot -WhatIf -SwitchHighPerformance
        Assert-True ($dry.power_switch_high_performance -and $script:F.Events.Count -eq 0) "Explicit-switch preview failed"
        $script:F.HpPresent = $false
        $script:F.PowerMissing = $true
        $latency = Invoke-Reclaim11LatencyBake -Root $RepoRoot -SwitchHighPerformance
        Assert-True (-not $latency.power_switch_high_performance -and @($script:F.Events | Where-Object { $_ -like "power:*" }).Count -eq 0) "Missing plan/settings fabricated"
        $nic = Invoke-Reclaim11NicTune -Root $RepoRoot
        Assert-True ($latency.manifest_path -ne $nic.manifest_path -and $script:F.Saved.Count -eq 2) "Backups collided"
    }

    Invoke-FixtureCase "Documented power identifiers match the implemented scheme, subgroups and settings" {
        $readme = Get-Content -LiteralPath (Join-Path $RepoRoot "godbrain_core\reclaim11\README.md") -Raw
        foreach ($id in @($script:PowerHighPerfGuid) + @($script:PowerAcBake | ForEach-Object { $_.Sub; $_.Setting })) {
            Assert-True ($readme.Contains($id)) "README omits implemented power identifier $id"
        }
        Assert-True ($readme.Contains("Current AC Power Setting Index")) "README must identify the current locale-dependent parser"
    }
    Invoke-FixtureCase "PREP prefers v15 and preserves explicit legacy ISO discovery" {
        $tokens = $null
        $errors = $null
        $source = Get-Content -LiteralPath (Join-Path $ps1 "Reclaim11.ps1") -Raw -Encoding UTF8
        $ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) "Launcher parse failed"
        $helper = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Get-Reclaim11PrepIsoPath"
        }, $true)
        Assert-True ($null -ne $helper) "Missing ISO discovery helper"
        & {
            function Test-Path {
                param([string]$LiteralPath)
                $isoFiles -contains (Split-Path -Leaf $LiteralPath)
            }
            . ([scriptblock]::Create($helper.Extent.Text))
            $isoFiles = @("Reclaim11-WinPE-v14.iso", "Reclaim11-WinPE-v15.iso")
            $info = Get-Reclaim11PrepIsoPath
            Assert-True ($info.have -and $info.iso -eq "C:\Reclaim11\Reclaim11-WinPE-v15.iso") "v15 was not preferred"
            $isoFiles = @("Reclaim11-WinPE-v14.iso")
            $info = Get-Reclaim11PrepIsoPath
            Assert-True ($info.have -and $info.iso -eq "C:\Reclaim11\Reclaim11-WinPE-v14.iso") "Legacy v14 ISO discovery changed"
            $isoFiles = @()
            $info = Get-Reclaim11PrepIsoPath
            Assert-True (-not $info.have -and $info.want -eq "C:\Reclaim11\Reclaim11-WinPE-v15.iso") "Missing ISO did not request a v15 build"
        }
    }
    Invoke-FixtureCase "Restore order uses exact receipt times across same-second legacy/new stamps" {
        $specs = @(
            @{ stamp = "20261024T120000Z"; at = "2026-10-24T12:00:00.9000000Z" },
            @{ stamp = "20261024T120000Z-0000001-fixture"; at = "2026-10-24T12:00:00.1000000Z" },
            @{ stamp = "20261024T120000Z-0000002-fixture"; at = "2026-10-24T13:00:00.0500000+01:00" },
            @{ stamp = "invalid-time-fixture"; at = "not-a-timestamp" }
        )
        $dirs = @()
        try {
            foreach ($spec in $specs) {
                $dir = Join-Path $script:Temp $spec.stamp
                $null = [IO.Directory]::CreateDirectory($dir)
                $dirs += $dir
                if ($spec.at -eq "not-a-timestamp") { continue }
                [IO.File]::WriteAllText((Join-Path $dir "restore.json"), (
                    @{ id = "reclaim11-nic-v1"; at = $spec.at } | ConvertTo-Json
                ))
            }
            $items = @(& $script:ReadRestoreManifests)
            Assert-True (($items.stamp -join "|") -eq (($specs[0..2].stamp) -join "|")) "Same-second restore chronology changed with legacy/new directory formats or lost timestamp precision"
            [IO.File]::WriteAllText((Join-Path $dirs[3] "restore.json"), (
                @{ id = "reclaim11-nic-v1"; at = $specs[3].at } | ConvertTo-Json
            ))
            $rejected = $false
            try { $null = & $script:ReadRestoreManifests } catch { $rejected = $_.Exception.Message -like "*Invalid restore timestamp*" }
            Assert-True $rejected "An invalid timestamp silently acquired a restore position"
        } finally {
            foreach ($dir in $dirs) {
                $file = Join-Path $dir "restore.json"
                if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
                [IO.Directory]::Delete($dir, $false)
            }
        }
    }
    foreach ($path in @("inventory.ps1", "nic_tune.ps1", "latency_bake.ps1", "qol_pack.ps1", "dns_tune.ps1", "apps_pack.ps1", "audit_report.ps1", "restore.ps1", "Reclaim11.ps1")) {
        $tokens = $null; $errors = $null
        $source = [IO.File]::ReadAllText((Join-Path $ps1 $path), [Text.Encoding]::UTF8)
        $null = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) "Parse errors in $path"
    }
    $script:Cases.Add("Affected UTF-8 source syntax parses; GUI execution is not part of the PS5.1 fixtures")
    if ($CaptureUi) {
        if ([string]::IsNullOrWhiteSpace($ReceiptPath)) { throw "-CaptureUi needs -ReceiptPath for its images" }
        Add-Type -AssemblyName PresentationFramework, PresentationCore
        [System.Windows.Media.RenderOptions]::ProcessRenderMode = "SoftwareOnly"
        $reader = [Xml.XmlReader]::Create([IO.StringReader]::new([IO.File]::ReadAllText((Join-Path $RepoRoot "godbrain_core\reclaim11\ui\MainWindow.xaml"))))
        try { $window = [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Dispose() }
        $window.ShowActivated = $false; $window.ShowInTaskbar = $false
        $window.WindowStartupLocation = "Manual"; $window.Left = -20000; $window.Top = -20000
        try {
            foreach ($name in @("BtnNoobNic", "BtnNoobIntelNic", "BtnIntelNic", "BtnNoobLatency", "BtnNoobQol", "BtnNoobDns", "BtnNoobApps", "BtnNoobAudit", "BtnAudit", "RowNic", "RowLatency", "RowQol", "RowDns", "RowApps")) {
                $control = $window.FindName($name)
                Assert-True ($null -ne $control) "Missing control $name"
                for ($node = $control; $null -ne $node; $node = [Windows.LogicalTreeHelper]::GetParent($node)) {
                    if ($node -is [Windows.UIElement]) { $node.Visibility = "Visible" }
                }
                $window.Show(); $window.UpdateLayout()
                $window.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
                $width = [int][Math]::Ceiling($control.ActualWidth)
                $height = [int][Math]::Ceiling($control.ActualHeight)
                Assert-True ($width -gt 0 -and $height -gt 0) "Empty UI layout $name"
                $visual = [Windows.Media.DrawingVisual]::new()
                $drawing = $visual.RenderOpen()
                try { $drawing.DrawRectangle([Windows.Media.VisualBrush]::new($control), $null, [Windows.Rect]::new(0, 0, $width, $height)) } finally { $drawing.Close() }
                $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new($width, $height, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
                $bitmap.Render($visual)
                $pixels = [byte[]]::new($width * $height * 4)
                $bitmap.CopyPixels($pixels, $width * 4, 0)
                $text = 0
                for ($i = 0; $i -lt $pixels.Length; $i += 4) {
                    if ($pixels[$i + 3] -gt 0 -and $pixels[$i] -gt 150 -and $pixels[$i + 1] -gt 150 -and $pixels[$i + 2] -gt 150) { $text++ }
                }
                Assert-True ($text -gt 20) "Blank UI capture $name"
                $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
                $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
                $stream = [IO.File]::Create((Join-Path (Split-Path -Parent $ReceiptPath) "$name.png"))
                try { $encoder.Save($stream) } finally { $stream.Dispose() }
            }
            Assert-True ($window.FindName("BtnNoobNic").Content -match "TCP" -and $window.FindName("BtnNoobLatency").Content -match "NVIDIA") "UI hides added actions"
        } finally { $window.Close() }
        $script:Cases.Add("Both UI routes render with visible text; no event handlers/optimizer run")
    }
    if ($ReceiptPath) {
        [ordered]@{ ok = $true; intel_only = [bool]$IntelOnly; cases = @($script:Cases); real_registry_writes = 0; real_adapter_writes = 0; real_bcd_writes = 0; real_power_writes = 0; vm_suite_run = $false } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $ReceiptPath -Encoding UTF8
    }
    Write-Output ("PASS: {0} offline Reclaim11 cases; all host mutations mocked." -f $script:Cases.Count)
} finally {
    if ([IO.File]::Exists($script:Manifest)) { [IO.File]::Delete($script:Manifest) }
    [IO.Directory]::Delete($script:Temp, $false)
}
