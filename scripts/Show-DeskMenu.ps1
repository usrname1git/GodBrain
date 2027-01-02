# One window for the doors already on this machine.
# Status: each service has Start and Stop. Rate and GPU are readouts.
# STT/TTS is the CPU voice door on :8001. The 27B vision tower stays off
# unless the model page checkbox is saved and that model is started.
# Model page selects the Qwen EXL3 models or Qwen-Image-2.1. Status starts that pick.
# Clips page runs the deadtime scan. Lyrics starts capture, waits for loopback,
# waits the preroll, then Shift+P into the running ncspot.
# Stop holds kernel and RAG against Watch (logs/*-pause.txt) until Start.
# Tailscale Start reconnects the existing node. Legacy llama hold does not control Qwen.
[CmdletBinding()]
param(
    [switch]$Status,
    [switch]$ControlPanelHost,
    [switch]$NewInstance,
    [ValidateSet('Status', 'Model', 'Ask', 'Lyrics', 'Monitor', 'SamsungMonitor', 'Layouts', 'AirPlay', 'Voice', 'Gaming')]
    [string]$CaptureView,
    [string]$CapturePng,
    [switch]$StatusSnapshot,
    [object]$TokenSample,
    [object]$AskRequest,
    [object]$MonitorRequest,
    [object]$DisplayRequest,
    [object]$DeskActionRequest,
    [ValidateSet('Start', 'Stop', 'Open')]
    [string]$AirPlayRequest,
    [ValidateSet('Start', 'Stop', 'Inbox', 'Library', 'Copy', 'Login')]
    [string]$ClipShareRequest
)

$ErrorActionPreference = "Stop"
if (($CaptureView -and -not $CapturePng) -or ($CapturePng -and -not $CaptureView)) {
    throw "CaptureView and CapturePng must be supplied together."
}
if ($CaptureView -and ($Status -or $StatusSnapshot -or $AskRequest -or $MonitorRequest -or $DisplayRequest -or $DeskActionRequest -or $AirPlayRequest -or $ClipShareRequest)) {
    throw "A read-only UI capture cannot be combined with an action request."
}
$Kit = "C:\nvme\Qwen3.8-27B-16gb"
$Start27 = Join-Path $Kit "paper-godbrain\Start-Qwen.ps1"
$StartUncensored = Join-Path $Kit "paper-godbrain\Start-UncensoredQwen.ps1"
$StopModel = Join-Path $Kit "paper-godbrain\Stop-Qwen.ps1"
$Repo = Split-Path $PSScriptRoot -Parent
$StartVl = Join-Path $Repo "scripts\Start-QwenVL.ps1"
$StartImage = Join-Path $Repo "scripts\Start-QwenImage.ps1"
$StartQfn = Join-Path $Repo "scripts\Start-QwenFlashNext.ps1"
$Lyrics = Join-Path $Repo "scripts\Invoke-LyricsLoop.ps1"
$Pwsh = "C:\pwsh\pwsh.exe"
$cs2Helper = Join-Path $Repo "GodBrain-Cs2.ps1"
if (Test-Path -LiteralPath $cs2Helper) { . $cs2Helper }
$mouthHelper = Join-Path $PSScriptRoot "GodBrain-Mouth.ps1"
if (Test-Path -LiteralPath $mouthHelper) { . $mouthHelper }
. (Join-Path $PSScriptRoot "GodBrain-HostServices.ps1")
. (Join-Path $PSScriptRoot "GodBrain-DeskModel.ps1")
. (Join-Path $PSScriptRoot "GodBrain-DeskGames.ps1")
. (Join-Path $PSScriptRoot "GodBrain-DeskMonitor.ps1")
. (Join-Path $PSScriptRoot "GodBrain-DisplayProfiles.ps1")
. (Join-Path $PSScriptRoot "GodBrain-AirPlay.ps1")
. (Join-Path $PSScriptRoot "GodBrain-ClipShare.ps1")
$script:modelPick = "27b"

$script:listeningPortsCache = $null
function Get-DeskListeningPorts {
    $ports = [Collections.Generic.HashSet[int]]::new()
    try {
        foreach ($ep in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            $ip = $ep.Address
            if ([Net.IPAddress]::IsLoopback($ip) -or $ip.Equals([Net.IPAddress]::Any) -or $ip.Equals([Net.IPAddress]::IPv6Any)) {
                [void]$ports.Add($ep.Port)
            }
        }
    } catch {}
    return $ports
}

function Test-Port([int]$Port) {
    if ($null -ne $script:listeningPortsCache) {
        return $script:listeningPortsCache.Contains($Port)
    }
    try {
        return (Get-DeskListeningPorts).Contains($Port)
    } catch { return $false }
}

$script:tokSample = $TokenSample
function Get-ImageRateLine {
    try { $h = Invoke-RestMethod -TimeoutSec 2 "http://127.0.0.1:8871/health" } catch { return "image status unread" }
    if (-not $h.ready) { return "image loading" }
    $p = $h.progress
    if (-not $p) {
        if ($h.busy) { return "image busy (progress unavailable)" }
        return "image idle"
    }
    $phase = [string]$p.phase
    if ($phase -eq "idle") { return "image idle" }
    $elapsed = "{0:0}s" -f [double]$p.elapsed_seconds
    $rate = ""
    if ([double]$p.steps_per_second -ge 1) {
        $rate = ", {0:0.00} steps/s" -f [double]$p.steps_per_second
    } elseif ([double]$p.seconds_per_step -gt 0) {
        $rate = ", {0:0.0} s/step" -f [double]$p.seconds_per_step
    }
    switch ($phase) {
        "loading" { return "loading, $elapsed" }
        "preparing" { return "preparing, $elapsed" }
        "denoising" { return "$($p.completed_steps)/$($p.total_steps) steps, $elapsed$rate" }
        "decoding" { return "decoding, $elapsed$rate" }
        "saving" { return "saving, $elapsed" }
        "unloading" { return "unloading, $elapsed" }
        "done" { return "done, $elapsed$rate" }
        "failed" { return "image failed, $elapsed" }
        default { return "image progress unread" }
    }
}

function Get-LyricsRateLine {
    if (-not (Test-Port 8765)) { return $null }
    try { $m = Invoke-RestMethod -TimeoutSec 1 http://127.0.0.1:8765/api/magic/status } catch { return $null }
    if (-not $m -or [string]$m.status -ne "running") { return $null }
    $dev = if ($m.device) { [string]$m.device } else { "cpu" }
    $tps = 0.0
    if ($null -ne $m.tok_per_sec) { [void][double]::TryParse([string]$m.tok_per_sec, [Globalization.CultureInfo]::InvariantCulture, [ref]$tps) }
    if ($tps -gt 0) {
        $rtx = 0.0
        if ($null -ne $m.rt_x) { [void][double]::TryParse([string]$m.rt_x, [Globalization.CultureInfo]::InvariantCulture, [ref]$rtx) }
        if ($rtx -gt 0) { return ("lyrics: {0:N0} T/s ({1:0.0}x, {2})" -f $tps, $rtx, $dev) }
        return ("lyrics: {0:N0} T/s ({1})" -f $tps, $dev)
    }
    $step = if ($m.current_step) { [string]$m.current_step } else { "syncing" }
    return ("lyrics: {0}" -f $step)
}

function Get-TokLine {
    if ((Test-Port 8871) -and -not (Test-Port 8888)) {
        $script:tokSample = $null
        return Get-ImageRateLine
    }
    if (-not (Test-Port 8888)) {
        $script:tokSample = $null
        $lyrRate = Get-LyricsRateLine
        if ($lyrRate) { return $lyrRate }
        return "idle"
    }
    try { $h = Invoke-RestMethod -TimeoutSec 1 http://127.0.0.1:8888/health } catch { return "unread" }
    $total = [int64]$h.prompt_tokens_total + [int64]$h.completion_tokens_total
    $now = [datetime]::UtcNow
    $text = "idle"
    if ($script:tokSample) {
        $dt = ($now - $script:tokSample.At).TotalSeconds
        $delta = $total - $script:tokSample.Total
        if ($dt -ge 0.8) {
            if ($delta -gt 0) { $text = "{0:N0} T/s" -f ($delta / $dt) }
            elseif ($h.busy) { $text = "busy" }
            else { $text = "idle" }
        } else { $text = [string]$script:tokSample.Text }
    }
    $script:tokSample = @{ At = $now; Total = $total; Text = $text }
    if ($text -eq "idle") {
        $lyrRate = Get-LyricsRateLine
        if ($lyrRate) { return $lyrRate }
    }
    return $text
}

function Update-MicMark {
    if (-not $script:micRail) { return }
    try {
        $prevHot = $script:micHot
        $st = [MicDesk]::State()
        $script:micHot = ($st[1] -gt 0)
        if ($st[0] -eq 0) {
            $script:micRail.ForeColor = $mute
            $script:micTip.SetToolTip($script:micRail, "Voice Assistant (No mic detected) — click to open")
        } elseif ($script:micHot) {
            $script:micRail.ForeColor = [System.Drawing.Color]::FromArgb(76, 217, 100)
            $script:micTip.SetToolTip($script:micRail, "Voice Assistant (Mic LIVE in Windows) — click to open")
        } else {
            $script:micRail.ForeColor = $teal
            $script:micTip.SetToolTip($script:micRail, "Voice Assistant (Mic MUTED in Windows) — click to open")
        }
        if ($prevHot -ne $script:micHot -and $pageVoice -and $pageVoice.Visible -and -not $script:voiceRefreshingState) {
            Refresh-VoicePageState
        }
    } catch {
        $script:micRail.ForeColor = $mute
        $script:micTip.SetToolTip($script:micRail, "Voice Assistant — click to open")
    }
}

function Get-ModelLine {
    if (Test-Port 8871) {
        try {
            $r = Invoke-RestMethod http://127.0.0.1:8871/health -TimeoutSec 2
            $id = Split-Path -Leaf ([string]$r.weights)
            if ([string]::IsNullOrWhiteSpace($id)) { $id = "Qwen-Image-2.1" }
            return "$id  :8871"
        } catch { return "8871 up, health unread" }
    }
    if (-not (Test-Port 8888)) { return "No model: :8888 / :8871 down" }
    try {
        $r = Invoke-RestMethod http://127.0.0.1:8888/v1/models -TimeoutSec 2
        $id = $r.data[0].id
        $n = $r.data[0].max_model_len
        return "$id  ctx=$n"
    } catch { return "8888 up, models unread" }
}

function Get-LibrespotLine {
    $exe = "C:\Tools\librespot\bin\librespot.exe"
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='librespot.exe'" -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            $pidStr = [string]$procs[0].ProcessId
            if (Test-Port 57621) { return "up :57621 (PID $pidStr)" }
            return "up (PID $pidStr)"
        }
    } catch { return "status unread" }
    if (-not (Test-Path -LiteralPath $exe)) { return "not installed" }
    return "down"
}

function Get-WhisperLine {
    if (-not (Test-Port 8001)) { return "down" }
    try {
        $health = Invoke-RestMethod http://127.0.0.1:8001/health -TimeoutSec 2
        if ([string]$health.service -ne "voice" -or [string]$health.device -ne "cpu") { return "down (other)" }
        if ($health.components.ocr_cpu.state -eq "unready") {
            return "CPU up :8001 / OCR fail: $($health.components.ocr_cpu.detail)"
        }
        if ([string]$health.ocr -eq "qwen") { return "CPU up :8001 OCR=tower" }
        return "CPU up :8001"
    } catch { return "health unread" }
}

function Get-VoiceBridgeLine {
    if (-not (Test-Port 8089)) { return "down" }
    try {
        $health = Invoke-RestMethod http://127.0.0.1:8089/health -TimeoutSec 2
        if ([string]$health.service -ne "voice-assistant") { return "down (other)" }
        if ($health.bridge -and [bool]$health.bridge.connected) { return "up :8089 (Brave)" }
        return "up :8089 (waiting Brave)"
    } catch { return "health unread" }
}

function Get-HttpLine {
    if (-not (Test-Port 8000)) { return "down" }
    $proc = Get-PortListener 8000
    if (-not $proc) { return "down" }
    if ([string]$proc.CommandLine -match 'http\.server') { return "up :8000" }
    $name = [IO.Path]::GetFileName([string]$proc.ExecutablePath)
    if ([string]::IsNullOrWhiteSpace($name)) { return "down (other)" }
    return "down ($name)"
}

function Get-GpuLine {
    try {
        $raw = (& nvidia-smi --query-gpu=temperature.gpu,memory.used,memory.total,clocks.current.graphics,clocks.current.memory,fan.speed,power.draw --format=csv,noheader,nounits 2>$null |
            Select-Object -First 1)
        if ([string]::IsNullOrWhiteSpace($raw)) { return "GPU unread" }
        $p = @($raw.Trim() -split '\s*,\s*')
        if ($p.Count -lt 7) { return "GPU $($raw.Trim())" }
        $parts = [System.Collections.Generic.List[string]]::new()
        $temp = 0.0
        if ([double]::TryParse($p[0], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$temp)) {
            $parts.Add(("{0:0}{1}C" -f $temp, [char]0x00B0))
        }
        $used = 0.0; $tot = 0.0
        if ([double]::TryParse($p[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$used) -and
            [double]::TryParse($p[2], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$tot) -and $tot -gt 0) {
            $parts.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:0.0}/{1:0.0}G", ($used / 1024.0), ($tot / 1024.0)))
        }
        $gclk = 0.0; $mclk = 0.0
        if ([double]::TryParse($p[3], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$gclk) -and
            [double]::TryParse($p[4], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$mclk)) {
            $parts.Add(("{0:0}/{1:0} MHz" -f $gclk, $mclk))
        }
        $fan = 0.0
        if ([double]::TryParse($p[5], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$fan)) {
            $parts.Add(("{0:0}%" -f $fan))
        }
        $pwr = 0.0
        if ([double]::TryParse($p[6], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$pwr)) {
            $parts.Add(("{0:0}W" -f $pwr))
        }
        if ($parts.Count -eq 0) { return "GPU unread" }
        return "GPU " + ($parts -join " · ")
    } catch { return "GPU unread" }
}

function Format-DeskGpuStatusRow([string]$GpuText, [string]$RateText) {
    $g = if ([string]::IsNullOrWhiteSpace($GpuText)) { "unread" } else { $GpuText.Trim() }
    $r = if ([string]::IsNullOrWhiteSpace($RateText)) { "idle" } else { $RateText.Trim() }
    return "$g | $r"
}

function Get-ServiceWord([string]$Name) {
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { return "missing" }
    return $svc.Status.ToString().ToLower()
}

function Get-RustDeskLine {
    $word = Get-ServiceWord "RustDesk"
    if ($word -eq "running" -and (Test-Port 21118)) { return "up :21118" }
    if ($word -eq "missing") {
        try {
            if (@(Get-GodBrainRustDeskProcesses).Count -gt 0) { return "GUI only (no service)" }
            if (Get-GodBrainRustDeskExe) { return "service missing" }
        } catch { return "app status unread" }
    }
    return $word
}

function Get-SshLine {
    $word = Get-ServiceWord "sshd"
    if ($word -eq "running" -and (Test-Port 2222)) { return "up :2222" }
    return $word
}

function Get-TailscaleLine {
    $word = Get-ServiceWord "Tailscale"
    if ($word -ne "running") { return $word }
    $ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -like "100.*" } |
        Select-Object -First 1
    if ($ip) { return "up $($ip.IPAddress)" }
    return "running, no 100.x"
}

function Invoke-DeskTailscale([string[]]$Arguments) {
    $exe = Get-TailscaleExe
    if (-not $exe) { throw "Tailscale CLI is missing." }
    $info = [Diagnostics.ProcessStartInfo]::new($exe)
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw "Could not start the Tailscale CLI." }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(5000)) {
            $process.Kill()
            $null = $process.WaitForExit(3000)
            throw "Tailscale CLI timed out."
        }
        if (-not $stdout.Wait(1000) -or -not $stderr.Wait(1000)) {
            throw "Tailscale CLI output timed out."
        }
        $output = $stdout.GetAwaiter().GetResult().Trim()
        $errorText = $stderr.GetAwaiter().GetResult().Trim()
        if ($process.ExitCode -ne 0) { throw "Tailscale CLI failed (exit $($process.ExitCode)): $errorText" }
        if ($output.Length -gt 1048576) { throw "Tailscale CLI response exceeds its size limit." }
        return $output
    } finally { $process.Dispose() }
}

function Get-DeskServeMapping($Configuration) {
    if ($null -eq $Configuration) { $Configuration = [pscustomobject]@{} }
    # Parsed JSON primitives are PSObject-wrapped; check their underlying type.
    if ($Configuration.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Invalid Tailscale Serve configuration."
    }
    $empty = @($Configuration.PSObject.Properties).Count -eq 0
    if ($null -ne $Configuration.AllowFunnel) {
        if ($Configuration.AllowFunnel.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
            throw "Invalid Tailscale Funnel configuration."
        }
        foreach ($entry in $Configuration.AllowFunnel.PSObject.Properties) {
            if ($entry.Value -isnot [bool] -or $entry.Value) {
                return [pscustomobject]@{ Configured = $false; Empty = $false; Url = ""; Detail = "Funnel enabled or invalid; private Remote Dashboard required" }
            }
        }
    }
    foreach ($site in @($Configuration.Web.PSObject.Properties)) {
        $https = $Configuration.TCP.'443'.HTTPS
        if ($site.Name -match '^[A-Za-z0-9.-]+:443$' -and
            $https -is [bool] -and $https -and
            $site.Value.Handlers.'/'.Proxy -is [string] -and
            $site.Value.Handlers.'/'.Proxy -ceq "http://127.0.0.1:8085") {
            return [pscustomobject]@{
                Configured = $true; Empty = $false
                Url = "https://$($site.Name -replace ':443$', '')/"
                Detail = "HTTPS :443 -> :8085 (background)"
            }
        }
    }
    return [pscustomobject]@{
        Configured = $false; Empty = $empty; Url = ""
        Detail = $(if ($empty) { "Remote Dashboard not configured" } else { "Existing Serve mapping is not persistent private Remote Dashboard" })
    }
}

function Read-DeskServeMapping {
    $output = Invoke-DeskTailscale @("serve", "status", "--json")
    if ([string]::IsNullOrWhiteSpace($output)) { throw "Tailscale Serve response is empty." }
    $configuration = ConvertFrom-Json -InputObject $output -ErrorAction Stop -NoEnumerate
    return Get-DeskServeMapping $configuration
}

function Get-TailscaleServeLine {
    $word = Get-ServiceWord "Tailscale"
    if ($word -ne "running") { return "service $word" }
    try {
        $mapping = Read-DeskServeMapping
        if (-not $mapping.Configured) { return $mapping.Detail }
        $node = Invoke-DeskTailscale @("status", "--json") | ConvertFrom-Json -ErrorAction Stop
        if ($node.BackendState -ne "Running" -or $node.Self.Online -isnot [bool] -or -not $node.Self.Online) {
            return "Configured / tailnet offline"
        }
        if (-not (Test-Port 8085)) { return "HTTPS :443 -> :8085 (backend down)" }
        return $mapping.Detail
    } catch { return "Serve unread: $($_.Exception.Message)" }
}

function Start-DeskPhoneServe {
    $mapping = Read-DeskServeMapping
    if ($mapping.Configured) { return }
    if (-not $mapping.Empty) { throw "$($mapping.Detail). Existing Serve configuration was left unchanged." }
    $null = Invoke-DeskTailscale @("serve", "--bg", "--https=443", "http://127.0.0.1:8085")
    $mapping = Read-DeskServeMapping
    if (-not $mapping.Configured) { throw "Private background Remote Dashboard Serve did not become configured." }
}

function Get-WatchLine {
    $out = & schtasks.exe /Query /TN GodBrainWatch /FO LIST 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($out)) { return "missing" }
    if ($out -match "Disabled") { return "disabled" }
    if ($out -match "Running") { return "running" }
    return "enabled"
}

function Invoke-WatchTaskControl(
    [ValidateSet('ENABLE', 'DISABLE', 'RUN')][string]$Action,
    [ValidateSet('GodBrainWatch', 'GodBrainLogon')][string]$TaskName = 'GodBrainWatch'
) {
    if ($TaskName -eq 'GodBrainLogon' -and $Action -ne 'ENABLE') {
        throw 'Desk task control may only enable GodBrainLogon, never run or disable it.'
    }
    $wsudo = "C:\Tools\TeamM2\wsudo.exe"
    if (-not (Test-Path -LiteralPath $wsudo -PathType Leaf)) { throw "Need $wsudo for Watch task control." }
    $taskArgs = if ($Action -eq 'RUN') {
        @('/Run', '/TN', $TaskName)
    } else {
        @('/Change', '/TN', $TaskName, "/$Action")
    }
    $prefix = Join-Path ([IO.Path]::GetTempPath()) ("GodBrain-WatchControl-" + [guid]::NewGuid().ToString('N'))
    $stdout = "$prefix.out"
    $stderr = "$prefix.err"
    try {
        $process = Start-Process -FilePath $wsudo -ArgumentList (
            @('-A', '-w', "$env:SystemRoot\System32\schtasks.exe") + $taskArgs
        ) -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        $detail = ((([IO.File]::ReadAllText($stdout)) + "`n" + ([IO.File]::ReadAllText($stderr))) -replace
            '\x1b\[[0-9;]*[A-Za-z]', '').Trim()
        if ($process.ExitCode -ne 0) {
            throw "$TaskName task $Action failed (exit $($process.ExitCode)). $detail"
        }
    } finally {
        foreach ($file in @($stdout, $stderr)) {
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        }
    }
}

function Invoke-EnableDeskAfterCs2Core {
    try {
        Clear-GodBrainCs2Pause $Repo
        if (Test-GodBrainTaskExists 'GodBrainLogon') {
            Invoke-WatchTaskControl 'ENABLE' 'GodBrainLogon'
        }
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "CS2" }
    } catch {
        return [pscustomobject]@{ Succeeded = $false; Message = $_.Exception.Message; Title = "CS2" }
    }
}

function Invoke-WatchTaskCore([ValidateSet('ENABLE', 'DISABLE')][string]$Action) {
    if ($Action -eq "ENABLE") {
        $resume = Invoke-EnableDeskAfterCs2Core
        if (-not $resume.Succeeded) { return $resume }
    }
    try {
        Invoke-WatchTaskControl $Action
    } catch {
        return [pscustomobject]@{ Succeeded = $false; Message = $_.Exception.Message; Title = "AFK Watch" }
    }
    $text = if ($Action -eq "ENABLE") { "off" } else { "on" }
    Set-Content -LiteralPath (Join-Path $Repo "logs\afk-pause.txt") -Value $text
    if ($Action -eq "ENABLE") {
        try {
            Invoke-WatchTaskControl 'RUN'
        } catch {
            return [pscustomobject]@{
                Succeeded = $false
                Message = "Watch enabled, but the immediate AFK tick could not start. $($_.Exception.Message)"
                Title = "AFK Watch"
            }
        }
    }
    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "AFK Watch" }
}

function Set-WatchTask([ValidateSet('ENABLE', 'DISABLE')][string]$Action) {
    $res = Invoke-WatchTaskCore $Action
    if ($res.Message) {
        [System.Windows.Forms.MessageBox]::Show($res.Message, $res.Title)
    }
    Update-Status
}

function Enable-DeskAfterCs2 {
    $res = Invoke-EnableDeskAfterCs2Core
    if (-not $res.Succeeded) {
        [System.Windows.Forms.MessageBox]::Show($res.Message, $res.Title)
        return $false
    }
    return $true
}

function Invoke-TailscaleDeskStartCore {
    $svc = Invoke-HostServiceCore "Tailscale" "start"
    if ($svc.Message) { return $svc }
    if ((Get-ServiceWord "Tailscale") -ne "running") {
        return [pscustomobject]@{ Succeeded = $false; Message = ""; Title = "Tailscale" }
    }
    try {
        Set-TailscaleForCs2 $true
        Start-DeskPhoneServe
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Tailscale" }
    } catch {
        return [pscustomobject]@{ Succeeded = $false; Message = $_.Exception.Message; Title = "Tailscale" }
    }
}

function Start-TailscaleDesk {
    Set-HostService "Tailscale" "start"
    if ((Get-ServiceWord "Tailscale") -ne "running") { return }
    try {
        Set-TailscaleForCs2 $true
        Start-DeskPhoneServe
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "Tailscale")
    }
    Update-Status
}

function Invoke-HostServiceCore([string]$Name, [string]$Action) {
    $hold = switch ($Name) {
        "Tailscale" { "tailscale" }
        "RustDesk" { "rustdesk" }
        "MongoDB" { "mongo" }
    }
    if ($Name -eq "RustDesk" -and $Action -eq "stop" -and
        -not (Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue)) {
        try {
            Set-DeskPause "rustdesk"
            Stop-GodBrainRustDeskApp
            return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "RustDesk" }
        } catch {
            return [pscustomobject]@{ Succeeded = $false; Message = $_.Exception.Message; Title = "RustDesk" }
        }
    }
    if ($Action -eq "start" -and $Name -ne "RustDesk" -and (Get-ServiceWord $Name) -eq "running") {
        if ($hold) { Set-Content -LiteralPath (Join-Path $Repo "logs\$hold-pause.txt") -Value "off" }
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = $Name }
    }
    $wsudo = "C:\Tools\TeamM2\wsudo.exe"
    if (-not (Test-Path -LiteralPath $wsudo)) {
        return [pscustomobject]@{ Succeeded = $false; Message = "Need $wsudo to $Action $Name"; Title = $Name }
    }
    if ($hold -and $Action -eq "stop") { Set-DeskPause $hold }
    $requested = [DateTimeOffset]::UtcNow
    $arguments = if ($Name -eq "RustDesk" -and $Action -eq "start") {
        $launcher = Join-Path $Repo "scripts\Start-RustDesk.ps1"
        @("-A", "-w", "C:\pwsh\pwsh.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-File", "`"$launcher`"")
    } else {
        @("-A", "-w", "sc.exe", $Action, $Name)
    }
    $proc = Start-Process -FilePath $wsudo -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
    $alreadyInTargetState = ($Name -ne "RustDesk") -and (
        ($Action -eq "start" -and $proc.ExitCode -eq 1056) -or
        ($Action -eq "stop" -and $proc.ExitCode -eq 1062)
    )
    if ($proc.ExitCode -ne 0 -and -not $alreadyInTargetState) {
        $message = "Could not $Action $Name (exit $($proc.ExitCode))."
        if ($Name -eq "RustDesk" -and $Action -eq "start") {
            $receiptPath = Join-Path $Repo "logs\last-rustdesk-start.json"
            try {
                if ((Test-Path -LiteralPath $receiptPath) -and (Get-Item -LiteralPath $receiptPath).Length -le 32768) {
                    $receipt = Get-Content -Raw -LiteralPath $receiptPath | ConvertFrom-Json
                    if ($receipt.status -eq "failed" -and [DateTimeOffset]$receipt.at -ge $requested) {
                        $message += "`n$($receipt.message)"
                    }
                }
            } catch {
                $message += "`nCould not read the RustDesk launch receipt: $($_.Exception.Message)"
            }
        }
        return [pscustomobject]@{ Succeeded = $false; Message = $message; Title = $Name }
    } elseif ($hold -and $Action -eq "start") {
        Set-Content -LiteralPath (Join-Path $Repo "logs\$hold-pause.txt") -Value "off"
    }
    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = $Name }
}

function Set-HostService([string]$Name, [string]$Action) {
    $res = Invoke-HostServiceCore $Name $Action
    if ($res.Message) {
        [System.Windows.Forms.MessageBox]::Show($res.Message, $res.Title)
    }
    Update-Status
}

function Test-DeskPause([string]$Name) {
    $path = Join-Path $Repo "logs\$Name-pause.txt"
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    return ((Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue).Trim() -eq "on")
}

function Set-DeskPause([string]$Name) {
    $dir = Join-Path $Repo "logs"
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir | Out-Null
    }
    Set-Content -LiteralPath (Join-Path $dir "$Name-pause.txt") -Value "on" -NoNewline
}

function Confirm-Stop([string]$Text, [string]$Title) {
    $ask = [System.Windows.Forms.MessageBox]::Show(
        $Text, $Title, [System.Windows.Forms.MessageBoxButtons]::YesNo)
    return $ask -eq [System.Windows.Forms.DialogResult]::Yes
}

function Get-PortListener([int]$Port) {
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $conn) { return $null }
    return Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f [int]$conn.OwningProcess) -ErrorAction SilentlyContinue
}

function Open-DeskListenerProcess([uint32]$ProcessId) {
    Initialize-GodBrainAirPlayWindow
    return [GodBrain.AirPlayProcessHandle]::Open($ProcessId)
}

function Invoke-StopOwnedListenerCore([int]$Port, [string]$Needle, [string]$Label) {
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $conn) {
        return [pscustomobject]@{ Succeeded = $false; Message = "$Label is already down."; Title = $Label }
    }
    $handle = $null
    try {
        $handle = Open-DeskListenerProcess ([uint32]$conn.OwningProcess)
        $image = [IO.Path]::GetFullPath($handle.ExecutablePath)
        $root = [IO.Path]::GetFullPath($Repo).TrimEnd('\') + '\'
        if ([IO.Path]::GetFileName($image) -ine $Needle -or
            -not $image.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{
                Succeeded = $false
                Message = "$Label on :$Port is not the GodBrain process. Leaving it alone.`n$image"
                Title = $Label
            }
        }
        Set-DeskPause ($Label.ToLowerInvariant())
        Stop-Process -Id ([int]$conn.OwningProcess) -Force -ErrorAction Stop
        if (-not $handle.WaitForExit(3000)) { throw "$Label did not exit within three seconds." }
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = $Label }
    } catch {
        $failure = $_.Exception.GetBaseException()
        $detail = $failure.Message
        if ($failure -is [ComponentModel.Win32Exception] -and $failure.NativeErrorCode -eq 5) {
            $detail = "Windows denied process access. The listener may be elevated; use Command Center at matching privilege to stop it."
        }
        return [pscustomobject]@{
            Succeeded = $false
            Message = "$Label stop failed for PID $($conn.OwningProcess) on :${Port}: $detail`nNo other process was targeted."
            Title = $Label
        }
    } finally {
        if ($handle) { $handle.Dispose() }
    }
}

function Stop-OwnedListener([int]$Port, [string]$Needle, [string]$Label) {
    $res = Invoke-StopOwnedListenerCore $Port $Needle $Label
    if ($res.Message) {
        $null = [System.Windows.Forms.MessageBox]::Show($res.Message)
    }
    return [bool]$res.Succeeded
}

function Invoke-StopGymCore {
    $stopped = $false
    $parents = @(Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*Invoke-FrontendGym.ps1*" -and $_.CommandLine -like ("*{0}*" -f $Repo) })
    foreach ($parent in $parents) {
        $kids = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId = {0}" -f [int]$parent.ProcessId) -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -like "*gym.mjs*" })
        foreach ($kid in $kids) {
            Stop-Process -Id $kid.ProcessId -Force -ErrorAction SilentlyContinue
            $stopped = $true
        }
        Stop-Process -Id $parent.ProcessId -Force -ErrorAction SilentlyContinue
        $stopped = $true
    }
    $listen = Get-PortListener 4177
    if ($listen -and $listen.CommandLine -like "*gym.mjs*" -and $listen.CommandLine -like ("*{0}*" -f $Repo)) {
        Stop-Process -Id $listen.ProcessId -Force -ErrorAction SilentlyContinue
        $stopped = $true
    }
    return [pscustomobject]@{
        Succeeded = $stopped
        Message = $(if (-not $stopped) { "Gym is already down." } else { "" })
        Title = "Gym"
    }
}

function Stop-GymDashboard {
    $res = Invoke-StopGymCore
    if ($res.Message) {
        [System.Windows.Forms.MessageBox]::Show($res.Message)
    }
    Update-Status
}

function Invoke-StopMouthHoldCore {
    if (Get-Command Set-GodBrainMouthPaused -ErrorAction SilentlyContinue) {
        Set-GodBrainMouthPaused -RepoRoot $Repo -On $true
    } else {
        Set-DeskPause "mouth"
    }
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction Stop)) {
        if ($process.Name -eq "llama-server.exe" -and
            $process.CommandLine -match '(?:^|\s)--port(?:\s+|=)8000(?:\s|$)') {
            Stop-Cs2OwnedProcess $process
        }
    }
    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Legacy llama :8000" }
}

function Invoke-StopModel8888Core {
    if (Stop-DeskQfnLauncher) {
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Model" }
    }
    & $Pwsh -NoProfile -File $StopModel
    $msg = if ($LASTEXITCODE -ne 0) { "Model stop exited with code $LASTEXITCODE." } else { "" }
    return [pscustomobject]@{ Succeeded = ($LASTEXITCODE -eq 0); Message = $msg; Title = "Model" }
}

function Invoke-StopImage8871Core {
    $image = Get-PortListener 8871
    if (-not $image) {
        return [pscustomobject]@{ Succeeded = $false; Message = "Qwen-Image-2.1 is already down."; Title = "Model" }
    }
    $blob = "{0} {1}" -f $image.ExecutablePath, $image.CommandLine
    if ($blob -notlike "*qwen_image_server.py*" -or $blob -notlike "*$Repo*") {
        return [pscustomobject]@{
            Succeeded = $false
            Message = "Something else is on :8871. Leaving it alone.`n$($image.ExecutablePath)"
            Title = "Model"
        }
    }
    $parentId = [int]$image.ParentProcessId
    Stop-Cs2OwnedProcess $image
    $parent = Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f $parentId) -ErrorAction SilentlyContinue
    if ($parent -and $parent.CommandLine -like "*Start-QwenImage.ps1*") {
        Stop-Cs2OwnedProcess $parent
    }
    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Model" }
}

function Invoke-LyricsLockCore([string]$Name, [string]$Artist, [string]$Album) {
    $log = Join-Path $env:TEMP "desk-lyrics-lock.log"
    $err = Join-Path $env:TEMP "desk-lyrics-lock.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @("-NoProfile", "-File", $Lyrics, "-Name", $Name, "-AcceptDraft")
    if ($Artist) { $args += @("-Artist", $Artist) }
    if ($Album) { $args += @("-Album", $Album) }
    $proc = Start-Process -FilePath $Pwsh -ArgumentList $args -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden -Wait -PassThru
    $msg = ""
    if (Test-Path $log) { $msg = (Get-Content -LiteralPath $log -Raw) }
    if ($proc.ExitCode -ne 0 -and (Test-Path $err)) { $msg = (Get-Content -LiteralPath $err -Raw) }
    if (-not $msg) { $msg = "Lock in finished." }
    return [pscustomobject]@{ Succeeded = ($proc.ExitCode -eq 0); Message = $msg.Trim(); Title = "Lock in" }
}

function Get-Cs2DeskLine {
    if (-not (Get-Command Test-Cs2Running -ErrorAction SilentlyContinue)) { return "unread" }
    if (Test-Cs2Running) { return "running" }
    if (Test-GodBrainColiShouldSleep $Repo) { return "paused (manual resume)" }
    return "idle"
}

function Test-GenerateBusy {
    try {
        if (Test-DeskReviewBusy) { return $true }
        $st = Invoke-RestMethod -TimeoutSec 2 -Uri "http://127.0.0.1:8083/api/status"
        if ($st.generate_busy) { return $true }
        if ($st.coli -and $st.coli.busy) { return $true }
        return $false
    } catch {
        return $null
    }
}

function ConvertTo-LyricSlug([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    $t = $Text.Trim().Replace(" ", "_")
    $t = [regex]::Replace($t, "[^\w\-]+", "_")
    return $t.Trim("_-".ToCharArray())
}

function Get-LyricsSelectedTrack {
    if (-not $script:lyrList -or -not $script:LyricsTracks) { return $null }
    $idx = $script:lyrList.SelectedIndex
    if ($idx -lt 0 -or $idx -ge $script:LyricsTracks.Count) { return $null }
    $t = $script:LyricsTracks[$idx]
    $curArtist = if ($script:lyrArtist) { [string]$script:lyrArtist.Text } else { "" }
    $curAlbum = if ($script:lyrAlbum) { [string]$script:lyrAlbum.Text } else { "" }
    $curTrack = if ($script:lyrTrack) { [string]$script:lyrTrack.Text } else { "" }
    if ($curArtist -eq $t.Artist -and $curAlbum -eq $t.Album -and ($curTrack -eq $t.Name -or $curTrack -eq $t.DirName)) {
        return $t
    }
    return $null
}

function Get-LyricsStatePath {
    $root = if ($script:LyricsRoot) { $script:LyricsRoot } else { "C:\nvme\stt\lyrics" }
    $parts = @()
    foreach ($bit in @($script:lyrArtist.Text, $script:lyrAlbum.Text, $script:lyrTrack.Text)) {
        $s = ConvertTo-LyricSlug $bit
        if ($s) { $parts += $s }
    }
    $computed = $null
    if ($parts.Count -gt 0) {
        $dir = $root
        foreach ($p in $parts) { $dir = Join-Path $dir $p }
        $computed = Join-Path $dir "state.json"
        if (Test-Path -LiteralPath $computed) { return $computed }
    }
    $selected = Get-LyricsSelectedTrack
    if ($selected -and $selected.StatePath -and (Test-Path -LiteralPath $selected.StatePath)) {
        return $selected.StatePath
    }
    return $computed
}

function Get-LyricsTrackCliName {
    $selected = Get-LyricsSelectedTrack
    if ($selected -and $selected.DirName -and $selected.StatePath -and (Test-Path -LiteralPath $selected.StatePath)) {
        $root = if ($script:LyricsRoot) { $script:LyricsRoot } else { "C:\nvme\stt\lyrics" }
        $parts = @()
        foreach ($bit in @($script:lyrArtist.Text, $script:lyrAlbum.Text, $script:lyrTrack.Text)) {
            $s = ConvertTo-LyricSlug $bit
            if ($s) { $parts += $s }
        }
        $computed = $null
        if ($parts.Count -gt 0) {
            $dir = $root
            foreach ($p in $parts) { $dir = Join-Path $dir $p }
            $computed = Join-Path $dir "state.json"
        }
        if (-not $computed -or -not (Test-Path -LiteralPath $computed)) {
            return [string]$selected.DirName
        }
    }
    return [string]$script:lyrTrack.Text
}

function Get-DeskStatus {
    $script:listeningPortsCache = Get-DeskListeningPorts
    try {
        $mouth = "legacy llama :8000 hold unread"
        $mf = Join-Path $Repo "logs\mouth-pause.txt"
        if (Test-Path $mf) { $mouth = "legacy llama :8000 hold $((Get-Content $mf -Raw).Trim())" }
        $cs2 = "CS2 $(Get-Cs2DeskLine)"
        $gym = if (Test-Port 4177) { "gym :4177 up" } else { "gym :4177 down" }
        $kernel = if (Test-Port 8083) { "kernel :8083 up" } else { "kernel :8083 down" }
        $rag = if (Test-Port 8084) { "RAG :8084 up" } else { "RAG :8084 down" }
        $mongo = if (Test-Port 27017) { "Mongo :27017 up" } else { "Mongo :27017 down" }
        @(
            (Get-ModelLine)
            ("Whisper {0}" -f (Get-WhisperLine))
            $kernel
            $rag
            $mongo
            $gym
            $cs2
            $mouth
            (Get-GpuLine)
            ("web {0}" -f (Get-HttpLine))
            ("Tailscale {0}" -f (Get-TailscaleLine))
            ("Serve {0}" -f (Get-TailscaleServeLine))
            ("AirPlay {0}" -f (Get-GodBrainAirPlayLine))
            ("ClipShare {0}" -f (Get-GodBrainClipShareLine))
        ) -join "`r`n"
    } finally { $script:listeningPortsCache = $null }
}

function Get-DeskSnapshot {
    $script:listeningPortsCache = Get-DeskListeningPorts
    try {
        $mouth = if (Get-Command Test-GodBrainMouthPaused -ErrorAction SilentlyContinue) {
            if (Test-GodBrainMouthPaused $Repo) { "hold on" } else { "hold off" }
        } else { "unread" }
        $tokLine = Get-TokLine
        $gpuText = (Get-GpuLine) -replace "^GPU ", ""
        $rows = [ordered]@{
            Model = Get-ModelLine
            Tok = $tokLine
            Kernel = $(if (Test-Port 8083) { "up" } elseif (Test-DeskPause "kernel") { "paused" } else { "down" })
            Rag = $(if (Test-Port 8084) { "up" } elseif (Test-DeskPause "rag") { "paused" } else { "down" })
            Mongo = $(if (Test-Port 27017) { "up" } else { "down" })
            Gym = $(if (Test-Port 4177) { "up" } else { "down" })
            Cs2 = Get-Cs2DeskLine
            Mouth = $mouth
            Gpu = Format-DeskGpuStatusRow $gpuText $tokLine
            Rust = Get-RustDeskLine
            Ssh = Get-SshLine
            Tail = Get-TailscaleLine
            Serve = Get-TailscaleServeLine
            Watch = Get-WatchLine
            Web = Get-HttpLine
            Librespot = Get-LibrespotLine
            Whisper = Get-WhisperLine
            VoiceBridge = Get-VoiceBridgeLine
            AirPlay = Get-GodBrainAirPlayLine
            ClipShare = Get-GodBrainClipShareLine
            Csda = Get-GodBrainCsdaLine
        }
        $modelConfig = "Live context/MTP unavailable"
        try {
            if (Test-Port 8888) {
                $health = Invoke-RestMethod "http://127.0.0.1:8888/health" -TimeoutSec 2
                $draft = if ($health.drafting.mode -eq "none") { "off" } else { "$($health.drafting.mode)/$($health.drafting.num_draft_tokens)" }
                $modelConfig = "Live: ctx=$($health.context_length)  KV=$($health.cache_quant)  draft=$draft  vision=$($health.vision)"
            } elseif (Test-Port 8871) { $modelConfig = "Live: image diffusion; no token context/MTP" }
            else {
                $modelConfig = "Live: text/image model down"
                $launch = Read-DeskQfnLaunchStatus
                if ($launch) {
                    $modelConfig = "Last QFN launch ($($launch.state)): $($launch.message)"
                    if ($launch.state -eq "failed") { $rows.Model = "Qwen3.8-Flash-Next failed (see Model)" }
                    elseif ($launch.state -in @("checking", "loading")) { $rows.Model = "Qwen3.8-Flash-Next $($launch.state)" }
                }
            }
        } catch { $modelConfig = "Live context/MTP unread: $($_.Exception.Message)" }
        [pscustomobject]@{ Rows = [pscustomobject]$rows; TokenSample = $script:tokSample; ModelConfig = $modelConfig }
    } finally { $script:listeningPortsCache = $null }
}

function Get-DeskJailRoots {
    @(
        $env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:ProgramData,
        ${env:ProgramFiles}, ${env:ProgramFiles(x86)}, "C:\Tools", "C:\Temp\GitHub",
        $Repo
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}
function ConvertTo-DeskAskPath([string]$Path) {
    $p = $Path.Trim().Trim('"', "'")
    if ([string]::IsNullOrWhiteSpace($p)) { return "" }
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $Repo $p }
    return [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($p))
}
function Test-DeskGrantedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $true }
    $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path.Trim()))
    foreach ($root in Get-DeskJailRoots) {
        $r = [IO.Path]::GetFullPath($root).TrimEnd("\")
        if ($full.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($full.StartsWith($r + "\", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}
function Test-DeskPathToken([string]$Text) {
    return $Text -match '(?i)(?:[a-z]:[\\/]|%[A-Za-z0-9_()]+%\\)'
}

function Read-DeskGrantedBytes([string]$Path, [long]$Maximum, [string]$Kind) {
    if (-not ("DeskImagePath" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public static class DeskImagePath {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  private static extern uint GetFinalPathNameByHandle(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
  public static string Resolve(SafeFileHandle handle) {
    var path = new StringBuilder(32768);
    uint size = GetFinalPathNameByHandle(handle, path, (uint)path.Capacity, 0);
    if (size == 0 || size >= path.Capacity) throw new Win32Exception(Marshal.GetLastWin32Error());
    string result = path.ToString();
    return result.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase) ? @"\\" + result.Substring(8)
      : result.StartsWith(@"\\?\", StringComparison.Ordinal) ? result.Substring(4) : result;
  }
}
"@
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        $finalPath = [DeskImagePath]::Resolve($stream.SafeFileHandle)
        if (-not (Test-DeskGrantedPath $finalPath)) { throw "$Kind resolves outside the kernel file jail." }
        if ($stream.Length -lt 1 -or $stream.Length -gt $Maximum) { throw "$Kind input must be between 1 byte and $Maximum bytes." }
        $memory = [IO.MemoryStream]::new()
        try {
            $buffer = [byte[]]::new(81920)
            while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if ($memory.Length + $read -gt $Maximum) { throw "$Kind input exceeds $Maximum bytes." }
                $memory.Write($buffer, 0, $read)
            }
            return ,$memory.ToArray()
        } finally { $memory.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-DeskImagePayload([string]$Path) {
    return [Convert]::ToBase64String((Read-DeskGrantedBytes $Path 10MB "Image"))
}

function Wait-DeskImageResult([string]$RequestId) {
    $deadline = [datetime]::UtcNow.AddHours(2)
    $failures = 0
    while ([datetime]::UtcNow -lt $deadline) {
        try {
            $job = Invoke-RestMethod "http://127.0.0.1:8871/v1/images/jobs/$RequestId" -TimeoutSec 15
            $failures = 0
        } catch {
            $failures++
            if ($failures -ge 6) {
                throw "Cannot read image request $RequestId after six attempts. It may still be generating; it was not resubmitted. $($_.Exception.Message)"
            }
            Start-Sleep -Seconds 2
            continue
        }
        if ($job.request_id -cne $RequestId) { throw "Image server returned a different request ID." }
        switch ([string]$job.status) {
            "done" {
                if (-not $job.result.path) { throw "Completed image request has no saved path." }
                if ($job.cleanup_error) {
                    $job.result | Add-Member -NotePropertyName cleanup_error -NotePropertyValue $job.cleanup_error -Force
                }
                return $job.result
            }
            "failed" { throw "Image generation failed: $($job.error)" }
            "running" { Start-Sleep -Seconds 2 }
            default { throw "Image server returned an invalid request state." }
        }
    }
    throw "Image request $RequestId exceeded the two-hour wait. It was not cancelled or resubmitted; outputs are saved under C:\nvme\godbrain-sites\qwen-image."
}

function Test-DeskWriteSlash([string]$Text) {
    $trimmed = $Text.Trim()
    if ($trimmed -match '^(?i)/(?:verify|reject)\b') { return $true }
    if ($trimmed -match '^(?i)/yolo\s+(\S+)') {
        return $Matches[1] -notmatch '^(?i)(?:status|\?)$'
    }
    return $false
}

function Test-DeskNeedsCompleteReview([string]$Path, [string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (Test-DeskVisionImage $Path) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $Path).Length -le 128KB) { return $false }
    return $Text -notmatch '(?i)(?:^|\s)/edit\b|\b(?:fix|patch|rewrite|implement)\b'
}

function Test-DeskVisionImage([string]$Path) {
    return $Path -match '\.(?i:jpg|jpeg|png|webp|gif|bmp)$'
}

function Get-DeskAttachmentPaths([object[]]$Paths) {
    $result = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($value in $Paths) {
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw "Each attachment needs a file path." }
        $path = ConvertTo-DeskAskPath $value
        if (-not (Test-DeskGrantedPath $path)) { throw "Attachment is outside the kernel file jail: $path" }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Attachment is not a readable file: $path" }
        if ($seen.Add($path)) { $result.Add($path) }
    }
    if ($result.Count -gt 8) { throw "Attach at most eight files per analysis." }
    return ,$result.ToArray()
}

function Invoke-DeskVisionAsk([string]$Path, [string]$Text,
    [ValidateSet("answer", "research", "fix")][string]$Mode = "answer") {
    if (-not (Test-Port 8888)) {
        throw "The vision tower is down. On the model page, check Vision tower for the 27B, then press Status Start."
    }
    $health = Invoke-RestMethod "http://127.0.0.1:8888/health" -TimeoutSec 3
    if (-not $health.vision) {
        throw "The model on :8888 is text-only. Stop it, check Vision tower, and start it again."
    }
    if ($health.busy) { throw "The model is already generating. Wait." }
    $models = Invoke-RestMethod "http://127.0.0.1:8888/v1/models" -TimeoutSec 3
    $model = [string]$models.data[0].id
    if ([string]::IsNullOrWhiteSpace($Text)) { $Text = "Describe this image." }
    $operatorText = $Text
    $memory = $null
    if ($Mode -ne "answer" -and $Text -notmatch '^\s*(?i)no tools\b') {
        $memory = Get-GodBrainSharedContext -Query $Text -ThreadId "desk"
        $Text = Add-GodBrainSharedContext $Text $memory
    }
    $mime = switch ([IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        ".png" { "image/png" }
        ".webp" { "image/webp" }
        ".gif" { "image/gif" }
        default { "image/jpeg" }
    }
    $encoded = Get-DeskImagePayload $Path
    $body = @{
        model = $model
        temperature = 0
        max_tokens = 2048
        tool_choice = "none"
        chat_template_kwargs = @{ enable_thinking = $false }
        messages = @(@{
            role = "user"
            content = @(
                @{ type = "text"; text = $Text }
                @{ type = "image_url"; image_url = @{ url = "data:${mime};base64,$encoded" } }
            )
        })
    } | ConvertTo-Json -Depth 8 -Compress
    $res = Invoke-RestMethod "http://127.0.0.1:8888/v1/chat/completions" -Method Post `
        -Body $body -ContentType "application/json; charset=utf-8" -TimeoutSec 180
    if ($res.error -or @($res.choices).Count -ne 1 -or $res.choices[0].finish_reason -cne "stop") {
        throw "The vision tower did not return one complete answer."
    }
    $choice = $res.choices[0].message
    $answer = $choice.content
    if ($choice.tool_calls -or $answer -isnot [string] -or [string]::IsNullOrWhiteSpace($answer)) {
        throw "The vision tower returned no plain-text answer."
    }
    if ($null -ne $memory) {
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Convert]::FromBase64String($encoded))).ToLowerInvariant()
        $null = Save-GodBrainWorkingTurn -Prompt $operatorText -Response $answer -ThreadId "desk" `
            -Sources @("$Path [vision_payload_sha256=$hash; source bytes not archived]")
    }
    return $answer.Trim()
}

function Format-DeskHttpError($ErrorRecord) {
    $base = $ErrorRecord.Exception.GetBaseException().Message
    $detail = if ($ErrorRecord.ErrorDetails) { [string]$ErrorRecord.ErrorDetails.Message } else { "" }
    if ([string]::IsNullOrWhiteSpace($detail)) { return $base }
    try {
        $parsed = $detail | ConvertFrom-Json -ErrorAction Stop
        if ($parsed.PSObject.Properties["response"] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.response)) {
            return "$($parsed.response) ($base)"
        }
        if ($parsed.PSObject.Properties["error"]) {
            $errVal = $parsed.error
            if ($errVal -is [string] -and -not [string]::IsNullOrWhiteSpace($errVal)) {
                return "$errVal ($base)"
            }
            if ($errVal -and $errVal.PSObject.Properties["message"] -and -not [string]::IsNullOrWhiteSpace([string]$errVal.message)) {
                return "$($errVal.message) ($base)"
            }
        }
    } catch {}
    $trimmed = $detail.Trim()
    if ($trimmed.Length -gt 600) { $trimmed = $trimmed.Substring(0, 600) + "..." }
    return "$base`r`n$trimmed"
}

function Invoke-DeskAsk($Request) {
    $text = [string]$Request.Message
    $mode = "research"
    if ($Request.PSObject.Properties["Mode"]) { $mode = ([string]$Request.Mode).ToLowerInvariant() }
    if ($mode -notin @("answer", "research", "fix")) { throw "Select Answer, Research or Fix mode." }
    if ($text -match '^\s*(?i)no tools\b') { $mode = "answer" }
    if ($text.Trim() -match '^(?i)/?index$' -and -not $Request.Path -and -not $Request.Attachments) {
        return (Update-GodBrainContextIndex).response
    }
    $yoloOrJudge = $text.Trim() -match '^(?i)/(?:yolo|verify|reject)\b'
    $path = ConvertTo-DeskAskPath ([string]$Request.Path)
    if ($path -and -not (Test-DeskGrantedPath $path)) { throw "That path is outside the kernel file jail ($path)." }
    if ($Request.Attachments) {
        if ($Request.Attachments -isnot [array]) { throw "Attachments must be a list of file paths." }
        if ($yoloOrJudge -or $text.Trim().StartsWith("/")) { throw "Remove attachments before sending a slash command." }
        if ($mode -eq "fix") { throw "Attachment analysis is read-only. Select Answer or Research; remove attachments for Fix." }
        if ($Request.ImageModel -or (Test-Port 8871)) { throw "Attachment analysis requires a text model, not Qwen-Image generation." }
        $paths = @($Request.Attachments)
        if ($path) {
            if (Test-Path -LiteralPath $path -PathType Leaf) { $paths = @($path) + $paths }
            elseif (-not (Test-Path -LiteralPath $path -PathType Container)) { throw "The optional scope path does not exist: $path" }
        }
        $paths = Get-DeskAttachmentPaths $paths
        $busy = Test-GenerateBusy
        if ($null -eq $busy) { throw "Kernel status is down, so Ask cannot tell if the GPU slot is free." }
        if ($busy) { throw "A generate is already running (one GPU slot). Wait." }
        return (Invoke-DeskAttachmentAnalysis $paths $text $mode)
    }
    if (-not $yoloOrJudge -and $path -and -not $Request.ImageModel -and -not (Test-Port 8871) -and (Test-DeskVisionImage $path)) {
        return (Invoke-DeskVisionAsk $path $text $mode)
    }
    $completeReview = -not $yoloOrJudge -and -not $Request.ImageModel -and (
        [bool]$Request.ReviewFile -or (Test-DeskNeedsCompleteReview $path $text))
    if ($completeReview -and ($Request.ImageModel -or (Test-Port 8871))) {
        throw "Complete-source review requires a text model, not image diffusion."
    }
    if ($Request.ImageModel -or (Test-Port 8871)) {
        if ([string]::IsNullOrWhiteSpace($text)) { throw "Enter an image generation or edit prompt." }
        if (-not (Test-Port 8871)) { throw "Qwen-Image-2.1 is down on :8871. Start it from Status Model first." }
        if (Test-Port 8888) { throw "Both image and text models are listening. Stop the other model first (one GPU slot)." }
        $health = Invoke-RestMethod "http://127.0.0.1:8871/health" -TimeoutSec 3
        if (-not $health.ready) { throw "Qwen-Image-2.1 is not ready." }
        if ($health.busy) { throw "Qwen-Image-2.1 is already generating. Wait." }
        $requestId = [guid]::NewGuid().ToString("N")
        $payload = @{ prompt = $text; async = $true; request_id = $requestId }
        if ($path) { $payload.image_base64 = Get-DeskImagePayload $path }
        $body = $payload | ConvertTo-Json -Compress
        try {
            $res = Invoke-RestMethod "http://127.0.0.1:8871/v1/images/generations" -Method Post `
                -Body $body -ContentType "application/json; charset=utf-8" -TimeoutSec 15
        } catch {
            $submissionError = $_.Exception.Message
            try { $accepted = Invoke-RestMethod "http://127.0.0.1:8871/v1/images/jobs/$requestId" -TimeoutSec 15 }
            catch { throw "Image submission failed; it was not retried. $submissionError" }
            if ($accepted.request_id -cne $requestId) { throw "Image submission returned a different request ID." }
            $res = @{ request_id = $requestId; status = "running" }
        }
        if ($res.error) { throw ([string]$res.error) }
        if ($res.request_id) {
            if ($res.request_id -cne $requestId) { throw "Image submission returned a different request ID." }
            $res = Wait-DeskImageResult $requestId
        }
        if (-not $res.path) { throw "Image server returned no saved image path." }
        $answer = "Image saved:`r`n$($res.path)`r`n$($res.width)x$($res.height), $($res.steps) steps, seed $($res.seed)"
        if ($res.cleanup_error) { $answer += "`r`nWarning: model memory cleanup failed: $($res.cleanup_error)" }
        return $answer
    }
    if (-not $yoloOrJudge) {
        $busy = Test-GenerateBusy
        if ($null -eq $busy) { throw "Kernel status is down, so Ask cannot tell if the GPU slot is free." }
        if ($busy) { throw "A generate is already running (one GPU slot). Wait." }
    }
    if ($completeReview) { return (Invoke-DeskCodeReview $path $text $mode) }
    $writeSlash = Test-DeskWriteSlash $text
    if ($yoloOrJudge) {
        $text = $text.Trim()
    } elseif ($path) {
        if ([string]::IsNullOrWhiteSpace($text)) { $text = "Read this path and say what the file or folder is." }
        $text = if ($text -match '^\s*(?i)no tools\b') { "$text`n`nPath: $path" } else { "Path: $path`n`n$text" }
    }
    $getProp = {
        param($Obj, [string]$Key)
        if ($null -eq $Obj) { return $null }
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($Key)) { return $Obj[$Key] }
            return $null
        }
        if ($Obj.PSObject.Properties[$Key]) { return $Obj.$Key }
        return $null
    }
    $rawOperatorText = $text
    $isReply = [bool](& $getProp $Request "Reply")
    $priorSavedId = ""
    if ($isReply) {
        $priorPrompt = [string](& $getProp $Request "PriorPrompt")
        $priorReply = [string](& $getProp $Request "PriorReply")
        $savePrior = [bool](& $getProp $Request "SavePriorToMongo")
        if ($savePrior -and -not [string]::IsNullOrWhiteSpace($priorPrompt) -and -not [string]::IsNullOrWhiteSpace($priorReply) -and
            -not [string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
            $priorReceipt = Save-GodBrainWorkingTurn -Prompt $priorPrompt -Response $priorReply -ThreadId "desk"
            $priorRec = & $getProp $priorReceipt "record"
            $priorIdVal = & $getProp $priorRec "_id"
            if ($priorIdVal) { $priorSavedId = [string]$priorIdVal }
        }
        if (-not [string]::IsNullOrWhiteSpace($priorReply)) {
            $pClip = if ($priorPrompt.Length -gt 1200) { $priorPrompt.Substring(0, 1200) + "..." } else { $priorPrompt }
            $rClip = if ($priorReply.Length -gt 4000) { $priorReply.Substring(0, 4000) + "..." } else { $priorReply }
            if ($text -match '^\s*(?i)no tools\b') {
                $text = "no tools`nPrior turn (confirmed context):`nUser: $pClip`nAssistant: $rClip`n`nFollow-up:`n$text"
            } else {
                $text = "Prior turn (confirmed context):`nUser: $pClip`nAssistant: $rClip`n`nFollow-up:`n$text"
            }
        }
    }
    $body = @{ message = $text; tool_mode = $mode } | ConvertTo-Json -Compress
    $chat = @{
        Uri = "http://127.0.0.1:8083/api/chat"
        Method = "Post"
        Body = $body
        ContentType = "application/json; charset=utf-8"
        TimeoutSec = 600
    }
    if (-not [string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
        $chat.Headers = @{ Authorization = "Bearer " + $env:GODBRAIN_API_TOKEN }
    }
    $res = Invoke-RestMethod @chat
    if ($res.response) {
        $replyText = [string]$res.response
        $savedMongo = [bool](& $getProp $res "shared_saved")
        $savedIdVal = & $getProp $res "shared_record_id"
        $savedId = if ($savedMongo -and $savedIdVal) { [string]$savedIdVal } else { "" }
        if ($isReply -and -not $savedMongo -and -not [string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN) -and
            $replyText -notlike "Error:*") {
            $turnReceipt = Save-GodBrainWorkingTurn -Prompt $rawOperatorText -Response $replyText -ThreadId "desk"
            $turnRec = & $getProp $turnReceipt "record"
            $turnIdVal = & $getProp $turnRec "_id"
            if ($turnIdVal) {
                $savedMongo = $true
                $savedId = [string]$turnIdVal
            }
        }
        $memTag = if ($savedMongo) {
            if ($savedId) { "memory: Mongo $savedId" } else { "memory: Mongo discussion" }
        } else {
            "memory: local-only (last_oracle.json)"
        }
        if ($priorSavedId) { $memTag += " (prior saved: $priorSavedId)" }
        if ($res.request_receipt) {
            $receipt = $res.request_receipt
            $attempts = @($receipt.tool_attempts)
            $callCount = [int](($attempts | Measure-Object -Property requested_calls -Sum).Sum)
            $failedCount = @($attempts | Where-Object { $_.executor_ok -eq $false }).Count
            $omittedCount = @($attempts | Where-Object { $_.context_supplied -eq $false }).Count
            $names = @($attempts | ForEach-Object { $_.requested_tool_names } | Sort-Object -Unique)
            $notice = "Mode: $($receipt.tool_mode); model tool attempts: $callCount"
            if ($names.Count) { $notice += " ($($names -join ', '))" }
            if ($failedCount) { $notice += "; $failedCount failed attempt(s), evidence incomplete" }
            if ($omittedCount) { $notice += "; $omittedCount observation(s) omitted from model context" }
            $artifactRows = @($attempts | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.artifact_path) })
            if ($artifactRows.Count -gt 0) {
                $artNames = @($artifactRows | ForEach-Object { [System.IO.Path]::GetFileName([string]$_.artifact_path) })
                $notice += "; artifact(s): $($artNames -join ', ')"
            }
            $steeredRows = @($receipt.steered_notes | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
            if ($steeredRows.Count -gt 0) {
                $notice += "; steered: $($steeredRows.Count)"
            }
            if ($receipt.answer_retry) { $notice += "; answer retry: thinking off (saved preference unchanged)" }
            if ($receipt.telemetry) {
                $t = $receipt.telemetry
                $inv = [System.Globalization.CultureInfo]::InvariantCulture
                $tParts = [System.Collections.Generic.List[string]]::new()
                if ($t.usage_available -eq $true) {
                    $pTok = [int64]$t.prompt_tokens
                    $cTok = [int64]$t.completion_tokens
                    $pStr = if ($pTok -ge 1000) { [string]::Format($inv, "{0:F1}k", ($pTok / 1000.0)) } else { "$pTok" }
                    $tParts.Add("${pStr}->${cTok} tok")
                }
                if ($null -ne $t.wall_ms) {
                    $tParts.Add([string]::Format($inv, "{0:F2}s", ([int64]$t.wall_ms / 1000.0)))
                }
                if ($t.usage_available -eq $true -and [double]$t.tok_per_sec -gt 0) {
                    $tParts.Add([string]::Format($inv, "{0:F1} tok/s", [double]$t.tok_per_sec))
                }
                if ($callCount -gt 0 -and $null -ne $t.tool_wall_ms) {
                    $tParts.Add([string]::Format($inv, "tools {0:F2}s", ([int64]$t.tool_wall_ms / 1000.0)))
                }
                if ($tParts.Count -gt 0) { $notice += "; " + ($tParts -join " | ") }
            }
            $notice += "; $memTag"
            return "[$notice]`r`n`r`n$replyText"
        }
        if ($isReply -or $savedMongo) {
            return "[$memTag]`r`n`r`n$replyText"
        }
        return $replyText
    }
    if ($res.error) { throw ([string]$res.error) }
    throw "Kernel returned no chat response."
}

function Invoke-LibrespotCore([string]$Action) {
    $exe = "C:\Tools\librespot\bin\librespot.exe"
    $cacheDir = "C:\nvme\librespot-cache"
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='librespot.exe'" -ErrorAction SilentlyContinue)
    if ($Action -eq "stop") {
        if ($existing.Count -eq 0) {
            return [pscustomobject]@{ Succeeded = $true; Message = "librespot is already down."; Title = "librespot" }
        }
        $failed = @()
        foreach ($p in $existing) {
            $targetPid = [int]$p.ProcessId
            try { Stop-Process -Id $targetPid -Force -ErrorAction Stop }
            catch { $failed += "PID $targetPid ($($_.Exception.Message))" }
        }
        if ($failed.Count -gt 0) {
            throw ("Failed to stop librespot: " + ($failed -join "; ") + ". If started from an elevated shell, run 'spotify -Stop' from an elevated terminal first.")
        }
        Start-Sleep -Milliseconds 250
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "librespot" }
    }
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "librespot.exe not found at $exe"
    }
    if ($existing.Count -gt 0) {
        return [pscustomobject]@{ Succeeded = $true; Message = "librespot is already running (PID $($existing[0].ProcessId))."; Title = "librespot" }
    }
    [void][IO.Directory]::CreateDirectory($cacheDir)
    $wasapiSinkExe = Join-Path $Repo "godbrain_core\cpp_tools\wasapi-sink.exe"
    $lsArgs = @(
        "--name", "GodBrain",
        "--device-type", "computer",
        "--bitrate", "320"
    )
    if (Test-Path -LiteralPath $wasapiSinkExe) {
        $shellSink = "'" + ($wasapiSinkExe -replace "'", "'\''") + "' --format f32 --rate 44100 --channels 2"
        $lsArgs += @("--backend", "subprocess", "--format", "F32", "--device", $shellSink)
    } else {
        $lsArgs += @("--backend", "rodio")
    }
    $lsArgs += @(
        "--cache", $cacheDir,
        "--cache-size-limit", "2G",
        "--zeroconf-backend", "libmdns",
        "--zeroconf-port", "57621",
        "--autoplay", "off",
        "--enable-volume-normalisation",
        "--initial-volume", "100"
    )
    $eventCmd = Join-Path (Split-Path -Parent $exe) "librespot-event.cmd"
    if (Test-Path -LiteralPath $eventCmd) {
        $lsArgs += @("--onevent", $eventCmd)
    }
    $log = Join-Path $cacheDir "librespot.log"
    $err = Join-Path $cacheDir "librespot.err.log"
    $quotedLsArgs = ($lsArgs | ForEach-Object {
        $v = [string]$_
        if ([string]::IsNullOrEmpty($v) -or $v -match '[\s"]') {
            $esc = ($v -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
            "`"$esc`""
        } else { $v }
    }) -join ' '
    $p = Start-Process -FilePath $exe -ArgumentList $quotedLsArgs -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 400
    if ($p.HasExited -and $p.ExitCode -ne 0) {
        $detail = if (Test-Path -LiteralPath $err) { (Get-Content -LiteralPath $err -Tail 5 | Out-String).Trim() } else { "exit $($p.ExitCode)" }
        throw "librespot exited early: $detail"
    }
    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "librespot" }
}

function Invoke-DeskActionRequest($Request) {
    $kind = [string]$Request.Kind
    $title = if ($Request.Title) { [string]$Request.Title } else { "Command Center" }
    switch ($kind) {
        "service" {
            return Invoke-HostServiceCore ([string]$Request.Name) ([string]$Request.Action)
        }
        "tailscale_start" {
            return Invoke-TailscaleDeskStartCore
        }
        "watch" {
            return Invoke-WatchTaskCore ([string]$Request.Action)
        }
        "stop_listener" {
            return Invoke-StopOwnedListenerCore ([int]$Request.Port) ([string]$Request.Needle) ([string]$Request.Label)
        }
        "stop_mouth_hold" {
            return Invoke-StopMouthHoldCore
        }
        "check_stop_model_8888" {
            $busy = Test-GenerateBusy
            return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Model"; PromptStopModel8888 = $true; Busy = [bool]$busy }
        }
        "stop_model_8888" {
            return Invoke-StopModel8888Core
        }
        "stop_image_8871" {
            return Invoke-StopImage8871Core
        }
        "stop_gym" {
            return Invoke-StopGymCore
        }
        "lyrics_lock" {
            return Invoke-LyricsLockCore ([string]$Request.Name) ([string]$Request.Artist) ([string]$Request.Album)
        }
        "librespot" {
            return Invoke-LibrespotCore ([string]$Request.Action)
        }
        "game_launch" {
            $gameId = [string]$Request.GameId
            $catalog = @(Read-DeskGameCatalog -RepoRoot $Repo)
            $entry = $catalog | Where-Object { $_.id -ceq $gameId } | Select-Object -First 1
            if (-not $entry) { throw "Game not found in catalog: $gameId" }
            $settingsPath = Get-DeskGamesSettingsPath $Repo
            $saved = Read-DeskGameSettings $settingsPath
            $profile = Get-DeskGameEffectiveProfile -Game $entry -Profiles $saved.profiles
            if ($null -ne $Request.PauseGodBrain) { $profile.pause_godbrain = [bool]$Request.PauseGodBrain }
            if ($null -ne $Request.KeepTailscale) { $profile.keep_tailscale = [bool]$Request.KeepTailscale }
            if ($null -ne $Request.ExcludeCore0) { $profile.exclude_core0 = [bool]$Request.ExcludeCore0 }
            if ($Request.LaunchMode -in @("launcher", "direct")) { $profile.launch_mode = [string]$Request.LaunchMode }
            return Start-DeskGame -RepoRoot $Repo -Game $entry -Profile $profile
        }
        "release_gaming_hold" {
            return Invoke-EnableDeskAfterCs2Core
        }
        default { throw "Unsupported desk action: $kind" }
    }
}

if ($DeskActionRequest) {
    Invoke-DeskActionRequest $DeskActionRequest
    return
}

if ($ClipShareRequest) {
    Invoke-GodBrainClipShare -Action $ClipShareRequest
    return
}

if ($AirPlayRequest) {
    Invoke-GodBrainAirPlay -Action $AirPlayRequest
    return
}

if ($DisplayRequest) {
    Invoke-DisplayProfiles -Operation $DisplayRequest.Operation -Name $DisplayRequest.Name `
        -Hotkey $DisplayRequest.Hotkey -Overwrite:$DisplayRequest.Overwrite -RepoRoot $Repo
    return
}

if ($MonitorRequest) {
    $target = if ($MonitorRequest.PSObject.Properties["Target"] -and $MonitorRequest.Target) { [string]$MonitorRequest.Target } else { "dell" }
    Invoke-DeskMonitor -Control $MonitorRequest.Control -Value $MonitorRequest.Value -Target $target -RepoRoot $Repo `
        -ReuseSession:([bool]$MonitorRequest.ReuseSession)
    return
}

if ($AskRequest) {
    try {
        Invoke-DeskAsk $AskRequest
    } catch {
        throw (Format-DeskHttpError $_)
    }
    return
}

if ($StatusSnapshot) {
    Get-DeskSnapshot
    return
}

if ($Status) {
    Write-Output (Get-DeskStatus)
    exit 0
}

. (Join-Path $PSScriptRoot 'GodBrain-DeskShell.ps1')
if (-not $ControlPanelHost -and -not $CaptureView) {
    $options = @()
    if ($NewInstance) { $options += '--new-instance' }
    $null = Invoke-DeskShell launch $options
    return
}

if (-not $CaptureView -and -not $script:DeskUiSmoke) {
    if (-not $NewInstance) {
        $identity = Invoke-DeskShell info
        $script:deskLaunchMutex = [Threading.Mutex]::new($false, $identity.mutex_name)
        try { $script:deskLaunchLocked = $script:deskLaunchMutex.WaitOne(30000) }
        catch [Threading.AbandonedMutexException] { $script:deskLaunchLocked = $true }
        if (-not $script:deskLaunchLocked) { throw 'Another Desk launch did not finish within 30 seconds.' }
        if ((Invoke-DeskShell activate).status -ne 'absent') {
            $script:deskLaunchMutex.ReleaseMutex()
            $script:deskLaunchMutex.Dispose()
            return
        }
    }
    $script:deskShowEvent = [Threading.EventWaitHandle]::new($false,
        [Threading.EventResetMode]::AutoReset, "Local\GodBrain.Desk.Show.$PID")
}

if ([Threading.Thread]::CurrentThread.ApartmentState -ne "STA") {
    throw "The Command Center host requires an STA PowerShell process."
}

if (-not ("NcIn" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class NcIn {
  [DllImport("kernel32.dll", SetLastError=true)] public static extern bool FreeConsole();
  [DllImport("kernel32.dll", SetLastError=true)] public static extern bool AttachConsole(uint pid);
  [DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
  [DllImport("kernel32.dll", SetLastError=true)] public static extern bool WriteConsoleInput(IntPtr h, INPUT_RECORD[] r, uint n, out uint written);
  [StructLayout(LayoutKind.Explicit, Size=20)]
  public struct INPUT_RECORD {
    [FieldOffset(0)] public ushort EventType;
    [FieldOffset(4)] public uint KeyDown;
    [FieldOffset(8)] public ushort Repeat;
    [FieldOffset(10)] public ushort Vk;
    [FieldOffset(12)] public ushort Scan;
    [FieldOffset(14)] public ushort Char;
    [FieldOffset(16)] public uint Control;
  }
  public static bool ShiftP(uint pid) {
    FreeConsole();
    if (!AttachConsole(pid)) return false;
    var h = GetStdHandle(-10);
    var rec = new INPUT_RECORD[2];
    rec[0].EventType = 1; rec[0].KeyDown = 1; rec[0].Repeat = 1; rec[0].Vk = 0x50; rec[0].Char = 80; rec[0].Control = 0x10;
    rec[1].EventType = 1; rec[1].KeyDown = 0; rec[1].Repeat = 1; rec[1].Vk = 0x50; rec[1].Char = 80; rec[1].Control = 0x10;
    uint w;
    bool ok = WriteConsoleInput(h, rec, 2, out w);
    FreeConsole();
    return ok && w == 2;
  }
}
"@
}

function Start-Door([string]$File, [string[]]$Options = @()) {
    $info = [Diagnostics.ProcessStartInfo]::new($Pwsh)
    $info.UseShellExecute = $false
    $info.ArgumentList.Add("-NoProfile")
    $info.ArgumentList.Add("-File")
    $info.ArgumentList.Add($File)
    foreach ($opt in $Options) { $info.ArgumentList.Add([string]$opt) }
    [void][Diagnostics.Process]::Start($info)
}

function Stop-Door {
    $busy = Test-GenerateBusy
    if ($busy) {
        $ask = [System.Windows.Forms.MessageBox]::Show(
            "A generate is in flight on this GPU slot. Stop the model anyway?",
            "Stop",
            [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return $false }
    }
    [void](Stop-DeskQfnLauncher)
    & $Pwsh -NoProfile -File $StopModel
    if ($LASTEXITCODE -ne 0) { throw "The model stop failed; the replacement was not started." }
    $image = Get-PortListener 8871
    if ($image -and $image.CommandLine -like "*qwen_image_server.py*" -and $image.CommandLine -like "*$Repo*") {
        $parentId = [int]$image.ParentProcessId
        Stop-Process -Id $image.ProcessId -Force -ErrorAction SilentlyContinue
        $parent = Get-CimInstance Win32_Process -Filter ("ProcessId = {0}" -f $parentId) -ErrorAction SilentlyContinue
        if ($parent -and $parent.CommandLine -like "*Start-QwenImage.ps1*") {
            Stop-Process -Id $parent.ProcessId -Force -ErrorAction SilentlyContinue
        }
    }
    return $true
}

function Test-GymStarting {
    $hits = Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*Invoke-FrontendGym.ps1*" }
    return [bool]$hits
}

function Start-GymDashboard {
    if (-not (Enable-DeskAfterCs2)) { return }
    $gym = Join-Path $Repo "scripts\Invoke-FrontendGym.ps1"
    if (-not (Test-Path -LiteralPath $gym)) {
        [System.Windows.Forms.MessageBox]::Show("Missing $gym")
        return
    }
    if (Test-Port 4177) {
        Start-Process "http://127.0.0.1:4177/"
        return
    }
    if (Test-GymStarting) {
        [System.Windows.Forms.MessageBox]::Show("Gym is already starting. The dashboard comes up on :4177.")
        return
    }
    if (Test-GenerateBusy) {
        [System.Windows.Forms.MessageBox]::Show("A generate is already running. Wait, then start the gym.")
        return
    }
    $modelId = ""
    try { $modelId = [string](Invoke-RestMethod http://127.0.0.1:8888/v1/models -TimeoutSec 2).data[0].id } catch {}
    if ($modelId -eq "qwen3-vl-8b-exl3") {
        $ask = [System.Windows.Forms.MessageBox]::Show(
            "8B vision is on :8888. The gym uses that one slot. Start anyway?",
            "Start gym",
            [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    }
    Start-Process -FilePath $Pwsh -ArgumentList @(
        "-NoProfile", "-File", $gym, "-Continuous", "-RepoRoot", $Repo
    ) -WindowStyle Normal | Out-Null
    $note = "Gym window started. Dashboard: http://127.0.0.1:4177/"
    if (-not (Test-Port 8888)) {
        $note += "`n:8888 is down. Start 27B text and the gym will use it."
    }
    [System.Windows.Forms.MessageBox]::Show($note, "Start gym")
}

function Start-ClipScan {
    $scan = Join-Path $Repo "scripts\Scan-Cs2Deadtime.ps1"
    if (-not (Test-Path -LiteralPath $scan)) {
        [System.Windows.Forms.MessageBox]::Show("Missing $scan")
        return
    }
    $already = Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*Scan-Cs2Deadtime.ps1*" }
    if ($already) {
        [System.Windows.Forms.MessageBox]::Show("A clip scan is already running.")
        return
    }
    $modelId = ""
    try { $modelId = [string](Invoke-RestMethod http://127.0.0.1:8888/v1/models -TimeoutSec 2).data[0].id } catch {}
    if ($modelId -ne "qwen3-vl-8b-exl3") {
        $ask = [System.Windows.Forms.MessageBox]::Show(
            "8B vision is not the model on :8888. Stop that model and start Qwen-VL, then scan new clips?",
            "Scan clips",
            [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        if (-not (Stop-Door)) { return }
        Start-Door $StartVl
    }
    Start-Process -FilePath $Pwsh -ArgumentList @(
        "-NoProfile", "-File", $scan, "-Limit", "3", "-NativeVideo"
    ) -WorkingDirectory $Repo -WindowStyle Normal | Out-Null
    [System.Windows.Forms.MessageBox]::Show(
        "Scanning a bounded pilot of up to 3 clips. Only matching source/profile-bound v2 receipts are reused; the legacy index is untouched. Results are unqualified detections, not sanitized videos. Qwen-VL has to stay on :8888.",
        "Scan clips")
}

function Start-HiddenPwsh([string[]]$ArgumentList) {
    $hidden = Join-Path $Repo "godbrain_core\cpp_tools\run_hidden.exe"
    if (Test-Path -LiteralPath $hidden) {
        Start-Process -FilePath $hidden -ArgumentList (@($Pwsh) + $ArgumentList) -WindowStyle Hidden | Out-Null
        return
    }
    Start-Process -FilePath $Pwsh -ArgumentList $ArgumentList -WindowStyle Hidden | Out-Null
}

function Start-DeskListener([string]$Only) {
    $starter = Join-Path $Repo "Start-GodBrain.ps1"
    if (-not (Test-Path -LiteralPath $starter)) {
        [System.Windows.Forms.MessageBox]::Show("Missing $starter")
        return
    }
    Start-HiddenPwsh @(
        "-NoProfile", "-File", $starter,
        "-RepoRoot", $Repo, "-Only", $Only, "-MongoWaitSeconds", "5"
    )
}

function Get-ModelPickFile {
    $entry = Get-DeskModelCatalogEntry $script:modelPick
    if ($entry -and $entry.launcher) {
        $l = [string]$entry.launcher
        if ([IO.Path]::IsPathRooted($l)) { return $l }
        $root = if ($Repo) { $Repo } elseif ($script:DeskModelScriptsDir) { Split-Path $script:DeskModelScriptsDir -Parent } else { (Get-Location).Path }
        return (Join-Path $root $l)
    }
    switch ($script:modelPick) {
        "vl" { return $StartVl }
        "image" { return $StartImage }
        "uncensored" { return $StartUncensored }
        "qfn" { return $StartQfn }
        default { return $Start27 }
    }
}

function Stop-ActiveModel {
    if (Test-Port 8871) {
        Stop-ImageDoor
        return
    }
    $qfnLoading = @(Get-DeskQfnLaunchers).Count -gt 0
    if (-not (Test-Port 8888) -and -not $qfnLoading) {
        [System.Windows.Forms.MessageBox]::Show("The model on :8888 is already down.")
        return
    }
    $busy = Test-GenerateBusy
    $ask = if ($busy) {
        "A generate is in flight on this GPU slot. Stop the model on :8888 anyway?"
    } else {
        "Stop the model on :8888?"
    }
    if (-not (Confirm-Stop $ask "Model")) { return }
    $res = Invoke-StopModel8888Core
    if ($res.Message) { [System.Windows.Forms.MessageBox]::Show($res.Message, $res.Title) }
    Update-Status
}

function Start-ImageDoor {
    if (Test-Port 8871) {
        [System.Windows.Forms.MessageBox]::Show("Qwen-Image-2.1 is already up on :8871.")
        return
    }
    if (-not (Test-Port 8888) -and @(Get-DeskQfnLaunchers).Count) {
        if (-not (Confirm-Stop "Stop the loading Flash Next model so Qwen-Image-2.1 can take the GPU slot?" "Model")) { return }
        [void](Stop-DeskQfnLauncher)
    }
    if (Test-Port 8000) {
        $holder = Get-PortListener 8000
        $blob = if ($holder) { [string]$holder.CommandLine } else { "" }
        if ($blob -notmatch 'http\.server') {
            [System.Windows.Forms.MessageBox]::Show(":8000 is in use. Qwen-Image-2.1 stays down until that listener is gone. One GPU slot.")
            return
        }
    }
    if (Test-Port 8888) {
        if (-not (Confirm-Stop "Stop the model on :8888 so Qwen-Image-2.1 can take the GPU slot?" "Model")) { return }
        [void](Stop-DeskQfnLauncher)
        & $Pwsh -NoProfile -File $StopModel
        $deadline = (Get-Date).AddSeconds(20)
        while ((Test-Port 8888) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 400 }
        if (Test-Port 8888) {
            [System.Windows.Forms.MessageBox]::Show(":8888 is still up. Qwen-Image-2.1 was not started.")
            Update-Status
            return
        }
    }
    Start-Door $StartImage
    Update-Status
}

function Stop-ImageDoor {
    if (-not (Confirm-Stop "Stop Qwen-Image-2.1 on :8871?" "Model")) { return }
    $res = Invoke-StopImage8871Core
    if ($res.Message) { [System.Windows.Forms.MessageBox]::Show($res.Message, $res.Title) }
    Update-Status
}

function Start-SelectedModel {
    if (Test-DeskImageModel $script:modelPick) {
        if (-not (Enable-DeskAfterCs2)) { return }
        Start-ImageDoor
        return
    }
    try {
        Save-DeskModelControls
        $options = Get-DeskModelLaunchOptions $script:modelPick $script:modelProfiles[$script:modelPick]
        Test-DeskModelLauncher (Get-ModelPickFile) $options
        $profile = $script:modelProfiles[$script:modelPick]
        if ($script:modelPick -eq "qfn") {
            Test-DeskQfnPrerequisites $profile
            if (@(Get-DeskQfnLaunchers).Count) { throw "Flash Next is already loading/running. Use Stop before starting it again." }
        }
        $context = [int]$profile.Context
        if ($script:modelPick -eq "27b" -and $profile.Vision) {
            if (-not (Confirm-Stop "Load the 27B vision tower on this start? It uses about 0.3 GB plus image prefill on the same GPU. The speech door still does OCR on the CPU when the tower is off or this box is unchecked." "Vision tower")) { return }
        }
        if (($script:modelPick -eq "27b" -and
            ($context -gt 40960 -or ($context -gt 10240 -and $profile.CacheQuant -ne "4"))) -or
            ($script:modelPick -eq "uncensored" -and (($context -gt 10240 -and $profile.CacheQuant -eq "fp16") -or $context -gt 65536 -or $profile.Mtp))) {
            if (-not (Confirm-Stop "Restart with ctx=$($profile.Context), KV=$($profile.CacheQuant), MTP=$($profile.Mtp), GPU budget=$($profile.Budget) GiB? Large-context fit depends on all these settings; an out-of-memory failure is possible even after another configuration passed. Stop the current model and apply this profile?" "Large context restart")) { return }
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Model was not stopped: $($_.Exception.Message)")
        return
    }
    if (-not (Enable-DeskAfterCs2)) { return }
    try {
        if (-not (Stop-Door)) { return }
        if ($script:modelPick -eq "qfn") {
            Start-HiddenPwsh (@("-NoProfile", "-File", ('"' + (Get-ModelPickFile) + '"'), "-DeskLaunch") + $options)
        } else { Start-Door (Get-ModelPickFile) $options }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Model was not started: $($_.Exception.Message)")
    }
    Update-Status
}

function Start-LibrespotDesk {
    Start-DeskAction ([pscustomobject]@{ Kind = "librespot"; Action = "start"; Title = "librespot" }) $rowLibrespot "Starting..."
}

function Stop-LibrespotDesk {
    Start-DeskAction ([pscustomobject]@{ Kind = "librespot"; Action = "stop"; Title = "librespot" }) $rowLibrespot "Stopping..."
}

function Start-VoiceDoor {
    $line = Get-WhisperLine
    if ($line -like "CPU up*") {
        [System.Windows.Forms.MessageBox]::Show("STT/TTS is already up on :8001.")
        return
    }
    if (Test-Port 8001) {
        [System.Windows.Forms.MessageBox]::Show("Port 8001 is held by $line. STT/TTS stays down.")
        return
    }
    $py = (Get-Command python, python.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    $script = Join-Path $Repo "scripts\voice_door.py"
    if (-not $py -or -not (Test-Path -LiteralPath $script)) {
        [System.Windows.Forms.MessageBox]::Show("python or scripts\voice_door.py is missing.")
        return
    }
    $info = [Diagnostics.ProcessStartInfo]::new($py)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $Repo
    foreach ($value in @($script, "--port", "8001", "--repo", $Repo)) {
        $info.ArgumentList.Add($value)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw "The speech process did not start." }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("STT/TTS could not start: $($_.Exception.Message)")
        return
    } finally { $process.Dispose() }
    Update-Status
}

function Stop-VoiceDoor {
    $proc = Get-PortListener 8001
    if (-not $proc -or [string]$proc.CommandLine -notlike "*voice_door.py*") {
        [System.Windows.Forms.MessageBox]::Show("STT/TTS is already down.")
        return
    }
    if (-not (Confirm-Stop "Stop STT/TTS on :8001? Whisper and Piper unload. The model on :8888 stays up." "STT/TTS")) { return }
    Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    Update-Status
}

function Start-AirPlayOperation([string]$Action) {
    if ($script:airPlayJob) { return }
    if ($Action -eq 'Stop' -and -not (Confirm-Stop 'Stop the AirPlay receiver? Playback will end. If normal close fails, Command Center will force-stop this receiver, escalating through wsudo/Admin and TrustedInstaller only if access is denied.' 'AirPlay')) { return }
    $script:airPlayWorker.Commands.Clear()
    $script:airPlayWorker.Streams.Error.Clear()
    [void]$script:airPlayWorker.AddCommand($PSCommandPath).AddParameter('AirPlayRequest', $Action)
    $script:airPlayJob = $script:airPlayWorker.BeginInvoke()
    foreach ($button in $script:airPlayButtons.Values) { $button.Enabled = $false }
    $rowAirPlay.Text = "$Action in progress..."
}

function Update-AirPlayOperation {
    if (-not $script:airPlayJob -or -not $script:airPlayJob.IsCompleted) { return }
    $job = $script:airPlayJob
    $script:airPlayJob = $null
    try {
        $result = @($script:airPlayWorker.EndInvoke($job))
        if ($script:airPlayWorker.HadErrors -or $result.Count -ne 1) { throw 'AirPlay operation returned no valid result.' }
        $rowAirPlay.Text = [string]$result[0]
    } catch {
        $rowAirPlay.Text = 'AirPlay operation failed'
        [System.Windows.Forms.MessageBox]::Show($_.Exception.GetBaseException().Message, 'AirPlay')
    } finally {
        foreach ($button in $script:airPlayButtons.Values) { $button.Enabled = $true }
        Update-Status
    }
}

function Start-ClipShareOperation([string]$Action) {
    if ($script:clipShareJob) { return }
    if ($Action -eq 'Stop' -and -not (Confirm-Stop 'Stop ClipShare? Active playback ends and an in-progress conversion is cancelled; originals remain untouched.' 'ClipShare')) { return }
    $script:clipShareWorker.Commands.Clear()
    $script:clipShareWorker.Streams.Error.Clear()
    [void]$script:clipShareWorker.AddCommand($PSCommandPath).AddParameter('ClipShareRequest', $Action)
    $script:clipShareJob = $script:clipShareWorker.BeginInvoke()
    foreach ($button in $script:clipShareButtons) { $button.Enabled = $false }
    $rowClipShare.Text = "$Action in progress..."
    $script:clipShareMessage.Text = "$Action in progress..."
}

function Update-ClipShareOperation {
    if (-not $script:clipShareJob -or -not $script:clipShareJob.IsCompleted) { return }
    $job = $script:clipShareJob
    $script:clipShareJob = $null
    try {
        $result = @($script:clipShareWorker.EndInvoke($job))
        if ($script:clipShareWorker.HadErrors -or $result.Count -ne 1) {
            $details = ($script:clipShareWorker.Streams.Error | Out-String).Trim()
            throw "ClipShare returned no valid operation receipt. $details"
        }
        $script:clipShareMessage.Text = [string]$result[0]
    } catch {
        $script:clipShareMessage.Text = $_.Exception.Message
        [System.Windows.Forms.MessageBox]::Show($_.Exception.GetBaseException().Message, 'ClipShare')
    } finally {
        foreach ($button in $script:clipShareButtons) { $button.Enabled = $true }
        Update-Status
    }
}

function Start-WebDoor {
    if ((Get-HttpLine) -eq "up :8000") {
        [System.Windows.Forms.MessageBox]::Show("Web is already up on :8000.")
        return
    }
    if (Test-Port 8000) {
        [System.Windows.Forms.MessageBox]::Show("Port 8000 is held by $(Get-HttpLine). Web stays down.")
        return
    }
    $py = (Get-Command python, python.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $py) {
        [System.Windows.Forms.MessageBox]::Show("python is not on PATH.")
        return
    }
    $hidden = Join-Path $Repo "godbrain_core\cpp_tools\run_hidden.exe"
    $arg = @("-m", "http.server", "8000", "--bind", "127.0.0.1")
    if (Test-Path -LiteralPath $hidden) {
        Start-Process -FilePath $hidden -ArgumentList (@($py) + $arg) -WorkingDirectory $Repo -WindowStyle Hidden | Out-Null
    } else {
        Start-Process -FilePath $py -ArgumentList $arg -WorkingDirectory $Repo -WindowStyle Hidden | Out-Null
    }
    Update-Status
}

function Stop-WebDoor {
    $proc = Get-PortListener 8000
    if (-not $proc -or [string]$proc.CommandLine -notmatch 'http\.server') {
        [System.Windows.Forms.MessageBox]::Show("Web is already down.")
        return
    }
    if (-not (Confirm-Stop "Stop python http.server on :8000?" "Web")) { return }
    Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    Update-Status
}

function Start-Cs2Desk {
    $file = Join-Path $Repo "Start-CS2.ps1"
    if (-not (Test-Path -LiteralPath $file)) {
        [System.Windows.Forms.MessageBox]::Show("Missing $file")
        return
    }
    if (-not (Confirm-Stop "Start CS2? Stops EXL3/image/legacy models, pauses gym training and disables Watch/Logon/CS2 backup. Tailscale disconnects (service stays running). Nothing restarts after the game; use the desk controls." "CS2")) { return }
    Start-Process -FilePath $Pwsh -ArgumentList @("-NoProfile", "-File", $file, "-RepoRoot", $Repo) -WindowStyle Normal | Out-Null
}

function Stop-Cs2Desk {
    if (-not (Confirm-Stop "Stop CS2? The game closes." "CS2")) { return }
    $procs = [System.Diagnostics.Process]::GetProcessesByName("cs2")
    if (-not $procs -or $procs.Length -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("CS2 is already down.")
        return
    }
    foreach ($p in $procs) {
        try { $p.Kill() } catch {}
        $p.Dispose()
    }
    Update-Status
}

function Stop-MouthHold {
    if (-not (Confirm-Stop "Hold legacy llama-server startup and stop its :8000 process? Qwen (:8888) and Qwen-Image (:8871) are unchanged." "Legacy llama :8000")) { return }
    $null = Invoke-StopMouthHoldCore
    Update-Status
}

function Show-MouthHoldInfo {
    [System.Windows.Forms.MessageBox]::Show(
        "Choose a text Qwen profile on the Model page, then use Status > Model > Start for AI answers on :8888. Qwen-Image (:8871) is image-only.`r`n`r`nThis row is only the legacy llama-server :8000 startup hold. Info starts nothing. Hold does not stop the selected desk model.",
        "Legacy llama :8000")
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies @(
    [Windows.Forms.NativeWindow].Assembly.Location,
    [Windows.Forms.Message].Assembly.Location,
    (Join-Path $PSHOME "System.Runtime.dll")
) -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public sealed class DeskMonitorHotkey : NativeWindow, IDisposable {
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool UnregisterHotKey(IntPtr window, int id);
    readonly uint key;
    readonly uint modifiers;
    bool disposed;
    public bool Registered { get; private set; }
    public int RegistrationError { get; private set; }
    public event EventHandler Pressed;
    public DeskMonitorHotkey(uint key) : this(key, 0) {}
    public DeskMonitorHotkey(uint key, uint modifiers) {
        this.key = key;
        this.modifiers = modifiers;
        CreateHandle(new CreateParams {
            Caption = "GodBrain Monitor Hotkey", Parent = new IntPtr(-3)
        });
    }
    public bool Register() {
        if (disposed) throw new ObjectDisposedException("DeskMonitorHotkey");
        if (Registered) return true;
        Registered = RegisterHotKey(Handle, 1, modifiers | 0x4000, key); // MOD_NOREPEAT
        RegistrationError = Registered ? 0 : Marshal.GetLastWin32Error();
        return Registered;
    }
    protected override void WndProc(ref Message message) {
        if (Registered && message.Msg == 0x312 && message.WParam.ToInt64() == 1)
            Pressed?.Invoke(this, EventArgs.Empty);
        base.WndProc(ref message);
    }
    public void Dispose() {
        if (disposed) return;
        disposed = true;
        try {
            if (Registered && !UnregisterHotKey(Handle, 1))
                throw new InvalidOperationException("Release monitor hotkey failed (Windows error " +
                    Marshal.GetLastWin32Error() + ")");
        } finally {
            Registered = false;
            DestroyHandle();
        }
    }
}
"@
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAudioEndpointVolume {
    int RegisterControlChangeNotify(IntPtr pNotify);
    int UnregisterControlChangeNotify(IntPtr pNotify);
    int GetChannelCount(out int pnChannelCount);
    int SetMasterVolumeLevel(float fLevelDB, ref Guid ctx);
    int SetMasterVolumeLevelScalar(float fLevel, ref Guid ctx);
    int GetMasterVolumeLevel(out float pfLevelDB);
    int GetMasterVolumeLevelScalar(out float pfLevel);
    int SetChannelVolumeLevel(uint nChannel, float fLevelDB, ref Guid ctx);
    int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, ref Guid ctx);
    int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);
    int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);
    int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid ctx);
    int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
}
[Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDevice {
    int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
    int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
    int GetState(out int pdwState);
}
[Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDeviceCollection {
    int GetCount(out int pcDevices);
    int Item(int nDevice, out IMMDevice ppDevice);
}
[Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IMMDeviceCollection ppDevices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
}
public static class MicDesk {
    static Guid Ctx = Guid.Empty;
    static IMMDeviceEnumerator En() {
        var t = Type.GetTypeFromCLSID(new Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"));
        return (IMMDeviceEnumerator)Activator.CreateInstance(t);
    }
    static IAudioEndpointVolume Vol(IMMDevice dev) {
        var iid = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");
        object obj;
        dev.Activate(ref iid, 23, IntPtr.Zero, out obj);
        return (IAudioEndpointVolume)obj;
    }
    public static int[] State() {
        IMMDeviceCollection col;
        En().EnumAudioEndpoints(1, 1, out col);
        int count; col.GetCount(out count);
        int hot = 0, muted = 0;
        for (int i = 0; i < count; i++) {
            IMMDevice dev; col.Item(i, out dev);
            bool mute; Vol(dev).GetMute(out mute);
            if (mute) muted++; else hot++;
        }
        return new int[] { count, hot, muted };
    }
    public static void SetAll(bool mute) {
        IMMDeviceCollection col;
        En().EnumAudioEndpoints(1, 1, out col);
        int count; col.GetCount(out count);
        for (int i = 0; i < count; i++) {
            IMMDevice dev; col.Item(i, out dev);
            Vol(dev).SetMute(mute, ref Ctx);
        }
    }
    public static void UnmuteDefault() {
        IMMDevice dev;
        En().GetDefaultAudioEndpoint(1, 1, out dev);
        Vol(dev).SetMute(false, ref Ctx);
    }
}
"@

# Uncle Sam, same palette as ncspot and the terminal: navy field, old-glory red, steel text.
$bg = [System.Drawing.Color]::FromArgb(10, 17, 28)
$card = [System.Drawing.Color]::FromArgb(18, 32, 51)
$ink = [System.Drawing.Color]::FromArgb(244, 246, 248)
$mute = [System.Drawing.Color]::FromArgb(143, 164, 196)
$teal = [System.Drawing.Color]::FromArgb(191, 10, 48)
$fieldBg = [System.Drawing.Color]::FromArgb(7, 13, 22)
$pill = [System.Drawing.Color]::FromArgb(191, 10, 48)

function New-GodBrainIcon {
    param([ValidateSet(16,24,32,48,64,128,256)][int]$Size = 64)
    $bmp = New-Object System.Drawing.Bitmap $Size, $Size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.ScaleTransform([float]($Size / 64.0), [float]($Size / 64.0))
    $edge = [System.Drawing.Color]::FromArgb(255, 10, 17, 28)
    $crossBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 244, 246, 248))
    $crossPen = New-Object System.Drawing.Pen $edge, 2
    $g.FillRectangle($crossBrush, 26, 2, 12, 60)
    $g.DrawRectangle($crossPen, 26, 2, 12, 60)
    $g.FillRectangle($crossBrush, 6, 10, 52, 12)
    $g.DrawRectangle($crossPen, 6, 10, 52, 12)
    $brain = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 0, 40, 104))
    $brainPen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 10, 17, 28)), 2
    $g.FillEllipse($brain, 12, 28, 22, 26)
    $g.FillEllipse($brain, 30, 28, 22, 26)
    $g.FillEllipse($brain, 18, 44, 28, 14)
    $g.DrawEllipse($brainPen, 12, 28, 22, 26)
    $g.DrawEllipse($brainPen, 30, 28, 22, 26)
    $g.DrawEllipse($brainPen, 18, 44, 28, 14)
    $fold = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 10, 17, 28)), 1.6
    $g.DrawLine($fold, 32, 32, 32, 52)
    $gyrus = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 244, 246, 248)), 1.4
    $g.DrawArc($gyrus, 15, 32, 14, 12, 200, 140)
    $g.DrawArc($gyrus, 35, 32, 14, 12, 200, 140)
    $g.Dispose()
    $png = New-Object System.IO.MemoryStream
    $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
    $bytes = $png.ToArray()
    $bmp.Dispose()
    $crossBrush.Dispose()
    $crossPen.Dispose()
    $brain.Dispose()
    $brainPen.Dispose()
    $fold.Dispose()
    $gyrus.Dispose()
    $png.Dispose()
    $ico = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter $ico
    $bw.Write([uint16]0)
    $bw.Write([uint16]1)
    $bw.Write([uint16]1)
    $dimension = if ($Size -eq 256) { 0 } else { $Size }
    $bw.Write([byte]$dimension)
    $bw.Write([byte]$dimension)
    $bw.Write([byte]0)
    $bw.Write([byte]0)
    $bw.Write([uint16]1)
    $bw.Write([uint16]32)
    $bw.Write([uint32]$bytes.Length)
    $bw.Write([uint32]22)
    $bw.Write($bytes)
    $bw.Flush()
    $ico.Position = 0
    $script:iconStream = $ico
    return New-Object System.Drawing.Icon $ico
}

$railBg = [System.Drawing.Color]::FromArgb(7, 13, 22)
$deskIcon = New-GodBrainIcon
$f = New-Object System.Windows.Forms.Form
$f.Text = "Command Center"
$f.FormBorderStyle = "Sizable"
$f.MaximizeBox = $true
# Wide enough for the longest model id, a gap, then Start and Stop.
$script:pageW = 596
$f.ClientSize = New-Object System.Drawing.Size((52 + $script:pageW), 672)
$f.StartPosition = "CenterScreen"
$f.BackColor = $bg
$f.ForeColor = $ink
$f.Font = New-Object System.Drawing.Font("Segoe UI", 10)
$f.Icon = $deskIcon
$f.MinimumSize = $f.Size

$rail = New-Object System.Windows.Forms.Panel
$rail.Location = New-Object System.Drawing.Point(0, 0)
$rail.Size = New-Object System.Drawing.Size(52, 644)
$rail.Anchor = "Top, Bottom, Left"
$rail.BackColor = $railBg
$f.Controls.Add($rail)

$pages = @{}
function New-Page {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point(52, 0)
    $p.Size = New-Object System.Drawing.Size($script:pageW, 644)
    $p.Anchor = "Top, Bottom, Left, Right"
    $p.BackColor = $bg
    $p.Visible = $false
    $f.Controls.Add($p)
    return $p
}
$pageStatus = New-Page
$pageModel = New-Page
$pageAsk = New-Page
$pageAsk.Height = $f.ClientSize.Height
$pageLyrics = New-Page
$pageClips = New-Page
$pageMonitor = New-Page
$pageSamsungMonitor = New-Page
$pageDisplayLayouts = New-Page
$pageShare = New-Page
$pageVoice = New-Page
$pageMedia = New-Page
$pageGames = New-Page
$pages.Status = $pageStatus
$pages.Model = $pageModel
$pages.Ask = $pageAsk
$pages.Lyrics = $pageLyrics
$pages.Clips = $pageClips
$pages.Monitor = $pageMonitor
$pages.SamsungMonitor = $pageSamsungMonitor
$pages.Layouts = $pageDisplayLayouts
$pages.Share = $pageShare
$pages.Voice = $pageVoice
$pages.Media = $pageMedia
$pages.Gaming = $pageGames

$script:railMarks = @()
$script:railTip = New-Object System.Windows.Forms.ToolTip
function Add-Rail([string]$name, [string]$glyph, [int]$y) {
    $mark = New-Object System.Windows.Forms.Panel
    $mark.Location = New-Object System.Drawing.Point(0, $y)
    $mark.Size = New-Object System.Drawing.Size(3, 36)
    $mark.BackColor = $teal
    $mark.Visible = $false
    $rail.Controls.Add($mark)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $glyph
    $b.Font = New-Object System.Drawing.Font("Segoe MDL2 Assets", 15)
    $b.FlatStyle = "Flat"
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $railBg
    $b.ForeColor = $mute
    $b.Location = New-Object System.Drawing.Point(6, $y)
    $b.Size = New-Object System.Drawing.Size(40, 36)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Tag = if ($name -eq "Monitor") { "Layouts" } else { $name }
    $b.Add_Click({
        param($sender, $e)
        Show-Page $sender.Tag
    })
    $rail.Controls.Add($b)
    $script:railTip.SetToolTip($b, $(if ($name -eq "Monitor") { "Display layouts & monitors" } else { $name }))
    $script:railMarks += [pscustomobject]@{ Name = $name; Mark = $mark; Button = $b }
}

function Show-Page([string]$name) {
    foreach ($key in @($pages.Keys)) { $pages[$key].Visible = ($key -eq $name) }
    foreach ($item in $script:railMarks) {
        $on = $item.Name -eq $name -or ($item.Name -eq "Monitor" -and $name -in @("Layouts", "SamsungMonitor"))
        $item.Mark.Visible = $on
        $item.Button.ForeColor = $(if ($on) { $ink } else { $mute })
    }
    if ($name -eq "Model" -and $script:modelReasoning) { Show-DeskReasoningPreference }
    if ($name -eq "Gaming" -and (Get-Command Refresh-DeskGameHoldLine -ErrorAction SilentlyContinue)) { Refresh-DeskGameHoldLine }
    if ($script:micMark) { $script:micMark.Visible = ($name -eq "Voice") }
    if (-not $CaptureView -and $name -eq "Voice") { Refresh-VoicePageState }
    if (-not $CaptureView -and $name -eq "Lyrics" -and (Get-Command Refresh-LyricsLibrary -ErrorAction SilentlyContinue)) { Refresh-LyricsLibrary }
    if (-not $CaptureView -and $name -eq "Monitor" -and -not $script:monitorSnapshot -and -not $script:monitorJob) {
        if ($script:monitorPrewarmJob) {
            $script:monitorMessage.Text = "Reading Dell S2522HG... DDC/CI discovery can take several seconds."
        } else {
            Start-MonitorOperation "read"
        }
    }
    if (-not $CaptureView -and $name -eq "SamsungMonitor" -and -not $script:samsungSnapshot -and -not $script:monitorJob) {
        Start-SamsungMonitorOperation "read"
    }
    if (-not $CaptureView -and $name -eq "Layouts" -and -not $script:displaySnapshot -and -not $script:displayJob) {
        Start-DisplayOperation "list"
    }
}

# Gauge, sun, chat, music, video. Same rail idea as the sky strip.
Add-Rail "Status" ([char]0xE9D9) 16
Add-Rail "Model" ([char]0xE706) 64
Add-Rail "Ask" ([char]0xE8BD) 112
Add-Rail "Lyrics" ([char]0xE189) 160
Add-Rail "Clips" ([char]0xE714) 208
Add-Rail "Share" ([char]0xE72D) 248
Add-Rail "Monitor" ([char]0xE7F4) 296

$script:micMark = New-Object System.Windows.Forms.Panel
$script:micMark.Location = New-Object System.Drawing.Point(0, 344)
$script:micMark.Size = New-Object System.Drawing.Size(3, 36)
$script:micMark.BackColor = $teal
$script:micMark.Visible = $false
$rail.Controls.Add($script:micMark)

$script:micRail = New-Object System.Windows.Forms.Button
$script:micRail.Text = [char]0xE720
$script:micRail.Font = New-Object System.Drawing.Font("Segoe MDL2 Assets", 14)
$script:micRail.FlatStyle = "Flat"
$script:micRail.FlatAppearance.BorderSize = 0
$script:micRail.BackColor = $railBg
$script:micRail.ForeColor = $mute
$script:micRail.Location = New-Object System.Drawing.Point(6, 344)
$script:micRail.Size = New-Object System.Drawing.Size(40, 36)
$script:micRail.Cursor = [System.Windows.Forms.Cursors]::Hand
$script:micRail.Add_Click({
    Show-Page "Voice"
})
$rail.Controls.Add($script:micRail)
$script:micTip = New-Object System.Windows.Forms.ToolTip

Add-Rail "Media" ([char]0xE896) 392
Add-Rail "Gaming" ([char]0xE7FC) 440

$exitRail = New-Object System.Windows.Forms.Button
$exitRail.Text = [char]0xE7E8
$exitRail.Font = New-Object System.Drawing.Font("Segoe MDL2 Assets", 14)
$exitRail.FlatStyle = "Flat"
$exitRail.FlatAppearance.BorderSize = 0
$exitRail.BackColor = $railBg
$exitRail.ForeColor = $mute
$exitRail.Location = New-Object System.Drawing.Point(6, 488)
$exitRail.Size = New-Object System.Drawing.Size(40, 36)
$exitRail.Cursor = [System.Windows.Forms.Cursors]::Hand
$exitRail.Add_Click({
    $script:quit = $true
    if ($script:ni) { $script:ni.Visible = $false; $script:ni.Dispose() }
    $f.Close()
})
$rail.Controls.Add($exitRail)
$exitTip = New-Object System.Windows.Forms.ToolTip
$exitTip.SetToolTip($exitRail, "Exit")

function Add-Head([System.Windows.Forms.Control]$parent, [string]$text, [int]$y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.ForeColor = $ink
    $l.Font = New-Object System.Drawing.Font("Segoe UI Semibold", 13)
    $l.Location = New-Object System.Drawing.Point(20, $y)
    $l.AutoSize = $true
    $parent.Controls.Add($l)
}

function Add-Row([System.Windows.Forms.Control]$parent, [string]$name, [int]$y) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $name
    $l.ForeColor = $mute
    $l.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $l.Location = New-Object System.Drawing.Point(12, $y)
    $l.Size = New-Object System.Drawing.Size(84, 22)
    $v = New-Object System.Windows.Forms.Label
    $v.Text = "..."
    $v.ForeColor = $ink
    $v.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $v.TextAlign = "MiddleRight"
    $v.AutoEllipsis = $true
    $v.Location = New-Object System.Drawing.Point(96, $y)
    $v.Size = New-Object System.Drawing.Size(484, 22)
    $v.Anchor = "Top, Left, Right"
    $parent.Controls.Add($l)
    $parent.Controls.Add($v)
    return $v
}

function Add-Pair([System.Windows.Forms.Control]$parent, [string]$name, [int]$y, [scriptblock]$start, [scriptblock]$stop, [string]$startText = "Start", [string]$stopText = "Stop") {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $name
    $l.ForeColor = $mute
    $l.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $l.Location = New-Object System.Drawing.Point(12, $y)
    $l.Size = New-Object System.Drawing.Size(84, 22)
    $v = New-Object System.Windows.Forms.Label
    $v.Text = "..."
    $v.ForeColor = $ink
    $v.Font = New-Object System.Drawing.Font("Segoe UI", 9)
    $v.TextAlign = "MiddleRight"
    $v.AutoEllipsis = $true
    $v.Location = New-Object System.Drawing.Point(96, $y)
    $v.Size = New-Object System.Drawing.Size(312, 22)
    $v.Anchor = "Top, Left, Right"
    $parent.Controls.Add($l)
    $parent.Controls.Add($v)
    $small = New-Object System.Drawing.Font("Segoe UI", 8)
    foreach ($pair in @(
            @{ Text = $startText; X = 432; Primary = $true; Click = $start },
            @{ Text = $stopText; X = 510; Primary = $false; Click = $stop }
        )) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $pair.Text
        $b.Font = $small
        $b.Location = New-Object System.Drawing.Point([int]$pair.X, ($y - 2))
        $b.Size = New-Object System.Drawing.Size(70, 24)
        $b.Anchor = "Top, Right"
        Paint-Button $b ([bool]$pair.Primary)
        $b.Add_Click($pair.Click)
        $parent.Controls.Add($b)
    }
    return $v
}

function Paint-Button([System.Windows.Forms.Button]$b, [bool]$primary) {
    $b.FlatStyle = "Flat"
    $b.FlatAppearance.BorderSize = 0
    $b.ForeColor = $(if ($primary) { [System.Drawing.Color]::White } else { $ink })
    $b.BackColor = $(if ($primary) { $pill } else { $card })
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
}

function Add-Button([System.Windows.Forms.Control]$parent, [string]$text, [int]$x, [int]$y, [int]$w, [scriptblock]$click, [bool]$primary, [int]$h = 34) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    Paint-Button $b $primary
    $b.Add_Click($click)
    $parent.Controls.Add($b)
}

function Style-Box([System.Windows.Forms.TextBox]$t) {
    $t.BorderStyle = "FixedSingle"
    $t.BackColor = $fieldBg
    $t.ForeColor = $ink
}

$script:deskActionWorker = [PowerShell]::Create()
$script:deskActionJob = $null
$script:deskActionRow = $null
$script:deskActionTitle = "Command Center"
function Start-DeskAction([pscustomobject]$Request, [System.Windows.Forms.Label]$Row = $null, [string]$BusyText = "Working...") {
    if ($script:deskActionJob) {
        [System.Windows.Forms.MessageBox]::Show("Another service action is still finishing. Wait a moment and try again.", "Command Center")
        return
    }
    $script:deskActionRow = $Row
    $script:deskActionTitle = if ($Request.Title) { [string]$Request.Title } else { "Command Center" }
    if ($Row) { $Row.Text = $BusyText }
    $script:deskActionWorker.Commands.Clear()
    $script:deskActionWorker.Streams.Error.Clear()
    [void]$script:deskActionWorker.AddCommand($PSCommandPath).AddParameter("DeskActionRequest", $Request)
    $script:deskActionJob = $script:deskActionWorker.BeginInvoke()
}
function Update-DeskAction {
    if (-not $script:deskActionJob -or -not $script:deskActionJob.IsCompleted) { return }
    $job = $script:deskActionJob
    $title = $script:deskActionTitle
    $script:deskActionJob = $null
    $script:deskActionRow = $null
    $promptStopModel = $false
    $promptBusy = $false
    try {
        $result = @($script:deskActionWorker.EndInvoke($job))
        if ($script:deskActionWorker.HadErrors) {
            throw ($script:deskActionWorker.Streams.Error | Out-String).Trim()
        }
        if ($result.Count -ge 1 -and $result[0].PSObject.Properties["PromptStopModel8888"] -and $result[0].PromptStopModel8888) {
            $promptStopModel = $true
            $promptBusy = [bool]$result[0].Busy
        } elseif ($result.Count -ge 1 -and -not [string]::IsNullOrWhiteSpace($result[0].Message)) {
            $caption = if ($result[0].Title) { [string]$result[0].Title } else { $title }
            [System.Windows.Forms.MessageBox]::Show([string]$result[0].Message, $caption)
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.GetBaseException().Message, $title)
    } finally {
        if (Get-Command Refresh-DeskGameHoldLine -ErrorAction SilentlyContinue) { Refresh-DeskGameHoldLine }
        Update-Status
    }
    if ($promptStopModel) {
        $ask = if ($promptBusy) {
            "A generate is in flight on this GPU slot. Stop the model on :8888 anyway?"
        } else { "Stop the model on :8888?" }
        if (Confirm-Stop $ask "Model") {
            Start-DeskAction ([pscustomobject]@{ Kind = "stop_model_8888"; Title = "Model" }) $rowModel "Stopping..."
        }
    }
}

Add-Head $pageStatus "Workstation && AI control" 16
Add-Button $pageStatus "Palette" ($script:pageW - 212) 10 94 {
    $palExe = Join-Path $Repo "godbrain_core\cpp_tools\desk-palette.exe"
    if (Test-Path -LiteralPath $palExe -PathType Leaf) {
        Start-Process -FilePath $palExe -ArgumentList "--show" -WorkingDirectory $Repo
    } else {
        [System.Windows.Forms.MessageBox]::Show("desk-palette.exe not found. Run scripts\Build-DeskPalette.ps1 first.", "Desk Palette")
    }
} $false 26
($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq "Palette" }).Anchor = "Top, Right"
Add-Button $pageStatus "Workspace" ($script:pageW - 110) 10 94 { Start-Process "http://127.0.0.1:8083/workspace" } $false 26
($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq "Workspace" }).Anchor = "Top, Right"
$rowWatch = Add-Pair $pageStatus "AFK Watch" 42 {
    Start-DeskAction ([pscustomobject]@{ Kind = "watch"; Action = "ENABLE"; Title = "AFK Watch" }) $rowWatch "Starting..."
} {
    if (-not (Confirm-Stop "Stop AFK Watch? Automatic host/gym recovery stays off until you enable it again. A Heal already running may finish; running services/models are left alone." "Watch")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "watch"; Action = "DISABLE"; Title = "AFK Watch" }) $rowWatch "Stopping..."
}
$rowModel = Add-Pair $pageStatus "Model" 69 { Start-SelectedModel } {
    if (Test-Port 8871) {
        if (-not (Confirm-Stop "Stop Qwen-Image-2.1 on :8871?" "Model")) { return }
        Start-DeskAction ([pscustomobject]@{ Kind = "stop_image_8871"; Title = "Model" }) $rowModel "Stopping..."
        return
    }
    $qfnLoading = @(Get-DeskQfnLaunchers).Count -gt 0
    if (-not (Test-Port 8888) -and -not $qfnLoading) {
        [System.Windows.Forms.MessageBox]::Show("The model on :8888 is already down.")
        return
    }
    Start-DeskAction ([pscustomobject]@{ Kind = "check_stop_model_8888"; Title = "Model" }) $rowModel "Checking..."
}
$rowGpu = Add-Row $pageStatus "GPU / Rate" 96
$rowKernel = Add-Pair $pageStatus "Kernel" 123 { Start-DeskListener "kernel" } {
    if (-not (Confirm-Stop "Stop the kernel on :8083 so the exe can be rebuilt? Watch leaves it down until you press Start." "Kernel")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "stop_listener"; Port = 8083; Needle = "godbrain-kernel.exe"; Label = "Kernel"; Title = "Kernel" }) $rowKernel "Stopping..."
}
$rowRag = Add-Pair $pageStatus "RAG" 150 { Start-DeskListener "rag" } {
    if (-not (Confirm-Stop "Stop rag-service on :8084 so the exe can be rebuilt? Watch leaves it down until you press Start." "RAG")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "stop_listener"; Port = 8084; Needle = "rag-service.exe"; Label = "RAG"; Title = "RAG" }) $rowRag "Stopping..."
}
$rowMongo = Add-Pair $pageStatus "Mongo" 177 {
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "MongoDB"; Action = "start"; Title = "Mongo" }) $rowMongo "Starting..."
} {
    if (-not (Confirm-Stop "Stop the MongoDB service? RAG and the kernel lose the database until you start it again." "Mongo")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "MongoDB"; Action = "stop"; Title = "Mongo" }) $rowMongo "Stopping..."
}
$rowWeb = Add-Pair $pageStatus "Web" 204 { Start-WebDoor } { Stop-WebDoor }
$rowCs2 = Add-Pair $pageStatus "CS2" 231 { Start-Cs2Desk } { Stop-Cs2Desk }
$rowMouth = Add-Pair $pageStatus "Llama :8000" 258 { Show-MouthHoldInfo } {
    if (-not (Confirm-Stop "Hold legacy llama-server startup and stop its :8000 process? Qwen (:8888) and Qwen-Image (:8871) are unchanged." "Legacy llama :8000")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "stop_mouth_hold"; Title = "Legacy llama :8000" }) $rowMouth "Holding..."
} -startText "Info" -stopText "Hold"
$rowRust = Add-Pair $pageStatus "RustDesk" 285 {
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "RustDesk"; Action = "start"; Title = "RustDesk" }) $rowRust "Starting..."
} {
    if (-not (Confirm-Stop "Stop RustDesk (service or installed app)? Remote desktop will drop; AFK recovery leaves it paused until Start." "RustDesk")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "RustDesk"; Action = "stop"; Title = "RustDesk" }) $rowRust "Stopping..."
}
$rowSsh = Add-Pair $pageStatus "SSH" 312 {
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "sshd"; Action = "start"; Title = "SSH" }) $rowSsh "Starting..."
} {
    if (-not (Confirm-Stop "Stop sshd? Remote shells on :2222 drop." "SSH")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "sshd"; Action = "stop"; Title = "SSH" }) $rowSsh "Stopping..."
}
$rowTail = Add-Pair $pageStatus "Tailscale" 339 {
    Start-DeskAction ([pscustomobject]@{ Kind = "tailscale_start"; Title = "Tailscale" }) $rowTail "Starting..."
} {
    if (-not (Confirm-Stop "Stop the Tailscale service? This machine leaves the tailnet until you start the service again. This does not log out or reset Tailscale." "Tailscale")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "service"; Name = "Tailscale"; Action = "stop"; Title = "Tailscale" }) $rowTail "Stopping..."
}
$rowServe = Add-Row $pageStatus "Serve" 366
$rowLibrespot = Add-Pair $pageStatus "librespot" 393 { Start-LibrespotDesk } { Stop-LibrespotDesk }
$rowWhisper = Add-Pair $pageStatus "Speech/OCR" 420 { Start-VoiceDoor } { Stop-VoiceDoor }
$rowVoiceBridge = Add-Pair $pageStatus "Voice Bridge" 447 { Start-VoiceBridgeServer } { Stop-VoiceBridgeServer }
$script:airPlayWorker = [PowerShell]::Create()
$script:airPlayJob = $null
$script:airPlayButtons = [ordered]@{}
$rowAirPlay = Add-Pair $pageStatus "AirPlay" 474 { Start-AirPlayOperation 'Start' } { Start-AirPlayOperation 'Stop' }
$rowAirPlay.Width = 246
foreach ($button in @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Top -eq 472 })) {
    $script:airPlayButtons[$button.Text] = $button
}
$airPlayOpen = New-Object System.Windows.Forms.Button
$airPlayOpen.Text = 'Open'
$airPlayOpen.Font = New-Object System.Drawing.Font('Segoe UI', 8)
$airPlayOpen.Location = [Drawing.Point]::new(354, 472)
$airPlayOpen.Size = [Drawing.Size]::new(70, 24)
$airPlayOpen.Anchor = "Top, Right"
Paint-Button $airPlayOpen $false
$airPlayOpen.Add_Click({ Start-AirPlayOperation 'Open' })
$pageStatus.Controls.Add($airPlayOpen)
$script:airPlayButtons.Open = $airPlayOpen
$script:clipShareWorker = [PowerShell]::Create()
$script:clipShareJob = $null
$script:clipShareButtons = @()
$rowClipShare = Add-Pair $pageStatus "ClipShare" 501 { Start-ClipShareOperation 'Start' } { Start-ClipShareOperation 'Stop' }
foreach ($button in @($pageStatus.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Top -eq 499 })) {
    $script:clipShareButtons += $button
}
$rowGym = Add-Pair $pageStatus "Gym" 528 { Start-GymDashboard } {
    if (-not (Confirm-Stop "Stop the gym on :4177? The practice loop and the dashboard both go down." "Gym")) { return }
    Start-DeskAction ([pscustomobject]@{ Kind = "stop_gym"; Title = "Gym" }) $rowGym "Stopping..."
}
$rowCsda = Add-Row $pageStatus "CSDA" 555
$afkGym = New-Object System.Windows.Forms.CheckBox
$afkGym.Text = "Recover Qwen + gym while AFK (opt-in)"
$afkGym.Location = New-Object System.Drawing.Point(16, 585)
$afkGym.Size = New-Object System.Drawing.Size(($script:pageW - 32), 24)
$afkGym.Anchor = "Top, Left, Right"
$afkGym.ForeColor = $ink
$afkGym.BackColor = $bg
$afkGymFile = Join-Path $Repo "logs\afk-gym.txt"
$afkGym.Checked = (Test-Path -LiteralPath $afkGymFile) -and
    (Get-Content -LiteralPath $afkGymFile -Raw).Trim() -eq "on"
$afkGym.Add_CheckedChanged({
    New-Item -ItemType Directory -Path (Join-Path $Repo "logs") -Force | Out-Null
    Set-Content -LiteralPath $afkGymFile -Value $(if ($afkGym.Checked) { "on" } else { "off" })
})
$pageStatus.Controls.Add($afkGym)

$script:statusTip = New-Object System.Windows.Forms.ToolTip
$script:statusRows = [ordered]@{
    Watch = $rowWatch; Model = $rowModel; Gpu = $rowGpu; Kernel = $rowKernel; Rag = $rowRag
    Mongo = $rowMongo; Web = $rowWeb; Cs2 = $rowCs2; Mouth = $rowMouth
    Rust = $rowRust; Ssh = $rowSsh; Tail = $rowTail; Serve = $rowServe
    Librespot = $rowLibrespot; Whisper = $rowWhisper; VoiceBridge = $rowVoiceBridge
    AirPlay = $rowAirPlay; ClipShare = $rowClipShare; Gym = $rowGym; Csda = $rowCsda
}
$script:statusWorker = [PowerShell]::Create()
$script:statusJob = $null
$script:statusNextRefresh = [datetime]::MinValue
$script:statusRefreshRequested = $false
function Update-Status([switch]$Poll) {
    if (-not $Poll) { $script:statusRefreshRequested = $true }
    if ($script:statusJob) {
        if (-not $script:statusJob.IsCompleted) { return }
        try {
            $result = @($script:statusWorker.EndInvoke($script:statusJob))
            if ($result.Count -ne 1 -or -not $result[0].Rows) { throw "Invalid Desk status snapshot." }
            $snapshot = $result[0]
            foreach ($entry in $script:statusRows.GetEnumerator()) {
                if ($entry.Key -eq 'AirPlay' -and $script:airPlayJob) { continue }
                if ($entry.Key -eq 'ClipShare' -and $script:clipShareJob) { continue }
                if ($script:deskActionJob -and $entry.Value -eq $script:deskActionRow) { continue }
                $entry.Value.Text = [string]$snapshot.Rows.($entry.Key)
                $script:statusTip.SetToolTip($entry.Value, $entry.Value.Text)
                if ($entry.Key -eq 'ClipShare') { $script:clipShareStatus.Text = $entry.Value.Text }
            }
            $script:tokSample = $snapshot.TokenSample
            if ($script:modelLive) {
                $script:modelLive.Text = [string]$snapshot.ModelConfig
                $script:statusTip.SetToolTip($script:modelLive, $script:modelLive.Text)
            }
            Update-MicMark
        } catch {
            foreach ($label in $script:statusRows.Values) {
                $label.Text = "unread"
                $script:statusTip.SetToolTip($label, "Status refresh failed: $($_.Exception.Message)")
            }
            $rowModel.Text = "Status refresh failed"
        } finally {
            $script:statusJob = $null
            $script:statusNextRefresh = [datetime]::UtcNow.AddSeconds(4)
        }
    }
    $visible = (-not $f) -or $f.Visible
    if ($script:statusRefreshRequested -or ($visible -and [datetime]::UtcNow -ge $script:statusNextRefresh)) {
        $script:statusWorker.Commands.Clear()
        $script:statusWorker.Streams.Error.Clear()
        [void]$script:statusWorker.AddCommand($PSCommandPath).AddParameter("StatusSnapshot").AddParameter("TokenSample", $script:tokSample)
        $script:statusJob = $script:statusWorker.BeginInvoke()
        $script:statusRefreshRequested = $false
    }
}
if (-not $CaptureView) { Update-Status }
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
    if ($script:deskShowEvent -and $script:deskShowEvent.WaitOne(0)) { Show-DeskFromTray }
    Update-Status -Poll; Update-DeskAction; Update-Ask; Update-Monitor; Update-MonitorPrewarm; Update-DisplayOperation; Update-AirPlayOperation; Update-ClipShareOperation; Update-VoiceCommandJob; Update-MediaJob
})
if (-not $CaptureView) { $timer.Start() }

Add-Head $pageShare "ClipShare" 16
$script:clipShareStatus = New-Object System.Windows.Forms.Label
$script:clipShareStatus.Location = [Drawing.Point]::new(20, 54)
$script:clipShareStatus.Size = [Drawing.Size]::new(($script:pageW - 40), 40)
$script:clipShareStatus.Anchor = "Top, Left, Right"
$script:clipShareStatus.Text = 'Reading status...'
$pageShare.Controls.Add($script:clipShareStatus)
foreach ($item in @(
    @{Text='Start'; Action='Start'; X=20; Y=104},
    @{Text='Stop'; Action='Stop'; X=200; Y=104},
    @{Text='Inbox'; Action='Inbox'; X=20; Y=152},
    @{Text='Library'; Action='Library'; X=200; Y=152},
    @{Text='Copy link'; Action='Copy'; X=20; Y=200},
    @{Text='Copy login'; Action='Login'; X=200; Y=200},
    @{Text='Share files...'; Action='Send'; X=20; Y=248}
)) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $item.Text
    $button.Tag = $item.Action
    $button.Location = [Drawing.Point]::new($item.X, $item.Y)
    $button.Size = [Drawing.Size]::new(160, 34)
    Paint-Button $button ($item.Action -eq 'Start')
    $button.Add_Click({
        param($sender, $event)
        if ($sender.Tag -eq 'Send') {
            try {
                $message = Show-GodBrainClipShareFilePicker
                if ($message) { $script:clipShareMessage.Text = $message }
            } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'ClipShare') }
        } else { Start-ClipShareOperation ([string]$sender.Tag) }
    })
    $pageShare.Controls.Add($button)
    $script:clipShareButtons += $button
}
$script:clipShareMessage = New-Object System.Windows.Forms.Label
$script:clipShareMessage.Location = [Drawing.Point]::new(20, 300)
$script:clipShareMessage.Size = [Drawing.Size]::new(($script:pageW - 40), 80)
$script:clipShareMessage.Text = 'Share files opens the native per-file sender. For images, Copy link gives direct PNG bytes for Browser Bro; Open preview is a separate viewer. Inbox is also supported.'
$pageShare.Controls.Add($script:clipShareMessage)
$shareHint = New-Object System.Windows.Forms.Label
$shareHint.Location = [Drawing.Point]::new(20, 396)
$shareHint.Size = [Drawing.Size]::new(($script:pageW - 40), 150)
$shareHint.ForeColor = $mute
$shareHint.Text = "PNG/JPEG/WebP still images become metadata-stripped PNG (32 MiB input, 32 MP, 8192 px/side). Originals stay untouched. Serial CPU-only; no GPU.`r`n`r`nLibrary login: owner (Copy login). Sharing uses configured HTTPS; external Browser Bro access needs a separate outside-network check. Desk Copy link selects the newest live share; use the sender for an exact file. Default expiry: 7 days; files are not auto-deleted."
$pageShare.Controls.Add($shareHint)

Add-Head $pageVoice "Voice assistant" 16
Add-Button $pageVoice "Overview" 358 14 100 { Show-Page "Status" } $false 26
Add-Button $pageVoice "Copy token" 466 14 102 { Copy-VoiceBridgeToken } $false 26
$script:voiceStatusLabel = New-Object System.Windows.Forms.Label
$script:voiceStatusLabel.UseMnemonic = $false
$script:voiceStatusLabel.Location = [Drawing.Point]::new(20, 48)
$script:voiceStatusLabel.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$script:voiceStatusLabel.ForeColor = $mute
$script:voiceStatusLabel.Text = "Manage Speech/OCR and Voice Bridge from Workstation & AI control. Foodora runs cart-only (never clicks final Pay)."
$pageVoice.Controls.Add($script:voiceStatusLabel)

foreach ($spec in @(@{ Text = "Input mic"; Y = 96 }, @{ Text = "Command"; Y = 136 }, @{ Text = "PTT hotkey"; Y = 176 })) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $spec.Text
    $label.ForeColor = $ink
    $label.Location = [Drawing.Point]::new(20, ($spec.Y + 3))
    $label.Size = [Drawing.Size]::new(124, 22)
    $pageVoice.Controls.Add($label)
}

$script:voiceDeviceBox = New-Object System.Windows.Forms.ComboBox
$script:voiceDeviceBox.DropDownStyle = "DropDownList"
$script:voiceDeviceBox.Location = [Drawing.Point]::new(152, 96)
$script:voiceDeviceBox.Size = [Drawing.Size]::new(316, 26)
$script:voiceDeviceBox.BackColor = $fieldBg
$script:voiceDeviceBox.ForeColor = $ink
$script:voiceDeviceBox.Items.Add("default") | Out-Null
$script:voiceDeviceBox.SelectedIndex = 0
$pageVoice.Controls.Add($script:voiceDeviceBox)

$script:voiceDeviceIds = @("default")
$script:voiceRefreshingDevices = $false
$script:voiceRefreshingState = $false
$script:voicePrefsPath = Join-Path $Repo "logs\voice-ui-prefs.json"
$script:voiceStopFile = Join-Path $env:TEMP "godbrain-voice-ptt.stop"
$script:voiceWorker = [PowerShell]::Create()
$script:voiceJob = $null
$script:voicePttHotkey = $null

function Get-VoicePythonExe {
    $py = (Get-Command python, python.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    return $py
}

function Read-VoiceUiPrefs {
    $def = @{ Hotkey = "Win+V"; Speak = $true; Device = "default" }
    if (-not (Test-Path -LiteralPath $script:voicePrefsPath -PathType Leaf)) { return $def }
    try {
        $p = Get-Content -LiteralPath $script:voicePrefsPath -Raw | ConvertFrom-Json
        if ($p.Hotkey -in @("Off", "Win+V", "Ctrl+Alt+V", "Ctrl+Shift+Space", "F8")) { $def.Hotkey = [string]$p.Hotkey }
        if ($null -ne $p.Speak) { $def.Speak = [bool]$p.Speak }
        if ($p.Device) { $def.Device = [string]$p.Device }
    } catch {}
    return $def
}

function Write-VoiceUiPrefs {
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $script:voicePrefsPath))
        $devIdx = $script:voiceDeviceBox.SelectedIndex
        $devId = if ($devIdx -ge 0 -and $devIdx -lt $script:voiceDeviceIds.Count) { $script:voiceDeviceIds[$devIdx] } else { "default" }
        $payload = @{
            Hotkey = [string]$script:voiceHotkeyBox.SelectedItem
            Speak  = [bool]$script:voiceSpeakBox.Checked
            Device = $devId
        } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText($script:voicePrefsPath, $payload, [Text.UTF8Encoding]::new($false))
    } catch {}
}

function Clear-VoicePttHotkey {
    if ($script:voicePttHotkey) {
        try { $script:voicePttHotkey.Dispose() } catch {}
        $script:voicePttHotkey = $null
    }
}

function Register-VoicePttHotkey {
    Clear-VoicePttHotkey
    $choice = [string]$script:voiceHotkeyBox.SelectedItem
    if (-not $choice -or $choice -eq "Off") {
        $script:voiceHotkeyStatus.Text = "PTT hotkey: Off"
        return
    }
    $spec = switch ($choice) {
        "Win+V"            { @{ Key = [uint32]0x56; Mod = [uint32]8 } }
        "Ctrl+Alt+V"       { @{ Key = [uint32]0x56; Mod = [uint32]3 } }
        "Ctrl+Shift+Space" { @{ Key = [uint32]0x20; Mod = [uint32]6 } }
        "F8"               { @{ Key = [uint32]0x77; Mod = [uint32]0 } }
        default            { $null }
    }
    if (-not $spec) { return }
    $hk = [DeskMonitorHotkey]::new($spec.Key, $spec.Mod)
    $hk.Add_Pressed({ Start-VoicePttRecord })
    $script:voicePttHotkey = $hk
    if ($hk.Register()) {
        $script:voiceHotkeyStatus.Text = "PTT hotkey: $choice ready"
    } else {
        $script:voiceHotkeyStatus.Text = "PTT hotkey: $choice unavailable (err $($hk.RegistrationError))"
    }
}

function Refresh-VoiceDevices([string]$PreferredId = "") {
    if ($script:voiceRefreshingDevices) { return }
    $script:voiceRefreshingDevices = $true
    try {
        $exe = Join-Path $Repo "godbrain_core\cpp_tools\desk-voice.exe"
        $prevSel = if (-not [string]::IsNullOrWhiteSpace($PreferredId)) {
            $PreferredId
        } elseif ($script:voiceDeviceBox.SelectedIndex -ge 0 -and $script:voiceDeviceBox.SelectedIndex -lt $script:voiceDeviceIds.Count) {
            $script:voiceDeviceIds[$script:voiceDeviceBox.SelectedIndex]
        } else { $script:voiceSavedDevice }
        $script:voiceDeviceBox.BeginUpdate()
        try {
            $script:voiceDeviceBox.Items.Clear()
            $script:voiceDeviceIds = @("default")
            [void]$script:voiceDeviceBox.Items.Add("Default Windows microphone")
            if (Test-Path -LiteralPath $exe -PathType Leaf) {
                try {
                    $raw = & $exe devices 2>$null
                    $parsed = ($raw -join "`n") | ConvertFrom-Json
                    if ($parsed.ok -and $parsed.devices) {
                        foreach ($d in @($parsed.devices)) {
                            $label = [string]$d.name
                            if ($d.muted) { $label += " [MUTED]" }
                            if ($d.is_default) { $label = "* " + $label }
                            [void]$script:voiceDeviceBox.Items.Add($label)
                            $script:voiceDeviceIds += [string]$d.id
                        }
                    }
                } catch {}
            }
            $idx = [Array]::IndexOf($script:voiceDeviceIds, $prevSel)
            $script:voiceDeviceBox.SelectedIndex = if ($idx -ge 0) { $idx } else { 0 }
        } finally {
            $script:voiceDeviceBox.EndUpdate()
        }
    } finally {
        $script:voiceRefreshingDevices = $false
    }
}

function Refresh-VoicePageState {
    if ($script:voiceRefreshingState) { return }
    $script:voiceRefreshingState = $true
    try {
        Update-MicMark
        if (-not $CaptureView -and -not $script:DeskUiSmoke -and $script:voiceDeviceBox -and -not $script:voiceDeviceBox.DroppedDown) {
            Refresh-VoiceDevices
        }
        $speechLine = Get-WhisperLine
        $bridgeLine = Get-VoiceBridgeLine
        $micDetail = if ($script:micHot) { "Mic LIVE" } else { "Mic MUTED" }
        $script:voiceStatusLabel.Text = "Speech/OCR: $speechLine  |  Voice Bridge: $bridgeLine  |  $micDetail`r`nStart or stop services from Workstation & AI control. Foodora runs cart-only."
    } finally {
        $script:voiceRefreshingState = $false
    }
}

function Start-VoiceBridgeServer {
    if (Test-Port 8089) {
        Update-Status
        Refresh-VoicePageState
        if ($script:voiceLogBox) { $script:voiceLogBox.AppendText("[Bridge] Already listening on 127.0.0.1:8089.`r`n") }
        return
    }
    $py = Get-VoicePythonExe
    $script = Join-Path $Repo "scripts\voice_assistant.py"
    if (-not $py -or -not (Test-Path -LiteralPath $script -PathType Leaf)) {
        [System.Windows.Forms.MessageBox]::Show("python or scripts\voice_assistant.py is missing.", "Voice Bridge")
        return
    }
    $info = [Diagnostics.ProcessStartInfo]::new($py)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $Repo
    foreach ($a in @($script, "server", "--port", "8089", "--repo", $Repo)) { $info.ArgumentList.Add($a) }
    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = $info
    try {
        if (-not $proc.Start()) { throw "Voice bridge process did not start." }
        if ($script:voiceLogBox) { $script:voiceLogBox.AppendText("[Bridge] Started voice_assistant.py server on :8089 (PID $($proc.Id)).`r`n") }
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Voice bridge failed: $($_.Exception.Message)", "Voice Bridge")
    } finally { $proc.Dispose() }
    Start-Sleep -Milliseconds 350
    Update-Status
    Refresh-VoicePageState
}

function Stop-VoiceBridgeServer {
    $proc = Get-PortListener 8089
    if (-not $proc -or [string]$proc.CommandLine -notlike "*voice_assistant.py*") {
        if ($script:voiceLogBox) { $script:voiceLogBox.AppendText("[Bridge] :8089 is already stopped.`r`n") }
        Update-Status
        Refresh-VoicePageState
        return
    }
    if (-not (Confirm-Stop "Stop Voice Bridge on :8089? Brave Voice Bridge disconnects until started again." "Voice Bridge")) { return }
    Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    if ($script:voiceLogBox) { $script:voiceLogBox.AppendText("[Bridge] Stopped :8089 (PID $($proc.ProcessId)).`r`n") }
    Start-Sleep -Milliseconds 250
    Update-Status
    Refresh-VoicePageState
}

function Copy-VoiceBridgeToken {
    $tokFile = Join-Path $Repo "logs\voice-bridge-token.txt"
    if (-not (Test-Path -LiteralPath $tokFile -PathType Leaf)) {
        $py = Get-VoicePythonExe
        $script = Join-Path $Repo "scripts\voice_assistant.py"
        if ($py -and (Test-Path -LiteralPath $script -PathType Leaf)) {
            & $py $script token | Out-Null
        }
    }
    if (-not (Test-Path -LiteralPath $tokFile -PathType Leaf)) {
        [System.Windows.Forms.MessageBox]::Show("Could not find or generate logs\voice-bridge-token.txt.", "Voice Bridge")
        return
    }
    $tok = ([IO.File]::ReadAllText($tokFile)).Trim()
    if ([string]::IsNullOrWhiteSpace($tok)) {
        [System.Windows.Forms.MessageBox]::Show("logs\voice-bridge-token.txt is empty.", "Voice Bridge")
        return
    }
    [System.Windows.Forms.Clipboard]::SetText($tok)
    $script:voiceLogBox.AppendText("[Token] Copied logs\voice-bridge-token.txt to clipboard (paste into Brave Voice Bridge popup).`r`n")
}

function Start-VoiceTextCommand([string]$Text) {
    if ($script:voiceJob) {
        $script:voiceLogBox.AppendText("[Voice] Busy — wait for the active voice job to finish.`r`n")
        return
    }
    $clean = ($Text ?? "").Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return }
    $py = Get-VoicePythonExe
    $va = Join-Path $Repo "scripts\voice_assistant.py"
    if (-not $py -or -not (Test-Path -LiteralPath $va -PathType Leaf)) {
        $script:voiceLogBox.AppendText("[Voice] Missing python or scripts\voice_assistant.py.`r`n")
        return
    }
    $speak = [bool]$script:voiceSpeakBox.Checked
    $script:voiceLogBox.AppendText("> $clean`r`n")
    $script:voiceWorker.Commands.Clear()
    $script:voiceWorker.Streams.Error.Clear()
    [void]$script:voiceWorker.AddScript({
        param($PyPath, $VaPath, $CmdText, $DoSpeak)
        $args = @($VaPath, "command", "--text", $CmdText, "--port", "8089")
        if ($DoSpeak) { $args += "--speak" }
        $raw = & $PyPath @args 2>&1
        return ($raw -join "`n")
    }).AddArgument($py).AddArgument($va).AddArgument($clean).AddArgument($speak)
    $script:voiceJob = $script:voiceWorker.BeginInvoke()
}

function Start-VoicePttRecord {
    if ($script:voiceJob) {
        try { [IO.File]::WriteAllText($script:voiceStopFile, "stop") } catch {}
        $script:voiceLogBox.AppendText("[PTT] Stop requested...`r`n")
        return
    }
    $exe = Join-Path $Repo "godbrain_core\cpp_tools\desk-voice.exe"
    $py = Get-VoicePythonExe
    $va = Join-Path $Repo "scripts\voice_assistant.py"
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        $script:voiceLogBox.AppendText("[PTT] Missing desk-voice.exe. Run .\scripts\Build-DeskVoice.ps1.`r`n")
        return
    }
    if (-not (Test-Port 8001)) {
        $script:voiceLogBox.AppendText("[PTT] Speech :8001 is down — click Speech Start first.`r`n")
        return
    }
    Remove-Item -LiteralPath $script:voiceStopFile -Force -ErrorAction SilentlyContinue
    $devIdx = $script:voiceDeviceBox.SelectedIndex
    $devId = if ($devIdx -ge 0 -and $devIdx -lt $script:voiceDeviceIds.Count) { $script:voiceDeviceIds[$devIdx] } else { "default" }
    $speak = [bool]$script:voiceSpeakBox.Checked
    $wavPath = Join-Path $env:TEMP ("godbrain-ptt-" + [guid]::NewGuid().ToString("N") + ".wav")
    $script:voiceLogBox.AppendText("[PTT] Listening... (auto-stops on silence, or press Stop / PTT hotkey again)`r`n")
    $script:voiceWorker.Commands.Clear()
    $script:voiceWorker.Streams.Error.Clear()
    [void]$script:voiceWorker.AddScript({
        param($ExePath, $PyPath, $VaPath, $Dev, $Wav, $StopPath, $DoSpeak)
        try {
            $recRaw = & $ExePath record --out $Wav --device $Dev --max-sec 15 --silence-ms 1400 --stop-file $StopPath 2>&1
            $recObj = ($recRaw -join "`n") | ConvertFrom-Json -ErrorAction SilentlyContinue
            if (-not $recObj -or -not $recObj.ok) {
                return "[PTT] Record failed: $($recRaw -join ' ')"
            }
            $args = @($VaPath, "transcribe-and-run", "--wav", $Wav, "--port", "8089")
            if ($DoSpeak) { $args += "--speak" }
            $resRaw = & $PyPath @args 2>&1
            return ($resRaw -join "`n")
        } finally {
            Remove-Item -LiteralPath $Wav, $StopPath -Force -ErrorAction SilentlyContinue
        }
    }).AddArgument($exe).AddArgument($py).AddArgument($va).AddArgument($devId).AddArgument($wavPath).AddArgument($script:voiceStopFile).AddArgument($speak)
    $script:voiceJob = $script:voiceWorker.BeginInvoke()
}

function Update-VoiceCommandJob {
    if (-not $script:voiceJob -or -not $script:voiceJob.IsCompleted) { return }
    $job = $script:voiceJob
    $script:voiceJob = $null
    try {
        $out = @($script:voiceWorker.EndInvoke($job)) -join "`n"
        if (-not [string]::IsNullOrWhiteSpace($out)) {
            $parsed = $null
            try { $parsed = $out | ConvertFrom-Json } catch {}
            if ($parsed -and $parsed.PSObject.Properties["reply"]) {
                $heardText = if ($parsed.PSObject.Properties["heard"] -and $parsed.heard) {
                    [string]$parsed.heard
                } elseif ($parsed.PSObject.Properties["text"] -and $parsed.text) {
                    [string]$parsed.text
                } else { "" }
                $heard = if ($heardText) { "Heard: $heardText`r`n" } else { "" }
                $script:voiceLogBox.AppendText("${heard}Reply: $($parsed.reply)`r`n`r`n")
            } else {
                $script:voiceLogBox.AppendText("$($out.Trim())`r`n`r`n")
            }
        }
    } catch {
        $script:voiceLogBox.AppendText("[Voice error] $($_.Exception.GetBaseException().Message)`r`n")
    } finally {
        Refresh-VoicePageState
    }
}

$script:voiceCmdInput = New-Object System.Windows.Forms.TextBox
$script:voiceCmdInput.Location = [Drawing.Point]::new(152, 136)
$script:voiceCmdInput.Size = [Drawing.Size]::new(316, 26)
$script:voiceCmdInput.PlaceholderText = "status, launch notepad, find burger deals on foodora"
Style-Box $script:voiceCmdInput
$script:voiceCmdInput.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq [Windows.Forms.Keys]::Enter) {
        $e.SuppressKeyPress = $true
        $txt = $script:voiceCmdInput.Text
        $script:voiceCmdInput.Clear()
        Start-VoiceTextCommand $txt
    }
})
$pageVoice.Controls.Add($script:voiceCmdInput)

$script:voiceHotkeyBox = New-Object System.Windows.Forms.ComboBox
$script:voiceHotkeyBox.DropDownStyle = "DropDownList"
$script:voiceHotkeyBox.Items.AddRange(@("Off", "Win+V", "Ctrl+Alt+V", "Ctrl+Shift+Space", "F8"))
$script:voiceHotkeyBox.Location = [Drawing.Point]::new(152, 176)
$script:voiceHotkeyBox.Size = [Drawing.Size]::new(316, 26)
$script:voiceHotkeyBox.BackColor = $fieldBg
$script:voiceHotkeyBox.ForeColor = $ink
$pageVoice.Controls.Add($script:voiceHotkeyBox)

Add-Button $pageVoice "Record" 476 96 92 { Start-VoicePttRecord } $true 26
Add-Button $pageVoice "Send" 476 136 92 {
    $txt = $script:voiceCmdInput.Text
    $script:voiceCmdInput.Clear()
    Start-VoiceTextCommand $txt
} $true 26
Add-Button $pageVoice "Set hotkey" 476 176 92 {
    Write-VoiceUiPrefs
    if (-not $CaptureView -and -not $script:DeskUiSmoke) { Register-VoicePttHotkey }
    Refresh-VoicePageState
} $true 26

$script:voiceSpeakBox = New-Object System.Windows.Forms.CheckBox
$script:voiceSpeakBox.Text = "Speak replies (Piper EN)"
$script:voiceSpeakBox.ForeColor = $ink
$script:voiceSpeakBox.BackColor = $bg
$script:voiceSpeakBox.Location = [Drawing.Point]::new(20, 218)
$script:voiceSpeakBox.Size = [Drawing.Size]::new(236, 22)
$pageVoice.Controls.Add($script:voiceSpeakBox)

Add-Button $pageVoice "Unmute" 292 216 84 { try { [MicDesk]::UnmuteDefault() } catch {}; Refresh-VoicePageState } $false 26
Add-Button $pageVoice "Mute" 384 216 84 { try { [MicDesk]::SetAll($true) } catch {}; Refresh-VoicePageState } $false 26
Add-Button $pageVoice "Refresh" 476 216 92 { Refresh-VoiceDevices; Refresh-VoicePageState } $false 26

$script:voiceHotkeyStatus = New-Object System.Windows.Forms.Label
$script:voiceHotkeyStatus.Location = [Drawing.Point]::new(20, 257)
$script:voiceHotkeyStatus.Size = [Drawing.Size]::new(444, 22)
$script:voiceHotkeyStatus.ForeColor = $mute
$script:voiceHotkeyStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9)
$script:voiceHotkeyStatus.Text = "PTT hotkey: not registered"
$pageVoice.Controls.Add($script:voiceHotkeyStatus)

Add-Button $pageVoice "Clear log" 476 254 92 { $script:voiceLogBox.Clear() } $false 26

$script:voiceLogBox = New-Object System.Windows.Forms.TextBox
$script:voiceLogBox.Multiline = $true
$script:voiceLogBox.ReadOnly = $true
$script:voiceLogBox.ScrollBars = "Vertical"
$script:voiceLogBox.Location = [Drawing.Point]::new(20, 294)
$script:voiceLogBox.Size = [Drawing.Size]::new(($script:pageW - 40), 294)
$script:voiceLogBox.Anchor = "Top, Bottom, Left, Right"
Style-Box $script:voiceLogBox
$script:voiceLogBox.Text = "Voice assistant ready.`r`n1. Start Speech/OCR (:8001) and Voice Bridge (:8089) from Workstation & AI control.`r`n2. Click Copy token and paste it into the Brave Voice Bridge popup.`r`n3. Use Record, your PTT hotkey, or type a command above. Foodora stops before Pay."
$pageVoice.Controls.Add($script:voiceLogBox)

$voicePrefs = Read-VoiceUiPrefs
$script:voiceSavedDevice = [string]$voicePrefs.Device
$hkIdx = $script:voiceHotkeyBox.Items.IndexOf($voicePrefs.Hotkey)
$script:voiceHotkeyBox.SelectedIndex = if ($hkIdx -ge 0) { $hkIdx } else { 0 }
$script:voiceSpeakBox.Checked = [bool]$voicePrefs.Speak
if (-not $CaptureView -and -not $script:DeskUiSmoke) {
    Refresh-VoiceDevices $script:voiceSavedDevice
}
$script:voiceHotkeyBox.Add_SelectedIndexChanged({
    Write-VoiceUiPrefs
    if (-not $CaptureView -and -not $script:DeskUiSmoke) { Register-VoicePttHotkey }
})
$script:voiceSpeakBox.Add_CheckedChanged({ Write-VoiceUiPrefs })
$script:voiceDeviceBox.Add_DropDown({
    if (-not $CaptureView -and -not $script:DeskUiSmoke) { Refresh-VoiceDevices }
})
$script:voiceDeviceBox.Add_SelectedIndexChanged({
    if ($script:voiceRefreshingDevices) { return }
    $idx = $script:voiceDeviceBox.SelectedIndex
    if ($idx -ge 0 -and $idx -lt $script:voiceDeviceIds.Count) { $script:voiceSavedDevice = $script:voiceDeviceIds[$idx] }
    Write-VoiceUiPrefs
})

Add-Head $pageMedia "Media studio" 16
$script:mediaOutDir = Join-Path $HOME "Downloads\Media"
Add-Button $pageMedia "Open folder" 466 14 102 {
    [void][IO.Directory]::CreateDirectory($script:mediaOutDir)
    Start-Process explorer.exe -ArgumentList @("`"$($script:mediaOutDir)`"")
} $false 26
$mediaHint = New-Object System.Windows.Forms.Label
$mediaHint.UseMnemonic = $false
$mediaHint.Location = [Drawing.Point]::new(20, 48)
$mediaHint.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$mediaHint.ForeColor = $mute
$mediaHint.Text = "Download via yt-dlp or edit local clips via ffmpeg / media-cut. Originals are never overwritten."
$pageMedia.Controls.Add($mediaHint)

foreach ($spec in @(@{ Text = "Video URL"; Y = 96 }, @{ Text = "Local file"; Y = 136 }, @{ Text = "Edit mode"; Y = 176 })) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $spec.Text
    $label.ForeColor = $ink
    $label.Location = [Drawing.Point]::new(20, ($spec.Y + 3))
    $label.Size = [Drawing.Size]::new(124, 22)
    $pageMedia.Controls.Add($label)
}

$script:mediaUrlBox = New-Object System.Windows.Forms.TextBox
$script:mediaUrlBox.Location = [Drawing.Point]::new(152, 96)
$script:mediaUrlBox.Size = [Drawing.Size]::new(316, 26)
$script:mediaUrlBox.PlaceholderText = "https://www.youtube.com/watch?v=..."
Style-Box $script:mediaUrlBox
$pageMedia.Controls.Add($script:mediaUrlBox)

$script:mediaFileBox = New-Object System.Windows.Forms.TextBox
$script:mediaFileBox.Location = [Drawing.Point]::new(152, 136)
$script:mediaFileBox.Size = [Drawing.Size]::new(316, 26)
$script:mediaFileBox.PlaceholderText = "Browse, drag & drop a file here, or Download"
Style-Box $script:mediaFileBox
$pageMedia.Controls.Add($script:mediaFileBox)

$script:mediaModeBox = New-Object System.Windows.Forms.ComboBox
$script:mediaModeBox.DropDownStyle = "DropDownList"
$script:mediaModeBox.Items.AddRange(@(
    "Extract range (Start -> End)",
    "Trim edges (Drop Start / Drop End)",
    "Remove silence (media-cut)",
    "Download Audio (MP3)",
    "Download Video (MP4)"
))
$script:mediaModeBox.SelectedIndex = 0
$script:mediaModeBox.Location = [Drawing.Point]::new(152, 176)
$script:mediaModeBox.Size = [Drawing.Size]::new(316, 26)
$script:mediaModeBox.BackColor = $fieldBg
$script:mediaModeBox.ForeColor = $ink
$pageMedia.Controls.Add($script:mediaModeBox)

$mediaStartLbl = New-Object System.Windows.Forms.Label
$mediaStartLbl.Text = "Start / Drop"
$mediaStartLbl.ForeColor = $ink
$mediaStartLbl.Location = [Drawing.Point]::new(20, 219)
$mediaStartLbl.Size = [Drawing.Size]::new(124, 22)
$pageMedia.Controls.Add($mediaStartLbl)

$script:mediaStartBox = New-Object System.Windows.Forms.TextBox
$script:mediaStartBox.Location = [Drawing.Point]::new(152, 216)
$script:mediaStartBox.Size = [Drawing.Size]::new(112, 26)
$script:mediaStartBox.PlaceholderText = "3:00 or 15s"
Style-Box $script:mediaStartBox
$pageMedia.Controls.Add($script:mediaStartBox)

$mediaEndLbl = New-Object System.Windows.Forms.Label
$mediaEndLbl.Text = "End / Tail"
$mediaEndLbl.ForeColor = $ink
$mediaEndLbl.Location = [Drawing.Point]::new(274, 219)
$mediaEndLbl.Size = [Drawing.Size]::new(74, 22)
$pageMedia.Controls.Add($mediaEndLbl)

$script:mediaEndBox = New-Object System.Windows.Forms.TextBox
$script:mediaEndBox.Location = [Drawing.Point]::new(356, 216)
$script:mediaEndBox.Size = [Drawing.Size]::new(112, 26)
$script:mediaEndBox.PlaceholderText = "10:00 or 30s"
Style-Box $script:mediaEndBox
$pageMedia.Controls.Add($script:mediaEndBox)

$script:mediaReencodeBox = New-Object System.Windows.Forms.CheckBox
$script:mediaReencodeBox.Text = "Frame-accurate re-encode (H.264/AAC)"
$script:mediaReencodeBox.ForeColor = $ink
$script:mediaReencodeBox.BackColor = $bg
$script:mediaReencodeBox.Location = [Drawing.Point]::new(20, 256)
$script:mediaReencodeBox.Size = [Drawing.Size]::new(300, 22)
$pageMedia.Controls.Add($script:mediaReencodeBox)

$script:mediaWorker = [PowerShell]::Create()
$script:mediaJob = $null
$script:mediaLastOutput = ""

function Start-MediaBackgroundJob([string]$Kind, [hashtable]$Params) {
    if ($script:mediaJob) {
        $script:mediaLogBox.AppendText("[Media] Busy: wait for current download/edit to finish.`r`n")
        return
    }
    $mediaScript = Join-Path $Repo "scripts\Media-Tools.ps1"
    $script:mediaLogBox.AppendText("[Media] Running $Kind...`r`n")
    $script:mediaWorker.Commands.Clear()
    $script:mediaWorker.Streams.Error.Clear()
    [void]$script:mediaWorker.AddScript({
        param($ScriptPath, $OpKind, $OpParams)
        $ErrorActionPreference = 'Stop'
        . $ScriptPath
        switch ($OpKind) {
            'download' {
                $path = Save-WebVideo -Url $OpParams.Url -Directory $OpParams.Directory -Format $OpParams.Format
                return [pscustomobject]@{ ok = $true; kind = 'download'; output = [string]$path; detail = "Downloaded -> $path" }
            }
            'extract' {
                $r = Edit-MediaTrim -InputFile $OpParams.InputFile -Mode Extract -Start $OpParams.Start -End $OpParams.End -Reencode:([bool]$OpParams.Reencode)
                return [pscustomobject]@{ ok = $true; kind = 'edit'; output = [string]$r.output; detail = "Extracted $($r.start_seconds)s..$($r.end_seconds)s ($($r.output_seconds)s) -> $($r.output)" }
            }
            'trim' {
                $r = Edit-MediaTrim -InputFile $OpParams.InputFile -Mode TrimEdges -Start $OpParams.Start -End $OpParams.End -Reencode:([bool]$OpParams.Reencode)
                return [pscustomobject]@{ ok = $true; kind = 'edit'; output = [string]$r.output; detail = "Trimmed edges ($($r.start_seconds)s..$($r.end_seconds)s, $($r.output_seconds)s) -> $($r.output)" }
            }
            'silence' {
                $r = Remove-MediaSilence -InputFile $OpParams.InputFile
                $msg = if ($r.status -eq 'created') { "Removed silence ($($r.output_seconds)s) -> $($r.output)" } else { "Status: $($r.status)" }
                return [pscustomobject]@{ ok = $true; kind = 'edit'; output = [string]$r.output; detail = $msg }
            }
        }
    }).AddArgument($mediaScript).AddArgument($Kind).AddArgument($Params)
    $script:mediaJob = $script:mediaWorker.BeginInvoke()
}

function Update-MediaJob {
    if (-not $script:mediaJob -or -not $script:mediaJob.IsCompleted) { return }
    try {
        $res = @($script:mediaWorker.EndInvoke($script:mediaJob))
        $okItem = @($res | Where-Object { $_ -and $_.PSObject.Properties['ok'] -and $_.ok } | Select-Object -Last 1)
        if ($okItem.Count -gt 0) {
            $item = $okItem[0]
            $script:mediaLogBox.AppendText("[OK] $($item.detail)`r`n")
            if ($item.output) {
                $script:mediaLastOutput = [string]$item.output
                if ($item.kind -eq 'download' -and (Test-Path -LiteralPath $item.output -PathType Leaf)) {
                    $script:mediaFileBox.Text = [string]$item.output
                }
            }
        } elseif ($script:mediaWorker.HadErrors) {
            throw ($script:mediaWorker.Streams.Error | Out-String).Trim()
        }
    } catch {
        $script:mediaLogBox.AppendText("[ERROR] $($_.Exception.GetBaseException().Message)`r`n")
    } finally {
        $script:mediaJob = $null
    }
}

Add-Button $pageMedia "Download" 476 96 92 {
    $url = $script:mediaUrlBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($url)) {
        $script:mediaLogBox.AppendText("[Media] Paste an HTTP(S) video URL first.`r`n")
        return
    }
    $fmt = switch ($script:mediaModeBox.SelectedIndex) {
        3 { 'mp3' }
        4 { 'mp4' }
        default { 'mkv' }
    }
    Start-MediaBackgroundJob 'download' @{ Url = $url; Directory = $script:mediaOutDir; Format = $fmt }
} $true 26

Add-Button $pageMedia "Browse" 476 136 92 {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.InitialDirectory = if (Test-Path -LiteralPath $script:mediaOutDir) { $script:mediaOutDir } else { $HOME }
    $dlg.Filter = "Media files|*.mp4;*.mkv;*.webm;*.mov;*.wav;*.mp3;*.m4a;*.flac|All files|*.*"
    if ($dlg.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
        $script:mediaFileBox.Text = $dlg.FileName
    }
    $dlg.Dispose()
} $false 26

Add-Button $pageMedia "Run edit" 476 176 92 {
    $idx = $script:mediaModeBox.SelectedIndex
    if ($idx -in @(3, 4)) {
        $url = $script:mediaUrlBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($url)) { $script:mediaLogBox.AppendText("[Media] Paste an HTTP(S) URL first.`r`n"); return }
        Start-MediaBackgroundJob 'download' @{ Url = $url; Directory = $script:mediaOutDir; Format = $(if ($idx -eq 3) { 'mp3' } else { 'mp4' }) }
        return
    }
    $file = $script:mediaFileBox.Text.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($file)) { $script:mediaLogBox.AppendText("[Media] Choose or drop a local file (or Download one) first.`r`n"); return }
    $kind = switch ($idx) {
        0 { 'extract' }
        1 { 'trim' }
        2 { 'silence' }
        default { 'extract' }
    }
    Start-MediaBackgroundJob $kind @{
        InputFile = $file
        Start     = $script:mediaStartBox.Text.Trim()
        End       = $script:mediaEndBox.Text.Trim()
        Reencode  = $script:mediaReencodeBox.Checked
    }
} $true 26

Add-Button $pageMedia "Reveal out" 476 216 92 {
    $target = if ($script:mediaLastOutput -and (Test-Path -LiteralPath $script:mediaLastOutput -PathType Leaf)) {
        $script:mediaLastOutput
    } elseif ($script:mediaFileBox.Text -and (Test-Path -LiteralPath $script:mediaFileBox.Text -PathType Leaf)) {
        $script:mediaFileBox.Text
    } else { "" }
    if ($target) { Start-Process explorer.exe -ArgumentList @("/select,`"$target`"") }
    else { [void][IO.Directory]::CreateDirectory($script:mediaOutDir); Start-Process explorer.exe -ArgumentList @("`"$($script:mediaOutDir)`"") }
} $false 26

Add-Button $pageMedia "Clear log" 476 254 92 { $script:mediaLogBox.Clear() } $false 26

$script:mediaLogBox = New-Object System.Windows.Forms.TextBox
$script:mediaLogBox.Multiline = $true
$script:mediaLogBox.ReadOnly = $true
$script:mediaLogBox.ScrollBars = "Vertical"
$script:mediaLogBox.Location = [Drawing.Point]::new(20, 294)
$script:mediaLogBox.Size = [Drawing.Size]::new(($script:pageW - 40), 294)
$script:mediaLogBox.Anchor = "Top, Bottom, Left, Right"
Style-Box $script:mediaLogBox
$script:mediaLogBox.Text = "Media studio ready.`r`n- Drag & drop any local video/audio file anywhere on this page (or click Browse).`r`n- Or paste a URL + Download (auto-loads file into Local file).`r`n- Extract range: Start=3:00, End=10:00 -> extracts minute 3 to 10.`r`n- Trim edges: Start=15s, End=30s -> removes 15s from start and 30s from end.`r`n- Remove silence: sample-accurate native C++ media-cut. Originals untouched.`r`n"
$pageMedia.Controls.Add($script:mediaLogBox)

$mediaDragEnter = {
    param($sender, $e)
    if ($e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) {
        $e.Effect = [Windows.Forms.DragDropEffects]::Copy
    } else {
        $e.Effect = [Windows.Forms.DragDropEffects]::None
    }
}
$mediaDragDrop = {
    param($sender, $e)
    if (-not $e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { return }
    $dropped = @($e.Data.GetData([Windows.Forms.DataFormats]::FileDrop))
    $firstFile = $dropped | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
    if ($firstFile) {
        $script:mediaFileBox.Text = [string]$firstFile
        if ($script:mediaModeBox.SelectedIndex -in @(3, 4)) { $script:mediaModeBox.SelectedIndex = 1 }
        $script:mediaLogBox.AppendText("[Media] Loaded local file: $firstFile`r`n")
    }
}
foreach ($dropTarget in @($pageMedia, $script:mediaFileBox, $script:mediaLogBox)) {
    $dropTarget.AllowDrop = $true
    $dropTarget.Add_DragEnter($mediaDragEnter)
    $dropTarget.Add_DragDrop($mediaDragDrop)
}

Add-Head $pageGames "Gaming" 16
$gameHint = New-Object System.Windows.Forms.Label
$gameHint.UseMnemonic = $false
$gameHint.Text = "Auto-scans Steam & Battle.net (+ custom .exe). Pick a game and Launch."
$gameHint.ForeColor = $mute
$gameHint.Location = New-Object System.Drawing.Point(20, 52)
$gameHint.Size = New-Object System.Drawing.Size(($script:pageW - 40), 22)
$pageGames.Controls.Add($gameHint)

$script:gameButtons = @{}
$script:gameCatalog = @()
$script:gamePick = ""
$script:gameSettingsPath = Get-DeskGamesSettingsPath $Repo
$script:gameCustomPath = Get-DeskGamesCustomPath $Repo
$script:gameProfiles = @{}
$script:gameSyncingUi = $false
try {
    $loadedGames = Read-DeskGameSettings $script:gameSettingsPath
    $script:gameProfiles = $loadedGames.profiles
    $script:gamePick = $loadedGames.selected_game
} catch {
    $script:gameProfiles = @{}
}

$script:gameCatalogGrid = [System.Windows.Forms.Panel]::new()
$script:gameCatalogGrid.Location = [Drawing.Point]::new(16, 76)
$script:gameCatalogGrid.Size = [Drawing.Size]::new(568, 138)
$script:gameCatalogGrid.AutoScroll = $true
$script:gameCatalogGrid.BackColor = $bg
$pageGames.Controls.Add($script:gameCatalogGrid)

$script:gameStatusLabel = [System.Windows.Forms.Label]::new()
$script:gameStatusLabel.ForeColor = $mute
$script:gameStatusLabel.Location = [Drawing.Point]::new(20, 566)
$script:gameStatusLabel.Size = [Drawing.Size]::new(556, 22)
$pageGames.Controls.Add($script:gameStatusLabel)

function Refresh-DeskGameHoldLine {
    if (-not $script:gameStatusLabel) { return }
    try {
        $cs2Line = Get-Cs2DeskLine
        $script:gameStatusLabel.Text = "Gaming hold: $cs2Line   (Manual resume only — never auto-resumes on game exit.)"
    } catch {
        $script:gameStatusLabel.Text = "Gaming hold: unread"
    }
}

function Get-SelectedDeskGame {
    if (-not $script:gamePick) { return $null }
    return ($script:gameCatalog | Where-Object { $_.id -ceq $script:gamePick } | Select-Object -First 1)
}

function Save-CurrentDeskGameControls {
    if ($script:gameSyncingUi) { return }
    $entry = Get-SelectedDeskGame
    if (-not $entry -or -not $script:gamePauseBox) { return }
    $modeVal = if ($script:gameLaunchModeBox.SelectedIndex -eq 1 -or $entry.source -ceq "Custom") { "direct" } else { "launcher" }
    $script:gameProfiles[[string]$entry.id] = @{
        pause_godbrain = [bool]$script:gamePauseBox.Checked
        keep_tailscale = [bool]$script:gameKeepTsBox.Checked
        exclude_core0  = [bool]$script:gameCore0Box.Checked
        launch_mode    = $modeVal
    }
    try {
        Save-DeskGameSettings -Path $script:gameSettingsPath -SelectedGame ([string]$entry.id) -Profiles $script:gameProfiles
    } catch {}
    Show-DeskGameDetails
}

function Show-DeskGameDetails {
    if (-not $script:gameDetailBox) { return }
    $entry = Get-SelectedDeskGame
    if (-not $entry) {
        $script:gameDetailBox.Text = "No game selected. Click Reload games or Add .exe."
        if ($script:gameRemoveBtn) { $script:gameRemoveBtn.Enabled = $false }
        return
    }
    $prof = Get-DeskGameEffectiveProfile -Game $entry -Profiles $script:gameProfiles
    $script:gameSyncingUi = $true
    try {
        $script:gamePauseBox.Checked = [bool]$prof.pause_godbrain
        $script:gameKeepTsBox.Checked = [bool]$prof.keep_tailscale
        $script:gameKeepTsBox.Enabled = [bool]$prof.pause_godbrain
        $script:gameCore0Box.Checked = [bool]$prof.exclude_core0
        if ($entry.source -ceq "Custom") {
            $script:gameLaunchModeBox.SelectedIndex = 1
            $script:gameLaunchModeBox.Enabled = $false
        } else {
            $script:gameLaunchModeBox.Enabled = $true
            $script:gameLaunchModeBox.SelectedIndex = if ($prof.launch_mode -ceq "direct") { 1 } else { 0 }
        }
        if ($script:gameRemoveBtn) { $script:gameRemoveBtn.Enabled = [bool]$entry.removable }
    } finally {
        $script:gameSyncingUi = $false
    }

    $cmdLine = ""
    try {
        $plan = Get-DeskGameLaunchPlan -Game $entry -Profile $prof
        $argStr = if ($plan.ArgumentList.Count -gt 0) { " " + ($plan.ArgumentList -join " ") } else { "" }
        $cmdLine = "`"$($plan.FilePath)`"$argStr"
    } catch {
        $cmdLine = "Unavailable: $($_.Exception.Message)"
    }
    $exeDisplay = if ($entry.exe_path) { [string]$entry.exe_path } else { "(not detected)" }
    $dirDisplay = if ($entry.install_dir) { [string]$entry.install_dir } else { "(unknown)" }
    $script:gameDetailBox.Text = @(
        "Title  : $($entry.label) [$($entry.source)]"
        "Folder : $dirDisplay"
        "Direct : $exeDisplay"
        "Launch : $cmdLine"
    ) -join "`r`n"
    Refresh-DeskGameHoldLine
}

function Set-GamePick([string]$GameId) {
    $script:gamePick = $GameId
    foreach ($key in @($script:gameButtons.Keys)) {
        Paint-Button $script:gameButtons[$key] ($key -ceq $GameId)
    }
    Show-DeskGameDetails
    try {
        Save-DeskGameSettings -Path $script:gameSettingsPath -SelectedGame $GameId -Profiles $script:gameProfiles
    } catch {}
}

function Add-GamePick([string]$key, [string]$text, [int]$x, [int]$y, [int]$w, [System.Windows.Forms.Control]$Container = $script:gameCatalogGrid) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Tag = $key
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 34)
    $b.Add_Click({
        param($sender, $e)
        Set-GamePick ([string]$sender.Tag)
    })
    $Container.Controls.Add($b)
    $script:gameButtons[$key] = $b
}

function Rebuild-DeskGameButtons {
    $script:gameCatalogGrid.Controls.Clear()
    $script:gameButtons = @{}
    $entries = @()
    try { $entries = @(Read-DeskGameCatalog -RepoRoot $Repo) } catch { $entries = @() }
    $script:gameCatalog = $entries
    $idx = 0
    foreach ($entry in $entries) {
        $col = $idx % 2
        $row = [int][math]::Floor($idx / 2)
        $x = if ($col -eq 0) { 4 } else { 288 }
        $y = 2 + ($row * 44)
        $tag = if ($entry.source -ceq "Battle.net") { "B.net" } else { [string]$entry.source }
        Add-GamePick ([string]$entry.id) ("{0}  [{1}]" -f $entry.label, $tag) $x $y 272 $script:gameCatalogGrid
        $idx++
    }
    if ($entries.Count -eq 0) {
        $empty = [System.Windows.Forms.Label]::new()
        $empty.Text = "No Steam or Battle.net games discovered. Click Add .exe to register a game."
        $empty.ForeColor = $mute
        $empty.Location = [Drawing.Point]::new(6, 10)
        $empty.Size = [Drawing.Size]::new(540, 24)
        $script:gameCatalogGrid.Controls.Add($empty)
    }
    if ($script:gamePick -and $script:gameButtons.ContainsKey($script:gamePick)) {
        Set-GamePick $script:gamePick
    } elseif ($entries.Count -gt 0) {
        Set-GamePick ([string]$entries[0].id)
    } else {
        $script:gamePick = ""
        Show-DeskGameDetails
    }
}

Add-Button $pageGames "Launch Game" 216 16 164 {
    $entry = Get-SelectedDeskGame
    if (-not $entry) {
        [System.Windows.Forms.MessageBox]::Show("Select a game first.", "Gaming")
        return
    }
    Save-CurrentDeskGameControls
    $prof = Get-DeskGameEffectiveProfile -Game $entry -Profiles $script:gameProfiles
    $req = [pscustomobject]@{
        Kind          = "game_launch"
        GameId        = [string]$entry.id
        PauseGodBrain = [bool]$prof.pause_godbrain
        KeepTailscale = [bool]$prof.keep_tailscale
        ExcludeCore0  = [bool]$prof.exclude_core0
        LaunchMode    = [string]$prof.launch_mode
        Title         = [string]$entry.label
    }
    $script:gameStatusLabel.Text = "Launching $($entry.label)..."
    Start-DeskAction $req $rowCs2 "Launching $($entry.label)..."
} $true

Add-Button $pageGames "Reload games" 392 16 184 {
    Rebuild-DeskGameButtons
} $false

Add-Button $pageGames "Add .exe" 20 222 120 {
    $dlg = [System.Windows.Forms.OpenFileDialog]::new()
    $dlg.Title = "Select Game Executable"
    $dlg.Filter = "Game Executable (*.exe)|*.exe"
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK -and $dlg.FileName) {
        try {
            $newId = Add-DeskCustomGame -Path $script:gameCustomPath -ExePath $dlg.FileName
            $script:gamePick = $newId
            Rebuild-DeskGameButtons
        } catch {
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "Gaming")
        }
    }
} $false 28

Add-Button $pageGames "Remove custom" 150 222 138 {
    $entry = Get-SelectedDeskGame
    if (-not $entry -or -not $entry.removable) { return }
    Remove-DeskCustomGame -Path $script:gameCustomPath -GameId ([string]$entry.id)
    $script:gamePick = ""
    Rebuild-DeskGameButtons
} $false 28
$script:gameRemoveBtn = $pageGames.Controls[$pageGames.Controls.Count - 1]

Add-Button $pageGames "Release Gaming Hold" 392 222 184 {
    try {
        if (Get-Command Test-Cs2Running -ErrorAction SilentlyContinue) {
            if (Test-Cs2Running) {
                [System.Windows.Forms.MessageBox]::Show("CS2 is currently running. Close the game before releasing the hold.", "Gaming")
                return
            }
        }
        $script:gameStatusLabel.Text = "Releasing gaming hold..."
        Start-DeskAction ([pscustomobject]@{ Kind = "release_gaming_hold"; Title = "Gaming" }) $rowCs2 "Releasing hold..."
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "Gaming")
    }
} $false 28

$gameModeLbl = [System.Windows.Forms.Label]::new()
$gameModeLbl.Text = "Launch mode"
$gameModeLbl.ForeColor = $mute
$gameModeLbl.Location = [Drawing.Point]::new(20, 266)
$gameModeLbl.Size = [Drawing.Size]::new(240, 20)
$pageGames.Controls.Add($gameModeLbl)

$script:gameLaunchModeBox = [System.Windows.Forms.ComboBox]::new()
$script:gameLaunchModeBox.DropDownStyle = "DropDownList"
$script:gameLaunchModeBox.Items.AddRange(@("Launcher (Steam / Battle.net)", "Direct .exe"))
$script:gameLaunchModeBox.Location = [Drawing.Point]::new(20, 288)
$script:gameLaunchModeBox.Size = [Drawing.Size]::new(260, 26)
$script:gameLaunchModeBox.BackColor = $fieldBg
$script:gameLaunchModeBox.ForeColor = $ink
$script:gameLaunchModeBox.Add_SelectedIndexChanged({ Save-CurrentDeskGameControls })
$pageGames.Controls.Add($script:gameLaunchModeBox)

$script:gamePauseBox = [System.Windows.Forms.CheckBox]::new()
$script:gamePauseBox.Text = "Pause GodBrain GPU / Gym / Watch before launch"
$script:gamePauseBox.ForeColor = $ink
$script:gamePauseBox.Location = [Drawing.Point]::new(20, 326)
$script:gamePauseBox.Size = [Drawing.Size]::new(540, 24)
$script:gamePauseBox.Add_CheckedChanged({
    $script:gameKeepTsBox.Enabled = $script:gamePauseBox.Checked
    Save-CurrentDeskGameControls
})
$pageGames.Controls.Add($script:gamePauseBox)

$script:gameKeepTsBox = [System.Windows.Forms.CheckBox]::new()
$script:gameKeepTsBox.Text = "Keep Tailscale up during hold (off = full CS2 isolation)"
$script:gameKeepTsBox.ForeColor = $ink
$script:gameKeepTsBox.Location = [Drawing.Point]::new(40, 354)
$script:gameKeepTsBox.Size = [Drawing.Size]::new(520, 24)
$script:gameKeepTsBox.Add_CheckedChanged({ Save-CurrentDeskGameControls })
$pageGames.Controls.Add($script:gameKeepTsBox)

$script:gameCore0Box = [System.Windows.Forms.CheckBox]::new()
$script:gameCore0Box.Text = "Exclude Core 0 (zero-resident OS affinity, no Process Lasso)"
$script:gameCore0Box.ForeColor = $ink
$script:gameCore0Box.Location = [Drawing.Point]::new(20, 384)
$script:gameCore0Box.Size = [Drawing.Size]::new(540, 24)
$script:gameCore0Box.Add_CheckedChanged({ Save-CurrentDeskGameControls })
$pageGames.Controls.Add($script:gameCore0Box)

$script:gameDetailBox = [System.Windows.Forms.TextBox]::new()
$script:gameDetailBox.Multiline = $true
$script:gameDetailBox.ReadOnly = $true
$script:gameDetailBox.Location = [Drawing.Point]::new(20, 422)
$script:gameDetailBox.Size = [Drawing.Size]::new(556, 132)
Style-Box $script:gameDetailBox
$pageGames.Controls.Add($script:gameDetailBox)

Rebuild-DeskGameButtons

Add-Head $pageModel "Model" 16
$modelHint = New-Object System.Windows.Forms.Label
$modelHint.Text = "Catalog + C:\nvme EXL3 auto-scan. Pick a model and click Switch Now."
$modelHint.ForeColor = $mute
$modelHint.Location = New-Object System.Drawing.Point(84, 55)
$modelHint.Size = New-Object System.Drawing.Size(($script:pageW - 104), 22)
$pageModel.Controls.Add($modelHint)
$script:modelButtons = @{}
$script:modelCatalog = @()
$script:modelCatalogGrid = [System.Windows.Forms.Panel]::new()
$script:modelCatalogGrid.Location = [Drawing.Point]::new(16, 78)
$script:modelCatalogGrid.Size = [Drawing.Size]::new(568, 96)
$script:modelCatalogGrid.AutoScroll = $true
$script:modelCatalogGrid.BackColor = $bg
$pageModel.Controls.Add($script:modelCatalogGrid)
function Set-ModelPick([string]$Name) {
    if ($script:modelContext -and -not (Test-DeskImageModel $script:modelPick) -and -not $script:modelSettingsError -and $script:modelPick) {
        try { Save-DeskModelControls -MemoryOnly } catch {}
    }
    $script:modelPick = $Name
    foreach ($key in @($script:modelButtons.Keys)) {
        Paint-Button $script:modelButtons[$key] ($key -eq $Name)
    }
    if ($script:modelContext) { Show-DeskModelControls }
}
function Add-ModelPick([string]$key, [string]$text, [int]$x, [int]$y, [int]$w, [System.Windows.Forms.Control]$Container = $script:modelCatalogGrid) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Tag = $key
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 34)
    $b.Add_Click({
        param($sender, $e)
        try { Set-ModelPick ([string]$sender.Tag) }
        catch { [System.Windows.Forms.MessageBox]::Show($_.Exception.Message) }
    })
    $Container.Controls.Add($b)
    $script:modelButtons[$key] = $b
}
function Rebuild-DeskModelButtons {
    $script:modelCatalogGrid.Controls.Clear()
    $script:modelButtons = @{}
    $entries = @()
    try { $entries = @(Read-DeskModelCatalog -InstalledOnly) } catch { $entries = @() }
    $script:modelCatalog = $entries
    $idx = 0
    foreach ($entry in $entries) {
        $col = $idx % 2
        $row = [int][math]::Floor($idx / 2)
        $x = if ($col -eq 0) { 4 } else { 288 }
        $y = 2 + ($row * 44)
        Add-ModelPick ([string]$entry.id) ([string]$entry.label) $x $y 272 $script:modelCatalogGrid
        $idx++
    }
    if ($entries.Count -eq 0) {
        $empty = [System.Windows.Forms.Label]::new()
        $empty.Text = "No installed models found in desk-models.json."
        $empty.ForeColor = $mute
        $empty.Location = [Drawing.Point]::new(6, 10)
        $empty.Size = [Drawing.Size]::new(540, 24)
        $script:modelCatalogGrid.Controls.Add($empty)
    }
    if ($script:modelPick -and $script:modelButtons.ContainsKey($script:modelPick)) {
        Set-ModelPick $script:modelPick
    } elseif ($entries.Count -gt 0) {
        Set-ModelPick ([string]$entries[0].id)
    } else {
        $script:modelPick = ""
        if ($script:modelContext) { Show-DeskModelControls }
    }
}
$exlHeading = [System.Windows.Forms.Label]::new()
$exlHeading.Text = "EXL3"
$exlHeading.Location = [Drawing.Point]::new(20, 55)
$exlHeading.Size = [Drawing.Size]::new(60, 22)
$pageModel.Controls.Add($exlHeading)
Add-Button $pageModel "Switch Now" 216 16 164 {
    Start-SelectedModel
} $true
Add-Button $pageModel "Reload models" 392 16 184 {
    Rebuild-DeskModelButtons
} $false
$script:modelSettingsPath = Join-Path $Repo "logs\desk-model-settings.json"
$script:modelSettingsError = ""
try { $script:modelProfiles = Read-DeskModelProfiles $script:modelSettingsPath }
catch { $script:modelProfiles = @{}; $script:modelSettingsError = $_.Exception.Message }
$savedPick = Read-DeskSelectedModel $script:modelSettingsPath
if ($savedPick) { $script:modelPick = $savedPick }
Rebuild-DeskModelButtons
function Add-ModelLabel([string]$Text, [int]$Y) {
    $label = [System.Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.ForeColor = $mute
    $label.Location = [Drawing.Point]::new(20, $Y)
    $label.Size = [Drawing.Size]::new(556, 22)
    $pageModel.Controls.Add($label)
}
Add-ModelLabel "Context tokens (prompt + thinking/output; multiple of 256)" 180
$script:modelContext = [System.Windows.Forms.TextBox]::new()
$script:modelContext.Location = [Drawing.Point]::new(20, 204)
$script:modelContext.Size = [Drawing.Size]::new(168, 26)
Style-Box $script:modelContext
$pageModel.Controls.Add($script:modelContext)
Add-ModelLabel "KV cache precision" 242
$pageModel.Controls[$pageModel.Controls.Count - 1].Size = [Drawing.Size]::new(168, 22)
$script:modelCache = [System.Windows.Forms.ComboBox]::new()
$script:modelCache.DropDownStyle = "DropDownList"
$script:modelCache.Items.AddRange(@("4", "8", "8,4", "fp16"))
$script:modelCache.Location = [Drawing.Point]::new(20, 266)
$script:modelCache.Size = [Drawing.Size]::new(168, 26)
$pageModel.Controls.Add($script:modelCache)
Add-ModelLabel "MTP draft tokens (auto-detected from config.json)" 242
$script:modelMtpLabel = $pageModel.Controls[$pageModel.Controls.Count - 1]
$script:modelMtpLabel.Location = [Drawing.Point]::new(208, 242)
$script:modelMtpLabel.Size = [Drawing.Size]::new(368, 22)
$script:modelMtp = [System.Windows.Forms.ComboBox]::new()
$script:modelMtp.DropDownStyle = "DropDownList"
$script:modelMtp.Items.AddRange(@("Off", "1", "2", "3", "4", "6", "8", "12"))
$script:modelMtp.Location = [Drawing.Point]::new(208, 266)
$script:modelMtp.Size = [Drawing.Size]::new(168, 26)
$pageModel.Controls.Add($script:modelMtp)
$script:modelMtpNote = [System.Windows.Forms.Label]::new()
$script:modelMtpNote.Font = [Drawing.Font]::new("Segoe UI", 8.5)
$script:modelMtpNote.ForeColor = $mute
$script:modelMtpNote.Location = [Drawing.Point]::new(384, 270)
$script:modelMtpNote.Size = [Drawing.Size]::new(192, 20)
$pageModel.Controls.Add($script:modelMtpNote)
$script:modelVision = [System.Windows.Forms.CheckBox]::new()
$script:modelVision.Text = "Vision tower on next 27B start (off by default)"
$script:modelVision.ForeColor = $ink
$script:modelVision.Location = [Drawing.Point]::new(208, 204)
$script:modelVision.Size = [Drawing.Size]::new(360, 26)
$pageModel.Controls.Add($script:modelVision)
Add-ModelLabel "GPU budget GiB" 304
$pageModel.Controls[$pageModel.Controls.Count - 1].Size = [Drawing.Size]::new(168, 22)
$script:modelBudget = [System.Windows.Forms.TextBox]::new()
$script:modelBudget.Location = [Drawing.Point]::new(20, 328)
$script:modelBudget.Size = [Drawing.Size]::new(168, 26)
Style-Box $script:modelBudget
$pageModel.Controls.Add($script:modelBudget)
Add-ModelLabel "RAM prefix cache GiB (reuse only)" 304
$script:modelCpuLabel = $pageModel.Controls[$pageModel.Controls.Count - 1]
$pageModel.Controls[$pageModel.Controls.Count - 1].Location = [Drawing.Point]::new(208, 304)
$pageModel.Controls[$pageModel.Controls.Count - 1].Size = [Drawing.Size]::new(368, 22)
$script:modelCpuCache = [System.Windows.Forms.TextBox]::new()
$script:modelCpuCache.Location = [Drawing.Point]::new(208, 328)
$script:modelCpuCache.Size = [Drawing.Size]::new(168, 26)
Style-Box $script:modelCpuCache
$pageModel.Controls.Add($script:modelCpuCache)
$script:modelSettingsHint = [System.Windows.Forms.Label]::new()
$script:modelSettingsHint.Font = [Drawing.Font]::new("Segoe UI", 9)
$script:modelSettingsHint.ForeColor = $mute
$script:modelSettingsHint.Location = [Drawing.Point]::new(20, 474)
$script:modelSettingsHint.Size = [Drawing.Size]::new(556, 80)
$pageModel.Controls.Add($script:modelSettingsHint)
$script:modelLive = [System.Windows.Forms.Label]::new()
$script:modelLive.Font = [Drawing.Font]::new("Segoe UI", 9)
$script:modelLive.ForeColor = $ink
$script:modelLive.Location = [Drawing.Point]::new(20, 558)
$script:modelLive.Size = [Drawing.Size]::new(556, 48)
$script:modelLive.Text = "Live settings pending status refresh..."
$pageModel.Controls.Add($script:modelLive)
function Save-DeskModelControls([switch]$MemoryOnly) {
    if ($script:modelSettingsError) { throw $script:modelSettingsError }
    if (Test-DeskImageModel $script:modelPick) { return }
    $entry = Get-DeskModelCatalogEntry $script:modelPick
    $supportsVision = if ($entry -and $entry.ContainsKey("supports_vision")) { [bool]$entry.supports_vision } else { $script:modelPick -eq "27b" }
    $mtpChoice = [string]$script:modelMtp.SelectedItem
    $mtpEnabled = (-not [string]::IsNullOrWhiteSpace($mtpChoice)) -and ($mtpChoice -ne "Off")
    $profile = @{ Context = $script:modelContext.Text; CacheQuant = [string]$script:modelCache.SelectedItem
        Mtp = $mtpEnabled; Budget = $script:modelBudget.Text; CpuCache = $script:modelCpuCache.Text }
    if ($mtpEnabled) { $profile.NumDraftTokens = [int]$mtpChoice }
    if ($supportsVision) { $profile.Vision = [bool]$script:modelVision.Checked }
    if ($script:modelPick -eq "qfn") { $profile.CpuExperts = $script:modelCpuCache.Text; $profile.CpuCache = "0" }
    [void](Get-DeskModelLaunchOptions $script:modelPick $profile)
    $script:modelProfiles[$script:modelPick] = $profile
    if (-not $MemoryOnly) {
        Write-DeskModelProfiles $script:modelSettingsPath $script:modelProfiles $script:modelPick
        $script:modelSettingsHint.Text = "Saved for the next Switch Now or Start from Status. The running model is unchanged."
    }
}
function Show-DeskModelControls {
    $entry = Get-DeskModelCatalogEntry $script:modelPick
    $isImage = ($script:modelPick -eq "image") -or ($entry -and $entry.kind -ceq "image")
    $enabled = (-not $isImage) -and (-not $script:modelSettingsError) -and (-not [string]::IsNullOrWhiteSpace($script:modelPick))
    foreach ($control in @($script:modelContext, $script:modelCache, $script:modelMtp, $script:modelBudget, $script:modelCpuCache, $script:modelVision)) {
        $control.Enabled = $enabled
    }
    $supportsMtp = if ($entry -and $entry.ContainsKey("supports_mtp")) { [bool]$entry.supports_mtp } else { $script:modelPick -ne "vl" }
    $supportsVision = if ($entry -and $entry.ContainsKey("supports_vision")) { [bool]$entry.supports_vision } else { $script:modelPick -eq "27b" }
    $supportsLarge = if ($entry -and $entry.ContainsKey("supports_large_preset")) { [bool]$entry.supports_large_preset } else { $script:modelPick -in @("27b", "uncensored") }
    $script:modelMtp.Enabled = $enabled -and $supportsMtp
    $script:modelVision.Enabled = $enabled -and $supportsVision
    $script:modelBudget.Enabled = $enabled -and $script:modelPick -ne "vl"
    foreach ($button in $pageModel.Controls) {
        if ($button.Text -eq "Large text (~70k)") { $button.Enabled = $enabled -and $supportsLarge }
        if ($button.Text -in @("Max context (kit)", "Quality preset")) {
            $button.Enabled = $enabled -and $script:modelPick -in @("27b", "qfn")
            $button.Text = if ($script:modelPick -eq "qfn") { "Quality preset" } else { "Max context (kit)" }
        }
        if ($button.Text -eq "Save") { $button.Enabled = $enabled }
    }
    if ($enabled) {
        $profile = if ($script:modelProfiles.ContainsKey($script:modelPick)) {
            $script:modelProfiles[$script:modelPick]
        } else { Get-DeskModelDefaults $script:modelPick }
        $script:modelContext.Text = [string]$profile.Context
        $script:modelCache.SelectedItem = [string]$profile.CacheQuant
        if ($supportsMtp -and [bool]$profile.Mtp) {
            $wantN = if ($profile.ContainsKey("NumDraftTokens") -and $profile.NumDraftTokens) {
                [string]$profile.NumDraftTokens
            } elseif ($script:modelPick -eq "qfn") { "3" } else { "4" }
            if ($script:modelMtp.Items.Contains($wantN)) {
                $script:modelMtp.SelectedItem = $wantN
            } else {
                $script:modelMtp.SelectedItem = "2"
            }
        } else {
            $script:modelMtp.SelectedItem = "Off"
        }
        $script:modelBudget.Text = [string]$profile.Budget
        $script:modelCpuCache.Text = if ($script:modelPick -eq "qfn") { [string]$profile.CpuExperts } elseif ($profile.ContainsKey("CpuCache")) { [string]$profile.CpuCache } else { "0" }
        $script:modelVision.Checked = $supportsVision -and $profile.ContainsKey("Vision") -and [bool]$profile.Vision
    } else {
        $script:modelMtp.SelectedItem = "Off"
        $script:modelVision.Checked = $false
    }
    $script:modelCpuLabel.Text = if ($script:modelPick -eq "qfn") { "CPU experts (400/416/432/448/464)" } else { "RAM prefix cache GiB (reuse only)" }
    $script:modelMtpNote.Text = if (-not $enabled) { "" }
        elseif ($supportsMtp -and $entry -and [bool]$entry.mtp_detected) { "MTP head detected (config.json)" }
        elseif ($supportsMtp) { "MTP supported" }
        else { "No MTP head in config.json" }
    $script:modelSettingsHint.Text = if ($script:modelSettingsError) { $script:modelSettingsError } elseif (-not $enabled) {
        "Image diffusion does not have token context or MTP controls."
    } elseif ($script:modelPick -eq "qfn") {
        "3.05 weights unchanged; FP16 KV prioritizes quality, not context.`r`nCPU experts + hot GPU placement; both embeddings stream from disk.`r`n432 CPU needs 43 GiB free RAM; 4 GiB reserve, no RAM prefix tier.`r`nNo silent KV downgrade. Fit is unproven until a real generation."
    } else {
        "~70k: int4 KV, MTP/vision off; unchanged weights. Max is a kit plan.`r`nRAM cache reuses prefixes, not live context. No dense weight spill.`r`nVision/OCR applies on next 27B Start; speech stays CPU.`r`nReasoning applies next request; tools, pictures and /edit stay off."
    }
}
Add-Button $pageModel "Large text (~70k)" 20 370 168 {
    $entry = Get-DeskModelCatalogEntry $script:modelPick
    $supportsLarge = if ($entry -and $entry.ContainsKey("supports_large_preset")) { [bool]$entry.supports_large_preset } else { $script:modelPick -in @("27b", "uncensored") }
    if (-not $supportsLarge -or $script:modelSettingsError) { return }
    $script:modelContext.Text = "71680"
    $script:modelCache.SelectedItem = "4"
    $script:modelMtp.SelectedItem = "Off"
    $script:modelVision.Checked = $false
    $script:modelBudget.Text = "14.7"
    $script:modelCpuCache.Text = "4"
} $false
Add-Button $pageModel "Max context (kit)" 200 370 180 {
    if ($script:modelPick -eq "qfn" -and -not $script:modelSettingsError) {
        $profile = Get-DeskModelDefaults "qfn"
        $script:modelContext.Text = [string]$profile.Context
        $script:modelCache.SelectedItem = $profile.CacheQuant
        $script:modelMtp.SelectedItem = if ($profile.Mtp) { "3" } else { "Off" }
        $script:modelVision.Checked = $false
        $script:modelBudget.Text = $profile.Budget.ToString([Globalization.CultureInfo]::InvariantCulture)
        $script:modelCpuCache.Text = [string]$profile.CpuExperts
        return
    }
    if ($script:modelPick -ne "27b" -or $script:modelSettingsError) {
        [System.Windows.Forms.MessageBox]::Show("The kit's measured planner applies only to the standard 27B checkpoint.")
        return
    }
    try {
        $memory = @(& nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits)
        if ($LASTEXITCODE -ne 0 -or $memory.Count -ne 1) { throw "Expected one detected GPU." }
        $plan = Invoke-DeskReviewPlanner @{ op = "profile"; kit = $Kit; vram_gib = [double]$memory[0] / 1024 }
        if ($plan.context -lt 256) { throw "The planner offers no supported context on this card." }
        $script:modelContext.Text = [string]$plan.context
        $script:modelCache.SelectedItem = "4"
        $script:modelMtp.SelectedItem = "Off"
        $script:modelVision.Checked = $false
        $script:modelBudget.Text = [string]$plan.budget
        $script:modelCpuCache.Text = "4"
        $script:modelSettingsHint.Text = "Kit plan: $($plan.context) tokens, text-only, int4 KV, MTP off for headroom. Weight precision unchanged. The planner is not a new host benchmark; explicit Start confirms a large-context restart."
    } catch { [System.Windows.Forms.MessageBox]::Show($_.Exception.Message) }
} $false
Add-Button $pageModel "Save" 392 370 164 {
    try { Save-DeskModelControls } catch { [System.Windows.Forms.MessageBox]::Show($_.Exception.Message) }
} $true
Show-DeskModelControls
Add-ModelLabel "Text reasoning effort (next request; no model restart)" 410
$script:modelReasoning = [Windows.Forms.ComboBox]::new()
$script:modelReasoning.DropDownStyle = "DropDownList"
$script:modelReasoning.Items.AddRange(@("Default (model)", "Off", "Low", "Medium", "High (xhigh)"))
$script:modelReasoning.Location = [Drawing.Point]::new(20, 434)
$script:modelReasoning.Size = [Drawing.Size]::new(168, 26)
$pageModel.Controls.Add($script:modelReasoning)
$script:modelReasoningStatus = [Windows.Forms.Label]::new()
$script:modelReasoningStatus.ForeColor = $mute
$script:modelReasoningStatus.Font = [Drawing.Font]::new("Segoe UI", 9)
$script:modelReasoningStatus.Location = [Drawing.Point]::new(392, 432)
$script:modelReasoningStatus.Size = [Drawing.Size]::new(184, 38)
$pageModel.Controls.Add($script:modelReasoningStatus)
function Show-DeskReasoningPreference {
    try {
        $preference = Read-DeskReasoningPreference (Join-Path $Repo "logs\thinking.txt")
        $script:modelReasoning.SelectedIndex = @("on", "off", "low", "medium", "xhigh").IndexOf($preference.Value)
        $script:modelReasoningStatus.Text = "Saved: $($script:modelReasoning.SelectedItem)"
    } catch {
        $script:modelReasoning.SelectedIndex = -1
        $script:modelReasoningStatus.Text = "Invalid preference; select and apply to repair."
    }
}
function Save-DeskReasoningPreference {
    if ($script:modelReasoning.SelectedIndex -lt 0) { throw "Select a reasoning effort first." }
    $value = @("on", "off", "low", "medium", "xhigh")[$script:modelReasoning.SelectedIndex]
    Write-DeskReasoningPreference (Join-Path $Repo "logs\thinking.txt") $value
    Show-DeskReasoningPreference
}
Add-Button $pageModel "Apply reasoning" 200 430 180 {
    try { Save-DeskReasoningPreference } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message) }
} $true
Show-DeskReasoningPreference

Add-Head $pageAsk "Ask" 16
$fileLabel = New-Object System.Windows.Forms.Label
$fileLabel.Text = "Optional scope / single file / image edit input"
$fileLabel.ForeColor = $mute
$fileLabel.Location = New-Object System.Drawing.Point(20, 44)
$fileLabel.AutoSize = $true
$pageAsk.Controls.Add($fileLabel)
$askPath = New-Object System.Windows.Forms.TextBox
$askPath.Location = New-Object System.Drawing.Point(20, 66)
$askPath.Size = New-Object System.Drawing.Size(($script:pageW - 40), 26)
Style-Box $askPath
$pageAsk.Controls.Add($askPath)
$attachmentLabel = [Windows.Forms.Label]::new()
$attachmentLabel.Text = "Attachments: read-only files / text screenshots (CPU OCR), up to 8"
$attachmentLabel.ForeColor = $mute
$attachmentLabel.Location = [Drawing.Point]::new(20, 102)
$attachmentLabel.AutoSize = $true
$pageAsk.Controls.Add($attachmentLabel)
$askAttachments = [Windows.Forms.ListBox]::new()
$askAttachments.Location = [Drawing.Point]::new(20, 160)
$askAttachments.Size = [Drawing.Size]::new(($script:pageW - 40), 54)
$askAttachments.IntegralHeight = $false
$askAttachments.HorizontalScrollbar = $true
$askAttachments.SelectionMode = "MultiExtended"
$askAttachments.DisplayMember = "Display"
$askAttachments.BackColor = $fieldBg
$askAttachments.ForeColor = $ink
$askAttachments.Anchor = "Top, Left, Right"
$askAttachments.AccessibleName = "Ask attachments"
$askAttachments.AllowDrop = $true
$pageAsk.Controls.Add($askAttachments)
function Add-DeskAskAttachments([string[]]$Paths) {
    if ($script:askJob) { throw "Wait for the current Ask before changing attachments." }
    $paths = Get-DeskAttachmentPaths (@($askAttachments.Items | ForEach-Object Path) + @($Paths))
    $askAttachments.Items.Clear()
    foreach ($path in $paths) {
        [void]$askAttachments.Items.Add([pscustomobject]@{ Path = $path; Display = "$(Split-Path -Leaf $path) - $path" })
    }
}
function Remove-DeskAskAttachments {
    if ($script:askJob) { return }
    foreach ($item in @($askAttachments.SelectedItems)) { $askAttachments.Items.Remove($item) }
}
function Paste-DeskAskImage {
    if ($script:askJob) { return }
    if ($askAttachments.Items.Count -ge 8) { throw "Attach at most eight files per analysis." }
    if (-not [Windows.Forms.Clipboard]::ContainsImage()) { throw "The clipboard does not contain an image." }
    $image = [Windows.Forms.Clipboard]::GetImage()
    $folder = Join-Path $Repo "logs\desk-attachments"
    [void][IO.Directory]::CreateDirectory($folder)
    $path = Join-Path $folder ("clipboard-" + [guid]::NewGuid().ToString("N") + ".png")
    try {
        $image.Save($path, [Drawing.Imaging.ImageFormat]::Png)
        if ((Get-Item -LiteralPath $path).Length -gt 10MB) { throw "Clipboard image exceeds 10 MiB." }
        Add-DeskAskAttachments @($path)
    } catch {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        throw
    } finally { $image.Dispose() }
}
Add-Button $pageAsk "Add files..." 20 122 124 {
    $dialog = [Windows.Forms.OpenFileDialog]::new()
    $dialog.Multiselect = $true
    $dialog.Title = "Attach files to analyse together"
    $dialog.Filter = "Text, scripts, logs and images|*.txt;*.log;*.ps1;*.cmd;*.bat;*.md;*.json;*.csv;*.xml;*.ini;*.cpp;*.h;*.py;*.go;*.rs;*.jpg;*.jpeg;*.png;*.webp;*.gif;*.bmp|All files|*.*"
    try {
        if ($dialog.ShowDialog($f) -eq "OK") { Add-DeskAskAttachments $dialog.FileNames }
    } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message) }
    finally { $dialog.Dispose() }
} $false
Add-Button $pageAsk "Remove" 152 122 104 { Remove-DeskAskAttachments } $false
Add-Button $pageAsk "Paste image" 264 122 136 {
    try { Paste-DeskAskImage } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message) }
} $false
$script:askAttachmentButtons = @($pageAsk.Controls | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Top -eq 122 })
$askAttachments.Add_DragEnter({
    param($sender, $event)
    if (-not $script:askJob -and $event.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) {
        $event.Effect = [Windows.Forms.DragDropEffects]::Copy
    }
})
$askAttachments.Add_DragDrop({
    param($sender, $event)
    try { Add-DeskAskAttachments ($event.Data.GetData([Windows.Forms.DataFormats]::FileDrop)) }
    catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message) }
})
$askAttachments.Add_KeyDown({
    param($sender, $event)
    if ($event.KeyCode -eq "Delete") { Remove-DeskAskAttachments; $event.SuppressKeyPress = $true }
    if ($event.Control -and $event.KeyCode -eq "V") {
        try { Paste-DeskAskImage } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message) }
        $event.SuppressKeyPress = $true
    }
})
$askModeLabel = [Windows.Forms.Label]::new()
$askModeLabel.Text = "Text mode"
$askModeLabel.ForeColor = $mute
$askModeLabel.Location = [Drawing.Point]::new(20, 230)
$askModeLabel.AutoSize = $true
$pageAsk.Controls.Add($askModeLabel)
$askMode = [Windows.Forms.ComboBox]::new()
$askMode.DropDownStyle = "DropDownList"
$askMode.Location = [Drawing.Point]::new(126, 226)
$askMode.Size = [Drawing.Size]::new(($script:pageW - 146), 28)
[void]$askMode.Items.AddRange(@("Answer (read-only tools)", "Research (read-only)", "Fix (scoped tools)"))
$askMode.SelectedIndex = 1
$askMode.AccessibleName = "Ask text tool mode"
$askMode.Anchor = "Top, Left, Right"
$pageAsk.Controls.Add($askMode)
$askSplit = [System.Windows.Forms.SplitContainer]::new()
$askSplit.Orientation = "Horizontal"
$askSplit.Location = [Drawing.Point]::new(20, 260)
$askSplit.Size = [Drawing.Size]::new(($script:pageW - 40), ($pageAsk.ClientSize.Height - 280))
$askSplit.SplitterWidth = 12
$askSplit.SplitterDistance = 96
$askSplit.Panel1MinSize = 96
$askSplit.Panel2MinSize = 80
$askSplit.FixedPanel = "Panel1"
$askSplit.BackColor = $card
$askSplit.Panel1.BackColor = $bg
$askSplit.Panel2.BackColor = $bg
$askSplit.Anchor = "Top, Bottom, Left, Right"
$askSplit.AccessibleName = "Prompt and answer divider"
$pageAsk.Controls.Add($askSplit)

$script:askSplitHover = $false
$script:askAttachHover = $false
$script:askAttachDragging = $false
$script:askAttachDragStartY = 0
$script:askAttachDragStartH = 54

$askGripTip = [Windows.Forms.ToolTip]::new()
$askGripTip.SetToolTip($askSplit, "Drag divider up/down to resize Prompt and Answer (double-click to toggle size)")

function Set-DeskAskAttachmentsHeight([int]$TargetHeight) {
    $minH = 26
    $maxSplitTop = [Math]::Max(210, $pageAsk.ClientSize.Height - 220)
    $maxH = [Math]::Min(240, [Math]::Max($minH, $maxSplitTop - $askAttachments.Top - 46))
    $clamped = [Math]::Max($minH, [Math]::Min($maxH, $TargetHeight))
    if ($askAttachments.Height -eq $clamped) { return }
    $pageAsk.SuspendLayout()
    try {
        $askAttachments.Height = $clamped
        $askAttachGrip.Top = $askAttachments.Bottom + 1
        $askMode.Top = $askAttachments.Bottom + 12
        $askModeLabel.Top = $askMode.Top + 4
        $newSplitTop = $askMode.Bottom + 6
        $newSplitH = [Math]::Max(200, ($pageAsk.ClientSize.Height - $newSplitTop - 20))
        $askSplit.Top = $newSplitTop
        $askSplit.Height = $newSplitH
        $maxDist = $askSplit.Height - $askSplit.Panel2MinSize - $askSplit.SplitterWidth
        if ($maxDist -ge $askSplit.Panel1MinSize -and $askSplit.SplitterDistance -gt $maxDist) {
            $askSplit.SplitterDistance = $maxDist
        }
    } finally {
        $pageAsk.ResumeLayout($true)
    }
}

$askAttachGrip = [Windows.Forms.Panel]::new()
$askAttachGrip.Location = [Drawing.Point]::new(20, 215)
$askAttachGrip.Size = [Drawing.Size]::new(($script:pageW - 40), 10)
$askAttachGrip.BackColor = $card
$askAttachGrip.Cursor = [Windows.Forms.Cursors]::HSplit
$askAttachGrip.Anchor = "Top, Left, Right"
$askAttachGrip.AccessibleName = "Attachments height divider"
$askGripTip.SetToolTip($askAttachGrip, "Drag up/down to resize Attachments box (double-click to toggle slim/normal)")
$askAttachGrip.Add_Paint({
    param($s, $e)
    $gripCol = if ($script:askAttachHover -or $script:askAttachDragging) {
        [Drawing.Color]::FromArgb(224, 49, 75)
    } else {
        $mute
    }
    $brush = [Drawing.SolidBrush]::new($gripCol)
    try {
        $gw = 56; $gh = 3
        $gx = [int](($s.ClientSize.Width - $gw) / 2)
        $gy = [int](($s.ClientSize.Height - $gh) / 2)
        $e.Graphics.FillRectangle($brush, $gx, $gy, $gw, $gh)
    } finally { $brush.Dispose() }
})
$askAttachGrip.Add_MouseEnter({ $script:askAttachHover = $true; $askAttachGrip.Invalidate() })
$askAttachGrip.Add_MouseLeave({ $script:askAttachHover = $false; $askAttachGrip.Invalidate() })
$askAttachGrip.Add_MouseDown({
    param($s, $e)
    if ($e.Button -eq [Windows.Forms.MouseButtons]::Left) {
        $script:askAttachDragging = $true
        $script:askAttachDragStartY = [Windows.Forms.Control]::MousePosition.Y
        $script:askAttachDragStartH = $askAttachments.Height
        $s.Capture = $true
        $s.Invalidate()
    }
})
$askAttachGrip.Add_MouseMove({
    param($s, $e)
    if ($script:askAttachDragging) {
        $delta = [Windows.Forms.Control]::MousePosition.Y - $script:askAttachDragStartY
        Set-DeskAskAttachmentsHeight ($script:askAttachDragStartH + $delta)
    }
})
$askAttachGrip.Add_MouseUp({
    param($s, $e)
    if ($script:askAttachDragging) {
        $script:askAttachDragging = $false
        $s.Capture = $false
        $s.Invalidate()
    }
})
$askAttachGrip.Add_DoubleClick({
    $nextH = if ($askAttachments.Height -gt 32) { 26 } else { 54 }
    Set-DeskAskAttachmentsHeight $nextH
})
$pageAsk.Controls.Add($askAttachGrip)

$askSplit.Add_Paint({
    param($s, $e)
    $sr = $s.SplitterRectangle
    if ($sr.Width -le 0 -or $sr.Height -le 0) { return }
    $gripCol = if ($script:askSplitHover) {
        [Drawing.Color]::FromArgb(224, 49, 75)
    } else {
        $mute
    }
    $pen = [Drawing.Pen]::new([Drawing.Color]::FromArgb(46, 72, 112), 1)
    $brush = [Drawing.SolidBrush]::new($gripCol)
    try {
        $e.Graphics.DrawLine($pen, $sr.Left, $sr.Top, $sr.Right, $sr.Top)
        $e.Graphics.DrawLine($pen, $sr.Left, $sr.Bottom - 1, $sr.Right, $sr.Bottom - 1)
        $gw = 72; $gh = 4
        $gx = $sr.Left + [int](($sr.Width - $gw) / 2)
        $gy = $sr.Top + [int](($sr.Height - $gh) / 2)
        $e.Graphics.FillRectangle($brush, $gx, $gy, $gw, $gh)
    } finally {
        $pen.Dispose()
        $brush.Dispose()
    }
})
$askSplit.Add_MouseMove({
    param($s, $e)
    $over = $s.SplitterRectangle.Contains($e.Location)
    if ($over -ne $script:askSplitHover) {
        $script:askSplitHover = $over
        $s.Invalidate($s.SplitterRectangle)
    }
})
$askSplit.Add_MouseLeave({
    if ($script:askSplitHover) {
        $script:askSplitHover = $false
        $askSplit.Invalidate($askSplit.SplitterRectangle)
    }
})
$askSplit.Add_SplitterMoved({ $askSplit.Invalidate($askSplit.SplitterRectangle) })
$askSplit.Add_DoubleClick({
    $maxDist = $askSplit.Height - $askSplit.Panel2MinSize - $askSplit.SplitterWidth
    if ($maxDist -le $askSplit.Panel1MinSize) { return }
    $expanded = [Math]::Min($maxDist, [Math]::Max(180, [int]($askSplit.Height * 0.48)))
    $askSplit.SplitterDistance = if ($askSplit.SplitterDistance -le 112) { $expanded } else { 96 }
    $askSplit.Invalidate($askSplit.SplitterRectangle)
})
$prompt = New-Object System.Windows.Forms.TextBox
$prompt.Multiline = $true
$prompt.ScrollBars = "Vertical"
$prompt.Location = [Drawing.Point]::new(0, 0)
$prompt.Size = [Drawing.Size]::new(($askSplit.Panel1.ClientSize.Width - 112), 68)
Style-Box $prompt
$askSplit.Panel1.Controls.Add($prompt)
$script:askWorker = [PowerShell]::Create()
$script:askJob = $null
$script:askLastPrompt = ""
$script:askLastReply = ""
$script:askLastPath = ""
$script:askLastSaved = $false
$script:askTranscript = ""
$script:askPendingPrompt = ""
$script:askPendingIsReply = $false
function Start-DeskAskJob([bool]$AsReply) {
    if ($script:askJob) { return }
    $msgText = [string]$prompt.Text
    if ($AsReply -and [string]::IsNullOrWhiteSpace($msgText)) {
        $prompt.Focus()
        return
    }
    $pathText = [string]$askPath.Text
    # On Reply, ignore a lingering unchanged Path from the prior turn so stale .md paths do not trip /edit.
    if ($AsReply -and -not [string]::IsNullOrWhiteSpace($pathText) -and $pathText -ceq $script:askLastPath) {
        $pathText = ""
    }
    $request = [pscustomobject]@{
        Message          = $msgText
        Path             = $pathText
        ImageModel       = ($script:modelPick -eq "image")
        ReviewFile       = [bool]$reviewFile.Checked
        Mode             = @("answer", "research", "fix")[$askMode.SelectedIndex]
        Attachments      = [string[]]@($askAttachments.Items | ForEach-Object Path)
        Reply            = $AsReply
        PriorPrompt      = $(if ($AsReply) { $script:askLastPrompt } else { "" })
        PriorReply       = $(if ($AsReply) { $script:askLastReply } else { "" })
        SavePriorToMongo = ($AsReply -and -not $script:askLastSaved)
    }
    $script:askPendingPrompt = $msgText
    $script:askPendingIsReply = $AsReply
    if (-not $AsReply) {
        $script:askLastPath = [string]$askPath.Text
        $script:askTranscript = ""
        $reply.Text = "$($askMode.SelectedItem): working..."
    } else {
        if (-not [string]::IsNullOrWhiteSpace($pathText)) { $script:askLastPath = $pathText }
        $reply.Text = ($script:askTranscript + "`r`n`r`n--- Reply ($($askMode.SelectedItem)) ---`r`nYou: $msgText`r`nWorking...").TrimStart()
        $reply.SelectionStart = $reply.Text.Length
        $reply.ScrollToCaret()
    }
    $send.Enabled = $false
    $replyBtn.Text = "Steer"
    $replyBtn.Enabled = $true
    $prompt.Text = ""
    foreach ($control in @($askAttachments) + $script:askAttachmentButtons) { $control.Enabled = $false }
    $script:askWorker.Commands.Clear()
    $script:askWorker.Streams.Error.Clear()
    [void]$script:askWorker.AddCommand($PSCommandPath).AddParameter("AskRequest", $request)
    $script:askJob = $script:askWorker.BeginInvoke()
}
function Send-DeskSteerNote {
    $noteText = ([string]$prompt.Text).Trim()
    if ([string]::IsNullOrWhiteSpace($noteText)) {
        $prompt.Focus()
        return
    }
    if ([string]::IsNullOrWhiteSpace($env:GODBRAIN_API_TOKEN)) {
        $reply.AppendText("`r`n[Steer failed: GODBRAIN_API_TOKEN is not set]")
        return
    }
    try {
        $steerBody = [Text.Encoding]::UTF8.GetBytes((@{ note = $noteText } | ConvertTo-Json -Compress))
        $steerRes = Invoke-RestMethod -Uri "http://127.0.0.1:8083/api/steer" -Method Post `
            -Headers @{ Authorization = "Bearer " + $env:GODBRAIN_API_TOKEN } `
            -ContentType "application/json; charset=utf-8" -Body $steerBody -TimeoutSec 5 -ErrorAction Stop
        $prompt.Text = ""
        $reply.AppendText("`r`n[Steered #$($steerRes.queued): $noteText]")
        $reply.SelectionStart = $reply.Text.Length
        $reply.ScrollToCaret()
    } catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        $reply.AppendText("`r`n[Steer rejected: $detail]")
    }
}
$send = New-Object System.Windows.Forms.Button
$send.Text = "Send"
$send.Location = [Drawing.Point]::new(($askSplit.Panel1.ClientSize.Width - 104), 0)
$send.Size = New-Object System.Drawing.Size(104, 32)
Paint-Button $send $true
$send.Add_Click({ Start-DeskAskJob $false })
$askSplit.Panel1.Controls.Add($send)
$replyBtn = New-Object System.Windows.Forms.Button
$replyBtn.Text = "Reply"
$replyBtn.Location = [Drawing.Point]::new(($askSplit.Panel1.ClientSize.Width - 104), 36)
$replyBtn.Size = New-Object System.Drawing.Size(104, 32)
$replyBtn.Enabled = $false
$replyBtn.AccessibleName = "Save prior turn to Mongo and reply, or steer an active run"
Paint-Button $replyBtn $false
$replyBtn.Add_Click({ if ($script:askJob) { Send-DeskSteerNote } else { Start-DeskAskJob $true } })
$askSplit.Panel1.Controls.Add($replyBtn)
$reviewFile = [System.Windows.Forms.CheckBox]::new()
$reviewFile.Text = "Review complete file (read-only; auto above 128 KiB)"
$reviewFile.ForeColor = $ink
$reviewFile.Location = [Drawing.Point]::new(0, 72)
$reviewFile.Size = [Drawing.Size]::new($askSplit.Panel1.ClientSize.Width, 24)
$askSplit.Panel1.Controls.Add($reviewFile)
function Update-Ask {
    if (-not $script:askJob -or -not $script:askJob.IsCompleted) { return }
    try {
        $result = @($script:askWorker.EndInvoke($script:askJob))
        if ($result.Count -ne 1) { throw "Invalid Ask response." }
        $formatted = ([string]$result[0]) -replace "\r?\n", "`r`n"
        $bodyOnly = $formatted
        $wasSaved = $false
        if ($formatted -match '^(?s)\[([^\r\n]+)\]\r\n\r\n(.*)$') {
            $headerText = $Matches[1]
            $bodyOnly = $Matches[2]
            $wasSaved = ($headerText -match 'memory: Mongo\b')
        }
        $script:askLastPrompt = $script:askPendingPrompt
        $script:askLastReply = $bodyOnly
        $script:askLastSaved = $wasSaved
        if ($script:askPendingIsReply -and -not [string]::IsNullOrWhiteSpace($script:askTranscript)) {
            $script:askTranscript = $script:askTranscript + "`r`n`r`n--- Reply ---`r`nYou: $($script:askPendingPrompt)`r`n`r`n$formatted"
            $prompt.Text = ""
            $prompt.Focus()
        } else {
            $script:askTranscript = $formatted
        }
        $reply.Text = $script:askTranscript
        $reply.SelectionStart = $reply.Text.Length
        $reply.ScrollToCaret()
    } catch {
        $errLine = "Error: $($_.Exception.GetBaseException().Message)"
        if ($_.ErrorDetails.Message) { $errLine += "`r`n$($_.ErrorDetails.Message)" }
        if ($script:askPendingIsReply -and -not [string]::IsNullOrWhiteSpace($script:askTranscript)) {
            $reply.Text = $script:askTranscript + "`r`n`r`n$errLine"
        } else {
            $reply.Text = $errLine
        }
    } finally {
        $script:askJob = $null
        $send.Enabled = $true
        $replyBtn.Text = "Reply"
        $replyBtn.Enabled = (-not [string]::IsNullOrWhiteSpace($script:askLastReply))
        foreach ($control in @($askAttachments) + $script:askAttachmentButtons) { $control.Enabled = $true }
    }
}
$reply = New-Object System.Windows.Forms.TextBox
$reply.Multiline = $true
$reply.ScrollBars = "Vertical"
$reply.Dock = "Fill"
$reply.MaxLength = 0
Style-Box $reply
$askSplit.Panel2.Controls.Add($reply)

$askPath.Anchor = "Top, Left, Right"
$prompt.Anchor = "Top, Bottom, Left, Right"
$reviewFile.Anchor = "Bottom, Left, Right"
$send.Anchor = "Top, Right"
$replyBtn.Anchor = "Top, Right"

Add-Head $pageLyrics "Lyrics Sync Studio" 14
$script:LyricsRoot = "C:\nvme\stt\lyrics"
$script:LyricsStudioPy = Join-Path $Repo "scripts\lyrics_studio.py"
$script:LyricsTracks = @()
$script:LyricsPreviewFmt = "elrc"

function Add-LyricsField([System.Windows.Forms.Control]$parent, [string]$label, [string]$value, [int]$x, [int]$y, [int]$w) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $label
    $l.ForeColor = $mute
    $l.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.AutoSize = $true
    $parent.Controls.Add($l)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Text = $value
    $t.Location = New-Object System.Drawing.Point($x, ($y + 16))
    $t.Size = New-Object System.Drawing.Size($w, 24)
    Style-Box $t
    $parent.Controls.Add($t)
    return $t
}

Add-Button $pageLyrics "Open Studio :8765" 360 12 140 {
    if (-not (Test-Path -LiteralPath $script:LyricsStudioPy)) {
        [System.Windows.Forms.MessageBox]::Show("Missing $script:LyricsStudioPy", "Lyrics Studio")
        return
    }
    if (-not (Test-Port 8765)) {
        $py = (Get-Command python -ErrorAction SilentlyContinue).Source
        if (-not $py) { [System.Windows.Forms.MessageBox]::Show("python not found on PATH", "Lyrics Studio"); return }
        Start-Process -FilePath $py -ArgumentList @($script:LyricsStudioPy, "--host", "127.0.0.1", "--port", "8765", "--root", $script:LyricsRoot) -WindowStyle Hidden | Out-Null
        $deadline = (Get-Date).AddSeconds(4)
        while ((Get-Date) -lt $deadline -and -not (Test-Port 8765)) { Start-Sleep -Milliseconds 150 }
    }
    Start-Process "http://127.0.0.1:8765/" | Out-Null
} $true 28
Add-Button $pageLyrics "Refresh" 506 12 70 { Refresh-LyricsLibrary } $false 28

$lyrCard = New-Object System.Windows.Forms.Panel
$lyrCard.Location = New-Object System.Drawing.Point(20, 48)
$lyrCard.Size = New-Object System.Drawing.Size(($script:pageW - 40), 112)
$lyrCard.Anchor = "Top, Left, Right"
$lyrCard.BackColor = $card
$pageLyrics.Controls.Add($lyrCard)

$script:lyrArtist = Add-LyricsField $lyrCard "Artist" "Gravel_N_Bones" 12 8 166
$script:lyrAlbum = Add-LyricsField $lyrCard "Album" "" 186 8 150
$script:lyrTrack = Add-LyricsField $lyrCard "Track" "" 344 8 200
$script:lyrSong = Add-LyricsField $lyrCard "Length" "4:00" 12 58 68
$script:lyrPre = Add-LyricsField $lyrCard "Preroll" "1" 88 58 58
$script:lyrLang = Add-LyricsField $lyrCard "Lang" "en" 154 58 48
$script:lyrAudioPath = Add-LyricsField $lyrCard "Audio file (optional - bypasses ncspot)" "" 210 58 278
$lyrBrowse = New-Object System.Windows.Forms.Button
$lyrBrowse.Text = "Browse"
$lyrBrowse.Location = New-Object System.Drawing.Point(492, 74)
$lyrBrowse.Size = New-Object System.Drawing.Size(54, 24)
$lyrBrowse.Font = New-Object System.Drawing.Font("Segoe UI", 8.2, [System.Drawing.FontStyle]::Bold)
Paint-Button $lyrBrowse $false
$lyrBrowse.BackColor = $fieldBg
$lyrBrowse.FlatAppearance.BorderSize = 1
$lyrBrowse.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(43, 73, 125)
$lyrBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = "Select Audio Track"
    $dlg.Filter = "Audio files (*.wav;*.mp3;*.flac;*.m4a;*.ogg)|*.wav;*.mp3;*.flac;*.m4a;*.ogg|All files (*.*)|*.*"
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $script:lyrAudioPath.Text = $dlg.FileName
        if ([string]::IsNullOrWhiteSpace($script:lyrTrack.Text)) {
            $script:lyrTrack.Text = [System.IO.Path]::GetFileNameWithoutExtension($dlg.FileName)
        }
    }
})
$lyrCard.Controls.Add($lyrBrowse)

$script:lyrWordTs = New-Object System.Windows.Forms.CheckBox
$script:lyrWordTs.Text = "Word timestamps (eLRC / TTML)"
$script:lyrWordTs.Checked = $true
$script:lyrWordTs.ForeColor = $ink
$script:lyrWordTs.Font = New-Object System.Drawing.Font("Segoe UI", 8.8)
$script:lyrWordTs.Location = New-Object System.Drawing.Point(20, 166)
$script:lyrWordTs.AutoSize = $true
$pageLyrics.Controls.Add($script:lyrWordTs)

$script:lyrSkipDemucs = New-Object System.Windows.Forms.CheckBox
$script:lyrSkipDemucs.Text = "Skip Demucs (mix only)"
$script:lyrSkipDemucs.Checked = $false
$script:lyrSkipDemucs.ForeColor = $mute
$script:lyrSkipDemucs.Font = New-Object System.Drawing.Font("Segoe UI", 8.8)
$script:lyrSkipDemucs.Location = New-Object System.Drawing.Point(244, 166)
$script:lyrSkipDemucs.AutoSize = $true
$pageLyrics.Controls.Add($script:lyrSkipDemucs)

$script:lyrBadge = New-Object System.Windows.Forms.Label
$script:lyrBadge.Text = "0 tracks"
$script:lyrBadge.ForeColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
$script:lyrBadge.Font = New-Object System.Drawing.Font("Segoe UI", 8.8, [System.Drawing.FontStyle]::Bold)
$script:lyrBadge.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$script:lyrBadge.Location = New-Object System.Drawing.Point(412, 166)
$script:lyrBadge.Size = New-Object System.Drawing.Size(164, 20)
$script:lyrBadge.Anchor = "Top, Right"
$pageLyrics.Controls.Add($script:lyrBadge)

function Format-DeskProcessArgs([string[]]$ArgArray) {
    $parts = foreach ($v in $ArgArray) {
        if ([string]::IsNullOrEmpty($v) -or $v -match '[\s"]') {
            $escaped = ($v -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
            "`"$escaped`""
        } else {
            $v
        }
    }
    return ($parts -join ' ')
}

function Get-LyricsCommonArgs {
    $trackArg = Get-LyricsTrackCliName
    $a = @("-NoProfile", "-File", $Lyrics, "-Name", $trackArg, "-Language", $(if ($script:lyrLang.Text) { $script:lyrLang.Text.Trim() } else { "en" }))
    if ($script:lyrArtist.Text) { $a += @("-Artist", $script:lyrArtist.Text) }
    if ($script:lyrAlbum.Text) { $a += @("-Album", $script:lyrAlbum.Text) }
    if (-not $script:lyrWordTs.Checked) { $a += "-NoWordTimestamps" }
    if ($script:lyrSkipDemucs.Checked) { $a += "-SkipDemucs" }
    return $a
}

function Confirm-LyricsOverwrite {
    $st = Get-LyricsStatePath
    if ($st -and (Test-Path -LiteralPath $st)) {
        $locked = 0
        try {
            $state = Get-Content -LiteralPath $st -Raw | ConvertFrom-Json
            $locked = @($state.segments | Where-Object { $_.locked }).Count
        } catch { $locked = -1 }
        if ($locked -ne 0) {
            $n = if ($locked -lt 0) { "an unreadable" } else { "$locked locked" }
            $ask = [System.Windows.Forms.MessageBox]::Show(
                "This track has $n take. Overwriting replaces the mix and does not keep old locked lines. Continue?",
                "Overwrite Track",
                [System.Windows.Forms.MessageBoxButtons]::YesNo)
            if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return $null }
            return @("-Force")
        }
    }
    return @()
}

$go = New-Object System.Windows.Forms.Button
$go.Text = "Record && Play (ncspot)"
$go.Location = New-Object System.Drawing.Point(20, 194)
$go.Size = New-Object System.Drawing.Size(180, 32)
Paint-Button $go $true
$go.Add_Click({
    $nc = Get-Process -Name ncspot -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nc) { [System.Windows.Forms.MessageBox]::Show("ncspot is not running"); return }
    if (-not $script:lyrTrack.Text -or -not $script:lyrSong.Text) { [System.Windows.Forms.MessageBox]::Show("Track and length are required"); return }
    $force = Confirm-LyricsOverwrite
    if ($null -eq $force) { return }
    $log = Join-Path $env:TEMP "desk-lyrics.log"
    $err = Join-Path $env:TEMP "desk-lyrics.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @(Get-LyricsCommonArgs) + @("-RecordSeconds", $script:lyrSong.Text, "-Song", $script:lyrSong.Text) + $force
    Start-Process -FilePath $Pwsh -ArgumentList (Format-DeskProcessArgs $args) -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Normal | Out-Null
    $deadline = (Get-Date).AddSeconds(45)
    $saw = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        foreach ($file in @($log, $err)) {
            if ((Test-Path $file) -and (Select-String -Path $file -Pattern "record loopback" -Quiet)) { $saw = $true }
        }
        if ($saw) { break }
    }
    if (-not $saw) { [System.Windows.Forms.MessageBox]::Show("Capture did not print record loopback. ncspot was not touched. See $log"); return }
    $sec = 1.0
    [void][double]::TryParse($script:lyrPre.Text, [ref]$sec)
    if ($sec -lt 0) { $sec = 0 }
    Start-Sleep -Seconds $sec
    $ok = [NcIn]::ShiftP([uint32]$nc.Id)
    if (-not $ok) { [System.Windows.Forms.MessageBox]::Show("Capture is running. Shift+P did not reach ncspot.") }
})
$pageLyrics.Controls.Add($go)

Add-Button $pageLyrics "Transcribe Audio File" 208 194 180 {
    $audio = $script:lyrAudioPath.Text.Trim()
    if (-not $audio -or -not (Test-Path -LiteralPath $audio)) {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = "Select Audio File to Transcribe"
        $dlg.Filter = "Audio files (*.wav;*.mp3;*.flac;*.m4a;*.ogg)|*.wav;*.mp3;*.flac;*.m4a;*.ogg|All files (*.*)|*.*"
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $audio = $dlg.FileName
        $script:lyrAudioPath.Text = $audio
        if ([string]::IsNullOrWhiteSpace($script:lyrTrack.Text)) {
            $script:lyrTrack.Text = [System.IO.Path]::GetFileNameWithoutExtension($audio)
        }
    }
    if (-not $script:lyrTrack.Text) { [System.Windows.Forms.MessageBox]::Show("Track name is required"); return }
    $force = Confirm-LyricsOverwrite
    if ($null -eq $force) { return }
    $log = Join-Path $env:TEMP "desk-lyrics-file.log"
    $err = Join-Path $env:TEMP "desk-lyrics-file.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @(Get-LyricsCommonArgs) + @("-Path", $audio) + $force
    if ($script:lyrSong.Text) { $args += @("-Song", $script:lyrSong.Text) }
    Start-Process -FilePath $Pwsh -ArgumentList (Format-DeskProcessArgs $args) -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Normal | Out-Null
    [System.Windows.Forms.MessageBox]::Show("Transcription started (htdemucs + 2-pass Whisper + LRC/eLRC/TTML/SRT).`nLog: $log", "Transcribe Audio File")
} $true 32

Add-Button $pageLyrics "Whisper Again" 396 194 180 {
    if (-not $script:lyrTrack.Text) { [System.Windows.Forms.MessageBox]::Show("Track is required"); return }
    $log = Join-Path $env:TEMP "desk-lyrics-recheck.log"
    $err = Join-Path $env:TEMP "desk-lyrics-recheck.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @(Get-LyricsCommonArgs) + @("-Recheck")
    Start-Process -FilePath $Pwsh -ArgumentList (Format-DeskProcessArgs $args) -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Normal | Out-Null
    [System.Windows.Forms.MessageBox]::Show("Whisper again started for $($script:lyrTrack.Text). Draft lines get a fresh pass; locked words stay. Log: $log", "Whisper Again")
} $false 32

Add-Button $pageLyrics "Lock In Drafts" 20 232 133 {
    if (-not $script:lyrTrack.Text) { [System.Windows.Forms.MessageBox]::Show("Track is required"); return }
    $ask = [System.Windows.Forms.MessageBox]::Show(
        "Lock every draft line for $($script:lyrTrack.Text)? A later Whisper pass will not change those words.",
        "Lock in",
        [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    Start-DeskAction ([pscustomobject]@{
        Kind = "lyrics_lock"; Name = (Get-LyricsTrackCliName); Artist = [string]$script:lyrArtist.Text; Album = [string]$script:lyrAlbum.Text; Title = "Lock in"
    })
} $false 30

Add-Button $pageLyrics "Forced Align" 161 232 133 {
    if (-not $script:lyrTrack.Text) { [System.Windows.Forms.MessageBox]::Show("Select or enter a Track first"); return }
    $st = Get-LyricsStatePath
    if (-not $st -or -not (Test-Path -LiteralPath $st)) {
        [System.Windows.Forms.MessageBox]::Show("Transcribe or record this track first so vocal timestamps exist.", "Forced Align")
        return
    }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = "Select Artist Lyrics (.txt) for Forced Alignment"
    $dlg.Filter = "Text files (*.txt;*.md)|*.txt;*.md|All files (*.*)|*.*"
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $log = Join-Path $env:TEMP "desk-lyrics-align.log"
    $err = Join-Path $env:TEMP "desk-lyrics-align.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @(Get-LyricsCommonArgs) + @("-AlignLyrics", $dlg.FileName)
    $proc = Start-Process -FilePath $Pwsh -ArgumentList (Format-DeskProcessArgs $args) -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden -Wait -PassThru
    $out = if ($proc.ExitCode -eq 0 -and (Test-Path $log)) { Get-Content -LiteralPath $log -Raw } elseif (Test-Path $err) { Get-Content -LiteralPath $err -Raw } else { "Done." }
    Refresh-LyricsLibrary
    [System.Windows.Forms.MessageBox]::Show($out.Trim(), "Forced Align")
} $false 30

Add-Button $pageLyrics "Export Diffs" 302 232 133 {
    if (-not $script:lyrTrack.Text) { [System.Windows.Forms.MessageBox]::Show("Select or enter a Track first"); return }
    $st = Get-LyricsStatePath
    if (-not $st -or -not (Test-Path -LiteralPath $st)) {
        [System.Windows.Forms.MessageBox]::Show("No state.json found for this track yet.", "Export Diffs")
        return
    }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Title = "Export Opt-In Correction Diffs (JSONL)"
    $dlg.Filter = "JSONL dataset (*.jsonl)|*.jsonl"
    $dlg.FileName = ("{0}-diffs.jsonl" -f (ConvertTo-LyricSlug $script:lyrTrack.Text))
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $log = Join-Path $env:TEMP "desk-lyrics-diffs.log"
    $err = Join-Path $env:TEMP "desk-lyrics-diffs.err.log"
    Remove-Item $log, $err -ErrorAction SilentlyContinue
    $args = @(Get-LyricsCommonArgs) + @("-ExportDiffs", $dlg.FileName, "-ConsentId", "desk-menu-opt-in")
    $proc = Start-Process -FilePath $Pwsh -ArgumentList (Format-DeskProcessArgs $args) -RedirectStandardOutput $log -RedirectStandardError $err -WindowStyle Hidden -Wait -PassThru
    $out = if ($proc.ExitCode -eq 0 -and (Test-Path $log)) { Get-Content -LiteralPath $log -Raw } elseif (Test-Path $err) { Get-Content -LiteralPath $err -Raw } else { "Export finished." }
    [System.Windows.Forms.MessageBox]::Show($out.Trim(), "Opt-In Diff Export")
} $false 30

Add-Button $pageLyrics "Open Folder" 443 232 133 {
    $st = Get-LyricsStatePath
    $dir = if ($st -and (Test-Path -LiteralPath (Split-Path -Parent $st))) { Split-Path -Parent $st } else { $script:LyricsRoot }
    if (Test-Path -LiteralPath $dir) { Start-Process explorer.exe $dir | Out-Null }
    else { [System.Windows.Forms.MessageBox]::Show("Directory does not exist yet: $dir", "Lyrics") }
} $false 30

$script:lyrSplit = New-Object System.Windows.Forms.SplitContainer
$script:lyrSplit.Orientation = [System.Windows.Forms.Orientation]::Vertical
$script:lyrSplit.Location = New-Object System.Drawing.Point(20, 268)
$script:lyrSplit.Size = New-Object System.Drawing.Size(($script:pageW - 40), 362)
$script:lyrSplit.Anchor = "Top, Bottom, Left, Right"
$script:lyrSplit.SplitterWidth = 8
$script:lyrSplit.BackColor = [System.Drawing.Color]::FromArgb(30, 46, 74)
$script:lyrSplit.Panel1.BackColor = $bg
$script:lyrSplit.Panel2.BackColor = $bg
$script:lyrSplit.Panel1MinSize = 150
$script:lyrSplit.Panel2MinSize = 220
$script:lyrSplit.SplitterDistance = 240
$pageLyrics.Controls.Add($script:lyrSplit)

$lyrListLbl = New-Object System.Windows.Forms.Label
$lyrListLbl.Text = "SAVED TRACKS"
$lyrListLbl.ForeColor = $mute
$lyrListLbl.Font = New-Object System.Drawing.Font("Segoe UI", 8.2, [System.Drawing.FontStyle]::Bold)
$lyrListLbl.Location = New-Object System.Drawing.Point(0, 6)
$lyrListLbl.AutoSize = $true
$script:lyrSplit.Panel1.Controls.Add($lyrListLbl)

$script:lyrList = New-Object System.Windows.Forms.ListBox
$script:lyrList.Location = New-Object System.Drawing.Point(0, 26)
$script:lyrList.Size = New-Object System.Drawing.Size($script:lyrSplit.Panel1.Width, ($script:lyrSplit.Panel1.Height - 26))
$script:lyrList.Anchor = "Top, Bottom, Left, Right"
$script:lyrList.HorizontalScrollbar = $true
$script:lyrList.BackColor = $fieldBg
$script:lyrList.ForeColor = $ink
$script:lyrList.BorderStyle = "FixedSingle"
$script:lyrList.Font = New-Object System.Drawing.Font("Segoe UI", 9.2)
$script:lyrSplit.Panel1.Controls.Add($script:lyrList)

$lyrPrevLbl = New-Object System.Windows.Forms.Label
$lyrPrevLbl.Text = "PREVIEW"
$lyrPrevLbl.ForeColor = $mute
$lyrPrevLbl.Font = New-Object System.Drawing.Font("Segoe UI", 8.2, [System.Drawing.FontStyle]::Bold)
$lyrPrevLbl.Location = New-Object System.Drawing.Point(0, 6)
$lyrPrevLbl.AutoSize = $true
$script:lyrSplit.Panel2.Controls.Add($lyrPrevLbl)

$script:LyricsFmtButtons = @{}
$fmtX = 78
foreach ($fmtSpec in @(
    @{ k = "elrc"; lbl = "eLRC"; w = 50 },
    @{ k = "lrc";  lbl = "LRC";  w = 46 },
    @{ k = "ttml"; lbl = "TTML"; w = 54 },
    @{ k = "srt";  lbl = "SRT";  w = 46 },
    @{ k = "md";   lbl = "MD";   w = 44 }
)) {
    $k = $fmtSpec.k
    $fb = New-Object System.Windows.Forms.Button
    $fb.Text = $fmtSpec.lbl
    $fb.Location = New-Object System.Drawing.Point($fmtX, 1)
    $fb.Size = New-Object System.Drawing.Size($fmtSpec.w, 22)
    $fb.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    Paint-Button $fb ($k -eq $script:LyricsPreviewFmt)
    $fb.Add_Click({
        $script:LyricsPreviewFmt = $k
        foreach ($ek in $script:LyricsFmtButtons.Keys) {
            Paint-Button $script:LyricsFmtButtons[$ek] ($ek -eq $script:LyricsPreviewFmt)
        }
        Show-LyricsPreview
    }.GetNewClosure())
    $script:lyrSplit.Panel2.Controls.Add($fb)
    $script:LyricsFmtButtons[$k] = $fb
    $fmtX += $fmtSpec.w + 4
}

$script:lyrPreview = New-Object System.Windows.Forms.TextBox
$script:lyrPreview.Multiline = $true
$script:lyrPreview.ReadOnly = $true
$script:lyrPreview.ScrollBars = "Vertical"
$script:lyrPreview.WordWrap = $true
$script:lyrPreview.Location = New-Object System.Drawing.Point(0, 26)
$script:lyrPreview.Size = New-Object System.Drawing.Size($script:lyrSplit.Panel2.Width, ($script:lyrSplit.Panel2.Height - 26))
$script:lyrPreview.Anchor = "Top, Bottom, Left, Right"
$script:lyrPreview.Font = New-Object System.Drawing.Font("Consolas", 9)
Style-Box $script:lyrPreview
$script:lyrSplit.Panel2.Controls.Add($script:lyrPreview)

function Show-LyricsPreview {
    $st = Get-LyricsStatePath
    if (-not $st -or -not (Test-Path -LiteralPath $st)) {
        $script:lyrPreview.Text = "Select a track on the left, drop an audio file above, or click Record & Play.`r`n`r`nOutputs generated automatically:`r`n- lyrics.elrc (word-level karaoke)`r`n- lyrics.lrc  (Spotify / Musixmatch synced)`r`n- lyrics.ttml (Apple / W3C XML)`r`n- lyrics.srt  (YouTube subtitles)`r`n- lyrics.md / lyrics.txt`r`n`r`nClick 'Open Studio :8765' for the browser karaoke editor & waveform scrubber."
        return
    }
    $dir = Split-Path -Parent $st
    $target = Join-Path $dir ("lyrics." + $script:LyricsPreviewFmt)
    if (Test-Path -LiteralPath $target) {
        $raw = Get-Content -LiteralPath $target -Raw -Encoding UTF8
        $script:lyrPreview.Text = if ($null -ne $raw) { $raw.Replace("`r`n", "`n").Replace("`n", "`r`n") } else { "" }
    } else {
        $fallback = Join-Path $dir "lyrics.md"
        if (Test-Path -LiteralPath $fallback) {
            $raw = Get-Content -LiteralPath $fallback -Raw -Encoding UTF8
            $norm = if ($null -ne $raw) { $raw.Replace("`r`n", "`n").Replace("`n", "`r`n") } else { "" }
            $script:lyrPreview.Text = "[lyrics.$($script:LyricsPreviewFmt) not generated yet - click Lock In or Open Studio to rebuild]`r`n`r`n" + $norm
        } else {
            $script:lyrPreview.Text = "state.json present, no exported lyrics file yet."
        }
    }
}

function Select-LyricsTrackByIndex([int]$idx) {
    if ($idx -lt 0 -or $idx -ge $script:LyricsTracks.Count) { return }
    $t = $script:LyricsTracks[$idx]
    $script:lyrArtist.Text = $t.Artist
    $script:lyrAlbum.Text = $t.Album
    $script:lyrTrack.Text = $t.Name
    if ($t.Song) { $script:lyrSong.Text = $t.Song }
    if ($t.Preroll) { $script:lyrPre.Text = $t.Preroll }
    if ($t.Lang) { $script:lyrLang.Text = $t.Lang }
    $script:lyrBadge.Text = ("{0}/{1} locked" -f $t.Locked, $t.Total)
    Show-LyricsPreview
}

function Refresh-LyricsLibrary {
    $prevStatePath = $null
    if ($script:lyrList.SelectedIndex -ge 0 -and $script:lyrList.SelectedIndex -lt $script:LyricsTracks.Count) {
        $prevStatePath = $script:LyricsTracks[$script:lyrList.SelectedIndex].StatePath
    }
    $script:LyricsTracks = @()
    $script:lyrList.Items.Clear()
    if (Test-Path -LiteralPath $script:LyricsRoot) {
        foreach ($stFile in @(Get-ChildItem -LiteralPath $script:LyricsRoot -Recurse -Filter "state.json" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
            try {
                $d = Get-Content -LiteralPath $stFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                $segs = @($d.segments)
                $locked = @($segs | Where-Object { $_.locked }).Count
                $tName = if ($d.PSObject.Properties["name"] -and $d.name) { [string]$d.name } else { $stFile.Directory.Name }
                $tArt = if ($d.PSObject.Properties["artist"] -and $d.artist) { [string]$d.artist } else { "" }
                $tAlb = if ($d.PSObject.Properties["album"] -and $d.album) { [string]$d.album } else { "" }
                $tSong = if ($d.PSObject.Properties["song_seconds"] -and $d.song_seconds) {
                    $sec = [int][math]::Round([double]$d.song_seconds)
                    ("{0}:{1:D2}" -f [math]::Floor($sec / 60), ($sec % 60))
                } else { "" }
                $tPre = if ($d.PSObject.Properties["preroll_seconds"] -and $null -ne $d.preroll_seconds) { [string]$d.preroll_seconds } else { "1" }
                $tLang = if ($d.PSObject.Properties["language"] -and $d.language) { [string]$d.language } else { "en" }
                $item = [pscustomobject]@{
                    Name = $tName; DirName = $stFile.Directory.Name; Artist = $tArt; Album = $tAlb; Song = $tSong; Preroll = $tPre; Lang = $tLang
                    Locked = $locked; Total = $segs.Count; StatePath = $stFile.FullName
                }
                $script:LyricsTracks += $item
                $label = if ($tArt) { "$tName ($tArt) [$locked/$($segs.Count)]" } else { "$tName [$locked/$($segs.Count)]" }
                [void]$script:lyrList.Items.Add($label)
            } catch { continue }
        }
    }
    $script:lyrBadge.Text = ("{0} track(s)" -f $script:LyricsTracks.Count)
    $restoreIdx = -1
    if ($prevStatePath) {
        for ($i = 0; $i -lt $script:LyricsTracks.Count; $i++) {
            if ($script:LyricsTracks[$i].StatePath -eq $prevStatePath) { $restoreIdx = $i; break }
        }
    }
    if ($restoreIdx -ge 0) {
        $script:lyrList.SelectedIndex = $restoreIdx
    } elseif ($script:LyricsTracks.Count -gt 0 -and [string]::IsNullOrWhiteSpace($script:lyrTrack.Text)) {
        $script:lyrList.SelectedIndex = 0
    } else {
        Show-LyricsPreview
    }
}

$script:lyrList.Add_SelectedIndexChanged({
    Select-LyricsTrackByIndex $script:lyrList.SelectedIndex
})
if (-not $CaptureView) { Show-LyricsPreview }

Add-Head $pageClips "Clips" 16
$clipHint = New-Object System.Windows.Forms.Label
$clipHint.Text = "Three-clip CS2 pilot with 8B vision on :8888. Source/profile-bound cache; legacy results stay untouched. Detections are not sanitized videos. One GPU slot."
$clipHint.ForeColor = $mute
$clipHint.Location = New-Object System.Drawing.Point(20, 56)
$clipHint.Size = New-Object System.Drawing.Size(($script:pageW - 40), 48)
$pageClips.Controls.Add($clipHint)
Add-Button $pageClips "Scan pilot (3)" 20 116 176 { Start-ClipScan } $true

Add-Head $pageMonitor "Monitor" 16
Add-Button $pageMonitor "Samsung" 376 14 92 { Show-Page "SamsungMonitor" } $false 26
Add-Button $pageMonitor "Layouts" 476 14 92 { Show-Page "Layouts" } $false 26
$monitorHint = [Windows.Forms.Label]::new()
$monitorHint.Text = "Dell S2522HG hardware controls. Apply uses readback; Cycle advances Dark Stabilizer without a current-level readout."
$monitorHint.ForeColor = $mute
$monitorHint.Location = [Drawing.Point]::new(20, 48)
$monitorHint.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$pageMonitor.Controls.Add($monitorHint)
$script:monitorMessage = [Windows.Forms.Label]::new()
$script:monitorMessage.Text = "Open this page to read the monitor."
$script:monitorMessage.ForeColor = $mute
$script:monitorMessage.Location = [Drawing.Point]::new(20, 340)
$script:monitorMessage.Size = [Drawing.Size]::new(($script:pageW - 40), 96)
$pageMonitor.Controls.Add($script:monitorMessage)
$script:monitorWorker = [PowerShell]::Create()
$script:monitorJob = $null
$script:monitorPrewarmWorker = [PowerShell]::Create()
$script:monitorPrewarmJob = $null
$script:monitorPrewarmGeneration = 0
$script:monitorPrewarmJobGeneration = 0
$script:monitorSnapshot = $null
$script:monitorOperation = $null
$script:monitorTarget = "dell"
$script:monitorControls = @{}
$script:monitorSliders = @{}
$script:monitorSliderDirty = @{}
$script:monitorSliderSyncing = $false
$script:monitorApply = @{}
$script:monitorNames = @{}
foreach ($spec in @(
    @{ Id = "brightness"; Name = "Brightness"; Y = 96 },
    @{ Id = "contrast"; Name = "Contrast"; Y = 136 },
    @{ Id = "preset"; Name = "Color preset"; Y = 176 },
    @{ Id = "dark_stabilizer"; Name = "Dark Stabilizer"; Y = 216 }
)) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $spec.Name
    $label.ForeColor = $ink
    $label.Location = [Drawing.Point]::new(20, ($spec.Y + 3))
    $label.Size = [Drawing.Size]::new(124, 22)
    $pageMonitor.Controls.Add($label)
    $script:monitorNames[$spec.Id] = $spec.Name
    if ($spec.Id -eq "dark_stabilizer") {
        $script:monitorDarkLevels = [Windows.Forms.Label]::new()
        $script:monitorDarkLevels.Text = "Disabled / Enabled level 1-3"
        $script:monitorDarkLevels.ForeColor = $ink
        $script:monitorDarkLevels.Location = [Drawing.Point]::new(152, ($spec.Y + 3))
        $script:monitorDarkLevels.Size = [Drawing.Size]::new(316, 22)
        $pageMonitor.Controls.Add($script:monitorDarkLevels)
        continue
    }
    if ($spec.Id -in @("brightness", "contrast")) {
        $minVal = if ($spec.Id -eq "contrast") { 25 } else { 0 }
        $slider = [Windows.Forms.TrackBar]::new()
        $slider.Minimum = $minVal
        $slider.Maximum = 100
        $slider.Value = $minVal
        $slider.TickStyle = "None"
        $slider.AutoSize = $false
        $slider.Location = [Drawing.Point]::new(152, $spec.Y)
        $slider.Size = [Drawing.Size]::new(236, 26)
        $slider.BackColor = $bg
        $slider.Enabled = $false
        $slider.Tag = $spec.Id
        $pageMonitor.Controls.Add($slider)
        $script:monitorSliders[$spec.Id] = $slider

        $control = [Windows.Forms.NumericUpDown]::new()
        $control.Maximum = 100
        $control.Minimum = $minVal
        $control.DecimalPlaces = 0
        $control.Location = [Drawing.Point]::new(396, $spec.Y)
        $control.Size = [Drawing.Size]::new(72, 26)
        $control.Tag = $spec.Id
        $slider.Add_Scroll({
            param($sender, $event)
            if ($script:monitorSliderSyncing) { return }
            $id = [string]$sender.Tag
            $script:monitorSliderDirty[$id] = $true
            $script:monitorSliderSyncing = $true
            try { $script:monitorControls[$id].Value = $sender.Value } finally { $script:monitorSliderSyncing = $false }
        })
        $slider.Add_MouseUp({
            param($sender, $event)
            $id = [string]$sender.Tag
            $wasDirty = [bool]$script:monitorSliderDirty[$id]
            $script:monitorSliderDirty[$id] = $false
            if (-not $sender.Enabled -or $event.Button -ne [Windows.Forms.MouseButtons]::Left -or -not $wasDirty) { return }
            if ($script:monitorSnapshot -and $script:monitorSnapshot.$id.supported -and [int]$script:monitorSnapshot.$id.current -eq [int]$sender.Value) { return }
            Start-MonitorOperation $id ([string][int]$sender.Value)
        })
        $control.Add_ValueChanged({
            param($sender, $event)
            if ($script:monitorSliderSyncing) { return }
            $id = [string]$sender.Tag
            if ($script:monitorSliders.ContainsKey($id)) {
                $script:monitorSliderSyncing = $true
                try { $script:monitorSliders[$id].Value = [int]$sender.Value } finally { $script:monitorSliderSyncing = $false }
            }
        })
    } else {
        $control = [Windows.Forms.ComboBox]::new()
        $control.DropDownStyle = "DropDownList"
        $control.Location = [Drawing.Point]::new(152, $spec.Y)
        $control.Size = [Drawing.Size]::new(316, 26)
    }
    $control.BackColor = $fieldBg
    $control.ForeColor = $ink
    $control.Enabled = $false
    $pageMonitor.Controls.Add($control)
    $script:monitorControls[$spec.Id] = $control
    $apply = [Windows.Forms.Button]::new()
    $apply.Text = "Apply"
    $apply.Tag = $spec.Id
    $apply.Location = [Drawing.Point]::new(476, $spec.Y)
    $apply.Size = [Drawing.Size]::new(92, 26)
    Paint-Button $apply $true
    $apply.Enabled = $false
    $apply.Add_Click({
        param($sender, $event)
        $id = [string]$sender.Tag
        $inputControl = $script:monitorControls[$id]
        $value = if ($id -eq "preset") {
            if ($inputControl.SelectedIndex -lt 0) { return }
            [string]$script:monitorSnapshot.presets[$inputControl.SelectedIndex].id
        } else { [string][int]$inputControl.Value }
        Start-MonitorOperation $id $value
    })
    $pageMonitor.Controls.Add($apply)
    $script:monitorApply[$spec.Id] = $apply
}
$script:monitorCycle = [Windows.Forms.Button]::new()
$script:monitorCycle.Text = "Cycle (F9)"
$script:monitorCycle.Location = [Drawing.Point]::new(476, 216)
$script:monitorCycle.Size = [Drawing.Size]::new(92, 26)
$script:monitorCycle.Enabled = $false
Paint-Button $script:monitorCycle $true
$script:monitorCycle.Add_Click({ Start-MonitorOperation "dark_stabilizer_cycle" })
$pageMonitor.Controls.Add($script:monitorCycle)
$script:monitorClaimHotkey = [Windows.Forms.Button]::new()
$script:monitorClaimHotkey.Text = "Claim F9"
$script:monitorClaimHotkey.Location = [Drawing.Point]::new(376, 256)
$script:monitorClaimHotkey.Size = [Drawing.Size]::new(92, 26)
Paint-Button $script:monitorClaimHotkey $false
$script:monitorClaimHotkey.Add_Click({ Register-MonitorHotkey })
$pageMonitor.Controls.Add($script:monitorClaimHotkey)
$script:monitorRefresh = [Windows.Forms.Button]::new()
$script:monitorRefresh.Text = "Refresh"
$script:monitorRefresh.Location = [Drawing.Point]::new(476, 256)
$script:monitorRefresh.Size = [Drawing.Size]::new(92, 26)
Paint-Button $script:monitorRefresh $false
$script:monitorRefresh.Add_Click({ Start-MonitorOperation "read" })
$pageMonitor.Controls.Add($script:monitorRefresh)
$script:monitorHotkey = [DeskMonitorHotkey]::new(0x78)
$script:monitorHotkey.Add_Pressed({ Start-MonitorOperation "dark_stabilizer_cycle" })
$script:monitorHotkeyHint = [Windows.Forms.Label]::new()
$script:monitorHotkeyHint.Text = "F9 registration pending."
$script:monitorHotkeyHint.ForeColor = $mute
$script:monitorHotkeyHint.Location = [Drawing.Point]::new(20, 290)
$script:monitorHotkeyHint.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$pageMonitor.Controls.Add($script:monitorHotkeyHint)
$monitorNote = [Windows.Forms.Label]::new()
$monitorNote.Text = "DDM is not required. F9 stays active while Command Center is hidden; quit releases it. No mouse hooks, automatic cycle retries or background monitor polling."
$monitorNote.ForeColor = $mute
$monitorNote.Location = [Drawing.Point]::new(20, 444)
$monitorNote.Size = [Drawing.Size]::new(($script:pageW - 40), 60)
$pageMonitor.Controls.Add($monitorNote)

function Set-MonitorEnabled {
    foreach ($id in $script:monitorControls.Keys) {
        $enabled = -not $script:monitorJob -and -not $script:displayJob -and $script:monitorSnapshot -and
            $script:monitorSnapshot.$id.supported
        $script:monitorControls[$id].Enabled = [bool]$enabled
        if ($script:monitorSliders.ContainsKey($id)) { $script:monitorSliders[$id].Enabled = [bool]$enabled }
        $script:monitorApply[$id].Enabled = [bool]$enabled
        if ($id -eq "preset" -and $script:monitorControls[$id].SelectedIndex -lt 0) {
            $script:monitorApply[$id].Enabled = $false
        }
        Paint-Button $script:monitorApply[$id] $script:monitorApply[$id].Enabled
    }
    $script:monitorRefresh.Enabled = -not $script:monitorJob -and -not $script:displayJob
    $script:monitorCycle.Enabled = -not $script:monitorJob -and -not $script:displayJob -and $script:monitorSnapshot -and
        $script:monitorSnapshot.dark_stabilizer_cycle.supported
    Paint-Button $script:monitorCycle $script:monitorCycle.Enabled
    if (Get-Command Set-SamsungMonitorEnabled -ErrorAction SilentlyContinue) { Set-SamsungMonitorEnabled }
}
function Show-MonitorNotice([string]$Text, [bool]$Failed = $false, [string]$Title = "Dell S2522HG") {
    $script:monitorMessage.Text = $Text
    $script:lastMonitorNoticeTitle = $Title
    if ($script:ni -and -not $CaptureView -and -not $script:DeskUiSmoke -and ($Failed -or -not $pageMonitor.Visible)) {
        $icon = if ($Failed) { [Windows.Forms.ToolTipIcon]::Warning } else { [Windows.Forms.ToolTipIcon]::Info }
        $script:ni.ShowBalloonTip(3000, $Title, $Text, $icon)
    }
}
function Register-MonitorHotkey {
    if ($script:monitorHotkey.Register()) {
        $script:monitorHotkeyHint.Text = "F9 ready, including while Command Center is hidden. Each press advances one step; current level is unavailable."
        if ($script:monitorMessage.Text -like "F9 unavailable*") {
            Show-MonitorNotice "F9 registered. Each press sends one cycle command; current level is unavailable." $false "Dark Stabilizer"
        }
    } else {
        $script:monitorHotkeyHint.Text = "F9 unavailable (Windows error $($script:monitorHotkey.RegistrationError)). Exit DDM/other F9 owner, then Claim F9."
        Show-MonitorNotice $script:monitorHotkeyHint.Text $true "Dark Stabilizer"
    }
    $script:monitorClaimHotkey.Enabled = -not $script:monitorHotkey.Registered
}
function Start-MonitorOperation([string]$Control, [string]$Value) {
    $noticeTitle = if ($Control -eq "dark_stabilizer_cycle") { "Dark Stabilizer" } else { "Dell S2522HG" }
    if ($script:displayJob) {
        Show-MonitorNotice "Display layout operation is busy; no monitor command sent or queued." $true $noticeTitle
        return
    }
    if ($Control -eq "contrast") {
        try { Assert-DeskMonitorContrast $Value }
        catch {
            Show-MonitorNotice "$($_.Exception.Message) No command sent." $true "Dell S2522HG"
            return
        }
    }
    if ($script:monitorJob) {
        if ($Control -eq "dark_stabilizer_cycle") {
            Show-MonitorNotice "Monitor busy. This cycle press was not sent or queued; wait for the current operation." $true "Dark Stabilizer"
        }
        return
    }
    if ($Control -eq "dark_stabilizer_cycle" -and $script:monitorSnapshot -and
            -not $script:monitorSnapshot.dark_stabilizer_cycle.supported) {
        Show-MonitorNotice "Dark Stabilizer cycling is not advertised by this monitor; no command sent." $true "Dark Stabilizer"
        return
    }
    $script:monitorMessage.Text = if ($Control -eq "read") {
        "Reading Dell S2522HG... DDC/CI discovery can take several seconds."
    } elseif ($Control -eq "dark_stabilizer_cycle") {
        "Sending one Dark Stabilizer cycle command. Current level is unavailable."
    } else { "Applying $Control and checking the monitor's readback..." }
    $script:monitorOperation = $Control
    $script:monitorTarget = "dell"
    $script:monitorPrewarmGeneration++
    try {
        $script:monitorWorker.Commands.Clear()
        $script:monitorWorker.Streams.Error.Clear()
        $request = [pscustomobject]@{ Control = $Control; Value = $Value; Target = "dell"; ReuseSession = $true }
        [void]$script:monitorWorker.AddCommand($PSCommandPath).AddParameter("MonitorRequest", $request)
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
    } catch {
        Show-MonitorNotice "Monitor operation could not start: $($_.Exception.Message)" $true $noticeTitle
        $script:monitorOperation = $null
    }
    Set-MonitorEnabled
    Set-DisplayEnabled
}
function Apply-DellMonitorSnapshot($Snapshot) {
    $script:monitorSnapshot = $Snapshot
    $warnings = @()
    foreach ($id in $script:monitorControls.Keys) {
        $state = $script:monitorSnapshot.$id
        if (-not $state.supported) {
            $warnings += "$($script:monitorNames[$id]): $($state.error)"
            continue
        }
        if ($id -in @("brightness", "contrast")) {
            $minimum = $script:monitorControls[$id].Minimum
            $script:monitorControls[$id].Value = [Math]::Max($minimum, $state.current)
            if ($state.current -lt $minimum) {
                $warnings += "Hardware contrast is $($state.current), below the allowed minimum $minimum. The input is $minimum for the next Apply; no setting was changed."
            }
        }
    }
    if (-not $script:monitorSnapshot.dark_stabilizer.supported) {
        $warnings += "Dark Stabilizer: $($script:monitorSnapshot.dark_stabilizer.error)"
    }
    $presetsBox = $script:monitorControls.preset
    $presetsBox.Items.Clear()
    foreach ($preset in $script:monitorSnapshot.presets) { [void]$presetsBox.Items.Add([string]$preset.name) }
    $presetsBox.SelectedIndex = -1
    for ($i = 0; $i -lt $script:monitorSnapshot.presets.Count; $i++) {
        if ($script:monitorSnapshot.presets[$i].id -eq $script:monitorSnapshot.preset.id) {
            $presetsBox.SelectedIndex = $i
        }
    }
    $script:monitorMessage.Text = "$($script:monitorSnapshot.model) on $($script:monitorSnapshot.display)`r`n"
    $script:monitorMessage.Text += if ($script:monitorSnapshot.action) {
        "Cycle command accepted. Current level unavailable; observe the picture."
    } elseif ($script:monitorSnapshot.changed) {
        "Applied $($script:monitorNames[$script:monitorSnapshot.changed.control]): $($script:monitorSnapshot.changed.requested). Hardware readback confirmed."
    } else { "Current settings read from the monitor." }
    if ($warnings.Count) { $script:monitorMessage.Text += "`r`n" + ($warnings -join "`r`n") }
    if (-not $script:monitorSnapshot.dark_stabilizer_cycle.supported) {
        $script:monitorMessage.Text += "`r`nCycle: $($script:monitorSnapshot.dark_stabilizer_cycle.error)"
    }
}

function Start-MonitorPrewarm {
    if ($CaptureView -or $script:DeskUiSmoke -or $script:monitorSnapshot -or $script:monitorJob -or $script:monitorPrewarmJob) { return }
    try {
        $script:monitorPrewarmGeneration++
        $script:monitorPrewarmJobGeneration = $script:monitorPrewarmGeneration
        $script:monitorPrewarmWorker.Commands.Clear()
        $script:monitorPrewarmWorker.Streams.Error.Clear()
        $request = [pscustomobject]@{ Control = "read"; Value = ""; Target = "dell"; ReuseSession = $true }
        [void]$script:monitorPrewarmWorker.AddCommand($PSCommandPath).AddParameter("MonitorRequest", $request)
        $script:monitorPrewarmJob = $script:monitorPrewarmWorker.BeginInvoke()
    } catch {
        $script:monitorPrewarmJob = $null
    }
}

function Update-MonitorPrewarm {
    if (-not $script:monitorPrewarmJob -or -not $script:monitorPrewarmJob.IsCompleted) { return }
    $job = $script:monitorPrewarmJob
    $gen = $script:monitorPrewarmJobGeneration
    $script:monitorPrewarmJob = $null
    $failure = $null
    try {
        $result = @($script:monitorPrewarmWorker.EndInvoke($job))
        if ($script:monitorPrewarmWorker.HadErrors) {
            $failure = ($script:monitorPrewarmWorker.Streams.Error | Out-String).Trim()
        } elseif ($gen -ne $script:monitorPrewarmGeneration -or $script:monitorSnapshot -or $script:monitorJob) {
            return
        } elseif ($result.Count -ne 1 -or $result[0].ok -ne $true) {
            $failure = "Invalid monitor snapshot."
        } else {
            Apply-DellMonitorSnapshot $result[0]
            Set-MonitorEnabled
            return
        }
    } catch {
        $failure = $_.Exception.GetBaseException().Message
    }
    # Silent background pre-warm never pops tray balloons or disables Layouts/Samsung,
    # but if Dell controls is waiting on this pre-warm, clear the stuck "Reading..." text.
    if ($failure -and $gen -eq $script:monitorPrewarmGeneration -and -not $script:monitorSnapshot -and
            -not $script:monitorJob -and $script:monitorMessage.Text -like "Reading Dell S2522HG*") {
        $script:monitorMessage.Text = "Monitor error: $failure"
        Set-MonitorEnabled
    }
}

function Update-Monitor {
    if (-not $script:monitorJob -or -not $script:monitorJob.IsCompleted) { return }
    $target = if ($script:monitorTarget) { $script:monitorTarget } else { "dell" }
    try {
        $result = @($script:monitorWorker.EndInvoke($script:monitorJob))
        if ($script:monitorWorker.HadErrors) {
            throw ($script:monitorWorker.Streams.Error | Out-String).Trim()
        }
        if ($result.Count -ne 1 -or $result[0].ok -ne $true) { throw "Invalid monitor snapshot." }
        if ($target -eq "samsung") {
            $script:samsungSnapshot = $result[0]
            $warnings = @()
            foreach ($id in $script:samsungControls.Keys) {
                $state = $script:samsungSnapshot.$id
                if (-not $state.supported) {
                    $warnings += "$($script:samsungNames[$id]): $($state.error)"
                    continue
                }
                $minimum = $script:samsungControls[$id].Minimum
                $script:samsungControls[$id].Value = [Math]::Max($minimum, $state.current)
                if ($state.current -lt $minimum) {
                    $warnings += "Hardware contrast is $($state.current), below the allowed minimum $minimum. The input is $minimum for the next Apply; no setting was changed."
                }
            }
            $script:samsungMessage.Text = "$($script:samsungSnapshot.model) on $($script:samsungSnapshot.display)`r`n"
            $script:samsungMessage.Text += if ($script:samsungSnapshot.changed) {
                "Applied $($script:samsungNames[$script:samsungSnapshot.changed.control]): $($script:samsungSnapshot.changed.requested). Hardware readback confirmed."
            } else { "Current settings read from the monitor." }
            if ($warnings.Count) { $script:samsungMessage.Text += "`r`n" + ($warnings -join "`r`n") }
            return
        }
        Apply-DellMonitorSnapshot $result[0]
        if ($script:monitorSnapshot.action) {
            $actionTitle = if ($script:monitorSnapshot.action.control -eq "dark_stabilizer_cycle") { "Dark Stabilizer" } else { "Dell S2522HG" }
            Show-MonitorNotice $script:monitorMessage.Text $false $actionTitle
        }
    } catch {
        if ($target -eq "samsung") {
            $script:samsungSnapshot = $null
            $script:samsungMessage.Text = "Samsung monitor error: $($_.Exception.Message)"
        } else {
            $script:monitorSnapshot = $null
            $script:monitorControls.preset.SelectedIndex = -1
            $isDarkCycle = ($script:monitorOperation -eq "dark_stabilizer_cycle")
            Show-MonitorNotice "Monitor error: $($_.Exception.Message)" $isDarkCycle $(if ($isDarkCycle) { "Dark Stabilizer" } else { "Dell S2522HG" })
        }
    } finally {
        $script:monitorJob = $null
        $script:monitorOperation = $null
        $script:monitorTarget = "dell"
        Set-MonitorEnabled
        Set-DisplayEnabled
    }
}
$script:monitorControls.preset.Add_SelectedIndexChanged({ Set-MonitorEnabled })

Add-Head $pageSamsungMonitor "Samsung C32F391" 16
Add-Button $pageSamsungMonitor "Dell" 376 14 92 { Show-Page "Monitor" } $false 26
Add-Button $pageSamsungMonitor "Layouts" 476 14 92 { Show-Page "Layouts" } $false 26
$samsungHint = [Windows.Forms.Label]::new()
$samsungHint.Text = "Samsung C32F391 hardware controls (DDC/CI). Apply uses verified readback."
$samsungHint.ForeColor = $mute
$samsungHint.Location = [Drawing.Point]::new(20, 48)
$samsungHint.Size = [Drawing.Size]::new(($script:pageW - 40), 30)
$pageSamsungMonitor.Controls.Add($samsungHint)
$script:samsungSnapshot = $null
$script:samsungControls = @{}
$script:samsungSliders = @{}
$script:samsungSliderDirty = @{}
$script:samsungApply = @{}
$script:samsungNames = @{}
foreach ($spec in @(
    @{ Id = "brightness"; Name = "Brightness"; Y = 88; Min = 0 },
    @{ Id = "contrast"; Name = "Contrast"; Y = 126; Min = 0 },
    @{ Id = "volume"; Name = "Volume"; Y = 164; Min = 0 },
    @{ Id = "red_gain"; Name = "Red gain"; Y = 202; Min = 0 },
    @{ Id = "green_gain"; Name = "Green gain"; Y = 240; Min = 0 },
    @{ Id = "blue_gain"; Name = "Blue gain"; Y = 278; Min = 0 }
)) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $spec.Name
    $label.ForeColor = $ink
    $label.Location = [Drawing.Point]::new(20, ($spec.Y + 3))
    $label.Size = [Drawing.Size]::new(124, 22)
    $pageSamsungMonitor.Controls.Add($label)
    $script:samsungNames[$spec.Id] = $spec.Name
    $control = [Windows.Forms.NumericUpDown]::new()
    $control.Maximum = 100
    $control.Minimum = [int]$spec.Min
    $control.DecimalPlaces = 0
    $control.Tag = $spec.Id
    if ($spec.Id -in @("brightness", "contrast")) {
        $slider = [Windows.Forms.TrackBar]::new()
        $slider.Minimum = [int]$spec.Min
        $slider.Maximum = 100
        $slider.Value = [int]$spec.Min
        $slider.TickStyle = "None"
        $slider.AutoSize = $false
        $slider.Location = [Drawing.Point]::new(152, $spec.Y)
        $slider.Size = [Drawing.Size]::new(236, 26)
        $slider.BackColor = $bg
        $slider.Enabled = $false
        $slider.Tag = $spec.Id
        $pageSamsungMonitor.Controls.Add($slider)
        $script:samsungSliders[$spec.Id] = $slider

        $control.Location = [Drawing.Point]::new(396, $spec.Y)
        $control.Size = [Drawing.Size]::new(72, 26)
        $slider.Add_Scroll({
            param($sender, $event)
            if ($script:monitorSliderSyncing) { return }
            $id = [string]$sender.Tag
            $script:samsungSliderDirty[$id] = $true
            $script:monitorSliderSyncing = $true
            try { $script:samsungControls[$id].Value = $sender.Value } finally { $script:monitorSliderSyncing = $false }
        })
        $slider.Add_MouseUp({
            param($sender, $event)
            $id = [string]$sender.Tag
            $wasDirty = [bool]$script:samsungSliderDirty[$id]
            $script:samsungSliderDirty[$id] = $false
            if (-not $sender.Enabled -or $event.Button -ne [Windows.Forms.MouseButtons]::Left -or -not $wasDirty) { return }
            if ($script:samsungSnapshot -and $script:samsungSnapshot.$id.supported -and [int]$script:samsungSnapshot.$id.current -eq [int]$sender.Value) { return }
            Start-SamsungMonitorOperation $id ([string][int]$sender.Value)
        })
        $control.Add_ValueChanged({
            param($sender, $event)
            if ($script:monitorSliderSyncing) { return }
            $id = [string]$sender.Tag
            if ($script:samsungSliders.ContainsKey($id)) {
                $script:monitorSliderSyncing = $true
                try { $script:samsungSliders[$id].Value = [int]$sender.Value } finally { $script:monitorSliderSyncing = $false }
            }
        })
    } else {
        $control.Location = [Drawing.Point]::new(152, $spec.Y)
        $control.Size = [Drawing.Size]::new(316, 26)
    }
    $control.BackColor = $fieldBg
    $control.ForeColor = $ink
    $control.Enabled = $false
    $pageSamsungMonitor.Controls.Add($control)
    $script:samsungControls[$spec.Id] = $control
    $apply = [Windows.Forms.Button]::new()
    $apply.Text = "Apply"
    $apply.Tag = $spec.Id
    $apply.Location = [Drawing.Point]::new(476, $spec.Y)
    $apply.Size = [Drawing.Size]::new(92, 26)
    Paint-Button $apply $true
    $apply.Enabled = $false
    $apply.Add_Click({
        param($sender, $event)
        $id = [string]$sender.Tag
        Start-SamsungMonitorOperation $id ([string][int]$script:samsungControls[$id].Value)
    })
    $pageSamsungMonitor.Controls.Add($apply)
    $script:samsungApply[$spec.Id] = $apply
}
$script:samsungRefresh = [Windows.Forms.Button]::new()
$script:samsungRefresh.Text = "Refresh"
$script:samsungRefresh.Location = [Drawing.Point]::new(476, 318)
$script:samsungRefresh.Size = [Drawing.Size]::new(92, 26)
Paint-Button $script:samsungRefresh $false
$script:samsungRefresh.Add_Click({ Start-SamsungMonitorOperation "read" })
$pageSamsungMonitor.Controls.Add($script:samsungRefresh)
$script:samsungMessage = [Windows.Forms.Label]::new()
$script:samsungMessage.Text = "Open this page to read the Samsung monitor."
$script:samsungMessage.ForeColor = $mute
$script:samsungMessage.Location = [Drawing.Point]::new(20, 356)
$script:samsungMessage.Size = [Drawing.Size]::new(($script:pageW - 40), 90)
$pageSamsungMonitor.Controls.Add($script:samsungMessage)
$samsungNote = [Windows.Forms.Label]::new()
$samsungNote.Text = "Identifies C32F391 by EDID and uses paced DDC/CI. Dell F9 Dark Stabilizer hotkey is separate."
$samsungNote.ForeColor = $mute
$samsungNote.Location = [Drawing.Point]::new(20, 456)
$samsungNote.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$pageSamsungMonitor.Controls.Add($samsungNote)

function Set-SamsungMonitorEnabled {
    foreach ($id in $script:samsungControls.Keys) {
        $enabled = -not $script:monitorJob -and -not $script:displayJob -and $script:samsungSnapshot -and
            $script:samsungSnapshot.$id.supported
        $script:samsungControls[$id].Enabled = [bool]$enabled
        if ($script:samsungSliders.ContainsKey($id)) { $script:samsungSliders[$id].Enabled = [bool]$enabled }
        $script:samsungApply[$id].Enabled = [bool]$enabled
        Paint-Button $script:samsungApply[$id] $script:samsungApply[$id].Enabled
    }
    $script:samsungRefresh.Enabled = -not $script:monitorJob -and -not $script:displayJob
}
function Start-SamsungMonitorOperation([string]$Control, [string]$Value = "") {
    if ($script:displayJob) {
        $script:samsungMessage.Text = "Display layout operation is busy; no monitor command sent or queued."
        return
    }
    if ($Control -eq "contrast") {
        try { Assert-DeskMonitorContrast $Value -Target "samsung" }
        catch {
            $script:samsungMessage.Text = "$($_.Exception.Message) No command sent."
            return
        }
    }
    if ($script:monitorJob) {
        $script:samsungMessage.Text = "Monitor busy. Wait for the current operation to finish."
        return
    }
    $script:samsungMessage.Text = if ($Control -eq "read") {
        "Reading Samsung C32F391 via DDC/CI..."
    } else { "Applying $Control and checking Samsung readback..." }
    $script:monitorOperation = $Control
    $script:monitorTarget = "samsung"
    try {
        $script:monitorWorker.Commands.Clear()
        $script:monitorWorker.Streams.Error.Clear()
        $request = [pscustomobject]@{ Control = $Control; Value = $Value; Target = "samsung"; ReuseSession = $true }
        [void]$script:monitorWorker.AddCommand($PSCommandPath).AddParameter("MonitorRequest", $request)
        $script:monitorJob = $script:monitorWorker.BeginInvoke()
    } catch {
        $script:samsungMessage.Text = "Samsung monitor operation could not start: $($_.Exception.Message)"
        $script:monitorOperation = $null
        $script:monitorTarget = "dell"
    }
    Set-MonitorEnabled
    Set-DisplayEnabled
}

Add-Head $pageDisplayLayouts "Display layouts" 16
Add-Button $pageDisplayLayouts "Samsung controls" 300 14 148 { Show-Page "SamsungMonitor" } $false 26
Add-Button $pageDisplayLayouts "Dell controls" 456 14 112 { Show-Page "Monitor" } $false 26
$layoutHint = [Windows.Forms.Label]::new()
$layoutHint.Text = "Save the layout configured in Windows. Apply switches directly to a saved profile, without a Keep popup. Monitor picture settings are separate."
$layoutHint.Location = [Drawing.Point]::new(20, 48)
$layoutHint.Size = [Drawing.Size]::new(($script:pageW - 40), 44)
$layoutHint.ForeColor = $mute
$pageDisplayLayouts.Controls.Add($layoutHint)
$script:displayWorker = [PowerShell]::Create()
$script:displayJob = $null
$script:displaySnapshot = $null
$script:displayRequest = $null
$script:displayNotice = "No display layout has been changed."
$script:displayDetailProfile = $null
$script:displayHotkeys = @()
$script:displayHotkeyNames = @{}
$script:displayHotkeyStatus = @()
$script:displayButtons = @{}
foreach ($spec in @(@{ Text = "Profile"; Y = 96 }, @{ Text = "New name"; Y = 136 }, @{ Text = "Hotkey"; Y = 176 })) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $spec.Text
    $label.Location = [Drawing.Point]::new(20, ($spec.Y + 3))
    $label.Size = [Drawing.Size]::new(124, 22)
    $label.ForeColor = $ink
    $pageDisplayLayouts.Controls.Add($label)
}
$script:displayProfilesBox = [Windows.Forms.ComboBox]::new()
$script:displayProfilesBox.DropDownStyle = "DropDownList"
$script:displayProfilesBox.Location = [Drawing.Point]::new(152, 96)
$script:displayProfilesBox.Size = [Drawing.Size]::new(316, 26)
$script:displayProfilesBox.BackColor = $fieldBg
$script:displayProfilesBox.ForeColor = $ink
$pageDisplayLayouts.Controls.Add($script:displayProfilesBox)
$script:displayNameBox = [Windows.Forms.TextBox]::new()
$script:displayNameBox.Location = [Drawing.Point]::new(152, 136)
$script:displayNameBox.Size = [Drawing.Size]::new(316, 26)
Style-Box $script:displayNameBox
$pageDisplayLayouts.Controls.Add($script:displayNameBox)
$script:displayHotkeyBox = [Windows.Forms.ComboBox]::new()
$script:displayHotkeyBox.DropDownStyle = "DropDownList"
$script:displayHotkeyBox.Location = [Drawing.Point]::new(152, 176)
$script:displayHotkeyBox.Size = [Drawing.Size]::new(316, 26)
$script:displayHotkeyBox.BackColor = $fieldBg
$script:displayHotkeyBox.ForeColor = $ink
[void]$script:displayHotkeyBox.Items.Add("None")
foreach ($number in 1..12) { [void]$script:displayHotkeyBox.Items.Add("Ctrl+Alt+F$number") }
$script:displayHotkeyBox.SelectedIndex = 0
$pageDisplayLayouts.Controls.Add($script:displayHotkeyBox)
$script:displayDetails = [Windows.Forms.TextBox]::new()
$script:displayDetails.Multiline = $true
$script:displayDetails.ReadOnly = $true
$script:displayDetails.ScrollBars = "Vertical"
$script:displayDetails.Location = [Drawing.Point]::new(20, 294)
$script:displayDetails.Size = [Drawing.Size]::new(($script:pageW - 40), 294)
$script:displayDetails.Anchor = "Top, Bottom, Left, Right"
Style-Box $script:displayDetails
$pageDisplayLayouts.Controls.Add($script:displayDetails)
foreach ($spec in @(
    @{ Id = "apply"; Text = "Apply"; X = 476; Y = 96; W = 92 },
    @{ Id = "save"; Text = "Save"; X = 476; Y = 136; W = 92 },
    @{ Id = "hotkey"; Text = "Set hotkey"; X = 476; Y = 176; W = 92 },
    @{ Id = "preview"; Text = "Preview"; X = 200; Y = 216; W = 84 },
    @{ Id = "overwrite"; Text = "Overwrite"; X = 292; Y = 216; W = 92 },
    @{ Id = "delete"; Text = "Delete"; X = 392; Y = 216; W = 76 },
    @{ Id = "list"; Text = "Refresh"; X = 476; Y = 216; W = 92 },
    @{ Id = "current"; Text = "Read current"; X = 248; Y = 254; W = 120 },
    @{ Id = "recover"; Text = "Recover previous layout"; X = 376; Y = 254; W = 192 }
)) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $spec.Text
    $button.Tag = $spec.Id
    $button.Location = [Drawing.Point]::new($spec.X, $spec.Y)
    $button.Size = [Drawing.Size]::new($spec.W, 26)
    Paint-Button $button ($spec.Id -in @("apply", "save", "hotkey"))
    $button.Add_Click({
        param($sender, $event)
        try {
            $operation = [string]$sender.Tag
            $name = $null
            $overwrite = $false
            if ($operation -eq "save") { $name = $script:displayNameBox.Text }
            elseif ($operation -in @("preview", "apply", "overwrite", "delete", "hotkey")) {
                $profile = Get-SelectedDisplayProfile
                if (-not $profile) { throw "Select a display profile first." }
                $name = [string]$profile.name
            }
            if ($operation -in @("overwrite", "delete")) {
                $verb = if ($operation -eq "overwrite") { "Replace" } else { "Delete" }
                if ([Windows.Forms.MessageBox]::Show("$verb GodBrain display profile '$name'? Monitor Profile Switcher's profiles are untouched.",
                        "Display layouts", "YesNo", "Warning", "Button2") -ne "Yes") { return }
                if ($operation -eq "overwrite") { $operation = "save"; $overwrite = $true }
            }
            Start-DisplayOperation $operation $name $script:displayHotkeyBox.SelectedIndex $overwrite
        } catch { $script:displayNotice = "Display layout error: $($_.Exception.Message)"; Update-DisplayDetails }
    })
    $script:displayButtons[$spec.Id] = $button
    $pageDisplayLayouts.Controls.Add($button)
}
function Get-SelectedDisplayProfile {
    $index = $script:displayProfilesBox.SelectedIndex
    if ($script:displaySnapshot -and $index -ge 0 -and $index -lt $script:displaySnapshot.profiles.Count) {
        return $script:displaySnapshot.profiles[$index]
    }
    return $null
}
function Format-DisplayProfile($Profile) {
    $lines = @("Profile: $($Profile.name)")
    foreach ($display in $Profile.displays) {
        $primary = if ($display.primary) { " primary" } else { "" }
        $orientation = @("landscape", "portrait", "landscape flipped", "portrait flipped")[$display.rotation - 1]
        $lines += "$($display.label): $($display.width)x$($display.height), $([Math]::Round($display.refresh_hz, 3)) Hz, $orientation, ($($display.x),$($display.y))$primary"
    }
    return $lines -join "`r`n"
}
function Update-DisplayDetails {
    $lines = @($script:displayNotice)
    if ($script:displaySnapshot.recovery_pending) {
        $lines += "UNFINISHED SWITCH: use Recover previous layout. Other layout changes are blocked."
    }
    $profile = if ($script:displayDetailProfile) { $script:displayDetailProfile } else { Get-SelectedDisplayProfile }
    if ($profile) { $lines += ""; $lines += Format-DisplayProfile $profile }
    if ($script:displayHotkeyStatus.Count) { $lines += ""; $lines += $script:displayHotkeyStatus }
    $script:displayDetails.Text = $lines -join "`r`n"
}
function Clear-DisplayHotkeys {
    foreach ($hotkey in $script:displayHotkeys) { $hotkey.Dispose() }
    $script:displayHotkeys = @()
    $script:displayHotkeyNames = @{}
}
function Register-DisplayHotkeys {
    Clear-DisplayHotkeys
    $script:displayHotkeyStatus = @()
    if ($script:displaySnapshot.recovery_pending) { return }
    foreach ($profile in $script:displaySnapshot.profiles) {
        if ($profile.hotkey -eq 0) { continue }
        $hotkey = [DeskMonitorHotkey]::new([uint32](0x6F + $profile.hotkey), 3)
        $script:displayHotkeys += $hotkey
        $script:displayHotkeyNames[$hotkey.Handle.ToInt64()] = [string]$profile.name
        $hotkey.Add_Pressed({
            param($sender, $event)
            Start-DisplayOperation "apply" $script:displayHotkeyNames[$sender.Handle.ToInt64()]
        })
        if ($hotkey.Register()) { $script:displayHotkeyStatus += "Ctrl+Alt+F$($profile.hotkey): $($profile.name) ready (also while Command Center is hidden)." }
        else { $script:displayHotkeyStatus += "Ctrl+Alt+F$($profile.hotkey): unavailable, Windows error $($hotkey.RegistrationError). Release its other owner, then Refresh." }
    }
}
function Set-DisplayEnabled {
    $busy = $script:displayJob -or $script:monitorJob
    $selected = $null -ne (Get-SelectedDisplayProfile)
    $pending = $script:displaySnapshot.recovery_pending
    foreach ($id in $script:displayButtons.Keys) {
        $enabled = -not $busy
        if ($id -in @("preview", "apply", "overwrite", "delete", "hotkey")) { $enabled = $enabled -and $selected }
        if ($pending -and $id -notin @("list", "recover")) { $enabled = $false }
        $script:displayButtons[$id].Enabled = [bool]$enabled
        Paint-Button $script:displayButtons[$id] ($id -in @("apply", "save", "hotkey"))
    }
    $script:displayProfilesBox.Enabled = -not $busy
    $script:displayNameBox.Enabled = -not $busy -and -not $pending
    $script:displayHotkeyBox.Enabled = -not $busy -and -not $pending
}
function Start-DisplayOperation([string]$Operation, [string]$Name, [int]$Hotkey = 0, [bool]$Overwrite = $false) {
    try {
        if ($Operation -in @("save", "preview", "apply", "hotkey", "delete")) { Assert-DisplayProfileName $Name }
        if ($script:displayJob -or $script:monitorJob) { throw "Monitor/display operation is busy; no request sent or queued." }
        if ($script:displaySnapshot.recovery_pending -and $Operation -notin @("list", "recover")) {
            throw "An unfinished switch requires Recover previous layout."
        }
        $script:displayWorker.Dispose()
        $script:displayWorker = [PowerShell]::Create()
        $request = [pscustomobject]@{ Operation = $Operation; Name = $Name; Hotkey = $Hotkey; Overwrite = $Overwrite }
        [void]$script:displayWorker.AddCommand($PSCommandPath).AddParameter("DisplayRequest", $request)
        $script:displayRequest = $request
        $script:displayJob = $script:displayWorker.BeginInvoke()
        $script:displayDetailProfile = $null
        $script:displayNotice = if ($Operation -eq "apply") {
            "Switching to saved profile '$Name' without a confirmation popup. Validating and verifying the display configuration."
        } else { "Display layouts: $Operation..." }
    } catch { $script:displayNotice = "Display layout error: $($_.Exception.Message)" }
    Set-DisplayEnabled; Set-MonitorEnabled; Update-DisplayDetails
}
function Update-DisplayOperation {
    if (-not $script:displayJob -or -not $script:displayJob.IsCompleted) { return }
    $refresh = $false
    try {
        $results = @($script:displayWorker.EndInvoke($script:displayJob))
        if ($script:displayWorker.HadErrors) { throw ($script:displayWorker.Streams.Error | Out-String).Trim() }
        if ($results.Count -ne 1) { throw "Invalid display-profile result count." }
        $request = $script:displayRequest
        $result = Assert-DisplayProfileResult $results[0] $request.Operation $request.Name
        if ($request.Operation -eq "list") {
            $selected = [string]$script:displayProfilesBox.Text
            $script:displaySnapshot = $result
            $script:displayProfilesBox.Items.Clear()
            foreach ($profile in $result.profiles) { [void]$script:displayProfilesBox.Items.Add([string]$profile.name) }
            $script:displayProfilesBox.SelectedIndex = -1
            for ($i = 0; $i -lt $result.profiles.Count; $i++) {
                if ($result.profiles[$i].name -eq $selected) { $script:displayProfilesBox.SelectedIndex = $i; break }
            }
            if ($script:displayProfilesBox.SelectedIndex -lt 0 -and $result.profiles.Count) { $script:displayProfilesBox.SelectedIndex = 0 }
            Register-DisplayHotkeys
            $script:displayNotice = if ($script:displayLastNotice) { $script:displayLastNotice } else { "$($result.profiles.Count) GodBrain profiles. No layout change requested." }
            $script:displayLastNotice = $null
        } else {
            $script:displayNotice = switch ($request.Operation) {
                "apply" {
                    if ($result.confirmation -ceq "saved_profile") { "Applied '$($result.profile.name)' without a confirmation popup. Live and saved display configuration verified." }
                    else { "Layout $($result.outcome) ($($result.confirmation)). Actual display configuration verified." }
                }
                "recover" { "Previous layout restored and verified." }
                "save" { "Captured '$($result.profile.name)'. No display settings changed." }
                "preview" { "Validated without applying." }
                "current" { "Current Windows layout, read-only." }
                "hotkey" { "Saved hotkey for '$($result.profile.name)'." }
                "delete" { "Deleted only GodBrain profile '$($result.deleted)'." }
            }
            if ($request.Operation -in @("preview", "current")) { $script:displayDetailProfile = $result.profile }
            if ($request.Operation -in @("apply", "recover")) {
                $script:monitorSnapshot = $null
                $script:samsungSnapshot = $null
                $script:monitorPrewarmGeneration++
            }
            $refresh = $request.Operation -in @("save", "hotkey", "delete", "apply", "recover")
        }
    } catch {
        $script:displayNotice = "Display layout error: $($_.Exception.Message)"
        if ($script:displayRequest.Operation -eq "list") { $script:displaySnapshot = $null; Clear-DisplayHotkeys }
        else { $refresh = $true }
    } finally {
        $wasList = $script:displayRequest -and $script:displayRequest.Operation -eq "list"
        $script:displayJob = $null; $script:displayRequest = $null
        Set-DisplayEnabled; Set-MonitorEnabled; Update-DisplayDetails
    }
    if ($refresh) {
        $script:displayLastNotice = $script:displayNotice
        Start-DisplayOperation "list"
    } elseif ($wasList) {
        # Silent background pre-warm: never blocks Layouts/Samsung or fires tray balloons.
        Start-MonitorPrewarm
    }
}
$script:displayProfilesBox.Add_SelectedIndexChanged({
    $script:displayDetailProfile = $null
    $profile = Get-SelectedDisplayProfile
    if ($profile) { $script:displayHotkeyBox.SelectedIndex = [int]$profile.hotkey }
    Set-DisplayEnabled; Update-DisplayDetails
})
Set-DisplayEnabled
Update-DisplayDetails
Show-Page "Status"

function Set-DeskCaptureContent([string]$View) {
    if ($View -in @('Status', 'AirPlay')) {
        $snapshot = Get-DeskSnapshot
        foreach ($entry in $script:statusRows.GetEnumerator()) {
            $text = [string]$snapshot.Rows.($entry.Key)
            if ($entry.Key -in @('Rust', 'Ssh', 'Tail', 'Serve', 'ClipShare', 'Csda', 'AirPlay', 'Watch')) {
                $text = 'Private details omitted'
            }
            $text = $text -replace '[A-Za-z]:\\[^\r\n]*', '[local path omitted]'
            $text = $text -replace 'https?://\S+', '[private URL omitted]'
            $text = $text -replace '\b(?:\d{1,3}\.){3}\d{1,3}\b', '[address omitted]'
            $entry.Value.Text = $text
        }
    }
    $script:modelLive.Text = 'Public UI capture; live diagnostic details omitted'
    if ($script:modelSettingsError) {
        $script:modelSettingsHint.Text = 'Saved model settings are invalid; private diagnostic details omitted.'
    }
    switch ($View) {
        'Ask' {
            $askPath.Clear()
            $askAttachments.Items.Clear()
            $askMode.SelectedIndex = 1
            $prompt.Clear()
            $reply.Clear()
            $reviewFile.Checked = $false
        }
        'Layouts' {
            $script:displaySnapshot = $null
            $script:displayDetailProfile = $null
            $script:displayProfilesBox.Items.Clear()
            $script:displayNameBox.Clear()
            $script:displayHotkeyBox.SelectedIndex = 0
            $script:displayHotkeyStatus = @()
            $script:displayNotice = 'Source-rendered controls. Saved profiles and display details omitted; no layout query or change was performed.'
            Update-DisplayDetails
            foreach ($id in $script:displayButtons.Keys) {
                $script:displayButtons[$id].Enabled = $true
                Paint-Button $script:displayButtons[$id] ($id -in @('apply', 'save', 'hotkey'))
            }
        }
        'Monitor' {
            $script:monitorMessage.Text = 'Source-rendered controls. No monitor query or hardware apply was performed.'
            foreach ($b in @($script:monitorApply.Values) + @($script:monitorCycle)) {
                $b.Enabled = $true
                Paint-Button $b $true
            }
        }
        'SamsungMonitor' {
            $script:samsungMessage.Text = 'Source-rendered controls. No Samsung monitor query or hardware apply was performed.'
            foreach ($b in @($script:samsungApply.Values)) {
                $b.Enabled = $true
                Paint-Button $b $true
            }
        }
        'Voice' {
            $script:voiceStatusLabel.Text = 'Source-rendered controls. Live Speech/Bridge status and token omitted.'
            $script:voiceHotkeyStatus.Text = 'PTT hotkey preview (not registered during read-only capture).'
        }
    }
}

if ($CaptureView) {
    try {
        $path = [IO.Path]::GetFullPath($CapturePng)
        if ([IO.Path]::GetExtension($path) -ne '.png') { throw "CapturePng must name a PNG file." }
        Set-DeskCaptureContent $CaptureView
        $f.ClientSize = [Drawing.Size]::new(660, 740)
        Show-Page $(if ($CaptureView -eq 'AirPlay') { 'Status' } else { $CaptureView })
        $notice = [Windows.Forms.Label]::new()
        $notice.Text = 'Sanitized read-only capture - not a host readiness certificate'
        $notice.Dock = 'Bottom'
        $notice.Height = 30
        $notice.Padding = [Windows.Forms.Padding]::new(10, 6, 0, 0)
        $notice.BackColor = $card
        $notice.ForeColor = $mute
        $f.Controls.Add($notice)
        foreach ($page in $pages.Values) { $page.Height = $f.ClientSize.Height - $notice.Height }
        $notice.BringToFront()
        if (-not ('ShowcaseWindow' -as [type])) {
            Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ShowcaseWindow {
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")]
    public static extern IntPtr GetStyle(IntPtr window, int index);
    [DllImport("user32.dll", EntryPoint="SetWindowLongPtrW")]
    public static extern IntPtr SetStyle(IntPtr window, int index, IntPtr value);
}
'@
        }
        $f.ShowInTaskbar = $false
        $f.StartPosition = 'Manual'
        $f.Location = [Drawing.Point]::new(-32000, -32000)
        [void]$f.Handle
        $style = [ShowcaseWindow]::GetStyle($f.Handle, -20).ToInt64() -bor 0x08000000
        [void][ShowcaseWindow]::SetStyle($f.Handle, -20, [IntPtr]::new($style))
        $f.Show()
        [Windows.Forms.Application]::DoEvents()
        $f.PerformLayout()
        $bitmap = [Drawing.Bitmap]::new($f.Width, $f.Height)
        try {
            $f.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $bitmap.Width, $bitmap.Height))
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
            if ($CaptureView -eq 'AirPlay') {
                $focused = [Drawing.Bitmap]::new(660, 320)
                $graphics = [Drawing.Graphics]::FromImage($focused)
                $titleFont = [Drawing.Font]::new('Segoe UI', 22, [Drawing.FontStyle]::Bold)
                $bodyFont = [Drawing.Font]::new('Segoe UI', 10)
                $brush = [Drawing.SolidBrush]::new($ink)
                try {
                    $graphics.Clear($bg)
                    $graphics.DrawString('AirPlay on Windows', $titleFont, $brush, 24, 24)
                    $graphics.DrawString('Command Center receiver controls / ShairportQt transport', $bodyFont, $brush, 24, 76)
                    $point = $pageStatus.PointToScreen([Drawing.Point]::new(0, [Math]::Max(0, $rowAirPlay.Top - 5)))
                    $source = [Drawing.Rectangle]::new($point.X - $f.Left, $point.Y - $f.Top, $pageStatus.Width, 32)
                    $target = [Drawing.Rectangle]::new(20, 122, $pageStatus.Width, 32)
                    $graphics.DrawImage($bitmap, $target, $source, [Drawing.GraphicsUnit]::Pixel)
                    $graphics.DrawString("Start / Stop / Open use the implemented receiver lifecycle.`nNo sender, track metadata, password or connection details captured.`nFocused source UI capture, not an audio-playback verification.", $bodyFont, $brush, [Drawing.RectangleF]::new(24, 206, 612, 90))
                    $focused.Save($path, [Drawing.Imaging.ImageFormat]::Png)
                } finally {
                    $brush.Dispose(); $bodyFont.Dispose(); $titleFont.Dispose(); $graphics.Dispose(); $focused.Dispose()
                }
            } else {
                $bitmap.Save($path, [Drawing.Imaging.ImageFormat]::Png)
            }
        } finally { $bitmap.Dispose() }
        Write-Output $path
    } finally {
        $timer.Dispose()
        foreach ($worker in @($script:statusWorker, $script:deskActionWorker, $script:askWorker, $script:airPlayWorker, $script:clipShareWorker, $script:monitorWorker, $script:monitorPrewarmWorker, $script:displayWorker, $script:voiceWorker, $script:mediaWorker)) {
            if ($worker) { $worker.Dispose() }
        }
        $f.Dispose()
    }
    return
}

$script:quit = $false
function Show-DeskFromTray {
    $p = [System.Windows.Forms.Cursor]::Position
    $wa = [System.Windows.Forms.Screen]::FromPoint($p).WorkingArea
    $x = $p.X - [int]($f.Width / 2)
    $y = $p.Y - $f.Height - 8
    if ($x + $f.Width -gt $wa.Right) { $x = $wa.Right - $f.Width }
    if ($x -lt $wa.Left) { $x = $wa.Left }
    if ($y -lt $wa.Top) { $y = [Math]::Min($p.Y + 8, $wa.Bottom - $f.Height) }
    $f.Location = New-Object System.Drawing.Point($x, $y)
    $f.ShowInTaskbar = $true
    $f.WindowState = "Normal"
    $f.Show()
    $f.Activate()
    if (-not $CaptureView) { Update-Status }
}
$script:ni = New-Object System.Windows.Forms.NotifyIcon
$script:ni.Icon = $deskIcon
$script:ni.Text = "GodBrain Command Center"
$script:ni.Visible = -not [bool]$script:DeskUiSmoke
$script:ni.Add_MouseUp({
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left -or
        $e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
        Show-DeskFromTray
    }
})
$f.Add_FormClosing({
    if (-not $script:quit) {
        $_.Cancel = $true
        $f.ShowInTaskbar = $false
        $f.Hide()
    }
})

$f.Add_HandleCreated({ Register-DeskWindow })
Register-DeskWindow
$f.Show()
if ($script:deskLaunchLocked) {
    $script:deskLaunchMutex.ReleaseMutex()
    $script:deskLaunchLocked = $false
    $script:deskLaunchMutex.Dispose()
}
try {
    Register-MonitorHotkey
    Register-VoicePttHotkey
    Start-DisplayOperation "list"
    [System.Windows.Forms.Application]::Run($f)
} finally {
    if ($script:deskShowEvent) { $script:deskShowEvent.Dispose() }
    try { $script:monitorHotkey.Dispose() }
    catch { Write-Error "Monitor hotkey cleanup failed: $($_.Exception.Message)" -ErrorAction Continue }
    Clear-VoicePttHotkey
    if ($script:voiceWorker) { $script:voiceWorker.Stop(); $script:voiceWorker.Dispose() }
    if ($script:mediaWorker) { $script:mediaWorker.Stop(); $script:mediaWorker.Dispose() }
    $timer.Stop()
    $timer.Dispose()
    $script:statusWorker.Stop()
    $script:statusWorker.Dispose()
    $script:deskActionWorker.Stop()
    $script:deskActionWorker.Dispose()
    $script:askWorker.Stop()
    $script:askWorker.Dispose()
    $script:airPlayWorker.Stop()
    $script:airPlayWorker.Dispose()
    $script:clipShareWorker.Stop()
    $script:clipShareWorker.Dispose()
    $script:monitorWorker.Stop()
    $script:monitorPrewarmWorker.Stop()
    try { Stop-DeskMonitorSession }
    catch { Write-Error "Monitor helper cleanup failed: $($_.Exception.Message)" -ErrorAction Continue }
    $script:monitorWorker.Dispose()
    $script:monitorPrewarmWorker.Dispose()
    Clear-DisplayHotkeys
    $script:displayWorker.Stop()
    $script:displayWorker.Dispose()
    if ($script:ni) {
        $script:ni.Visible = $false
        $script:ni.Dispose()
    }
}
