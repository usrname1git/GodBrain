# Build, key-management, and start/stop helper for the isolated Go Guest Model Proxy (godbrain_core\guest_proxy).
# Never touches GODBRAIN_API_TOKEN, :8083 kernel, MongoDB, or Tailscale Serve.
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("Build", "AddKey", "RevokeKey", "EnableKey", "SetKey", "ListKeys", "Start", "Stop", "Status")]
    [string]$Action = "Status",
    [string]$Name = "",
    [ValidateRange(64, 32768)]
    [int]$MaxTokens = 4096,
    [switch]$AllowSwitch,
    [switch]$DenySwitch,
    [string]$Listen = "127.0.0.1:8890",
    [string]$Upstream = "http://127.0.0.1:8888",
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot)
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$srcDir = Join-Path $RepoRoot "godbrain_core\guest_proxy"
$binDir = Join-Path $RepoRoot "build\guest_proxy"
$exePath = Join-Path $binDir "guest-proxy.exe"
$keysPath = Join-Path $RepoRoot "logs\guest-keys.json"
$cs2Path = Join-Path $RepoRoot "logs\cs2-pause.json"
$pidPath = Join-Path $RepoRoot "logs\guest-proxy.pid"
$logPath = Join-Path $RepoRoot "logs\guest-proxy.log"

function Read-GuestKeyStore {
    if (-not (Test-Path -LiteralPath $keysPath -PathType Leaf)) {
        return @{ version = 1; keys = @() }
    }
    $raw = Get-Content -LiteralPath $keysPath -Raw | ConvertFrom-Json -AsHashtable
    if ($raw.version -ne 1 -or $raw.keys -isnot [System.Collections.IList]) {
        throw "Invalid guest key store: $keysPath"
    }
    return $raw
}

function Write-GuestKeyStore($Store) {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $keysPath))
    $tmp = $keysPath + "." + [guid]::NewGuid().ToString("N") + ".tmp"
    try {
        $json = @{ version = 1; keys = @($Store.keys) } | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($tmp, $keysPath, $true)
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function New-GuestToken {
    $bytes = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $b64 = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "gbguest_$b64"
}

function Get-RunningGuestProxy {
    if (-not (Test-Path -LiteralPath $pidPath -PathType Leaf)) { return $null }
    $rawPid = (Get-Content -LiteralPath $pidPath -Raw).Trim()
    $pidNum = 0
    if (-not [int]::TryParse($rawPid, [ref]$pidNum) -or $pidNum -le 0) { return $null }
    $proc = Get-Process -Id $pidNum -ErrorAction SilentlyContinue
    if (-not $proc -or $proc.ProcessName -ne "guest-proxy") { return $null }
    return $proc
}

switch ($Action) {
    "Build" {
        [void][IO.Directory]::CreateDirectory($binDir)
        Push-Location $srcDir
        try {
            & go test ./...
            if ($LASTEXITCODE -ne 0) { throw "go test failed." }
            & go build -trimpath -ldflags "-s -w" -o $exePath .
            if ($LASTEXITCODE -ne 0) { throw "go build failed." }
        } finally { Pop-Location }
        Write-Output "Built: $exePath"
    }

    "AddKey" {
        if ([string]::IsNullOrWhiteSpace($Name) -or $Name -notmatch '^[A-Za-z0-9._-]{1,40}$') {
            throw "Provide -Name using 1-40 letters/digits/._- (e.g. -Name brother)."
        }
        $store = Read-GuestKeyStore
        $existing = @($store.keys | Where-Object { $_.name -ieq $Name })
        if ($existing.Count -gt 0) {
            throw "Friend '$Name' already exists. Use RevokeKey/EnableKey or pick a new name."
        }
        $token = New-GuestToken
        $list = [System.Collections.ArrayList]::new()
        foreach ($k in $store.keys) { [void]$list.Add($k) }
        [void]$list.Add([ordered]@{
            name         = $Name
            key          = $token
            enabled      = $true
            max_tokens   = $MaxTokens
            allow_switch = [bool]$AllowSwitch
        })
        $store.keys = $list
        Write-GuestKeyStore $store
        Write-Output "Added friend '$Name' (max_tokens=$MaxTokens allow_switch=$([bool]$AllowSwitch)). Key (shown once — save/send securely):"
        Write-Output $token
    }

    "RevokeKey" {
        if ([string]::IsNullOrWhiteSpace($Name)) { throw "Provide -Name to revoke." }
        $store = Read-GuestKeyStore
        $found = $false
        foreach ($k in $store.keys) {
            if ($k.name -ieq $Name) { $k.enabled = $false; $found = $true }
        }
        if (-not $found) { throw "No friend key named '$Name'." }
        Write-GuestKeyStore $store
        Write-Output "Revoked friend '$Name' (takes effect immediately, no proxy restart needed)."
    }

    "EnableKey" {
        if ([string]::IsNullOrWhiteSpace($Name)) { throw "Provide -Name to re-enable." }
        $store = Read-GuestKeyStore
        $found = $false
        foreach ($k in $store.keys) {
            if ($k.name -ieq $Name) { $k.enabled = $true; $found = $true }
        }
        if (-not $found) { throw "No friend key named '$Name'." }
        Write-GuestKeyStore $store
        Write-Output "Re-enabled friend '$Name'."
    }

    "SetKey" {
        if ([string]::IsNullOrWhiteSpace($Name)) { throw "Provide -Name to update." }
        if ($AllowSwitch -and $DenySwitch) { throw "Specify either -AllowSwitch or -DenySwitch, not both." }
        $hasMax = $PSBoundParameters.ContainsKey("MaxTokens")
        if (-not $AllowSwitch -and -not $DenySwitch -and -not $hasMax) {
            throw "Specify -AllowSwitch, -DenySwitch, and/or -MaxTokens."
        }
        $store = Read-GuestKeyStore
        $found = $false
        foreach ($k in $store.keys) {
            if ($k.name -ieq $Name) {
                if ($AllowSwitch) { $k.allow_switch = $true }
                if ($DenySwitch) { $k.allow_switch = $false }
                if ($hasMax) { $k.max_tokens = $MaxTokens }
                $found = $true
            }
        }
        if (-not $found) { throw "No friend key named '$Name'." }
        Write-GuestKeyStore $store
        Write-Output "Updated friend '$Name' (takes effect immediately, no proxy restart needed)."
    }

    "ListKeys" {
        $store = Read-GuestKeyStore
        if (@($store.keys).Count -eq 0) {
            Write-Output "No guest keys configured in $keysPath"
            return
        }
        foreach ($k in $store.keys) {
            $state = if ($k.enabled) { "ENABLED " } else { "REVOKED " }
            $cap = if ($k.ContainsKey("max_tokens") -and $k.max_tokens) { $k.max_tokens } else { 4096 }
            $sw = if ($k.ContainsKey("allow_switch") -and [bool]$k.allow_switch) { "YES" } else { "no" }
            Write-Output ("{0} {1,-20} max_tokens={2,-5} switch={3}" -f $state, $k.name, $cap, $sw)
        }
    }

    "Start" {
        if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
            throw "Binary missing at $exePath — run: .\scripts\Manage-GuestProxy.ps1 Build"
        }
        $running = Get-RunningGuestProxy
        if ($running) {
            Write-Output "guest-proxy already running (PID=$($running.Id))"
            return
        }
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $logPath))
        $switchScript = Join-Path $RepoRoot "scripts\Switch-GodBrainModel.ps1"
        $pwshExe = if (Test-Path -LiteralPath "C:\pwsh\pwsh.exe" -PathType Leaf) { "C:\pwsh\pwsh.exe" } else { (Get-Command pwsh -ErrorAction Stop).Source }
        $args = @(
            "-listen", $Listen,
            "-upstream", $Upstream,
            "-keys", $keysPath,
            "-cs2-pause", $cs2Path,
            "-max-tokens", [string]$MaxTokens,
            "-switch-script", $switchScript,
            "-pwsh", $pwshExe
        )
        $proc = Start-Process -FilePath $exePath -ArgumentList $args `
            -RedirectStandardError $logPath -WindowStyle Hidden -PassThru
        [IO.File]::WriteAllText($pidPath, [string]$proc.Id)
        Start-Sleep -Milliseconds 400
        if ($proc.HasExited) {
            throw "guest-proxy exited immediately (code $($proc.ExitCode)). Check $logPath"
        }
        Write-Output "Started guest-proxy PID=$($proc.Id) listening on $Listen -> $Upstream (log: $logPath)"
    }

    "Stop" {
        $running = Get-RunningGuestProxy
        if (-not $running) {
            Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
            Write-Output "guest-proxy is already stopped."
            return
        }
        Stop-Process -Id $running.Id -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
        Write-Output "Stopped guest-proxy PID=$($running.Id)."
    }

    "Status" {
        $running = Get-RunningGuestProxy
        $built = Test-Path -LiteralPath $exePath -PathType Leaf
        $store = Read-GuestKeyStore
        $enabledCount = @($store.keys | Where-Object { $_.enabled }).Count
        if ($running) {
            Write-Output ("guest-proxy RUNNING PID={0} | keys={1} enabled / {2} total | log={3}" -f $running.Id, $enabledCount, @($store.keys).Count, $logPath)
        } else {
            Write-Output ("guest-proxy STOPPED (built={0}) | keys={1} enabled / {2} total" -f $built, $enabledCount, @($store.keys).Count)
        }
    }
}
