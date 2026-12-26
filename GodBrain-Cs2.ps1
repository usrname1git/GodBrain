# Shared CS2 gate. Dot-source from Start / Heal / Start-CS2 / Watch-Cs2Pause.
# Start-CS2 pauses and launches only. Explicit desk actions release the hold;
# neither game exit nor a timer may restart models, tasks or Tailscale.

function Test-Cs2Running {
    # Do not use Get-Process here: the PowerShell host can steal focus
    # from exclusive-fullscreen CS2 on each poll.
    $procs = [System.Diagnostics.Process]::GetProcessesByName("cs2")
    return [bool]($procs -and $procs.Length -gt 0)
}

function Get-Cs2PauseStatePath([string]$RepoRoot) {
    return (Join-Path $RepoRoot "logs\cs2-pause.json")
}

function Read-Cs2PauseState([string]$RepoRoot, [switch]$ForShutdown) {
    $path = Get-Cs2PauseStatePath $RepoRoot
    $blank = [ordered]@{
        version    = 2
        paused     = $false
        suspended  = $false
        last_error = $null
        last_seen  = $null
        last_action = "none"
        at         = $null
    }
    if (-not (Test-Path -LiteralPath $path)) { return $blank }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        $obj = $raw | ConvertFrom-Json
        if ($obj.paused -isnot [bool] -or
            ($null -ne $obj.suspended -and $obj.suspended -isnot [bool])) {
            throw "Pause/completion flags must be booleans."
        }
        $blank.paused = $obj.paused
        if ($null -ne $obj.suspended) { $blank.suspended = $obj.suspended }
        $blank.last_error = $obj.last_error
        $blank.last_seen = $obj.last_seen
        $blank.last_action = $obj.last_action
        $blank.at = $obj.at
        return $blank
    } catch {
        if ($ForShutdown) {
            Write-Warning "CS2 pause state is invalid; replacing it with a shutdown hold: $($_.Exception.Message)"
            return $blank
        }
        throw "CS2 pause state is invalid: $($_.Exception.Message)"
    }
}

function Write-Cs2PauseState([string]$RepoRoot, $State) {
    $dir = Join-Path $RepoRoot "logs"
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir | Out-Null
    }
    $path = Get-Cs2PauseStatePath $RepoRoot
    $State.at = (Get-Date).ToUniversalTime().ToString("o")
    $tmp = $path + ".tmp"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, ($State | ConvertTo-Json), $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Test-GodBrainColiShouldSleep([string]$RepoRoot) {
    if (Test-Cs2Running) { return $true }
    $st = Read-Cs2PauseState $RepoRoot
    return [bool]$st.paused
}

function Get-GodBrainCs2PauseTasks {
    return @("GodBrainWatch", "GodBrainLogon", "GodBrainCs2Pause",
        "GodBrainGymWatch", "GodBrainGymWorker", "GodBrainQwen38", "GodBrainCreationLab")
}

function Test-GodBrainTaskExists([string]$Name) {
    & schtasks.exe /Query /TN $Name 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Test-Cs2ProcessElevated {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Set-GodBrainTaskEnabled([string]$Name, [bool]$Enable) {
    if (-not (Test-GodBrainTaskExists $Name)) {
        Write-Host "cs2: task $Name is not installed; skipped"
        return
    }
    $flag = if ($Enable) { "/ENABLE" } else { "/DISABLE" }
    $out = & schtasks.exe /Change /TN $Name $flag 2>&1
    if ($LASTEXITCODE -eq 0) { return }
    $msg = ($out -join ' ').Trim()
    $wsudo = "C:\Tools\TeamM2\wsudo.exe"
    if ($msg -match 'Access is denied' -and -not (Test-Cs2ProcessElevated) -and (Test-Path -LiteralPath $wsudo -PathType Leaf)) {
        $proc = Start-Process -FilePath $wsudo -ArgumentList @(
            "-A", "-w", "$env:SystemRoot\System32\schtasks.exe", "/Change", "/TN", $Name, $flag
        ) -WindowStyle Hidden -Wait -PassThru
        if ($proc.ExitCode -eq 0) { return }
        throw "cs2: task $Name $flag failed via wsudo (exit $($proc.ExitCode)): $msg"
    }
    throw "cs2: task $Name $flag failed: $msg"
}

function Enable-InstalledGodBrainLogon {
    Set-GodBrainTaskEnabled "GodBrainLogon" $true
}

function Test-Cs2ScriptProcess($Process, [string]$Path, [switch]$PowerShell) {
    $escaped = [regex]::Escape($Path)
    if ($PowerShell) {
        return ($Process.Name -match '^(?:pwsh|powershell)\.exe$' -and
            $Process.CommandLine -match "(?:^|\s)-File\s+(?:`"$escaped`"|$escaped)(?:\s|$)")
    }
    return ($Process.Name -match '^python(?:w)?\.exe$' -and
        $Process.CommandLine -match "(?:^|\s)(?:`"$escaped`"|$escaped)(?:\s|$)")
}

function Test-Cs2ModelProcess($Process, [string]$RepoRoot) {
    if (Test-Cs2ScriptProcess $Process "C:\nvme\Qwen3.8-27B-16gb\tools\serve_openai.py") { return $true }
    $kitPython = "C:\nvme\Qwen3.8-27B-16gb\.venv\Scripts\python.exe"
    if ($Process.Name -match '^python(?:w)?\.exe$' -and
        ($Process.ExecutablePath -eq $kitPython -or
         $Process.CommandLine -match ('^(?:"{0}"|{0})(?:\s|$)' -f [regex]::Escape($kitPython))) -and
        $Process.CommandLine -match '(?:^|\s)(?:"tools\\serve_openai\.py"|tools\\serve_openai\.py)(?:\s|$)') {
        return $true
    }
    if (Test-Cs2ScriptProcess $Process (Join-Path $RepoRoot "scripts\qwen_image_server.py")) { return $true }
    if ($Process.Name -eq "llama-server.exe" -and
        $Process.CommandLine -match '(?:^|\s)--port(?:\s+|=)8000(?:\s|$)') { return $true }
    $coliPaths = @(
        (Join-Path $RepoRoot "LLM\colibri_LLM\c\coli"),
        (Join-Path (Split-Path $RepoRoot -Parent) "colibri\c\coli")
    )
    if ($env:GODBRAIN_COLIBRI_DIR) { $coliPaths += Join-Path $env:GODBRAIN_COLIBRI_DIR "coli" }
    foreach ($path in $coliPaths) {
        foreach ($file in @($path, "$path.exe")) {
            if ((Test-Cs2ScriptProcess $Process $file) -and $Process.CommandLine -match '\sserve(?:\s|$)') {
                return $true
            }
            if ($Process.Name -eq "coli.exe" -and $Process.ExecutablePath -eq $file -and
                $Process.CommandLine -match '\sserve(?:\s|$)') { return $true }
        }
    }
    return $false
}

function Test-Cs2CpuWebProcess($Process) {
    return ($Process -and $Process.Name -match '^python(?:w)?\.exe$' -and
        $Process.CommandLine -match '^\s*(?:"[^"]+"|\S+)\s+(?:-(?:u|B|E|I|s|S)\s+)*-m\s+http\.server(?:\s|$)')
}

function Stop-Cs2OwnedProcess($Process) {
    $current = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f [int]$Process.ProcessId) -ErrorAction Stop
    if (-not $current) { return }
    if ($current.CreationDate -ne $Process.CreationDate -or $current.CommandLine -cne $Process.CommandLine) {
        throw "cs2: pid $($Process.ProcessId) changed identity; left untouched."
    }
    Write-Host ("cs2: stopping {0} pid={1}" -f $current.Name, $current.ProcessId)
    Stop-Process -Id $current.ProcessId -Force -ErrorAction Stop
}

function Stop-Cs2GpuRuntimes([string]$RepoRoot) {
    $launcherPaths = @(
        (Join-Path $RepoRoot "Start-GodBrain.ps1"),
        (Join-Path $RepoRoot "Watch-GodBrain.ps1"),
        (Join-Path $RepoRoot "Heal-GodBrain.ps1"),
        (Join-Path $RepoRoot "Watch-Cs2Pause.ps1"),
        (Join-Path $RepoRoot "scripts\Watch-FrontendGymOvernight.ps1"),
        (Join-Path $RepoRoot "scripts\Invoke-FrontendGymMaintenance.ps1"),
        (Join-Path $RepoRoot "scripts\Start-QwenVL.ps1"),
        (Join-Path $RepoRoot "scripts\Start-QwenFlashNext.ps1"),
        (Join-Path $RepoRoot "scripts\Start-QwenImage.ps1"),
        (Join-Path $RepoRoot "scripts\Start-LlamaServer.ps1"),
        "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Start-PaperQwen.ps1",
        "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Start-Qwen.ps1",
        "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Start-UncensoredQwen.ps1"
    )
    $deadline = (Get-Date).AddSeconds(20)
    do {
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        foreach ($process in $processes) {
            if ([int]$process.ProcessId -eq $PID) { continue }
            foreach ($path in $launcherPaths) {
                if (Test-Cs2ScriptProcess $process $path -PowerShell) {
                    Stop-Cs2OwnedProcess $process
                    break
                }
            }
        }
        # Repeat both censuses: a stopped maintenance parent can leave a late launcher.
        foreach ($process in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
            if (Test-Cs2ModelProcess $process $RepoRoot) { Stop-Cs2OwnedProcess $process }
        }
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $remaining = @($processes | Where-Object {
            $candidate = $_
            if (Test-Cs2ModelProcess $candidate $RepoRoot) { return $true }
            if ([int]$candidate.ProcessId -eq $PID) { return $false }
            return @($launcherPaths | Where-Object {
                Test-Cs2ScriptProcess $candidate $_ -PowerShell
            }).Count -gt 0
        })
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop |
            Where-Object {
                if ($_.LocalPort -notin @(8888, 8871, 8000)) { return $false }
                if ($_.LocalPort -ne 8000) { return $true }
                $ownerId = $_.OwningProcess
                $owner = $processes | Where-Object ProcessId -eq $ownerId | Select-Object -First 1
                return -not (Test-Cs2CpuWebProcess $owner)
            })
        if ($remaining.Count -eq 0 -and $listeners.Count -eq 0) { return }
        Start-Sleep -Milliseconds 400
    } while ((Get-Date) -lt $deadline)
    throw "cs2: a model process or :8888/:8871/:8000 listener remains. Steam was not launched; unknown listeners are never killed."
}

function Suspend-Cs2GymTraining([string]$RepoRoot) {
    $dir = Join-Path $RepoRoot "godbrain_core\skill_lab\work\gym"
    if (-not (Test-Path -LiteralPath $dir)) { return }
    $path = Join-Path $dir "training-pause.json"
    $control = [ordered]@{ paused = $true; stopQwen = $false; autoplay = $true }
    if (Test-Path -LiteralPath $path) {
        $saved = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($property in $saved.PSObject.Properties) { $control[$property.Name] = $property.Value }
    }
    $control.paused = $true
    $control.stopQwen = $false
    $control.updatedAt = (Get-Date).ToUniversalTime().ToString("o")
    $control.reason = "cs2_manual_pause"
    $tmp = "$path.cs2.tmp"
    [System.IO.File]::WriteAllText($tmp, ($control | ConvertTo-Json), (New-Object System.Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Get-TailscaleExe {
    $fixed = "C:\Program Files\Tailscale\tailscale.exe"
    if (Test-Path -LiteralPath $fixed) { return $fixed }
    $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# Never logout, --reset, or stop the Windows service.
function Invoke-TailscaleCs2([string]$Exe, [string[]]$TsArgs, [int]$TimeoutMilliseconds = 10000) {
    $info = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($argument in $TsArgs) { $info.ArgumentList.Add($argument) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw "Tailscale: could not start the CLI." }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            $process.Kill()
            $null = $process.WaitForExit(3000)
            throw "Tailscale: $($TsArgs -join ' ') timed out."
        }
        if (-not $stdout.Wait(1000) -or -not $stderr.Wait(1000)) {
            throw "Tailscale: CLI output timed out."
        }
        $code = $process.ExitCode
        $text = ($stdout.GetAwaiter().GetResult() + " " + $stderr.GetAwaiter().GetResult()).Trim()
        if ($code -eq 0) { return }
        if ($TsArgs[0] -eq "down" -and $text -match 'already stopped') {
            Write-Host "Tailscale: already down"
            return
        }
        if ($TsArgs[0] -eq "up" -and $text -match 'already running') { return }
        throw ("Tailscale: {0} exit={1} {2}" -f ($TsArgs -join " "), $code, $text)
    } finally {
        $process.Dispose()
    }
}

function Set-TailscaleForCs2([bool]$Up) {
    $exe = Get-TailscaleExe
    if (-not $exe) { return }
    if ($Up) {
        Write-Host "Tailscale: reconnect existing node (preserve settings)"
        Invoke-TailscaleCs2 $exe @("set", "--unattended")
        # Even --timeout disables bare up's settings-preserving mode; bound the process instead.
        Invoke-TailscaleCs2 $exe @("up")
    } else {
        $service = Get-Service -Name "Tailscale" -ErrorAction SilentlyContinue
        if ($service -and $service.Status -eq "Stopped") {
            Write-Host "cs2: Tailscale service is already stopped"
            return
        }
        Write-Host "cs2: tailscale down (keep Valve away from the tailnet)"
        Invoke-TailscaleCs2 $exe @("down")
    }
}

function Stop-Cs2AuxiliaryServices([string]$RepoRoot) {
    # RustDesk: persist pause hold, stop service if running, stop verified app processes.
    $rdPause = Join-Path $RepoRoot "logs\rustdesk-pause.txt"
    $logsDir = Split-Path $rdPause -Parent
    if (-not (Test-Path -LiteralPath $logsDir)) {
        New-Item -ItemType Directory -Path $logsDir | Out-Null
    }
    $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
    if ($rdSvc) {
        Set-Content -LiteralPath $rdPause -Value "on" -Encoding ascii
        if ($rdSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Write-Host "cs2: stopping RustDesk service"
            try {
                Stop-Service -Name "RustDesk" -Force -ErrorAction Stop
            } catch {
                $wsudo = "C:\Tools\TeamM2\wsudo.exe"
                if (-not (Test-Cs2ProcessElevated) -and (Test-Path -LiteralPath $wsudo -PathType Leaf)) {
                    $proc = Start-Process -FilePath $wsudo -ArgumentList @("-A", "-w", "sc.exe", "stop", "RustDesk") -WindowStyle Hidden -Wait -PassThru
                    if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 1062) { throw }
                } else {
                    throw
                }
            }
        }
    }
    $hostSvcHelper = Join-Path $RepoRoot "scripts\GodBrain-HostServices.ps1"
    if (Test-Path -LiteralPath $hostSvcHelper) {
        . $hostSvcHelper
        if (@(Get-GodBrainRustDeskProcesses).Count -gt 0) {
            Set-Content -LiteralPath $rdPause -Value "on" -Encoding ascii
            Stop-GodBrainRustDeskApp
        }
    }
    # ClipShare: stop native ingress first (when configured), then media service.
    $csHelper = Join-Path $RepoRoot "scripts\GodBrain-ClipShare.ps1"
    if (Test-Path -LiteralPath $csHelper) {
        . $csHelper
        $csRoot = Get-GodBrainClipShareRoot
        $csExe = Join-Path $csRoot "build\Release\clipshare.exe"
        if (Test-Path -LiteralPath $csExe -PathType Leaf) {
            $ingressCfg = Join-Path $csRoot "local\ingress\native-settings.json"
            if (Test-Path -LiteralPath $ingressCfg -PathType Leaf) {
                $ingressExe = Join-Path $csRoot "build\Release\clipshare-ingress.exe"
                if (Test-Path -LiteralPath $ingressExe -PathType Leaf) {
                    Write-Host "cs2: stopping ClipShare ingress"
                    $null = Invoke-GodBrainClipShareCommand -Command "stop" -Ingress
                }
            }
            Write-Host "cs2: stopping ClipShare media"
            $null = Invoke-GodBrainClipShareCommand -Command "stop"
        }
    }
}

function Get-Cs2CpuTopologyType {
    if (-not ("GodBrain.Cs2CpuTopology" -as [type])) {
        Add-Type -IgnoreWarnings -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace GodBrain {
    public sealed class CoreInfo {
        public ulong Mask;
        public byte EfficiencyClass;
    }

    public sealed class L3Info {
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

        public static CoreInfo[] GetCores() {
            uint length;
            IntPtr buffer = QueryBuffer(RelationProcessorCore, out length);
            try {
                var cores = new List<CoreInfo>();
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
                                if (mask != 0) {
                                    cores.Add(new CoreInfo { Mask = mask, EfficiencyClass = eff });
                                }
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

        public static L3Info[] GetL3Caches() {
            uint length;
            IntPtr buffer = QueryBuffer(RelationCache, out length);
            try {
                var caches = new List<L3Info>();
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
                                if (mask != 0) {
                                    caches.Add(new L3Info { Mask = mask, SizeBytes = cacheSize });
                                }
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
}
"@
    }
}

function Get-Cs2CpuCores {
    Get-Cs2CpuTopologyType
    return [GodBrain.Cs2CpuTopology]::GetCores()
}

function Get-Cs2L3Caches {
    Get-Cs2CpuTopologyType
    return [GodBrain.Cs2CpuTopology]::GetL3Caches()
}

function ConvertTo-Cs2AffinityIntPtr([uint64]$Mask) {
    if ([IntPtr]::Size -eq 8) {
        return [IntPtr]::new([BitConverter]::ToInt64([BitConverter]::GetBytes($Mask), 0))
    }
    if ($Mask -gt [uint32]::MaxValue) {
        throw ("cs2: affinity mask 0x{0:X} exceeds 32-bit host width. Run under 64-bit PowerShell." -f $Mask)
    }
    return [IntPtr]::new([BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Mask), 0))
}

function ConvertFrom-Cs2AffinityIntPtr([IntPtr]$Pointer) {
    if ([IntPtr]::Size -eq 8) {
        return [BitConverter]::ToUInt64([BitConverter]::GetBytes($Pointer.ToInt64()), 0)
    }
    return [uint64][BitConverter]::ToUInt32([BitConverter]::GetBytes($Pointer.ToInt32()), 0)
}

function Get-Cs2AffinityMask {
    param(
        [object[]]$Cores = $null,
        [object[]]$L3Caches = $null
    )
    $liveQuery = ($null -eq $Cores)
    if ($liveQuery) {
        $Cores = @(Get-Cs2CpuCores)
        if ($null -eq $L3Caches) { $L3Caches = @(Get-Cs2L3Caches) }
    }
    if ($Cores.Count -eq 0) { throw "cs2: could not read CPU core topology." }

    # 1. Select P-cores (highest EfficiencyClass) on hybrid CPUs; all cores on uniform CPUs.
    $maxEff = ($Cores | Measure-Object -Property EfficiencyClass -Maximum).Maximum
    $selectedCores = @($Cores | Where-Object { $_.EfficiencyClass -eq $maxEff })

    # 2. On multi-CCD CPUs (multiple distinct L3 domains overlapping selected cores), stay on one CCD (largest L3 = X3D CCD).
    if ($null -ne $L3Caches -and $L3Caches.Count -gt 0) {
        [uint64]$selectedMask = 0
        foreach ($c in $selectedCores) { $selectedMask = $selectedMask -bor [uint64]$c.Mask }
        $relevantL3 = @($L3Caches | Where-Object { ([uint64]$_.Mask -band $selectedMask) -ne 0 })
        if ($relevantL3.Count -gt 1) {
            $bestL3 = $relevantL3 |
                Sort-Object -Property @{ Expression = { $_.SizeBytes }; Descending = $true }, @{ Expression = { [uint64]$_.Mask }; Ascending = $true } |
                Select-Object -First 1
            $selectedCores = @($selectedCores | Where-Object { ([uint64]$_.Mask -band [uint64]$bestL3.Mask) -ne 0 })
        }
    }

    # 3. Drop physical Core 0 (logical CPU 0 + its HT/SMT sibling if enabled) when present.
    $finalCores = @($selectedCores | Where-Object { ([uint64]$_.Mask -band [uint64]1) -eq 0 })
    if ($finalCores.Count -eq 0) { $finalCores = $selectedCores }

    [uint64]$mask = 0
    foreach ($c in $finalCores) {
        $mask = $mask -bor [uint64]$c.Mask
    }
    return $mask
}

function Wait-Cs2ProcessName {
    param(
        [string]$Name,
        [int]$Seconds = 45,
        [int]$PollMilliseconds = 500,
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
        if ($Seconds -le 0 -or (Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds $PollMilliseconds
    } while ($true)
    if ($ReturnProcesses) { return @() }
    return $false
}

function Set-Cs2ProcessAffinity {
    param(
        [int]$TimeoutSeconds = 0,
        [int]$PollMilliseconds = 500
    )
    $mask = Get-Cs2AffinityMask
    $affinityPtr = ConvertTo-Cs2AffinityIntPtr $mask
    $procs = @(Wait-Cs2ProcessName -Name "cs2" -Seconds $TimeoutSeconds -PollMilliseconds $PollMilliseconds -ReturnProcesses)
    if ($procs.Count -eq 0) { return $false }
    $applied = 0
    try {
        foreach ($p in $procs) {
            try {
                if ((ConvertFrom-Cs2AffinityIntPtr $p.ProcessorAffinity) -ne $mask) {
                    $p.ProcessorAffinity = $affinityPtr
                }
                Write-Host ("cs2: affinity set pid={0} mask=0x{1:X} (P-cores/primary CCD except Core 0)" -f $p.Id, $mask)
                $applied++
            } catch {
                Write-Warning ("cs2: could not set affinity directly on pid={0}: {1}" -f $p.Id, $_.Exception.Message)
            }
        }
    } finally {
        foreach ($p in $procs) { $p.Dispose() }
    }
    return ($applied -gt 0)
}

function Start-Cs2WithInheritedAffinity {
    param(
        [Parameter(Mandatory = $true)][string]$SteamExe,
        [int]$AppId = 730,
        [int]$TimeoutSeconds = 45,
        [switch]$Direct
    )
    $mask = Get-Cs2AffinityMask
    $affinityPtr = ConvertTo-Cs2AffinityIntPtr $mask

    if ($Direct) {
        Write-Host ("Start-CS2: launching Steam app {0} (-Direct affinity 0x{1:X})" -f $AppId, $mask)
        Start-Process -FilePath $SteamExe -ArgumentList @("-applaunch", "$AppId")
        return (Set-Cs2ProcessAffinity -TimeoutSeconds $TimeoutSeconds)
    }

    # Default (AC-friendly): inherit affinity from steam.exe, never open a handle to cs2.exe.
    $steamProcs = @([System.Diagnostics.Process]::GetProcessesByName("steam"))
    if ($steamProcs.Count -eq 0) {
        Write-Host "Start-CS2: starting Steam..."
        Start-Process -FilePath $SteamExe
        if (-not (Wait-Cs2ProcessName -Name "steam" -Seconds 30)) {
            throw "Start-CS2: steam.exe did not start in time."
        }
        # Allow Steam bootstrapper/updater to settle, then re-query live steam.exe PIDs.
        Start-Sleep -Seconds 3
        $steamProcs = @(Wait-Cs2ProcessName -Name "steam" -Seconds 15 -ReturnProcesses)
        if ($steamProcs.Count -eq 0) { throw "Start-CS2: steam.exe exited during startup." }
    }

    $savedSteamAffinity = @{}
    $detected = $false
    try {
        try {
            foreach ($sp in $steamProcs) {
                $savedSteamAffinity[$sp.Id] = $sp.ProcessorAffinity
                $sp.ProcessorAffinity = $affinityPtr
            }
        } finally {
            foreach ($sp in $steamProcs) { $sp.Dispose() }
        }

        Write-Host ("Start-CS2: launching Steam app {0} (inheriting mask 0x{1:X} from steam.exe)" -f $AppId, $mask)
        Start-Process -FilePath $SteamExe -ArgumentList @("-applaunch", "$AppId")

        if (Wait-Cs2ProcessName -Name "cs2" -Seconds $TimeoutSeconds) {
            $detected = $true
            Write-Host ("cs2: detected with inherited mask 0x{0:X}; restoring steam.exe affinity." -f $mask)
        }
    } finally {
        foreach ($pidKey in $savedSteamAffinity.Keys) {
            $p = $null
            try {
                $p = [System.Diagnostics.Process]::GetProcessById($pidKey)
                $p.ProcessorAffinity = $savedSteamAffinity[$pidKey]
            } catch {
                Write-Warning ("cs2: could not restore affinity on steam.exe pid={0}: {1}" -f $pidKey, $_.Exception.Message)
            } finally {
                if ($null -ne $p) { $p.Dispose() }
            }
        }
    }
    return $detected
}

function Suspend-GodBrainForCs2 {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$RepoRoot,
        [switch]$KeepTailscale
    )
    $state = Read-Cs2PauseState $RepoRoot -ForShutdown
    $state.last_seen = (Get-Date).ToUniversalTime().ToString("o")
    $state.paused = $true
    $state.suspended = $false
    $state.last_error = $null
    $state.last_action = "pause-manual"
    Write-Cs2PauseState $RepoRoot $state
    . (Join-Path $RepoRoot "scripts\GodBrain-Mouth.ps1")
    Set-GodBrainMouthPaused -RepoRoot $RepoRoot -On $true
    $failures = [System.Collections.Generic.List[string]]::new()
    try { Suspend-Cs2GymTraining $RepoRoot } catch { $failures.Add("gym pause: $($_.Exception.Message)") }
    foreach ($name in (Get-GodBrainCs2PauseTasks | Where-Object { $_ -ne "GodBrainCs2Pause" })) {
        try { Set-GodBrainTaskEnabled $name $false } catch { $failures.Add($_.Exception.Message) }
    }
    try { Stop-Cs2GpuRuntimes $RepoRoot } catch { $failures.Add("GPU shutdown: $($_.Exception.Message)") }
    try { Stop-Cs2AuxiliaryServices $RepoRoot } catch { $failures.Add("aux services: $($_.Exception.Message)") }
    if (-not $KeepTailscale) {
        try { Set-TailscaleForCs2 $false } catch { $failures.Add("Tailscale shutdown: $($_.Exception.Message)") }
    } else {
        Write-Host "cs2: keeping Tailscale up (per-game preference)"
    }
    if ($failures.Count -eq 0) {
        $state.suspended = $true
        Write-Cs2PauseState $RepoRoot $state
        try { Set-GodBrainTaskEnabled "GodBrainCs2Pause" $false } catch { $failures.Add($_.Exception.Message) }
    }
    if ($failures.Count) {
        $state.suspended = $false
        $state.last_error = $failures -join "; "
        Write-Cs2PauseState $RepoRoot $state
        throw "cs2: suspension incomplete; backup remains retryable: $($state.last_error)"
    }
    $tsNote = if ($KeepTailscale) { "Tailscale kept up" } else { "Tailscale down" }
    Write-Host "cs2: models, RustDesk and ClipShare stopped; gym training and Watch/Logon/CS2 backup held for manual resume; $tsNote"
}

function Clear-GodBrainCs2Pause([string]$RepoRoot) {
    if (Test-Cs2Running) { throw "CS2 is running. Close the game before starting models or Watch." }
    $state = Read-Cs2PauseState $RepoRoot
    if (-not $state.paused) { return }
    $state.paused = $false
    $state.suspended = $false
    $state.last_error = $null
    $state.last_action = "resume-now"
    Write-Cs2PauseState $RepoRoot $state
}
