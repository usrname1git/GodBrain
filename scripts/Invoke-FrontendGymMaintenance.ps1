# One bounded gym/Qwen maintenance tick, called only by AFK Watch -WithGym.
[CmdletBinding()]
param([string]$RepoRoot = $PSScriptRoot)
$env:POWERSHELL_TELEMETRY_OPTOUT = '1'
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Resolve-GodBrainRoot.ps1")
. (Join-Path $RepoRoot "GodBrain-Cs2.ps1")
$deskModelHelper = Join-Path $PSScriptRoot "GodBrain-DeskModel.ps1"
if (Test-Path -LiteralPath $deskModelHelper -PathType Leaf) {
    . $deskModelHelper
}

$pwsh = if (Test-Path -LiteralPath "C:\pwsh\pwsh.exe") { "C:\pwsh\pwsh.exe" } else { "pwsh.exe" }
$qwenStart = "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Start-Qwen.ps1"
$qwenModel = "C:\nvme\Qwen3.8-27B-16gb\models\Qwen3.8-27B-EXL3-3.5bpw"
$deskExl3Launcher = Join-Path $RepoRoot "scripts\Start-DeskExl3Model.ps1"
$gymDoor = Join-Path $RepoRoot "scripts\Invoke-FrontendGym.ps1"
$gymState = Join-Path $RepoRoot "godbrain_core\skill_lab\work\gym\state.json"
$systemsState = Join-Path $RepoRoot "godbrain_core\skill_lab\work\systems\state.json"
$runtimeDir = Join-Path $RepoRoot "godbrain_core\skill_lab\work\gym\watchdog"
$heartbeat = Join-Path $runtimeDir "heartbeat.json"
$events = Join-Path $runtimeDir "events.jsonl"
$qwenReceipt = Join-Path $runtimeDir "qwen-runtime.json"
$gymErr = Join-Path $runtimeDir "gym.err.log"
$crashLatch = Join-Path $runtimeDir "crash-latch.json"
$crashAlert = Join-Path $RepoRoot "logs\gym-watch-alert.txt"
$gymReceipt = Join-Path $runtimeDir "gym-runtime.json"
$script:activeModelDir = ""
if (Test-GodBrainColiShouldSleep $RepoRoot) {
    Write-Host "afk gym: CS2 hold; no model or worker start"
    return
}

New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null

function Write-WatchEvent([string]$kind, [string]$message) {
    $entry = [ordered]@{
        at = (Get-Date).ToUniversalTime().ToString("o")
        kind = $kind
        message = $message
    }
    Add-Content -LiteralPath $events -Value ($entry | ConvertTo-Json -Compress)
    $stamp = Get-Date -Format "HH:mm:ss"
    Write-Host ("[{0}] {1,-18} {2}" -f $stamp, $kind, $message)
}

function Get-FrontendPause {
    $manualPause = $false
    $stopQwen = $false
    $pauseFile = Join-Path $RepoRoot "godbrain_core\skill_lab\work\gym\training-pause.json"
    if (Test-Path -LiteralPath $pauseFile) {
        try {
            $control = Get-Content -LiteralPath $pauseFile -Raw -ErrorAction Stop | ConvertFrom-Json
            $manualPause = [bool]$control.paused
            $stopQwen = $manualPause -and [bool]$control.stopQwen
        } catch {
            throw "training-pause.json unreadable; no model or worker start: $($_.Exception.Message)"
        }
    }
    $cs2Sleep = $false
    try {
        $cs2Sleep = [bool](Test-GodBrainColiShouldSleep -RepoRoot $RepoRoot)
    } catch {
        throw "CS2 gate unreadable; no model or worker start: $($_.Exception.Message)"
    }
    [pscustomobject]@{
        cs2_sleep = $cs2Sleep
        manual_pause = $manualPause
        stop_qwen = $stopQwen
        paused = $manualPause -or $cs2Sleep
    }
}

function Write-WatchBanner {
    Write-Host "GodBrain AFK gym maintenance" -ForegroundColor Cyan
    Write-Host "EXL3 :8888 (catalog-aware) | Creation Lab http://127.0.0.1:4177 | one GPU slot | never kill generate" -ForegroundColor DarkCyan
    Write-Host "One maintenance tick. Pause & Save keeps the model warm." -ForegroundColor DarkCyan
    Write-Host ("host PS {0} {1} | log {2}" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, $events) -ForegroundColor DarkGray
    Write-Host ""
}

function Test-Port([int]$port) {
    return Test-LoopbackPort $port
}

function Get-Exl3ProcessModelInfo($process) {
    $cmd = if ($process -and $process.CommandLine) { [string]$process.CommandLine } else { "" }
    $modelDir = ""
    $modelId = ""
    if ($cmd -match '(?:^|\s)--model\s+(?:"([^"]+)"|(\S+))') {
        $modelDir = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    }
    if ($cmd -match '(?:^|\s)--model_id\s+(?:"([^"]+)"|(\S+))') {
        $modelId = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    }
    return [pscustomobject]@{ ModelDir = $modelDir; ModelId = $modelId }
}

function Resolve-GymExl3Target {
    $catalogPath = Join-Path $RepoRoot "logs\desk-models.json"
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
        $catalogPath = Join-Path $RepoRoot "scripts\desk-models.json"
    }
    $installed = @()
    if ((Test-Path -LiteralPath $catalogPath -PathType Leaf) -and
        (Get-Command Read-DeskModelCatalog -ErrorAction SilentlyContinue)) {
        try {
            $installed = @(Read-DeskModelCatalog -CatalogPath $catalogPath -InstalledOnly |
                Where-Object { $_.kind -ceq "exl3" -and $_.launcher })
        } catch {
            Write-WatchEvent "catalog_warn" "Model catalog could not be read: $($_.Exception.Message)"
        }
    }
    if ($installed.Count -gt 0) {
        $selected = $null
        if (Test-Path -LiteralPath $qwenReceipt -PathType Leaf) {
            try {
                $prev = Get-Content -LiteralPath $qwenReceipt -Raw | ConvertFrom-Json
                foreach ($entry in $installed) {
                    if (($prev.model_id -and $entry.model_id -ceq [string]$prev.model_id) -or
                        ($prev.model -and $entry.model_dir -ieq [string]$prev.model)) {
                        $selected = $entry
                        break
                    }
                }
            } catch {}
        }
        if (-not $selected) {
            $selected = ($installed | Where-Object { $_.id -ceq "qwen4" } | Select-Object -First 1)
        }
        if (-not $selected) { $selected = $installed[0] }
        $profilesPath = Join-Path $RepoRoot "logs\desk-model-settings.json"
        $prevCatalogEnv = $env:GODBRAIN_DESK_MODELS_PATH
        try {
            $env:GODBRAIN_DESK_MODELS_PATH = $catalogPath
            $profiles = @{}
            if (Test-Path -LiteralPath $profilesPath -PathType Leaf) {
                try { $profiles = Read-DeskModelProfiles $profilesPath } catch {}
            }
            $profile = if ($profiles.ContainsKey($selected.id)) {
                $profiles[$selected.id]
            } else {
                Get-DeskModelDefaults $selected.id $catalogPath
            }
            $launchOpts = [string[]]@(Get-DeskModelLaunchOptions $selected.id $profile $catalogPath | ForEach-Object { $_ })
            Test-DeskModelLauncher $selected.launcher $launchOpts
        } finally {
            if ($null -eq $prevCatalogEnv) {
                Remove-Item Env:GODBRAIN_DESK_MODELS_PATH -ErrorAction SilentlyContinue
            } else {
                $env:GODBRAIN_DESK_MODELS_PATH = $prevCatalogEnv
            }
        }
        return [pscustomobject]@{
            Launcher = [string]$selected.launcher
            ModelDir = [string]$selected.model_dir
            ModelId  = [string]$selected.model_id
            Args     = $launchOpts
            WorkDir  = $RepoRoot
        }
    }
    return [pscustomobject]@{
        Launcher = $qwenStart
        ModelDir = $qwenModel
        ModelId  = "qwen3.8-27b-exl3-3.5bpw"
        Args     = @()
        WorkDir  = (Split-Path (Split-Path $qwenStart -Parent) -Parent)
    }
}

function Get-QwenListenerProcess {
    $listener = Get-NetTCPConnection -LocalPort 8888 -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $listener) { return $null }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($listener.OwningProcess)" -ErrorAction SilentlyContinue
    if ($process -and
        $process.Name -match '^python(?:w)?\.exe$' -and
        $process.CommandLine -match 'serve_openai\.py' -and
        (Test-Cs2ModelProcess $process $RepoRoot)) {
        return $process
    }
    return $null
}

function Set-QwenReceipt($process) {
    $started = (Get-Date).ToUniversalTime().ToString("o")
    if (Test-Path -LiteralPath $qwenReceipt) {
        try {
            $previous = Get-Content -LiteralPath $qwenReceipt -Raw | ConvertFrom-Json
            if ([int]$previous.pid -eq [int]$process.ProcessId -and $previous.started_at) {
                $started = [string]$previous.started_at
            }
        } catch {}
    }
    $info = Get-Exl3ProcessModelInfo $process
    $modelDir = if ($info.ModelDir) { $info.ModelDir } elseif ($script:activeModelDir) { $script:activeModelDir } else { $qwenModel }
    $modelId = if ($info.ModelId) { $info.ModelId } else { "" }
    @{
        pid = $process.ProcessId
        port = 8888
        model = $modelDir
        model_id = $modelId
        started_at = $started
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $qwenReceipt
}

function Get-QwenProcess {
    $listener = Get-QwenListenerProcess
    if ($listener) { Set-QwenReceipt $listener }
    return $listener
}

function Stop-Qwen {
    $owned = Get-QwenProcess
    if (-not $owned) {
        if (Test-Port 8888) { Write-WatchEvent "qwen_stop_blocked" "Port 8888 is not the identified gym Qwen; left untouched." }
        return
    }
    Stop-Cs2OwnedProcess $owned
    $deadline = (Get-Date).AddSeconds(20)
    while ((Test-Port 8888) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400
    }
    if (Test-Port 8888) { throw "Qwen release did not free :8888 within twenty seconds." }
    Write-WatchEvent "qwen_stop" "Released identified Qwen pid=$($owned.ProcessId) after gym was idle."
    Remove-Item -LiteralPath $qwenReceipt -Force -ErrorAction SilentlyContinue
}

function Test-QwenStartHeld {
    $pause = Get-FrontendPause
    $afkHold = Join-Path $RepoRoot "logs\afk-pause.txt"
    return $pause.paused -or ((Test-Path -LiteralPath $afkHold) -and
        (Get-Content -LiteralPath $afkHold -Raw -ErrorAction Stop).Trim() -eq "on")
}

function Stop-QwenStartup($Launcher) {
    # Retain the created process handle while resolving venv redirector descendants.
    $null = $Launcher.Handle
    $born = $Launcher.StartTime
    $owned = @{ ([int]$Launcher.Id) = @{ Born = $born; Ended = $null } }
    $snapshot = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $rootStopped = $false
    $deadline = (Get-Date).AddSeconds(20)
    do {
        do {
            $added = $false
            foreach ($process in $snapshot) {
                $parent = $owned[[int]$process.ParentProcessId]
                if ($parent -and -not $owned.ContainsKey([int]$process.ProcessId) -and
                    $process.CreationDate -ge $parent.Born -and
                    (-not $parent.Ended -or $process.CreationDate -le $parent.Ended)) {
                    $owned[[int]$process.ProcessId] = @{ Born = $process.CreationDate; Ended = $null }
                    $added = $true
                }
            }
        } while ($added)
        if (-not $rootStopped) {
            if (-not $Launcher.HasExited) { $Launcher.Kill() }
            if (-not $Launcher.WaitForExit(5000)) { throw "Qwen startup launcher did not exit." }
            $owned[[int]$Launcher.Id].Ended = Get-Date
            $rootStopped = $true
        } else {
            $expectedModel = if ($script:activeModelDir) { $script:activeModelDir } else { $qwenModel }
            $models = @($snapshot | Where-Object {
                $identity = $owned[[int]$_.ProcessId]
                $identity -and $_.CreationDate -eq $identity.Born -and
                (Test-Cs2ModelProcess $_ $RepoRoot) -and
                (-not $expectedModel -or $_.CommandLine -match ('(?:^|\s|")' + [regex]::Escape($expectedModel) + '(?:"|\s|$)'))
            })
            if (-not $models.Count) { break }
            foreach ($process in $models) {
                Stop-Cs2OwnedProcess $process
                $owned[[int]$process.ProcessId].Ended = Get-Date
            }
            if ((Get-Date) -ge $deadline) { throw "Qwen startup descendants did not exit." }
            Start-Sleep -Milliseconds 100
        }
        $snapshot = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    } while ($true)
    if (Test-Path -LiteralPath $qwenReceipt) {
        $receipt = Get-Content -LiteralPath $qwenReceipt -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($owned.ContainsKey([int]$receipt.pid)) { Remove-Item -LiteralPath $qwenReceipt -Force }
    }
    Write-WatchEvent "qwen_start_cancelled" "Released only this tick's Qwen launch and descendants."
}

function Start-Qwen {
    if (Test-QwenStartHeld) { return $false }
    if ((Test-Port 8000) -or (Test-Port 8871)) {
        Write-WatchEvent "qwen_blocked" "Another mouth/image door is listening; gym EXL3 model was not started."
        return $false
    }
    if (Get-QwenProcess) { return $true }
    if (Test-Port 8888) {
        Write-WatchEvent "qwen_keep" "Port 8888 already listening (non-EXL3 owner); leaving it alone."
        return $false
    }
    $target = if (Get-Command Resolve-GymExl3Target -ErrorAction SilentlyContinue) {
        Resolve-GymExl3Target
    } else {
        [pscustomobject]@{
            Launcher = $qwenStart
            ModelDir = $qwenModel
            ModelId  = "qwen3.8-27b-exl3-3.5bpw"
            Args     = @()
            WorkDir  = (Split-Path (Split-Path $qwenStart -Parent) -Parent)
        }
    }
    $script:activeModelDir = [string]$target.ModelDir
    $exl3Script = if ($deskExl3Launcher) { $deskExl3Launcher } else { Join-Path $RepoRoot "scripts\Start-DeskExl3Model.ps1" }
    $pending = @(Get-CimInstance Win32_Process -ErrorAction Stop |
        Where-Object {
            (Test-Cs2ModelProcess $_ $RepoRoot) -or
            (Test-Cs2ScriptProcess $_ $target.Launcher -PowerShell) -or
            (Test-Cs2ScriptProcess $_ $qwenStart -PowerShell) -or
            (Test-Cs2ScriptProcess $_ $exl3Script -PowerShell) -or
            (Test-Cs2ScriptProcess $_ "C:\nvme\Qwen3.8-27B-16gb\paper-godbrain\Start-PaperQwen.ps1" -PowerShell)
        })
    if ($pending.Count -gt 0) {
        Write-WatchEvent "qwen_loading" "An identified model/launcher is already present; no duplicate cold start."
        return $false
    }
    $launchArgs = @("-NoLogo", "-NoProfile", "-File", $target.Launcher)
    if ($target.Args -and $target.Args.Count -gt 0) {
        $launchArgs += @($target.Args)
    }
    $launcher = Start-Process -FilePath $pwsh `
        -ArgumentList $launchArgs `
        -WorkingDirectory $target.WorkDir `
        -WindowStyle Normal `
        -PassThru
    $script:qwenStartup = $launcher
    try {
        $deadline = (Get-Date).AddMinutes(4)
        $process = $null
        while (-not $process -and (Get-Date) -lt $deadline) {
            if (Test-QwenStartHeld) {
                Stop-QwenStartup $launcher
                return $false
            }
            Start-Sleep -Milliseconds 500
            $process = Get-QwenListenerProcess
            if ($launcher.HasExited -and -not $process) {
                throw "EXL3 launcher ($($target.ModelId)) exited before :8888 became ready."
            }
        }
        if (-not $process) { throw "EXL3 model ($($target.ModelId)) did not become ready on :8888 within four minutes." }
        if (Test-QwenStartHeld) {
            Stop-QwenStartup $launcher
            return $false
        }
        Set-QwenReceipt $process
        Write-WatchEvent "qwen_start" "Started $($target.ModelId) pid=$($process.ProcessId) on :8888."
        return $true
    } catch {
        $failure = $_
        try { Stop-QwenStartup $launcher }
        catch { throw "EXL3 startup failed ($($failure.Exception.Message)); cleanup failed: $($_.Exception.Message)" }
        throw $failure
    }
}

function Test-LoopbackPort([int]$Port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ok = $client.ConnectAsync("127.0.0.1", $Port).Wait(400)
        $client.Close()
        return [bool]$ok
    } catch {
        return $false
    }
}

function Read-GymGlance {
    # Windows PowerShell 5.1 ConvertFrom-Json of gym state.json stack-overflows
    # (0xc00000fd / -1073741571). Node parses the 189-lesson graph; this host
    # only ConvertFrom-Json the tiny glance.
    if (-not (Test-Path -LiteralPath $gymState)) { return $null }
    $nodeExe = (Get-Command node -ErrorAction Stop).Source
    $env:GODBRAIN_GYM_STATE = $gymState
    $env:GODBRAIN_SYSTEMS_STATE = $systemsState
    $js = 'const fs=require("fs");const s=JSON.parse(fs.readFileSync(process.env.GODBRAIN_GYM_STATE,"utf8"));let sys=null;try{if(process.env.GODBRAIN_SYSTEMS_STATE&&fs.existsSync(process.env.GODBRAIN_SYSTEMS_STATE))sys=JSON.parse(fs.readFileSync(process.env.GODBRAIN_SYSTEMS_STATE,"utf8"));}catch{}process.stdout.write(JSON.stringify({pid:s.pid||null,status:s.status||null,lastError:s.lastError?String(s.lastError):null,taskId:(s.active&&s.active.taskId)||null,attempts:(s.stats&&s.stats.attempts)||null,infrastructureErrors:(s.stats&&s.stats.infrastructureErrors)||null,updatedAt:s.updatedAt||null,systemsStatus:(sys&&sys.status)||null,systemsLastError:(sys&&sys.lastError)?String(sys.lastError):null,systemsUpdatedAt:(sys&&sys.updatedAt)||null}));'
    $json = & $nodeExe -e $js
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) {
        throw "Gym state could not be read safely; no model or worker start."
    }
    return $json | ConvertFrom-Json -ErrorAction Stop
}

$script:gymLaunch = $null
$script:gymCrashStreak = 0
$script:gymCrashLatched = $false
$script:cudaUnsafe = $false
$script:qwenStartup = $null

function Save-GymCrashLatch {
    @{
        latched = [bool]$script:gymCrashLatched
        streak = [int]$script:gymCrashStreak
        cuda_unsafe = [bool]$script:cudaUnsafe
        at = (Get-Date).ToUniversalTime().ToString("o")
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $crashLatch
}

function Read-GymCrashLatch {
    if (-not (Test-Path -LiteralPath $crashLatch)) { return }
    try {
        $saved = Get-Content -LiteralPath $crashLatch -Raw | ConvertFrom-Json
        $script:gymCrashLatched = [bool]$saved.latched
        $script:gymCrashStreak = [int]$saved.streak
        $script:cudaUnsafe = [bool]$saved.cuda_unsafe
    } catch { throw "Gym crash latch unreadable: $($_.Exception.Message)" }
}

function Get-GymCrashTail {
    if (-not (Test-Path -LiteralPath $gymErr)) { return "" }
    $lines = @(Get-Content -LiteralPath $gymErr -Tail 6 -ErrorAction SilentlyContinue)
    return (($lines -join " ") -replace "\s+", " ").Trim()
}

function Send-GymCrashNotice([string]$message) {
    $dir = Split-Path $crashAlert -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    Set-Content -LiteralPath $crashAlert -Value $message
    $clip = $message
    if ($clip.Length -gt 220) { $clip = $clip.Substring(0, 220) }
    $msg = Join-Path $env:SystemRoot "System32\msg.exe"
    if (Test-Path -LiteralPath $msg) {
        Start-Process -FilePath $msg -ArgumentList @("*", "/TIME:120", $clip) -WindowStyle Hidden | Out-Null
    }
}

function Get-GymWorkerProcess([int]$processId) {
    if ($processId -le 0) { return $null }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$processId" -ErrorAction Stop
    if ($process -and $process.CommandLine -and (
        $process.CommandLine -like "*Invoke-FrontendGym.ps1*" -or
        $process.CommandLine -like "*skill_lab\gym.mjs*" -or
        $process.CommandLine -like "*skill_lab/gym.mjs*")) { return $process }
    return $null
}

function Test-GymProcessAlive([int]$processId) {
    return [bool](Get-GymWorkerProcess $processId)
}

function Start-Dashboard {
    if (Test-LoopbackPort 4177) { return }
    $proc = Start-Process -FilePath $pwsh `
        -ArgumentList @(
            "-NoLogo", "-NoProfile", "-WindowStyle", "Hidden",
            "-File", $gymDoor, "-Command", "dashboard"
        ) `
        -WorkingDirectory $RepoRoot `
        -WindowStyle Hidden `
        -PassThru
    if ($proc) {
        Set-Content -LiteralPath (Join-Path $runtimeDir "dashboard-runtime.json") (
            (@{ pid = $proc.Id; at = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json -Compress)
        )
    }
    Write-WatchEvent "dashboard_start" "Creation Lab http://127.0.0.1:4177 pid=$($proc.Id) (hidden; this Watch window is the console)."
}

function Start-Gym {
    $glance = Read-GymGlance
    $worker = if ($glance -and $glance.pid) { Get-GymWorkerProcess ([int]$glance.pid) } else { $null }
    if ($worker) {
        if (-not $worker.CreationDate) { throw "Live gym worker creation time is unavailable." }
        if (-not $script:gymLaunch -or [int]$script:gymLaunch.Pid -ne [int]$worker.ProcessId -or
            $script:gymLaunch.At -ne [datetime]$worker.CreationDate) {
            $script:gymLaunch = @{ Pid = [int]$glance.pid; At = [datetime]$worker.CreationDate }
            $script:gymLaunch | ConvertTo-Json -Compress | Set-Content -LiteralPath $gymReceipt
        }
        if (((Get-Date) - $script:gymLaunch.At).TotalSeconds -ge 120) {
            $script:gymCrashStreak = 0
            $script:gymCrashLatched = $false
            Save-GymCrashLatch
        }
        return
    }
    if ($script:gymCrashLatched) { return }
    if ($script:gymLaunch) {
        $ageSeconds = ((Get-Date) - $script:gymLaunch.At).TotalSeconds
        $launchAlive = Test-GymProcessAlive $script:gymLaunch.Pid
        if ($launchAlive) {
            if ($ageSeconds -ge 120) {
                $script:gymCrashStreak = 0
                $script:gymCrashLatched = $false
                Save-GymCrashLatch
            }
            return
        }
        $script:gymCrashStreak++
        $script:gymLaunch = $null
        if (Test-Path -LiteralPath $gymReceipt) { Remove-Item -LiteralPath $gymReceipt -Force }
        $tail = Get-GymCrashTail
        Write-WatchEvent "gym_crash" "Observed gym worker loss; last launch $([int]$ageSeconds)s ago. Streak $($script:gymCrashStreak)/10. $tail"
        Save-GymCrashLatch
        if ($script:gymCrashStreak -ge 10) {
            $script:gymCrashLatched = $true
            Save-GymCrashLatch
            $notice = "GodBrain gym crashed 10 times in a row and will stay down. $tail"
            Write-WatchEvent "gym_crash_stop" $notice
            Send-GymCrashNotice $notice
            $script:gymLaunch = $null
            return
        }
        $script:gymLaunch = $null
    }
    Start-Dashboard
    $started = Start-Process -FilePath $pwsh `
        -ArgumentList @(
            "-NoLogo", "-NoProfile", "-File", $gymDoor,
            "-Continuous", "-NoDashboard",
            "-Endpoint", "http://127.0.0.1:8888/v1",
            "-MaxAttempts", "4"
        ) `
        -WorkingDirectory $RepoRoot `
        -WindowStyle Normal `
        -RedirectStandardError $gymErr `
        -PassThru
    $script:gymLaunch = @{ Pid = [int]$started.Id; At = Get-Date }
    $script:gymLaunch | ConvertTo-Json -Compress | Set-Content -LiteralPath $gymReceipt
    Write-WatchEvent "gym_start" "Started the persistent Creation Lab worker pid=$($started.Id) (auto-discovering :8888 model)."
}

$lastPauseState = $false
$lastHostLine = ""
$quietBeats = 0
Read-GymCrashLatch
if (Test-Path -LiteralPath $gymReceipt) {
    $savedLaunch = Get-Content -LiteralPath $gymReceipt -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $script:gymLaunch = @{ Pid = [int]$savedLaunch.Pid; At = [datetime]$savedLaunch.At }
}
Write-WatchBanner
Write-WatchEvent "afk_gym_tick" "Gym maintenance under the single AFK Watch loop."

try {
    $state = Read-GymGlance

    $imaKey = ""
    if ($state -and $state.lastError -match "illegal memory access|cudaErrorIllegalAddress") {
        $imaKey = "$($state.infrastructureErrors)|$($state.updatedAt)|$($state.lastError)"
    } elseif ($state -and $state.systemsLastError -match "illegal memory access|cudaErrorIllegalAddress") {
        $imaKey = "systems|$($state.systemsUpdatedAt)|$($state.systemsLastError)"
    }

    if ($imaKey -and -not $script:cudaUnsafe) {
        Write-WatchEvent "cuda_ima" "CUDA IMA recorded. Not restarting Qwen (TDR/BSOD risk). Gym will not be force-killed mid-generate."
        $script:cudaUnsafe = $true
        Save-GymCrashLatch
    }

    $pause = Get-FrontendPause
    if ($pause.cs2_sleep) {
        Write-WatchEvent "cs2_hold" "CS2 hold appeared during maintenance; no dashboard, model or worker start."
        return
    }
    if ($script:gymCrashLatched -and $state -and $state.pid -and
        (Test-GymProcessAlive ([int]$state.pid))) { Start-Gym }
    $gymBusy = $state -and @(
        'generating', 'evaluating', 'consulting_tutor', 'learning', 'systems_training'
    ) -contains [string]$state.status
    if ($pause.paused) {
        Start-Dashboard
        $wantQwenDown = [bool]$pause.cs2_sleep -or [bool]$pause.stop_qwen
        if ($wantQwenDown -and -not $gymBusy) {
            Stop-Qwen
        } elseif ($wantQwenDown -and $gymBusy) {
            Write-WatchEvent "qwen_stop_deferred" "Qwen stop armed; waiting until gym leaves generate."
        } elseif ($pause.manual_pause -and $gymBusy) {
            Write-WatchEvent "qwen_keep" "Manual gym pause while busy; Qwen stays until the current generate ends."
        }
    } elseif (-not $script:cudaUnsafe -and -not $script:gymCrashLatched) {
        if (Start-Qwen) {
            if (Test-QwenStartHeld) {
                if ($script:qwenStartup) { Stop-QwenStartup $script:qwenStartup }
            } else { Start-Gym }
        }
    }
    if ([bool]$pause.paused -ne $lastPauseState) {
        $pauseMessage = if ($pause.paused) {
            "Frontend training paused."
        } else {
            "Frontend training resumed."
        }
        Write-WatchEvent "training_pause" $pauseMessage
        $lastPauseState = [bool]$pause.paused
    }

    $beat = [ordered]@{
        at = (Get-Date).ToUniversalTime().ToString("o")
        qwenListening = [bool](((Get-QwenProcess) -or (Get-QwenListenerProcess)) -and (Test-Port 8888))
        paused = [bool]$pause.paused
        manualPause = [bool]$pause.manual_pause
        cs2Sleep = [bool]$pause.cs2_sleep
        gymStatus = if ($state) { $state.status } else { "unknown" }
        systemsStatus = if ($state -and $state.systemsStatus) { $state.systemsStatus } else { $null }
        attempts = if ($state) { $state.attempts } else { $null }
        infrastructureErrors = if ($state) { $state.infrastructureErrors } else { $null }
        cudaUnsafe = [bool]$script:cudaUnsafe
        crashLatched = [bool]$script:gymCrashLatched
    }
    Set-Content -LiteralPath $heartbeat -Value ($beat | ConvertTo-Json -Compress)
    $task = if ($state -and $state.taskId) { $state.taskId } else { "-" }
    $dashPid = $null
    $dashReceipt = Join-Path $runtimeDir "dashboard-runtime.json"
    if (Test-Path -LiteralPath $dashReceipt) {
        try { $dashPid = (Get-Content -LiteralPath $dashReceipt -Raw | ConvertFrom-Json).pid } catch {}
    }
    $dash = if (Test-LoopbackPort 4177) {
        if ($dashPid) { "4177/pid=$dashPid" } else { "4177" }
    } else { "down" }
    $hostLine = "  gym={0,-12} qwen={1} dash={2} pause={3} task={4}" -f `
        $beat.gymStatus, `
        $(if ($beat.qwenListening) { "up" } else { "down" }), `
        $dash, `
        $(if ($beat.paused) { "on" } else { "off" }), `
        $task
    if ($hostLine -ne $lastHostLine) {
        Write-Host $hostLine
        $lastHostLine = $hostLine
        $quietBeats = 0
    } else {
        $quietBeats++
        if ($quietBeats -ge 8) {
            Write-Host $hostLine
            $quietBeats = 0
        }
    }
} catch {
    Write-WatchEvent "watchdog_error" $_.Exception.Message
    throw
} finally {
    if ($script:qwenStartup) { $script:qwenStartup.Dispose(); $script:qwenStartup = $null }
}
