# Applies an Old Glory (Red / Silver-White / Patriot Blue / Deep Navy) bar & swatch palette
# to SysInternals RAMMap64 via HKCU:\Software\Sysinternals\RAMMap\ColorMap (Win32 COLORREF 0x00BBGGRR).
# Run with -Theme Default to remove custom overrides and restore RAMMap's stock colors.
[CmdletBinding()]
param(
    [ValidateSet('OldGlory', 'Default')]
    [string]$Theme = 'OldGlory'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$keyPath = 'HKCU:\Software\Sysinternals\RAMMap\ColorMap'

function ConvertTo-ColorRef {
    param([int]$R, [int]$G, [int]$B)
    return ([int]$B -shl 16) -bor ([int]$G -shl 8) -bor [int]$R
}

if ($Theme -eq 'Default') {
    if (Test-Path -LiteralPath $keyPath) {
        Remove-Item -LiteralPath $keyPath -Recurse -Force
    }
    Write-Host "Restored RAMMap default colors (removed $keyPath). Reopen RAMMap64.exe to apply." -ForegroundColor Yellow
    return
}

# Exact Old Glory palette aligned with New-AnsiBanner.ps1:
#   Old Glory Red   : #C8102E (200, 16, 46)
#   Old Glory Blue  : #5794D0 (87, 148, 208)
#   Deep Navy       : #1B3A6B (27, 58, 107)
#   Silver-White    : #DCE3EC (220, 227, 236)
$palette = [ordered]@{
    # Top bar — Page States
    'Active'           = ConvertTo-ColorRef 200  16  46   # Old Glory Red
    'Standby'          = ConvertTo-ColorRef  87 148 208   # Old Glory Blue
    'Modified'         = ConvertTo-ColorRef 230  57  70   # Bright Crimson
    'Mod No-Write'     = ConvertTo-ColorRef 139  14  36   # Deep Crimson
    'Modified nowrite' = ConvertTo-ColorRef 139  14  36   # Alias key safeguard
    'Transition'       = ConvertTo-ColorRef  29  53  87   # Steel Navy
    'Zero'             = ConvertTo-ColorRef 220 227 236   # Crisp Silver-White
    'Zeroed'           = ConvertTo-ColorRef 220 227 236   # Alias key safeguard
    'Free'             = ConvertTo-ColorRef  11  19  32   # Deep Obsidian Navy
    'Bad'              = ConvertTo-ColorRef 255  42  75   # Alert Red

    # Left bar — Usage Categories
    'Process Private'  = ConvertTo-ColorRef 200  16  46   # Old Glory Red
    'Mapped File'      = ConvertTo-ColorRef  87 148 208   # Old Glory Blue
    'Shareable'        = ConvertTo-ColorRef 138 184 230   # Ice Patriot Blue
    'Page Table'       = ConvertTo-ColorRef  74 101 128   # Steel Slate
    'Paged Pool'       = ConvertTo-ColorRef  27  58 107   # Deep Navy
    'Nonpaged Pool'    = ConvertTo-ColorRef 139  14  36   # Dark Crimson
    'System PTE'       = ConvertTo-ColorRef  39  76 119   # Royal Navy
    'Session Private'  = ConvertTo-ColorRef  96 165 250   # Sky Blue
    'Metafile'         = ConvertTo-ColorRef 181  72  93   # Muted Crimson
    'AWE'              = ConvertTo-ColorRef  17  24  39   # Charcoal Navy
    'Driver Locked'    = ConvertTo-ColorRef  59 130 246   # Cobalt Blue
    'Kernel Stack'     = ConvertTo-ColorRef 148 163 184   # Silver Mist
    'Unused'           = ConvertTo-ColorRef 220 227 236   # Crisp Silver-White
    'Large Page'       = ConvertTo-ColorRef  37  99 235   # Patriot Blue
}

if (-not (Test-Path -LiteralPath $keyPath)) {
    New-Item -Path $keyPath -Force | Out-Null
}
foreach ($entry in $palette.GetEnumerator()) {
    New-ItemProperty -Path $keyPath -Name $entry.Key -Value $entry.Value -PropertyType DWord -Force | Out-Null
}

Write-Host "Applied Old Glory palette ($($palette.Count) COLORREF DWORDs) to $keyPath." -ForegroundColor Cyan
Write-Host "Close and reopen RAMMap64.exe (or click Settings -> Colors) to see the updated bars." -ForegroundColor Green
