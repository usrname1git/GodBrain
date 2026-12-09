// PowerShell 7 track expansion: Levels 5-12 (strict AST + Set-StrictMode -Version Latest).

export const POWERSHELL_ADVANCED_COURSES = [
  {
    id: 'ps-dag-toposort-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 5,
    title: 'Deterministic DAG topological sort & cycle detector',
    fileName: 'solution.ps1',
    prerequisites: ['ps-transactional-patch-v1'],
    brief: [
      'Define `function Resolve-DependencyOrder { param([hashtable]$Graph) }` under `Set-StrictMode -Version Latest`.',
      '- `$Graph` maps node name (`[string]`) to `[string[]]` of prerequisite node names that MUST run before that node.',
      '- Any node referenced as a prerequisite must exist as a key in `$Graph`; throw if an unknown dependency is referenced.',
      '- Return `[pscustomobject]@{ Order = [string[]]; HasCycle = [bool]; CycleNodes = [string[]] }`.',
      '- Break ties deterministically in Ordinal ascending lexicographic order (Kahn algorithm with sorted ready queue).',
      '- If a cycle exists, set `HasCycle = $true`, `Order = @()`, and `CycleNodes` to the sorted list of nodes that could not be scheduled.',
    ].join('\n'),
    reference: `function Resolve-DependencyOrder {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Graph)
    Set-StrictMode -Version Latest
    $nodes = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $Graph.Keys) { $nodes.Add([string]$k) }
    $nodes.Sort([System.StringComparer]::Ordinal)
    $nodeSet = [System.Collections.Generic.HashSet[string]]::new($nodes, [System.StringComparer]::Ordinal)
    $inDeg = @{}
    $adj = @{}
    foreach ($n in $nodes) {
        $inDeg[$n] = 0
        $adj[$n] = [System.Collections.Generic.List[string]]::new()
    }
    foreach ($n in $nodes) {
        $seenDeps = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $deps = $Graph[$n]
        if ($null -ne $deps) {
            foreach ($dep in @($deps)) {
                $d = [string]$dep
                if (-not $nodeSet.Contains($d)) { throw "Unknown dependency '$d' for node '$n'" }
                if ($seenDeps.Add($d)) {
                    $adj[$d].Add($n)
                    $inDeg[$n] = [int]$inDeg[$n] + 1
                }
            }
        }
    }
    $ready = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $nodes) {
        if ($inDeg[$n] -eq 0) { $ready.Add($n) }
    }
    $order = [System.Collections.Generic.List[string]]::new()
    while ($ready.Count -gt 0) {
        $ready.Sort([System.StringComparer]::Ordinal)
        $cur = $ready[0]
        $ready.RemoveAt(0)
        $order.Add($cur)
        foreach ($nxt in $adj[$cur]) {
            $inDeg[$nxt] = [int]$inDeg[$nxt] - 1
            if ($inDeg[$nxt] -eq 0) { $ready.Add($nxt) }
        }
    }
    if ($order.Count -lt $nodes.Count) {
        $cyc = [System.Collections.Generic.List[string]]::new()
        foreach ($n in $nodes) {
            if ($inDeg[$n] -gt 0) { $cyc.Add($n) }
        }
        return [pscustomobject]@{ Order = [string[]]@(); HasCycle = $true; CycleNodes = [string[]]$cyc.ToArray() }
    }
    return [pscustomobject]@{ Order = [string[]]$order.ToArray(); HasCycle = $false; CycleNodes = [string[]]@() }
}
`,
    harness(seed, nonce = String(seed)) {
      const a = seed === 1 ? 'build' : 'compile';
      const b = seed === 1 ? 'link' : 'pack';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$r = Resolve-DependencyOrder -Graph @{
    '${b}' = @('${a}', 'lint')
    '${a}' = @('init')
    'lint' = @('init')
    'init' = @()
    'docs' = @()
}
if ($r.HasCycle) { throw "Unexpected cycle" }
$expected = if ('${a}' -lt 'lint') { @('docs', 'init', '${a}', 'lint', '${b}') } else { @('docs', 'init', 'lint', '${a}', '${b}') }
if (($r.Order -join ',') -ne ($expected -join ',')) { throw "Bad order: $($r.Order -join ',')" }
$c = Resolve-DependencyOrder -Graph @{ a = @('b'); b = @('c'); c = @('a'); ok = @() }
if (-not $c.HasCycle) { throw "Cycle not detected" }
if (($c.CycleNodes -join ',') -ne 'a,b,c') { throw "Bad CycleNodes: $($c.CycleNodes -join ',')" }
$threw = $false
try { [void](Resolve-DependencyOrder -Graph @{ a = @('ghost') }) } catch { $threw = $true }
if (-not $threw) { throw "Missing dep must throw" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-glob-matcher-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 6,
    title: 'Path glob matcher (*, ?, **, char classes) without regex injection',
    fileName: 'solution.ps1',
    prerequisites: ['ps-dag-toposort-v1'],
    brief: [
      'Define `function Test-PathGlob { param([string]$Pattern, [string]$Path, [switch]$IgnoreCase) }` under `Set-StrictMode -Version Latest`.',
      '- Normalize `\\` to `/` in both `$Pattern` and `$Path`.',
      '- `*` matches zero or more characters EXCEPT `/`.',
      '- `?` matches any single character EXCEPT `/`.',
      '- `**` matches zero or more characters INCLUDING `/` (and `**/` also matches zero directories so `src/**/a.ps1` matches `src/a.ps1`).',
      '- Character classes `[abc]`, `[a-z]`, `[!a-z]` match one non-`/` character; literal regex metacharacters `. + ( ) ^ $ { } |` must NOT act as regex operators.',
      '- Return `[bool]` ($true on full match, $false otherwise). Throw on unclosed `[`.',
    ].join('\n'),
    reference: `function Test-PathGlob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pattern,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [switch]$IgnoreCase
    )
    Set-StrictMode -Version Latest
    $pat = $Pattern.Replace('\\', '/')
    $txt = $Path.Replace('\\', '/')
    $sb = [System.Text.StringBuilder]::new('^')
    $i = 0
    while ($i -lt $pat.Length) {
        $ch = $pat[$i]
        if ($ch -eq '*') {
            if (($i + 1) -lt $pat.Length -and $pat[$i + 1] -eq '*') {
                if (($i + 2) -lt $pat.Length -and $pat[$i + 2] -eq '/') {
                    [void]$sb.Append('(?:.*/)?')
                    $i += 3
                } else {
                    [void]$sb.Append('.*')
                    $i += 2
                }
            } else {
                [void]$sb.Append('[^/]*')
                $i++
            }
        } elseif ($ch -eq '?') {
            [void]$sb.Append('[^/]')
            $i++
        } elseif ($ch -eq '[') {
            $j = $i + 1
            if ($j -lt $pat.Length -and $pat[$j] -eq '!') { $j++ }
            if ($j -lt $pat.Length -and $pat[$j] -eq ']') { $j++ }
            while ($j -lt $pat.Length -and $pat[$j] -ne ']') { $j++ }
            if ($j -ge $pat.Length) { throw "Unclosed character class in glob: $Pattern" }
            $inner = $pat.Substring($i + 1, $j - $i - 1)
            $neg = $false
            if ($inner.StartsWith('!')) { $neg = $true; $inner = $inner.Substring(1) }
            $escaped = $inner.Replace('\\', '\\\\')
            if ($neg) { [void]$sb.Append("(?!/)[^$escaped]") }
            else { [void]$sb.Append("(?!/)[$escaped]") }
            $i = $j + 1
        } else {
            [void]$sb.Append([regex]::Escape([string]$ch))
            $i++
        }
    }
    [void]$sb.Append('$')
    $opts = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($IgnoreCase) { $opts = $opts -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase }
    return [regex]::IsMatch($txt, $sb.ToString(), $opts)
}
`,
    harness(seed, nonce = String(seed)) {
      const ext = seed === 1 ? 'ps1' : 'hpp';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
if (-not (Test-PathGlob -Pattern "src/**/*.${ext}" -Path "src\\a\\b\\test.${ext}")) { throw "Recursive match failed" }
if (-not (Test-PathGlob -Pattern "src/**/*.${ext}" -Path "src/test.${ext}")) { throw "Zero-dir ** failed" }
if (Test-PathGlob -Pattern "src/*.${ext}" -Path "src/sub/test.${ext}") { throw "Single * crossed slash" }
if (-not (Test-PathGlob -Pattern "file[0-9].${ext}" -Path "file7.${ext}")) { throw "Char class failed" }
if (Test-PathGlob -Pattern "file[!0-9].${ext}" -Path "file7.${ext}") { throw "Negated class failed" }
if (Test-PathGlob -Pattern "a.b+(c)" -Path "aXb+(c)") { throw "Regex injection on dot" }
if (-not (Test-PathGlob -Pattern "a.b+(c)" -Path "a.b+(c)")) { throw "Literal metachar failed" }
if (Test-PathGlob -Pattern "Test.${ext}" -Path "test.${ext}") { throw "Case sensitive failed" }
if (-not (Test-PathGlob -Pattern "Test.${ext}" -Path "test.${ext}" -IgnoreCase)) { throw "IgnoreCase failed" }
$threw = $false
try { [void](Test-PathGlob -Pattern "bad[abc" -Path "bada") } catch { $threw = $true }
if (-not $threw) { throw "Unclosed bracket must throw" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-csv-rfc4180-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 7,
    title: 'Strict RFC 4180 CSV parser & canonical serializer',
    fileName: 'solution.ps1',
    prerequisites: ['ps-glob-matcher-v1'],
    brief: [
      'Define two functions under `Set-StrictMode -Version Latest`:',
      '1. `function Parse-StrictCsv { param([string]$Text) }` — parses RFC 4180 CSV where row 1 is headers and returns an array of `[ordered]@{}` rows.',
      '   - Supports quoted fields with embedded commas, CRLF/LF newlines, and `""` escaped quotes.',
      '   - Throw on unclosed quote, stray character after closing quote before `,`/newline, empty header, duplicate header, or row with wrong column count.',
      '2. `function Format-StrictCsv { param([string[]]$Headers, [object[]]$Rows) }` — emits RFC 4180 CSV joined by `\\n`, quoting any field containing `,`, `"`, `\\r`, or `\\n` (doubling `"`).',
    ].join('\n'),
    reference: `function Parse-StrictCsv {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    Set-StrictMode -Version Latest
    $rows = [System.Collections.Generic.List[object]]::new()
    $row = [System.Collections.Generic.List[string]]::new()
    $len = $Text.Length
    $i = 0
    if ($len -eq 0) { return @() }
    while ($i -lt $len) {
        $sb = [System.Text.StringBuilder]::new()
        if ($Text[$i] -eq '"') {
            $i++
            $closed = $false
            while ($i -lt $len) {
                if ($Text[$i] -eq '"') {
                    if (($i + 1) -lt $len -and $Text[$i + 1] -eq '"') {
                        [void]$sb.Append('"')
                        $i += 2
                    } else {
                        $i++
                        $closed = $true
                        break
                    }
                } else {
                    [void]$sb.Append($Text[$i])
                    $i++
                }
            }
            if (-not $closed) { throw "Unclosed quoted CSV field" }
            if ($i -lt $len -and $Text[$i] -ne ',' -and $Text[$i] -ne "\`r" -and $Text[$i] -ne "\`n") {
                throw "Unexpected character after closing quote"
            }
        } else {
            while ($i -lt $len -and $Text[$i] -ne ',' -and $Text[$i] -ne "\`r" -and $Text[$i] -ne "\`n") {
                if ($Text[$i] -eq '"') { throw "Unquoted quote in CSV field" }
                [void]$sb.Append($Text[$i])
                $i++
            }
        }
        $row.Add($sb.ToString())
        if ($i -lt $len -and $Text[$i] -eq ',') {
            $i++
            if ($i -eq $len) {
                $row.Add('')
                $rows.Add([string[]]$row.ToArray())
                $row = [System.Collections.Generic.List[string]]::new()
            }
            continue
        }
        if ($i -lt $len -and $Text[$i] -eq "\`r") { $i++ }
        if ($i -lt $len -and $Text[$i] -eq "\`n") { $i++ }
        $rows.Add([string[]]$row.ToArray())
        $row = [System.Collections.Generic.List[string]]::new()
    }
    if ($rows.Count -eq 0) { return @() }
    $headers = [string[]]$rows[0]
    $seenH = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($h in $headers) {
        if ([string]::IsNullOrWhiteSpace($h)) { throw "Empty CSV header" }
        if (-not $seenH.Add($h)) { throw "Duplicate CSV header: $h" }
    }
    $out = [System.Collections.Generic.List[object]]::new()
    for ($r = 1; $r -lt $rows.Count; $r++) {
        $vals = [string[]]$rows[$r]
        if ($vals.Count -ne $headers.Count) { throw "Column count mismatch at row $r" }
        $obj = [ordered]@{}
        for ($c = 0; $c -lt $headers.Count; $c++) { $obj[$headers[$c]] = $vals[$c] }
        $out.Add($obj)
    }
    return @($out.ToArray())
}

function Format-StrictCsv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Headers,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows
    )
    Set-StrictMode -Version Latest
    $quote = {
        param([string]$v)
        if ($v.IndexOfAny([char[]]@(',', '"', "\`r", "\`n")) -ge 0) {
            return '"' + $v.Replace('"', '""') + '"'
        }
        return $v
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $hCells = foreach ($h in $Headers) { & $quote $h }
    $lines.Add(($hCells -join ','))
    foreach ($r in $Rows) {
        $cells = foreach ($h in $Headers) {
            $val = if ($null -eq $r[$h]) { '' } else { [string]$r[$h] }
            & $quote $val
        }
        $lines.Add(($cells -join ','))
    }
    return ($lines -join "\`n")
}
`,
    harness(seed, nonce = String(seed)) {
      const note = seed === 1 ? 'a, `"b`"`nline2' : 'x, `"y`"`nrow2';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$expectedNote = "${note.replace(/`/g, '`')}"
$rows = @(
    [ordered]@{ id = '1'; note = $expectedNote; tag = '' },
    [ordered]@{ id = '2'; note = 'plain'; tag = 'ok' }
)
$csv = Format-StrictCsv -Headers @('id','note','tag') -Rows $rows
$parsed = @(Parse-StrictCsv -Text $csv)
if ($parsed.Count -ne 2) { throw "Row count mismatch: $($parsed.Count)" }
if ($parsed[0]['note'] -ne $expectedNote) { throw "Embedded newline/quote mismatch" }
if ($parsed[0]['tag'] -ne '') { throw "Trailing empty field mismatch" }
foreach ($bad in @("a,b\`n1", "a,a\`n1,2", "a,b\`n\`"unclosed,2", "a,b\`n\`"ok\`"bad,2")) {
    $threw = $false
    try { [void](Parse-StrictCsv -Text $bad) } catch { $threw = $true }
    if (-not $threw) { throw "Malformed CSV accepted: $bad" }
}
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-cron-schedule-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 8,
    title: '5-field Cron expression parser & next-run UTC solver',
    fileName: 'solution.ps1',
    prerequisites: ['ps-csv-rfc4180-v1'],
    brief: [
      'Define `function Get-NextCronRun { param([string]$Expression, [datetime]$AfterUtc) }` under `Set-StrictMode -Version Latest`.',
      '- Parse strict 5-field cron: `minute(0-59) hour(0-23) dom(1-31) month(1-12) dow(0-6, 0=Sunday)`.',
      '- Each field supports `*`, `*/step`, `N`, `N-M`, `N-M/step`, and comma-separated lists. Reject out-of-range values, `step <= 0`, `N > M`, or wrong field count by throwing.',
      '- Return the earliest UTC `[datetime]` strictly AFTER `$AfterUtc` (rounded up to the next whole minute, seconds=0) matching all 5 fields (AND semantics across all fields).',
      '- Must handle month-end rollovers and leap years (e.g. Feb 29).',
    ].join('\n'),
    reference: `function Get-NextCronRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Expression,
        [Parameter(Mandatory)][datetime]$AfterUtc
    )
    Set-StrictMode -Version Latest
    $parts = @($Expression.Trim() -split '\\s+')
    if ($parts.Count -ne 5) { throw "Cron expression must have 5 fields" }
    $parseField = {
        param([string]$spec, [int]$min, [int]$max)
        $set = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($item in ($spec -split ',')) {
            if ([string]::IsNullOrWhiteSpace($item)) { throw "Empty cron item" }
            $step = 1
            $base = $item
            if ($item.Contains('/')) {
                $sp = $item -split '/'
                if ($sp.Count -ne 2 -or $sp[1] -notmatch '^\\d+$') { throw "Invalid step: $item" }
                $step = [int]$sp[1]
                if ($step -le 0) { throw "Step must be > 0" }
                $base = $sp[0]
            }
            if ($base -eq '*') {
                for ($v = $min; $v -le $max; $v += $step) { [void]$set.Add($v) }
            } elseif ($base.Contains('-')) {
                $rg = $base -split '-'
                if ($rg.Count -ne 2 -or $rg[0] -notmatch '^\\d+$' -or $rg[1] -notmatch '^\\d+$') { throw "Invalid range: $item" }
                $lo = [int]$rg[0]; $hi = [int]$rg[1]
                if ($lo -lt $min -or $hi -gt $max -or $lo -gt $hi) { throw "Range out of bounds: $item" }
                for ($v = $lo; $v -le $hi; $v += $step) { [void]$set.Add($v) }
            } else {
                if ($base -notmatch '^\\d+$') { throw "Invalid value: $item" }
                $v = [int]$base
                if ($v -lt $min -or $v -gt $max) { throw "Value out of bounds: $item" }
                if ($item.Contains('/')) {
                    for ($x = $v; $x -le $max; $x += $step) { [void]$set.Add($x) }
                } else {
                    [void]$set.Add($v)
                }
            }
        }
        return ,$set
    }
    $mins = & $parseField $parts[0] 0 59
    $hrs  = & $parseField $parts[1] 0 23
    $doms = & $parseField $parts[2] 1 31
    $mons = & $parseField $parts[3] 1 12
    $dows = & $parseField $parts[4] 0 6
    $utc = [datetime]::SpecifyKind($AfterUtc.ToUniversalTime(), [System.DateTimeKind]::Utc)
    $t = [datetime]::new($utc.Year, $utc.Month, $utc.Day, $utc.Hour, $utc.Minute, 0, [System.DateTimeKind]::Utc).AddMinutes(1)
    $limit = $t.AddYears(8)
    while ($t -le $limit) {
        if (-not $mons.Contains($t.Month)) {
            $t = [datetime]::new($t.Year, $t.Month, 1, 0, 0, 0, [System.DateTimeKind]::Utc).AddMonths(1)
            continue
        }
        if (-not $doms.Contains($t.Day) -or -not $dows.Contains([int]$t.DayOfWeek)) {
            $t = [datetime]::new($t.Year, $t.Month, $t.Day, 0, 0, 0, [System.DateTimeKind]::Utc).AddDays(1)
            continue
        }
        if (-not $hrs.Contains($t.Hour)) {
            $t = [datetime]::new($t.Year, $t.Month, $t.Day, $t.Hour, 0, 0, [System.DateTimeKind]::Utc).AddHours(1)
            continue
        }
        if (-not $mins.Contains($t.Minute)) {
            $t = $t.AddMinutes(1)
            continue
        }
        return $t
    }
    throw "No matching cron timestamp found within 8 years"
}
`,
    harness(seed, nonce = String(seed)) {
      const startIso = seed === 1 ? '2026-02-28T23:55:00Z' : '2027-02-28T23:55:00Z';
      const expectLeap = '2028-02-29T00:00:00Z';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$t1 = Get-NextCronRun -Expression '*/15 9-17 * * 1-5' -AfterUtc ([datetime]::Parse('2026-12-04T17:50:00Z').ToUniversalTime())
if ($t1.ToString('yyyy-MM-ddTHH:mm:ssZ') -ne '2026-12-07T09:00:00Z') { throw "Weekday rollover failed: $($t1.ToString('o'))" }
$t2 = Get-NextCronRun -Expression '0 0 29 2 *' -AfterUtc ([datetime]::Parse('${startIso}').ToUniversalTime())
if ($t2.ToString('yyyy-MM-ddTHH:mm:ssZ') -ne '${expectLeap}') { throw "Leap day failed: $($t2.ToString('o'))" }
foreach ($bad in @('60 * * * *', '* * * *', '*/0 * * * *', '5-2 * * * *')) {
    $threw = $false
    try { [void](Get-NextCronRun -Expression $bad -AfterUtc ([datetime]::UtcNow)) } catch { $threw = $true }
    if (-not $threw) { throw "Invalid cron accepted: $bad" }
}
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-json-diff-patch-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 9,
    title: 'Structural JSON diff & reversible patch engine',
    fileName: 'solution.ps1',
    prerequisites: ['ps-cron-schedule-v1'],
    brief: [
      'Define two functions under `Set-StrictMode -Version Latest` operating on JSON strings:',
      '1. `function Get-JsonStructuralDiff { param([string]$BeforeJson, [string]$AfterJson) }`',
      '   - Compare parsed JSON objects recursively (using `ConvertFrom-Json -AsHashtable`).',
      '   - Return an array of ops sorted by `Path` (JSON Pointer `/a/b`, escaping `~` as `~0` and `/` as `~1`):',
      '     `[pscustomobject]@{ Op = "add"|"remove"|"replace"; Path = "/..."; Before = $old; After = $new }`.',
      '   - Arrays are compared by structural JSON equality (emit a single `replace` op at the array path if different).',
      '2. `function Invoke-JsonPatch { param([string]$BaseJson, [object[]]$Ops) }`',
      '   - Apply ops to a deep clone of `$BaseJson`, throwing if a `replace`/`remove` path does not exist or an `add` path already exists. Return compact JSON (`ConvertTo-Json -Depth 16 -Compress`).',
    ].join('\n'),
    reference: `function Get-JsonStructuralDiff {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BeforeJson,
        [Parameter(Mandatory)][string]$AfterJson
    )
    Set-StrictMode -Version Latest
    $a = $BeforeJson | ConvertFrom-Json -AsHashtable -Depth 16
    $b = $AfterJson | ConvertFrom-Json -AsHashtable -Depth 16
    $ops = [System.Collections.Generic.List[object]]::new()
    $escPtr = { param([string]$s) $s.Replace('~', '~0').Replace('/', '~1') }
    $walk = $null
    $walk = {
        param($x, $y, [string]$prefix)
        if ($x -is [hashtable] -and $y -is [hashtable]) {
            $keys = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($k in $x.Keys) { [void]$keys.Add([string]$k) }
            foreach ($k in $y.Keys) { [void]$keys.Add([string]$k) }
            foreach ($k in $keys) {
                $p = "$prefix/" + (& $escPtr $k)
                $inX = $x.ContainsKey($k)
                $inY = $y.ContainsKey($k)
                if ($inX -and -not $inY) {
                    $ops.Add([pscustomobject]@{ Op = 'remove'; Path = $p; Before = $x[$k]; After = $null })
                } elseif (-not $inX -and $inY) {
                    $ops.Add([pscustomobject]@{ Op = 'add'; Path = $p; Before = $null; After = $y[$k] })
                } else {
                    & $walk $x[$k] $y[$k] $p
                }
            }
        } else {
            $jx = ConvertTo-Json -InputObject $x -Depth 16 -Compress
            $jy = ConvertTo-Json -InputObject $y -Depth 16 -Compress
            if ($jx -cne $jy) {
                $ops.Add([pscustomobject]@{ Op = 'replace'; Path = $prefix; Before = $x; After = $y })
            }
        }
    }
    & $walk $a $b ''
    return @($ops.ToArray())
}

function Invoke-JsonPatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseJson,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ops
    )
    Set-StrictMode -Version Latest
    $doc = $BaseJson | ConvertFrom-Json -AsHashtable -Depth 16
    $unesc = { param([string]$s) $s.Replace('~1', '/').Replace('~0', '~') }
    foreach ($op in $Ops) {
        $segs = @($op.Path.TrimStart('/') -split '/' | ForEach-Object { & $unesc $_ })
        $cur = $doc
        for ($i = 0; $i -lt ($segs.Count - 1); $i++) {
            $k = $segs[$i]
            if (-not ($cur -is [hashtable]) -or -not $cur.ContainsKey($k)) { throw "Missing parent path: $($op.Path)" }
            $cur = $cur[$k]
        }
        $leaf = $segs[$segs.Count - 1]
        if (-not ($cur -is [hashtable])) { throw "Parent is not object at $($op.Path)" }
        switch ($op.Op) {
            'add' {
                if ($cur.ContainsKey($leaf)) { throw "Key already exists for add: $($op.Path)" }
                $cur[$leaf] = $op.After
            }
            'replace' {
                if (-not $cur.ContainsKey($leaf)) { throw "Key missing for replace: $($op.Path)" }
                $cur[$leaf] = $op.After
            }
            'remove' {
                if (-not $cur.ContainsKey($leaf)) { throw "Key missing for remove: $($op.Path)" }
                $cur.Remove($leaf)
            }
            default { throw "Unknown patch op: $($op.Op)" }
        }
    }
    return (ConvertTo-Json -InputObject $doc -Depth 16 -Compress)
}
`,
    harness(seed, nonce = String(seed)) {
      const port = seed === 1 ? 8083 : 8888;
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$before = '{"host":"127.0.0.1","nested":{"port":8000,"drop":true,"a/b":1},"tags":["x"]}'
$after  = '{"host":"127.0.0.1","nested":{"port":${port},"added":"ok","a/b":2},"tags":["x","y"]}'
$ops = @(Get-JsonStructuralDiff -BeforeJson $before -AfterJson $after)
if ($ops.Count -ne 5) { throw "Expected 5 ops, got $($ops.Count)" }
$patched = Invoke-JsonPatch -BaseJson $before -Ops $ops
$roundTrip = @(Get-JsonStructuralDiff -BeforeJson $patched -AfterJson $after)
if ($roundTrip.Count -ne 0) { throw "Patched JSON differs from target" }
$threw = $false
try { [void](Invoke-JsonPatch -BaseJson $before -Ops @([pscustomobject]@{ Op = 'replace'; Path = '/missing'; Before = $null; After = 1 })) } catch { $threw = $true }
if (-not $threw) { throw "Missing replace key must throw" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-log-correlator-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 10,
    title: 'Out-of-order JSONL trace correlator & sliding-window alert engine',
    fileName: 'solution.ps1',
    prerequisites: ['ps-json-diff-patch-v1'],
    brief: [
      'Define `function Invoke-LogCorrelator { param([string[]]$Lines, [int]$WindowSec, [int]$ErrorThreshold) }` under `Set-StrictMode -Version Latest`.',
      '- Each line is JSON: `{"ts": <int64 epoch seconds>, "trace": "<id>", "level": "info"|"warn"|"error", "ms": <int>}`.',
      '- Skip blank lines; skip and count malformed JSON lines in `MalformedCount` (never crash).',
      '- Sort valid events by `ts` ascending (stable tie-break by original line index).',
      '- Compute:',
      '  - `Traces`: hashtable mapping trace ID to `[pscustomobject]@{ Count = [int]; Errors = [int]; TotalMs = [int]; DurationSec = [long] }` (`DurationSec = max_ts - min_ts`).',
      '  - `PeakErrorWindow`: max count of `level -eq "error"` events inside any inclusive sliding window `[t, t + WindowSec]`.',
      '  - `AlertTriggered`: `[bool]($PeakErrorWindow -ge $ErrorThreshold)`.',
      '  - `MalformedCount`: `[int]`.',
    ].join('\n'),
    reference: `function Invoke-LogCorrelator {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][int]$WindowSec,
        [Parameter(Mandatory)][int]$ErrorThreshold
    )
    Set-StrictMode -Version Latest
    $events = [System.Collections.Generic.List[object]]::new()
    $malformed = 0
    for ($idx = 0; $idx -lt $Lines.Count; $idx++) {
        $line = $Lines[$idx]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -AsHashtable -Depth 4
            if (-not ($obj -is [hashtable]) -or -not $obj.ContainsKey('ts') -or -not $obj.ContainsKey('trace') -or -not $obj.ContainsKey('level') -or -not $obj.ContainsKey('ms')) {
                $malformed++; continue
            }
            $events.Add([pscustomobject]@{
                Ts = [long]$obj['ts']
                Trace = [string]$obj['trace']
                Level = [string]$obj['level']
                Ms = [int]$obj['ms']
                Idx = $idx
            })
        } catch {
            $malformed++
        }
    }
    $sorted = @($events | Sort-Object -Property Ts, Idx)
    $traces = @{}
    $errTs = [System.Collections.Generic.List[long]]::new()
    foreach ($ev in $sorted) {
        if (-not $traces.ContainsKey($ev.Trace)) {
            $traces[$ev.Trace] = [pscustomobject]@{ Count = 0; Errors = 0; TotalMs = 0; MinTs = $ev.Ts; MaxTs = $ev.Ts }
        }
        $tr = $traces[$ev.Trace]
        $tr.Count++
        $tr.TotalMs += $ev.Ms
        if ($ev.Ts -lt $tr.MinTs) { $tr.MinTs = $ev.Ts }
        if ($ev.Ts -gt $tr.MaxTs) { $tr.MaxTs = $ev.Ts }
        if ($ev.Level -eq 'error') {
            $tr.Errors++
            $errTs.Add($ev.Ts)
        }
    }
    $outTraces = @{}
    foreach ($k in $traces.Keys) {
        $tr = $traces[$k]
        $outTraces[$k] = [pscustomobject]@{
            Count = $tr.Count
            Errors = $tr.Errors
            TotalMs = $tr.TotalMs
            DurationSec = [long]($tr.MaxTs - $tr.MinTs)
        }
    }
    $peak = 0
    $left = 0
    for ($right = 0; $right -lt $errTs.Count; $right++) {
        while (($errTs[$right] - $errTs[$left]) -gt $WindowSec) { $left++ }
        $span = $right - $left + 1
        if ($span -gt $peak) { $peak = $span }
    }
    return [pscustomobject]@{
        Traces = $outTraces
        PeakErrorWindow = $peak
        AlertTriggered = ($peak -ge $ErrorThreshold)
        MalformedCount = $malformed
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const thresh = seed === 1 ? 3 : 4;
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$lines = @(
    '{"ts":110,"trace":"t1","level":"error","ms":12}',
    'not-json',
    '{"ts":100,"trace":"t1","level":"error","ms":8}',
    '{"ts":105,"trace":"t2","level":"error","ms":15}',
    '{"ts":200,"trace":"t1","level":"info","ms":5}',
    '{"ts":108,"trace":"t2","level":"info","ms":4}'
)
$r = Invoke-LogCorrelator -Lines $lines -WindowSec 10 -ErrorThreshold ${thresh}
if ($r.MalformedCount -ne 1) { throw "MalformedCount=$($r.MalformedCount)" }
if ($r.PeakErrorWindow -ne 3) { throw "PeakErrorWindow=$($r.PeakErrorWindow)" }
if ($r.AlertTriggered -ne (3 -ge ${thresh})) { throw "AlertTriggered wrong" }
if ($r.Traces['t1'].DurationSec -ne 100 -or $r.Traces['t1'].TotalMs -ne 25 -or $r.Traces['t1'].Errors -ne 2) { throw "t1 summary wrong" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-semver-solver-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 11,
    title: 'Backtracking dependency constraint solver with conflict diagnosis',
    fileName: 'solution.ps1',
    prerequisites: ['ps-log-correlator-v1'],
    brief: [
      'Define `function Resolve-PackagePlan { param([hashtable]$Registry, [hashtable]$RootDeps) }` under `Set-StrictMode -Version Latest`.',
      '- `$Registry` maps package name to hashtable of version strings (`"1.0.0"`, `"1.2.0"`, `"2.0.0"`) -> hashtable of transitive deps (`@{ depName = "^1.0.0" }`).',
      '- Constraints support `=X.Y.Z`, `>=X.Y.Z`, `<X.Y.Z`, and `^X.Y.Z` (standard SemVer caret) and space-separated AND clauses like `>=1.0.0 <2.0.0`.',
      '- Use backtracking search preferring the HIGHEST compatible SemVer version for each package.',
      '- Return `[pscustomobject]@{ Ok = [bool]; Selected = [ordered]@{}; Conflict = [string] }`.',
      '- When satisfiable: `Ok = $true`, `Selected` contains every required package mapped to its chosen version (sorted by package name), `Conflict = ""`.',
      '- When unsatisfiable: `Ok = $false`, `Selected = [ordered]@{}`, `Conflict` is a non-empty string naming a conflicting package.',
    ].join('\n'),
    reference: `function Resolve-PackagePlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Registry,
        [Parameter(Mandatory)][hashtable]$RootDeps
    )
    Set-StrictMode -Version Latest
    $parseVer = {
        param([string]$v)
        $p = $v.Trim() -split '\\.'
        if ($p.Count -ne 3) { throw "Bad version: $v" }
        return [int[]]@([int]$p[0], [int]$p[1], [int]$p[2])
    }
    $cmpVer = {
        param([int[]]$a, [int[]]$b)
        for ($i = 0; $i -lt 3; $i++) {
            if ($a[$i] -ne $b[$i]) { return $a[$i].CompareTo($b[$i]) }
        }
        return 0
    }
    $matchOne = {
        param([string]$verStr, [string]$clause)
        $v = & $parseVer $verStr
        if ($clause.StartsWith('>=')) { return ((& $cmpVer $v (& $parseVer $clause.Substring(2))) -ge 0) }
        if ($clause.StartsWith('<=')) { return ((& $cmpVer $v (& $parseVer $clause.Substring(2))) -le 0) }
        if ($clause.StartsWith('>'))  { return ((& $cmpVer $v (& $parseVer $clause.Substring(1))) -gt 0) }
        if ($clause.StartsWith('<'))  { return ((& $cmpVer $v (& $parseVer $clause.Substring(1))) -lt 0) }
        if ($clause.StartsWith('='))  { return ((& $cmpVer $v (& $parseVer $clause.Substring(1))) -eq 0) }
        if ($clause.StartsWith('^')) {
            $b = & $parseVer $clause.Substring(1)
            if ((& $cmpVer $v $b) -lt 0) { return $false }
            if ($b[0] -gt 0) { return ($v[0] -eq $b[0]) }
            if ($b[1] -gt 0) { return ($v[0] -eq 0 -and $v[1] -eq $b[1]) }
            return ((& $cmpVer $v $b) -eq 0)
        }
        return ((& $cmpVer $v (& $parseVer $clause)) -eq 0)
    }
    $matchesAll = {
        param([string]$verStr, [string[]]$specs)
        foreach ($s in $specs) {
            foreach ($tok in ($s.Trim() -split '\\s+')) {
                if (-not (& $matchOne $verStr $tok)) { return $false }
            }
        }
        return $true
    }
    $lastConflict = ''
    $solve = $null
    $solve = {
        param([hashtable]$chosen, [hashtable]$constraints)
        $pending = $null
        $cKeys = @($constraints.Keys | Sort-Object)
        foreach ($k in $cKeys) {
            if (-not $chosen.ContainsKey($k)) { $pending = $k; break }
        }
        if ($null -eq $pending) { return $chosen }
        if (-not $Registry.ContainsKey($pending)) {
            $script:lastConflict = $pending
            return $null
        }
        $vers = @($Registry[$pending].Keys)
        $sortedVers = @($vers | Sort-Object -Descending -Property @{ Expression = { $x = & $parseVer $_; $x[0] * 1000000 + $x[1] * 1000 + $x[2] } })
        $reqList = [string[]]$constraints[$pending].ToArray()
        $matchedAny = $false
        foreach ($cand in $sortedVers) {
            if (-not (& $matchesAll $cand $reqList)) { continue }
            $matchedAny = $true
            $nextChosen = $chosen.Clone()
            $nextChosen[$pending] = $cand
            $nextConstraints = @{}
            foreach ($ck in $constraints.Keys) {
                $nextConstraints[$ck] = [System.Collections.Generic.List[string]]::new($constraints[$ck])
            }
            $deps = $Registry[$pending][$cand]
            $ok = $true
            if ($null -ne $deps) {
                foreach ($dk in $deps.Keys) {
                    if (-not $nextConstraints.ContainsKey($dk)) {
                        $nextConstraints[$dk] = [System.Collections.Generic.List[string]]::new()
                    }
                    $nextConstraints[$dk].Add([string]$deps[$dk])
                    if ($nextChosen.ContainsKey($dk)) {
                        if (-not (& $matchesAll $nextChosen[$dk] ([string[]]$nextConstraints[$dk].ToArray()))) {
                            $script:lastConflict = $dk
                            $ok = $false
                            break
                        }
                    }
                }
            }
            if (-not $ok) { continue }
            $res = & $solve $nextChosen $nextConstraints
            if ($null -ne $res) { return $res }
        }
        if (-not $matchedAny) { $script:lastConflict = $pending }
        return $null
    }
    $initConstraints = @{}
    foreach ($rk in $RootDeps.Keys) {
        $list = [System.Collections.Generic.List[string]]::new()
        $list.Add([string]$RootDeps[$rk])
        $initConstraints[$rk] = $list
    }
    $script:lastConflict = ''
    $sol = & $solve @{} $initConstraints
    if ($null -eq $sol) {
        return [pscustomobject]@{ Ok = $false; Selected = [ordered]@{}; Conflict = $script:lastConflict }
    }
    $ordered = [ordered]@{}
    foreach ($k in ($sol.Keys | Sort-Object)) { $ordered[$k] = $sol[$k] }
    return [pscustomobject]@{ Ok = $true; Selected = $ordered; Conflict = '' }
}
`,
    harness(seed, nonce = String(seed)) {
      const targetCore = seed === 1 ? '1.1.0' : '1.2.0';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$reg = @{
    app  = @{
        '2.0.0' = @{ core = '^2.0.0' }
        '1.5.0' = @{ core = '^1.0.0' }
    }
    plug = @{
        '1.0.0' = @{ core = '>=1.0.0 <2.0.0' }
    }
    core = @{
        '2.0.0' = @{}
        '${targetCore}' = @{}
        '1.0.0' = @{}
    }
}
$r = Resolve-PackagePlan -Registry $reg -RootDeps @{ app = '>=1.0.0'; plug = '^1.0.0' }
if (-not $r.Ok) { throw "Expected backtrack solution" }
if ($r.Selected['app'] -ne '1.5.0' -or $r.Selected['core'] -ne '${targetCore}') { throw "Bad plan: $($r.Selected | ConvertTo-Json -Compress)" }
$bad = Resolve-PackagePlan -Registry $reg -RootDeps @{ app = '=2.0.0'; plug = '^1.0.0' }
if ($bad.Ok -or [string]::IsNullOrWhiteSpace($bad.Conflict)) { throw "Conflict not diagnosed" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'ps-template-engine-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 12,
    title: 'Sandboxed mustache-style template engine with escaping & strict mode',
    fileName: 'solution.ps1',
    prerequisites: ['ps-semver-solver-v1'],
    brief: [
      'Define `function Render-SafeTemplate { param([string]$Template, [hashtable]$Data, [switch]$Strict) }` under `Set-StrictMode -Version Latest`.',
      '- Zero code execution (pure token/block parser).',
      '- `{{key}}` (supports dotted paths `user.name` and `.` for current `#each` item): HTML-escape `& < > " \'` (`&amp; &lt; &gt; &quot; &#39;`).',
      '- `{{{key}}}`: raw unescaped interpolation.',
      '- `{{#if key}}...{{/if}}` and optional `{{else}}`: renders truthy branch when value is non-null, non-false, non-empty string, non-zero, non-empty collection.',
      '- `{{#each listKey}}...{{/each}}`: iterates array items; inside body, `.` resolves to current item and keys check current item (if hashtable) before outer scope.',
      '- Nested blocks must work. Throw on unclosed/mismatched block tags, and when `-Strict` is set throw on missing interpolation keys.',
    ].join('\n'),
    reference: `function Render-SafeTemplate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Template,
        [Parameter(Mandatory)][hashtable]$Data,
        [switch]$Strict
    )
    Set-StrictMode -Version Latest
    $htmlEsc = {
        param([string]$s)
        $s.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;').Replace('"','&quot;').Replace("'",'&#39;')
    }
    $resolve = {
        param([string]$expr, [object[]]$scopes)
        $expr = $expr.Trim()
        if ($expr -eq '.') { return @{ Found = $true; Value = $scopes[$scopes.Count - 1] } }
        $parts = $expr -split '\\.'
        for ($s = $scopes.Count - 1; $s -ge 0; $s--) {
            $cur = $scopes[$s]
            $ok = $true
            foreach ($p in $parts) {
                if ($cur -is [hashtable] -and $cur.ContainsKey($p)) {
                    $cur = $cur[$p]
                } elseif ($null -ne $cur -and $cur.PSObject.Properties[$p]) {
                    $cur = $cur.PSObject.Properties[$p].Value
                } else {
                    $ok = $false; break
                }
            }
            if ($ok) { return @{ Found = $true; Value = $cur } }
        }
        return @{ Found = $false; Value = $null }
    }
    $isTruthy = {
        param($v)
        if ($null -eq $v) { return $false }
        if ($v -is [bool]) { return $v }
        if ($v -is [string]) { return ($v.Length -gt 0) }
        if ($v -is [int] -or $v -is [long] -or $v -is [double]) { return ($v -ne 0) }
        if ($v -is [System.Collections.ICollection]) { return ($v.Count -gt 0) }
        return $true
    }
    $tokens = [System.Collections.Generic.List[object]]::new()
    $pos = 0
    $rx = [regex]'\\{\\{\\{([^}]+)\\}\\}\\}|\\{\\{([^}]+)\\}\\}'
    foreach ($m in $rx.Matches($Template)) {
        if ($m.Index -gt $pos) {
            $tokens.Add([pscustomobject]@{ Kind = 'text'; Val = $Template.Substring($pos, $m.Index - $pos) })
        }
        if ($m.Groups[1].Success) {
            $tokens.Add([pscustomobject]@{ Kind = 'raw'; Val = $m.Groups[1].Value.Trim() })
        } else {
            $inner = $m.Groups[2].Value.Trim()
            if ($inner.StartsWith('#if ')) { $tokens.Add([pscustomobject]@{ Kind = 'if'; Val = $inner.Substring(4).Trim() }) }
            elseif ($inner -eq 'else') { $tokens.Add([pscustomobject]@{ Kind = 'else'; Val = '' }) }
            elseif ($inner -eq '/if') { $tokens.Add([pscustomobject]@{ Kind = 'endif'; Val = '' }) }
            elseif ($inner.StartsWith('#each ')) { $tokens.Add([pscustomobject]@{ Kind = 'each'; Val = $inner.Substring(6).Trim() }) }
            elseif ($inner -eq '/each') { $tokens.Add([pscustomobject]@{ Kind = 'endeach'; Val = '' }) }
            else { $tokens.Add([pscustomobject]@{ Kind = 'esc'; Val = $inner }) }
        }
        $pos = $m.Index + $m.Length
    }
    if ($pos -lt $Template.Length) {
        $tokens.Add([pscustomobject]@{ Kind = 'text'; Val = $Template.Substring($pos) })
    }
    $idxRef = [ref]0
    $parseBlock = $null
    $parseBlock = {
        param([string[]]$stopKinds)
        $nodes = [System.Collections.Generic.List[object]]::new()
        while ($idxRef.Value -lt $tokens.Count) {
            $tok = $tokens[$idxRef.Value]
            if ($stopKinds -contains $tok.Kind) { return ,@($nodes.ToArray()) }
            $idxRef.Value++
            if ($tok.Kind -eq 'if') {
                $thenNodes = & $parseBlock @('else', 'endif')
                $elseNodes = @()
                if ($idxRef.Value -ge $tokens.Count) { throw "Unclosed #if block" }
                if ($tokens[$idxRef.Value].Kind -eq 'else') {
                    $idxRef.Value++
                    $elseNodes = & $parseBlock @('endif')
                }
                if ($idxRef.Value -ge $tokens.Count -or $tokens[$idxRef.Value].Kind -ne 'endif') { throw "Unclosed #if block" }
                $idxRef.Value++
                $nodes.Add([pscustomobject]@{ Kind = 'if'; Expr = $tok.Val; Then = $thenNodes; Else = $elseNodes })
            } elseif ($tok.Kind -eq 'each') {
                $body = & $parseBlock @('endeach')
                if ($idxRef.Value -ge $tokens.Count -or $tokens[$idxRef.Value].Kind -ne 'endeach') { throw "Unclosed #each block" }
                $idxRef.Value++
                $nodes.Add([pscustomobject]@{ Kind = 'each'; Expr = $tok.Val; Body = $body })
            } elseif ($tok.Kind -in @('else','endif','endeach')) {
                throw "Unexpected closing tag: $($tok.Kind)"
            } else {
                $nodes.Add($tok)
            }
        }
        return ,@($nodes.ToArray())
    }
    $ast = & $parseBlock @()
    $evalNodes = $null
    $evalNodes = {
        param([object[]]$nodes, [object[]]$scopes)
        $sb = [System.Text.StringBuilder]::new()
        foreach ($n in $nodes) {
            switch ($n.Kind) {
                'text' { [void]$sb.Append($n.Val) }
                'esc' {
                    $r = & $resolve $n.Val $scopes
                    if (-not $r.Found) { if ($Strict) { throw "Missing key: $($n.Val)" } }
                    elseif ($null -ne $r.Value) { [void]$sb.Append((& $htmlEsc ([string]$r.Value))) }
                }
                'raw' {
                    $r = & $resolve $n.Val $scopes
                    if (-not $r.Found) { if ($Strict) { throw "Missing key: $($n.Val)" } }
                    elseif ($null -ne $r.Value) { [void]$sb.Append([string]$r.Value) }
                }
                'if' {
                    $r = & $resolve $n.Expr $scopes
                    $branch = if ($r.Found -and (& $isTruthy $r.Value)) { $n.Then } else { $n.Else }
                    [void]$sb.Append((& $evalNodes $branch $scopes))
                }
                'each' {
                    $r = & $resolve $n.Expr $scopes
                    if ($r.Found -and $null -ne $r.Value) {
                        foreach ($item in @($r.Value)) {
                            [void]$sb.Append((& $evalNodes $n.Body ($scopes + @($item))))
                        }
                    }
                }
            }
        }
        return $sb.ToString()
    }
    return (& $evalNodes $ast @($Data))
}
`,
    harness(seed, nonce = String(seed)) {
      const name = seed === 1 ? '<Alice & "Bob">' : '<Root & "Ops">';
      const escName = seed === 1 ? '&lt;Alice &amp; &quot;Bob&quot;&gt;' : '&lt;Root &amp; &quot;Ops&quot;&gt;';
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$tpl = '<h1>{{user.name}}</h1>{{{raw}}}<ul>{{#each items}}<li>{{#if active}}{{label}}{{else}}off{{/if}}</li>{{/each}}</ul>'
$out = Render-SafeTemplate -Template $tpl -Strict -Data @{
    user = @{ name = '${name}' }
    raw = '<b>ok</b>'
    items = @(@{ label = 'a<1'; active = $true }, @{ label = 'b'; active = $false })
}
$want = '<h1>${escName}</h1><b>ok</b><ul><li>a&lt;1</li><li>off</li></ul>'
if ($out -ne $want) { throw "Template mismatch: $out" }
$threw = $false
try { [void](Render-SafeTemplate -Template '{{missing}}' -Data @{} -Strict) } catch { $threw = $true }
if (-not $threw) { throw "Strict missing key must throw" }
$threw2 = $false
try { [void](Render-SafeTemplate -Template '{{#if x}}hi' -Data @{ x = $true }) } catch { $threw2 = $true }
if (-not $threw2) { throw "Unclosed block must throw" }
Write-Output "PASS:${nonce}"
`;
    },
  },
];
