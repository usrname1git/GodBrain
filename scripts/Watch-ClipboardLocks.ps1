<#
.SYNOPSIS
    Lightweight Win32 clipboard lock & owner monitor to catch processes causing
    Ctrl+C misses (OpenClipboard contention or stuck locks).

.DESCRIPTION
    Polls GetOpenClipboardWindow(), GetClipboardOwner(), and
    GetClipboardSequenceNumber() at a low interval (default 20ms).
    Logs ONLY process/window metadata (PID, process name, exe path, HWND,
    window class, sequence number, hold duration ms). Never reads or logs
    clipboard text, images, or file contents. Never terminates processes.

.EXAMPLE
    .\scripts\Watch-ClipboardLocks.ps1
    .\scripts\Watch-ClipboardLocks.ps1 -Seconds 60 -LogPath logs\clipboard-locks.jsonl
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 86400)][int]$Seconds = 0,
    [ValidateRange(5, 500)][int]$PollMs = 20,
    [ValidateRange(10, 5000)][int]$WarnHoldMs = 50,
    [string]$LogPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs\clipboard-locks.jsonl')
)

$ErrorActionPreference = 'Stop'

if (-not ('GodBrainClipWatch' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public struct ClipWindowInfo {
    public long Hwnd;
    public uint Pid;
    public string ProcessName;
    public string ProcessPath;
    public string WindowClass;
    public string WindowTitle;
}

public static class GodBrainClipWatch {
    [DllImport("user32.dll")] public static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")] public static extern IntPtr GetOpenClipboardWindow();
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);

    public static ClipWindowInfo Inspect(IntPtr h) {
        var info = new ClipWindowInfo {
            Hwnd = h.ToInt64(),
            Pid = 0,
            ProcessName = "",
            ProcessPath = "",
            WindowClass = "",
            WindowTitle = ""
        };
        if (h == IntPtr.Zero) return info;
        uint pid = 0;
        GetWindowThreadProcessId(h, out pid);
        info.Pid = pid;
        var cls = new StringBuilder(128);
        GetClassName(h, cls, cls.Capacity);
        info.WindowClass = cls.ToString();
        var title = new StringBuilder(128);
        GetWindowText(h, title, title.Capacity);
        info.WindowTitle = title.ToString();
        if (pid > 0) {
            try {
                using (var p = Process.GetProcessById((int)pid)) {
                    info.ProcessName = p.ProcessName;
                    try { info.ProcessPath = p.MainModule != null ? p.MainModule.FileName : ""; } catch {}
                }
            } catch {
                info.ProcessName = "<exited>";
            }
        }
        return info;
    }
}
"@
}

$logDir = Split-Path -Parent $LogPath
if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}

function Write-ClipEvent([hashtable]$Record) {
    $line = ($Record | ConvertTo-Json -Compress)
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

$sw = [Diagnostics.Stopwatch]::StartNew()
$lastSeq = [GodBrainClipWatch]::GetClipboardSequenceNumber()
$initialOwner = [GodBrainClipWatch]::Inspect([GodBrainClipWatch]::GetClipboardOwner())

$lockActive = $false
$lockStartMs = 0L
$lockInfo = $null
$stats = @{} # key: "ProcessName (PID)" -> @{ count, maxMs, totalMs, path, class }
$copyCount = 0

Write-Host ("[ClipWatch] Watching Win32 clipboard (poll={0}ms, warn>={1}ms, log={2})" -f $PollMs, $WarnHoldMs, $LogPath) -ForegroundColor Cyan
Write-Host ("[ClipWatch] Initial seq={0} owner={1} (PID={2}) class={3}" -f $lastSeq, ($initialOwner.ProcessName ? $initialOwner.ProcessName : '<none>'), $initialOwner.Pid, $initialOwner.WindowClass) -ForegroundColor DarkGray
if ($Seconds -gt 0) {
    Write-Host ("[ClipWatch] Running for {0}s (press Ctrl+C to stop early)..." -f $Seconds) -ForegroundColor DarkGray
} else {
    Write-Host "[ClipWatch] Press Ctrl+C to stop and print offender summary..." -ForegroundColor DarkGray
}

function Record-LockStat($Info, [long]$DurationMs) {
    $key = "{0} (PID {1})" -f ($Info.ProcessName ? $Info.ProcessName : '<unknown>'), $Info.Pid
    if (-not $stats.ContainsKey($key)) {
        $stats[$key] = [pscustomobject]@{
            Process   = $Info.ProcessName
            Pid       = $Info.Pid
            Locks     = 0
            MaxHoldMs = 0L
            TotalMs   = 0L
            Class     = $Info.WindowClass
            Path      = $Info.ProcessPath
        }
    }
    $s = $stats[$key]
    $s.Locks++
    $s.TotalMs += $DurationMs
    if ($DurationMs -gt $s.MaxHoldMs) { $s.MaxHoldMs = $DurationMs }
}

try {
    while ($true) {
        $nowMs = $sw.ElapsedMilliseconds
        if ($Seconds -gt 0 -and $nowMs -ge ($Seconds * 1000L)) { break }

        $openHwnd = [GodBrainClipWatch]::GetOpenClipboardWindow()
        if ($openHwnd -ne [IntPtr]::Zero) {
            if (-not $lockActive) {
                $lockActive = $true
                $lockStartMs = $nowMs
                $lockInfo = [GodBrainClipWatch]::Inspect($openHwnd)
            } elseif ($lockInfo.Hwnd -ne $openHwnd.ToInt64()) {
                $dur = [math]::Max(1L, $nowMs - $lockStartMs)
                Record-LockStat $lockInfo $dur
                $sev = if ($dur -ge 1000) { 'STUCK_LOCK' } elseif ($dur -ge $WarnHoldMs) { 'CONTENTION' } else { 'LOCK' }
                Write-ClipEvent @{
                    at = (Get-Date).ToString('o'); event = $sev; duration_ms = $dur
                    pid = $lockInfo.Pid; process = $lockInfo.ProcessName; path = $lockInfo.ProcessPath
                    hwnd = ('0x{0:X}' -f $lockInfo.Hwnd); class = $lockInfo.WindowClass
                }
                if ($dur -ge $WarnHoldMs) {
                    $color = if ($dur -ge 1000) { 'Red' } else { 'Yellow' }
                    Write-Host ("[{0}] {1} {2}ms  PID={3} ({4}) Class={5}" -f (Get-Date -Format 'HH:mm:ss.fff'), $sev, $dur, $lockInfo.Pid, $lockInfo.ProcessName, $lockInfo.WindowClass) -ForegroundColor $color
                }
                $lockStartMs = $nowMs
                $lockInfo = [GodBrainClipWatch]::Inspect($openHwnd)
            }
        } elseif ($lockActive) {
            $dur = [math]::Max(1L, $nowMs - $lockStartMs)
            Record-LockStat $lockInfo $dur
            $sev = if ($dur -ge 1000) { 'STUCK_LOCK' } elseif ($dur -ge $WarnHoldMs) { 'CONTENTION' } else { 'LOCK' }
            Write-ClipEvent @{
                at = (Get-Date).ToString('o'); event = $sev; duration_ms = $dur
                pid = $lockInfo.Pid; process = $lockInfo.ProcessName; path = $lockInfo.ProcessPath
                hwnd = ('0x{0:X}' -f $lockInfo.Hwnd); class = $lockInfo.WindowClass
            }
            if ($dur -ge $WarnHoldMs) {
                $color = if ($dur -ge 1000) { 'Red' } else { 'Yellow' }
                Write-Host ("[{0}] {1} {2}ms  PID={3} ({4}) Class={5}" -f (Get-Date -Format 'HH:mm:ss.fff'), $sev, $dur, $lockInfo.Pid, $lockInfo.ProcessName, $lockInfo.WindowClass) -ForegroundColor $color
            }
            $lockActive = $false
            $lockInfo = $null
        }

        $seq = [GodBrainClipWatch]::GetClipboardSequenceNumber()
        if ($seq -ne $lastSeq) {
            $copyCount++
            $owner = [GodBrainClipWatch]::Inspect([GodBrainClipWatch]::GetClipboardOwner())
            Write-ClipEvent @{
                at = (Get-Date).ToString('o'); event = 'OWNER_CHANGE'; seq = $seq; prev_seq = $lastSeq
                pid = $owner.Pid; process = $owner.ProcessName; path = $owner.ProcessPath
                hwnd = ('0x{0:X}' -f $owner.Hwnd); class = $owner.WindowClass
            }
            Write-Host ("[{0}] COPY seq={1}->{2}  owner=PID {3} ({4}) Class={5}" -f (Get-Date -Format 'HH:mm:ss.fff'), $lastSeq, $seq, $owner.Pid, ($owner.ProcessName ? $owner.ProcessName : '<none>'), $owner.WindowClass) -ForegroundColor Green
            $lastSeq = $seq
        }

        Start-Sleep -Milliseconds $PollMs
    }
} finally {
    if ($lockActive -and $lockInfo) {
        $dur = [math]::Max(1L, $sw.ElapsedMilliseconds - $lockStartMs)
        Record-LockStat $lockInfo $dur
        Write-ClipEvent @{
            at = (Get-Date).ToString('o'); event = 'STILL_LOCKED_AT_EXIT'; duration_ms = $dur
            pid = $lockInfo.Pid; process = $lockInfo.ProcessName; path = $lockInfo.ProcessPath
            hwnd = ('0x{0:X}' -f $lockInfo.Hwnd); class = $lockInfo.WindowClass
        }
        Write-Host ("[{0}] STILL_LOCKED_AT_EXIT {1}ms  PID={2} ({3})" -f (Get-Date -Format 'HH:mm:ss.fff'), $dur, $lockInfo.Pid, $lockInfo.ProcessName) -ForegroundColor Red
    }
    Write-Host ("`n[ClipWatch] Summary ({0:F1}s, {1} copy events):" -f ($sw.ElapsedMilliseconds / 1000.0), $copyCount) -ForegroundColor Cyan
    if ($stats.Count -eq 0) {
        Write-Host "  No OpenClipboard locks observed during this window." -ForegroundColor DarkGray
    } else {
        $stats.Values | Sort-Object MaxHoldMs -Descending | Format-Table Process, Pid, Locks, MaxHoldMs, TotalMs, Class -AutoSize
    }
}
