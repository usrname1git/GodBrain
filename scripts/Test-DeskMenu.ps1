[CmdletBinding()]
param([switch]$UiSmoke, [switch]$AirPlayLive, [string]$ModelScreenshot, [string]$StatusScreenshot)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "GodBrain-SharedMemory.ps1")
if ($AirPlayLive -and -not $UiSmoke) { throw '-AirPlayLive requires -UiSmoke.' }
if ($ModelScreenshot -and -not $UiSmoke) { throw '-ModelScreenshot requires -UiSmoke.' }
if ($StatusScreenshot -and -not $UiSmoke) { throw '-StatusScreenshot requires -UiSmoke.' }
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot "Show-DeskMenu.ps1"), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }
$script:fixtureRoot = $PSScriptRoot
foreach ($name in @("Get-ModelLine", "Get-TokLine", "Get-GpuLine", "Format-DeskGpuStatusRow", "Get-ImageRateLine", "Get-LyricsRateLine", "Get-LibrespotLine", "Get-WhisperLine", "Get-VoiceBridgeLine", "Get-ModelPickFile", "Start-SelectedModel", "Invoke-StopModel8888Core", "Stop-ActiveModel",
    "Invoke-DeskTailscale", "Get-DeskServeMapping", "Read-DeskServeMapping", "Get-TailscaleServeLine", "Start-DeskPhoneServe",
    "Get-DeskJailRoots", "ConvertTo-DeskAskPath", "Test-DeskGrantedPath", "Test-DeskPathToken", "Read-DeskGrantedBytes", "Get-DeskImagePayload", "Wait-DeskImageResult", "Test-DeskWriteSlash", "Test-DeskVisionImage", "Test-DeskNeedsCompleteReview", "Invoke-DeskVisionAsk", "Invoke-DeskAsk", "Show-Page")) {
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    if (-not $definition) { throw "Missing function: $name" }
    . ([scriptblock]::Create($definition.Extent.Text.Replace('$PSScriptRoot', '$script:fixtureRoot')))
}

function Test-Port([int]$Port) { return $Port -in $script:ports }
function Invoke-RestMethod {
    param([string]$Uri, [int]$TimeoutSec, [string]$Method, [string]$Body, [string]$ContentType, [hashtable]$Headers)
    if ($script:httpFails) { throw "Fixture HTTP failure" }
    $script:lastUri = $Uri
    $script:lastTimeoutSec = $TimeoutSec
    $script:lastBody = $Body
    $script:lastAuthorization = $null
    if ($Headers -and $Headers.Contains("Authorization")) {
        $script:lastAuthorization = [string]$Headers["Authorization"]
    }
    if ($Method -eq "Post") { $script:lastPostBody = $Body }
    if ($script:asyncFixture -and $Uri -eq "http://127.0.0.1:8871/v1/images/generations") {
        $script:imagePostCount++
        $script:fixtureRequestId = ($Body | ConvertFrom-Json).request_id
        return @{ request_id = $script:fixtureRequestId; status = "running" }
    }
    if ($script:asyncFixture -and $Uri -like "http://127.0.0.1:8871/v1/images/jobs/*") {
        return @{ request_id = $script:fixtureRequestId; status = $script:fixtureJobStatus
            result = [pscustomobject]@{ path = "async-fixture.png"; width = 1024; height = 1024; steps = 40; seed = 0 }
            error = "fixture generation failure" }
    }
    if ($script:askResponses -and $script:askResponses.ContainsKey($Uri)) { return $script:askResponses[$Uri] }
    return $script:response
}
function Get-CimInstance {
    param([string]$ClassName, [string]$Filter, [string]$ErrorAction)
    if ($script:processFails) { throw "Fixture process failure" }
    return $script:processes
}
function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', got '$Actual'." }
}
function Assert-Throws([scriptblock]$Action, [string]$Expected) {
    try { & $Action } catch {
        if ($_.Exception.Message -notlike $Expected) { throw }
        return
    }
    throw "Expected failure: $Expected"
}

& {
    $script:pages = @{ Monitor = [pscustomobject]@{Visible=$false}; Status = [pscustomobject]@{Visible=$true} }
    $script:railMarks = @()
    $script:monitorSnapshot = $null
    $script:monitorJob = $null
    $script:monitorReads = 0
    function Start-MonitorOperation([string]$Control) { $script:monitorReads++ }
    $script:CaptureView = 'Monitor'
    Show-Page 'Monitor'
    Assert-Equal $script:monitorReads 0
    $script:CaptureView = $null
    Show-Page 'Monitor'
    Assert-Equal $script:monitorReads 1
    Write-Output 'PASS: Monitor capture suppresses automatic hardware reads; normal navigation still starts them.'
}

& {
    Add-Type -AssemblyName System.Drawing
    $definition = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-GodBrainIcon'
    }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
    foreach ($size in @(16,24,32,48,64,128,256)) {
        $icon = New-GodBrainIcon -Size $size
        try {
            Assert-Equal $icon.Width $size
            Assert-Equal $icon.Height $size
            $bitmap = $icon.ToBitmap()
            try {
                Assert-Equal $bitmap.GetPixel(0,0).A 0
                if ($bitmap.GetPixel([int]($size / 2),[int]($size / 4)).A -eq 0) {
                    throw 'Command Center icon artwork is missing.'
                }
            } finally { $bitmap.Dispose() }
        } finally {
            $icon.Dispose()
            $script:iconStream.Dispose()
        }
    }
}

& {
    foreach ($name in @("Show-MouthHoldInfo", "Invoke-StopMouthHoldCore", "Stop-MouthHold", "Invoke-WatchTaskCore", "Set-WatchTask")) {
        $definition = $ast.Find({ param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text.Replace('[System.Windows.Forms.MessageBox]::Show', 'Show-ControlFixtureMessage')))
    }
    $Repo = "fixture"; $script:controlCalls = @(); $script:controlFailure = ''
    function Show-ControlFixtureMessage([string[]]$Values) {
        Assert-Equal $Values.Count 2
        $script:controlMessage = $Values[0]
        $script:controlCaption = $Values[1]
    }
    function Update-Status {}
    function Confirm-Stop { param($Message, $Title); return $true }
    function Set-DeskPause { param($Name); $script:controlCalls += "hold:on" }
    function Set-GodBrainMouthPaused { param($RepoRoot, $On); $script:controlCalls += "hold:on" }
    function Invoke-EnableDeskAfterCs2Core { return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "CS2" } }
    function Invoke-WatchTaskControl { param($Action)
        $script:controlCalls += "task:$Action"
        if ($script:controlFailure -eq $Action) { throw "Access denied fixture" }
    }
    function Set-Content { param($LiteralPath, $Value); $script:controlCalls += "hold:$Value" }
    function Stop-Process { throw "Image-name-wide termination must not run." }
    function Stop-Cs2OwnedProcess { param($Process); $script:controlCalls += "stop:$($Process.ProcessId)" }
    function Get-CimInstance { param($ClassName, $Filter, $ErrorAction)
        return @(
            @{ Name = "llama-server.exe"; ProcessId = 10; CommandLine = "llama-server.exe --port 8000" },
            @{ Name = "llama-server.exe"; ProcessId = 11; CommandLine = "llama-server.exe --port 8001" },
            @{ Name = "llama-server.exe"; ProcessId = 12; CommandLine = "llama-server.exe --port 80001" },
            @{ Name = "llama-server.exe"; ProcessId = 13; CommandLine = "llama-server.exe --port=8000" },
            @{ Name = "python.exe"; ProcessId = 14; CommandLine = "python.exe --port 8888" }
        )
    }
    function Start-Process { param($FilePath, $ArgumentList, $WindowStyle, [switch]$Wait, [switch]$PassThru)
        $script:controlCalls += ($ArgumentList -join " ")
        return @{ ExitCode = 0 }
    }
    Show-MouthHoldInfo
    Assert-Equal $script:controlCaption "Legacy llama :8000"
    foreach ($phrase in @("Status > Model > Start", ":8888", "Qwen-Image (:8871) is image-only",
            "legacy llama-server :8000 startup hold", "Info starts nothing", "Hold does not stop")) {
        if (-not $script:controlMessage.Contains($phrase)) { throw "Legacy llama explanation is missing: $phrase" }
    }
    Assert-Equal $script:controlCalls.Count 0
    Stop-MouthHold
    Assert-Equal ($script:controlCalls -join ",") "hold:on,stop:10,stop:13"
    $script:controlCalls = @()
    Set-WatchTask "ENABLE"
    Assert-Equal ($script:controlCalls -join ",") "task:ENABLE,hold:off,task:RUN"
    $script:controlCalls = @()
    Set-WatchTask "DISABLE"
    Assert-Equal ($script:controlCalls -join ",") "task:DISABLE,hold:on"
    $script:controlFailure = 'ENABLE'
    $script:controlCalls = @()
    Set-WatchTask 'ENABLE'
    Assert-Equal ($script:controlCalls -join ',') 'task:ENABLE'
    Assert-Equal $script:controlMessage 'Access denied fixture'
    $script:controlFailure = 'RUN'
    $script:controlCalls = @()
    Set-WatchTask 'ENABLE'
    Assert-Equal ($script:controlCalls -join ',') 'task:ENABLE,hold:off,task:RUN'
    if ($script:controlMessage -notlike '*Watch enabled*Access denied fixture*') {
        throw 'Watch start failure lost the Scheduler diagnostic or enabled state.'
    }
    $script:controlFailure = ''
}

& {
    $definition = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-WatchTaskControl'
    }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
    $script:taskExit = 0
    $script:taskCalls = @()
    $script:taskFiles = @()
    function Test-Path { param($LiteralPath, $PathType)
        if ($LiteralPath -eq 'C:\Tools\TeamM2\wsudo.exe') { return $true }
        return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
    }
    function Start-Process {
        param($FilePath, $ArgumentList, $WindowStyle, [switch]$Wait, [switch]$PassThru,
            $RedirectStandardOutput, $RedirectStandardError)
        Assert-Equal $FilePath 'C:\Tools\TeamM2\wsudo.exe'
        Assert-Equal ($ArgumentList[0..2] -join ' ') "-A -w $env:SystemRoot\System32\schtasks.exe"
        $script:taskCalls += ($ArgumentList[3..($ArgumentList.Count - 1)] -join ' ')
        $script:taskFiles += @($RedirectStandardOutput, $RedirectStandardError)
        [IO.File]::WriteAllText($RedirectStandardOutput, '')
        [IO.File]::WriteAllText($RedirectStandardError, 'Scheduler access denied fixture')
        return @{ ExitCode = $script:taskExit }
    }
    Invoke-WatchTaskControl 'ENABLE'
    Invoke-WatchTaskControl 'RUN'
    Invoke-WatchTaskControl 'DISABLE'
    Invoke-WatchTaskControl 'ENABLE' 'GodBrainLogon'
    Assert-Equal ($script:taskCalls -join ',') '/Change /TN GodBrainWatch /ENABLE,/Run /TN GodBrainWatch,/Change /TN GodBrainWatch /DISABLE,/Change /TN GodBrainLogon /ENABLE'
    $script:taskExit = 1
    $failed = $false
    try { Invoke-WatchTaskControl 'ENABLE' } catch {
        $failed = $_.Exception.Message -like '*exit 1*Scheduler access denied fixture*'
    }
    Assert-Equal $failed $true
    foreach ($file in $script:taskFiles) {
        if ([IO.File]::Exists($file)) { throw "Watch task capture was not cleaned: $file" }
    }
    $calls = $script:taskCalls.Count
    $failed = $false
    try { Invoke-WatchTaskControl 'DELETE' } catch { $failed = $true }
    Assert-Equal $failed $true
    Assert-Equal $script:taskCalls.Count $calls
    foreach ($action in @('RUN', 'DISABLE')) {
        $failed = $false
        try { Invoke-WatchTaskControl $action 'GodBrainLogon' } catch { $failed = $true }
        Assert-Equal $failed $true
        Assert-Equal $script:taskCalls.Count $calls
    }
}

& {
    foreach ($name in @("Invoke-StopOwnedListenerCore", "Stop-OwnedListener")) {
        $definition = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        if (-not $definition) { throw "Missing listener stop guard: $name" }
        . ([scriptblock]::Create($definition.Extent.Text.Replace(
            '[System.Windows.Forms.MessageBox]::Show', 'Show-ListenerFixtureMessage')))
    }
    $Repo = "C:\fixture\GodBrain"
    $script:listenerActions = @()
    $script:listenerMessage = ""
    $script:listenerImage = "$Repo\godbrain_core\cpp_kernel\godbrain-kernel.exe"
    $script:listenerPresent = $true
    $script:listenerOpenFails = $false
    $script:listenerStopFails = $false
    function Get-NetTCPConnection {
        param($LocalPort, $State, $ErrorAction)
        if ($script:listenerPresent) { return @{ OwningProcess = 73 } }
    }
    function Get-CimInstance { throw "Stop must not depend on elevated-process CIM metadata." }
    function Show-ListenerFixtureMessage([string]$Message) { $script:listenerMessage = $Message; return "OK" }
    function Open-DeskListenerProcess {
        param($ProcessId)
        Assert-Equal $ProcessId 73
        if ($script:listenerOpenFails) { throw [ComponentModel.Win32Exception]::new(5) }
        $handle = [pscustomobject]@{ ExecutablePath = $script:listenerImage }
        $handle | Add-Member ScriptMethod WaitForExit {
            param($Milliseconds)
            Assert-Equal $Milliseconds 3000
            $script:listenerActions += "wait"
            return $true
        }
        $handle | Add-Member ScriptMethod Dispose { $script:listenerActions += "dispose" }
        return $handle
    }
    function Set-DeskPause { param($Name); $script:listenerActions += "hold:$Name" }
    function Stop-Process {
        param($Id, [switch]$Force, $ErrorAction)
        Assert-Equal $Id 73
        Assert-Equal $Force $true
        Assert-Equal $ErrorAction "Stop"
        if ($script:listenerStopFails) { throw [ComponentModel.Win32Exception]::new(5) }
        $script:listenerActions += "stop:$Id"
    }
    Assert-Equal (Stop-OwnedListener 8083 "godbrain-kernel.exe" "Kernel") $true
    Assert-Equal ($script:listenerActions -join ",") "hold:kernel,stop:73,wait,dispose"
    foreach ($image in @("C:\elsewhere\godbrain-kernel.exe",
                          "C:\fixture\GodBrain-other\godbrain-kernel.exe",
                          "$Repo\godbrain_core\cpp_kernel\not-godbrain-kernel.exe")) {
        $script:listenerImage = $image
        $script:listenerActions = @()
        Assert-Equal (Stop-OwnedListener 8083 "godbrain-kernel.exe" "Kernel") $false
        Assert-Equal ($script:listenerActions -join ",") "dispose"
        if ($script:listenerMessage -notlike "*not the GodBrain process*") { throw "Wrong-owner refusal was lost." }
    }
    $script:listenerImage = "$Repo\godbrain_core\cpp_kernel\godbrain-kernel.exe"
    $script:listenerOpenFails = $true
    $script:listenerActions = @()
    Assert-Equal (Stop-OwnedListener 8083 "godbrain-kernel.exe" "Kernel") $false
    Assert-Equal ($script:listenerActions -join ",") ""
    if ($script:listenerMessage -notlike "*Windows denied process access*" -or
        $script:listenerMessage -like "*not the GodBrain process*") { throw "An unreadable identity was misreported as a wrong owner." }
    $script:listenerOpenFails = $false
    $script:listenerStopFails = $true
    Assert-Equal (Stop-OwnedListener 8083 "godbrain-kernel.exe" "Kernel") $false
    Assert-Equal ($script:listenerActions -join ",") "hold:kernel,dispose"
    if ($script:listenerMessage -notlike "*matching privilege*") { throw "Elevation-boundary stop failure was hidden." }
    $script:listenerPresent = $false
    $script:listenerActions = @()
    Assert-Equal (Stop-OwnedListener 8083 "godbrain-kernel.exe" "Kernel") $false
    Assert-Equal ($script:listenerActions -join ",") ""
    if ($script:listenerMessage -notlike "*already down*") { throw "Missing listener was not reported." }
}

& {
    foreach ($name in @("Invoke-EnableDeskAfterCs2Core", "Enable-DeskAfterCs2")) {
        $definition = $ast.Find({ param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text.Replace('[System.Windows.Forms.MessageBox]::Show', 'Write-Output')))
    }
    $Repo = "fixture"
    $script:resumeCalls = @()
    $script:logonInstalled = $true
    function Clear-GodBrainCs2Pause { param($RepoRoot); $script:resumeCalls += "clear" }
    function Test-GodBrainTaskExists { param($Name); Assert-Equal $Name 'GodBrainLogon'; return $script:logonInstalled }
    function Invoke-WatchTaskControl { param($Action, $TaskName)
        Assert-Equal $Action 'ENABLE'
        Assert-Equal $TaskName 'GodBrainLogon'
        $script:resumeCalls += "logon"
    }
    if (-not (Enable-DeskAfterCs2)) { throw "Explicit resume should clear the hold and re-enable Logon." }
    Assert-Equal ($script:resumeCalls -join ",") "clear,logon"
    $script:resumeCalls = @()
    function Clear-GodBrainCs2Pause { param($RepoRoot); throw "CS2 is running. Close the game before starting models or Watch." }
    $running = @(Enable-DeskAfterCs2)
    Assert-Equal $running[-1] $false
    Assert-Equal ($script:resumeCalls -join ",") ""
    $script:resumeCalls = @()
    function Clear-GodBrainCs2Pause { param($RepoRoot); $script:resumeCalls += "clear" }
    function Invoke-WatchTaskControl { param($Action, $TaskName); throw "fixture logon denied" }
    $denied = @(Enable-DeskAfterCs2)
    Assert-Equal $denied[-1] $false
    Assert-Equal ($script:resumeCalls -join ",") "clear"
    $script:resumeCalls = @()
    $script:logonInstalled = $false
    if (-not (Enable-DeskAfterCs2)) { throw "Missing Logon task should still allow explicit CS2 resume." }
    Assert-Equal ($script:resumeCalls -join ",") "clear"
}

& {
    foreach ($name in @(
        "Invoke-EnableDeskAfterCs2Core", "Invoke-WatchTaskCore", "Invoke-TailscaleDeskStartCore",
        "Invoke-HostServiceCore", "Invoke-StopOwnedListenerCore", "Invoke-StopMouthHoldCore",
        "Invoke-StopModel8888Core", "Invoke-StopImage8871Core", "Invoke-StopGymCore",
        "Invoke-DeskActionRequest"
    )) {
        $definition = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        if (-not $definition) { throw "Missing shared desk action helper: $name" }
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $Repo = "C:\fixture\GodBrain"
    $script:deskReqCalls = @()
    function Test-GenerateBusy { $script:deskReqCalls += "busy"; return $true }
    function Stop-Cs2OwnedProcess { param($Process); $script:deskReqCalls += "owned:$($Process.ProcessId)" }
    function Get-PortListener {
        param($Port)
        if ($Port -eq 8871) {
            return [pscustomobject]@{
                ProcessId = 88; ParentProcessId = 87
                ExecutablePath = "C:\Python\python.exe"
                CommandLine = "python.exe $Repo\scripts\qwen_image_server.py"
            }
        }
        return $null
    }
    function Get-CimInstance {
        param($ClassName, $Filter, $ErrorAction)
        if ($Filter -eq "ProcessId = 87") {
            return [pscustomobject]@{ ProcessId = 87; CommandLine = "pwsh.exe -File $Repo\scripts\Start-QwenImage.ps1" }
        }
        return @()
    }
    $busyCheck = Invoke-DeskActionRequest ([pscustomobject]@{ Kind = "check_stop_model_8888"; Title = "Model" })
    Assert-Equal $busyCheck.PromptStopModel8888 $true
    Assert-Equal $busyCheck.Busy $true
    Assert-Equal ($script:deskReqCalls -join ",") "busy"
    $script:deskReqCalls = @()
    $imgRes = Invoke-DeskActionRequest ([pscustomobject]@{ Kind = "stop_image_8871"; Title = "Model" })
    Assert-Equal $imgRes.Succeeded $true
    Assert-Equal ($script:deskReqCalls -join ",") "owned:88,owned:87"
    $gymRes = Invoke-DeskActionRequest ([pscustomobject]@{ Kind = "stop_gym"; Title = "Gym" })
    Assert-Equal $gymRes.Succeeded $false
    Assert-Equal $gymRes.Message "Gym is already down."
    Assert-Throws { Invoke-DeskActionRequest ([pscustomobject]@{ Kind = "bogus" }) } "*Unsupported desk action*"
}

$script:ports = @()
$script:httpFails = $false
Assert-Equal (Get-ModelLine) "No model: :8888 / :8871 down"

$script:ports = @(8871)
$script:response = @{ ok = $true; ready = $true; weights = "C:\nvme\Qwen-Image-2.1" }
Assert-Equal (Get-ModelLine) "Qwen-Image-2.1  :8871"
Assert-Equal $script:lastUri "http://127.0.0.1:8871/health"
$script:ports = @(8871, 8888)
Assert-Equal (Get-ModelLine) "Qwen-Image-2.1  :8871"
$script:httpFails = $true
Assert-Equal (Get-ModelLine) "8871 up, health unread"

$script:ports = @(8888)
Assert-Equal (Get-ModelLine) "8888 up, models unread"
$script:httpFails = $false
$script:response = @{ data = @(@{ id = "qwen-text-fixture"; max_model_len = 8192 }) }
Assert-Equal (Get-ModelLine) "qwen-text-fixture  ctx=8192"
Assert-Equal $script:lastUri "http://127.0.0.1:8888/v1/models"

$script:ports = @(8871)
$script:response = @{ ready = $true; busy = $true }
$script:tokSample = @{ At = [datetime]::UtcNow; Total = 123; Text = "stale text rate" }
Assert-Equal (Get-TokLine) "image busy (progress unavailable)"
Assert-Equal $script:tokSample $null
$script:response.busy = $false
Assert-Equal (Get-TokLine) "image idle"
$script:response.ready = $false
Assert-Equal (Get-TokLine) "image loading"
$script:response.ready = $true
$script:response.progress = @{
    phase = "denoising"; completed_steps = 12; total_steps = 40; elapsed_seconds = 240
    steps_per_second = 0.05; seconds_per_step = 20
}
Assert-Equal (Get-TokLine) ("12/40 steps, 240s, {0:0.0} s/step" -f 20)
$script:response.progress.steps_per_second = 2
Assert-Equal (Get-TokLine) ("12/40 steps, 240s, {0:0.00} steps/s" -f 2)
$script:response.progress.steps_per_second = $null
$script:response.progress.seconds_per_step = $null
$script:response.progress.completed_steps = 1
Assert-Equal (Get-TokLine) "1/40 steps, 240s"
foreach ($phase in @("loading", "preparing", "decoding", "saving", "unloading", "done")) {
    $script:response.progress.phase = $phase
    Assert-Equal (Get-TokLine) "$phase, 240s"
}
$script:response.progress.phase = "failed"
Assert-Equal (Get-TokLine) "image failed, 240s"
$script:response.progress.phase = "idle"
Assert-Equal (Get-TokLine) "image idle"
$script:response.progress.phase = "invalid"
Assert-Equal (Get-TokLine) "image progress unread"
$script:httpFails = $true
Assert-Equal (Get-TokLine) "image status unread"
$script:httpFails = $false
$script:ports = @(8888)
$script:response = @{ prompt_tokens_total = 125; completion_tokens_total = 75; busy = $false }
$script:tokSample = @{ At = [datetime]::UtcNow.AddSeconds(-2); Total = 160; Text = "idle" }
if ((Get-TokLine) -notmatch '^\d+ T/s$') { throw "Text throughput lost its token units." }
$script:ports = @()
Assert-Equal (Get-TokLine) "idle"
Assert-Equal $script:tokSample $null
$script:ports = @(8765)
$script:response = @{ status = "running"; device = "cuda"; tok_per_sec = 148.4; rt_x = 24.1; current_step = "Whisper 148 T/s (24.1x RT)" }
Assert-Equal (Get-TokLine) "lyrics: 148 T/s (24.1x, cuda)"
$script:response.status = "idle"
Assert-Equal (Get-TokLine) "idle"
$script:ports = @()
if ($ast.Extent.Text -notmatch '\$rowGpu = Add-Row \$pageStatus "GPU / Rate"') {
    throw "Merged GPU / Rate status row is missing or mislabeled."
}
& {
    function nvidia-smi { return "67, 15900, 16376, 3015, 25100, 92, 365.4" }
    Assert-Equal (Get-GpuLine) ("GPU 67{0}C · 15.5/16.0G · 3015/25100 MHz · 92% · 365W" -f [char]0x00B0)
    Assert-Equal (Format-DeskGpuStatusRow ((Get-GpuLine) -replace "^GPU ", "") "42 T/s") ("67{0}C · 15.5/16.0G · 3015/25100 MHz · 92% · 365W | 42 T/s" -f [char]0x00B0)
    function nvidia-smi { return "33, 1302, 16376, [N/A], [N/A], [Not Supported], 33.7" }
    Assert-Equal (Get-GpuLine) ("GPU 33{0}C · 1.3/16.0G · 34W" -f [char]0x00B0)
    function nvidia-smi { throw "nvml unavailable" }
    Assert-Equal (Get-GpuLine) "GPU unread"
    Assert-Equal (Format-DeskGpuStatusRow "" "") "unread | idle"
}
if ($ast.Extent.Text -notmatch 'Add-Pair \$pageStatus "Speech/OCR" \d+ \{ Start-VoiceDoor \} \{ Stop-VoiceDoor \}') {
    throw "Speech/OCR is missing its shared Start and Stop actions."
}
if ($ast.Extent.Text -notmatch 'Add-Pair \$pageStatus "librespot" \d+ \{ Start-LibrespotDesk \} \{ Stop-LibrespotDesk \}') {
    throw "librespot is missing its Start and Stop actions."
}
& {
    $watchY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "AFK Watch" (\d+)').Groups[1].Value)
    $modelY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "Model" (\d+)').Groups[1].Value)
    $webY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "Web" (\d+)').Groups[1].Value)
    $gymY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "Gym" (\d+)').Groups[1].Value)
    $libY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "librespot" (\d+)').Groups[1].Value)
    $ocrY = [int]([regex]::Match($ast.Extent.Text, 'Add-Pair \$pageStatus "Speech/OCR" (\d+)').Groups[1].Value)
    if ($watchY -ge $modelY) { throw "AFK Watch ($watchY) must be above Model ($modelY)." }
    if ($webY -ge $gymY) { throw "Web ($webY) must be above Gym ($gymY)." }
    if ($libY -ge $ocrY) { throw "librespot ($libY) must be above Speech/OCR ($ocrY)." }
    $script:processes = @([pscustomobject]@{ ProcessId = 4321 })
    $script:ports = @(57621)
    Assert-Equal (Get-LibrespotLine) "up :57621 (PID 4321)"
    $script:ports = @()
    Assert-Equal (Get-LibrespotLine) "up (PID 4321)"
    $script:processes = @()
}
if ($ast.Extent.Text -notmatch 'Add-Pair \$pageStatus "Voice Bridge" \d+ \{ Start-VoiceBridgeServer \} \{ Stop-VoiceBridgeServer \}') {
    throw "Voice Bridge is missing its shared Start and Stop actions on Status."
}
if ($ast.Extent.Text -notmatch 'Add-Pair \$pageStatus "AirPlay"' -or
    $ast.Extent.Text -notmatch 'AirPlay = Get-GodBrainAirPlayLine' -or
    $ast.Extent.Text -notmatch 'AddParameter\(''AirPlayRequest'', \$Action\)' -or
    $ast.Extent.Text -notmatch 'Update-AirPlayOperation\s*(?:;|\})') {
    throw 'AirPlay row, passive snapshot or asynchronous operation routing is missing.'
}

$script:ports = @()
$script:httpFails = $false
Assert-Equal (Get-WhisperLine) "down"
$script:ports = @(8001)
$script:response = @{ service = "voice"; device = "cpu"; ocr = "cpu" }
Assert-Equal (Get-WhisperLine) "CPU up :8001"
$script:response.ocr = "qwen"
Assert-Equal (Get-WhisperLine) "CPU up :8001 OCR=tower"
$script:response.components = @{ ocr_cpu = @{ state = "unready"; detail = "fixture loader failed" } }
Assert-Equal (Get-WhisperLine) "CPU up :8001 / OCR fail: fixture loader failed"
$script:response = @{ service = "other"; device = "cpu"; ocr = "cpu" }
Assert-Equal (Get-WhisperLine) "down (other)"
$script:httpFails = $true
Assert-Equal (Get-WhisperLine) "health unread"
$script:httpFails = $false
$script:ports = @()

Assert-Equal (Get-VoiceBridgeLine) "down"
$script:ports = @(8089)
$script:response = @{ service = "voice-assistant"; bridge = @{ connected = $false } }
Assert-Equal (Get-VoiceBridgeLine) "up :8089 (waiting Brave)"
$script:response = @{ service = "voice-assistant"; bridge = @{ connected = $true } }
Assert-Equal (Get-VoiceBridgeLine) "up :8089 (Brave)"
$script:response = @{ service = "other" }
Assert-Equal (Get-VoiceBridgeLine) "down (other)"
$script:httpFails = $true
Assert-Equal (Get-VoiceBridgeLine) "health unread"
$script:httpFails = $false
$script:ports = @()

& {
    function Get-TailscaleExe { return (Join-Path $PSHOME "pwsh.exe") }
    Assert-Equal (Invoke-DeskTailscale @("-NoProfile", "-Command", "'{}'")) "{}"
    Assert-Throws { Invoke-DeskTailscale @("-NoProfile", "-Command", "exit 7") } "*exit 7*"
    Assert-Throws { Invoke-DeskTailscale @("-NoProfile", "-Command", "Start-Sleep -Seconds 20") } "*timed out*"
    $configuration = '{"TCP":{"443":{"HTTPS":true}},"Web":{"fixture.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8085"}}}}}' | ConvertFrom-Json
    Assert-Equal (Get-DeskServeMapping $configuration).Configured $true
    Assert-Equal (Get-DeskServeMapping $configuration).Url "https://fixture.ts.net/"
    Assert-Equal (Get-DeskServeMapping ([pscustomobject]@{})).Empty $true
    Assert-Equal (Get-DeskServeMapping $null).Empty $true
    foreach ($invalid in @($false, 1, "null", @())) {
        Assert-Throws { Get-DeskServeMapping $invalid } "*Invalid*"
    }
    $script:serveConfig = $configuration
    $script:serveRaw = $null
    $script:serveNode = [pscustomobject]@{ BackendState = "Running"; Self = @{ Online = $true } }
    $script:serveCommands = @()
    function Invoke-DeskTailscale([string[]]$Arguments) {
        $script:serveCommands += ,$Arguments
        if ($Arguments[0] -eq "status") { return $script:serveNode | ConvertTo-Json -Depth 5 -Compress }
        if ($Arguments[1] -eq "status") {
            if ($null -ne $script:serveRaw) { return $script:serveRaw }
            return ConvertTo-Json -InputObject $script:serveConfig -Depth 8 -Compress
        }
        Assert-Equal ($Arguments -join " ") "serve --bg --https=443 http://127.0.0.1:8085"
        $script:serveConfig = $configuration
    }
    function Get-ServiceWord { return $script:tailServiceWord }
    $script:tailServiceWord = "running"
    $script:ports = @(8085)
    Assert-Equal (Get-TailscaleServeLine) "HTTPS :443 -> :8085 (background)"
    Start-DeskPhoneServe
    if (@($script:serveCommands | Where-Object { $_[1] -eq "--bg" }).Count) { throw "Persistent Serve was needlessly reconfigured." }
    $script:serveConfig = [pscustomobject]@{}
    Start-DeskPhoneServe
    Assert-Equal (Get-DeskServeMapping $script:serveConfig).Configured $true
    $script:serveConfig = $null
    $script:serveCommands = @()
    Assert-Equal (Get-TailscaleServeLine) "Remote Dashboard not configured"
    if (@($script:serveCommands | Where-Object { $_[1] -eq "--bg" }).Count) {
        throw "Polling configured an empty Serve mapping."
    }
    Start-DeskPhoneServe
    Assert-Equal (Get-DeskServeMapping $script:serveConfig).Configured $true
    Assert-Equal (@($script:serveCommands | Where-Object { $_[1] -eq "--bg" }).Count) 1
    foreach ($invalid in @("", " ", "not json", "[]", "[{}]", "false", "1", '"null"',
                           '{"AllowFunnel":false}', '{"AllowFunnel":[]}')) {
        $script:serveRaw = $invalid
        $script:serveCommands = @()
        Assert-Throws { Start-DeskPhoneServe } "*"
        if (@($script:serveCommands | Where-Object { $_[1] -eq "--bg" }).Count) {
            throw "Invalid Serve output caused configuration writes."
        }
        if ((Get-TailscaleServeLine) -notlike "Serve unread:*") {
            throw "Invalid Serve output was not reported."
        }
    }
    $script:serveRaw = $null
    $script:ports = @()
    Assert-Equal (Get-TailscaleServeLine) "HTTPS :443 -> :8085 (backend down)"
    $script:serveNode.Self.Online = $false
    Assert-Equal (Get-TailscaleServeLine) "Configured / tailnet offline"
    $script:serveNode.Self.Online = "true"
    Assert-Equal (Get-TailscaleServeLine) "Configured / tailnet offline"
    $script:tailServiceWord = "stopped"
    Assert-Equal (Get-TailscaleServeLine) "service stopped"
    $configuration.Web.'fixture.ts.net:443'.Handlers.'/'.Proxy = "http://127.0.0.1:8083"
    Assert-Equal (Get-DeskServeMapping $configuration).Configured $false
    $script:serveConfig = $configuration
    Assert-Throws { Start-DeskPhoneServe } "*left unchanged*"
    $configuration.Web.'fixture.ts.net:443'.Handlers.'/'.Proxy = @("http://127.0.0.1:8085")
    Assert-Equal (Get-DeskServeMapping $configuration).Configured $false
    $configuration.Web.'fixture.ts.net:443'.Handlers.'/'.Proxy = "http://127.0.0.1:8085"
    $configuration | Add-Member AllowFunnel ([pscustomobject]@{ 'fixture.ts.net:443' = $true })
    Assert-Equal (Get-DeskServeMapping $configuration).Configured $false
    Assert-Throws { Start-DeskPhoneServe } "*left unchanged*"
    $configuration.AllowFunnel.'fixture.ts.net:443' = $false
    Assert-Equal (Get-DeskServeMapping $configuration).Configured $true
}
if ($ast.Extent.Text -notmatch 'Add-Row \$pageStatus "Serve"' -or
    $ast.Extent.Text -notmatch '(?s)function Start-TailscaleDesk.*?Set-TailscaleForCs2 \$true\s+Start-DeskPhoneServe') {
    throw "Tailscale Serve status or default background start is missing."
}

function Start-ImageDoor { $script:imageStarted = $true }
function Stop-ImageDoor { $script:imageStopped = $true }
function Enable-DeskAfterCs2 { return $script:canResume }
function Stop-Door { $script:slotStopped = $true; return $true }
function Start-Door([string]$File, [string[]]$Options) { $script:startedFile = $File; $script:startedOptions = $Options }
function Save-DeskModelControls {
    $script:modelProfiles[$script:modelPick] = Get-DeskModelDefaults $script:modelPick
}
function Test-DeskModelLauncher {}
function Test-DeskQfnPrerequisites {}
function Get-DeskQfnLaunchers { return @() }
function Stop-DeskQfnLauncher { return $false }
function Start-HiddenPwsh([string[]]$ArgumentList) {
    Assert-Equal $ArgumentList[3] "-DeskLaunch"
    $script:startedFile = $ArgumentList[2].Trim('"')
    $script:startedOptions = $ArgumentList[4..($ArgumentList.Count - 1)]
}
. (Join-Path $PSScriptRoot "GodBrain-DeskModel.ps1")
function Test-DeskModelLauncher {}
$script:modelProfiles = @{}
function Update-Status {}
$Start27 = "text-fixture.ps1"
$StartVl = "vision-fixture.ps1"
$StartImage = "image-fixture.ps1"
$StartUncensored = "uncensored-fixture.ps1"
$StartQfn = "qfn-fixture.ps1"
function Test-DeskQfnPrerequisites {}
function Get-DeskQfnLaunchers { return @() }
function Stop-DeskQfnLauncher { return $false }
$script:canResume = $true
foreach ($pick in @("27b", "vl", "image", "uncensored", "qfn")) {
    $script:modelPick = $pick
    $script:imageStarted = $false
    $script:slotStopped = $false
    Start-SelectedModel
    if ($pick -eq "image") {
        Assert-Equal $script:imageStarted $true
        Assert-Equal $script:slotStopped $false
    } else {
        Assert-Equal $script:slotStopped $true
        Assert-Equal $script:startedFile (Get-ModelPickFile)
        Assert-Equal ($script:startedOptions -join ",") ((Get-DeskModelLaunchOptions $pick (Get-DeskModelDefaults $pick)) -join ",")
    }
}
& {
    $definition = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Start-SelectedModel"
    }, $true)
    . ([scriptblock]::Create($definition.Extent.Text.Replace('[System.Windows.Forms.MessageBox]::Show', 'Write-Output')))
    function Test-DeskQfnPrerequisites { throw "fixture QFN insufficient RAM" }
    $script:modelPick = "qfn"
    $script:slotStopped = $false
    $message = @(Start-SelectedModel) -join "`n"
    Assert-Equal $script:slotStopped $false
    if ($message -notlike "*Model was not stopped:*fixture QFN insufficient RAM*") { throw "QFN pre-stop rejection was hidden." }
}
$script:canResume = $false
& {
    foreach ($name in @("Save-DeskModelControls", "Start-SelectedModel")) {
        $definition = $ast.Find({ param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text.Replace('$script:model', '$script:fixtureModel')))
    }
    function Get-ModelPickFile { return "fixture-launcher.ps1" }
    function Test-DeskModelLauncher {}
    function Write-DeskModelProfiles {}
    function Enable-DeskAfterCs2 { return $true }
    function Stop-Door { $script:fixtureSlotStopped = $true; return $true }
    function Start-Door { param($File, $Options); $script:fixtureLaunchContext = $Options[1] }
    function Confirm-Stop {
        param($Message, $Title)
        $script:fixtureConfirmations += $Title
        return $script:fixtureConfirmAllowed
    }
    $script:fixtureModelSettingsError = ""
    $script:fixtureModelSettingsHint = [pscustomobject]@{ Text = "" }
    foreach ($case in @(
        @{ Model="27b"; Context="8192"; Cache="4"; Warn=$false },
        @{ Model="27b"; Context="40960"; Cache="4"; Warn=$false },
        @{ Model="27b"; Context="41216"; Cache="4"; Warn=$true },
        @{ Model="27b"; Context="71680"; Cache="4"; Warn=$true },
        @{ Model="27b"; Context="131072"; Cache="4"; Warn=$true },
        @{ Model="27b"; Context="262144"; Cache="4"; Warn=$true },
        @{ Model="27b"; Context="10240"; Cache="fp16"; Warn=$false },
        @{ Model="27b"; Context="10496"; Cache="fp16"; Warn=$true },
        @{ Model="uncensored"; Context="8192"; Cache="fp16"; Warn=$false },
        @{ Model="uncensored"; Context="10240"; Cache="fp16"; Warn=$false },
        @{ Model="uncensored"; Context="10496"; Cache="fp16"; Warn=$true }
    )) {
        $script:fixtureModelPick = $case.Model
        $script:fixtureModelProfiles = @{}
        $script:fixtureModelContext = [pscustomobject]@{ Text = $case.Context }
        $script:fixtureModelCache = [pscustomobject]@{ SelectedItem = $case.Cache }
        $script:fixtureModelMtp = [pscustomobject]@{ SelectedItem = "Off" }
        $script:fixtureModelVision = [pscustomobject]@{ Checked = $false }
        $script:fixtureModelBudget = [pscustomobject]@{ Text = "13.5" }
        $script:fixtureModelCpuCache = [pscustomobject]@{ Text = "0" }
        foreach ($accept in @($true, $false)) {
            $script:fixtureConfirmAllowed = $accept
            $script:fixtureConfirmations = @()
            $script:fixtureSlotStopped = $false
            $script:fixtureLaunchContext = ""
            Start-SelectedModel
            Assert-Equal ($script:fixtureConfirmations -contains "Large context restart") $case.Warn
            $launch = -not $case.Warn -or $accept
            Assert-Equal $script:fixtureSlotStopped $launch
            Assert-Equal $script:fixtureLaunchContext $(if ($launch) { $case.Context } else { "" })
            Assert-Equal ($script:fixtureModelProfiles[$case.Model].Context -is [string]) $true
        }
    }
}
foreach ($pick in @("27b", "vl", "image", "uncensored", "qfn")) {
    $script:modelPick = $pick
    $script:imageStarted = $false
    $script:slotStopped = $false
    Start-SelectedModel
    Assert-Equal $script:imageStarted $false
    Assert-Equal $script:slotStopped $false
}
$script:canResume = $true
& {
    $script:fixtureVoicePython = (Microsoft.PowerShell.Core\Get-Command python -ErrorAction Stop).Source
    $definition = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Start-VoiceDoor"
    }, $true)
    . ([scriptblock]::Create($definition.Extent.Text.Replace('[System.Windows.Forms.MessageBox]::Show', 'Write-Output')))
    function Get-WhisperLine { return "down" }
    function Test-Port { return $false }
    function Get-Command { return [pscustomobject]@{ Source = $script:fixtureVoicePython } }
    function Start-Process { throw "Speech must use typed child arguments." }
    function Update-Status { $script:fixtureVoiceRefreshed = $true }
    $Repo = Join-Path ([IO.Path]::GetTempPath()) ("desk voice spaces " + [guid]::NewGuid().ToString("N"))
    $scripts = Join-Path $Repo "scripts"
    [void][IO.Directory]::CreateDirectory($scripts)
    $receipt = Join-Path $Repo "launched.json"
    $script:fixtureVoiceRefreshed = $false
    try {
        [IO.File]::WriteAllText((Join-Path $scripts "voice_door.py"), @'
import argparse, json, os
from pathlib import Path
parser = argparse.ArgumentParser()
parser.add_argument("--port")
parser.add_argument("--repo")
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
temporary = root / "launched.tmp"
temporary.write_text(json.dumps({"port": args.port, "repo": args.repo, "cwd": os.getcwd(), "pid": os.getpid()}), encoding="utf-8")
temporary.replace(root / "launched.json")
'@)
        Start-VoiceDoor
        $deadline = [datetime]::UtcNow.AddSeconds(10)
        while (-not (Test-Path -LiteralPath $receipt) -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 50
        }
        if (-not (Test-Path -LiteralPath $receipt)) { throw "Typed speech launch did not reach the inert space-path fixture." }
        $result = Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json
        Assert-Equal $result.port "8001"
        Assert-Equal $result.repo $Repo
        Assert-Equal $result.cwd $Repo
        Assert-Equal $script:fixtureVoiceRefreshed $true
        $child = Get-Process -Id $result.pid -ErrorAction SilentlyContinue
        if ($child) {
            try {
                if (-not $child.WaitForExit(5000)) {
                    $child.Kill()
                    $child.WaitForExit()
                    throw "Inert speech fixture did not exit."
                }
            } finally { $child.Dispose() }
        }
        $script:fixtureVoicePython = Join-Path $Repo "missing-python.exe"
        $script:fixtureVoiceRefreshed = $false
        $failure = @(Start-VoiceDoor)
        if (($failure -join "`n") -notlike "*STT/TTS could not start:*") { throw "Speech launch failure was not surfaced." }
        Assert-Equal $script:fixtureVoiceRefreshed $false
    } finally { Remove-Item -LiteralPath $Repo -Recurse -Force }
}
$script:ports = @(8871)
$script:imageStopped = $false
Stop-ActiveModel
Assert-Equal $script:imageStopped $true
if ($ast.Extent.Text -match '\$rowImage|Stop-TextModel|Add-ModelPick "image" "Image"') {
    throw "The separate Image controls or old model label remain."
}
if ($ast.Extent.Text -notmatch 'Rebuild-DeskModelButtons') {
    throw "Dynamic model catalog builder is missing."
}

$starter = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot "Start-QwenImage.ps1"), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }
$imageEnvironmentGuard = $starter.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Assert-ImageEnvironment"
}, $true)
if (-not $imageEnvironmentGuard -or $starter.Extent.Text -notmatch '\.venv-isolated') {
    throw "Image launch must use and validate the isolated environment."
}
. ([scriptblock]::Create($imageEnvironmentGuard.Extent.Text))
$imageEnvFixture = Join-Path ([IO.Path]::GetTempPath()) ("GodBrain-image-env-test-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $imageEnvFixture | Out-Null
try {
    Assert-Throws { Assert-ImageEnvironment $imageEnvFixture } "*configuration missing*"
    $imageEnvConfig = Join-Path $imageEnvFixture "pyvenv.cfg"
    Set-Content -LiteralPath $imageEnvConfig -Value "include-system-site-packages = false"
    Assert-ImageEnvironment $imageEnvFixture
    Set-Content -LiteralPath $imageEnvConfig -Value "include-system-site-packages = true"
    Assert-Throws { Assert-ImageEnvironment $imageEnvFixture } "*must disable system-site*"
    Set-Content -LiteralPath $imageEnvConfig -Value @(
        "include-system-site-packages = false", "include-system-site-packages = true")
    Assert-Throws { Assert-ImageEnvironment $imageEnvFixture } "*must disable system-site*"
    Set-Content -LiteralPath $imageEnvConfig -Value "home = fixture"
    Assert-Throws { Assert-ImageEnvironment $imageEnvFixture } "*must disable system-site*"
} finally { Remove-Item -LiteralPath $imageEnvFixture -Recurse -Force }
$guard = $starter.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Assert-ImageGpuSlot"
}, $true)
if (-not $guard) { throw "Missing image GPU-slot guard." }
. ([scriptblock]::Create($guard.Extent.Text))
function Test-LoopbackPort([int]$Port) { return $Port -in $script:ports }
function Get-NetTCPConnection {
    param([int]$LocalPort, [string]$State, [string]$ErrorAction)
    return $script:listeners
}
$script:processFails = $false
$script:ports = @()
Assert-ImageGpuSlot
$script:ports = @(8000)
$script:listeners = @(@{ OwningProcess = 42 })
$script:processes = @{ Name = "python.exe"; CommandLine = '"C:\Program Files\Python\python.exe" -m http.server 8000 --bind 127.0.0.1' }
Assert-ImageGpuSlot
$script:processes = @{ Name = "llama-server.exe"; CommandLine = "llama-server.exe --port 8000" }
Assert-Throws { Assert-ImageGpuSlot } "*:8000 is held by a model or unknown process*"
$script:processes = @{ Name = "python.exe"; CommandLine = "python.exe serve_openai.py --port 8000" }
Assert-Throws { Assert-ImageGpuSlot } "*:8000 is held by a model or unknown process*"
$script:processes = $null
Assert-Throws { Assert-ImageGpuSlot } "*:8000 is held by a model or unknown process*"
$script:listeners = @()
Assert-Throws { Assert-ImageGpuSlot } "*Could not identify the :8000 listener*"
$script:ports = @(8888)
Assert-Throws { Assert-ImageGpuSlot } "*:8888 is still listening*"

$Repo = Split-Path $PSScriptRoot -Parent
$script:httpFails = $false
$script:ports = @(8871)
$script:askResponses = @{
    "http://127.0.0.1:8871/health" = @{ ready = $true; busy = $false }
    "http://127.0.0.1:8871/v1/images/generations" = @{ path = "fixture.png"; width = 256; height = 256; steps = 1; seed = 0 }
    "http://127.0.0.1:8083/api/chat" = @{ response = "text fixture" }
}
$request = @{ Message = "Make this profile picture half cyborg"; Path = ""; ImageModel = $true }
$answer = Invoke-DeskAsk $request
if ($answer -notlike "*fixture.png*") { throw "Image Ask did not return its saved path." }
Assert-Equal $script:lastUri "http://127.0.0.1:8871/v1/images/generations"
Assert-Equal ($script:lastBody | ConvertFrom-Json).prompt $request.Message
$script:asyncFixture = $true
$script:imagePostCount = 0
$script:fixtureJobStatus = "done"
$answer = Invoke-DeskAsk $request
if ($answer -notlike "*async-fixture.png*") { throw "Async image receipt was lost." }
Assert-Equal $script:imagePostCount 1
Assert-Equal ($script:lastPostBody | ConvertFrom-Json).async $true
if ($script:fixtureRequestId -notmatch '^[a-f0-9]{32}$') { throw "Missing correlated image request ID." }
$script:fixtureJobStatus = "failed"
Assert-Throws { Invoke-DeskAsk $request } "*fixture generation failure*"
$script:fixtureJobStatus = "invalid"
Assert-Throws { Invoke-DeskAsk $request } "*invalid request state*"
$script:fixtureJobStatus = "done"
$script:fixtureRequestId = "a" * 32
Assert-Throws { Wait-DeskImageResult ("b" * 32) } "*different request ID*"
$script:asyncFixture = $false
$request.ImageModel = $false
Invoke-DeskAsk $request | Out-Null
Assert-Equal $script:lastUri "http://127.0.0.1:8871/v1/images/generations"
$imageFixture = Join-Path $Repo ("logs\desk-image-" + [guid]::NewGuid().ToString("N"))
[void][IO.Directory]::CreateDirectory($imageFixture)
$fixtureFile = Join-Path $imageFixture "input.bin"
try {
    [IO.File]::WriteAllBytes($fixtureFile, [byte[]]@(1, 2, 3, 4))
    $request.Path = $fixtureFile
    Invoke-DeskAsk $request | Out-Null
    Assert-Equal ($script:lastBody | ConvertFrom-Json).image_base64 "AQIDBA=="
} finally { Remove-Item -LiteralPath $imageFixture -Recurse -Force }
$request.Path = "C:\Windows\fixture.png"
Assert-Throws { Invoke-DeskAsk $request } "*outside the kernel file jail*"
$request.Path = ""
$request.ImageModel = $true
$script:ports = @()
Assert-Throws { Invoke-DeskAsk $request } "*Qwen-Image-2.1 is down*"
$script:ports = @(8871, 8888)
Assert-Throws { Invoke-DeskAsk $request } "*Both image and text models*"
$script:ports = @(8871)
$script:askResponses["http://127.0.0.1:8871/health"].busy = $true
Assert-Throws { Invoke-DeskAsk $request } "*already generating*"
$script:askResponses["http://127.0.0.1:8871/health"].busy = $false
$script:askResponses["http://127.0.0.1:8871/health"].ready = $false
Assert-Throws { Invoke-DeskAsk $request } "*not ready*"
function Test-GenerateBusy { return $script:fixtureBusy }
$script:fixtureBusy = $false
$script:ports = @(8888)
$request.ImageModel = $false
Assert-Equal (Invoke-DeskAsk $request) "text fixture"
Assert-Equal $script:lastUri "http://127.0.0.1:8083/api/chat"
Assert-Equal $script:lastTimeoutSec 600
Assert-Equal ($script:lastBody | ConvertFrom-Json).tool_mode "research"
if (($script:lastBody | ConvertFrom-Json).message -like "No tools.*") { throw "Research silently disabled its tools." }
Assert-Equal $script:lastAuthorization $(if ($env:GODBRAIN_API_TOKEN) { "Bearer " + $env:GODBRAIN_API_TOKEN })
$request | Add-Member -NotePropertyName Mode -NotePropertyValue "answer"
Invoke-DeskAsk $request | Out-Null
Assert-Equal ($script:lastBody | ConvertFrom-Json).tool_mode "answer"
$request.Path = "C:\Temp\GitHub"
$request.Message = "No tools. Explain the supplied path."
foreach ($selector in @("answer", "research", "fix")) {
    $request.Mode = $selector
    Invoke-DeskAsk $request | Out-Null
    $payload = $script:lastBody | ConvertFrom-Json
    Assert-Equal $payload.tool_mode "answer"
    Assert-Equal $payload.message ("No tools. Explain the supplied path.`n`nPath: " + $request.Path)
}
$request.Mode = "fix"
$request.Message = "Read this path."
Invoke-DeskAsk $request | Out-Null
Assert-Equal ($script:lastBody | ConvertFrom-Json).tool_mode "fix"
$request.Mode = "invalid"
Assert-Throws { Invoke-DeskAsk $request } "*Select Answer, Research or Fix*"
$request.Mode = "research"
$request.Message = "fixture question"
$request.Path = ""
$script:askResponses["http://127.0.0.1:8083/api/chat"].request_receipt = @{
    tool_mode = "research"; answer_retry = $true
    tool_attempts = @(@{requested_calls=2;requested_tool_names=@("run_host", "search_microsoft_docs");executor_ok=$false})
}
$receiptAnswer = Invoke-DeskAsk $request
if ($receiptAnswer -notlike "*Mode: research; model tool attempts: 2*" -or
    $receiptAnswer -notlike "*run_host*" -or
    $receiptAnswer -notlike "*1 failed attempt(s), evidence incomplete*" -or
    $receiptAnswer -notlike "*answer retry: thinking off (saved preference unchanged)*") {
    throw "Ask lost its actual-call/recovery receipt."
}
$script:askResponses["http://127.0.0.1:8083/api/chat"].request_receipt.tool_attempts[0].context_supplied = $false
if ((Invoke-DeskAsk $request) -notlike "*1 observation(s) omitted from model context*") {
    throw "Ask hid an executed observation that was not supplied to the model."
}
$script:askResponses["http://127.0.0.1:8083/api/chat"].shared_saved = $true
$script:askResponses["http://127.0.0.1:8083/api/chat"].shared_record_id = "mongo-rec-123"
if ((Invoke-DeskAsk $request) -notlike "*memory: Mongo mongo-rec-123*") {
    throw "Ask hid confirmed Mongo discussion receipt."
}
$script:askResponses["http://127.0.0.1:8083/api/chat"].Remove("shared_saved")
$script:askResponses["http://127.0.0.1:8083/api/chat"].Remove("shared_record_id")
if ((Invoke-DeskAsk $request) -notlike "*memory: local-only (last_oracle.json)*") {
    throw "Ask did not distinguish local-only turns from Mongo-saved turns."
}
& {
    $savedTok = $env:GODBRAIN_API_TOKEN
    $script:replySaves = [System.Collections.Generic.List[string]]::new()
    function Save-GodBrainWorkingTurn {
        param($Prompt, $Response, $ThreadId)
        $script:replySaves.Add("$ThreadId|$Prompt|$Response")
        return @{ record = @{ _id = ("saved-" + $script:replySaves.Count) } }
    }
    try {
        $env:GODBRAIN_API_TOKEN = "fixture-reply-token"
        $replyReq = [pscustomobject]@{
            Message = "execute step 1"; Path = ""; ImageModel = $false; ReviewFile = $false; Mode = "fix"
            Reply = $true; PriorPrompt = "check install"; PriorReply = "confirmed cs2.exe"; SavePriorToMongo = $true
        }
        $repOut = Invoke-DeskAsk $replyReq
        Assert-Equal $script:replySaves.Count 2
        if ($repOut -notlike "*memory: Mongo saved-2 (prior saved: saved-1)*") {
            throw "Reply lost Mongo persistence receipts: $repOut"
        }
        $postedMsg = ($script:lastBody | ConvertFrom-Json).message
        if ($postedMsg -notlike "*confirmed cs2.exe*" -or $postedMsg -notlike "*execute step 1*") {
            throw "Reply did not carry prior confirmed context into the follow-up."
        }
    } finally {
        if ([string]::IsNullOrEmpty($savedTok)) { Remove-Item Env:GODBRAIN_API_TOKEN -ErrorAction SilentlyContinue }
        else { $env:GODBRAIN_API_TOKEN = $savedTok }
    }
}
$script:askResponses["http://127.0.0.1:8083/api/chat"].Remove("request_receipt")
Assert-Equal (Test-DeskWriteSlash "/yolo") $false
Assert-Equal (Test-DeskWriteSlash "/yolo status") $false
Assert-Equal (Test-DeskWriteSlash "/yolo ?") $false
Assert-Equal (Test-DeskWriteSlash "/YOLO off") $true
Assert-Equal (Test-DeskWriteSlash "/verify last because") $true
$savedAsk = $request.Message
$savedPath = $request.Path
$savedToken = $env:GODBRAIN_API_TOKEN
try {
    $env:GODBRAIN_API_TOKEN = "fixture-desk-token"
    $request.Message = "/verify last the probe matched"
    Assert-Equal (Invoke-DeskAsk $request) "text fixture"
    Assert-Equal (($script:lastBody | ConvertFrom-Json).message) "/verify last the probe matched"
    Assert-Equal $script:lastAuthorization "Bearer fixture-desk-token"
    $request.Message = "/yolo"
    Invoke-DeskAsk $request | Out-Null
    if (($script:lastBody | ConvertFrom-Json).message -like "No tools.*") { throw "Read /yolo was rewritten." }
    Assert-Equal $script:lastAuthorization ("Bearer " + $env:GODBRAIN_API_TOKEN)
    $request.Path = "C:\Temp\GitHub"
    $request.ReviewFile = $true
    $request.Message = "/verify last the probe matched"
    Invoke-DeskAsk $request | Out-Null
    Assert-Equal (($script:lastBody | ConvertFrom-Json).message) "/verify last the probe matched"
    Assert-Equal $script:lastAuthorization ("Bearer " + $env:GODBRAIN_API_TOKEN)
    $request.Path = "C:\Temp\GitHub\fixture.jpg"
    $request.Message = "/yolo off`r`n"
    Invoke-DeskAsk $request | Out-Null
    Assert-Equal (($script:lastBody | ConvertFrom-Json).message) "/yolo off"
    Assert-Equal $script:lastAuthorization ("Bearer " + $env:GODBRAIN_API_TOKEN)
    $request.ReviewFile = $false
    $request.Path = "C:\Temp\GitHub"
    $request.Message = "what is in here"
    Invoke-DeskAsk $request | Out-Null
    if (($script:lastBody | ConvertFrom-Json).message -notmatch '(?s)^Path: .+what is in here$') {
        throw "Ordinary Ask with a path lost its path prefix."
    }
    Assert-Equal $script:lastAuthorization ("Bearer " + $env:GODBRAIN_API_TOKEN)
    $request.Path = ""
    $script:fixtureBusy = $true
    $request.Message = "/yolo off"
    Assert-Equal (Invoke-DeskAsk $request) "text fixture"
    Assert-Equal (($script:lastBody | ConvertFrom-Json).message) "/yolo off"
    Assert-Equal $script:lastAuthorization ("Bearer " + $env:GODBRAIN_API_TOKEN)
    $request.Message = "what is in here"
    Assert-Throws { Invoke-DeskAsk $request } "*already running*"
    $script:fixtureBusy = $null
    $request.Message = "/yolo off"
    Assert-Equal (Invoke-DeskAsk $request) "text fixture"
    $script:fixtureBusy = $false
    $request.Message = "/yolo 15"
    Invoke-DeskAsk $request | Out-Null
    Assert-Equal (($script:lastBody | ConvertFrom-Json).message) "/yolo 15"
    Assert-Equal $script:lastAuthorization "Bearer fixture-desk-token"
    Remove-Item Env:GODBRAIN_API_TOKEN
    Invoke-DeskAsk $request | Out-Null
    if ($script:lastAuthorization) { throw "Unset token still sent a bearer." }
} finally {
    if ([string]::IsNullOrEmpty($savedToken)) { Remove-Item Env:GODBRAIN_API_TOKEN -ErrorAction SilentlyContinue }
    else { $env:GODBRAIN_API_TOKEN = $savedToken }
    $request.Message = $savedAsk
    $request.Path = $savedPath
}
$askAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot "Ask-GodBrain.ps1"), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }
$askWrite = $askAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Test-GodBrainWriteSlash"
}, $true)
if (-not $askWrite) { throw "Ask-GodBrain is missing Test-GodBrainWriteSlash." }
. ([scriptblock]::Create($askWrite.Extent.Text))
Assert-Equal (Test-GodBrainWriteSlash "/reject last junk") $true
Assert-Equal (Test-GodBrainWriteSlash "/yolo status extra") $false
Assert-Equal (Test-GodBrainWriteSlash "/brief") $false
$reviewFixture = Join-Path $Repo ("logs\desk-review-" + [guid]::NewGuid().ToString("N"))
[void][IO.Directory]::CreateDirectory($reviewFixture)
$large = Join-Path $reviewFixture "source.cpp"
$picture = Join-Path $reviewFixture "image.jpg"
try {
    [IO.File]::WriteAllText($large, ("int x;`n" * 20000))
    if ((Get-Item -LiteralPath $large).Length -le 128KB) { throw "Large-file fixture is under 128 KiB." }
    function Invoke-DeskCodeReview { param($Path, $Task) $script:completeReview = $Path; return "chunked review" }
    $savedMessage = $request.Message
    $request.Path = $large
    $request.Message = "I want this analyzed for bugs"
    $request.ReviewFile = $false
    Assert-Equal (Invoke-DeskAsk $request) "chunked review"
    Assert-Equal $script:completeReview $large
    $request.Message = "fix the crash in this file"
    Assert-Equal (Invoke-DeskAsk $request) "text fixture"
    Assert-Equal $script:lastUri "http://127.0.0.1:8083/api/chat"
    $request.Path = ""
    $request.Message = $savedMessage
    $request.ReviewFile = $false
    $pixels = [byte[]]::new(140KB)
    $pixels[0] = 0xFF; $pixels[1] = 0xD8; $pixels[2] = 0xFF; $pixels[3] = 0xD9
    [IO.File]::WriteAllBytes($picture, $pixels)
    $request.Path = $picture
    $request.Message = "OCR"
    $script:completeReview = ""
    $script:ports = @()
    Assert-Throws { Invoke-DeskAsk $request } "*vision tower is down*"
    Assert-Equal $script:completeReview ""
    $script:ports = @(8888)
    $script:askResponses["http://127.0.0.1:8888/health"] = @{ vision = $false; busy = $false }
    Assert-Throws { Invoke-DeskAsk $request } "*text-only*"
    $script:askResponses["http://127.0.0.1:8888/health"] = @{ vision = $true; busy = $false }
    $script:askResponses["http://127.0.0.1:8888/v1/models"] = @{ data = @(@{ id = "qwen-vision-fixture" }) }
    $script:askResponses["http://127.0.0.1:8888/v1/chat/completions"] = @{
        choices = @(@{ finish_reason = "stop"; message = @{ content = "tank fixture" } })
    }
    $request.Mode = "answer"
    Assert-Equal (Invoke-DeskAsk $request) "tank fixture"
    Assert-Equal $script:completeReview ""
    if ($script:lastBody -notmatch '"messages":\[') { throw "Vision Ask unwrapped the messages array." }
    $posted = $script:lastBody | ConvertFrom-Json
    Assert-Equal $posted.model "qwen-vision-fixture"
    Assert-Equal $posted.max_tokens 2048
    Assert-Equal $posted.temperature 0
    Assert-Equal $posted.tool_choice "none"
    Assert-Equal ([bool]$posted.chat_template_kwargs.enable_thinking) $false
    Assert-Equal $posted.messages[0].content[0].text "OCR"
    if ($posted.messages[0].content[1].image_url.url -notlike "data:image/jpeg;base64,*") {
        throw "Vision Ask did not send the picture."
    }
    & {
        function Get-GodBrainSharedContext { param($Query, $ThreadId); return @{ context = "SHARED_VISION_FIXTURE" } }
        function Save-GodBrainWorkingTurn {
            param($Prompt, $Response, $ThreadId, $Sources)
            Assert-Equal $Prompt "OCR"
            Assert-Equal $Response "tank fixture"
            Assert-Equal $ThreadId "desk"
            if ($Sources[0] -notlike "*vision_payload_sha256=*") { throw "Vision handoff lost source binding." }
            $script:visionSaved = $true
        }
        $request.Mode = "research"; $script:visionSaved = $false
        Assert-Equal (Invoke-DeskAsk $request) "tank fixture"
        $posted = $script:lastBody | ConvertFrom-Json
        if ($posted.messages[0].content[0].text -notlike "*SHARED_VISION_FIXTURE*Operator request:*OCR" -or
            -not $script:visionSaved) { throw "Research vision lost shared memory or its handoff." }
        $script:askResponses["http://127.0.0.1:8888/v1/chat/completions"].choices[0].finish_reason = "length"
        $script:visionSaved = $false
        Assert-Throws { Invoke-DeskAsk $request } "*one complete answer*"
        if ($script:visionSaved) { throw "Truncated vision answer was shared." }
        $script:askResponses["http://127.0.0.1:8888/v1/chat/completions"].choices[0].finish_reason = "stop"
        $script:askResponses["http://127.0.0.1:8888/v1/chat/completions"].choices[0].message = @{
            reasoning_content = "PRIVATE_REASONING"
        }
        Assert-Throws { Invoke-DeskAsk $request } "*no plain-text answer*"
        if ($script:visionSaved) { throw "Private vision reasoning was shared." }
    }
    $request.Path = ""
    $request.Message = $savedMessage
    $script:askResponses.Remove("http://127.0.0.1:8888/health")
    $script:askResponses.Remove("http://127.0.0.1:8888/v1/models")
    $script:askResponses.Remove("http://127.0.0.1:8888/v1/chat/completions")
} finally { Remove-Item -LiteralPath $reviewFixture -Recurse -Force }
$script:fixtureBusy = $true
Assert-Throws { Invoke-DeskAsk $request } "*already running*"
$script:fixtureBusy = $null
Assert-Throws { Invoke-DeskAsk $request } "*Kernel status is down*"

$update = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Update-Status"
}, $true)
if (-not $update) { throw "Missing asynchronous status updater." }
. ([scriptblock]::Create($update.Extent.Text.Replace('$PSCommandPath', '$script:fixtureCommand')))
function Update-MicMark {}
$script:statusRows = [ordered]@{}
foreach ($key in @("Model", "Tok", "Kernel", "Rag", "Mongo", "Gym", "Cs2", "Mouth", "Gpu", "Rust", "Ssh", "Tail", "Serve", "Watch", "Web", "Whisper")) {
    $script:statusRows[$key] = [pscustomobject]@{ Text = "waiting" }
}
$rowModel = $script:statusRows.Model
$script:statusTip = [pscustomobject]@{ LastText = "" }
$script:statusTip | Add-Member -MemberType ScriptMethod -Name SetToolTip -Value {
    param($Control, $Text)
    $this.LastText = $Text
}
$state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
$state.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new("Get-FixtureSnapshot", @'
param([switch]$StatusSnapshot, [object]$TokenSample)
Start-Sleep -Milliseconds 1500
$rows = @{}
foreach ($key in "Model", "Tok", "Kernel", "Rag", "Mongo", "Gym", "Cs2", "Mouth", "Gpu", "Rust", "Ssh", "Tail", "Serve", "Watch", "Web", "Whisper") {
    $rows[$key] = "fixture $key"
}
[pscustomobject]@{ Rows = [pscustomobject]$rows; TokenSample = @{ Total = (1 + $TokenSample.Total) } }
'@))
$state.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new(
    "Get-FailingSnapshot", 'param([switch]$StatusSnapshot, [object]$TokenSample) throw "fixture refresh failure"'))
$script:statusWorker = [PowerShell]::Create($state)
$script:statusJob = $null
$script:statusNextRefresh = [datetime]::MinValue
$script:statusRefreshRequested = $false
$script:tokSample = @{ Total = 0 }
$script:fixtureCommand = "Get-FixtureSnapshot"
try {
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    Update-Status
    $elapsed.Stop()
    if ($elapsed.ElapsedMilliseconds -gt 250) { throw "Starting a status probe blocked the UI." }
    $firstJob = $script:statusJob
    $elapsed.Restart()
    foreach ($i in 1..20) { Update-Status -Poll }
    $elapsed.Stop()
    if ($elapsed.ElapsedMilliseconds -gt 250) { throw "Polling an unfinished status probe blocked the UI." }
    Assert-Equal $script:statusJob $firstJob
    Update-Status
    Assert-Equal $script:statusJob $firstJob
    Assert-Equal $rowModel.Text "waiting"
    if (-not $firstJob.AsyncWaitHandle.WaitOne(5000)) { throw "Fixture status probe timed out." }
    Update-Status -Poll
    Assert-Equal $rowModel.Text "fixture Model"
    Assert-Equal $script:tokSample.Total 1
    if ($script:statusJob -eq $firstJob -or -not $script:statusJob) {
        throw "A refresh requested during an active probe was not queued correctly."
    }
    if (-not $script:statusJob.AsyncWaitHandle.WaitOne(5000)) { throw "Queued status probe timed out." }
    Update-Status -Poll
    Assert-Equal $script:tokSample.Total 2
    Assert-Equal $script:statusJob $null
    foreach ($entry in $script:statusRows.GetEnumerator()) {
        Assert-Equal $entry.Value.Text ("fixture " + $entry.Key)
    }
    $script:fixtureCommand = "Get-FailingSnapshot"
    Update-Status
    if (-not $script:statusJob.AsyncWaitHandle.WaitOne(5000)) { throw "Failure fixture timed out." }
    Update-Status -Poll
    Assert-Equal $rowModel.Text "Status refresh failed"
    if ($script:statusTip.LastText -notlike "*fixture refresh failure*") {
        throw "The status probe failure was not surfaced."
    }
} finally {
    $script:statusWorker.Stop()
    $script:statusWorker.Dispose()
}

Write-Output "Desk model routing, GPU-slot, and non-blocking status checks passed."

& {
    foreach ($name in @("Get-RustDeskLine", "Invoke-HostServiceCore", "Set-HostService")) {
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $script:appActions = @()
    $script:appRunning = $false
    function Get-ServiceWord { return "missing" }
    function Get-Service { param($Name, $ErrorAction); return $null }
    function Get-GodBrainRustDeskExe { return "C:\Program Files\RustDesk\rustdesk.exe" }
    function Get-GodBrainRustDeskProcesses { if ($script:appRunning) { return @{ ProcessId = 7 } }; return @() }
    function Start-GodBrainRustDeskApp { throw "Desk Start must not launch only the GUI." }
    function Test-Path { param($LiteralPath); return $true }
    function Start-Process {
        param($FilePath, $ArgumentList, $WindowStyle, [switch]$Wait, [switch]$PassThru)
        Assert-Equal $FilePath "C:\Tools\TeamM2\wsudo.exe"
        Assert-Equal $ArgumentList[0] "-A"
        Assert-Equal $ArgumentList[2] "C:\pwsh\pwsh.exe"
        Assert-Equal $ArgumentList[6] "-File"
        Assert-Equal $ArgumentList[7] ('"' + (Join-Path $Repo "scripts\Start-RustDesk.ps1") + '"')
        $script:appActions += "backend-start"
        return @{ ExitCode = 0 }
    }
    function Stop-GodBrainRustDeskApp { $script:appActions += "stop" }
    function Set-DeskPause { param($Name); $script:appActions += "hold:$Name" }
    function Set-Content { param($LiteralPath, $Value); $script:appActions += "resume:$Value" }
    function Update-Status {}
    $Repo = Split-Path $PSScriptRoot -Parent
    Assert-Equal (Get-RustDeskLine) "service missing"
    $script:appRunning = $true
    Assert-Equal (Get-RustDeskLine) "GUI only (no service)"
    Set-HostService "RustDesk" "stop"
    Set-HostService "RustDesk" "start"
    Assert-Equal ($script:appActions -join ",") "hold:rustdesk,stop,backend-start,resume:off"
}

& {
    function Update-Status { $script:operationFixtureRefreshes++ }
    function Show-OperationFixtureError([string]$Message, [string]$Caption) {
        $script:operationFixtureNotifications++
        Assert-Equal $script:operationFixtureNotifications 1
        Assert-Equal $Caption $script:operationFixtureName
        if ($Message -notlike '*fixture operation failed*') { throw "Underlying operation error was lost: $Message" }
        if ($Caption -eq 'AirPlay') {
            Assert-Equal $script:airPlayJob $null
            foreach ($button in $script:airPlayButtons.Values) { Assert-Equal $button.Enabled $false }
            Update-AirPlayOperation
        } else {
            Assert-Equal $script:clipShareJob $null
            foreach ($button in $script:clipShareButtons) { Assert-Equal $button.Enabled $false }
            Update-ClipShareOperation
        }
    }
    foreach ($name in @('AirPlay', 'ClipShare')) {
        $updateName = "Update-${name}Operation"
        $definition = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $updateName
        }, $true)
        $notification = "[System.Windows.Forms.MessageBox]::Show(`$_.Exception.GetBaseException().Message, '$name')"
        if (-not $definition -or -not $definition.Extent.Text.Contains($notification)) {
            throw "Missing operation failure notification: $name"
        }
        $replacement = "Show-OperationFixtureError (`$_.Exception.GetBaseException().Message) '$name'"
        . ([scriptblock]::Create($definition.Extent.Text.Replace($notification, $replacement)))
        $script:operationFixtureName = $name
        $script:operationFixtureCalls = 0
        $script:operationFixtureNotifications = 0
        $script:operationFixtureRefreshes = 0
        $script:operationFixtureJob = [pscustomobject]@{ IsCompleted = $false }
        $worker = [pscustomobject]@{ HadErrors = $false }
        $worker | Add-Member ScriptMethod EndInvoke {
            param($Job)
            if (-not [object]::ReferenceEquals($Job, $script:operationFixtureJob)) { throw 'Wrong completion receipt.' }
            $script:operationFixtureCalls++
            throw 'fixture operation failed'
        }
        $buttons = @([pscustomobject]@{ Enabled = $false }, [pscustomobject]@{ Enabled = $false })
        if ($name -eq 'AirPlay') {
            $script:airPlayWorker = $worker
            $script:airPlayJob = $script:operationFixtureJob
            $script:airPlayButtons = [ordered]@{ Start = $buttons[0]; Stop = $buttons[1] }
            $rowAirPlay = [pscustomobject]@{ Text = '' }
        } else {
            $script:clipShareWorker = $worker
            $script:clipShareJob = $script:operationFixtureJob
            $script:clipShareButtons = $buttons
            $script:clipShareMessage = [pscustomobject]@{ Text = '' }
        }
        & $updateName
        Assert-Equal $script:operationFixtureCalls 0
        $script:operationFixtureJob.IsCompleted = $true
        & $updateName
        foreach ($tick in 1..20) { & $updateName }
        Assert-Equal $script:operationFixtureCalls 1
        Assert-Equal $script:operationFixtureNotifications 1
        Assert-Equal $script:operationFixtureRefreshes 1
        foreach ($button in $buttons) { Assert-Equal $button.Enabled $true }
        $worker | Add-Member ScriptMethod EndInvoke {
            param($Job)
            $script:operationFixtureCalls++
            return 'fixture retry ready'
        } -Force
        if ($name -eq 'AirPlay') { $script:airPlayJob = $script:operationFixtureJob }
        else { $script:clipShareJob = $script:operationFixtureJob }
        foreach ($button in $buttons) { $button.Enabled = $false }
        & $updateName
        Assert-Equal $script:operationFixtureCalls 2
        Assert-Equal $script:operationFixtureNotifications 1
        Assert-Equal $script:operationFixtureRefreshes 2
        foreach ($button in $buttons) { Assert-Equal $button.Enabled $true }
    }
    Write-Host 'PASS: AirPlay/ClipShare completion consumed before reentrant error notification, one error per receipt and retry recovery.'
}

& {
    Add-Type -AssemblyName System.Windows.Forms
    foreach ($fn in @('ConvertTo-LyricSlug', 'Get-LyricsSelectedTrack', 'Get-LyricsStatePath', 'Get-LyricsTrackCliName', 'Get-LyricsCommonArgs', 'Show-LyricsPreview', 'Select-LyricsTrackByIndex', 'Refresh-LyricsLibrary')) {
        $definition = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $fn
        }, $true)
        if (-not $definition) { throw "Missing lyrics function: $fn" }
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $lyricsFixture = Join-Path ([IO.Path]::GetTempPath()) ("desk-lyrics-test-" + [guid]::NewGuid().ToString("N"))
    $trackDir = Join-Path $lyricsFixture "Gravel_N_Bones\At_The_Crossroads\04_The_Devil_in_Disguise"
    [void][IO.Directory]::CreateDirectory($trackDir)
    $statePath = Join-Path $trackDir "state.json"
    [IO.File]::WriteAllText($statePath, (@{
        name = "The Devil in Disguise"
        artist = "Gravel N Bones"
        album = "At The Crossroads"
        language = "en"
        song_seconds = 245
        preroll_seconds = 1
        segments = @(
            @{ t0 = 1.0; t1 = 3.0; text = "Line one"; locked = $true },
            @{ t0 = 3.5; t1 = 5.0; text = "Line two"; locked = $false }
        )
    } | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText((Join-Path $trackDir "lyrics.elrc"), "[00:01.00] <00:01.00>Line one`n[00:03.50] <00:03.50>Line two`n")
    try {
        $script:pages = @{ Lyrics = [pscustomobject]@{ Visible = $false }; Status = [pscustomobject]@{ Visible = $true } }
        $script:railMarks = @()
        $script:CaptureView = $null
        $script:LyricsRoot = $lyricsFixture
        $script:LyricsTracks = @()
        $script:LyricsPreviewFmt = "elrc"
        $Lyrics = "Invoke-LyricsLoop.ps1"
        $script:lyrArtist = [Windows.Forms.TextBox]::new()
        $script:lyrAlbum = [Windows.Forms.TextBox]::new()
        $script:lyrTrack = [Windows.Forms.TextBox]::new()
        $script:lyrSong = [Windows.Forms.TextBox]::new()
        $script:lyrPre = [Windows.Forms.TextBox]::new()
        $script:lyrLang = [Windows.Forms.TextBox]::new()
        $script:lyrWordTs = [Windows.Forms.CheckBox]::new(); $script:lyrWordTs.Checked = $true
        $script:lyrSkipDemucs = [Windows.Forms.CheckBox]::new(); $script:lyrSkipDemucs.Checked = $false
        $script:lyrBadge = [Windows.Forms.Label]::new()
        $script:lyrPreview = [Windows.Forms.TextBox]::new(); $script:lyrPreview.Multiline = $true
        $script:lyrList = [Windows.Forms.ListBox]::new()
        $script:lyrList.Add_SelectedIndexChanged({ Select-LyricsTrackByIndex $script:lyrList.SelectedIndex })
        Show-Page 'Lyrics'
        Assert-Equal $script:lyrList.SelectedIndex 0
        Assert-Equal $script:lyrArtist.Text "Gravel N Bones"
        Assert-Equal $script:lyrAlbum.Text "At The Crossroads"
        Assert-Equal $script:lyrTrack.Text "The Devil in Disguise"
        Assert-Equal $script:lyrSong.Text "4:05"
        Assert-Equal $script:lyrBadge.Text "1/2 locked"
        Assert-Equal (Get-LyricsStatePath) $statePath
        Assert-Equal (Get-LyricsTrackCliName) "04_The_Devil_in_Disguise"
        if ($script:lyrPreview.Text -notlike "*Line one`r`n*Line two*") {
            throw "Unexpected lyrics preview content: $($script:lyrPreview.Text)"
        }
        $commonArgs = @(Get-LyricsCommonArgs)
        $nameArgIdx = [Array]::IndexOf($commonArgs, "-Name")
        Assert-Equal $commonArgs[$nameArgIdx + 1] "04_The_Devil_in_Disguise"
        Write-Host 'PASS: Show-Page Lyrics does not collide with $name dynamic scope and resolves numbered track directories.'
    } finally {
        Remove-Item -LiteralPath $lyricsFixture -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($UiSmoke) {
    if ([Threading.Thread]::CurrentThread.ApartmentState -ne "STA") { throw "UI smoke requires pwsh -Sta." }
    $script:DeskUiSmoke = $true
    $script:uiScriptsRoot = $PSScriptRoot
    $source = [System.Collections.Generic.List[string]]::new()
    foreach ($statement in $ast.EndBlock.Statements) {
        if ($statement.Extent.Text -eq '$f.Show()') { break }
        if ($statement.Extent.Text -in @(
            'Update-Status', '$timer.Start()',
            'if (-not $CaptureView) { Update-Status }',
            'if (-not $CaptureView) { $timer.Start() }'
        )) { continue }
        $source.Add($statement.Extent.Text)
    }
    $ControlPanelHost = $true; $Status = $false; $StatusSnapshot = $false; $AskRequest = $null; $MonitorRequest = $null; $DisplayRequest = $null; $AirPlayRequest = $null
    $panelPath = "'" + (Join-Path $PSScriptRoot "Show-DeskMenu.ps1").Replace("'", "''") + "'"
    $uiCatalogFixture = Join-Path ([IO.Path]::GetTempPath()) ("desk-ui-models-" + [guid]::NewGuid().ToString("N"))
    $prevDeskModelsPath = $env:GODBRAIN_DESK_MODELS_PATH
    [void][IO.Directory]::CreateDirectory((Join-Path $uiCatalogFixture "uncensored"))
    [void][IO.Directory]::CreateDirectory((Join-Path $uiCatalogFixture "qwen4"))
    [IO.File]::WriteAllText((Join-Path $uiCatalogFixture "uncensored\config.json"), '{}')
    [IO.File]::WriteAllText((Join-Path $uiCatalogFixture "qwen4\config.json"), '{}')
    $uiCatalogPath = Join-Path $uiCatalogFixture "desk-models.json"
    [IO.File]::WriteAllText($uiCatalogPath, (@{
        version = 1
        models = @(
            @{ id = "uncensored"; label = "Qwen3.8-27B-Uncensored"; kind = "exl3"; model_dir = (Join-Path $uiCatalogFixture "uncensored"); model_id = "qwen3.8-27b-uncensored-exl3-3.07bpw"; launcher = "scripts\Start-DeskExl3Model.ps1"; supports_mtp = $true; supports_vision = $false; supports_large_preset = $true; defaults = @{ Context = 65536; CacheQuant = "8,4"; Mtp = $false; Budget = 14.5; CpuCache = 4 } },
            @{ id = "qwen4"; label = "Qwen4-35B-A3B (2.82bpw)"; kind = "exl3"; model_dir = (Join-Path $uiCatalogFixture "qwen4"); model_id = "qwen4-35b-a3b-exl3-2.82bpw"; launcher = "scripts\Start-DeskExl3Model.ps1"; supports_mtp = $true; supports_vision = $false; supports_large_preset = $true; defaults = @{ Context = 65536; CacheQuant = "4"; Mtp = $false; Budget = 14.5; CpuCache = 4 } }
        )
    } | ConvertTo-Json -Depth 6))
    $env:GODBRAIN_DESK_MODELS_PATH = $uiCatalogPath
    try {
        . ([scriptblock]::Create(($source -join "`n").Replace('$PSScriptRoot', '$script:uiScriptsRoot').Replace('$PSCommandPath', $panelPath)))
        Assert-Equal $f.Text 'Command Center'
        Assert-Equal $script:ni.Text 'GodBrain Command Center'
        if ($afkGym.Parent -ne $pageStatus -or $afkGym.Bounds.Bottom -gt $pageStatus.ClientSize.Height) {
            throw "AFK option is outside the Status page."
        }
        if ([System.Windows.Forms.TextRenderer]::MeasureText($afkGym.Text, $afkGym.Font).Width + 24 -gt $afkGym.Width) {
            throw "AFK option label is clipped."
        }
        Assert-Equal ($script:airPlayButtons.Keys -join ',') 'Start,Stop,Open'
        foreach ($button in $script:airPlayButtons.Values) {
            if ($button.Parent -ne $pageStatus -or $button.Bottom -ge $afkGym.Top -or $button.Right -gt $pageStatus.Width) {
                throw 'AirPlay controls escaped or overlapped the Status page.'
            }
        }
        if ($rowAirPlay.Right -ge $script:airPlayButtons.Open.Left) { throw 'AirPlay status overlaps Open.' }
        $statusFormSize = $f.ClientSize
        $statusLabelBounds = @{}
        foreach ($entry in $script:statusRows.GetEnumerator()) { $statusLabelBounds[$entry.Key] = $entry.Value.Bounds }
        $statusButtons = @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Button] })
        $legacyLabel = @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Label] -and $_.Text -eq 'Llama :8000' })
        Assert-Equal $legacyLabel.Count 1
        $speechLabel = @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Label] -and $_.Text -eq 'Speech/OCR' })
        Assert-Equal $speechLabel.Count 1
        if ([Windows.Forms.TextRenderer]::MeasureText($speechLabel[0].Text, $speechLabel[0].Font).Width -gt $speechLabel[0].Width) {
            throw 'Shared Speech/OCR label is clipped.'
        }
        $voiceBridgeLabel = @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Label] -and $_.Text -eq 'Voice Bridge' })
        Assert-Equal $voiceBridgeLabel.Count 1
        if ([Windows.Forms.TextRenderer]::MeasureText($voiceBridgeLabel[0].Text, $voiceBridgeLabel[0].Font).Width -gt $voiceBridgeLabel[0].Width) {
            throw 'Voice Bridge label is clipped.'
        }
        $voiceBridgeButtons = @($statusButtons | Where-Object { $_.Top -eq ($rowVoiceBridge.Top - 2) } | Sort-Object Left)
        Assert-Equal (($voiceBridgeButtons | ForEach-Object { $_.Text }) -join ',') 'Start,Stop'
        $voiceServiceButtons = @($pageVoice.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -in @('Speech Start', 'Speech Stop', 'Bridge Start', 'Bridge Stop') })
        Assert-Equal $voiceServiceButtons.Count 0
        foreach ($control in $pageVoice.Controls) {
            if ($control.Bounds.Bottom -gt $pageVoice.ClientSize.Height -or $control.Bounds.Right -gt $pageVoice.ClientSize.Width) {
                throw "Voice page control is outside the page: $($control.GetType().Name)"
            }
            if ($control -is [Windows.Forms.Button] -and
                    [Windows.Forms.TextRenderer]::MeasureText($control.Text, $control.Font).Width + 12 -gt $control.Width) {
                throw "Voice page button text is clipped: $($control.Text)"
            }
        }
        Assert-Equal $script:voiceDeviceBox.Left 152
        Assert-Equal $script:voiceCmdInput.Left 152
        Assert-Equal $script:voiceHotkeyBox.Left 152
        Assert-Equal $script:voiceHotkeyBox.Items.Contains('Win+V') $true
        Assert-Equal $script:voiceLogBox.Top 294
        foreach ($control in $pageMedia.Controls) {
            if ($control.Bounds.Bottom -gt $pageMedia.ClientSize.Height -or $control.Bounds.Right -gt $pageMedia.ClientSize.Width) {
                throw "Media page control is outside the page: $($control.GetType().Name)"
            }
            if ($control -is [Windows.Forms.Button] -and
                    [Windows.Forms.TextRenderer]::MeasureText($control.Text, $control.Font).Width + 12 -gt $control.Width) {
                throw "Media page button text is clipped: $($control.Text)"
            }
        }
        Assert-Equal $script:mediaUrlBox.Left 152
        Assert-Equal $script:mediaLogBox.Top 294
        if ([Windows.Forms.TextRenderer]::MeasureText($legacyLabel[0].Text, $legacyLabel[0].Font).Width -gt $legacyLabel[0].Width) {
            throw 'Legacy llama label is clipped.'
        }
        $legacyButtons = @($statusButtons | Where-Object { $_.Top -eq ($rowMouth.Top - 2) } | Sort-Object Left)
        Assert-Equal (($legacyButtons | ForEach-Object { $_.Text }) -join ',') 'Info,Hold'
        $modelStatusButtons = @($statusButtons | Where-Object { $_.Top -eq ($rowModel.Top - 2) } | Sort-Object Left)
        Assert-Equal (($modelStatusButtons | ForEach-Object { $_.Text }) -join ',') 'Start,Stop'
        $statusButtonBounds = @($statusButtons | ForEach-Object { $_.Bounds })
        $statusAfkBounds = $afkGym.Bounds
        $statusShareBounds = $script:clipShareStatus.Bounds
        $rowClipShare.Text = 'ready :3923; ingress: Local TLS ready; last verified at 2026-01-02 03:04 UTC (setup changed)'
        $rowCsda.Text = 'backend: down :8091; shared ingress: failed interface; public: not probed'
        Assert-Equal $script:statusRows.Csda $rowCsda
        if ($rowCsda.Bottom -ge $afkGym.Top) { throw 'CSDA status overlaps the AFK option.' }
        if ($f.ClientSize.Height -gt 672) { throw "Window client height $($f.ClientSize.Height) exceeds 768p-safe limit 672." }
        if ($afkGym.Bottom -gt $pageStatus.Height) { throw 'AFK checkbox extends below the status page.' }
        & {
            function Get-DeskSnapshot {
                $mockRows = [ordered]@{}
                foreach ($k in $script:statusRows.Keys) { $mockRows[$k] = "fixture-$k" }
                $mockRows.Csda = 'backend: ready :8091; shared ingress: 192.168.1.5; public: not probed'
                return [pscustomobject]@{ Rows = [pscustomobject]$mockRows }
            }
            Set-DeskCaptureContent 'Status'
            Assert-Equal $rowCsda.Text 'Private details omitted'
        }
        $rowCsda.Text = 'backend: down :8091; shared ingress: failed interface; public: not probed'
        $rowAirPlay.Text = 'playing :5000 (ShairportQt)'
        $rowModel.Text = 'Qwen3.8-Flash-Next-EXL3-3.05bpw  :8888'
        $rowServe.Text = 'HTTPS :443 -> :8085 (background)'
        $f.Show()
        Show-Page "Status"
        [Windows.Forms.Application]::DoEvents()
        foreach ($size in @([Drawing.Size]::new(1200, 900), [Drawing.Size]::new(900, 760), $statusFormSize)) {
            $f.ClientSize = $size
            $f.PerformLayout()
            $pageStatus.PerformLayout()
            [Windows.Forms.Application]::DoEvents()
            $dx = $size.Width - $statusFormSize.Width
            foreach ($entry in $script:statusRows.GetEnumerator()) {
                $baseline = $statusLabelBounds[$entry.Key]
                Assert-Equal $entry.Value.Left $baseline.Left
                Assert-Equal $entry.Value.Top $baseline.Top
                Assert-Equal $entry.Value.Width ($baseline.Width + $dx)
                Assert-Equal $entry.Value.Height $baseline.Height
                foreach ($button in $statusButtons) {
                    if ($entry.Value.Bounds.IntersectsWith($button.Bounds)) { throw "Resized status overlaps an action: $($entry.Key)" }
                }
            }
            for ($i = 0; $i -lt $statusButtons.Count; $i++) {
                $button = $statusButtons[$i]
                Assert-Equal $button.Left ($statusButtonBounds[$i].Left + $dx)
                Assert-Equal $button.Size $statusButtonBounds[$i].Size
                if ($button.Right -gt $pageStatus.ClientSize.Width - 16) { throw "Status action escaped the page: $($button.Text)" }
                if ([Windows.Forms.TextRenderer]::MeasureText($button.Text, $button.Font).Width + 12 -gt $button.Width) {
                    throw "Status button caption is clipped: $($button.Text)"
                }
            }
            Assert-Equal $afkGym.Width ($statusAfkBounds.Width + $dx)
            Assert-Equal $script:clipShareStatus.Width ($statusShareBounds.Width + $dx)
        }
        $f.WindowState = "Maximized"
        [Windows.Forms.Application]::DoEvents()
        foreach ($entry in $script:statusRows.GetEnumerator()) {
            if ($entry.Value.Width -le $statusLabelBounds[$entry.Key].Width) { throw "Maximizing did not expand Status: $($entry.Key)" }
            if ([Windows.Forms.TextRenderer]::MeasureText($entry.Value.Text, $entry.Value.Font,
                    [Drawing.Size]::new([int]::MaxValue, [int]::MaxValue), [Windows.Forms.TextFormatFlags]::SingleLine).Width -gt $entry.Value.Width) {
                throw "Maximized status is clipped: $($entry.Key)"
            }
        }
        foreach ($button in $statusButtons) {
            if ($button.Right -gt $pageStatus.ClientSize.Width - 16) { throw "Maximized action escaped Status." }
            foreach ($label in $script:statusRows.Values) {
                if ($label.Bounds.IntersectsWith($button.Bounds)) { throw "Maximized status overlaps an action." }
            }
        }
        if ($StatusScreenshot) {
            $bitmap = [Drawing.Bitmap]::new($f.Width, $f.Height)
            try { $f.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $f.Width, $f.Height)); $bitmap.Save($StatusScreenshot, [Drawing.Imaging.ImageFormat]::Png) }
            finally { $bitmap.Dispose() }
        }
        $f.WindowState = "Normal"
        [Windows.Forms.Application]::DoEvents()
        Assert-Equal $f.ClientSize $statusFormSize
        foreach ($entry in $script:statusRows.GetEnumerator()) { Assert-Equal $entry.Value.Bounds $statusLabelBounds[$entry.Key] }
        $f.Hide()
        if ($AirPlayLive) {
            $running = @(CimCmdlets\Get-CimInstance Win32_Process -Filter "Name='ShairportQt.exe'")
            if ($running.Count) { throw 'Live AirPlay UI check requires the receiver stopped.' }
            function Confirm-Stop { return $true }
            $f.Show()
            Show-Page 'Status'
            [Windows.Forms.Application]::DoEvents()
            $startedPid = $null
            foreach ($action in 'Start', 'Open', 'Stop') {
                $script:airPlayButtons[$action].PerformClick()
                if (-not $script:airPlayJob) { throw "AirPlay $action button did not dispatch." }
                foreach ($button in $script:airPlayButtons.Values) { Assert-Equal $button.Enabled $false }
                $deadline = [datetime]::UtcNow.AddSeconds(20)
                while (-not $script:airPlayJob.IsCompleted) {
                    [Windows.Forms.Application]::DoEvents()
                    if ([datetime]::UtcNow -gt $deadline) { throw "AirPlay $action UI operation timed out." }
                    Start-Sleep -Milliseconds 10
                }
                if ($script:airPlayWorker.HadErrors) { throw ($script:airPlayWorker.Streams.Error -join "`n") }
                Update-AirPlayOperation
                foreach ($button in $script:airPlayButtons.Values) { Assert-Equal $button.Enabled $true }
                $running = @(CimCmdlets\Get-CimInstance Win32_Process -Filter "Name='ShairportQt.exe'")
                if ($action -eq 'Stop') { Assert-Equal $running.Count 0 }
                else {
                    Assert-Equal $running.Count 1
                    if ($startedPid) { Assert-Equal $running[0].ProcessId $startedPid }
                    else { $startedPid = $running[0].ProcessId }
                }
            }
            Write-Host 'PASS: Real AirPlay Start/Open/Stop Desk button path and non-blocking worker'
            $f.Hide()
        }
        $bitmap = New-Object System.Drawing.Bitmap($f.Width, $f.Height)
        try { $f.DrawToBitmap($bitmap, $f.ClientRectangle) } finally { $bitmap.Dispose() }
        Show-Page "Model"
        if (-not ($script:modelButtons.Count -ge 1)) { throw "Expected at least one dynamic catalog model button." }
        if (-not ($script:modelCatalogGrid.Bottom -le $script:modelContext.Top)) { throw "Model catalog grid collided with context box." }
        foreach ($entry in $script:modelButtons.GetEnumerator()) {
            $button = $entry.Value
            Assert-Equal $button.Width 272
            Assert-Equal $button.Height 34
            if ($button.Right -gt $script:modelCatalogGrid.Width) { throw "Model picker escaped its grid." }
            if ([Windows.Forms.TextRenderer]::MeasureText($button.Text, $button.Font).Width + 12 -gt $button.Width) { throw "Model name is clipped: $($button.Text)" }
            foreach ($other in $script:modelButtons.Values) {
                if ($other -ne $button -and $button.Bounds.IntersectsWith($other.Bounds)) { throw "Model buttons overlap." }
            }
        }
        Assert-Equal $script:modelButtons["uncensored"].Text "Qwen3.8-27B-Uncensored"
        $switchNowBtn = @($pageModel.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq "Switch Now" })
        Assert-Equal $switchNowBtn.Count 1
        if ($switchNowBtn[0].Right -gt $pageModel.ClientSize.Width -or $switchNowBtn[0].Bottom -gt $script:modelCatalogGrid.Top) {
            throw "Switch Now button collided with Model catalog grid or escaped page."
        }
        foreach ($control in @($script:modelContext, $script:modelCache, $script:modelMtp, $script:modelBudget, $script:modelCpuCache, $script:modelSettingsHint, $script:modelLive,
                $script:modelReasoning, $script:modelReasoningStatus)) {
            if ($control.Parent -ne $pageModel -or $control.Bounds.Bottom -gt $pageModel.ClientSize.Height) {
                throw "Model settings are outside the Model page."
            }
        }
        Set-ModelPick "image"
        Assert-Equal $script:modelContext.Enabled $false
        Assert-Equal $script:modelMtp.Enabled $false
        Set-ModelPick "vl"
        Assert-Equal $script:modelContext.Enabled $true
        Assert-Equal $script:modelMtp.Enabled $false
        Set-ModelPick "27b"
        Assert-Equal $script:modelMtp.Enabled $true
        Set-ModelPick "qfn"
        Assert-Equal $script:modelVision.Enabled $false
        Assert-Equal $script:modelCache.SelectedItem "fp16"
        Assert-Equal $script:modelCpuCache.Text "432"
        Assert-Equal $script:modelCpuLabel.Text "CPU experts (400/416/432/448/464)"
        Assert-Equal $script:modelMtp.Enabled $true
        Assert-Equal $script:modelMtp.SelectedItem "Off"
        Assert-Equal $script:modelMtp.Items.Contains("3") $true
        Assert-Equal $script:modelMtpNote.Text "MTP supported"
        $f.Show()
        [Windows.Forms.Application]::DoEvents()
        $quality = @($pageModel.Controls | Where-Object Text -eq "Quality preset")
        Assert-Equal $quality.Count 1
        $script:modelContext.Text = "32768"; $script:modelCache.SelectedItem = "4"; $script:modelCpuCache.Text = "448"; $script:modelMtp.SelectedItem = "3"
        $quality[0].PerformClick()
        Assert-Equal $script:modelContext.Text "16384"
        Assert-Equal $script:modelCache.SelectedItem "fp16"
        Assert-Equal $script:modelCpuCache.Text "432"
        Assert-Equal $script:modelMtp.SelectedItem "Off"
        if ($ModelScreenshot) {
            $bitmap = [Drawing.Bitmap]::new($f.Width, $f.Height)
            try { $f.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $f.Width, $f.Height)); $bitmap.Save($ModelScreenshot, [Drawing.Imaging.ImageFormat]::Png) }
            finally { $bitmap.Dispose() }
        }
        $f.Hide()
        Set-ModelPick "27b"
        $hintSize = [Windows.Forms.TextRenderer]::MeasureText($script:modelSettingsHint.Text,
            $script:modelSettingsHint.Font, $script:modelSettingsHint.Size, [Windows.Forms.TextFormatFlags]::WordBreak)
        if ($hintSize.Height -gt $script:modelSettingsHint.Height) {
            throw "Model settings explanation is clipped: measured=$($hintSize.Height), available=$($script:modelSettingsHint.Height)."
        }
        $reasoningFixture = Join-Path ([IO.Path]::GetTempPath()) ("desk-reasoning-ui-" + [guid]::NewGuid().ToString("N"))
        $actualRepo = $Repo
        $Repo = $reasoningFixture
        try {
            $f.Show()
            [Windows.Forms.Application]::DoEvents()
            Show-DeskReasoningPreference
            Assert-Equal $script:modelReasoning.SelectedIndex 0
            $applyReasoning = @($pageModel.Controls | Where-Object Text -eq "Apply reasoning")
            Assert-Equal $applyReasoning.Count 1
            foreach ($index in @(1, 2, 3, 4, 0)) {
                $script:modelReasoning.SelectedIndex = $index
                $applyReasoning[0].PerformClick()
                $saved = Read-DeskReasoningPreference (Join-Path $Repo "logs\thinking.txt")
                Assert-Equal $saved.Value (@("on", "off", "low", "medium", "xhigh")[$index])
                Assert-Equal $script:modelReasoningStatus.Text "Saved: $($script:modelReasoning.SelectedItem)"
            }
            [IO.File]::WriteAllText((Join-Path $Repo "logs\thinking.txt"), "invalid")
            Show-DeskReasoningPreference
            Assert-Equal $script:modelReasoning.SelectedIndex -1
            Assert-Equal $script:modelReasoningStatus.Text "Invalid preference; select and apply to repair."
            $script:modelReasoning.SelectedIndex = 4
            $applyReasoning[0].PerformClick()
            Assert-Equal (Read-DeskReasoningPreference (Join-Path $Repo "logs\thinking.txt")).Effort "xhigh"
            foreach ($control in @($script:modelReasoningStatus, $applyReasoning[0])) {
                $measured = [Windows.Forms.TextRenderer]::MeasureText($control.Text, $control.Font,
                    $control.Size, [Windows.Forms.TextFormatFlags]::WordBreak)
                if ($measured.Height -gt $control.Height) { throw "Reasoning control text is clipped." }
            }
        } finally {
            $Repo = $actualRepo
            Show-DeskReasoningPreference
            if (Test-Path -LiteralPath $reasoningFixture) { Remove-Item -LiteralPath $reasoningFixture -Recurse -Force }
        }
        if ([Windows.Forms.TextRenderer]::MeasureText($reviewFile.Text, $reviewFile.Font).Width + 24 -gt $reviewFile.Width) {
            throw "Complete-file review label is clipped."
        }
        Assert-Equal $f.FormBorderStyle ([Windows.Forms.FormBorderStyle]::Sizable)
        Assert-Equal $f.MaximizeBox $true
        Assert-Equal $f.MinimumSize $f.Size
        Show-Page "Ask"
        $replyBounds = $reply.Bounds
        $askSize = $pageAsk.Size
        $formSize = $f.ClientSize
        Assert-Equal (@($pageAsk.Controls | Where-Object { $_.Text -in @("Grok folder", "Open Grok") })).Count 0
        Assert-Equal $prompt.Parent $askSplit.Panel1
        Assert-Equal $reply.Parent $askSplit.Panel2
        Assert-Equal $askSplit.IsSplitterFixed $false
        Assert-Equal $askSplit.Orientation ([Windows.Forms.Orientation]::Horizontal)
        Assert-Equal $pageAsk.Bottom $f.ClientSize.Height
        Assert-Equal $askMode.SelectedIndex 1
        Assert-Equal $askMode.SelectedItem "Research (read-only)"
        Assert-Equal $askAttachments.AllowDrop $true
        Assert-Equal $script:askAttachmentButtons.Count 3
        if ($askAttachments.Bottom -ge $askMode.Top -or $askAttachments.Top -le $script:askAttachmentButtons[0].Bottom) {
            throw "Attachments overlap the mode selector or attachment buttons."
        }
        $attachmentFixture = Join-Path $Repo ("logs\desk-ui-attachments-" + [guid]::NewGuid().ToString("N"))
        [void][IO.Directory]::CreateDirectory($attachmentFixture)
        try {
            $one = Join-Path $attachmentFixture "one.txt"; $two = Join-Path $attachmentFixture "two.ps1"
            [IO.File]::WriteAllText($one, "one"); [IO.File]::WriteAllText($two, "two")
            Add-DeskAskAttachments @($one,$two,$one)
            Assert-Equal $askAttachments.Items.Count 2
            Assert-Equal $askAttachments.Items[0].Path $one
            $askAttachments.SetSelected(0, $true)
            Remove-DeskAskAttachments
            Assert-Equal $askAttachments.Items.Count 1
            Assert-Equal (Test-Path -LiteralPath $one) $true
            Add-DeskAskAttachments @($one)
            $actualWorker = $script:askWorker
            $fakeWorker = [pscustomobject]@{
                Commands = [Collections.Generic.List[string]]::new()
                Streams = [pscustomobject]@{ Error = [Collections.Generic.List[string]]::new() }
                Request = $null
                Failure = $false
            }
            $fakeWorker | Add-Member ScriptMethod AddCommand { param($Path); return $this }
            $fakeWorker | Add-Member ScriptMethod AddParameter { param($Name,$Value); $this.Request=$Value; return $this }
            $fakeWorker | Add-Member ScriptMethod BeginInvoke { return [pscustomobject]@{IsCompleted=$true} }
            $fakeWorker | Add-Member ScriptMethod EndInvoke {
                param($Job)
                if ($this.Failure) { throw [InvalidOperationException]::new("Fixture recovery exhausted") }
                return "Attachment UI fixture"
            }
            try {
                $script:askWorker = $fakeWorker
                $send.PerformClick()
                Assert-Equal $fakeWorker.Request.Attachments.Count 2
                Assert-Equal $fakeWorker.Request.Attachments[0] $two
                Assert-Equal $fakeWorker.Request.Attachments[1] $one
                Assert-Equal $fakeWorker.Request.Mode "research"
                Assert-Equal $askAttachments.Enabled $false
                Update-Ask
                Assert-Equal $reply.Text "Attachment UI fixture"
                Assert-Equal $askAttachments.Enabled $true
                $fakeWorker.Failure = $true
                $send.PerformClick()
                Update-Ask
                Assert-Equal $reply.Text "Error: Fixture recovery exhausted"
                Assert-Equal $askAttachments.Enabled $true
            } finally { $script:askWorker = $actualWorker; $script:askJob = $null }
            $askAttachments.Items.Clear()
        } finally { Remove-Item -LiteralPath $attachmentFixture -Recurse -Force }
        if ($askMode.Bottom -ge $askSplit.Top -or $askMode.Top -le $askPath.Bottom) {
            throw "Ask tool-mode selector overlaps Path or prompt."
        }
        Assert-Equal ($pageAsk.ClientSize.Height - $askSplit.Bottom) 20
        $splitDistance = $askSplit.SplitterDistance
        $promptHeight = $prompt.Height
        $reviewTop = $reviewFile.Top
        $askSplit.SplitterDistance += 120
        $askSplit.PerformLayout()
        Assert-Equal $prompt.Height ($promptHeight + 120)
        Assert-Equal $reviewFile.Top ($reviewTop + 120)
        Assert-Equal $reply.Height ($replyBounds.Height - 120)
        Assert-Equal $prompt.Bottom ($reviewFile.Top - 4)
        $askSplit.SplitterDistance = $splitDistance
        $askSplit.PerformLayout()
        Assert-Equal $reply.Bounds $replyBounds
        foreach ($size in @([Drawing.Size]::new(1200, 900), [Drawing.Size]::new(900, 760), $formSize)) {
            $f.ClientSize = $size
            $f.PerformLayout()
            $pageAsk.PerformLayout()
            $dx = $size.Width - $formSize.Width
            $dy = $size.Height - $formSize.Height
            Assert-Equal $pageAsk.Width ($askSize.Width + $dx)
            Assert-Equal $pageAsk.Height ($askSize.Height + $dy)
            Assert-Equal $reply.Width ($replyBounds.Width + $dx)
            Assert-Equal $reply.Height ($replyBounds.Height + $dy)
            Assert-Equal $reply.Location $replyBounds.Location
            Assert-Equal $pageAsk.Bottom $f.ClientSize.Height
            Assert-Equal ($pageAsk.ClientSize.Height - $askSplit.Bottom) 20
            foreach ($control in @($askPath, $askAttachments, $askMode, $prompt, $send, $reviewFile, $reply)) {
                if ($control.Right -gt $control.Parent.ClientSize.Width -or $control.Bottom -gt $control.Parent.ClientSize.Height) {
                    throw "Ask control escaped the resized page: $($control.GetType().Name)"
                }
            }
            if ($reviewFile.Bottom -gt $askSplit.Panel1.ClientSize.Height -or $prompt.Bottom -gt $reviewFile.Top -or
                $prompt.Right -ge $send.Left -or $askSplit.Panel2.Height -lt $askSplit.Panel2MinSize) {
                throw "Ask controls overlap after resizing."
            }
        }
        $f.Show()
        $f.WindowState = "Maximized"
        [Windows.Forms.Application]::DoEvents()
        Assert-Equal $f.WindowState ([Windows.Forms.FormWindowState]::Maximized)
        if ($reply.Width -le $replyBounds.Width -or $reply.Height -le $replyBounds.Height) {
            throw "Maximizing did not expand the reply area."
        }
        Assert-Equal $pageAsk.Bottom $f.ClientSize.Height
        Assert-Equal ($pageAsk.ClientSize.Height - $askSplit.Bottom) 20
        $f.WindowState = "Normal"
        [Windows.Forms.Application]::DoEvents()
        Assert-Equal $f.ClientSize $formSize
        Assert-Equal $reply.Bounds $replyBounds
        $script:askWorker.Commands.Clear()
        [void]$script:askWorker.AddScript('"Heading`n`n- First detail`n- Second detail"')
        $script:askJob = $script:askWorker.BeginInvoke()
        if (-not $script:askJob.AsyncWaitHandle.WaitOne(5000)) { throw "Reply-format fixture timed out." }
        Update-Ask
        Assert-Equal $reply.Text "Heading`r`n`r`n- First detail`r`n- Second detail"
        Assert-Equal $send.Enabled $true
        $f.Hide()
        $monitorRail = @($script:railMarks | Where-Object Name -eq "Monitor")
        Assert-Equal $monitorRail.Count 1
        Assert-Equal $monitorRail[0].Button.Top 296
        Assert-Equal $monitorRail[0].Button.Tag "Layouts"
        if ($monitorRail[0].Button.Bottom -ge $script:micRail.Top) {
            throw "Monitor icon is not above the microphone."
        }
        $layoutNavButtons = @($pageDisplayLayouts.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -in @("Samsung controls", "Dell controls") } | Sort-Object Left)
        Assert-Equal $layoutNavButtons.Count 2
        Assert-Equal $layoutNavButtons[0].Text "Samsung controls"
        Assert-Equal $layoutNavButtons[1].Text "Dell controls"
        if ($layoutNavButtons[0].Bounds.IntersectsWith($layoutNavButtons[1].Bounds)) {
            throw "Samsung controls and Dell controls buttons overlap."
        }
        foreach ($control in @($script:samsungControls.Values) + @($script:samsungApply.Values) +
                @($script:samsungRefresh, $script:samsungMessage, $samsungNote, $samsungHint)) {
            if ($control.Parent -ne $pageSamsungMonitor -or $control.Bounds.Bottom -gt $pageSamsungMonitor.ClientSize.Height -or
                    $control.Bounds.Right -gt $pageSamsungMonitor.ClientSize.Width) {
                throw "Samsung monitor control is outside its page."
            }
        }
        Assert-Equal $script:samsungControls.contrast.Minimum 0
        Assert-Equal $script:samsungControls.brightness.Minimum 0
        Assert-Equal $script:samsungSliders.contrast.Minimum 0
        Assert-Equal $script:samsungSliders.brightness.Minimum 0
        Assert-Equal $script:monitorSliders.contrast.Minimum 25
        Assert-Equal $script:monitorSliders.brightness.Minimum 0
        Start-SamsungMonitorOperation "contrast" "101"
        Assert-Equal $script:monitorJob $null
        if ($script:samsungMessage.Text -notlike "*Contrast must be between 0 and 100*No command sent*") {
            throw "Samsung UI did not reject contrast above 100."
        }
        $script:monitorWorker.Dispose()
        $script:monitorWorker = [PowerShell]::Create()
        $samsungFixture = '{"schema_version":1,"ok":true,"target":"samsung","model":"Samsung C32F391","display":"fixture","brightness":{"supported":true,"current":25,"maximum":100},"contrast":{"supported":true,"current":25,"maximum":100},"volume":{"supported":true,"current":50,"maximum":100},"red_gain":{"supported":true,"current":75,"maximum":100},"green_gain":{"supported":true,"current":60,"maximum":100},"blue_gain":{"supported":true,"current":60,"maximum":100}}'
        [void]$script:monitorWorker.AddScript("'$samsungFixture' | ConvertFrom-Json")
        $script:monitorTarget = "samsung"
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
        while (-not $script:monitorJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-Monitor
        Assert-Equal $script:samsungControls.brightness.Value 25
        Assert-Equal $script:samsungControls.volume.Value 50
        Assert-Equal $script:samsungControls.red_gain.Value 75
        Assert-Equal $script:samsungApply.brightness.Enabled $true
        Assert-Equal $script:samsungApply.volume.Enabled $true
        $script:monitorWorker.Dispose()
        $script:monitorWorker = [PowerShell]::Create()
        $monitorFixture = '{"schema_version":1,"ok":true,"model":"Dell S2522HG","display":"fixture","brightness":{"supported":true,"current":75,"maximum":100},"contrast":{"supported":true,"current":75,"maximum":100},"dark_stabilizer":{"supported":true,"current":0,"maximum":3},"dark_stabilizer_cycle":{"supported":true,"readback_available":false,"current":null},"preset":{"supported":true,"current":30,"maximum":255,"id":"game2"},"presets":[{"id":"standard","name":"Standard"},{"id":"game2","name":"Game 2"}]}'
        [void]$script:monitorWorker.AddScript("Start-Sleep -Milliseconds 900; '$monitorFixture' | ConvertFrom-Json")
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
        Set-MonitorEnabled
        Show-Page "Monitor"
        Assert-Equal $script:monitorApply.brightness.Enabled $false
        $script:monitorUiTicks = 0
        $probeTimer = [Windows.Forms.Timer]::new()
        $probeTimer.Interval = 40
        $probeTimer.Add_Tick({ $script:monitorUiTicks++ })
        $probeTimer.Start()
        $deadline = [datetime]::UtcNow.AddSeconds(5)
        try {
            while (-not $script:monitorJob.IsCompleted) {
                [Windows.Forms.Application]::DoEvents()
                Show-Page "Status"
                Show-Page "Monitor"
                if ([datetime]::UtcNow -gt $deadline) { throw "Monitor fixture did not finish." }
                Start-Sleep -Milliseconds 10
            }
        } finally { $probeTimer.Stop(); $probeTimer.Dispose() }
        if ($script:monitorUiTicks -lt 8) { throw "UI timer froze during slow monitor I/O." }
        Update-Monitor
        Assert-Equal $script:monitorControls.brightness.Value 75
        # Verify silent Dell pre-warm never disables Layouts/Samsung or overwrites newer state.
        $script:monitorSnapshot = $null
        $script:monitorPrewarmWorker.Dispose()
        $script:monitorPrewarmWorker = [PowerShell]::Create()
        $prewarmFixture = '{"schema_version":1,"ok":true,"model":"Dell S2522HG","display":"prewarm-fixture","brightness":{"supported":true,"current":62,"maximum":100},"contrast":{"supported":true,"current":70,"maximum":100},"dark_stabilizer":{"supported":true,"current":0,"maximum":3},"dark_stabilizer_cycle":{"supported":true,"readback_available":false,"current":null},"preset":{"supported":true,"current":30,"maximum":255,"id":"game2"},"presets":[{"id":"standard","name":"Standard"},{"id":"game2","name":"Game 2"}]}'
        $script:monitorPrewarmGeneration++
        $script:monitorPrewarmJobGeneration = $script:monitorPrewarmGeneration
        [void]$script:monitorPrewarmWorker.AddScript("'$prewarmFixture' | ConvertFrom-Json")
        $script:monitorPrewarmJob = $script:monitorPrewarmWorker.BeginInvoke()
        Set-DisplayEnabled
        Set-MonitorEnabled
        Assert-Equal $script:displayButtons.list.Enabled $true
        Assert-Equal $script:samsungRefresh.Enabled $true
        while (-not $script:monitorPrewarmJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-MonitorPrewarm
        Assert-Equal $script:monitorControls.brightness.Value 62
        Assert-Equal $script:monitorSnapshot.display "prewarm-fixture"
        # Stale pre-warm generation must be discarded.
        $script:monitorSnapshot = $null
        $script:monitorPrewarmWorker.Dispose()
        $script:monitorPrewarmWorker = [PowerShell]::Create()
        $script:monitorPrewarmGeneration++
        $script:monitorPrewarmJobGeneration = $script:monitorPrewarmGeneration
        [void]$script:monitorPrewarmWorker.AddScript("'$prewarmFixture' | ConvertFrom-Json")
        $script:monitorPrewarmJob = $script:monitorPrewarmWorker.BeginInvoke()
        $script:monitorPrewarmGeneration++
        while (-not $script:monitorPrewarmJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-MonitorPrewarm
        Assert-Equal $script:monitorSnapshot $null
        # Failed pre-warm while Dell Monitor page is visible must clear "Reading..." instead of hanging silently.
        $script:monitorPrewarmWorker.Dispose()
        $script:monitorPrewarmWorker = [PowerShell]::Create()
        $script:monitorPrewarmGeneration++
        $script:monitorPrewarmJobGeneration = $script:monitorPrewarmGeneration
        [void]$script:monitorPrewarmWorker.AddScript('throw "fixture prewarm disconnected"')
        $script:monitorPrewarmJob = $script:monitorPrewarmWorker.BeginInvoke()
        Show-Page "Monitor"
        if ($script:monitorMessage.Text -notlike "*Reading Dell S2522HG*") {
            throw "Visible Monitor page did not show pending pre-warm status."
        }
        while (-not $script:monitorPrewarmJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-MonitorPrewarm
        if ($script:monitorMessage.Text -notlike "*Monitor error:*fixture prewarm disconnected*") {
            throw "Failed pre-warm left visible Dell Monitor page stuck on Reading."
        }
        # AirPlay capture crop must track $rowAirPlay rather than hardcoded stale Y.
        if ($ast.Extent.Text -notmatch 'PointToScreen\(\[Drawing\.Point\]::new\(0,\s*\[Math\]::Max\(0,\s*\$rowAirPlay\.Top\s*-\s*5\)\)\)') {
            throw "AirPlay capture crop is not anchored to rowAirPlay."
        }
        Assert-Equal $script:monitorControls.contrast.Minimum 25
        Assert-Equal $script:monitorControls.brightness.Minimum 0
        foreach ($value in @("0", "24", "101", "-1", "24.9", "25;exit", "4294967296")) {
            Start-MonitorOperation "contrast" $value
            Assert-Equal $script:monitorJob $null
            Assert-Equal $script:lastMonitorNoticeTitle "Dell S2522HG"
            if ($script:monitorMessage.Text -notlike "*Contrast must be between 25 and 100*no command sent*") {
                throw "Unsafe contrast was not rejected by the UI."
            }
        }
        if ($ast.Extent.Text -match 'ShowBalloonTip\(\s*3000,\s*"Dark Stabilizer"') {
            throw "Show-MonitorNotice still hardcodes 'Dark Stabilizer' as the balloon title for all monitor notices."
        }
        if ($ast.Extent.Text -notmatch '-not \$script:DeskUiSmoke[^\r\n]*\r?\n[^\r\n]*\r?\n[^\r\n]*ShowBalloonTip') {
            throw "Show-MonitorNotice must suppress OS ShowBalloonTip calls during DeskUiSmoke."
        }
        $script:monitorWorker.Commands.Clear()
        $lowContrastFixture = $monitorFixture | ConvertFrom-Json
        $lowContrastFixture.contrast.current = 10
        $lowContrastJson = $lowContrastFixture | ConvertTo-Json -Depth 8 -Compress
        [void]$script:monitorWorker.AddScript("'$lowContrastJson' | ConvertFrom-Json")
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
        while (-not $script:monitorJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-Monitor
        Assert-Equal $script:monitorSnapshot.contrast.current 10
        Assert-Equal $script:monitorControls.contrast.Value 25
        Assert-Equal $script:monitorApply.contrast.Enabled $true
        if ($script:monitorMessage.Text -notlike "*Hardware contrast is 10*no setting was changed*") {
            throw "Low hardware contrast was hidden or broke the UI."
        }
        Assert-Equal $script:monitorControls.preset.SelectedIndex 1
        Assert-Equal $script:monitorApply.brightness.Enabled $true
        Assert-Equal $script:monitorNames.dark_stabilizer "Dark Stabilizer"
        Assert-Equal $script:monitorControls.ContainsKey("dark_stabilizer") $false
        Assert-Equal $script:monitorApply.ContainsKey("dark_stabilizer") $false
        Assert-Equal ($script:monitorDarkLevels -is [Windows.Forms.Label]) $true
        Assert-Equal $script:monitorDarkLevels.Text "Disabled / Enabled level 1-3"
        $darkLabels = @($pageMonitor.Controls | Where-Object { $_.Text -eq "Dark Stabilizer" })
        Assert-Equal $darkLabels.Count 1
        Assert-Equal $script:monitorCycle.Enabled $true
        Assert-Equal $script:monitorCycle.Text "Cycle (F9)"
        Assert-Equal $script:monitorCycle.Left $script:monitorApply.brightness.Left
        Assert-Equal $script:monitorCycle.Size $script:monitorApply.brightness.Size
        Assert-Equal $script:monitorCycle.Top ($script:monitorDarkLevels.Top - 3)
        if ([Windows.Forms.TextRenderer]::MeasureText($script:monitorCycle.Text, $script:monitorCycle.Font).Width + 12 -gt $script:monitorCycle.Width) {
            throw "Dark Stabilizer cycle button text is clipped."
        }
        foreach ($control in @($script:monitorControls.Values) + @($script:monitorApply.Values) +
                @($script:monitorRefresh, $script:monitorMessage, $script:monitorCycle,
                    $script:monitorHotkeyHint, $script:monitorClaimHotkey, $script:monitorDarkLevels)) {
            if ($control.Parent -ne $pageMonitor -or $control.Bounds.Bottom -gt $pageMonitor.ClientSize.Height) {
                throw "Monitor controls are outside their page."
            }
        }
        $bitmap = [Drawing.Bitmap]::new($f.Width, $f.Height)
        try { $f.DrawToBitmap($bitmap, $f.ClientRectangle) } finally { $bitmap.Dispose() }
        $script:monitorWorker.Commands.Clear()
        $unsupportedFixture = $monitorFixture | ConvertFrom-Json
        $unsupportedFixture.dark_stabilizer = [pscustomobject]@{ supported = $false; error = "fixture levels unavailable" }
        $unsupportedJson = $unsupportedFixture | ConvertTo-Json -Depth 8 -Compress
        [void]$script:monitorWorker.AddScript("'$unsupportedJson' | ConvertFrom-Json")
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
        while (-not $script:monitorJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-Monitor
        Assert-Equal $script:monitorDarkLevels.Text "Disabled / Enabled level 1-3"
        Assert-Equal $script:monitorDarkLevels.Enabled $true
        Assert-Equal $script:monitorCycle.Enabled $true
        Assert-Equal $script:monitorApply.brightness.Enabled $true
        if ($script:monitorMessage.Text -notlike "*fixture levels unavailable*") { throw "Unsupported control was hidden." }
        $script:monitorWorker.Commands.Clear()
        $script:monitorWorker.Streams.Error.Clear()
        [void]$script:monitorWorker.AddScript('throw "fixture monitor disconnected"')
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
        while (-not $script:monitorJob.IsCompleted) { Start-Sleep -Milliseconds 10 }
        Update-Monitor
        Assert-Equal $script:monitorApply.brightness.Enabled $false
        Assert-Equal $script:monitorRefresh.Enabled $true
        if ($script:monitorMessage.Text -notlike "*fixture monitor disconnected*") {
            throw "Monitor failure was not reported."
        }
        Assert-Equal $script:monitorCycle.Enabled $false
        Assert-Equal $script:monitorDarkLevels.Text "Disabled / Enabled level 1-3"
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class DeskMonitorTestInput {
    [StructLayout(LayoutKind.Sequential)]
    struct Keyboard { public ushort Key, Scan; public uint Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)]
    struct Mouse { public int X, Y; public uint Data, Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Explicit)]
    struct Data { [FieldOffset(0)] public Keyboard Keyboard; [FieldOffset(0)] public Mouse Mouse; }
    [StructLayout(LayoutKind.Sequential)]
    struct Input { public uint Type; public Data Data; }
    [DllImport("user32.dll", SetLastError = true)]
    static extern uint SendInput(uint count, Input[] inputs, int size);
    public static void Key(ushort key, bool up) {
        var input = new Input { Type = 1,
            Data = new Data { Keyboard = new Keyboard { Key = key, Flags = up ? 2u : 0u } } };
        if (SendInput(1, new[] { input }, Marshal.SizeOf<Input>()) != 1)
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
}
'@
        $script:monitorHotkey.Dispose()
        $script:monitorHotkey = [DeskMonitorHotkey]::new(0x87) # F24 fixture never claims the live F9.
        $script:monitorHotkeyDeliveries = 0
        $script:monitorHotkey.Add_Pressed({
            $script:monitorHotkeyDeliveries++
            Start-MonitorOperation "dark_stabilizer_cycle"
        })
        $blocker = [DeskMonitorHotkey]::new(0x87)
        try {
            if (-not $blocker.Register()) { throw "F24 fixture unavailable: $($blocker.RegistrationError)" }
            Register-MonitorHotkey
            Assert-Equal $script:monitorHotkey.Registered $false
            Assert-Equal $script:monitorClaimHotkey.Enabled $true
            if ($script:monitorHotkeyHint.Text -notlike "*F9 unavailable*Exit DDM*") { throw "Hotkey collision was not reported." }
        } finally { $blocker.Dispose() }
        Register-MonitorHotkey
        Assert-Equal $script:monitorHotkey.Registered $true
        Assert-Equal $script:monitorClaimHotkey.Enabled $false
        if ($script:monitorMessage.Text -like "F9 unavailable*") { throw "Reclaimed hotkey still reports a collision." }

        $cycleFixture = $unsupportedFixture
        $cycleFixture | Add-Member action ([pscustomobject]@{
            control = "dark_stabilizer_cycle"; command_accepted = $true; state_verified = $false
            current = $null; vcp_code = 227; value = 16; write_count = 1
        })
        $cycleJson = $cycleFixture | ConvertTo-Json -Depth 8 -Compress
        $script:monitorWorker.Dispose()
        $cycleState = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        $cycleState.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new("Get-FixtureMonitorCycle",
            "param(`$MonitorRequest) `$global:cycleRequests.Add(`$MonitorRequest.Control); Start-Sleep -Milliseconds 900; if (`$global:cycleFail) { throw 'fixture cycle timed out; may have reached the monitor; current level is unavailable. No automatic retry was made.' }; '$cycleJson' | ConvertFrom-Json"))
        $cycleRunspace = [RunspaceFactory]::CreateRunspace($cycleState)
        $cycleRunspace.Open()
        $cycleRequests = [Collections.Generic.List[string]]::new()
        $cycleRunspace.SessionStateProxy.SetVariable("cycleRequests", $cycleRequests)
        $script:monitorWorker = [PowerShell]::Create()
        $script:monitorWorker.Runspace = $cycleRunspace
        $startMonitor = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Start-MonitorOperation"
        }, $true)
        $script:monitorFixtureCommand = "Get-FixtureMonitorCycle"
        . ([scriptblock]::Create($startMonitor.Extent.Text.Replace('$PSCommandPath', '$script:monitorFixtureCommand')))
        $script:monitorSnapshot = $null
        $f.Hide()
        try {
            [DeskMonitorTestInput]::Key(0x87, $false)
            $deadline = [datetime]::UtcNow.AddSeconds(3)
            while (-not $script:monitorJob) {
                [Windows.Forms.Application]::DoEvents()
                if ([datetime]::UtcNow -gt $deadline) { throw "Hidden-window hotkey did not start the fixture." }
                Start-Sleep -Milliseconds 5
            }
            $firstJob = $script:monitorJob
            [DeskMonitorTestInput]::Key(0x87, $false)
            [Windows.Forms.Application]::DoEvents()
            Assert-Equal $script:monitorHotkeyDeliveries 1
        } finally { [DeskMonitorTestInput]::Key(0x87, $true) }
        [DeskMonitorTestInput]::Key(0x87, $false)
        [DeskMonitorTestInput]::Key(0x87, $true)
        $deadline = [datetime]::UtcNow.AddSeconds(3)
        while ($script:monitorHotkeyDeliveries -lt 2) {
            [Windows.Forms.Application]::DoEvents()
            if ([datetime]::UtcNow -gt $deadline) { throw "Second hotkey press was not dispatched." }
            Start-Sleep -Milliseconds 5
        }
        Assert-Equal $script:monitorJob $firstJob
        if ($script:monitorMessage.Text -notlike "*busy*not sent or queued*") { throw "Busy cycle was silently dropped or queued." }
        if (-not $firstJob.AsyncWaitHandle.WaitOne(5000)) { throw "Cycle fixture did not finish." }
        Update-Monitor
        Assert-Equal $cycleRequests.Count 1
        Assert-Equal $cycleRequests[0] "dark_stabilizer_cycle"
        Assert-Equal $script:monitorDarkLevels.Text "Disabled / Enabled level 1-3"
        if ($script:monitorMessage.Text -notlike "*command accepted*Current level unavailable*") { throw "Cycle claimed an unverified level." }
        if ($script:monitorMessage.Text -like "*Hardware readback confirmed*") { throw "Cycle falsely claimed hardware verification." }
        foreach ($control in @($script:monitorHotkeyHint, $script:monitorMessage, $monitorNote, $monitorHint,
                $script:monitorDarkLevels, $darkLabels[0])) {
            $measured = [Windows.Forms.TextRenderer]::MeasureText($control.Text, $control.Font,
                $control.Size, [Windows.Forms.TextFormatFlags]::WordBreak)
            if ($measured.Height -gt $control.Height) { throw "Monitor label is clipped: $($control.Text)" }
        }
        $cycleRunspace.SessionStateProxy.SetVariable("cycleFail", $true)
        $f.Show()
        Show-Page "Monitor"
        $script:monitorCycle.PerformClick()
        if (-not $script:monitorJob -or -not $script:monitorJob.AsyncWaitHandle.WaitOne(5000)) {
            throw "Cycle button did not start its asynchronous fixture."
        }
        Update-Monitor
        Assert-Equal $cycleRequests.Count 2
        Assert-Equal $script:monitorCycle.Enabled $false
        Assert-Equal $script:monitorRefresh.Enabled $true
        if ($script:monitorMessage.Text -notlike "*cycle timed out*may have reached*current level is unavailable*No automatic retry*") {
            throw "Uncertain cycle failure was not surfaced."
        }
        Start-Sleep -Milliseconds 100
        Update-Monitor
        Assert-Equal $cycleRequests.Count 2
        $script:monitorSnapshot = $cycleFixture
        $script:monitorSnapshot.dark_stabilizer_cycle = [pscustomobject]@{ supported = $false; error = "fixture no E3" }
        Set-MonitorEnabled
        Assert-Equal $script:monitorCycle.Enabled $false
        Start-MonitorOperation "dark_stabilizer_cycle"
        Assert-Equal $script:monitorJob $null
        Assert-Equal $script:lastMonitorNoticeTitle "Dark Stabilizer"
        if ($script:monitorMessage.Text -notlike "*not advertised*no command sent*") { throw "Unsupported cycle was not reported." }
        $script:monitorHotkey.Dispose()
        $released = [DeskMonitorHotkey]::new(0x87)
        try {
            if (-not $released.Register()) { throw "Hotkey was not released on disposal." }
        } finally { $released.Dispose() }
        Write-Output "PASS: ordinary hidden-window hotkey delivery before first monitor read, MOD_NOREPEAT, collision/reclaim/release, one async cycle, busy/no-queue and unknown-level UI; F24 fixture only, no real monitor writes."
        foreach ($control in $pageDisplayLayouts.Controls) {
            if ($control.Bounds.Bottom -gt $pageDisplayLayouts.ClientSize.Height -or $control.Bounds.Right -gt $pageDisplayLayouts.ClientSize.Width) {
                throw "Display-layout control is outside the page."
            }
            if ($control -is [Windows.Forms.Button] -and
                    [Windows.Forms.TextRenderer]::MeasureText($control.Text, $control.Font).Width + 12 -gt $control.Width) {
                throw "Display-layout button text is clipped: $($control.Text)"
            }
        }
        $script:displayWorker.Dispose()
        $displayRunspace = [runspacefactory]::CreateRunspace()
        $displayRunspace.Open()
        $displayCalls = [Collections.Generic.List[string]]::new()
        $displayRunspace.SessionStateProxy.SetVariable("displayCalls", $displayCalls)
        $displayRunspace.SessionStateProxy.SetVariable("displayFails", $false)
        $displayRunspace.SessionStateProxy.SetVariable("recoveryPending", $false)
        $displayRunspace.SessionStateProxy.SetVariable("profileJson",
            '{"name":"Fixture layout","hotkey":1,"displays":[{"label":"Synthetic monitor","width":1920,"height":1080,"x":0,"y":0,"primary":true,"rotation":1,"refresh_hz":60.0}]}')
        $displayFixtureSource = @'
function global:Get-FixtureDisplay {
    param($DisplayRequest)
    $operation = $DisplayRequest.Operation
    $global:displayCalls.Add("$operation`:$($DisplayRequest.Name)")
    Start-Sleep -Milliseconds 900
    $profile = $global:profileJson | ConvertFrom-Json
    $result = [pscustomobject]@{ schema_version = 1; ok = $true; operation = $operation }
    if ($operation -eq "list") {
        $result | Add-Member profiles @($profile)
        $result | Add-Member recovery_pending $global:recoveryPending
    } elseif ($operation -eq "recover") {
        $global:recoveryPending = $false
        $result | Add-Member verified $true
        $result | Add-Member outcome "restored"
    } else {
        if ($operation -eq "current") { $profile.name = "Current layout" }
        else { $profile.name = $DisplayRequest.Name }
        $result | Add-Member profile $profile
        if ($operation -eq "apply") {
            if ($global:displayFails) {
                $global:recoveryPending = $true
                throw "Fixture interrupted switch; restoration unverified."
            }
            $result | Add-Member verified $true
            $result | Add-Member outcome "kept"
            $result | Add-Member confirmation "saved_profile"
        } elseif ($operation -eq "preview") { $result | Add-Member validated $true }
    }
    return $result
}
'@
        $fixtureDefinitionWorker = [PowerShell]::Create()
        try {
            $fixtureDefinitionWorker.Runspace = $displayRunspace
            [void]$fixtureDefinitionWorker.AddScript($displayFixtureSource, $false)
            $fixtureDefinitionWorker.Invoke() | Out-Null
            if ($fixtureDefinitionWorker.HadErrors) { throw ($fixtureDefinitionWorker.Streams.Error | Out-String) }
        } finally { $fixtureDefinitionWorker.Dispose() }
        $script:displayWorker = [PowerShell]::Create()
        $script:displayWorker.Runspace = $displayRunspace
        function New-DisplayFixtureWorker {
            $worker = [PowerShell]::Create()
            $worker.Runspace = $displayRunspace
            return $worker
        }
        $script:displayFixtureCommand = "Get-FixtureDisplay"
        $startDisplay = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Start-DisplayOperation"
        }, $true)
        . ([scriptblock]::Create($startDisplay.Extent.Text.Replace('$PSCommandPath', '$script:displayFixtureCommand').
            Replace('[PowerShell]::Create()', '(New-DisplayFixtureWorker)')))
        $registerDisplay = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Register-DisplayHotkeys"
        }, $true)
        . ([scriptblock]::Create($registerDisplay.Extent.Text.Replace('[uint32](0x6F + $profile.hotkey)', '[uint32]0x87')))
        function Wait-DisplayFixture {
            $deadline = [datetime]::UtcNow.AddSeconds(8)
            while ($script:displayJob) {
                [Windows.Forms.Application]::DoEvents()
                Update-DisplayOperation
                if ([datetime]::UtcNow -gt $deadline) { throw "Display UI fixture did not finish." }
                Start-Sleep -Milliseconds 10
            }
        }
        Show-Page "Layouts"
        Assert-Equal $pageDisplayLayouts.Visible $true
        Assert-Equal (@($script:railMarks | Where-Object { $_.Name -eq "Monitor" -and $_.Mark.Visible })).Count 1
        $probeTimer = [Windows.Forms.Timer]::new()
        $script:displayUiTicks = 0
        $probeTimer.Interval = 40; $probeTimer.Add_Tick({ $script:displayUiTicks++ }); $probeTimer.Start()
        try { Wait-DisplayFixture } finally { $probeTimer.Stop(); $probeTimer.Dispose() }
        if ($script:displayUiTicks -lt 8) {
            throw "Display-layout fixture failed: ticks=$script:displayUiTicks calls=$($displayCalls -join ',') notice=$script:displayNotice"
        }
        Assert-Equal $script:displayProfilesBox.Text "Fixture layout"
        Assert-Equal $script:displayButtons.apply.Enabled $true
        if ($script:displayDetails.Text -notlike "*1920x1080*60 Hz*primary*") { throw "Profile details were hidden." }
        $beforeInvalid = $displayCalls.Count
        Start-DisplayOperation "save" "../unsafe"
        Assert-Equal $script:displayJob $null
        Assert-Equal $displayCalls.Count $beforeInvalid
        $script:displayNameBox.Text = "Profile with spaces"
        $script:displayButtons.save.PerformClick()
        Wait-DisplayFixture
        if ($displayCalls -cnotcontains "save:Profile with spaces" -or $script:displayNotice -notlike "*Captured*No display settings changed*") {
            throw "Capture click/arguments or passive receipt failed."
        }
        $script:displayButtons.preview.PerformClick()
        Wait-DisplayFixture
        if ($script:displayNotice -notlike "*Validated without applying*") { throw "Preview implied a live change." }
        $script:displayButtons.current.PerformClick()
        Wait-DisplayFixture
        Assert-Equal $script:displayProfilesBox.Text "Fixture layout"
        if ($script:displayDetails.Text -notlike "*Current Windows layout*Profile: Current layout*") {
            throw "Read current did not show the live layout independently of the saved selection."
        }
        Clear-DisplayHotkeys
        $blocker = [DeskMonitorHotkey]::new(0x87, 3)
        try {
            if (-not $blocker.Register()) { throw "Ctrl+Alt+F24 collision fixture unavailable." }
            Register-DisplayHotkeys
            Assert-Equal $script:displayHotkeys[0].Registered $false
            if (($script:displayHotkeyStatus -join " ") -notlike "*unavailable*") { throw "Profile hotkey collision was hidden." }
        } finally { $blocker.Dispose() }
        Register-DisplayHotkeys
        Assert-Equal $script:displayHotkeys[0].Registered $true
        $f.Hide()
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DisplayHotkeyFixtureMessage {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostMessage(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
}
'@
        if (-not [DisplayHotkeyFixtureMessage]::PostMessage($script:displayHotkeys[0].Handle, 0x312, [IntPtr]1, [IntPtr]0x870003)) {
            throw "Could not post to the exact registered fixture hotkey window."
        }
        $deadline = [datetime]::UtcNow.AddSeconds(3)
        while (-not $script:displayJob -and [datetime]::UtcNow -lt $deadline) {
            [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 10
        }
        if (-not $script:displayJob) { throw "Hidden Desk did not receive the profile hotkey." }
        $firstDisplayJob = $script:displayJob
        Start-DisplayOperation "apply" "Fixture layout"
        Assert-Equal $script:displayJob $firstDisplayJob
        if ($script:displayNotice -notlike "*busy*no request sent or queued*") { throw "Busy profile press was queued or hidden." }
        Wait-DisplayFixture
        Assert-Equal (@($displayCalls | Where-Object { $_ -ceq "apply:Fixture layout" })).Count 1
        if ($script:displayNotice -notlike "*Applied 'Fixture layout' without a confirmation popup*Live and saved display configuration verified*") {
            throw "Direct profile-hotkey switch receipt was hidden or still required confirmation."
        }
        if ($layoutHint.Text -like "*Keep / Revert*" -or $layoutHint.Text -notlike "*without a Keep popup*") {
            throw "Layout instructions still imply a confirmation popup."
        }
        $f.Show()
        $script:displayButtons.apply.PerformClick()
        Wait-DisplayFixture
        Assert-Equal (@($displayCalls | Where-Object { $_ -ceq "apply:Fixture layout" })).Count 2
        if ($script:displayNotice -notlike "*without a confirmation popup*verified*") { throw "Apply button did not report the direct switch." }
        $displayRunspace.SessionStateProxy.SetVariable("displayFails", $true)
        $script:displayButtons.apply.PerformClick()
        Wait-DisplayFixture
        Assert-Equal $script:displayButtons.apply.Enabled $false
        Assert-Equal $script:displayButtons.recover.Enabled $true
        if ($script:displayDetails.Text -notlike "*UNFINISHED SWITCH*Recover previous layout*") {
            throw "Recovery state was hidden: pending=$($script:displaySnapshot.recovery_pending) calls=$($displayCalls -join ',') details=$($script:displayDetails.Text)"
        }
        $script:displayButtons.recover.PerformClick()
        Wait-DisplayFixture
        Assert-Equal $script:displayButtons.apply.Enabled $true
        if ($script:displayNotice -notlike "*restored and verified*") { throw "Recovery receipt was hidden." }
        Clear-DisplayHotkeys
        $releasedProfile = [DeskMonitorHotkey]::new(0x87, 3)
        try { if (-not $releasedProfile.Register()) { throw "Profile hotkey was not released." } } finally { $releasedProfile.Dispose() }
        Write-Output "PASS: Layouts navigation, bounds, async capture/preview, direct Apply/hotkey receipts, no-queue switching, hidden Ctrl+Alt+F24 collision/reclaim/release, failure and recovery; synthetic profiles only."
        Show-Page "Status"
        Write-Output "PASS: Monitor icon/page bounds, slow-I/O UI timer responsiveness, readback display and disconnected fail-closed controls; no real monitor probes or writes."
        & {
            $captureFixture = Join-Path $Repo ('logs\capture-test-' + [guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($captureFixture)
            try {
                $privateSettings = Join-Path $captureFixture 'private-settings.json'
                [IO.File]::WriteAllText($privateSettings, '{"version":0,"profiles":{}}')
                try { Read-DeskModelProfiles $privateSettings; throw 'Invalid settings were accepted.' }
                catch { $script:modelSettingsError = $_.Exception.Message }
                if (-not $script:modelSettingsError.Contains($privateSettings)) { throw 'Fixture did not reproduce the private-path diagnostic.' }
                $script:modelSettingsHint.Text = $script:modelSettingsError
                $CaptureView = 'Model'; $CapturePng = Join-Path $captureFixture 'model.png'
                $captureProbes = [pscustomobject]@{ Count = 0 }
                function Get-DeskSnapshot { $captureProbes.Count++; return @{ Rows = @{} } }
                $capture = $ast.EndBlock.Statements | Where-Object {
                    $_ -is [Management.Automation.Language.IfStatementAst] -and
                    $_.Clauses[0].Item1.Extent.Text -eq '$CaptureView'
                }
                if (@($capture).Count -ne 1) { throw 'Capture branch not found.' }
                $body = $capture.Clauses[0].Item2.Statements[0].Body.Statements.Extent.Text -join "`n"
                & ([scriptblock]::Create($body)) | Out-Null
                Assert-Equal $captureProbes.Count 0
                Assert-Equal $script:modelSettingsHint.Text 'Saved model settings are invalid; private diagnostic details omitted.'
                $image = [Drawing.Image]::FromFile($CapturePng)
                try { if ($image.Width -lt 600 -or $image.Height -lt 700) { throw 'Capture was not rendered.' } }
                finally { $image.Dispose() }
                Write-Output 'PASS: actual offscreen Model capture with invalid saved settings omits the private diagnostic; no status probes.'
            } finally { Remove-Item -LiteralPath $captureFixture -Recurse -Force }
        }
        if ($AirPlayLive) {
            Write-Output 'PASS: native STA desk construction/render and bounds; only explicitly selected AirPlay controls exercised.'
        } else {
            Write-Output "PASS: native STA desk construction/render and AFK option bounds; no actions or status probes started."
        }
    } finally {
        if ($timer) { $timer.Stop(); $timer.Dispose() }
        if ($script:statusWorker) { $script:statusWorker.Dispose() }
        if ($script:deskActionWorker) { $script:deskActionWorker.Stop(); $script:deskActionWorker.Dispose() }
        if ($script:askWorker) { $script:askWorker.Dispose() }
        if ($script:airPlayWorker) { $script:airPlayWorker.Stop(); $script:airPlayWorker.Dispose() }
        if ($script:monitorWorker) { $script:monitorWorker.Stop(); $script:monitorWorker.Dispose() }
        if ($script:monitorPrewarmWorker) { $script:monitorPrewarmWorker.Stop(); $script:monitorPrewarmWorker.Dispose() }
        if ($cycleRunspace) { $cycleRunspace.Dispose() }
        if ($script:monitorHotkey) { $script:monitorHotkey.Dispose() }
        if ($script:displayHotkeys) { Clear-DisplayHotkeys }
        if ($script:displayWorker) { $script:displayWorker.Stop(); $script:displayWorker.Dispose() }
        if ($displayRunspace) { $displayRunspace.Dispose() }
        if ($script:ni) { $script:ni.Visible = $false; $script:ni.Dispose() }
        if ($f) { $f.Dispose() }
        if ($null -eq $prevDeskModelsPath) { Remove-Item Env:GODBRAIN_DESK_MODELS_PATH -ErrorAction SilentlyContinue }
        else { $env:GODBRAIN_DESK_MODELS_PATH = $prevDeskModelsPath }
        if (Test-Path -LiteralPath $uiCatalogFixture) { Remove-Item -LiteralPath $uiCatalogFixture -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Offline EXL3 auto-discovery, selected_model persistence, and Switch-GodBrainModel.ps1 gate tests
& {
    . (Join-Path $PSScriptRoot "GodBrain-DeskModel.ps1")
    $fix = Join-Path ([IO.Path]::GetTempPath()) ("desk-model-switch-" + [guid]::NewGuid().ToString("N"))
    $scanDir = Join-Path $fix "nvme"
    $catDir = Join-Path $scanDir "Qwen3.8-27B-Uncensored-exl3-3.07bpw"
    $loraDir = Join-Path $scanDir "Qwen3.8-27B-CppLoRA-EXL3-3.5bpw"
    $whisperDir = Join-Path $scanDir "faster-whisper-large-v3"
    $catFile = Join-Path $fix "desk-models.json"
    $settingsFile = Join-Path $fix "logs\desk-model-settings.json"
    $prevCat = $env:GODBRAIN_DESK_MODELS_PATH
    $prevScan = $env:GODBRAIN_DESK_MODELS_SCAN_ROOT
    try {
        foreach ($d in @($catDir, $loraDir, $whisperDir, (Join-Path $fix "logs"))) {
            [void][IO.Directory]::CreateDirectory($d)
        }
        [IO.File]::WriteAllText((Join-Path $catDir "config.json"), '{"mtp_num_hidden_layers":1}')
        [IO.File]::WriteAllText((Join-Path $catDir "quantization_config.json"), '{"format":"exl3"}')
        [IO.File]::WriteAllText((Join-Path $catDir "model-00001.safetensors"), "stub")
        [IO.File]::WriteAllText((Join-Path $loraDir "config.json"), '{"architectures":["Qwen3ForCausalLM"]}')
        [IO.File]::WriteAllText((Join-Path $loraDir "quantization_config.json"), '{"format":"exl3"}')
        [IO.File]::WriteAllText((Join-Path $loraDir "model-00001.safetensors"), "stub")
        [IO.File]::WriteAllText((Join-Path $whisperDir "config.json"), '{"model_type":"whisper"}')
        [IO.File]::WriteAllText($catFile, (@{
            version = 1
            models  = @(
                @{
                    id = "uncensored"; label = "Qwen3.8-27B-Uncensored"; kind = "exl3"
                    model_dir = $catDir; model_id = "qwen3.8-27b-uncensored-exl3-3.07bpw"
                    launcher = "scripts\Start-DeskExl3Model.ps1"; specialty = "general"
                    supports_mtp = $true; supports_vision = $false; supports_large_preset = $true
                    defaults = @{ Context = 65536; CacheQuant = "8,4"; Mtp = $false; Budget = 14.5; CpuCache = 4 }
                }
            )
        } | ConvertTo-Json -Depth 6))

        $env:GODBRAIN_DESK_MODELS_PATH = $catFile
        $env:GODBRAIN_DESK_MODELS_SCAN_ROOT = $scanDir

        $cat = @(Read-DeskModelCatalog -CatalogPath $catFile -InstalledOnly -ScanRoot $scanDir)
        Assert-Equal $cat.Count 2
        Assert-Equal $cat[0].id "uncensored"
        Assert-Equal $cat[0].discovered $false
        Assert-Equal $cat[1].id "qwen3.8-27b-cpplora-exl3-3.5bpw"
        Assert-Equal $cat[1].discovered $true
        Assert-Equal $cat[1].supports_mtp $false

        Write-DeskModelProfiles $settingsFile @{ uncensored = @{ Context = 65536; CacheQuant = "8,4"; Mtp = $false; Budget = 14.5; CpuCache = 4 } } "qwen3.8-27b-cpplora-exl3-3.5bpw"
        Assert-Equal (Read-DeskSelectedModel $settingsFile) "qwen3.8-27b-cpplora-exl3-3.5bpw"

        $inv = @(Get-DeskModelInventory -CatalogPath $catFile -SettingsPath $settingsFile -ScanRoot $scanDir -LiveModelId "qwen3.8-27b-uncensored-exl3-3.07bpw" -NoProbe)
        Assert-Equal $inv.Count 2
        Assert-Equal $inv[0].Active $true
        Assert-Equal $inv[1].Selected $true
        Assert-Equal (Resolve-DeskModelTarget -Query "2" -Inventory $inv).Id "qwen3.8-27b-cpplora-exl3-3.5bpw"
        Assert-Equal (Resolve-DeskModelTarget -Query "cpplora" -Inventory $inv).Id "qwen3.8-27b-cpplora-exl3-3.5bpw"
        Assert-Throws { Resolve-DeskModelTarget -Query "qwen3.8" -Inventory $inv } "*Ambiguous*"
        Assert-Throws { Resolve-DeskModelTarget -Query "nonexistent" -Inventory $inv } "*Unknown model*"

        $switcher = Join-Path $PSScriptRoot "Switch-GodBrainModel.ps1"
        $listJson = & $switcher -List -DryRun -Json -RepoRoot $fix | ConvertFrom-Json
        Assert-Equal $listJson.models.Count 2

        $dryJson = & $switcher -Model "cpplora" -DryRun -Json -RepoRoot $fix | ConvertFrom-Json
        Assert-Equal $dryJson.id "qwen3.8-27b-cpplora-exl3-3.5bpw"
        Assert-Equal $dryJson.discovered $true

        # Fail-closed when CS2 pause hold is active (valid paused state and corrupt state)
        [IO.File]::WriteAllText((Join-Path $fix "logs\cs2-pause.json"), '{"paused":true,"suspended":true,"last_error":null,"last_seen":null,"last_action":"pause","at":"2026-12-11T12:00:00Z"}')
        Assert-Throws { & $switcher -Model "cpplora" -DryRun -RepoRoot $fix } "*CS2 pause hold*"
        [IO.File]::WriteAllText((Join-Path $fix "logs\cs2-pause.json"), '{"paused":true}')
        Assert-Throws { & $switcher -Model "cpplora" -DryRun -RepoRoot $fix } "*CS2 pause state is invalid*"
        Write-Output "PASS: EXL3 auto-discovery, selected_model persistence, Switch-GodBrainModel.ps1 dry-run and CS2 gate."
    } finally {
        if ($null -eq $prevCat) { Remove-Item Env:GODBRAIN_DESK_MODELS_PATH -ErrorAction SilentlyContinue } else { $env:GODBRAIN_DESK_MODELS_PATH = $prevCat }
        if ($null -eq $prevScan) { Remove-Item Env:GODBRAIN_DESK_MODELS_SCAN_ROOT -ErrorAction SilentlyContinue } else { $env:GODBRAIN_DESK_MODELS_SCAN_ROOT = $prevScan }
        if (Test-Path -LiteralPath $fix) { Remove-Item -LiteralPath $fix -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

