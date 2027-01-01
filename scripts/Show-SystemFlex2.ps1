# Complete bare-metal flex: Windows RAM breakdown (excl. explorer) + Scene .NFO hardware card.
# Run inside a TrustedInstaller shell (`ti` -> `flex2` / `flexxx`) for Privilege: TrustedInstaller,
# or pass -Ti to spawn a TrustedInstaller shell running it directly.
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Title = "M1ABRAMS",

    [string]$Notes = "POWERED BY GEMINI NEON / CUSTOM BIOS 1801 / 128K UNCENSORED LOCAL QWEN",

    [ValidateSet("OldGlory", "OldGloryVert", "Cyber", "Matrix", "Fire", "Ice", "Plain")]
    [string]$Theme = "OldGlory",

    [string]$Subtitle = ". A U T O M 8 E D . I T   D i V i S i O N .",

    [ValidateRange(1, 50)]
    [int]$Top = 5,

    [switch]$IncludeExplorer,

    [switch]$RealOS,

    [switch]$Clear,

    [switch]$Ti
)

$ErrorActionPreference = 'Stop'

if ($Ti) {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $tiSid = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $isTi = @($id.Groups | ForEach-Object { $_.Value }) -contains $tiSid
    if (-not $isTi) {
        $pwsh = Join-Path $PSHOME 'pwsh.exe'
        $scriptPath = $PSCommandPath.Replace("'", "''")
        $titleEsc = $Title.Replace("'", "''")
        $notesEsc = $Notes.Replace("'", "''")
        $subEsc = $Subtitle.Replace("'", "''")
        $flags = @()
        if ($IncludeExplorer) { $flags += '-IncludeExplorer' }
        if ($RealOS) { $flags += '-RealOS' }
        if ($Clear) { $flags += '-Clear' }
        $cmd = "& '$scriptPath' -Title '$titleEsc' -Notes '$notesEsc' -Theme '$Theme' -Subtitle '$subEsc' -Top $Top $($flags -join ' ')"
        & wsudo.exe --ti $pwsh -NoLogo -NoExit -Command $cmd
        return
    }
}

if ($Clear) { Clear-Host }

$ramScript = Join-Path $PSScriptRoot 'Show-WinRam.ps1'
$nfoScript = Join-Path $PSScriptRoot 'New-AnsiBanner.ps1'

& $ramScript -Top $Top -NoExplorer:(-not $IncludeExplorer)

$nfoParams = @{
    Text     = $Title
    Nfo      = $true
    AutoSpec = $true
    Theme    = $Theme
    Subtitle = $Subtitle
    RealOS   = [bool]$RealOS
}
if (-not [string]::IsNullOrWhiteSpace($Notes)) {
    $nfoParams['Sections'] = [ordered]@{ 'Notes' = $Notes }
}

& $nfoScript @nfoParams
