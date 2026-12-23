# Read-only verifiable Before/After SRE Audit Report & Old Glory HTML/JSON exporter.
# Never mutates host state. Computes deterministic SHA-256 over canonical snapshot JSON.

[CmdletBinding()]
param(
    [string]$OutDir = "",
    [string]$BeforeJson = "",
    [string]$AfterJson = "",
    [switch]$SaveBaseline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:Reclaim11Here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
foreach ($dep in @("inventory.ps1", "qol_pack.ps1", "dns_tune.ps1", "restore.ps1")) {
    $p = Join-Path $script:Reclaim11Here $dep
    if (Test-Path -LiteralPath $p) { . $p }
}

function Get-Reclaim11Sha256Hex {
    param([Parameter(Mandatory)][string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($bytes)
        ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-Reclaim11AuditQolCompliance {
    $rows = @()
    foreach ($spec in @($script:QolRegBake)) {
        $snap = Get-Reclaim11RegistrySnapshot -Path $spec.Path -Name $spec.Name
        $kind = if ($spec.ContainsKey("Kind")) { [string]$spec.Kind } else { "DWord" }
        $matched = $false
        if ($snap.exists) {
            if ($kind -eq "DWord") {
                try { $matched = ([int]$snap.value -eq [int]$spec.Wanted) } catch { $matched = $false }
            } else {
                $matched = ([string]$snap.value -ceq [string]$spec.Wanted)
            }
        }
        $rows += [pscustomobject]@{
            path    = [string]$spec.Path
            name    = $(if ([string]::IsNullOrEmpty([string]$spec.Name)) { "(Default)" } else { [string]$spec.Name })
            kind    = $kind
            wanted  = $spec.Wanted
            exists  = [bool]$snap.exists
            current = $snap.value
            applied = [bool]$matched
        }
    }
    @($rows)
}

function Get-Reclaim11AuditLatencyState {
    $targets = @(
        @{ path = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel"; name = "GlobalTimerResolutionRequests"; wanted = 1 },
        @{ path = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"; name = "SystemResponsiveness"; wanted = 10 },
        @{ path = "HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl"; name = "Win32PrioritySeparation"; wanted = 38 },
        @{ path = "HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters"; name = "MouseDataQueueSize"; wanted = 200 },
        @{ path = "HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters"; name = "KeyboardDataQueueSize"; wanted = $null }
    )
    $rows = @()
    foreach ($t in $targets) {
        $snap = Get-Reclaim11RegistrySnapshot -Path $t.path -Name $t.name
        $matched = $false
        if ($null -ne $t.wanted -and $snap.exists) {
            try { $matched = ([int]$snap.value -eq [int]$t.wanted) } catch { $matched = $false }
        }
        $rows += [pscustomobject]@{
            path    = [string]$t.path
            name    = [string]$t.name
            wanted  = $t.wanted
            exists  = [bool]$snap.exists
            current = $snap.value
            applied = $(if ($null -eq $t.wanted) { $null } else { [bool]$matched })
        }
    }
    @($rows)
}

function Get-Reclaim11AuditNetworkState {
    $rows = @()
    foreach ($t in @(Get-Reclaim11DnsTargets)) {
        $dns = Get-Reclaim11DnsBeforeState -Target $t
        $tcpPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($t.guid)"
        $ack = Get-Reclaim11RegistrySnapshot -Path $tcpPath -Name "TcpAckFrequency"
        $nodelay = Get-Reclaim11RegistrySnapshot -Path $tcpPath -Name "TCPNoDelay"
        $rows += [pscustomobject]@{
            adapter            = [string]$t.name
            guid               = [string]$t.guid
            status             = [string]$t.status
            was_dhcp_dns       = [bool]$dns.was_dhcp
            static_dns_ipv4    = @($dns.static_ipv4)
            active_dns_ipv4    = @($dns.active_ipv4)
            tcp_ack_frequency  = $(if ($ack.exists) { $ack.value } else { $null })
            tcp_no_delay       = $(if ($nodelay.exists) { $nodelay.value } else { $null })
        }
    }
    @($rows)
}

function Get-Reclaim11AuditSnapshot {
    param(
        [string]$Root = "",
        [string]$WinPeLog = ""
    )
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Get-Reclaim11Root }
    $inv = Get-Reclaim11Inventory -Root $Root -WinPeLog $WinPeLog
    $telemetrySvcs = @(Get-Reclaim11ServiceSnap -Names @("DiagTrack", "dmwappushservice"))
    $qol = @(Get-Reclaim11AuditQolCompliance)
    $latency = @(Get-Reclaim11AuditLatencyState)
    $network = @(Get-Reclaim11AuditNetworkState)
    $manifests = @(Get-Reclaim11RestoreManifests)

    $byKind = @{}
    foreach ($m in $manifests) {
        $k = [string]$m.kind
        if (-not $byKind.ContainsKey($k)) { $byKind[$k] = 0 }
        $byKind[$k]++
    }

    $qolApplied = @($qol | Where-Object { $_.applied }).Count
    $latScored = @($latency | Where-Object { $null -ne $_.applied })
    $latApplied = @($latScored | Where-Object { $_.applied }).Count

    $body = [ordered]@{
        schema             = "reclaim11-audit-v1"
        at                 = [datetime]::UtcNow.ToString("o")
        mutate             = $false
        os                 = $inv.os
        secure_boot        = $inv.secure_boot
        bitlocker_c        = $inv.bitlocker_c
        never_touch_ok     = [bool]$inv.never_touch_ok
        winpe_receipt      = [bool]$inv.gates.killing_blows
        winpe_log          = $inv.gates.winpe_log
        services           = @($inv.services)
        telemetry_services = @($telemetrySvcs)
        qol_compliance     = @($qol)
        latency_state      = @($latency)
        network_state      = @($network)
        backups            = [ordered]@{
            total      = $manifests.Count
            newest_at  = $(if ($manifests.Count -gt 0) { [string]$manifests[0].at } else { $null })
            by_kind    = $byKind
            manifests  = @($manifests)
        }
        summary            = [ordered]@{
            qol_applied     = $qolApplied
            qol_total       = $qol.Count
            latency_applied = $latApplied
            latency_total   = $latScored.Count
            adapters_up     = $network.Count
            backups_total   = $manifests.Count
        }
    }

    $canonical = ($body | ConvertTo-Json -Depth 10 -Compress)
    $sha = Get-Reclaim11Sha256Hex -Text $canonical
    $body["sha256"] = $sha
    [pscustomobject]$body
}

function Compare-Reclaim11AuditSnapshots {
    param(
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )
    $changes = @()

    $beforeQol = @{}
    foreach ($r in @($Before.qol_compliance)) { $beforeQol["$($r.path)|$($r.name)"] = $r }
    foreach ($r in @($After.qol_compliance)) {
        $k = "$($r.path)|$($r.name)"
        $prev = if ($beforeQol.ContainsKey($k)) { $beforeQol[$k] } else { $null }
        $prevVal = if ($prev -and $prev.exists) { [string]$prev.current } else { "(absent)" }
        $currVal = if ($r.exists) { [string]$r.current } else { "(absent)" }
        if ($prevVal -cne $currVal -or ($prev -and ([bool]$prev.applied -ne [bool]$r.applied))) {
            $changes += [pscustomobject]@{
                category = "qol"
                target   = "$($r.path) :: $($r.name)"
                before   = $prevVal
                after    = $currVal
                hardened = [bool]$r.applied
            }
        }
    }

    $beforeLat = @{}
    foreach ($r in @($Before.latency_state)) { $beforeLat["$($r.path)|$($r.name)"] = $r }
    foreach ($r in @($After.latency_state)) {
        $k = "$($r.path)|$($r.name)"
        $prev = if ($beforeLat.ContainsKey($k)) { $beforeLat[$k] } else { $null }
        $prevVal = if ($prev -and $prev.exists) { [string]$prev.current } else { "(absent)" }
        $currVal = if ($r.exists) { [string]$r.current } else { "(absent)" }
        if ($prevVal -cne $currVal) {
            $changes += [pscustomobject]@{
                category = "latency"
                target   = "$($r.path) :: $($r.name)"
                before   = $prevVal
                after    = $currVal
                hardened = $(if ($null -eq $r.applied) { $false } else { [bool]$r.applied })
            }
        }
    }

    $beforeSvcs = @{}
    foreach ($s in (@($Before.services) + @($Before.telemetry_services))) {
        if ($s -and $s.name) { $beforeSvcs[[string]$s.name] = $s }
    }
    foreach ($s in (@($After.services) + @($After.telemetry_services))) {
        if (-not $s -or -not $s.name) { continue }
        $prev = if ($beforeSvcs.ContainsKey([string]$s.name)) { $beforeSvcs[[string]$s.name] } else { $null }
        $pStr = if ($prev) { "$($prev.status)/$($prev.start_type)" } else { "(unknown)" }
        $aStr = "$($s.status)/$($s.start_type)"
        if ($pStr -cne $aStr) {
            $changes += [pscustomobject]@{
                category = "service"
                target   = [string]$s.name
                before   = $pStr
                after    = $aStr
                hardened = ($s.status -in @("Stopped", "1060") -or $s.start_type -eq "Disabled")
            }
        }
    }

    $beforeNet = @{}
    foreach ($n in @($Before.network_state)) { $beforeNet[[string]$n.guid] = $n }
    foreach ($n in @($After.network_state)) {
        $prev = if ($beforeNet.ContainsKey([string]$n.guid)) { $beforeNet[[string]$n.guid] } else { $null }
        $pDns = if ($prev) { if ($prev.was_dhcp_dns) { "DHCP" } else { (@($prev.static_dns_ipv4) -join ",") } } else { "(absent)" }
        $aDns = if ($n.was_dhcp_dns) { "DHCP" } else { (@($n.static_dns_ipv4) -join ",") }
        if ($pDns -cne $aDns) {
            $changes += [pscustomobject]@{
                category = "dns"
                target   = "$($n.adapter) ($($n.guid))"
                before   = $pDns
                after    = $aDns
                hardened = $true
            }
        }
        $pTcp = if ($prev) { "ack=$($prev.tcp_ack_frequency) nodelay=$($prev.tcp_no_delay)" } else { "(absent)" }
        $aTcp = "ack=$($n.tcp_ack_frequency) nodelay=$($n.tcp_no_delay)"
        if ($pTcp -cne $aTcp) {
            $changes += [pscustomobject]@{
                category = "tcp"
                target   = "$($n.adapter) ($($n.guid))"
                before   = $pTcp
                after    = $aTcp
                hardened = ($n.tcp_ack_frequency -eq 1 -and $n.tcp_no_delay -eq 1)
            }
        }
    }

    [pscustomobject]@{
        before_at     = [string]$Before.at
        after_at      = [string]$After.at
        before_sha256 = [string]$Before.sha256
        after_sha256  = [string]$After.sha256
        change_count  = $changes.Count
        qol_delta     = ([int]$After.summary.qol_applied - [int]$Before.summary.qol_applied)
        latency_delta = ([int]$After.summary.latency_applied - [int]$Before.summary.latency_applied)
        backup_delta  = ([int]$After.summary.backups_total - [int]$Before.summary.backups_total)
        changes       = @($changes)
    }
}

function ConvertTo-Reclaim11HtmlSafe {
    param($Value)
    if ($null -eq $Value) { return "" }
    [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertTo-Reclaim11AuditHtml {
    param(
        [Parameter(Mandatory)]$Snapshot,
        $Diff = $null
    )
    $osPin = ConvertTo-Reclaim11HtmlSafe $Snapshot.os.os_pin
    $hostName = ConvertTo-Reclaim11HtmlSafe $Snapshot.os.computer
    $at = ConvertTo-Reclaim11HtmlSafe $Snapshot.at
    $sha = ConvertTo-Reclaim11HtmlSafe $Snapshot.sha256
    $sbText = if ($Snapshot.secure_boot.available) { if ($Snapshot.secure_boot.enabled) { "ON" } else { "OFF" } } else { "N/A" }
    $fwText = if ($Snapshot.never_touch_ok) { "BFE + mpssvc RUNNING" } else { "CHECK REQUIRED" }
    $fwClass = if ($Snapshot.never_touch_ok) { "ok" } else { "warn" }
    $peText = if ($Snapshot.winpe_receipt) { "PRESENT" } else { "NONE (In-Windows Mode)" }

    $qolRows = New-Object System.Text.StringBuilder
    foreach ($r in @($Snapshot.qol_compliance)) {
        $badge = if ($r.applied) { '<span class="badge ok">APPLIED</span>' } else { '<span class="badge stock">STOCK</span>' }
        $cur = if ($r.exists) { ConvertTo-Reclaim11HtmlSafe $r.current } else { '(absent)' }
        [void]$qolRows.AppendLine(("<tr><td><code>{0}</code></td><td><code>{1}</code></td><td>{2}</td><td>{3}</td><td>{4}</td></tr>" -f
            (ConvertTo-Reclaim11HtmlSafe $r.name),
            (ConvertTo-Reclaim11HtmlSafe $r.path),
            $cur,
            (ConvertTo-Reclaim11HtmlSafe $r.wanted),
            $badge))
    }

    $latRows = New-Object System.Text.StringBuilder
    foreach ($r in @($Snapshot.latency_state)) {
        $badge = if ($null -eq $r.applied) { '<span class="badge info">INSPECT</span>' }
                 elseif ($r.applied) { '<span class="badge ok">APPLIED</span>' }
                 else { '<span class="badge stock">STOCK</span>' }
        $cur = if ($r.exists) { ConvertTo-Reclaim11HtmlSafe $r.current } else { '(absent)' }
        $want = if ($null -ne $r.wanted) { ConvertTo-Reclaim11HtmlSafe $r.wanted } else { '(read-only)' }
        [void]$latRows.AppendLine(("<tr><td><code>{0}</code></td><td>{1}</td><td>{2}</td><td>{3}</td></tr>" -f
            (ConvertTo-Reclaim11HtmlSafe $r.name), $cur, $want, $badge))
    }

    $netRows = New-Object System.Text.StringBuilder
    foreach ($n in @($Snapshot.network_state)) {
        $dnsLabel = if ($n.was_dhcp_dns) { "DHCP" } else { (@($n.static_dns_ipv4) -join ", ") }
        [void]$netRows.AppendLine(("<tr><td>{0}</td><td><code>{1}</code></td><td>{2}</td><td>{3}</td><td>{4}</td></tr>" -f
            (ConvertTo-Reclaim11HtmlSafe $n.adapter),
            (ConvertTo-Reclaim11HtmlSafe $n.guid),
            (ConvertTo-Reclaim11HtmlSafe $dnsLabel),
            (ConvertTo-Reclaim11HtmlSafe $n.tcp_ack_frequency),
            (ConvertTo-Reclaim11HtmlSafe $n.tcp_no_delay)))
    }

    $diffSection = ""
    if ($null -ne $Diff) {
        $dRows = New-Object System.Text.StringBuilder
        foreach ($c in @($Diff.changes)) {
            [void]$dRows.AppendLine(("<tr><td><span class=`"badge info`">{0}</span></td><td><code>{1}</code></td><td>{2}</td><td>{3}</td></tr>" -f
                (ConvertTo-Reclaim11HtmlSafe $c.category),
                (ConvertTo-Reclaim11HtmlSafe $c.target),
                (ConvertTo-Reclaim11HtmlSafe $c.before),
                (ConvertTo-Reclaim11HtmlSafe $c.after)))
        }
        $diffBody = if (@($Diff.changes).Count -gt 0) {
            "<table><thead><tr><th>Category</th><th>Target</th><th>Before</th><th>After</th></tr></thead><tbody>$($dRows.ToString())</tbody></table>"
        } else {
            "<p class=`"muted`">No state delta detected between baseline and current snapshot.</p>"
        }
        $diffSection = @"
  <section class="card">
    <h2>Before &rarr; After Verified Delta ($($Diff.change_count) change(s))</h2>
    <p class="muted">Baseline: <code>$(ConvertTo-Reclaim11HtmlSafe $Diff.before_at)</code> (sha256 <code>$(ConvertTo-Reclaim11HtmlSafe $Diff.before_sha256)</code>)</p>
    $diffBody
  </section>
"@
    }

@"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Reclaim11 SRE Audit Report - $hostName</title>
<style>
  :root{--bg:#08101E;--panel:#0D182B;--border:#2B497D;--ink:#F4F6F8;--muted:#9EB1CB;--crimson:#BF0A30;--blue:#60A5FA;--ok:#2ECC71;--warn:#F59E0B}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.5 "Segoe UI",system-ui,sans-serif;border-top:4px solid var(--crimson)}
  main{max-width:1180px;margin:0 auto;padding:24px}
  h1{margin:0 0 4px;font-size:24px;display:flex;align-items:center;gap:10px}
  h1::before{content:"";display:inline-block;width:5px;height:24px;border-radius:2px;background:var(--crimson)}
  h2{margin:0 0 12px;font-size:15px;letter-spacing:.04em;text-transform:uppercase;color:var(--blue)}
  .muted{color:var(--muted);margin:0 0 12px}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:12px;margin:16px 0 20px}
  .stat,.card{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:14px 16px}
  .card{margin-bottom:16px}
  .stat .k{font-size:11px;text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}
  .stat .v{font-size:18px;font-weight:700;margin-top:4px}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{text-align:left;padding:8px 10px;border-bottom:1px solid #1B3054;vertical-align:top}
  th{color:var(--muted);font-size:11px;text-transform:uppercase;letter-spacing:.05em}
  code{font-family:Consolas,monospace;font-size:12px;color:#D7E2F0;word-break:break-all}
  .badge{display:inline-block;padding:2px 8px;border-radius:4px;font-size:11px;font-weight:700}
  .badge.ok{background:rgba(46,204,113,.16);color:var(--ok);border:1px solid rgba(46,204,113,.4)}
  .badge.stock{background:rgba(158,177,203,.12);color:var(--muted);border:1px solid #35527E}
  .badge.warn{background:rgba(245,158,11,.16);color:var(--warn);border:1px solid rgba(245,158,11,.4)}
  .badge.info{background:rgba(96,165,250,.16);color:var(--blue);border:1px solid rgba(96,165,250,.4)}
  footer{margin-top:20px;color:var(--muted);font-size:12px}
</style>
</head>
<body>
<main>
  <h1>Reclaim11 SRE Audit Report</h1>
  <p class="muted">Host: <strong>$hostName</strong> &middot; OS Pin: <code>$osPin</code> &middot; Captured: <code>$at</code> &middot; Read-only (<code>mutate=false</code>)</p>
  <div class="grid">
    <div class="stat"><div class="k">Anti-OEM / QoL v2</div><div class="v">$($Snapshot.summary.qol_applied) / $($Snapshot.summary.qol_total)</div></div>
    <div class="stat"><div class="k">Latency Profile</div><div class="v">$($Snapshot.summary.latency_applied) / $($Snapshot.summary.latency_total)</div></div>
    <div class="stat"><div class="k">Firewall Guard</div><div class="v"><span class="badge $fwClass">$fwText</span></div></div>
    <div class="stat"><div class="k">Secure Boot / WinPE</div><div class="v">$sbText / $peText</div></div>
    <div class="stat"><div class="k">Reversible Backups</div><div class="v">$($Snapshot.summary.backups_total) receipt(s)</div></div>
  </div>
  $diffSection
  <section class="card">
    <h2>Anti-OEM &amp; Windows 11 QoL v2 Compliance</h2>
    <table><thead><tr><th>Key</th><th>Registry Path</th><th>Current</th><th>Target</th><th>Status</th></tr></thead><tbody>
$($qolRows.ToString())
    </tbody></table>
  </section>
  <section class="card">
    <h2>Latency &amp; Input Profile</h2>
    <table><thead><tr><th>Setting</th><th>Current</th><th>Target</th><th>Status</th></tr></thead><tbody>
$($latRows.ToString())
    </tbody></table>
  </section>
  <section class="card">
    <h2>Physical Network Adapters (TCP &amp; DNS)</h2>
    <table><thead><tr><th>Adapter</th><th>Interface GUID</th><th>Static DNS</th><th>TcpAckFrequency</th><th>TCPNoDelay</th></tr></thead><tbody>
$($netRows.ToString())
    </tbody></table>
  </section>
  <footer>Integrity SHA-256 (canonical JSON): <code>$sha</code></footer>
</main>
</body>
</html>
"@
}

function Export-Reclaim11AuditReport {
    param(
        [string]$Root = "",
        [string]$OutDir = "",
        [string]$BaselinePath = "",
        [switch]$SaveBaseline
    )
    if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Get-Reclaim11Root }
    if ([string]::IsNullOrWhiteSpace($OutDir)) {
        $OutDir = Join-Path $env:SystemDrive.TrimEnd("\") "reclaim11\audit"
    }
    if (-not (Test-Path -LiteralPath $OutDir)) {
        $null = [System.IO.Directory]::CreateDirectory($OutDir)
    }
    $snap = Get-Reclaim11AuditSnapshot -Root $Root
    $diff = $null
    $defaultBaseline = Join-Path $OutDir "baseline.json"
    $baseFile = if (-not [string]::IsNullOrWhiteSpace($BaselinePath)) { $BaselinePath }
                elseif (-not $SaveBaseline -and (Test-Path -LiteralPath $defaultBaseline)) { $defaultBaseline }
                else { "" }
    if ($baseFile -and (Test-Path -LiteralPath $baseFile)) {
        $beforeRaw = Get-Content -LiteralPath $baseFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $before = if ($beforeRaw.PSObject.Properties["snapshot"]) { $beforeRaw.snapshot } else { $beforeRaw }
        $diff = Compare-Reclaim11AuditSnapshots -Before $before -After $snap
    }

    $stamp = [datetime]::UtcNow.ToString("yyyyMMddTHHmmssZ")
    $jsonPath = Join-Path $OutDir ("reclaim11-audit-{0}.json" -f $stamp)
    $htmlPath = Join-Path $OutDir ("reclaim11-audit-{0}.html" -f $stamp)
    $bundle = [pscustomobject]@{
        snapshot = $snap
        diff     = $diff
    }
    ($bundle | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $jsonPath -Encoding UTF8
    $html = ConvertTo-Reclaim11AuditHtml -Snapshot $snap -Diff $diff
    Set-Content -LiteralPath $htmlPath -Value $html -Encoding UTF8

    if ($SaveBaseline -or -not (Test-Path -LiteralPath $defaultBaseline)) {
        ($snap | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $defaultBaseline -Encoding UTF8
    }

    [pscustomobject]@{
        mutate        = $false
        json_path     = $jsonPath
        html_path     = $htmlPath
        baseline_path = $defaultBaseline
        sha256        = [string]$snap.sha256
        qol_applied   = [int]$snap.summary.qol_applied
        qol_total     = [int]$snap.summary.qol_total
        change_count  = $(if ($diff) { [int]$diff.change_count } else { 0 })
    }
}

if ($MyInvocation.InvocationName -ne ".") {
    if ($BeforeJson -and $AfterJson) {
        $b = Get-Content -LiteralPath $BeforeJson -Raw -Encoding UTF8 | ConvertFrom-Json
        $a = Get-Content -LiteralPath $AfterJson -Raw -Encoding UTF8 | ConvertFrom-Json
        $bSnap = if ($b.PSObject.Properties["snapshot"]) { $b.snapshot } else { $b }
        $aSnap = if ($a.PSObject.Properties["snapshot"]) { $a.snapshot } else { $a }
        $d = Compare-Reclaim11AuditSnapshots -Before $bSnap -After $aSnap
        $d | ConvertTo-Json -Depth 8
        return
    }
    $res = Export-Reclaim11AuditReport -OutDir $OutDir -BaselinePath $BeforeJson -SaveBaseline:$SaveBaseline
    $res | ConvertTo-Json -Depth 6
}
