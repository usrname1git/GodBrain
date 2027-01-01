# Deterministic native ANSI Shadow + Scene .NFO renderer (zero dependencies, 0 GPU).
# Usage:
#   .\scripts\New-AnsiBanner.ps1 "1337"
#   .\scripts\New-AnsiBanner.ps1 "1337" -10
#   .\scripts\New-AnsiBanner.ps1 "1337" -Spam
#   .\scripts\New-AnsiBanner.ps1 "RTFM" -Prefix "#  " -Theme Plain
#   .\scripts\New-AnsiBanner.ps1 "M1ABRAMS" -Nfo -AutoSpec -Subtitle ". A U T O M 8 E D . I T   D i V i S i O N ."

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Text = "RTFM",

    [Parameter(Position = 1)]
    [Alias("Count", "N")]
    [int]$Repeat = 1,

    [switch]$Spam,

    [ValidateRange(0, 10)]
    [int]$Gap = 0,

    [ValidateSet("OldGlory", "OldGloryVert", "Cyber", "Matrix", "Fire", "Ice", "Plain")]
    [string]$Theme = "OldGlory",

    [string]$Prefix = "",

    [switch]$Nfo,

    [string]$Subtitle = ". A U T O M 8 E D . I T   D i V i S i O N .",

    [System.Collections.IDictionary]$Meta,

    [System.Collections.IDictionary]$Sections,

    [switch]$AutoSpec,

    [switch]$RealOS,

    [string]$Footer = "",

    [string]$OutFile = ""
)

$ErrorActionPreference = "Stop"

# Authentic 5-row foreground bitmaps ('#' = solid '█', '.' = empty).
# Row 6 + right-edge box-drawing shadows (╗ ╔ ═ ╚ ╝ ║) are synthesized deterministically
# from the exact ANSI Shadow (L, U, UL) neighbor rule, guaranteeing 100% uniform column width.
$Glyphs = @{
    'A' = @('.#####.', '##...##', '#######', '##...##', '##...##')
    'B' = @('######.', '##...##', '######.', '##...##', '######.')
    'C' = @('.######', '##.....', '##.....', '##.....', '.######')
    'D' = @('######.', '##...##', '##...##', '##...##', '######.')
    'E' = @('#######', '##.....', '#####..', '##.....', '#######')
    'F' = @('#######', '##.....', '#####..', '##.....', '##.....')
    'G' = @('.######', '##.....', '##..###', '##...##', '.######')
    'H' = @('##...##', '##...##', '#######', '##...##', '##...##')
    'I' = @('##', '##', '##', '##', '##')
    'J' = @('.....##', '.....##', '.....##', '##...##', '.#####.')
    'K' = @('##...##', '##..##.', '#####..', '##..##.', '##...##')
    'L' = @('##.....', '##.....', '##.....', '##.....', '#######')
    'M' = @('###....###', '####..####', '##.####.##', '##..##..##', '##......##')
    'N' = @('###...##', '####..##', '##.##.##', '##..####', '##...###')
    'O' = @('.#####.', '##...##', '##...##', '##...##', '.#####.')
    'P' = @('######.', '##...##', '######.', '##.....', '##.....')
    'Q' = @('.#####.', '##...##', '##...##', '##..###', '.####.#')
    'R' = @('######.', '##...##', '######.', '##...##', '##...##')
    'S' = @('.######', '##.....', '.#####.', '.....##', '######.')
    'T' = @('########', '...##...', '...##...', '...##...', '...##...')
    'U' = @('##...##', '##...##', '##...##', '##...##', '.#####.')
    'V' = @('##...##', '##...##', '##...##', '.##.##.', '..###..')
    'W' = @('##.....##', '##.....##', '##..#..##', '##.###.##', '.###.###.')
    'X' = @('##...##', '.##.##.', '..###..', '.##.##.', '##...##')
    'Y' = @('##...##', '.##.##.', '..###..', '...##..', '...##..')
    'Z' = @('#######', '....##.', '...##..', '..##...', '#######')
    '0' = @('.#####.', '##..###', '##.#.##', '###..##', '.#####.')
    '1' = @('..###', '.####', '...##', '...##', '...##')
    '2' = @('######.', '.....##', '.#####.', '##.....', '#######')
    '3' = @('######.', '.....##', '..####.', '.....##', '######.')
    '4' = @('##...##', '##...##', '#######', '.....##', '.....##')
    '5' = @('#######', '##.....', '######.', '.....##', '######.')
    '6' = @('.#####.', '##.....', '######.', '##...##', '.#####.')
    '7' = @('#######', '....##.', '...##..', '..##...', '..##...')
    '8' = @('.#####.', '##...##', '.#####.', '##...##', '.#####.')
    '9' = @('.#####.', '##...##', '.######', '.....##', '.#####.')
    '-' = @('.....', '.....', '#####', '.....', '.....')
    '_' = @('......', '......', '......', '......', '######')
    '.' = @('..', '..', '..', '..', '##')
    ':' = @('..', '##', '..', '##', '..')
    '!' = @('##', '##', '##', '..', '##')
    '?' = @('#####.', '....##', '..###.', '......', '..##..')
    '/' = @('....##', '...##.', '..##..', '.##...', '##....')
    '+' = @('......', '..##..', '######', '..##..', '......')
    '#' = @('.##.##.', '#######', '.##.##.', '#######', '.##.##.')
    ' ' = @('...', '...', '...', '...', '...')
}

function Render-AnsiShadowLines {
    param([string]$InputText)

    $upper = $InputText.ToUpperInvariant()
    $rows = @('', '', '', '', '')

    foreach ($ch in $upper.ToCharArray()) {
        $key = [string]$ch
        if (-not $Glyphs.ContainsKey($key)) { $key = ' ' }
        $g = $Glyphs[$key]
        $gap = if ($rows[0].Length -gt 0) { '.' } else { '' }
        for ($r = 0; $r -lt 5; $r++) {
            $rows[$r] += $gap + $g[$r]
        }
    }

    # Add 1-column right padding and 1-row bottom padding for the drop shadow
    $w = $rows[0].Length + 1
    $grid = [System.Collections.Generic.List[string]]::new()
    for ($r = 0; $r -lt 5; $r++) { $grid.Add($rows[$r] + '.') }
    $grid.Add('.' * $w)

    $isSolid = {
        param([int]$r, [int]$c)
        if ($r -lt 0 -or $c -lt 0 -or $r -ge 6 -or $c -ge $w) { return $false }
        return $grid[$r][$c] -eq '#'
    }

    # Exact ANSI Shadow (L, U, UL) lookup table verified against RTFM.md
    $shadowMap = @{
        '001' = [char]0x255D # ╝
        '010' = [char]0x255A # ╚
        '011' = [char]0x2550 # ═
        '100' = [char]0x2557 # ╗
        '101' = [char]0x2551 # ║
        '110' = [char]0x2554 # ╔
        '111' = [char]0x2554 # ╔
    }

    $out = [System.Collections.Generic.List[string]]::new()
    for ($r = 0; $r -lt 6; $r++) {
        $sb = [System.Text.StringBuilder]::new($w)
        for ($c = 0; $c -lt $w; $c++) {
            if (& $isSolid $r $c) {
                [void]$sb.Append([char]0x2588) # █
            } else {
                $l  = if (& $isSolid $r ($c - 1)) { '1' } else { '0' }
                $u  = if (& $isSolid ($r - 1) $c) { '1' } else { '0' }
                $ul = if (& $isSolid ($r - 1) ($c - 1)) { '1' } else { '0' }
                $k = "$l$u$ul"
                if ($k -eq '000') {
                    [void]$sb.Append(' ')
                } else {
                    [void]$sb.Append($shadowMap[$k])
                }
            }
        }
        $out.Add($sb.ToString())
    }
    return $out.ToArray()
}

function Get-ThemePalette {
    param([string]$ThemeName)
    switch ($ThemeName) {
        'OldGlory'     { return @('200;16;46', '200;16;46', '242;244;247', '242;244;247', '87;148;208', '87;148;208') }
        'OldGloryVert' { return @('200;16;46', '242;244;247', '87;148;208') }
        'Cyber'        { return @('66;216;255', '66;216;255', '87;148;208', '87;148;208', '168;112;255', '168;112;255') }
        'Matrix'       { return @('140;255;160', '94;227;161', '56;196;120', '34;160;92', '22;128;70', '16;96;52') }
        'Fire'         { return @('255;224;102', '255;180;64', '255;120;48', '232;68;46', '200;16;46', '150;12;36') }
        'Ice'          { return @('232;248;255', '176;232;255', '110;204;255', '66;172;240', '44;132;210', '32;96;176') }
        default        { return @() }
    }
}

function Format-ColoredLines {
    param([string[]]$Lines, [string]$ThemeName)
    if ($ThemeName -eq 'Plain') { return $Lines }
    $esc = [char]27
    $reset = "$esc[0m"
    $palette = Get-ThemePalette $ThemeName
    if ($ThemeName -eq 'OldGloryVert') {
        $colored = [System.Collections.Generic.List[string]]::new()
        foreach ($line in $Lines) {
            $len = $line.Length
            $c1 = [int][math]::Floor($len / 3.0)
            $c2 = [int][math]::Floor((2 * $len) / 3.0)
            $p1 = $line.Substring(0, $c1)
            $p2 = $line.Substring($c1, $c2 - $c1)
            $p3 = $line.Substring($c2)
            $colored.Add("$esc[38;2;$($palette[0])m$p1$esc[38;2;$($palette[1])m$p2$esc[38;2;$($palette[2])m$p3$reset")
        }
        return $colored.ToArray()
    }
    $colored = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $rgb = $palette[[int][math]::Min($palette.Count - 1, [math]::Floor(($i * $palette.Count) / [math]::Max(1, $Lines.Count)))]
        $colored.Add("$esc[38;2;${rgb}m$($Lines[$i])$reset")
    }
    return $colored.ToArray()
}

function Get-AutoSpecMeta {
    $m = [ordered]@{}
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $tiSid = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $isTi = @($id.Groups | ForEach-Object { $_.Value }) -contains $tiSid
    $isAdmin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $priv = if ($isTi) { 'TrustedInstaller' } elseif ($isAdmin) { 'Administrator' } else { 'Standard user' }

    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $memoryModules = @(Get-CimInstance Win32_PhysicalMemory)
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $board = Get-CimInstance Win32_BaseBoard | Select-Object -First 1
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue | Select-Object -First 1
    $video = Get-CimInstance Win32_VideoController | Where-Object CurrentHorizontalResolution | Select-Object -First 1

    $buildText = "$($os.Version) | $($os.BuildNumber)"
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' `
            -Name CurrentBuildNumber, UBR, DisplayVersion -ErrorAction SilentlyContinue
        if ($cv -and $cv.CurrentBuildNumber) {
            $buildText = if ($null -ne $cv.UBR) { "$($cv.CurrentBuildNumber).$($cv.UBR)" } else { "$($cv.CurrentBuildNumber)" }
            if ($cv.DisplayVersion) { $buildText += " ($($cv.DisplayVersion))" }
        }
    } catch {}

    $boardText = "$($board.Manufacturer) $($board.Product)".Trim()
    if ($bios -and $bios.SMBIOSBIOSVersion -and $bios.SMBIOSBIOSVersion.Trim()) {
        $boardText += " (BIOS $($bios.SMBIOSBIOSVersion.Trim()))"
    }

    $memoryGiB = [math]::Round(($cs.TotalPhysicalMemory / 1GB), 1)
    $memoryKitSpeed = @($memoryModules.PartNumber | ForEach-Object {
        if ($_ -match '(?<!\d)(\d{4,5})\s+Series') { $Matches[1] }
    } | Sort-Object -Unique) -join '/'
    $memoryDetail = "$memoryGiB GiB"
    if ($memoryKitSpeed) { $memoryDetail += " | Patriot Viper Xtreme DDR5-$memoryKitSpeed" }

    $driveLabel = $null
    $driveText = $null
    try {
        $sysDrive = if ($env:SystemDrive) { $env:SystemDrive } else { 'C:' }
        $sysLetter = $sysDrive.TrimEnd(':')
        $diskModel = $null; $diskSize = $null; $diskBus = $null
        try {
            $disk = Get-Partition -DriveLetter $sysLetter -ErrorAction Stop | Get-Disk -ErrorAction Stop | Select-Object -First 1
            if ($disk) { $diskModel = $disk.FriendlyName; $diskSize = $disk.Size; $diskBus = [string]$disk.BusType }
        } catch {}
        if (-not $diskModel) {
            $ld = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$sysDrive'" -ErrorAction SilentlyContinue
            $part = if ($ld) { Get-CimAssociatedInstance -InputObject $ld -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue | Select-Object -First 1 }
            $cd = if ($part) { Get-CimAssociatedInstance -InputObject $part -ResultClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Select-Object -First 1 }
            if ($cd) {
                $diskModel = $cd.Model; $diskSize = $cd.Size
                if ($cd.PNPDeviceID -match 'NVME') { $diskBus = 'NVMe' }
            }
        }
        if ($diskModel) {
            $driveLabel = if ($diskBus -and $diskBus -ne 'Unknown') { $diskBus.ToUpperInvariant() } else { 'Drive' }
            $driveText = $diskModel.Trim()
            if ($diskSize -and $diskSize -gt 0) {
                $sizeText = if ($diskSize -ge 1e12) { '{0:0.#} TB' -f ($diskSize / 1e12) } else { '{0:0} GB' -f ($diskSize / 1e9) }
                $driveText += " ($sizeText)"
            }
        }
    } catch {}

    $gpuName = $video.Name
    $gpuDetail = $null
    $gpuDriver = $video.DriverVersion
    $nvsmi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if ($nvsmi) {
        $csv = & $nvsmi.Source '--query-gpu=name,memory.total,driver_version,temperature.gpu' '--format=csv,noheader,nounits' 2>$null | Select-Object -First 1
        if ($csv) {
            $f = @($csv -split ',' | ForEach-Object { $_.Trim() })
            if ($f.Count -ge 4) {
                $gpuName = $f[0]
                $gpuMemory = [math]::Round(([double]$f[1] / 1024), 1)
                $gpuDriver = $f[2]
                $gpuDetail = "$gpuMemory GiB VRAM | $($f[3]) C"
            }
        }
    }

    $display = $null
    try {
        if (-not ('SystemFlexDisplayMode' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class SystemFlexDisplayMode {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public ushort dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public uint dmFields;
        public int dmPositionX, dmPositionY;
        public uint dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public ushort dmLogPixels;
        public uint dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public uint dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool EnumDisplaySettings(string deviceName, int modeNumber, ref DEVMODE mode);
}
'@
        }
        Add-Type -AssemblyName System.Windows.Forms
        $screens = @([System.Windows.Forms.Screen]::AllScreens)
        $primary = $screens | Where-Object Primary | Select-Object -First 1
        if ($primary) {
            $dm = New-Object SystemFlexDisplayMode+DEVMODE
            $dm.dmSize = [Runtime.InteropServices.Marshal]::SizeOf($dm)
            if ([SystemFlexDisplayMode]::EnumDisplaySettings($primary.DeviceName, -1, [ref]$dm)) {
                $display = 'Primary {0}x{1} @ {2} Hz | {3} active' -f $dm.dmPelsWidth, $dm.dmPelsHeight, $dm.dmDisplayFrequency, $screens.Count
            } else {
                $display = 'Primary {0}x{1} | {2} active' -f $primary.Bounds.Width, $primary.Bounds.Height, $screens.Count
            }
        }
    } catch {}

    $uptime = (Get-Date) - $os.LastBootUpTime
    $uptimeText = '{0}d {1}h {2}m' -f ([math]::Floor($uptime.TotalDays)), $uptime.Hours, $uptime.Minutes

    $m['OS'] = if ($RealOS) { $os.Caption } else { 'WINNEROS 11 - UNDEFEATED SINCE JULY 27, 1993' }
    $m['Build'] = $buildText
    $m['Installed'] = $os.InstallDate.ToString('yyyy-MM-dd')
    $m['Host'] = $env:COMPUTERNAME
    $m['Privilege'] = $priv
    $m['Board'] = $boardText
    $m['CPU'] = "$($cpu.Name.Trim()) | $($cpu.NumberOfCores)C / $($cpu.NumberOfLogicalProcessors)T"
    $m['Memory'] = $memoryDetail
    if ($driveText) { $m[$driveLabel] = $driveText }
    $m['GPU'] = $gpuName
    if ($gpuDetail) { $m['Graphics'] = $gpuDetail }
    $m['Driver'] = $gpuDriver
    if ($display) { $m['Display'] = $display }
    $m['PowerShell'] = "$($PSVersionTable.PSVersion)"
    $m['Uptime'] = $uptimeText
    return $m
}

function Wrap-TextLines {
    param([string]$InputText, [int]$MaxWidth)
    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($para in ($InputText -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($para)) {
            $result.Add('')
            continue
        }
        $words = $para.Trim() -split '\s+'
        $cur = ''
        foreach ($w in $words) {
            if ($cur.Length -eq 0) {
                $cur = $w
            } elseif ($cur.Length + 1 + $w.Length -le $MaxWidth) {
                $cur += ' ' + $w
            } else {
                $result.Add($cur)
                $cur = $w
            }
        }
        if ($cur.Length -gt 0) { $result.Add($cur) }
    }
    return $result.ToArray()
}

function New-NfoDivider {
    param([string]$Title, [int]$InnerWidth)
    $label = " $([char]0x25A0)  $Title  $([char]0x25A0) "
    $rem = [math]::Max(4, $InnerWidth - 16 - $label.Length)
    $left = [int][math]::Floor($rem / 2.0)
    $right = $rem - $left
    $dash = [string][char]0x2500
    $bar = "--$($dash * $left)$label$($dash * $right)--"
    return "$([char]0x2588) $([char]0x2591) $([char]0x2588) $bar $([char]0x2588) $([char]0x2591) $([char]0x2588)"
}

$textLines = @($Text -split "`r?`n" | Where-Object { $_.Length -gt 0 })
if ($textLines.Count -eq 0) { $textLines = @('RTFM') }

if (-not $Nfo) {
    $blockPlain = [System.Collections.Generic.List[string]]::new()
    $blockRendered = [System.Collections.Generic.List[string]]::new()
    foreach ($tl in $textLines) {
        $bLines = Render-AnsiShadowLines -InputText $tl
        $prefixed = @($bLines | ForEach-Object { "$Prefix$_" })
        foreach ($pl in $prefixed) { $blockPlain.Add($pl) }
        foreach ($rl in (Format-ColoredLines -Lines $prefixed -ThemeName $Theme)) { $blockRendered.Add($rl) }
    }

    $repeatCount = if ($Repeat -eq 0) { 1 } else { [math]::Abs($Repeat) }
    if ($Spam -and -not $PSBoundParameters.ContainsKey('Repeat')) {
        $winHeight = 0
        try { $winHeight = [int]$Host.UI.RawUI.WindowSize.Height } catch {}
        $stride = [math]::Max(1, $blockRendered.Count + $Gap)
        $repeatCount = if ($winHeight -gt 0) { [math]::Max(10, [int][math]::Floor($winHeight / $stride)) } else { 10 }
    }
    $repeatCount = [math]::Min([math]::Max(1, $repeatCount), 500)

    $allPlain = [System.Collections.Generic.List[string]]::new()
    $allRendered = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $repeatCount; $i++) {
        if ($i -gt 0 -and $Gap -gt 0) {
            for ($g = 0; $g -lt $Gap; $g++) {
                $allPlain.Add('')
                $allRendered.Add('')
            }
        }
        foreach ($pl in $blockPlain) { $allPlain.Add($pl) }
        foreach ($rl in $blockRendered) { $allRendered.Add($rl) }
    }

    if ($OutFile) {
        [IO.File]::WriteAllLines($OutFile, $allPlain.ToArray(), [Text.UTF8Encoding]::new($false))
    }
    return ($allRendered.ToArray() -join "`n")
}

$bannerLines = Render-AnsiShadowLines -InputText $textLines[0]

# Scene .NFO layout (90 columns wide — fits full flex spec rows cleanly without truncation)
$W = 90
$blk = [string][char]0x2588  # █
$top = [string][char]0x2580  # ▀
$bot = [string][char]0x2584  # ▄
$s3  = [string][char]0x2593  # ▓
$s2  = [string][char]0x2592  # ▒
$s1  = [string][char]0x2591  # ░

$nfoLines = [System.Collections.Generic.List[string]]::new()
$nfoLines.Add('')
foreach ($b in $bannerLines) {
    $pad = [math]::Max(0, [int][math]::Floor(($W - $b.Length) / 2.0))
    $nfoLines.Add((' ' * $pad) + $b)
}
$nfoLines.Add("$bot$($top * ($W - 2))$bot")
$subPad = [math]::Max(0, [int][math]::Floor(($W - 12 - $Subtitle.Length) / 2.0))
$subRight = [math]::Max(0, ($W - 12) - $subPad - $Subtitle.Length)
$nfoLines.Add("$blk $s3 $blk $(' ' * $subPad)$Subtitle$(' ' * $subRight) $blk $s3 $blk")
$nfoLines.Add("$($bot * 4)$blk $($bot * ($W - 12)) $blk$($bot * 4)")

$metaMap = [ordered]@{}
if ($AutoSpec) {
    $auto = Get-AutoSpecMeta
    foreach ($k in $auto.Keys) { $metaMap[$k] = $auto[$k] }
}
if ($Meta) {
    foreach ($k in $Meta.Keys) { $metaMap[$k] = $Meta[$k] }
}
if ($metaMap.Count -gt 0) {
    $nfoLines.Add("$blk $s3 $blk")
    $shades = @($s3, $s3, $s3, $s3, $s3, $s2, $s2, $s2, $s2, $s2, $s1, $s1, $s1, $s1, $s1)
    $idx = 0
    foreach ($k in $metaMap.Keys) {
        $sh = $shades[[math]::Min($idx, $shades.Count - 1)]
        $dots = '.' * [math]::Max(2, 13 - $k.Length)
        $val = [string]$metaMap[$k]
        if ($val.Length -gt 66) { $val = $val.Substring(0, 63) + '...' }
        $nfoLines.Add("$blk $sh $blk   $k $dots : $val")
        $idx++
    }
    $nfoLines.Add("$blk $s1 $blk")
}

if ($Sections -and $Sections.Count -gt 0) {
    foreach ($secTitle in $Sections.Keys) {
        $nfoLines.Add("$bot$($top * ($W - 2))$bot")
        $nfoLines.Add((New-NfoDivider -Title $secTitle -InnerWidth $W))
        $nfoLines.Add("$($bot * 4)$blk $($bot * ($W - 12)) $blk$($bot * 4)")
        $nfoLines.Add("$s1$(' ' * ($W - 2))$s1")
        $wrapped = Wrap-TextLines -InputText ([string]$Sections[$secTitle]) -MaxWidth ($W - 8)
        foreach ($wl in $wrapped) {
            $nfoLines.Add("    $wl")
        }
        $nfoLines.Add("$s1$(' ' * ($W - 2))$s1")
    }
}

$footLabel = if ($Footer) { $Footer } else { "Last .NFO update : $(Get-Date -Format 'yyyy-MM-dd')" }
$nfoLines.Add("$bot$($top * ($W - 2))$bot")
$nfoLines.Add((New-NfoDivider -Title $footLabel -InnerWidth $W))
$nfoLines.Add("$top$bot$bot $bot $($bot * ($W - 12)) $bot $bot$bot$top")

$plainOut = $nfoLines.ToArray()
if ($OutFile) {
    [IO.File]::WriteAllLines($OutFile, $plainOut, [Text.UTF8Encoding]::new($false))
}

if ($Theme -eq 'Plain') {
    return ($plainOut -join "`n")
}

# Color the hero banner rows with the selected theme, frame in steel-blue/silver
$esc = [char]27
$reset = "$esc[0m"
$coloredBanner = Format-ColoredLines -Lines $bannerLines -ThemeName $Theme
$styled = [System.Collections.Generic.List[string]]::new()
$styled.Add('')
for ($i = 0; $i -lt $bannerLines.Count; $i++) {
    $pad = [math]::Max(0, [int][math]::Floor(($W - $bannerLines[$i].Length) / 2.0))
    $styled.Add((' ' * $pad) + $coloredBanner[$i])
}
$frameRgb = if ($Theme -eq 'OldGlory' -or $Theme -eq 'OldGloryVert') { '87;148;208' }
            elseif ($Theme -eq 'Matrix') { '56;196;120' }
            elseif ($Theme -eq 'Fire') { '255;140;56' }
            else { '66;216;255' }
$bodyRgb = '232;241;247'
for ($i = 1 + $bannerLines.Count; $i -lt $plainOut.Count; $i++) {
    $line = $plainOut[$i]
    if ($line -match "^($blk [$s3$s2$s1] $blk)(\s+.+?: )(.+)$") {
        $styled.Add("$esc[38;2;${frameRgb}m$($Matches[1])$($Matches[2])$esc[38;2;${bodyRgb}m$($Matches[3])$reset")
    } elseif ($line -match "^[$blk$top$bot$s3$s2$s1]") {
        $styled.Add("$esc[38;2;${frameRgb}m$line$reset")
    } else {
        $styled.Add("$esc[38;2;${bodyRgb}m$line$reset")
    }
}
return ($styled -join "`n")
