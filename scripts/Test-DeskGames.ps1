# Offline regression tests for scripts\GodBrain-DeskGames.ps1 (Steam VDF/ACF, Battle.net protobuf, custom exe, profiles, dry-run launch).
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "GodBrain-DeskGames.ps1")

function Assert-Equal($Actual, $Expected, [string]$Label = "") {
    if ($Actual -cne $Expected) {
        throw "Assertion failed ($Label): expected '$Expected', got '$Actual'."
    }
}

function Write-PbVarint([System.Collections.Generic.List[byte]]$Buf, [uint64]$Val) {
    do {
        $b = [byte]($Val -band 0x7F)
        $Val = $Val -shr 7
        if ($Val -ne 0) { $b = $b -bor 0x80 }
        $Buf.Add($b)
    } while ($Val -ne 0)
}

function New-PbLenField([int]$FieldNum, [byte[]]$Payload) {
    $buf = [System.Collections.Generic.List[byte]]::new()
    Write-PbVarint $buf (([uint64]$FieldNum -shl 3) -bor 2)
    Write-PbVarint $buf ([uint64]$Payload.Length)
    foreach ($b in $Payload) { $buf.Add($b) }
    return $buf.ToArray()
}

function New-PbStrField([int]$FieldNum, [string]$Text) {
    return (New-PbLenField $FieldNum ([Text.Encoding]::UTF8.GetBytes($Text)))
}

function New-PbProductInstall([string]$Uid, [string]$Code, [string]$InstallPath) {
    $settings = New-PbStrField 1 $InstallPath
    $body = [System.Collections.Generic.List[byte]]::new()
    foreach ($chunk in @(
        (New-PbStrField 1 $Uid),
        (New-PbStrField 2 $Code),
        (New-PbLenField 3 $settings)
    )) {
        foreach ($b in $chunk) { $body.Add($b) }
    }
    return (New-PbLenField 1 $body.ToArray())
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("godbrain-desk-games-" + [guid]::NewGuid().ToString("N"))
[void][IO.Directory]::CreateDirectory($tmp)

try {
    # 1. Synthetic multi-library Steam fixture (including a redist that must be filtered out)
    $steam1 = Join-Path $tmp "SteamMain"
    $steam2 = Join-Path $tmp "SteamNvme"
    [void][IO.Directory]::CreateDirectory((Join-Path $steam1 "steamapps\common\Counter-Strike Global Offensive\game\bin\win64"))
    [void][IO.Directory]::CreateDirectory((Join-Path $steam2 "steamapps\common\dota 2 beta\game\bin\win64"))
    [IO.File]::WriteAllText((Join-Path $steam1 "steam.exe"), "stub")
    [IO.File]::WriteAllText((Join-Path $steam1 "steamapps\common\Counter-Strike Global Offensive\game\bin\win64\cs2.exe"), "stub")
    [IO.File]::WriteAllText((Join-Path $steam2 "steamapps\common\dota 2 beta\game\bin\win64\dota2.exe"), "stub")

    $escapedLib2 = $steam2 -replace '\\', '\\'
    $vdf = @"
"libraryfolders"
{
    "0"
    {
        "path"        "$($steam1 -replace '\\', '\\')"
    }
    "1"
    {
        "path"        "$escapedLib2"
    }
}
"@
    [IO.File]::WriteAllText((Join-Path $steam1 "steamapps\libraryfolders.vdf"), $vdf)
    [IO.File]::WriteAllText((Join-Path $steam1 "steamapps\appmanifest_730.acf"), '"AppState" { "appid" "730" "name" "Counter-Strike 2" "installdir" "Counter-Strike Global Offensive" }')
    [IO.File]::WriteAllText((Join-Path $steam1 "steamapps\appmanifest_228980.acf"), '"AppState" { "appid" "228980" "name" "Steamworks Common Redistributables" "installdir" "Steamworks Shared" }')
    [IO.File]::WriteAllText((Join-Path $steam2 "steamapps\appmanifest_570.acf"), '"AppState" { "appid" "570" "name" "Dota 2" "installdir" "dota 2 beta" }')

    $steamGames = @(Read-DeskSteamGames -SteamRoot $steam1)
    Assert-Equal $steamGames.Count 2 "Steam count excludes redistributable"
    $cs2 = $steamGames | Where-Object { $_.id -ceq "steam:730" }
    $dota = $steamGames | Where-Object { $_.id -ceq "steam:570" }
    if (-not $cs2 -or -not $dota) { throw "Missing CS2 or Dota 2 from multi-library Steam scan." }
    Assert-Equal $cs2.process_name "cs2" "CS2 process name"
    Assert-Equal $dota.process_name "dota2" "Dota 2 process name"
    Write-Output "PASS: Steam VDF multi-library discovery filters redists and resolves CS2 + Dota 2."

    # 2. Synthetic Battle.net product.db protobuf fixture (Battle.net launcher + WoW Forever + CoD + missing dir)
    $bnetDir = Join-Path $tmp "BattleNet"
    $wowDir = Join-Path $tmp "World of Warcraft"
    $codDir = Join-Path $tmp "Call of Duty"
    [void][IO.Directory]::CreateDirectory($bnetDir)
    [void][IO.Directory]::CreateDirectory((Join-Path $wowDir "_forever_"))
    [void][IO.Directory]::CreateDirectory($codDir)
    $bnetExe = Join-Path $bnetDir "Battle.net.exe"
    [IO.File]::WriteAllText($bnetExe, "stub")
    [IO.File]::WriteAllText((Join-Path $wowDir "_forever_\Wow.exe"), "stub")
    [IO.File]::WriteAllText((Join-Path $codDir "cod.exe"), "stub")

    $pbBytes = [System.Collections.Generic.List[byte]]::new()
    foreach ($chunk in @(
        (New-PbProductInstall "battle.net" "battle.net" ($bnetDir -replace '\\', '/')),
        (New-PbProductInstall "wowf" "wowf" ($wowDir -replace '\\', '/')),
        (New-PbProductInstall "odin" "odin" ($codDir -replace '\\', '/')),
        (New-PbProductInstall "fenris" "fenris" ((Join-Path $tmp "MissingDiablo") -replace '\\', '/'))
    )) {
        foreach ($b in $chunk) { $pbBytes.Add($b) }
    }
    $dbPath = Join-Path $tmp "product.db"
    [IO.File]::WriteAllBytes($dbPath, $pbBytes.ToArray())

    $bnetGames = @(Read-DeskBattleNetGames -ProductDbPath $dbPath)
    Assert-Equal $bnetGames.Count 2 "Battle.net count skips launcher and missing install dir"
    $wowf = $bnetGames | Where-Object { $_.id -ceq "bnet:wowf" }
    $cod = $bnetGames | Where-Object { $_.id -ceq "bnet:odin" }
    if (-not $wowf -or -not $cod) { throw "Missing WoW Forever or Call of Duty from Battle.net protobuf scan." }
    Assert-Equal $wowf.label "WoW Forever" "WoW Forever label"
    Assert-Equal $wowf.launcher_exe ([IO.Path]::GetFullPath($bnetExe)) "Resolved Battle.net.exe from product.db hint"
    Assert-Equal ([IO.Path]::GetFileName($wowf.exe_path)) "Wow.exe" "WoW Forever direct exe"
    Write-Output "PASS: Battle.net product.db protobuf parser resolves WoW Forever + CoD and skips launcher/missing installs."

    # 3. Custom .exe persistence + profile defaults + DryRun launch plans
    $customPath = Join-Path $tmp "desk-games-custom.json"
    $settingsPath = Join-Path $tmp "desk-game-settings.json"
    $customExe = Join-Path $tmp "MyPrivateServer.exe"
    [IO.File]::WriteAllText($customExe, "stub")

    $cid = Add-DeskCustomGame -Path $customPath -ExePath $customExe -Label "Private Server"
    Assert-Equal $cid "custom:private-server" "Custom game ID"

    $catalog = @(Read-DeskGameCatalog -SteamRoot $steam1 -ProductDbPath $dbPath -CustomPath $customPath)
    Assert-Equal $catalog.Count 5 "Combined catalog count (2 Steam + 2 Battle.net + 1 Custom)"

    $cs2Def = Get-DeskGameDefaultProfile $cs2
    Assert-Equal $cs2Def.exclude_core0 $true "CS2 defaults to Exclude Core 0 = true"
    Assert-Equal $cs2Def.keep_tailscale $false "CS2 defaults to full Tailscale hold"

    $wowDef = Get-DeskGameDefaultProfile $wowf
    Assert-Equal $wowDef.launch_mode "launcher" "Battle.net defaults to launcher mode"
    Assert-Equal $wowDef.exclude_core0 $false "WoW defaults to Exclude Core 0 = false"

    $wowLauncherDry = Start-DeskGame -RepoRoot $tmp -Game $wowf -Profile $wowDef -DryRun
    Assert-Equal $wowLauncherDry.Plan.Kind "battlenet" "WoW launcher plan kind"
    Assert-Equal $wowLauncherDry.Plan.ArgumentList[0] '--exec="launch wowf"' "Battle.net quoted --exec argument"

    $wowDirectProf = @{ pause_godbrain = $true; keep_tailscale = $true; exclude_core0 = $true; launch_mode = "direct" }
    Save-DeskGameSettings -Path $settingsPath -SelectedGame "bnet:wowf" -Profiles @{ "bnet:wowf" = $wowDirectProf }
    $reloaded = Read-DeskGameSettings $settingsPath
    Assert-Equal $reloaded.selected_game "bnet:wowf" "Persisted selected_game"
    $eff = Get-DeskGameEffectiveProfile -Game $wowf -Profiles $reloaded.profiles
    Assert-Equal $eff.keep_tailscale $true "Persisted keep_tailscale"
    Assert-Equal $eff.launch_mode "direct" "Persisted direct launch_mode"

    $wowDirectDry = Start-DeskGame -RepoRoot $tmp -Game $wowf -Profile $eff -DryRun
    Assert-Equal $wowDirectDry.Plan.Kind "direct" "WoW direct plan kind"
    Assert-Equal $wowDirectDry.KeepTailscale $true "DryRun propagates keep_tailscale"

    Remove-DeskCustomGame -Path $customPath -GameId $cid
    Assert-Equal (@(Read-DeskCustomGames $customPath).Count) 0 "Removed custom game cleanly"
    Write-Output "PASS: Custom .exe catalog, per-game settings persistence, and launcher/direct DryRun plans."
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
