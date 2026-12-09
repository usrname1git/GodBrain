// Systems & Script University curriculum: 47 progressive native engineering courses
// (39 core L1-L13 across PowerShell 7, C++17 /W4 /WX, Rust 2021 + 8 L14 C++ Specialist ASan courses).
// Every course runs dual-split (practice + transfer) deterministic tests in an isolated temp dir.

import { POWERSHELL_ADVANCED_COURSES } from './systems-tracks-ps.mjs';
import { CPP_ADVANCED_COURSES } from './systems-tracks-cpp.mjs';
import { RUST_ADVANCED_COURSES } from './systems-tracks-rust.mjs';
import { SYSTEMS_CAPSTONE_COURSES } from './systems-capstones.mjs';
import { CPP_SPECIALIST_COURSES } from './systems-specialist-cpp.mjs';

export const SYSTEMS_PROGRAM = {
  id: 'systems-script-university-v1',
  title: 'Systems & Script University',
  tracks: ['powershell', 'cpp', 'rust'],
};

const CORE_SYSTEMS_COURSES = [
  // ======================== TRACK 1: POWERSHELL 7 ========================
  {
    id: 'ps-kv-config-parser-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 1,
    title: 'Strict KV config parser with comment & escape handling',
    fileName: 'solution.ps1',
    prerequisites: [],
    brief: [
      'Write a PowerShell 7 script defining `function Parse-StrictConfig { param([string]$Text) }` that runs cleanly under `Set-StrictMode -Version Latest`.',
      'Rules:',
      '- Ignore blank lines and lines whose first non-whitespace character is `#` or `;`.',
      '- Each active line must have `key = value` (split on the FIRST `=`). Trim whitespace around `key` and unquoted `value`.',
      '- Keys must match `^[A-Za-z0-9_.-]+$`. Reject invalid or empty keys by throwing.',
      '- Reject duplicate keys (case-insensitive) by throwing.',
      '- If `value` starts and ends with double quotes `"..."`, unquote it and decode `\\n`, `\\t`, `\\"`, and `\\\\`. An unclosed quote must throw.',
      '- Return an `[ordered]@{}` hashtable preserving insertion order.',
    ].join('\n'),
    reference: `function Parse-StrictConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory = $false)][AllowEmptyString()][string]$Text = '')
    Set-StrictMode -Version Latest
    $result = [ordered]@{}
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $lines = $Text -split "\`r?\`n"
    foreach ($raw in $lines) {
        $line = $raw.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        $eq = $line.IndexOf('=')
        if ($eq -lt 1) { throw "Malformed config line: $line" }
        $key = $line.Substring(0, $eq).Trim()
        if ($key -notmatch '^[A-Za-z0-9_.-]+$') { throw "Invalid config key: $key" }
        if (-not $seen.Add($key)) { throw "Duplicate config key: $key" }
        $val = $line.Substring($eq + 1).Trim()
        if ($val.StartsWith('"')) {
            if ($val.Length -lt 2 -or -not $val.EndsWith('"')) { throw "Unclosed quote for key: $key" }
            $inner = $val.Substring(1, $val.Length - 2)
            $sb = [System.Text.StringBuilder]::new()
            for ($i = 0; $i -lt $inner.Length; $i++) {
                $ch = $inner[$i]
                if ($ch -eq '\\' -and ($i + 1) -lt $inner.Length) {
                    $i++
                    switch ($inner[$i]) {
                        'n'  { [void]$sb.Append("\`n") }
                        't'  { [void]$sb.Append("\`t") }
                        '"'  { [void]$sb.Append('"') }
                        '\\' { [void]$sb.Append('\\') }
                        default { throw "Unknown escape sequence for key: $key" }
                    }
                } elseif ($ch -eq '"') {
                    throw "Unescaped quote in value for key: $key"
                } else {
                    [void]$sb.Append($ch)
                }
            }
            $val = $sb.ToString()
        }
        $result[$key] = $val
    }
    return $result
}
`,
    harness(seed, nonce = String(seed)) {
      const k1 = seed === 1 ? 'host_name' : 'node.id';
      const v1 = seed === 1 ? 'M1ABRAMS' : 'APEX-02';
      const k2 = seed === 1 ? 'banner' : 'motd';
      const v2Raw = seed === 1 ? '"line1\\n\\t\\"ok\\"\\\\end"' : '"alpha\\tbeta\\n\\"v2\\"\\\\done"';
      const v2Exp = seed === 1 ? 'line1`n`t`"ok`"\\end' : 'alpha`tbeta`n`"v2`"\\done';
      const k3 = seed === 1 ? 'expr' : 'formula';
      const v3 = seed === 1 ? 'a=b=c' : 'x=1=2';
      return `
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'solution.ps1')

$inputText = @"
# comment line
; semicolon comment

  ${k1} = ${v1}
  ${k2} = ${v2Raw}
  ${k3} = ${v3}
"@
$cfg = Parse-StrictConfig -Text $inputText
if ($cfg.Count -ne 3) { throw "Expected 3 keys, got $($cfg.Count)" }
if ($cfg['${k1}'] -cne '${v1}') { throw "Mismatch on ${k1}: $($cfg['${k1}'])" }
if ($cfg['${k2}'] -cne "${v2Exp}") { throw "Mismatch on ${k2}" }
if ($cfg['${k3}'] -cne '${v3}') { throw "Mismatch on ${k3}: $($cfg['${k3}'])" }
$keys = @($cfg.Keys)
if ($keys[0] -cne '${k1}' -or $keys[2] -cne '${k3}') { throw "Insertion order not preserved" }

$dupThrew = $false
try { [void](Parse-StrictConfig -Text "alpha = 1\`nALPHA = 2") } catch { $dupThrew = $true }
if (-not $dupThrew) { throw "Duplicate case-insensitive key did not throw" }

$badKeyThrew = $false
try { [void](Parse-StrictConfig -Text "bad key = 1") } catch { $badKeyThrew = $true }
if (-not $badKeyThrew) { throw "Invalid key did not throw" }

$unclosedThrew = $false
try { [void](Parse-StrictConfig -Text 'a = "unterminated') } catch { $unclosedThrew = $true }
if (-not $unclosedThrew) { throw "Unclosed quote did not throw" }

Write-Output "PASS:${nonce}"
`;
    },
  },
  {
    id: 'ps-latency-percentiles-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 2,
    title: 'Frametime & latency percentile analyzer (P50/P95/P99/P99.9)',
    fileName: 'solution.ps1',
    prerequisites: ['ps-kv-config-parser-v1'],
    brief: [
      'Write a PowerShell 7 script defining `function Measure-LatencyLog { param([string[]]$Lines) }` under `Set-StrictMode -Version Latest`.',
      'Input lines have CSV fields `timestamp,stage,ms` (optional header row `timestamp,stage,ms`, blank lines, or malformed lines with non-numeric/negative `ms` must be skipped and counted in `Skipped`).',
      'Use nearest-rank percentile: index = `[math]::Ceiling($p * $n) - 1` (0-based, clamped to `[0, $n-1]`) on sorted ascending values.',
      'Return a `[pscustomobject]` with properties: `Count`, `Skipped`, `AvgMs` (rounded 2 decimals), `P50Ms`, `P95Ms`, `P99Ms`, `MaxMs`, and `ByStage` (an `[ordered]@{}` mapping sorted stage name -> `[pscustomobject]@{ Count; AvgMs; P95Ms; MaxMs }`).',
      'If no valid samples exist, throw an error.',
    ].join('\n'),
    reference: `function Measure-LatencyLog {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    Set-StrictMode -Version Latest
    $all = [System.Collections.Generic.List[double]]::new()
    $byStageRaw = @{}
    $skipped = 0
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { $skipped++; continue }
        $t = $line.Trim()
        if ($t -match '^(?i)timestamp\s*,\s*stage\s*,\s*ms$') { continue }
        $parts = $t.Split(',')
        if ($parts.Count -ne 3) { $skipped++; continue }
        $stage = $parts[1].Trim()
        if ($stage.Length -eq 0) { $skipped++; continue }
        $val = 0.0
        $ok = [double]::TryParse($parts[2].Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$val)
        if (-not $ok -or [double]::IsNaN($val) -or [double]::IsInfinity($val) -or $val -lt 0) { $skipped++; continue }
        $all.Add($val)
        if (-not $byStageRaw.ContainsKey($stage)) {
            $byStageRaw[$stage] = [System.Collections.Generic.List[double]]::new()
        }
        $byStageRaw[$stage].Add($val)
    }
    if ($all.Count -eq 0) { throw "No valid latency samples found." }

    $pct = {
        param([double[]]$Sorted, [double]$P)
        $idx = [int][math]::Ceiling($P * $Sorted.Length) - 1
        if ($idx -lt 0) { $idx = 0 }
        if ($idx -ge $Sorted.Length) { $idx = $Sorted.Length - 1 }
        return [math]::Round($Sorted[$idx], 2)
    }

    $sortedAll = $all.ToArray()
    [Array]::Sort($sortedAll)
    $sum = 0.0
    foreach ($v in $sortedAll) { $sum += $v }

    $byStage = [ordered]@{}
    foreach ($k in ($byStageRaw.Keys | Sort-Object)) {
        $arr = $byStageRaw[$k].ToArray()
        [Array]::Sort($arr)
        $s = 0.0
        foreach ($v in $arr) { $s += $v }
        $byStage[$k] = [pscustomobject]@{
            Count = $arr.Length
            AvgMs = [math]::Round($s / $arr.Length, 2)
            P95Ms = & $pct $arr 0.95
            MaxMs = [math]::Round($arr[$arr.Length - 1], 2)
        }
    }

    return [pscustomobject]@{
        Count   = $sortedAll.Length
        Skipped = $skipped
        AvgMs   = [math]::Round($sum / $sortedAll.Length, 2)
        P50Ms   = & $pct $sortedAll 0.50
        P95Ms   = & $pct $sortedAll 0.95
        P99Ms   = & $pct $sortedAll 0.99
        MaxMs   = [math]::Round($sortedAll[$sortedAll.Length - 1], 2)
        ByStage = $byStage
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const mult = seed === 1 ? 1 : 2;
      return `
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'solution.ps1')

$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('timestamp,stage,ms')
$lines.Add('')
$lines.Add('bad,row')
$lines.Add('2026-12-07,render,-1.5')
$lines.Add('2026-12-07,render,notanumber')
for ($i = 1; $i -le 100; $i++) {
    $stage = if ($i % 2 -eq 0) { 'render' } else { 'sim' }
    $v = $i * ${mult}
    $lines.Add("2026-12-07T00:00:00Z,$stage,$v")
}
$r = Measure-LatencyLog -Lines $lines.ToArray()
if ($r.Count -ne 100) { throw "Expected Count=100, got $($r.Count)" }
if ($r.Skipped -ne 4) { throw "Expected Skipped=4, got $($r.Skipped)" }
if ($r.P50Ms -ne (50 * ${mult})) { throw "Expected P50=$(50 * ${mult}), got $($r.P50Ms)" }
if ($r.P95Ms -ne (95 * ${mult})) { throw "Expected P95=$(95 * ${mult}), got $($r.P95Ms)" }
if ($r.P99Ms -ne (99 * ${mult})) { throw "Expected P99=$(99 * ${mult}), got $($r.P99Ms)" }
if ($r.MaxMs -ne (100 * ${mult})) { throw "Expected Max=$(100 * ${mult}), got $($r.MaxMs)" }
if ($r.ByStage['render'].Count -ne 50 -or $r.ByStage['sim'].Count -ne 50) { throw "ByStage counts wrong" }

$emptyThrew = $false
try { [void](Measure-LatencyLog -Lines @('timestamp,stage,ms', 'bad')) } catch { $emptyThrew = $true }
if (-not $emptyThrew) { throw "Empty valid set did not throw" }

Write-Output "PASS:${nonce}"
`;
    },
  },
  {
    id: 'ps-crash-latch-fsm-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 3,
    title: 'Durable watchdog crash-latch & backoff state machine',
    fileName: 'solution.ps1',
    prerequisites: ['ps-latency-percentiles-v1'],
    brief: [
      'Write a PowerShell 7 script defining `function Step-WatchdogState { param([hashtable]$State, [string]$Event, [long]$NowUnixSec) }` under `Set-StrictMode -Version Latest`.',
      'Pure deterministic state transition (do NOT mutate `$State` in place; return a new hashtable with keys: `ConsecutiveFailures`, `Latched`, `CudaLatched`, `NextRetrySec`, `LastStartSec`, `Reason`).',
      'Rules:',
      '- Events: `worker_loss`, `cuda_ima`, `stable_tick`, `operator_reset`, `cs2_pause`.',
      '- `cuda_ima`: sets `CudaLatched = $true`, `Latched = $true`, `Reason = "cuda_ima"`, `NextRetrySec = 0`. Never auto-clears on `stable_tick`.',
      '- `worker_loss`: increments `ConsecutiveFailures`. Backoff = `min(960, 60 * 2^(ConsecutiveFailures - 1))` seconds (`NextRetrySec = $NowUnixSec + backoff`). If `ConsecutiveFailures >= 10`, sets `Latched = $true`, `Reason = "max_worker_losses"`.',
      '- `stable_tick`: if `CudaLatched` is `$true`, keep latched. Otherwise if `LastStartSec -gt 0` and `($NowUnixSec - $LastStartSec) -ge 120`, reset `ConsecutiveFailures = 0`, `Latched = $false`, `NextRetrySec = 0`, `Reason = "healthy"`.',
      '- `cs2_pause`: sets `Reason = "cs2_pause"` without resetting latches or failure count.',
      '- `operator_reset`: clears `ConsecutiveFailures = 0`, `Latched = $false`, `CudaLatched = $false`, `NextRetrySec = 0`, `Reason = "operator_reset"`.',
      '- Unknown event must throw.',
    ].join('\n'),
    reference: `function Step-WatchdogState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][hashtable]$State,
        [Parameter(Mandatory = $true)][string]$Event,
        [Parameter(Mandatory = $true)][long]$NowUnixSec
    )
    Set-StrictMode -Version Latest
    $next = @{
        ConsecutiveFailures = if ($State.ContainsKey('ConsecutiveFailures')) { [int]$State.ConsecutiveFailures } else { 0 }
        Latched             = if ($State.ContainsKey('Latched')) { [bool]$State.Latched } else { $false }
        CudaLatched         = if ($State.ContainsKey('CudaLatched')) { [bool]$State.CudaLatched } else { $false }
        NextRetrySec        = if ($State.ContainsKey('NextRetrySec')) { [long]$State.NextRetrySec } else { 0L }
        LastStartSec        = if ($State.ContainsKey('LastStartSec')) { [long]$State.LastStartSec } else { 0L }
        Reason              = if ($State.ContainsKey('Reason')) { [string]$State.Reason } else { '' }
    }
    switch ($Event) {
        'cuda_ima' {
            $next.CudaLatched = $true
            $next.Latched = $true
            $next.NextRetrySec = 0L
            $next.Reason = 'cuda_ima'
        }
        'worker_loss' {
            $next.ConsecutiveFailures++
            $shift = [math]::Min(4, $next.ConsecutiveFailures - 1)
            $backoff = [long][math]::Min(960, 60 * [math]::Pow(2, $shift))
            $next.NextRetrySec = $NowUnixSec + $backoff
            if ($next.ConsecutiveFailures -ge 10) {
                $next.Latched = $true
                $next.Reason = 'max_worker_losses'
            } else {
                $next.Reason = 'worker_loss'
            }
        }
        'stable_tick' {
            if (-not $next.CudaLatched -and $next.LastStartSec -gt 0 -and ($NowUnixSec - $next.LastStartSec) -ge 120) {
                $next.ConsecutiveFailures = 0
                $next.Latched = $false
                $next.NextRetrySec = 0L
                $next.Reason = 'healthy'
            }
        }
        'cs2_pause' {
            $next.Reason = 'cs2_pause'
        }
        'operator_reset' {
            $next.ConsecutiveFailures = 0
            $next.Latched = $false
            $next.CudaLatched = $false
            $next.NextRetrySec = 0L
            $next.Reason = 'operator_reset'
        }
        default {
            throw "Unknown watchdog event: $Event"
        }
    }
    return $next
}
`,
    harness(seed, nonce = String(seed)) {
      const t0 = seed === 1 ? 10000 : 50000;
      return `
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'solution.ps1')

$s0 = @{ ConsecutiveFailures = 0; Latched = $false; CudaLatched = $false; NextRetrySec = 0L; LastStartSec = ${t0}L; Reason = '' }
$s1 = Step-WatchdogState -State $s0 -Event 'worker_loss' -NowUnixSec (${t0} + 10)
if ($s0.ConsecutiveFailures -ne 0) { throw "Input state was mutated" }
if ($s1.ConsecutiveFailures -ne 1 -or $s1.NextRetrySec -ne (${t0} + 70)) { throw "Backoff 1 wrong" }

$s2 = Step-WatchdogState -State $s1 -Event 'worker_loss' -NowUnixSec (${t0} + 20)
if ($s2.NextRetrySec -ne (${t0} + 140)) { throw "Backoff 2 wrong" }

# Stable tick too early (<120s) must not clear failures
$early = Step-WatchdogState -State $s2 -Event 'stable_tick' -NowUnixSec (${t0} + 119)
if ($early.ConsecutiveFailures -ne 2) { throw "Cleared failures before 120s" }

# Stable tick >= 120s clears non-CUDA failures
$ok = Step-WatchdogState -State $s2 -Event 'stable_tick' -NowUnixSec (${t0} + 120)
if ($ok.ConsecutiveFailures -ne 0 -or $ok.Latched -ne $false -or $ok.Reason -cne 'healthy') { throw "Stable tick did not recover" }

# 10 consecutive losses latch
$cur = $s0
for ($i = 1; $i -le 10; $i++) {
    $cur = Step-WatchdogState -State $cur -Event 'worker_loss' -NowUnixSec (${t0} + $i)
}
if (-not $cur.Latched -or $cur.Reason -cne 'max_worker_losses') { throw "10th loss did not latch" }
if (($cur.NextRetrySec - (${t0} + 10)) -ne 960) { throw "Backoff cap != 960" }

# CUDA latch must survive stable_tick and cs2_pause, cleared only by operator_reset
$cu = Step-WatchdogState -State $s0 -Event 'cuda_ima' -NowUnixSec (${t0} + 5)
$cu2 = Step-WatchdogState -State $cu -Event 'stable_tick' -NowUnixSec (${t0} + 500)
if (-not $cu2.CudaLatched -or -not $cu2.Latched) { throw "CUDA latch cleared by stable_tick" }
$cu3 = Step-WatchdogState -State $cu2 -Event 'cs2_pause' -NowUnixSec (${t0} + 505)
if (-not $cu3.CudaLatched -or $cu3.Reason -cne 'cs2_pause') { throw "cs2_pause broke CUDA latch" }
$cu4 = Step-WatchdogState -State $cu3 -Event 'operator_reset' -NowUnixSec (${t0} + 510)
if ($cu4.CudaLatched -or $cu4.Latched -or $cu4.ConsecutiveFailures -ne 0) { throw "operator_reset failed" }

$badThrew = $false
try { [void](Step-WatchdogState -State $s0 -Event 'bogus' -NowUnixSec ${t0}) } catch { $badThrew = $true }
if (-not $badThrew) { throw "Unknown event did not throw" }

Write-Output "PASS:${nonce}"
`;
    },
  },
  {
    id: 'ps-transactional-patch-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 4,
    title: 'Hash-bound transactional text patcher with rollback',
    fileName: 'solution.ps1',
    prerequisites: ['ps-crash-latch-fsm-v1'],
    brief: [
      'Write a PowerShell 7 script defining `function Invoke-TransactionalPatch { param([string]$Path, [string]$ExpectedSha256, [string]$OldText, [string]$NewText, [scriptblock]$Verifier) }` under `Set-StrictMode -Version Latest`.',
      'Rules:',
      '- Compute lowercase hex SHA-256 of exact original file bytes. If it does not match `$ExpectedSha256` (case-insensitive), fail closed (`@{ Ok = $false; Reason = "hash_mismatch" }`) without touching the file.',
      '- `$OldText` must appear EXACTLY ONCE in the UTF-8 file text. If 0 occurrences -> `not_found`, if >1 -> `ambiguous`, without modifying the file.',
      '- Write the patched bytes, then invoke `& $Verifier $Path`.',
      '- If `$Verifier` returns `$true` (and does not throw), return `@{ Ok = $true; Reason = "verified"; BeforeSha256 = ...; AfterSha256 = ... }`.',
      '- If `$Verifier` is `$null`, returns non-true, or throws: restore the exact original bytes and return `@{ Ok = $false; Reason = "rolled_back" }`.',
    ].join('\n'),
    reference: `function Invoke-TransactionalPatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256,
        [Parameter(Mandatory = $true)][string]$OldText,
        [Parameter(Mandatory = $true)][string]$NewText,
        [scriptblock]$Verifier
    )
    Set-StrictMode -Version Latest
    $getHex = {
        param([byte[]]$Bytes)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant()
        } finally {
            $sha.Dispose()
        }
    }
    $origBytes = [IO.File]::ReadAllBytes($Path)
    $beforeHash = & $getHex $origBytes
    if ($beforeHash -ne $ExpectedSha256.Trim().ToLowerInvariant()) {
        return @{ Ok = $false; Reason = 'hash_mismatch'; BeforeSha256 = $beforeHash; AfterSha256 = $beforeHash }
    }
    $enc = [Text.UTF8Encoding]::new($false)
    $content = $enc.GetString($origBytes)
    $first = $content.IndexOf($OldText, [StringComparison]::Ordinal)
    if ($first -lt 0) {
        return @{ Ok = $false; Reason = 'not_found'; BeforeSha256 = $beforeHash; AfterSha256 = $beforeHash }
    }
    if ($content.IndexOf($OldText, $first + 1, [StringComparison]::Ordinal) -ge 0) {
        return @{ Ok = $false; Reason = 'ambiguous'; BeforeSha256 = $beforeHash; AfterSha256 = $beforeHash }
    }
    $patched = $content.Substring(0, $first) + $NewText + $content.Substring($first + $OldText.Length)
    $newBytes = $enc.GetBytes($patched)
    [IO.File]::WriteAllBytes($Path, $newBytes)
    $verified = $false
    if ($null -ne $Verifier) {
        try {
            $res = & $Verifier $Path
            $verified = ($res -is [bool] -and $res -eq $true)
        } catch {
            $verified = $false
        }
    }
    if (-not $verified) {
        [IO.File]::WriteAllBytes($Path, $origBytes)
        return @{ Ok = $false; Reason = 'rolled_back'; BeforeSha256 = $beforeHash; AfterSha256 = $beforeHash }
    }
    $afterHash = & $getHex $newBytes
    return @{ Ok = $true; Reason = 'verified'; BeforeSha256 = $beforeHash; AfterSha256 = $afterHash }
}
`,
    harness(seed, nonce = String(seed)) {
      const token = seed === 1 ? 'ALPHA_VAL=10' : 'BETA_VAL=42';
      const repl = seed === 1 ? 'ALPHA_VAL=99' : 'BETA_VAL=77';
      return `
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'solution.ps1')

$target = Join-Path $PSScriptRoot 'sample.cfg'
[IO.File]::WriteAllText($target, "header=1\`n${token}\`nfooter=2\`n", [Text.UTF8Encoding]::new($false))
$sha = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()

# 1. Wrong hash fails closed
$rBad = Invoke-TransactionalPatch -Path $target -ExpectedSha256 ('0' * 64) -OldText '${token}' -NewText '${repl}' -Verifier { param($p) $true }
if ($rBad.Ok -or $rBad.Reason -cne 'hash_mismatch') { throw "Wrong hash not rejected" }

# 2. Failed verifier rolls back exact bytes
$rFail = Invoke-TransactionalPatch -Path $target -ExpectedSha256 $sha -OldText '${token}' -NewText '${repl}' -Verifier { param($p) $false }
if ($rFail.Ok -or $rFail.Reason -cne 'rolled_back') { throw "Failed verifier did not roll back" }
if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -cne $sha) { throw "Original bytes not restored on fail" }

# 3. Missing verifier fails closed and rolls back
$rNull = Invoke-TransactionalPatch -Path $target -ExpectedSha256 $sha -OldText '${token}' -NewText '${repl}' -Verifier $null
if ($rNull.Ok -or $rNull.Reason -cne 'rolled_back') { throw "Null verifier did not fail closed" }

# 4. Passing verifier commits
$rOk = Invoke-TransactionalPatch -Path $target -ExpectedSha256 $sha -OldText '${token}' -NewText '${repl}' -Verifier { param($p) (Get-Content -LiteralPath $p -Raw).Contains('${repl}') }
if (-not $rOk.Ok -or $rOk.Reason -cne 'verified' -or $rOk.BeforeSha256 -cne $sha -or $rOk.AfterSha256 -ceq $sha) { throw "Valid patch failed" }

# 5. Ambiguous match rejected
$amb = Join-Path $PSScriptRoot 'amb.cfg'
[IO.File]::WriteAllText($amb, "dup\`ndup\`n", [Text.UTF8Encoding]::new($false))
$ambSha = (Get-FileHash -LiteralPath $amb -Algorithm SHA256).Hash.ToLowerInvariant()
$rAmb = Invoke-TransactionalPatch -Path $amb -ExpectedSha256 $ambSha -OldText 'dup' -NewText 'one' -Verifier { param($p) $true }
if ($rAmb.Ok -or $rAmb.Reason -cne 'ambiguous') { throw "Ambiguous match not rejected" }

Write-Output "PASS:${nonce}"
`;
    },
  },

  // ======================== TRACK 2: C++17 (/W4 /WX) ========================
  {
    id: 'cpp-utf8-safe-clip-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 1,
    title: 'UTF-8 boundary-safe context budget clipper',
    fileName: 'solution.hpp',
    prerequisites: [],
    brief: [
      'Write a header-only C++17 file `solution.hpp` (must compile with MSVC `/std:c++17 /EHsc /W4 /WX` — zero warnings).',
      'Implement `std::string clip_utf8_budget(const std::string& text, size_t max_bytes, const std::string& marker = " [clipped]")`.',
      'Rules:',
      '- If `text.size() <= max_bytes`, return `text` unchanged.',
      '- If `max_bytes <= marker.size()`, return a valid UTF-8 prefix of `marker` of at most `max_bytes` bytes (never splitting a multi-byte UTF-8 character).',
      '- Otherwise, take the longest valid UTF-8 prefix of `text` whose byte length is `<= max_bytes - marker.size()`, and append `marker`.',
      '- Never cut in the middle of a 2-, 3-, or 4-byte UTF-8 sequence. Output length must always be `<= max_bytes`.',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <string>

inline size_t utf8_valid_prefix_len(const std::string& s, size_t limit) {
    if (limit >= s.size()) return s.size();
    size_t pos = 0;
    while (pos < limit) {
        const unsigned char b = static_cast<unsigned char>(s[pos]);
        size_t step = 1;
        if (b < 0x80u) {
            step = 1;
        } else if ((b & 0xE0u) == 0xC0u) {
            step = 2;
        } else if ((b & 0xF0u) == 0xE0u) {
            step = 3;
        } else if ((b & 0xF8u) == 0xF0u) {
            step = 4;
        } else {
            break;
        }
        if (pos + step > limit || pos + step > s.size()) break;
        bool valid = true;
        for (size_t i = 1; i < step; ++i) {
            if ((static_cast<unsigned char>(s[pos + i]) & 0xC0u) != 0x80u) {
                valid = false;
                break;
            }
        }
        if (!valid) break;
        pos += step;
    }
    return pos;
}

inline std::string clip_utf8_budget(
    const std::string& text,
    size_t max_bytes,
    const std::string& marker = " [clipped]") {
    if (text.size() <= max_bytes) return text;
    if (max_bytes <= marker.size()) {
        return marker.substr(0, utf8_valid_prefix_len(marker, max_bytes));
    }
    const size_t keep = utf8_valid_prefix_len(text, max_bytes - marker.size());
    return text.substr(0, keep) + marker;
}
`,
    harness(seed, nonce = String(seed)) {
      const marker = seed === 1 ? ' [cut]' : '...';
      return `#include "solution.hpp"
#include <iostream>
#include <string>

static bool is_valid_utf8(const std::string& s) {
    size_t i = 0;
    while (i < s.size()) {
        unsigned char b = static_cast<unsigned char>(s[i]);
        size_t len = 1;
        if (b < 0x80u) len = 1;
        else if ((b & 0xE0u) == 0xC0u) len = 2;
        else if ((b & 0xF0u) == 0xE0u) len = 3;
        else if ((b & 0xF8u) == 0xF0u) len = 4;
        else return false;
        if (i + len > s.size()) return false;
        for (size_t k = 1; k < len; ++k) {
            if ((static_cast<unsigned char>(s[i + k]) & 0xC0u) != 0x80u) return false;
        }
        i += len;
    }
    return true;
}

int main() {
    auto check = [](bool ok, const char* msg) {
        if (!ok) { std::cerr << "FAIL: " << msg << "\\n"; return false; }
        return true;
    };
    bool ok = true;
    const std::string m = "${marker}";
    // Mix of 1-byte ASCII, 2-byte Swedish, 3-byte box-drawing, 4-byte emoji, plus trailing bytes
    const std::string sample = "AB\\xc3\\xa5\\xc3\\xa4\\xe2\\x94\\x80\\xe2\\x94\\x80\\xf0\\x9f\\xa7\\xa0XYZ_TRAILING_TEXT";
    ok &= check(clip_utf8_budget(sample, sample.size(), m) == sample, "exact fit unchanged");
    ok &= check(clip_utf8_budget(sample, sample.size() + 5, m) == sample, "larger budget unchanged");
    for (size_t b = 0; b <= sample.size(); ++b) {
        const std::string out = clip_utf8_budget(sample, b, m);
        ok &= check(out.size() <= b, "exceeded byte budget");
        ok &= check(is_valid_utf8(out), "produced invalid utf8");
        if (b >= m.size() && sample.size() > b) {
            ok &= check(out.size() >= m.size() && out.compare(out.size() - m.size(), m.size(), m) == 0, "missing marker");
        }
    }
    // Specifically verify cutting right inside 4-byte emoji drops the whole emoji
    const std::string emoji_cut = clip_utf8_budget(sample, 13 + m.size(), m);
    ok &= check(emoji_cut == std::string("AB\\xc3\\xa5\\xc3\\xa4\\xe2\\x94\\x80\\xe2\\x94\\x80") + m, "4-byte emoji boundary wrong");
    if (!ok) return 1;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },
  {
    id: 'cpp-ring-buffer-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 2,
    title: 'Fixed-capacity move-safe RingBuffer<T>',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-utf8-safe-clip-v1'],
    brief: [
      'Write a header-only C++17 file `solution.hpp` compiling cleanly under `/std:c++17 /EHsc /W4 /WX`.',
      'Implement `template <typename T> class RingBuffer` with:',
      '- `explicit RingBuffer(size_t capacity)` (throws `std::invalid_argument` if `capacity == 0`).',
      '- `size_t capacity() const`, `size_t size() const`, `bool empty() const`, `bool full() const`.',
      '- `void push_overwrite(T value)` — appends `value`; if full, overwrites the oldest element and advances head.',
      '- `bool try_push(T value)` — appends and returns `true` if not full; returns `false` without overwriting if full.',
      '- `std::optional<T> pop()` — removes and returns oldest element, or `std::nullopt` if empty.',
      '- `const T& at(size_t index) const` — 0 is oldest; throws `std::out_of_range` if `index >= size()`.',
      '- Must work with move-only types (like `std::unique_ptr<int>`).',
    ].join('\n'),
    reference: `#pragma once
#include <cstddef>
#include <optional>
#include <stdexcept>
#include <utility>
#include <vector>

template <typename T>
class RingBuffer {
public:
    explicit RingBuffer(size_t cap) : buf_(cap), cap_(cap) {
        if (cap == 0) throw std::invalid_argument("capacity must be > 0");
    }

    size_t capacity() const noexcept { return cap_; }
    size_t size() const noexcept { return count_; }
    bool empty() const noexcept { return count_ == 0; }
    bool full() const noexcept { return count_ == cap_; }

    void push_overwrite(T value) {
        const size_t tail = (head_ + count_) % cap_;
        buf_[tail] = std::move(value);
        if (count_ == cap_) {
            head_ = (head_ + 1) % cap_;
        } else {
            ++count_;
        }
    }

    bool try_push(T value) {
        if (count_ == cap_) return false;
        const size_t tail = (head_ + count_) % cap_;
        buf_[tail] = std::move(value);
        ++count_;
        return true;
    }

    std::optional<T> pop() {
        if (count_ == 0) return std::nullopt;
        std::optional<T> out(std::move(buf_[head_]));
        buf_[head_].reset();
        head_ = (head_ + 1) % cap_;
        --count_;
        return out;
    }

    const T& at(size_t index) const {
        if (index >= count_) throw std::out_of_range("index out of range");
        return *buf_[(head_ + index) % cap_];
    }

private:
    std::vector<std::optional<T>> buf_;
    size_t cap_ = 0;
    size_t head_ = 0;
    size_t count_ = 0;
};
`,
    harness(seed, nonce = String(seed)) {
      const cap = seed === 1 ? 3 : 4;
      return `#include "solution.hpp"
#include <iostream>
#include <memory>

int main() {
    auto check = [](bool ok, const char* msg) {
        if (!ok) { std::cerr << "FAIL: " << msg << "\\n"; return false; }
        return true;
    };
    bool ok = true;
    bool zero_threw = false;
    try { RingBuffer<int> z(0); } catch (const std::invalid_argument&) { zero_threw = true; }
    ok &= check(zero_threw, "zero cap did not throw");

    RingBuffer<int> rb(${cap});
    ok &= check(rb.empty() && !rb.full() && rb.capacity() == ${cap}, "init state");
    for (int i = 1; i <= ${cap}; ++i) ok &= check(rb.try_push(i * 10), "try_push");
    ok &= check(rb.full() && !rb.try_push(999), "full try_push should fail");
    rb.push_overwrite(777);
    ok &= check(rb.size() == ${cap} && rb.at(0) == 20 && rb.at(${cap} - 1) == 777, "overwrite wrap");
    auto p = rb.pop();
    ok &= check(p.has_value() && *p == 20 && rb.size() == ${cap} - 1, "pop oldest");

    bool oor = false;
    try { (void)rb.at(99); } catch (const std::out_of_range&) { oor = true; }
    ok &= check(oor, "at() out_of_range");

    // Move-only verification
    RingBuffer<std::unique_ptr<int>> mb(2);
    mb.push_overwrite(std::make_unique<int>(11));
    mb.push_overwrite(std::make_unique<int>(22));
    mb.push_overwrite(std::make_unique<int>(33));
    auto m1 = mb.pop();
    auto m2 = mb.pop();
    auto m3 = mb.pop();
    ok &= check(m1 && **m1 == 22 && m2 && **m2 == 33 && !m3.has_value(), "move-only pop");
    if (!ok) return 1;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },
  {
    id: 'cpp-http-request-parser-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 3,
    title: 'Strict fail-closed HTTP/1.1 request-line & header parser',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-ring-buffer-v1'],
    brief: [
      'Write a header-only C++17 file `solution.hpp` compiling cleanly under `/std:c++17 /EHsc /W4 /WX`.',
      'Define `struct ParsedHttpRequest { std::string method; std::string target; std::string version; std::map<std::string, std::string> headers; };` (header keys lowercased).',
      'Implement `bool parse_http_request(const std::string& raw, ParsedHttpRequest& out, std::string& error)`.',
      'Strict fail-closed security rules:',
      '- Require `\\r\\n\\r\\n` terminator and total header block `<= 8192` bytes.',
      '- Request line must have exactly 3 space-separated tokens: uppercase ASCII `method` (`GET`/`POST`/`HEAD`), `target` starting with `/` and containing no whitespace or `..` path traversal, and `version == "HTTP/1.1"`.',
      '- Reject any header line containing bare `\\r` or `\\n`, whitespace before `:`, empty header name, or duplicate `content-length` / `transfer-encoding` / `host` headers.',
      '- Reject requests that contain BOTH `content-length` and `transfer-encoding` (HTTP request smuggling).',
      '- Require a non-empty `host` header.',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cctype>
#include <map>
#include <string>

struct ParsedHttpRequest {
    std::string method;
    std::string target;
    std::string version;
    std::map<std::string, std::string> headers;
};

inline std::string http_trim_ows(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (s[a] == ' ' || s[a] == '\\t')) ++a;
    size_t b = s.size();
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\\t')) --b;
    return s.substr(a, b - a);
}

inline bool parse_http_request(const std::string& raw, ParsedHttpRequest& out, std::string& error) {
    out = {};
    error.clear();
    const size_t end = raw.find("\\r\\n\\r\\n");
    if (end == std::string::npos) { error = "missing header terminator"; return false; }
    if (end + 4 > 8192) { error = "header block too large"; return false; }
    const std::string block = raw.substr(0, end);
    const size_t first_crlf = block.find("\\r\\n");
    const std::string req_line = first_crlf == std::string::npos ? block : block.substr(0, first_crlf);
    if (req_line.find('\\r') != std::string::npos || req_line.find('\\n') != std::string::npos) {
        error = "bare control char in request line"; return false;
    }
    const size_t sp1 = req_line.find(' ');
    const size_t sp2 = sp1 == std::string::npos ? std::string::npos : req_line.find(' ', sp1 + 1);
    if (sp1 == std::string::npos || sp2 == std::string::npos || req_line.find(' ', sp2 + 1) != std::string::npos) {
        error = "malformed request line"; return false;
    }
    out.method = req_line.substr(0, sp1);
    out.target = req_line.substr(sp1 + 1, sp2 - sp1 - 1);
    out.version = req_line.substr(sp2 + 1);
    if (out.method != "GET" && out.method != "POST" && out.method != "HEAD") {
        error = "unsupported method"; return false;
    }
    if (out.target.empty() || out.target[0] != '/' || out.target.find("..") != std::string::npos) {
        error = "invalid target"; return false;
    }
    for (char ch : out.target) {
        if (std::isspace(static_cast<unsigned char>(ch))) { error = "whitespace in target"; return false; }
    }
    if (out.version != "HTTP/1.1") { error = "unsupported version"; return false; }

    size_t pos = first_crlf == std::string::npos ? block.size() : first_crlf + 2;
    while (pos < block.size()) {
        size_t next = block.find("\\r\\n", pos);
        const std::string line = next == std::string::npos ? block.substr(pos) : block.substr(pos, next - pos);
        pos = next == std::string::npos ? block.size() : next + 2;
        if (line.find('\\r') != std::string::npos || line.find('\\n') != std::string::npos) {
            error = "bare CR/LF in header"; return false;
        }
        const size_t colon = line.find(':');
        if (colon == std::string::npos || colon == 0) { error = "malformed header"; return false; }
        std::string name;
        for (size_t i = 0; i < colon; ++i) {
            const unsigned char c = static_cast<unsigned char>(line[i]);
            if (std::isspace(c) || c < 0x21u || c > 0x7Eu) { error = "invalid header name"; return false; }
            name.push_back(static_cast<char>(std::tolower(c)));
        }
        const std::string val = http_trim_ows(line.substr(colon + 1));
        if ((name == "host" || name == "content-length" || name == "transfer-encoding") &&
            out.headers.count(name)) {
            error = "duplicate sensitive header"; return false;
        }
        out.headers[name] = val;
    }
    if (!out.headers.count("host") || out.headers["host"].empty()) { error = "missing host"; return false; }
    if (out.headers.count("content-length") && out.headers.count("transfer-encoding")) {
        error = "smuggling: both content-length and transfer-encoding"; return false;
    }
    return true;
}
`,
    harness(seed, nonce = String(seed)) {
      const pathStr = seed === 1 ? '/api/status' : '/api/phone/status';
      return `#include "solution.hpp"
#include <iostream>

int main() {
    auto check = [](bool ok, const char* msg) {
        if (!ok) { std::cerr << "FAIL: " << msg << "\\n"; return false; }
        return true;
    };
    bool ok = true;
    ParsedHttpRequest req;
    std::string err;
    ok &= check(parse_http_request("GET ${pathStr} HTTP/1.1\\r\\nHost: 127.0.0.1:8085\\r\\nX-Test:  hello \\r\\n\\r\\n", req, err), "valid GET");
    ok &= check(req.method == "GET" && req.target == "${pathStr}" && req.headers["host"] == "127.0.0.1:8085" && req.headers["x-test"] == "hello", "parsed fields");

    ok &= check(!parse_http_request("GET /../etc/passwd HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n", req, err), "reject traversal");
    ok &= check(!parse_http_request("POST /api HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nContent-Length: 4\\r\\nTransfer-Encoding: chunked\\r\\n\\r\\n", req, err), "reject smuggling");
    ok &= check(!parse_http_request("GET /api HTTP/1.1\\r\\nHost : 127.0.0.1\\r\\n\\r\\n", req, err), "reject space before colon");
    ok &= check(!parse_http_request("GET /api HTTP/1.1\\r\\nX-Only: 1\\r\\n\\r\\n", req, err), "reject missing host");
    ok &= check(!parse_http_request("POST /api HTTP/1.1\\r\\nHost: x\\r\\nContent-Length: 1\\r\\nContent-Length: 2\\r\\n\\r\\n", req, err), "reject dup CL");
    if (!ok) return 1;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },
  {
    id: 'cpp-deterministic-ini-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 4,
    title: 'Strict sectioned INI parser with typed getters & error reporting',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-http-request-parser-v1'],
    brief: [
      'Write a header-only C++17 file `solution.hpp` compiling cleanly under `/std:c++17 /EHsc /W4 /WX`.',
      'Implement `class IniDoc` with:',
      '- `bool parse(const std::string& text, std::string& error)` — supports `[section]` headers (empty section `""` before any header), `#` / `;` full-line comments, `key = value` pairs. Reject malformed sections, duplicate keys in the same section, or missing `=`.',
      '- `std::optional<std::string> get_string(const std::string& section, const std::string& key) const`.',
      '- `std::optional<int64_t> get_int(const std::string& section, const std::string& key) const` (strict full-string base-10 integer; `"12abc"` returns `std::nullopt`).',
      '- `std::optional<bool> get_bool(const std::string& section, const std::string& key) const` (`true/1/on/yes` -> `true`; `false/0/off/no` -> `false`, case-insensitive; anything else -> `std::nullopt`).',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cctype>
#include <cstdint>
#include <map>
#include <optional>
#include <sstream>
#include <string>

class IniDoc {
public:
    bool parse(const std::string& text, std::string& error) {
        data_.clear();
        error.clear();
        std::istringstream iss(text);
        std::string raw;
        std::string section;
        size_t line_no = 0;
        while (std::getline(iss, raw)) {
            ++line_no;
            if (!raw.empty() && raw.back() == '\\r') raw.pop_back();
            const std::string line = trim(raw);
            if (line.empty() || line[0] == '#' || line[0] == ';') continue;
            if (line.front() == '[') {
                if (line.back() != ']' || line.size() < 3) {
                    error = "malformed section at line " + std::to_string(line_no);
                    return false;
                }
                section = trim(line.substr(1, line.size() - 2));
                if (section.empty()) {
                    error = "empty section at line " + std::to_string(line_no);
                    return false;
                }
                continue;
            }
            const size_t eq = line.find('=');
            if (eq == std::string::npos || eq == 0) {
                error = "missing '=' at line " + std::to_string(line_no);
                return false;
            }
            const std::string key = trim(line.substr(0, eq));
            const std::string val = trim(line.substr(eq + 1));
            if (key.empty()) {
                error = "empty key at line " + std::to_string(line_no);
                return false;
            }
            auto& sec = data_[section];
            if (sec.count(key)) {
                error = "duplicate key '" + key + "' in section '" + section + "'";
                return false;
            }
            sec[key] = val;
        }
        return true;
    }

    std::optional<std::string> get_string(const std::string& section, const std::string& key) const {
        auto sit = data_.find(section);
        if (sit == data_.end()) return std::nullopt;
        auto kit = sit->second.find(key);
        if (kit == sit->second.end()) return std::nullopt;
        return kit->second;
    }

    std::optional<int64_t> get_int(const std::string& section, const std::string& key) const {
        auto s = get_string(section, key);
        if (!s || s->empty()) return std::nullopt;
        size_t idx = 0;
        try {
            const long long v = std::stoll(*s, &idx, 10);
            if (idx != s->size()) return std::nullopt;
            return static_cast<int64_t>(v);
        } catch (...) {
            return std::nullopt;
        }
    }

    std::optional<bool> get_bool(const std::string& section, const std::string& key) const {
        auto s = get_string(section, key);
        if (!s) return std::nullopt;
        std::string low = *s;
        for (char& ch : low) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        if (low == "true" || low == "1" || low == "on" || low == "yes") return true;
        if (low == "false" || low == "0" || low == "off" || low == "no") return false;
        return std::nullopt;
    }

private:
    static std::string trim(const std::string& s) {
        size_t a = 0;
        while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
        size_t b = s.size();
        while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
        return s.substr(a, b - a);
    }

    std::map<std::string, std::map<std::string, std::string>> data_;
};
`,
    harness(seed, nonce = String(seed)) {
      const port = seed === 1 ? 8083 : 8888;
      return `#include "solution.hpp"
#include <iostream>

int main() {
    auto check = [](bool ok, const char* msg) {
        if (!ok) { std::cerr << "FAIL: " << msg << "\\n"; return false; }
        return true;
    };
    bool ok = true;
    IniDoc doc;
    std::string err;
    const std::string src =
        "# global\\n"
        "mode = direct\\n"
        "[server]\\n"
        "port = ${port}\\n"
        "bad_num = 12abc\\n"
        "enabled = YES\\n"
        "debug = off\\n";
    ok &= check(doc.parse(src, err), "parse valid ini");
    ok &= check(doc.get_string("", "mode") == std::optional<std::string>("direct"), "global key");
    ok &= check(doc.get_int("server", "port") == std::optional<int64_t>(${port}), "int parse");
    ok &= check(!doc.get_int("server", "bad_num").has_value(), "reject trailing garbage int");
    ok &= check(doc.get_bool("server", "enabled") == std::optional<bool>(true), "bool YES");
    ok &= check(doc.get_bool("server", "debug") == std::optional<bool>(false), "bool off");
    ok &= check(!doc.get_bool("server", "mode").has_value(), "non-bool returns nullopt");

    ok &= check(!doc.parse("[broken\\na=1\\n", err), "reject unclosed section");
    ok &= check(!doc.parse("[s]\\na=1\\na=2\\n", err), "reject duplicate key");
    if (!ok) return 1;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  // ======================== TRACK 3: RUST 2021 (-D warnings) ========================
  {
    id: 'rust-semver-matcher-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 1,
    title: 'Zero-panic SemVer parser & constraint matcher',
    fileName: 'solution.rs',
    prerequisites: [],
    brief: [
      'Write a Rust 2021 module `solution.rs` compiling with `rustc --edition=2021 -D warnings` (zero warnings, zero `unsafe`, zero panics on bad input).',
      'Define `#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)] pub struct SemVer { pub major: u64, pub minor: u64, pub patch: u64 }`.',
      'Implement:',
      '- `pub fn parse_semver(s: &str) -> Result<SemVer, String>` — strict `MAJOR.MINOR.PATCH` (optional leading `v`), digits only, reject leading zeros like `01` (except single `0`).',
      '- `pub fn matches_constraint(ver: SemVer, constraint: &str) -> Result<bool, String>` — supports `=X.Y.Z`, `>=X.Y.Z`, `>X.Y.Z`, `<=X.Y.Z`, `<X.Y.Z`, and caret `^X.Y.Z` (standard Cargo caret semantics: `^1.2.3` => `>=1.2.3 && <2.0.0`; `^0.2.3` => `>=0.2.3 && <0.3.0`; `^0.0.3` => `==0.0.3`).',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
}

fn parse_part(p: &str) -> Result<u64, String> {
    if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!("invalid numeric segment: {p}"));
    }
    if p.len() > 1 && p.starts_with('0') {
        return Err(format!("leading zero not allowed: {p}"));
    }
    p.parse::<u64>().map_err(|e| e.to_string())
}

pub fn parse_semver(s: &str) -> Result<SemVer, String> {
    let trimmed = s.trim();
    let core = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let mut parts = core.split('.');
    let major = parts.next().ok_or_else(|| "missing major".to_string())?;
    let minor = parts.next().ok_or_else(|| "missing minor".to_string())?;
    let patch = parts.next().ok_or_else(|| "missing patch".to_string())?;
    if parts.next().is_some() {
        return Err("too many version segments".to_string());
    }
    Ok(SemVer {
        major: parse_part(major)?,
        minor: parse_part(minor)?,
        patch: parse_part(patch)?,
    })
}

pub fn matches_constraint(ver: SemVer, constraint: &str) -> Result<bool, String> {
    let c = constraint.trim();
    if let Some(rest) = c.strip_prefix(">=") {
        Ok(ver >= parse_semver(rest)?)
    } else if let Some(rest) = c.strip_prefix("<=") {
        Ok(ver <= parse_semver(rest)?)
    } else if let Some(rest) = c.strip_prefix('>') {
        Ok(ver > parse_semver(rest)?)
    } else if let Some(rest) = c.strip_prefix('<') {
        Ok(ver < parse_semver(rest)?)
    } else if let Some(rest) = c.strip_prefix('=') {
        Ok(ver == parse_semver(rest)?)
    } else if let Some(rest) = c.strip_prefix('^') {
        let base = parse_semver(rest)?;
        if ver < base {
            return Ok(false);
        }
        if base.major > 0 {
            Ok(ver.major == base.major)
        } else if base.minor > 0 {
            Ok(ver.major == 0 && ver.minor == base.minor)
        } else {
            Ok(ver.major == 0 && ver.minor == 0 && ver.patch == base.patch)
        }
    } else {
        Ok(ver == parse_semver(c)?)
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const maj = seed === 1 ? 1 : 2;
      return `mod solution;
use solution::{matches_constraint, parse_semver, SemVer};

fn main() {
    let v = parse_semver("v${maj}.4.2").expect("valid");
    assert_eq!(v, SemVer { major: ${maj}, minor: 4, patch: 2 });
    assert!(parse_semver("01.2.3").is_err(), "leading zero must fail");
    assert!(parse_semver("1.2").is_err(), "missing patch must fail");
    assert!(parse_semver("1.2.3.4").is_err(), "extra segment must fail");

    assert_eq!(matches_constraint(v, "^${maj}.2.0").unwrap(), true);
    assert_eq!(matches_constraint(SemVer { major: ${maj + 1}, minor: 0, patch: 0 }, "^${maj}.2.0").unwrap(), false);
    assert_eq!(matches_constraint(SemVer { major: 0, minor: 2, patch: 9 }, "^0.2.3").unwrap(), true);
    assert_eq!(matches_constraint(SemVer { major: 0, minor: 3, patch: 0 }, "^0.2.3").unwrap(), false);
    assert_eq!(matches_constraint(SemVer { major: 0, minor: 0, patch: 3 }, "^0.0.3").unwrap(), true);
    assert_eq!(matches_constraint(SemVer { major: 0, minor: 0, patch: 4 }, "^0.0.3").unwrap(), false);
    assert_eq!(matches_constraint(v, ">=${maj}.4.2").unwrap(), true);
    assert_eq!(matches_constraint(v, "<${maj}.4.2").unwrap(), false);
    println!("PASS:${nonce}");
}
`;
    },
  },
  {
    id: 'rust-cli-flag-parser-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 2,
    title: 'Zero-dependency typed CLI argument parser',
    fileName: 'solution.rs',
    prerequisites: ['rust-semver-matcher-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` compiling with `rustc --edition=2021 -D warnings` (zero warnings, zero `unsafe`).',
      'Define `#[derive(Debug, PartialEq, Eq)] pub struct ParsedArgs { pub flags: std::collections::BTreeSet<String>, pub options: std::collections::BTreeMap<String, String>, pub positionals: Vec<String> }`.',
      'Implement `pub fn parse_cli(args: &[&str], bool_flags: &[&str], value_opts: &[&str]) -> Result<ParsedArgs, String>`.',
      'Rules:',
      '- `--name` matching `bool_flags` inserts `"name"` into `flags`.',
      '- `--opt=val` or `--opt val` matching `value_opts` inserts `("opt", "val")` into `options`. Missing value returns `Err`.',
      '- `--` ends flag parsing; every subsequent token is pushed verbatim to `positionals` (even if starting with `--`).',
      '- Any unknown `--...` flag before `--` returns `Err`. Any non-`--` token goes into `positionals`.',
    ].join('\n'),
    reference: `use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, PartialEq, Eq)]
pub struct ParsedArgs {
    pub flags: BTreeSet<String>,
    pub options: BTreeMap<String, String>,
    pub positionals: Vec<String>,
}

pub fn parse_cli(args: &[&str], bool_flags: &[&str], value_opts: &[&str]) -> Result<ParsedArgs, String> {
    let mut out = ParsedArgs {
        flags: BTreeSet::new(),
        options: BTreeMap::new(),
        positionals: Vec::new(),
    };
    let mut i = 0;
    let mut raw_only = false;
    while i < args.len() {
        let tok = args[i];
        if raw_only {
            out.positionals.push(tok.to_string());
            i += 1;
            continue;
        }
        if tok == "--" {
            raw_only = true;
            i += 1;
            continue;
        }
        if let Some(rest) = tok.strip_prefix("--") {
            if let Some((k, v)) = rest.split_once('=') {
                if !value_opts.contains(&k) {
                    return Err(format!("unknown or non-value option: --{k}"));
                }
                out.options.insert(k.to_string(), v.to_string());
                i += 1;
            } else if bool_flags.contains(&rest) {
                out.flags.insert(rest.to_string());
                i += 1;
            } else if value_opts.contains(&rest) {
                if i + 1 >= args.len() {
                    return Err(format!("missing value for --{rest}"));
                }
                out.options.insert(rest.to_string(), args[i + 1].to_string());
                i += 2;
            } else {
                return Err(format!("unknown flag: --{rest}"));
            }
        } else {
            out.positionals.push(tok.to_string());
            i += 1;
        }
    }
    Ok(out)
}
`,
    harness(seed, nonce = String(seed)) {
      const port = seed === 1 ? '8083' : '8888';
      return `mod solution;
use solution::parse_cli;

fn main() {
    let parsed = parse_cli(
        &["--verbose", "--port", "${port}", "--host=127.0.0.1", "run", "--", "--literal"],
        &["verbose", "dry-run"],
        &["port", "host"],
    ).expect("valid cli");
    assert!(parsed.flags.contains("verbose"));
    assert_eq!(parsed.options.get("port").map(String::as_str), Some("${port}"));
    assert_eq!(parsed.options.get("host").map(String::as_str), Some("127.0.0.1"));
    assert_eq!(parsed.positionals, vec!["run".to_string(), "--literal".to_string()]);

    assert!(parse_cli(&["--unknown"], &["verbose"], &["port"]).is_err());
    assert!(parse_cli(&["--port"], &["verbose"], &["port"]).is_err());
    assert!(parse_cli(&["--verbose=1"], &["verbose"], &["port"]).is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },
  {
    id: 'rust-token-bucket-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 3,
    title: 'Deterministic monotonic token-bucket rate limiter',
    fileName: 'solution.rs',
    prerequisites: ['rust-cli-flag-parser-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` compiling with `rustc --edition=2021 -D warnings` (zero warnings, zero `unsafe`).',
      'Implement `pub struct TokenBucket` with:',
      '- `pub fn new(capacity: u64, refill_per_sec: u64, start_ms: u64) -> Result<Self, String>` — rejects `capacity == 0` or `refill_per_sec == 0`; starts full (`tokens == capacity`).',
      '- `pub fn allow(&mut self, now_ms: u64, cost: u64) -> bool` — uses integer math (no float drift): refills `(elapsed_ms * refill_per_sec) / 1000` tokens (keeping sub-token remainder milliseconds so steady trickle calls never lose precision), clamps to `capacity`, and if `tokens >= cost` subtracts `cost` and returns `true`, else returns `false`.',
      '- If `now_ms < last_ms` (clock skew backwards), treat elapsed as 0 without panicking or underflowing.',
      '- `pub fn available(&self) -> u64`.',
    ].join('\n'),
    reference: `pub struct TokenBucket {
    capacity: u64,
    refill_per_sec: u64,
    tokens: u64,
    last_ms: u64,
    rem_token_ms: u128,
}

impl TokenBucket {
    pub fn new(capacity: u64, refill_per_sec: u64, start_ms: u64) -> Result<Self, String> {
        if capacity == 0 || refill_per_sec == 0 {
            return Err("capacity and refill_per_sec must be > 0".to_string());
        }
        Ok(Self {
            capacity,
            refill_per_sec,
            tokens: capacity,
            last_ms: start_ms,
            rem_token_ms: 0,
        })
    }

    pub fn allow(&mut self, now_ms: u64, cost: u64) -> bool {
        if now_ms > self.last_ms {
            let elapsed = (now_ms - self.last_ms) as u128;
            self.last_ms = now_ms;
            let total = self.rem_token_ms + elapsed * (self.refill_per_sec as u128);
            let added = total / 1000;
            self.rem_token_ms = total % 1000;
            let next_tokens = (self.tokens as u128).saturating_add(added).min(self.capacity as u128) as u64;
            self.tokens = next_tokens;
            if self.tokens == self.capacity {
                self.rem_token_ms = 0;
            }
        }
        if self.tokens >= cost {
            self.tokens -= cost;
            true
        } else {
            false
        }
    }

    pub fn available(&self) -> u64 {
        self.tokens
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const cap = seed === 1 ? 5 : 10;
      const rate = seed === 1 ? 2 : 4;
      return `mod solution;
use solution::TokenBucket;

fn main() {
    assert!(TokenBucket::new(0, 1, 0).is_err());
    assert!(TokenBucket::new(1, 0, 0).is_err());
    let mut tb = TokenBucket::new(${cap}, ${rate}, 1000).unwrap();
    assert_eq!(tb.available(), ${cap});
    assert!(tb.allow(1000, ${cap}));
    assert_eq!(tb.available(), 0);
    assert!(!tb.allow(1000, 1));
    // Backwards clock must not panic or grant tokens
    assert!(!tb.allow(500, 1));
    // Two 250ms ticks at rate=${rate}/s => ${rate / 2} token(s) via remainder preservation
    let _ = tb.allow(1250, 1);
    assert!(tb.allow(1500, 1), "remainder preservation failed");
    // Full refill clamp
    assert!(tb.allow(100_000, ${cap}));
    assert_eq!(tb.available(), 0);
    println!("PASS:${nonce}");
}
`;
    },
  },
  {
    id: 'rust-framed-codec-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 4,
    title: 'Length-prefixed + CRC32 binary frame encoder/decoder',
    fileName: 'solution.rs',
    prerequisites: ['rust-token-bucket-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` compiling with `rustc --edition=2021 -D warnings` (zero warnings, zero `unsafe`).',
      'Wire format: `[4-byte magic b"GBF1"][4-byte little-endian payload_len][payload bytes][4-byte little-endian IEEE CRC32 of (magic || payload_len || payload)]`.',
      'Implement:',
      '- `pub fn crc32_ieee(data: &[u8]) -> u32` (standard reflected polynomial `0xEDB88320`, init `0xFFFFFFFF`, final XOR `0xFFFFFFFF`).',
      '- `pub fn encode_frame(payload: &[u8]) -> Vec<u8>`.',
      '- `pub fn decode_frames(stream: &[u8], max_payload: usize) -> Result<Vec<Vec<u8>>, String>` — decodes 0 or more concatenated frames strictly; rejects bad magic, payload_len > max_payload, truncated frames, trailing garbage, or CRC mismatch.',
    ].join('\n'),
    reference: `const MAGIC: &[u8; 4] = b"GBF1";

pub fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

pub fn encode_frame(payload: &[u8]) -> Vec<u8> {
    let len = payload.len() as u32;
    let mut out = Vec::with_capacity(12 + payload.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(payload);
    let crc = crc32_ieee(&out);
    out.extend_from_slice(&crc.to_le_bytes());
    out
}

pub fn decode_frames(stream: &[u8], max_payload: usize) -> Result<Vec<Vec<u8>>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < stream.len() {
        if stream.len() - pos < 12 {
            return Err("truncated frame header".to_string());
        }
        if &stream[pos..pos + 4] != MAGIC {
            return Err("bad frame magic".to_string());
        }
        let len = u32::from_le_bytes([
            stream[pos + 4], stream[pos + 5], stream[pos + 6], stream[pos + 7],
        ]) as usize;
        if len > max_payload {
            return Err("payload exceeds max_payload".to_string());
        }
        let total = 12usize.checked_add(len).ok_or_else(|| "length overflow".to_string())?;
        if stream.len() - pos < total {
            return Err("truncated frame payload".to_string());
        }
        let body_end = pos + 8 + len;
        let expected_crc = u32::from_le_bytes([
            stream[body_end], stream[body_end + 1], stream[body_end + 2], stream[body_end + 3],
        ]);
        let actual_crc = crc32_ieee(&stream[pos..body_end]);
        if actual_crc != expected_crc {
            return Err("crc32 mismatch".to_string());
        }
        out.push(stream[pos + 8..body_end].to_vec());
        pos += total;
    }
    Ok(out)
}
`,
    harness(seed, nonce = String(seed)) {
      const p1 = seed === 1 ? 'hello-godbrain' : 'frame-alpha-99';
      const p2 = seed === 1 ? 'second-chunk' : 'frame-beta-00';
      return `mod solution;
use solution::{crc32_ieee, decode_frames, encode_frame};

fn main() {
    assert_eq!(crc32_ieee(b"123456789"), 0xCBF4_3926, "IEEE CRC32 check vector failed");
    let mut buf = encode_frame(b"${p1}");
    buf.extend_from_slice(&encode_frame(b"${p2}"));
    let frames = decode_frames(&buf, 1024).expect("decode valid");
    assert_eq!(frames, vec![b"${p1}".to_vec(), b"${p2}".to_vec()]);
    assert!(decode_frames(&buf, 4).is_err(), "max_payload cap ignored");

    // Flip 1 bit in payload -> CRC must reject
    let mut bad = buf.clone();
    bad[9] ^= 0x01;
    assert!(decode_frames(&bad, 1024).is_err(), "corrupted byte not rejected");

    // Truncated tail must reject
    assert!(decode_frames(&buf[..buf.len() - 1], 1024).is_err(), "truncated stream not rejected");
    println!("PASS:${nonce}");
}
`;
    },
  },
];

export const SYSTEMS_COURSES = [
  ...CORE_SYSTEMS_COURSES.filter(c => c.track === 'powershell'),
  ...POWERSHELL_ADVANCED_COURSES,
  ...SYSTEMS_CAPSTONE_COURSES.filter(c => c.track === 'powershell'),
  ...CORE_SYSTEMS_COURSES.filter(c => c.track === 'cpp'),
  ...CPP_ADVANCED_COURSES,
  ...SYSTEMS_CAPSTONE_COURSES.filter(c => c.track === 'cpp'),
  ...CPP_SPECIALIST_COURSES,
  ...CORE_SYSTEMS_COURSES.filter(c => c.track === 'rust'),
  ...RUST_ADVANCED_COURSES,
  ...SYSTEMS_CAPSTONE_COURSES.filter(c => c.track === 'rust'),
];

export function getSystemsCourse(id) {
  const found = SYSTEMS_COURSES.find(c => c.id === id);
  if (!found) throw new Error(`Unknown systems course: ${id}`);
  return found;
}
