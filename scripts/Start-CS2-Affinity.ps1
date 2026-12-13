<#
.SYNOPSIS
    Launches CS2 with CPU affinity pinned to P-cores / primary CCD minus Core 0, then exits.
    No background service, no scheduled task, no resident process.
	
.DESCRIPTION
    - Reads exact CPU core & L3 cache topology via Win32 GetLogicalProcessorInformationEx.
    - Intel hybrid (P + E cores): selects P-cores only.
    - AMD dual-CCD: selects the single CCD with the largest L3 cache (X3D CCD, or CCD 0 if equal).
    - Drops physical Core 0 (logical CPU 0 + its HT/SMT sibling if enabled) -> e.g. cores 1-7 or 1-5.
    - Applies affinity via steam.exe inheritance before launching CS2, then restores steam.exe
      and exits immediately so no handle is opened to cs2.exe.
      Use -Direct to set cs2.exe directly instead (may be blocked by kernel anti-cheats).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Start-CS2-Affinity.ps1
    Launches CS2 with inherited affinity from steam.exe (desktop shortcut target).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Start-CS2-Affinity.ps1 -DryRun
    Displays detected CPU topology and target affinity mask without launching CS2.
#>
[CmdletBinding()]
param(
    [string]$SteamExe = "",
    [int]$TimeoutSeconds = 45,
    [switch]$Direct,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

function Resolve-SteamExe {
    param([string]$ExplicitPath)
    if ($ExplicitPath -and (Test-Path -LiteralPath $ExplicitPath)) { return $ExplicitPath }
    $reg = Get-ItemProperty -Path "HKCU:\Software\Valve\Steam" -Name "SteamExe" -ErrorAction SilentlyContinue
    if ($reg -and $reg.SteamExe -and (Test-Path -LiteralPath $reg.SteamExe)) { return $reg.SteamExe }
    foreach ($candidate in @(
        "C:\Program Files (x86)\Steam\steam.exe",
        "C:\Program Files\Steam\steam.exe"
    )) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw "Could not locate steam.exe. Pass -SteamExe 'C:\path\to\steam.exe'."
}

if (-not ("Cs2CpuTopology" -as [type])) {
    Add-Type -IgnoreWarnings -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public sealed class Cs2CoreInfo {
    public ulong Mask;
    public byte EfficiencyClass;
}

public sealed class Cs2L3Info {
    public ulong Mask;
    public uint SizeBytes;
}

public static class Cs2CpuTopology {
    private const int RelationProcessorCore = 0;
    private const int RelationCache = 2;
    private const int ERROR_INSUFFICIENT_BUFFER = 122;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetLogicalProcessorInformationEx(
        int relationshipType, IntPtr buffer, ref uint returnedLength);

    private static IntPtr QueryBuffer(int relation, out uint length) {
        length = 0;
        GetLogicalProcessorInformationEx(relation, IntPtr.Zero, ref length);
        if (length == 0 || Marshal.GetLastWin32Error() != ERROR_INSUFFICIENT_BUFFER) {
            throw new InvalidOperationException("GetLogicalProcessorInformationEx size query failed (" + relation + ").");
        }
        IntPtr buffer = Marshal.AllocHGlobal((int)length);
        if (!GetLogicalProcessorInformationEx(relation, buffer, ref length)) {
            Marshal.FreeHGlobal(buffer);
            throw new InvalidOperationException("GetLogicalProcessorInformationEx failed (" + relation + ").");
        }
        return buffer;
    }

    private static ulong ReadAffinityMask(IntPtr entry, int offset) {
        return IntPtr.Size == 8
            ? unchecked((ulong)Marshal.ReadInt64(entry, offset))
            : (uint)Marshal.ReadInt32(entry, offset);
    }

    public static Cs2CoreInfo[] GetCores() {
        uint length;
        IntPtr buffer = QueryBuffer(RelationProcessorCore, out length);
        try {
            var cores = new List<Cs2CoreInfo>();
            int offset = 0;
            while (offset < (int)length) {
                IntPtr entry = IntPtr.Add(buffer, offset);
                int relationship = Marshal.ReadInt32(entry, 0);
                int size = Marshal.ReadInt32(entry, 4);
                if (size <= 0) break;
                if (relationship == RelationProcessorCore) {
                    // PROCESSOR_RELATIONSHIP at +8: EfficiencyClass +9, GroupCount +30, GroupMask[0].Mask +32, Group +(32+IntPtr.Size)
                    byte eff = Marshal.ReadByte(entry, 9);
                    ushort groupCount = (ushort)Marshal.ReadInt16(entry, 30);
                    if (groupCount > 0) {
                        ushort group = (ushort)Marshal.ReadInt16(entry, 32 + IntPtr.Size);
                        if (group == 0) {
                            ulong mask = ReadAffinityMask(entry, 32);
                            if (mask != 0) cores.Add(new Cs2CoreInfo { Mask = mask, EfficiencyClass = eff });
                        }
                    }
                }
                offset += size;
            }
            return cores.ToArray();
        } finally {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public static Cs2L3Info[] GetL3Caches() {
        uint length;
        IntPtr buffer = QueryBuffer(RelationCache, out length);
        try {
            var caches = new List<Cs2L3Info>();
            int offset = 0;
            while (offset < (int)length) {
                IntPtr entry = IntPtr.Add(buffer, offset);
                int relationship = Marshal.ReadInt32(entry, 0);
                int size = Marshal.ReadInt32(entry, 4);
                if (size <= 0) break;
                if (relationship == RelationCache) {
                    // CACHE_RELATIONSHIP at +8: Level +8, CacheSize +12, GroupMask.Mask +40, Group +(40+IntPtr.Size)
                    byte level = Marshal.ReadByte(entry, 8);
                    if (level == 3) {
                        ushort group = (ushort)Marshal.ReadInt16(entry, 40 + IntPtr.Size);
                        if (group == 0) {
                            uint cacheSize = (uint)Marshal.ReadInt32(entry, 12);
                            ulong mask = ReadAffinityMask(entry, 40);
                            if (mask != 0) caches.Add(new Cs2L3Info { Mask = mask, SizeBytes = cacheSize });
                        }
                    }
                }
                offset += size;
            }
            return caches.ToArray();
        } finally {
            Marshal.FreeHGlobal(buffer);
        }
    }
}
"@
}

function Get-MaskBits([uint64]$Mask) {
    $bits = New-Object System.Collections.Generic.List[int]
    for ($b = 0; $b -lt 64; $b++) {
        if (($Mask -band ([uint64]1 -shl $b)) -ne 0) { $bits.Add($b) }
    }
    return $bits.ToArray()
}

function ConvertTo-AffinityIntPtr([uint64]$Mask) {
    if ([IntPtr]::Size -eq 8) {
        return [IntPtr]::new([BitConverter]::ToInt64([BitConverter]::GetBytes($Mask), 0))
    }
    if ($Mask -gt [uint32]::MaxValue) {
        throw ("Affinity mask 0x{0:X} exceeds 32-bit host width. Run under 64-bit PowerShell." -f $Mask)
    }
    return [IntPtr]::new([BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Mask), 0))
}

function Test-ProcessRunning([string]$Name) {
    $procs = @([System.Diagnostics.Process]::GetProcessesByName($Name))
    try {
        return ($procs.Count -gt 0)
    } finally {
        foreach ($p in $procs) { $p.Dispose() }
    }
}

function Wait-ForProcessName {
    param(
        [string]$Name,
        [int]$Seconds,
        [switch]$ReturnProcesses
    )
    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $Seconds))
    do {
        $procs = @([System.Diagnostics.Process]::GetProcessesByName($Name))
        if ($procs.Count -gt 0) {
            if ($ReturnProcesses) { return $procs }
            foreach ($p in $procs) { $p.Dispose() }
            return $true
        }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 500
    } while ($true)
    if ($ReturnProcesses) { return @() }
    return $false
}

$cpuName = (Get-ItemProperty -Path "HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0" -Name "ProcessorNameString" -ErrorAction SilentlyContinue).ProcessorNameString
if ([string]::IsNullOrWhiteSpace($cpuName)) { $cpuName = "Unknown CPU" } else { $cpuName = $cpuName.Trim() }

$allCores = @([Cs2CpuTopology]::GetCores())
$l3Caches = @([Cs2CpuTopology]::GetL3Caches())

if ($allCores.Count -eq 0) { throw "Could not read CPU core topology." }

[uint64]$allMask = 0
foreach ($c in $allCores) { $allMask = $allMask -bor [uint64]$c.Mask }
$totalLogical = (Get-MaskBits $allMask).Count

# 1. Select P-cores (highest EfficiencyClass) on hybrid CPUs; all cores on uniform CPUs.
$maxEff = ($allCores | Measure-Object -Property EfficiencyClass -Maximum).Maximum
$selectedCores = @($allCores | Where-Object { $_.EfficiencyClass -eq $maxEff })
$isHybrid = ($selectedCores.Count -lt $allCores.Count)

# 2. On multi-CCD CPUs (multiple distinct L3 domains overlapping selected cores), stay on one CCD (largest L3 = X3D CCD).
[uint64]$selectedMask = 0
foreach ($c in $selectedCores) { $selectedMask = $selectedMask -bor [uint64]$c.Mask }
$relevantL3 = @($l3Caches | Where-Object { ([uint64]$_.Mask -band $selectedMask) -ne 0 })

if ($relevantL3.Count -eq 0) {
    $ccdNote = "L3 unknown"
} elseif ($relevantL3.Count -eq 1) {
    $ccdNote = ("single L3 ({0} MB)" -f [Math]::Round($relevantL3[0].SizeBytes / 1MB))
} else {
    $bestL3 = $relevantL3 | Sort-Object -Property @{Expression = { $_.SizeBytes }; Descending = $true}, @{Expression = { [uint64]$_.Mask }; Ascending = $true} | Select-Object -First 1
    $selectedCores = @($selectedCores | Where-Object { ([uint64]$_.Mask -band [uint64]$bestL3.Mask) -ne 0 })
    $ccdNote = ("multi-CCD ({0} L3 domains) -> selected {1} MB L3 CCD" -f $relevantL3.Count, [Math]::Round($bestL3.SizeBytes / 1MB))
}

# 3. Drop physical Core 0 (logical CPU 0 + its HT/SMT sibling if enabled) when present.
$finalCores = @($selectedCores | Where-Object { ([uint64]$_.Mask -band [uint64]1) -eq 0 })
if ($finalCores.Count -eq 0) { $finalCores = $selectedCores }

[uint64]$affinityMask = 0
foreach ($c in $finalCores) {
    $affinityMask = $affinityMask -bor [uint64]$c.Mask
}

$logicalIds = Get-MaskBits $affinityMask
$smtEnabled = (@($selectedCores | Where-Object { ([uint64]$_.Mask -band ([uint64]$_.Mask - 1)) -ne 0 }).Count -gt 0)

Write-Host ("CPU       : {0}" -f $cpuName)
Write-Host ("Topology  : {0} physical / {1} logical | Hybrid={2} | HT/SMT={3} | {4}" -f $allCores.Count, $totalLogical, $isHybrid, $smtEnabled, $ccdNote)
Write-Host ("CS2 Cores : {0} physical cores (logical CPUs: {1}) | Mask=0x{2:X}" -f $finalCores.Count, ($logicalIds -join ","), $affinityMask)

if ($DryRun) {
    Write-Host "DryRun: not launching CS2."
    exit 0
}

$steamPath = Resolve-SteamExe $SteamExe
$affinityPtr = ConvertTo-AffinityIntPtr $affinityMask

if ($Direct) {
    if (-not (Test-ProcessRunning "cs2")) {
        Start-Process -FilePath $steamPath -ArgumentList @("-applaunch", "730")
    }
    $procs = @(Wait-ForProcessName -Name "cs2" -Seconds $TimeoutSeconds -ReturnProcesses)
    if ($procs.Count -eq 0) {
        Write-Warning ("cs2.exe did not start within {0}s." -f $TimeoutSeconds)
        exit 1
    }
    $appliedCount = 0
    try {
        foreach ($p in $procs) {
            try {
                $p.ProcessorAffinity = $affinityPtr
                $appliedCount++
                Write-Host ("Applied affinity 0x{0:X} directly to cs2.exe (PID {1}). Exiting." -f $affinityMask, $p.Id)
            } catch {
                Write-Warning ("Could not set affinity on cs2.exe (PID {0}): {1} (likely protected by anti-cheat; run without -Direct to inherit from steam.exe)" -f $p.Id, $_.Exception.Message)
            }
        }
    } finally {
        foreach ($p in $procs) { $p.Dispose() }
    }
    if ($appliedCount -eq 0) { exit 1 }
    exit 0
}

# Default (AC-friendly): inherit affinity from steam.exe, never open a handle to cs2.exe.
if (Test-ProcessRunning "cs2") {
    Write-Warning "cs2.exe is already running. Close CS2 first (or use -Direct if no kernel AC is active)."
    exit 1
}

$steamProcs = @([System.Diagnostics.Process]::GetProcessesByName("steam"))
if ($steamProcs.Count -eq 0) {
    Write-Host "Starting Steam..."
    Start-Process -FilePath $steamPath
    if (-not (Wait-ForProcessName -Name "steam" -Seconds 30)) {
        throw "steam.exe did not start in time."
    }
    # Allow Steam bootstrapper/updater to settle, then re-query live steam.exe PIDs.
    Start-Sleep -Seconds 3
    $steamProcs = @(Wait-ForProcessName -Name "steam" -Seconds 15 -ReturnProcesses)
    if ($steamProcs.Count -eq 0) { throw "steam.exe exited during startup." }
}

$savedSteamAffinity = @{}
try {
    try {
        foreach ($sp in $steamProcs) {
            $savedSteamAffinity[$sp.Id] = $sp.ProcessorAffinity
            $sp.ProcessorAffinity = $affinityPtr
        }
    } finally {
        foreach ($sp in $steamProcs) { $sp.Dispose() }
    }

    Write-Host ("Launching CS2 via Steam (inheriting mask 0x{0:X})..." -f $affinityMask)
    Start-Process -FilePath $steamPath -ArgumentList @("-applaunch", "730")

    if (Wait-ForProcessName -Name "cs2" -Seconds $TimeoutSeconds) {
        Write-Host ("cs2.exe detected with inherited mask 0x{0:X}. Restoring steam.exe affinity and exiting." -f $affinityMask)
    } else {
        Write-Warning ("cs2.exe did not appear within {0}s. Restoring steam.exe affinity." -f $TimeoutSeconds)
    }
} finally {
    foreach ($pidKey in $savedSteamAffinity.Keys) {
        $p = $null
        try {
            $p = [System.Diagnostics.Process]::GetProcessById($pidKey)
            $p.ProcessorAffinity = $savedSteamAffinity[$pidKey]
        } catch {
            Write-Warning ("Could not restore affinity on steam.exe (PID {0}): {1}" -f $pidKey, $_.Exception.Message)
        } finally {
            if ($p) { $p.Dispose() }
        }
    }
}