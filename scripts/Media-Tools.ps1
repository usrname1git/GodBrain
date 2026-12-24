$script:GodBrainMediaRoot = Split-Path $PSScriptRoot -Parent

function Get-GodBrainMediaExecutable([string]$Name) {
    $installed = if ($Name -in @('ffmpeg', 'ffprobe')) { "C:\Tools\ffmpeg\$Name.exe" }
        elseif ($Name -eq 'yt-dlp') { 'C:\Tools\yt-dlp\yt-dlp.exe' }
        else { '' }
    if ($installed -and (Test-Path -LiteralPath $installed -PathType Leaf)) { return $installed }
    $command = Get-Command "$Name.exe" -CommandType Application -ErrorAction Stop
    return $command.Source
}

function ConvertTo-MediaSeconds {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)
    $raw = ($Text ?? '').Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { throw 'Timestamp cannot be empty.' }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $val = 0.0
    if ([double]::TryParse($raw, [Globalization.NumberStyles]::Float, $culture, [ref]$val)) {
        if ($val -lt 0 -or [double]::IsNaN($val) -or [double]::IsInfinity($val)) { throw "Invalid seconds value: $Text" }
        return $val
    }
    if ($raw -match '^(?:(?<h>\d+):)?(?<m>\d+):(?<s>\d+(?:\.\d+)?)$') {
        $h = if ($Matches['h']) { [double]$Matches['h'] } else { 0.0 }
        $m = [double]$Matches['m']
        $s = [double]$Matches['s']
        if ($m -ge 60 -or $s -ge 60) { throw "Invalid clock timestamp (minutes/seconds must be < 60): $Text" }
        return ($h * 3600.0) + ($m * 60.0) + $s
    }
    if ($raw -match '^(?:(?<h>\d+(?:\.\d+)?)h)?\s*(?:(?<m>\d+(?:\.\d+)?)m)?\s*(?:(?<s>\d+(?:\.\d+)?)s)?$' -and
        ($Matches['h'] -or $Matches['m'] -or $Matches['s'])) {
        $h = if ($Matches['h']) { [double]::Parse($Matches['h'], $culture) } else { 0.0 }
        $m = if ($Matches['m']) { [double]::Parse($Matches['m'], $culture) } else { 0.0 }
        $s = if ($Matches['s']) { [double]::Parse($Matches['s'], $culture) } else { 0.0 }
        return ($h * 3600.0) + ($m * 60.0) + $s
    }
    throw "Unrecognized timestamp '$Text'. Use seconds (90), clock (1:30 or 00:03:00), or units (3m, 15s, 1m30s)."
}

function Get-MediaDurationSeconds {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InputFile)
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InputFile)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Media file not found: $path" }
    $ffprobe = Get-GodBrainMediaExecutable 'ffprobe'
    $raw = (& $ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -- $path | Select-Object -First 1)
    if ($LASTEXITCODE -or [string]::IsNullOrWhiteSpace($raw)) { throw "ffprobe could not read duration for: $path" }
    $dur = 0.0
    if (-not [double]::TryParse($raw.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$dur) -or $dur -le 0) {
        throw "Invalid media duration '$raw' for: $path"
    }
    return $dur
}

function Save-WebVideo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Url,
        [string]$Directory = (Join-Path $HOME 'Downloads\Media'),
        [ValidateSet('mkv', 'mp4', 'mp3', 'wav')][string]$Format = 'mkv'
    )
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('https', 'http') -or $uri.UserInfo) {
        throw 'Supply one quoted HTTP(S) video URL without credentials.'
    }
    $tool = Get-GodBrainMediaExecutable 'yt-dlp'
    $ffmpeg = Get-GodBrainMediaExecutable 'ffmpeg'
    $node = Get-GodBrainMediaExecutable 'node'
    $Directory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Directory)
    [void][IO.Directory]::CreateDirectory($Directory)
    $arguments = @('--ignore-config', '--no-playlist', '--no-overwrites', '--windows-filenames',
        '--ffmpeg-location', (Split-Path $ffmpeg -Parent), '--js-runtimes', "node:$node",
        '--paths', $Directory, '--output', '%(title).150B [%(id)s].%(ext)s',
        '--print', 'after_move:filepath')
    if ($Format -in @('mp3', 'wav')) {
        $arguments += @('--format', 'ba/b', '--extract-audio', '--audio-format', $Format)
        if ($Format -eq 'mp3') {
            $arguments += @('--audio-quality', '320K')
        }
    } else {
        $arguments += @('--format', 'bv*+ba/b', '--merge-output-format', $Format)
    }
    $arguments += @('--', $Url)
    $lines = @(& $tool @arguments)
    if ($LASTEXITCODE) { throw "yt-dlp failed with exit code $LASTEXITCODE; no browser cookies were requested." }
    $saved = ($lines | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Last 1)
    if ($saved) { return $saved }
    return ($lines -join "`n")
}

function Edit-MediaTrim {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$InputFile,
        [ValidateSet('Extract', 'TrimEdges')][string]$Mode = 'Extract',
        [string]$Start = '',
        [string]$End = '',
        [string]$OutputFile = '',
        [switch]$Reencode
    )
    $src = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InputFile)
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "Media file not found: $src" }
    $duration = Get-MediaDurationSeconds $src
    $culture = [Globalization.CultureInfo]::InvariantCulture

    $startSec = 0.0
    $endSec = $duration
    if ($Mode -eq 'Extract') {
        if (-not [string]::IsNullOrWhiteSpace($Start)) { $startSec = ConvertTo-MediaSeconds $Start }
        if (-not [string]::IsNullOrWhiteSpace($End)) { $endSec = ConvertTo-MediaSeconds $End }
        if ($endSec -gt $duration) { $endSec = $duration }
    } else {
        $dropStart = if (-not [string]::IsNullOrWhiteSpace($Start)) { ConvertTo-MediaSeconds $Start } else { 0.0 }
        $dropEnd = if (-not [string]::IsNullOrWhiteSpace($End)) { ConvertTo-MediaSeconds $End } else { 0.0 }
        $startSec = $dropStart
        $endSec = $duration - $dropEnd
    }
    if ($startSec -lt 0 -or $endSec -le $startSec) {
        throw ("Invalid trim range: start={0:F2}s, end={1:F2}s (source duration={2:F2}s)." -f $startSec, $endSec, $duration)
    }

    if ([string]::IsNullOrWhiteSpace($OutputFile)) {
        $dir = Split-Path $src -Parent
        $stem = [IO.Path]::GetFileNameWithoutExtension($src)
        $ext = [IO.Path]::GetExtension($src)
        if ($Reencode -and $ext -ieq '.webm') { $ext = '.mp4' }
        $tag = if ($Mode -eq 'Extract') { 'clip' } else { 'trimmed' }
        $cand = Join-Path $dir ("$stem.$tag$ext")
        $n = 2
        while (Test-Path -LiteralPath $cand) {
            $cand = Join-Path $dir ("$stem.$tag-$n$ext")
            $n++
        }
        $dst = $cand
    } else {
        $dst = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)
        if ($dst -ieq $src) { throw 'Refusing to overwrite the original input file.' }
        if (Test-Path -LiteralPath $dst) { throw "Output file already exists: $dst" }
    }

    $ffmpeg = Get-GodBrainMediaExecutable 'ffmpeg'
    $span = $endSec - $startSec
    $ffArgs = @('-hide_banner', '-nostdin', '-v', 'error', '-n',
        '-ss', $startSec.ToString('0.###', $culture),
        '-i', $src,
        '-t', $span.ToString('0.###', $culture))
    if ($Reencode) {
        $extLow = [IO.Path]::GetExtension($dst).ToLowerInvariant()
        if ($extLow -in @('.wav', '.mp3', '.flac', '.m4a', '.ogg', '.opus', '.aac')) {
            $ffArgs += @('-vn')
        } elseif ($extLow -eq '.webm') {
            $ffArgs += @('-c:v', 'libvpx-vp9', '-crf', '30', '-b:v', '0', '-c:a', 'libopus', '-b:a', '128k')
        } else {
            $ffArgs += @('-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18', '-c:a', 'aac', '-b:a', '192k')
        }
    } else {
        $ffArgs += @('-c', 'copy', '-avoid_negative_ts', 'make_zero')
    }
    $ffArgs += @($dst)

    & $ffmpeg @ffArgs
    if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $dst -PathType Leaf)) {
        throw "ffmpeg trim failed (exit $LASTEXITCODE)."
    }
    $outDur = Get-MediaDurationSeconds $dst
    return [pscustomobject]@{
        status         = 'created'
        mode           = $Mode
        input          = $src
        output         = $dst
        start_seconds  = [math]::Round($startSec, 3)
        end_seconds    = [math]::Round($endSec, 3)
        source_seconds = [math]::Round($duration, 3)
        output_seconds = [math]::Round($outDur, 3)
        reencoded      = [bool]$Reencode
        source_sha256  = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
        output_sha256  = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Remove-MediaSilence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$InputFile,
        [string]$OutputFile,
        [ValidateRange(-90, -10)][double]$NoiseDb = -40,
        [ValidateRange(0.05, 30)][double]$MinimumGap = 0.5,
        [ValidateRange(0, 1)][double]$Padding = 0.1,
        [switch]$Plan
    )
    $tool = Join-Path $script:GodBrainMediaRoot 'build\media_cut\media-cut.exe'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw 'Run scripts\Build-MediaCut.ps1 first.' }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $arguments = @('--input', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InputFile),
        '--ffmpeg', (Get-GodBrainMediaExecutable 'ffmpeg'), '--ffprobe', (Get-GodBrainMediaExecutable 'ffprobe'),
        '--noise-db', $NoiseDb.ToString($culture), '--min-gap', $MinimumGap.ToString($culture),
        '--padding', $Padding.ToString($culture))
    if ($OutputFile) { $arguments += @('--output', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)) }
    if ($Plan) { $arguments += '--plan' }
    $text = & $tool @arguments
    if ($LASTEXITCODE) { throw "Media cutter failed with exit code $LASTEXITCODE; see its explicit error above." }
    if (-not $text) { throw 'Media cutter returned no receipt.' }
    return ($text | ConvertFrom-Json -ErrorAction Stop)
}

Set-Alias -Name ytdl -Value Save-WebVideo
Set-Alias -Name ffcut -Value Remove-MediaSilence
Set-Alias -Name fftrim -Value Edit-MediaTrim
