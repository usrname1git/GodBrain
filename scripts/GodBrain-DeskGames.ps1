# Native Steam + Battle.net + Custom game auto-discovery and Gaming-mode launch helper.
# Read-only manifest/registry scanning; reuses GodBrain-Cs2.ps1 fail-closed GPU/gym/Watch hold.

$script:DeskGamesScriptsDir = $PSScriptRoot

$script:SteamIgnoredAppIds = @(
    "228980",  # Steamworks Common Redistributables
    "1070560", # Steam Linux Runtime
    "1391110", # Steam Linux Runtime - Soldier
    "1628350", # Steam Linux Runtime - Sniper
    "250820",  # SteamVR
    "431960"   # Wallpaper Engine (utility)
)

$script:SteamKnownGames = @{
    "730" = @{ ExeRel = "game\bin\win64\cs2.exe"; ProcessName = "cs2"; Priority = 1 }
    "570" = @{ ExeRel = "game\bin\win64\dota2.exe"; ProcessName = "dota2"; Priority = 2 }
    "1938090" = @{ ExeRel = "cod.exe"; ProcessName = "cod"; Priority = 3 }
}

$script:BattleNetProductMap = @{
    "wow"             = @{ Label = "World of Warcraft"; Subdir = "_retail_"; Exe = "Wow.exe"; ProcessName = "Wow"; LaunchCode = "WoW"; Priority = 2 }
    "wow_classic"     = @{ Label = "WoW Classic"; Subdir = "_classic_"; Exe = "WowClassic.exe"; ProcessName = "WowClassic"; LaunchCode = "WoWC"; Priority = 2 }
    "wow_classic_era" = @{ Label = "WoW Classic Era"; Subdir = "_classic_era_"; Exe = "WowClassic.exe"; ProcessName = "WowClassic"; LaunchCode = "WoWCE"; Priority = 2 }
    "wowf"            = @{ Label = "WoW Forever"; Subdir = "_forever_"; Exe = "Wow.exe"; ProcessName = "Wow"; LaunchCode = "wowf"; Priority = 1 }
    "wow_forever"     = @{ Label = "WoW Forever"; Subdir = "_forever_"; Exe = "Wow.exe"; ProcessName = "Wow"; LaunchCode = "wowf"; Priority = 1 }
    "odin"            = @{ Label = "Call of Duty"; Subdir = ""; Exe = "cod.exe"; ProcessName = "cod"; LaunchCode = "odin"; Priority = 3 }
    "auks"            = @{ Label = "Call of Duty"; Subdir = ""; Exe = "cod.exe"; ProcessName = "cod"; LaunchCode = "auks"; Priority = 3 }
    "lazr"            = @{ Label = "Call of Duty: MW2"; Subdir = ""; Exe = "cod.exe"; ProcessName = "cod"; LaunchCode = "lazr"; Priority = 3 }
    "fore"            = @{ Label = "Call of Duty: Vanguard"; Subdir = ""; Exe = "Vanguard.exe"; ProcessName = "Vanguard"; LaunchCode = "fore"; Priority = 3 }
    "zeus"            = @{ Label = "Call of Duty: Black Ops CW"; Subdir = ""; Exe = "BlackOpsColdWar.exe"; ProcessName = "BlackOpsColdWar"; LaunchCode = "zeus"; Priority = 3 }
    "viper"           = @{ Label = "Call of Duty: Black Ops 4"; Subdir = ""; Exe = "BlackOps4.exe"; ProcessName = "BlackOps4"; LaunchCode = "viper"; Priority = 3 }
    "fenris"          = @{ Label = "Diablo IV"; Subdir = ""; Exe = "Diablo IV.exe"; ProcessName = "Diablo IV"; LaunchCode = "Fen"; Priority = 4 }
    "osi"             = @{ Label = "Diablo II: Resurrected"; Subdir = ""; Exe = "D2R.exe"; ProcessName = "D2R"; LaunchCode = "OSI"; Priority = 4 }
    "d3"              = @{ Label = "Diablo III"; Subdir = ""; Exe = "Diablo III64.exe"; ProcessName = "Diablo III64"; LaunchCode = "D3"; Priority = 4 }
    "pro"             = @{ Label = "Overwatch 2"; Subdir = "_retail_"; Exe = "Overwatch.exe"; ProcessName = "Overwatch"; LaunchCode = "Pro"; Priority = 4 }
    "s2"              = @{ Label = "StarCraft II"; Subdir = ""; Exe = "SC2Switcher_x64.exe"; ProcessName = "SC2_x64"; LaunchCode = "S2"; Priority = 4 }
    "s1"              = @{ Label = "StarCraft"; Subdir = ""; Exe = "StarCraft.exe"; ProcessName = "StarCraft"; LaunchCode = "S1"; Priority = 4 }
    "hs_beta"         = @{ Label = "Hearthstone"; Subdir = ""; Exe = "Hearthstone.exe"; ProcessName = "Hearthstone"; LaunchCode = "WTCG"; Priority = 4 }
    "w3"              = @{ Label = "Warcraft III: Reforged"; Subdir = "_retail_\x86_64"; Exe = "Warcraft III.exe"; ProcessName = "Warcraft III"; LaunchCode = "W3"; Priority = 4 }
    "hero"            = @{ Label = "Heroes of the Storm"; Subdir = ""; Exe = "HeroesSwitcher_x64.exe"; ProcessName = "HeroesOfTheStorm_x64"; LaunchCode = "Hero"; Priority = 4 }
}

$script:BattleNetIgnoredCodes = @("battle.net", "agent", "bdk", "bna")

function Write-DeskGamesJsonAtomic([string]$Path, $Object) {
    $dir = [IO.Path]::GetDirectoryName($Path)
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    $tmp = $Path + "." + [guid]::NewGuid().ToString("N") + ".tmp"
    try {
        $json = $Object | ConvertTo-Json -Depth 6
        [IO.File]::WriteAllText($tmp, $json + "`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($tmp, $Path, $true)
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Read-ProtobufWireFields {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [int]$Offset = 0,
        [int]$Length = -1
    )
    if ($Length -lt 0) { $Length = $Bytes.Length - $Offset }
    $end = [math]::Min($Bytes.Length, $Offset + $Length)
    $pos = $Offset
    $fields = [System.Collections.Generic.List[object]]::new()

    while ($pos -lt $end) {
        # Read tag varint
        [uint64]$tag = 0
        $shift = 0
        $valid = $false
        while ($pos -lt $end -and $shift -lt 64) {
            $b = $Bytes[$pos++]
            $tag = $tag -bor (([uint64]($b -band 0x7F)) -shl $shift)
            if (($b -band 0x80) -eq 0) { $valid = $true; break }
            $shift += 7
        }
        if (-not $valid -or $tag -eq 0) { break }
        $fieldNum = [int]($tag -shr 3)
        $wireType = [int]($tag -band 7)

        if ($wireType -eq 0) {
            [uint64]$val = 0
            $shift = 0
            while ($pos -lt $end -and $shift -lt 64) {
                $b = $Bytes[$pos++]
                $val = $val -bor (([uint64]($b -band 0x7F)) -shl $shift)
                if (($b -band 0x80) -eq 0) { break }
                $shift += 7
            }
            $fields.Add([pscustomobject]@{ Field = $fieldNum; WireType = 0; Varint = $val; Bytes = $null; String = $null })
        } elseif ($wireType -eq 1) {
            if ($pos + 8 -gt $end) { break }
            $pos += 8
        } elseif ($wireType -eq 2) {
            [uint64]$len = 0
            $shift = 0
            $lenOk = $false
            while ($pos -lt $end -and $shift -lt 64) {
                $b = $Bytes[$pos++]
                $len = $len -bor (([uint64]($b -band 0x7F)) -shl $shift)
                if (($b -band 0x80) -eq 0) { $lenOk = $true; break }
                $shift += 7
            }
            if (-not $lenOk -or ($pos + [int64]$len) -gt $end) { break }
            $sliceLen = [int]$len
            $slice = New-Object byte[] $sliceLen
            if ($sliceLen -gt 0) { [Array]::Copy($Bytes, $pos, $slice, 0, $sliceLen) }
            $pos += $sliceLen
            $strVal = [Text.Encoding]::UTF8.GetString($slice)
            $fields.Add([pscustomobject]@{ Field = $fieldNum; WireType = 2; Varint = 0; Bytes = $slice; String = $strVal })
        } elseif ($wireType -eq 5) {
            if ($pos + 4 -gt $end) { break }
            $pos += 4
        } else {
            break
        }
    }
    return @($fields)
}

function Resolve-DeskSteamRoot([string]$SteamRoot = "") {
    if (-not [string]::IsNullOrWhiteSpace($SteamRoot)) {
        if (Test-Path -LiteralPath $SteamRoot -PathType Container) { return [IO.Path]::GetFullPath($SteamRoot) }
        return ""
    }
    try {
        $reg = Get-ItemProperty -Path "HKCU:\Software\Valve\Steam" -Name SteamPath -ErrorAction SilentlyContinue
        if ($reg -and $reg.SteamPath -and (Test-Path -LiteralPath $reg.SteamPath -PathType Container)) {
            return [IO.Path]::GetFullPath($reg.SteamPath)
        }
    } catch {}
    $fallback = "C:\Program Files (x86)\Steam"
    if (Test-Path -LiteralPath $fallback -PathType Container) { return $fallback }
    return ""
}

function Read-DeskSteamGames {
    param(
        [string]$SteamRoot = ""
    )
    $root = Resolve-DeskSteamRoot $SteamRoot
    if (-not $root) { return @() }
    $steamExe = Join-Path $root "steam.exe"

    $libraries = [System.Collections.Generic.List[string]]::new()
    $seenLibs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($seenLibs.Add($root)) { $libraries.Add($root) }

    $vdfPath = Join-Path $root "steamapps\libraryfolders.vdf"
    if (Test-Path -LiteralPath $vdfPath -PathType Leaf) {
        $vdfText = [IO.File]::ReadAllText($vdfPath)
        foreach ($m in [regex]::Matches($vdfText, '"path"\s+"([^"]+)"')) {
            $rawLib = $m.Groups[1].Value -replace '\\\\', '\'
            if ($rawLib -and (Test-Path -LiteralPath $rawLib -PathType Container)) {
                $fullLib = [IO.Path]::GetFullPath($rawLib)
                if ($seenLibs.Add($fullLib)) { $libraries.Add($fullLib) }
            }
        }
    }

    $seenAppIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $games = [System.Collections.Generic.List[object]]::new()

    foreach ($lib in $libraries) {
        $appsDir = Join-Path $lib "steamapps"
        if (-not (Test-Path -LiteralPath $appsDir -PathType Container)) { continue }
        $manifests = @(Get-ChildItem -LiteralPath $appsDir -Filter "appmanifest_*.acf" -File -ErrorAction SilentlyContinue)
        foreach ($mf in $manifests) {
            $raw = [IO.File]::ReadAllText($mf.FullName)
            $appId = if ($raw -match '"appid"\s+"(\d+)"') { $Matches[1] } else { "" }
            $name = if ($raw -match '"name"\s+"([^"]+)"') { $Matches[1] } else { "" }
            $installDirName = if ($raw -match '"installdir"\s+"([^"]+)"') { $Matches[1] } else { "" }
            if (-not $appId -or -not $name) { continue }
            if ($appId -in $script:SteamIgnoredAppIds) { continue }
            if ($name -match '(?i)\b(Redistributable|Steamworks|Steam Linux Runtime|Proton\b|SteamVR)\b') { continue }
            if (-not $seenAppIds.Add($appId)) { continue }

            $installDir = if ($installDirName) { Join-Path (Join-Path $appsDir "common") $installDirName } else { "" }
            $exePath = ""
            $procName = ""
            $priority = 10
            if ($script:SteamKnownGames.ContainsKey($appId)) {
                $known = $script:SteamKnownGames[$appId]
                $priority = [int]$known.Priority
                $procName = [string]$known.ProcessName
                if ($installDir) {
                    $cand = Join-Path $installDir $known.ExeRel
                    if (Test-Path -LiteralPath $cand -PathType Leaf) { $exePath = $cand }
                }
            }
            if (-not $exePath -and $installDir -and (Test-Path -LiteralPath $installDir -PathType Container)) {
                $topExe = @(Get-ChildItem -LiteralPath $installDir -Filter "*.exe" -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notmatch '(?i)(unins|crash|report|redist|setup|helper|launcher|updater)' } |
                    Sort-Object Length -Descending | Select-Object -First 1)
                if ($topExe.Count -gt 0) {
                    $exePath = $topExe[0].FullName
                    if (-not $procName) { $procName = [IO.Path]::GetFileNameWithoutExtension($exePath) }
                }
            }

            $games.Add([pscustomobject]@{
                id           = "steam:$appId"
                label        = $name
                source       = "Steam"
                app_id       = $appId
                launch_code  = $appId
                install_dir  = $installDir
                exe_path     = $exePath
                launcher_exe = $steamExe
                process_name = $procName
                priority     = $priority
                removable    = $false
            })
        }
    }
    return @($games)
}

function Resolve-DeskBattleNetExe([string]$BattleNetExe = "", [string]$HintDir = "") {
    if (-not [string]::IsNullOrWhiteSpace($BattleNetExe)) {
        if (Test-Path -LiteralPath $BattleNetExe -PathType Leaf) { return [IO.Path]::GetFullPath($BattleNetExe) }
        return $BattleNetExe
    }
    if (-not [string]::IsNullOrWhiteSpace($HintDir)) {
        $cand = Join-Path ($HintDir -replace '/', '\') "Battle.net.exe"
        if (Test-Path -LiteralPath $cand -PathType Leaf) { return [IO.Path]::GetFullPath($cand) }
    }
    foreach ($hive in @("HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Battle.net", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Battle.net")) {
        try {
            $item = Get-ItemProperty -LiteralPath $hive -ErrorAction SilentlyContinue
            if ($item -and $item.InstallLocation) {
                $cand = Join-Path $item.InstallLocation "Battle.net.exe"
                if (Test-Path -LiteralPath $cand -PathType Leaf) { return [IO.Path]::GetFullPath($cand) }
            }
        } catch {}
    }
    $fallback = "C:\Program Files (x86)\Battle.net\Battle.net.exe"
    if (Test-Path -LiteralPath $fallback -PathType Leaf) { return $fallback }
    return ""
}

function Read-DeskBattleNetGames {
    param(
        [string]$ProductDbPath = "C:\ProgramData\Battle.net\Agent\product.db",
        [string]$BattleNetExe = ""
    )
    if (-not (Test-Path -LiteralPath $ProductDbPath -PathType Leaf)) { return @() }
    $raw = [IO.File]::ReadAllBytes($ProductDbPath)
    if ($raw.Length -eq 0) { return @() }

    $topFields = Read-ProtobufWireFields -Bytes $raw
    $bnetDirHint = ""
    $installs = [System.Collections.Generic.List[object]]::new()

    foreach ($tf in $topFields) {
        if ($tf.Field -ne 1 -or $tf.WireType -ne 2 -or -not $tf.Bytes) { continue }
        $sub = Read-ProtobufWireFields -Bytes $tf.Bytes
        $uid = ""
        $prodCode = ""
        $installPath = ""
        foreach ($sf in $sub) {
            if ($sf.Field -eq 1 -and $sf.WireType -eq 2) { $uid = $sf.String.Trim() }
            elseif ($sf.Field -eq 2 -and $sf.WireType -eq 2) { $prodCode = $sf.String.Trim() }
            elseif ($sf.Field -eq 3 -and $sf.WireType -eq 2 -and $sf.Bytes) {
                $settings = Read-ProtobufWireFields -Bytes $sf.Bytes
                foreach ($usf in $settings) {
                    if ($usf.Field -eq 1 -and $usf.WireType -eq 2 -and -not $installPath) {
                        $installPath = ($usf.String.Trim() -replace '/', '\')
                    }
                }
            }
        }
        $rawKey = if ($uid) { $uid } else { $prodCode }
        $codeKey = $rawKey.ToLowerInvariant()
        if (-not $codeKey) { continue }
        if ($codeKey -eq "battle.net") {
            if ($installPath) { $bnetDirHint = $installPath }
            continue
        }
        if ($codeKey -in $script:BattleNetIgnoredCodes) { continue }
        $installs.Add([pscustomobject]@{
            uid          = $uid
            product_code = if ($prodCode) { $prodCode } else { $uid }
            code_key     = $codeKey
            install_path = $installPath
        })
    }

    $bnetExePath = Resolve-DeskBattleNetExe -BattleNetExe $BattleNetExe -HintDir $bnetDirHint
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $games = [System.Collections.Generic.List[object]]::new()

    foreach ($inst in $installs) {
        $key = [string]$inst.code_key
        $id = "bnet:$key"
        if (-not $seenIds.Add($id)) { continue }

        $installDir = [string]$inst.install_path
        $label = $key
        $launchCode = [string]$inst.product_code
        $exePath = ""
        $procName = ""
        $priority = 10

        if ($script:BattleNetProductMap.ContainsKey($key)) {
            $meta = $script:BattleNetProductMap[$key]
            $label = [string]$meta.Label
            $launchCode = [string]$meta.LaunchCode
            $procName = [string]$meta.ProcessName
            $priority = [int]$meta.Priority
            if ($installDir) {
                $base = if ($meta.Subdir) { Join-Path $installDir $meta.Subdir } else { $installDir }
                $cand = Join-Path $base $meta.Exe
                if (Test-Path -LiteralPath $cand -PathType Leaf) { $exePath = $cand }
            }
        } else {
            if ($installDir) { $label = Split-Path -Leaf $installDir }
            if ($installDir -and (Test-Path -LiteralPath $installDir -PathType Container)) {
                $topExe = @(Get-ChildItem -LiteralPath $installDir -Filter "*.exe" -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notmatch '(?i)(unins|crash|report|launcher|updater)' } |
                    Sort-Object Length -Descending | Select-Object -First 1)
                if ($topExe.Count -gt 0) {
                    $exePath = $topExe[0].FullName
                    $procName = [IO.Path]::GetFileNameWithoutExtension($exePath)
                }
            }
        }

        # Only include games whose install folder actually exists on disk.
        if ($installDir -and -not (Test-Path -LiteralPath $installDir -PathType Container)) { continue }

        $games.Add([pscustomobject]@{
            id           = $id
            label        = $label
            source       = "Battle.net"
            app_id       = ""
            launch_code  = $launchCode
            install_dir  = $installDir
            exe_path     = $exePath
            launcher_exe = $bnetExePath
            process_name = $procName
            priority     = $priority
            removable    = $false
        })
    }
    return @($games)
}

function Get-DeskGamesCustomPath([string]$RepoRoot) {
    return (Join-Path $RepoRoot "logs\desk-games-custom.json")
}

function Get-DeskGamesSettingsPath([string]$RepoRoot) {
    return (Join-Path $RepoRoot "logs\desk-game-settings.json")
}

function Read-DeskCustomGames([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $raw = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    $parsed = $raw | ConvertFrom-Json
    $items = if ($parsed -is [array]) { $parsed } elseif ($parsed.games) { @($parsed.games) } else { @() }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($it in $items) {
        $exe = [string]$it.exe_path
        if ([string]::IsNullOrWhiteSpace($exe) -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
        $label = if ([string]::IsNullOrWhiteSpace([string]$it.label)) { [IO.Path]::GetFileNameWithoutExtension($exe) } else { [string]$it.label }
        $id = if ([string]::IsNullOrWhiteSpace([string]$it.id)) { "custom:" + ($label.ToLowerInvariant() -replace '[^a-z0-9]+', '-') } else { [string]$it.id }
        $out.Add([pscustomobject]@{
            id           = $id
            label        = $label
            source       = "Custom"
            app_id       = ""
            launch_code  = ""
            install_dir  = Split-Path -Parent $exe
            exe_path     = [IO.Path]::GetFullPath($exe)
            launcher_exe = ""
            process_name = [IO.Path]::GetFileNameWithoutExtension($exe)
            priority     = 20
            removable    = $true
        })
    }
    return @($out)
}

function Add-DeskCustomGame {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ExePath,
        [string]$Label = ""
    )
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        throw "Game executable not found: $ExePath"
    }
    $fullExe = [IO.Path]::GetFullPath($ExePath)
    if (-not $fullExe.EndsWith(".exe", [StringComparison]::OrdinalIgnoreCase)) {
        throw "Custom game path must be a .exe file: $ExePath"
    }
    $name = if ([string]::IsNullOrWhiteSpace($Label)) { [IO.Path]::GetFileNameWithoutExtension($fullExe) } else { $Label.Trim() }
    $slug = ($name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { $slug = "game" }
    $id = "custom:$slug"

    $existing = @(Read-DeskCustomGames $Path | Where-Object { $_.id -ne $id -and $_.exe_path -ine $fullExe })
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $existing) {
        $records.Add([ordered]@{ id = $e.id; label = $e.label; exe_path = $e.exe_path })
    }
    $records.Add([ordered]@{ id = $id; label = $name; exe_path = $fullExe })
    Write-DeskGamesJsonAtomic $Path ([ordered]@{ version = 1; games = @($records) })
    return $id
}

function Remove-DeskCustomGame {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$GameId
    )
    $existing = @(Read-DeskCustomGames $Path | Where-Object { $_.id -cne $GameId })
    $records = @($existing | ForEach-Object { [ordered]@{ id = $_.id; label = $_.label; exe_path = $_.exe_path } })
    Write-DeskGamesJsonAtomic $Path ([ordered]@{ version = 1; games = $records })
}

function Read-DeskGameCatalog {
    param(
        [string]$RepoRoot = "",
        [string]$SteamRoot = "",
        [string]$ProductDbPath = "C:\ProgramData\Battle.net\Agent\product.db",
        [string]$BattleNetExe = "",
        [string]$CustomPath = ""
    )
    if ([string]::IsNullOrWhiteSpace($CustomPath) -and -not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $CustomPath = Get-DeskGamesCustomPath $RepoRoot
    }
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($g in (Read-DeskSteamGames -SteamRoot $SteamRoot)) { $all.Add($g) }
    foreach ($g in (Read-DeskBattleNetGames -ProductDbPath $ProductDbPath -BattleNetExe $BattleNetExe)) { $all.Add($g) }
    if (-not [string]::IsNullOrWhiteSpace($CustomPath)) {
        foreach ($g in (Read-DeskCustomGames -Path $CustomPath)) { $all.Add($g) }
    }
    return @($all | Sort-Object @{ Expression = { [int]$_.priority } }, @{ Expression = { [string]$_.label } })
}

function Read-DeskGameSettings([string]$Path) {
    $blank = @{ selected_game = ""; profiles = @{} }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $blank }
    $raw = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $blank }
    $obj = $raw | ConvertFrom-Json
    $profiles = @{}
    if ($obj.profiles) {
        foreach ($prop in $obj.profiles.PSObject.Properties) {
            $v = $prop.Value
            $profiles[$prop.Name] = @{
                pause_godbrain = if ($null -ne $v.pause_godbrain) { [bool]$v.pause_godbrain } else { $true }
                keep_tailscale = if ($null -ne $v.keep_tailscale) { [bool]$v.keep_tailscale } else { $false }
                exclude_core0  = if ($null -ne $v.exclude_core0) { [bool]$v.exclude_core0 } else { $false }
                launch_mode    = if ($v.launch_mode -in @("launcher", "direct")) { [string]$v.launch_mode } else { "launcher" }
            }
        }
    }
    return @{
        selected_game = if ($obj.selected_game) { [string]$obj.selected_game } else { "" }
        profiles      = $profiles
    }
}

function Get-DeskGameDefaultProfile($Game) {
    $isCs2 = ($Game.id -ceq "steam:730")
    $defaultMode = if ($Game.source -ceq "Custom") { "direct" } else { "launcher" }
    return @{
        pause_godbrain = $true
        keep_tailscale = $false
        exclude_core0  = $isCs2
        launch_mode    = $defaultMode
    }
}

function Get-DeskGameEffectiveProfile($Game, [hashtable]$Profiles) {
    $def = Get-DeskGameDefaultProfile $Game
    if ($Profiles -and $Profiles.ContainsKey([string]$Game.id)) {
        $saved = $Profiles[[string]$Game.id]
        foreach ($k in @("pause_godbrain", "keep_tailscale", "exclude_core0", "launch_mode")) {
            if ($saved.ContainsKey($k) -and $null -ne $saved[$k]) { $def[$k] = $saved[$k] }
        }
    }
    if ($Game.source -ceq "Custom") { $def.launch_mode = "direct" }
    return $def
}

function Save-DeskGameSettings {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$SelectedGame = "",
        [hashtable]$Profiles = @{}
    )
    $orderedProfiles = [ordered]@{}
    foreach ($key in ($Profiles.Keys | Sort-Object)) {
        $p = $Profiles[$key]
        $orderedProfiles[$key] = [ordered]@{
            pause_godbrain = [bool]$p.pause_godbrain
            keep_tailscale = [bool]$p.keep_tailscale
            exclude_core0  = [bool]$p.exclude_core0
            launch_mode    = if ($p.launch_mode -in @("launcher", "direct")) { [string]$p.launch_mode } else { "launcher" }
        }
    }
    Write-DeskGamesJsonAtomic $Path ([ordered]@{
        version       = 1
        selected_game = $SelectedGame
        profiles      = $orderedProfiles
    })
}

function Get-DeskGameLaunchPlan {
    param(
        [Parameter(Mandatory = $true)]$Game,
        [Parameter(Mandatory = $true)][hashtable]$Profile
    )
    $mode = [string]$Profile.launch_mode
    if ($Game.source -ceq "Custom" -or $mode -ceq "direct") {
        if ([string]::IsNullOrWhiteSpace([string]$Game.exe_path) -or -not (Test-Path -LiteralPath $Game.exe_path -PathType Leaf)) {
            throw "Direct executable not found for '$($Game.label)': $($Game.exe_path)"
        }
        return [pscustomobject]@{
            Kind             = "direct"
            FilePath         = [string]$Game.exe_path
            ArgumentList     = @()
            WorkingDirectory = Split-Path -Parent $Game.exe_path
        }
    }
    if ($Game.source -ceq "Steam") {
        if ([string]::IsNullOrWhiteSpace([string]$Game.launcher_exe) -or -not (Test-Path -LiteralPath $Game.launcher_exe -PathType Leaf)) {
            throw "Steam executable not found: $($Game.launcher_exe)"
        }
        return [pscustomobject]@{
            Kind             = "steam"
            FilePath         = [string]$Game.launcher_exe
            ArgumentList     = @("-applaunch", [string]$Game.app_id)
            WorkingDirectory = Split-Path -Parent $Game.launcher_exe
        }
    }
    if ($Game.source -ceq "Battle.net") {
        if ([string]::IsNullOrWhiteSpace([string]$Game.launcher_exe) -or -not (Test-Path -LiteralPath $Game.launcher_exe -PathType Leaf)) {
            throw "Battle.net executable not found: $($Game.launcher_exe)"
        }
        return [pscustomobject]@{
            Kind             = "battlenet"
            FilePath         = [string]$Game.launcher_exe
            ArgumentList     = @("--exec=`"launch $($Game.launch_code)`"")
            WorkingDirectory = Split-Path -Parent $Game.launcher_exe
        }
    }
    throw "Unsupported game source: $($Game.source)"
}

function Set-DeskGameProcessAffinity {
    param(
        [Parameter(Mandatory = $true)][string]$ProcessName,
        [int]$TimeoutSeconds = 20,
        [int]$PollMilliseconds = 500
    )
    if ([string]::IsNullOrWhiteSpace($ProcessName)) { return $false }
    if (-not (Get-Command Get-Cs2AffinityMask -ErrorAction SilentlyContinue)) { return $false }
    $mask = Get-Cs2AffinityMask
    $affinityPtr = ConvertTo-Cs2AffinityIntPtr $mask
    $deadline = (Get-Date).AddSeconds([math]::Max(0, $TimeoutSeconds))
    $procs = @()
    do {
        $procs = @([System.Diagnostics.Process]::GetProcessesByName($ProcessName))
        if ($procs.Count -gt 0) { break }
        if ($TimeoutSeconds -le 0) { break }
        Start-Sleep -Milliseconds $PollMilliseconds
    } while ((Get-Date) -lt $deadline)
    if ($procs.Count -eq 0) { return $false }
    $applied = 0
    try {
        foreach ($p in $procs) {
            try {
                if ((ConvertFrom-Cs2AffinityIntPtr $p.ProcessorAffinity) -ne $mask) {
                    $p.ProcessorAffinity = $affinityPtr
                }
                $applied++
            } catch {}
        }
    } finally {
        foreach ($p in $procs) { $p.Dispose() }
    }
    return ($applied -gt 0)
}

function Start-DeskGame {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)]$Game,
        [Parameter(Mandatory = $true)][hashtable]$Profile,
        [switch]$DryRun
    )
    $plan = Get-DeskGameLaunchPlan -Game $Game -Profile $Profile
    if ($DryRun) {
        return [pscustomobject]@{
            Succeeded = $true
            GameId    = [string]$Game.id
            Label     = [string]$Game.label
            Plan      = $plan
            Paused    = [bool]$Profile.pause_godbrain
            KeepTailscale = [bool]$Profile.keep_tailscale
            ExcludeCore0  = [bool]$Profile.exclude_core0
            Message   = "Dry run: $($Game.label) via $($plan.Kind)"
        }
    }

    $cs2Helper = Join-Path $RepoRoot "GodBrain-Cs2.ps1"
    if (Test-Path -LiteralPath $cs2Helper) { . $cs2Helper }

    if ($Profile.pause_godbrain) {
        if (-not (Get-Command Suspend-GodBrainForCs2 -ErrorAction SilentlyContinue)) {
            throw "GodBrain-Cs2.ps1 is unavailable; cannot safely pause AI/GPU services before launching $($Game.label)."
        }
        Suspend-GodBrainForCs2 $RepoRoot -KeepTailscale:([bool]$Profile.keep_tailscale)
    }

    # CS2 via Steam uses the proven AC-friendly inherited-affinity launcher.
    if ($Game.id -ceq "steam:730" -and $plan.Kind -ceq "steam" -and $Profile.exclude_core0 -and (Get-Command Start-Cs2WithInheritedAffinity -ErrorAction SilentlyContinue)) {
        if (Test-Cs2Running) {
            if (Get-Command Set-Cs2ProcessAffinity -ErrorAction SilentlyContinue) { $null = Set-Cs2ProcessAffinity -TimeoutSeconds 0 }
            return [pscustomobject]@{ Succeeded = $true; Message = "CS2 is already running (affinity verified)."; Title = "Gaming" }
        }
        $null = Start-Cs2WithInheritedAffinity -SteamExe $plan.FilePath -AppId 730 -TimeoutSeconds 45
        return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Gaming" }
    }

    $startParams = @{
        FilePath         = $plan.FilePath
        WorkingDirectory = $plan.WorkingDirectory
        PassThru         = $true
    }
    if ($plan.ArgumentList -and $plan.ArgumentList.Count -gt 0) {
        $startParams.ArgumentList = $plan.ArgumentList
    }
    $proc = Start-Process @startParams
    try {
        if ($Profile.exclude_core0) {
            if ($plan.Kind -ceq "direct" -and $proc -and -not $proc.HasExited -and (Get-Command Get-Cs2AffinityMask -ErrorAction SilentlyContinue)) {
                try {
                    $mask = Get-Cs2AffinityMask
                    $proc.ProcessorAffinity = ConvertTo-Cs2AffinityIntPtr $mask
                } catch {}
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$Game.process_name)) {
                $null = Set-DeskGameProcessAffinity -ProcessName ([string]$Game.process_name) -TimeoutSeconds 20
            }
        }
    } finally {
        if ($proc) { $proc.Dispose() }
    }

    return [pscustomobject]@{ Succeeded = $true; Message = ""; Title = "Gaming" }
}
