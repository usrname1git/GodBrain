# Shows exact Windows physical RAM usage, kernel pools/drivers, Windows OS vs App split,
# Top N overall RAM consumers, and Top N Windows OS / service processes with resolved service names.
[CmdletBinding()]
param(
    [ValidateRange(1, 50)]
    [int]$Top = 5,

    [switch]$NoExplorer,

    [switch]$Banner,

    [switch]$RamMap
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$os = Get-CimInstance Win32_OperatingSystem
$reg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$ubr = "$($reg.CurrentBuild).$($reg.UBR) ($($reg.DisplayVersion))"
$up = (Get-Date) - $os.LastBootUpTime

$totGB  = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
$freeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
$usedGB = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
$usedPct = if ($totGB -gt 0) { [math]::Round(($usedGB / $totGB) * 100, 1) } else { 0 }

$pagedMB = 0.0; $nonpagedMB = 0.0; $driverMB = 0.0
try {
    $counters = (Get-Counter '\Memory\Pool Paged Resident Bytes','\Memory\Pool Nonpaged Bytes','\Memory\System Driver Resident Bytes' -ErrorAction Stop).CounterSamples
    foreach ($s in $counters) {
        $name = $s.Path.Split('\')[-1].ToLowerInvariant()
        if ($name -like '*paged resident*') { $pagedMB = [math]::Round($s.CookedValue / 1MB, 1) }
        elseif ($name -like '*nonpaged*')   { $nonpagedMB = [math]::Round($s.CookedValue / 1MB, 1) }
        elseif ($name -like '*driver*')     { $driverMB = [math]::Round($s.CookedValue / 1MB, 1) }
    }
} catch {}
$kernGB = [math]::Round(($pagedMB + $nonpagedMB + $driverMB) / 1024, 2)

$svcList = @(Get-CimInstance Win32_Service -Filter "State='Running'")
$svcByPid = @{}
foreach ($svc in $svcList) {
    $procId = [int]$svc.ProcessId
    if ($procId -gt 0) {
        if (-not $svcByPid.ContainsKey($procId)) {
            $svcByPid[$procId] = [System.Collections.Generic.List[string]]::new()
        }
        $svcByPid[$procId].Add([string]$svc.Name)
    }
}

# Exact Task Manager "Memory" metric: Working Set - Private (excludes shared DLL double-counting & paged-out commit)
$pwsByPid = @{}
try {
    Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop | Where-Object { $_.IDProcess -gt 0 } | ForEach-Object {
        $pwsByPid[[int]$_.IDProcess] = [math]::Round($_.WorkingSetPrivate / 1MB, 1)
    }
} catch {}

$winNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
    'Registry','Memory Compression','System','Secure System','csrss','smss','wininit',
    'services','lsass','winlogon','fontdrvhost','dwm','sihost','svchost','explorer',
    'ShellExperienceHost','StartMenuExperienceHost','SearchHost','TextInputHost',
    'ctfmon','RuntimeBroker','audiodg','spoolsv','WmiPrvSE','taskhostw','conhost',
    'dllhost','dasHost','LsaIso','ApplicationFrameHost','SecurityHealthService'
), [System.StringComparer]::OrdinalIgnoreCase)

$sysRootPrefix = "$env:SystemRoot\"
$procs = @(Get-Process | ForEach-Object {
    $exePath = try { $_.Path } catch { $null }
    $isWin = ($_.Id -in 0, 4) -or $winNames.Contains($_.ProcessName) -or ($exePath -and $exePath.StartsWith($sysRootPrefix, [System.StringComparison]::OrdinalIgnoreCase))
    $svcs = if ($svcByPid.ContainsKey($_.Id)) { $svcByPid[$_.Id] -join ',' } else { '' }
    $pwsMB = if ($pwsByPid.ContainsKey($_.Id)) { $pwsByPid[$_.Id] } else { [math]::Round($_.WorkingSet64 / 1MB, 1) }
    [pscustomobject]@{
        Name      = $_.ProcessName
        PID       = $_.Id
        RamMB     = $pwsMB
        CommitMB  = [math]::Round($_.PrivateMemorySize64 / 1MB, 1)
        WorkSetMB = [math]::Round($_.WorkingSet64 / 1MB, 1)
        IsWindows = $isWin
        Services  = $svcs
    }
})

$winProcs = @($procs | Where-Object { $_.IsWindows -and (-not $NoExplorer -or $_.Name -ine 'explorer') })
$winRamGB = [math]::Round((($winProcs | Measure-Object RamMB -Sum).Sum) / 1024, 2)
$winNoExpRamGB = [math]::Round((($procs | Where-Object { $_.IsWindows -and $_.Name -ine 'explorer' } | Measure-Object RamMB -Sum).Sum) / 1024, 2)
$expRamMB = [math]::Round((($procs | Where-Object { $_.Name -ieq 'explorer' } | Measure-Object RamMB -Sum).Sum), 1)
$svcOnlyRamGB = [math]::Round((($procs | Where-Object { $_.Services -ne '' } | Measure-Object RamMB -Sum).Sum) / 1024, 2)
$appRamGB = [math]::Round((($procs | Where-Object { -not $_.IsWindows } | Measure-Object RamMB -Sum).Sum) / 1024, 2)
$winPlusKernGB = [math]::Round($winRamGB + $kernGB, 2)

Write-Host ""
if ($Banner) {
    $bannerScript = Join-Path $PSScriptRoot 'New-AnsiBanner.ps1'
    if (Test-Path -LiteralPath $bannerScript) {
        & $bannerScript -Text 'W11 IoT LTSC' -Theme OldGlory
        Write-Host ""
    }
}
Write-Host ("=== {0} | Build {1} | Uptime {2}h {3}m ===" -f $os.Caption.Trim(), $ubr, [int]$up.TotalHours, $up.Minutes) -ForegroundColor Cyan
Write-Host ("Physical RAM In Use : {0} GB / {1} GB ({2}%, {3} GB free) | Running Services: {4} | Processes: {5}" -f $usedGB, $totGB, $usedPct, $freeGB, $svcList.Count, $procs.Count) -ForegroundColor White
$expTag = if ($NoExplorer) { " (excl. explorer.exe ${expRamMB} MB)" } else { " (excl. explorer.exe: ${winNoExpRamGB} GB OS procs)" }
Write-Host ("Windows OS + Kernel : ~{0} GB total{1} | OS Procs (PrivWS): {2} GB | Services-only: {3} GB | Kernel: {4} GB [Paged {5} MB, NonPaged {6} MB, Drivers {7} MB]" -f $winPlusKernGB, $expTag, $winRamGB, $svcOnlyRamGB, $kernGB, $pagedMB, $nonpagedMB, $driverMB) -ForegroundColor Green
Write-Host ("User / App Procs    : {0} GB Private Working Set (Task Manager metric; excludes shared DLL double-counting)" -f $appRamGB) -ForegroundColor DarkGray

Write-Host "`n-- Top $Top Overall RAM Consumers (grouped, Task Manager PrivateWS) --" -ForegroundColor Yellow
$procs | Where-Object { -not $NoExplorer -or $_.Name -ine 'explorer' } | Group-Object Name | ForEach-Object {
    [pscustomobject]@{
        Process  = $_.Name
        Count    = $_.Count
        RamMB    = [math]::Round(($_.Group | Measure-Object RamMB -Sum).Sum, 1)
        CommitMB = [math]::Round(($_.Group | Measure-Object CommitMB -Sum).Sum, 1)
        Scope    = if ($_.Group[0].IsWindows) { 'Windows' } else { 'App' }
    }
} | Sort-Object RamMB -Descending | Select-Object -First $Top | Format-Table -AutoSize

$winTitle = if ($NoExplorer) { "-- Top $Top Windows OS / Service Processes (excl. explorer.exe, PrivateWS) --" } else { "-- Top $Top Windows OS / Service Processes (Task Manager PrivateWS) --" }
Write-Host $winTitle -ForegroundColor Yellow
$winProcs | Sort-Object RamMB -Descending | Select-Object -First $Top Name, PID, RamMB, CommitMB, Services | Format-Table -AutoSize

if ($RamMap) {
    $ramMapExe = 'C:\Tools\SysInternals\RAMMap64.exe'
    if (Test-Path -LiteralPath $ramMapExe) {
        Start-Process -FilePath $ramMapExe
    } else {
        Write-Warning "RAMMap64.exe not found at $ramMapExe"
    }
}
