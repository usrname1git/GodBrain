# Automated MongoDB backup for GodBrain:
# - Dumps production databases via mongodump (--archive --gzip)
# - Verifies gzip integrity and writes manifest.json + SHA256SUMS.txt
# - Uploads to a verified-PRIVATE GitHub repository as Release assets (no git history bloat)
# - Rotates local and remote snapshots only after a successful run
# - Skips while cs2.exe is actively running (unless -ForceDuringCs2)

[CmdletBinding()]
param(
    [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$BackupDir = "C:\Temp\Backup\MongoDB",
    [string[]]$Databases = @("godbrain", "godbrain_gym", "godbrain_gym_memory", "shared_brain"),
    [string]$RequiredDatabase = "godbrain",
    [string]$RemoteRepo = "usrname1git/godbrain-vault-backup",
    [string]$GhUser = "usrname1git",
    [int]$KeepLocal = 7,
    [int]$KeepRemote = 14,
    [string]$MongoUri = $(if ($env:MONGODB_URI) { $env:MONGODB_URI } else { "mongodb://127.0.0.1:27017" }),
    [switch]$SkipRemote,
    [switch]$ForceDuringCs2
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-ToolPath {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string[]]$Candidates = @()
    )
    foreach ($candidate in $Candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Test-GzipIntegrity {
    param([Parameter(Mandatory)][string]$Path)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        if ($fs.Length -lt 18) {
            throw "Archive too small ($($fs.Length) bytes): $Path"
        }
        $gz = New-Object System.IO.Compression.GZipStream($fs, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $buf = New-Object byte[] 65536
            $totalUncompressed = [int64]0
            while (($n = $gz.Read($buf, 0, $buf.Length)) -gt 0) {
                $totalUncompressed += $n
            }
            if ($totalUncompressed -le 0) {
                throw "Archive decompressed to 0 bytes: $Path"
            }
            return $totalUncompressed
        } finally {
            $gz.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
}

function Get-MongoInventory {
    param(
        [string]$MongoshPath,
        [string]$Uri,
        [string[]]$TargetDatabases
    )
    if (-not $MongoshPath) { return $null }
    $js = @'
const targets = JSON.parse(process.env.GB_TARGET_DBS || "[]");
const info = db.adminCommand({ buildInfo: 1 });
const listed = db.adminCommand({ listDatabases: 1 }).databases;
const existing = new Set(listed.map(d => d.name));
const out = { mongo_version: info.version || "", databases: {} };
for (const name of targets) {
  if (!existing.has(name)) {
    out.databases[name] = { present: false, collections: {} };
    continue;
  }
  const d = db.getSiblingDB(name);
  const cols = {};
  for (const c of d.getCollectionNames().sort()) {
    cols[c] = d.getCollection(c).countDocuments({});
  }
  out.databases[name] = { present: true, collections: cols };
}
print(JSON.stringify(out));
'@
    $prevTargets = $env:GB_TARGET_DBS
    $env:GB_TARGET_DBS = (ConvertTo-Json -InputObject @($TargetDatabases) -Compress)
    try {
        $raw = & $MongoshPath $Uri --quiet --eval $js 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "mongosh inventory probe failed (exit $LASTEXITCODE): $($raw -join ' ')"
        }
        $line = ($raw | Where-Object { $_ -is [string] -and $_.TrimStart().StartsWith("{") } | Select-Object -Last 1)
        if (-not $line) {
            throw "mongosh returned no JSON inventory"
        }
        return ($line | ConvertFrom-Json)
    } finally {
        if ($null -eq $prevTargets) {
            Remove-Item Env:GB_TARGET_DBS -ErrorAction SilentlyContinue
        } else {
            $env:GB_TARGET_DBS = $prevTargets
        }
    }
}

function Select-PruningCandidates {
    param(
        [string[]]$Tags,
        [int]$KeepCount
    )
    if ($KeepCount -lt 1) {
        throw "KeepCount must be at least 1"
    }
    $valid = @($Tags | Where-Object { $_ -match '^mongo-\d{8}-\d{6}Z$' } | Sort-Object -Descending)
    if ($valid.Count -le $KeepCount) {
        return
    }
    return $valid[$KeepCount..($valid.Count - 1)]
}

function Assert-PrivateGitHubRepo {
    param(
        [Parameter(Mandatory)][string]$GhPath,
        [Parameter(Mandatory)][string]$Repo
    )
    $raw = & $GhPath repo view $Repo --json name,isPrivate,url 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to inspect remote repo '$Repo': $($raw -join ' ')"
    }
    $info = ($raw -join "`n") | ConvertFrom-Json
    if ($info.isPrivate -ne $true) {
        throw "FAIL-CLOSED: Remote repo '$Repo' is NOT private (isPrivate=$($info.isPrivate)). Refusing upload."
    }
    return $info
}

function Write-BackupReceipt {
    param(
        [Parameter(Mandatory)][string]$LogsDir,
        [Parameter(Mandatory)][hashtable]$Payload,
        [Parameter(Mandatory)][string]$LogLine
    )
    New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null
    $receiptPath = Join-Path $LogsDir "last-mongo-backup.json"
    $tmpPath = "$receiptPath.tmp"
    $json = $Payload | ConvertTo-Json -Depth 8
    Set-Content -LiteralPath $tmpPath -Value $json -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmpPath -Destination $receiptPath -Force
    Add-Content -LiteralPath (Join-Path $LogsDir "mongo-backup.log") -Value $LogLine -Encoding utf8NoBOM
}

function Get-PriorOkState {
    param([string]$LogsDir)
    $receiptPath = Join-Path $LogsDir "last-mongo-backup.json"
    if (-not (Test-Path -LiteralPath $receiptPath)) { return @{} }
    try {
        $prev = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
        $res = @{}
        if ($prev.PSObject.Properties.Name -contains "last_ok_at_utc" -and $prev.last_ok_at_utc) {
            $res.last_ok_at_utc = [string]$prev.last_ok_at_utc
        }
        if ($prev.PSObject.Properties.Name -contains "last_ok_tag" -and $prev.last_ok_tag) {
            $res.last_ok_tag = [string]$prev.last_ok_tag
        }
        return $res
    } catch {
        return @{}
    }
}

# Allow dot-sourcing for offline unit tests without executing the live backup.
if ($MyInvocation.InvocationName -eq ".") {
    return
}

$logsDir = Join-Path $RepoRoot "logs"
$priorOk = Get-PriorOkState -LogsDir $logsDir
$nowUtc = (Get-Date).ToUniversalTime()
$atUtc = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
$tag = "mongo-" + $nowUtc.ToString("yyyyMMdd-HHmmssZ")

$mutex = New-Object System.Threading.Mutex($false, "Local\GodBrainMongoBackup")
$hasLock = $false
try {
    $hasLock = $mutex.WaitOne(0)
    if (-not $hasLock) {
        Write-Warning "Another GodBrain MongoDB backup is already running."
        exit 0
    }

    if (-not $ForceDuringCs2) {
        $cs2 = Get-Process -Name "cs2" -ErrorAction SilentlyContinue
        if ($cs2) {
            $receipt = [ordered]@{
                status         = "skipped_cs2"
                at_utc         = $atUtc
                tag            = $null
                last_ok_at_utc = $priorOk.last_ok_at_utc
                last_ok_tag    = $priorOk.last_ok_tag
                remote_repo    = if ($SkipRemote) { $null } else { $RemoteRepo }
                error          = $null
            }
            Write-BackupReceipt -LogsDir $logsDir -Payload $receipt -LogLine "$atUtc SKIPPED_CS2 cs2.exe active"
            Write-Host "Skipped MongoDB backup: cs2.exe is currently running."
            exit 0
        }
    }

    $mongodump = Resolve-ToolPath -Name "mongodump" -Candidates @(
        "C:\Tools\mongodb-database-tools\bin\mongodump.exe"
    )
    if (-not $mongodump) {
        throw "mongodump.exe not found. Expected C:\Tools\mongodb-database-tools\bin\mongodump.exe or PATH."
    }

    $mongosh = Resolve-ToolPath -Name "mongosh" -Candidates @(
        (Join-Path $env:LOCALAPPDATA "Programs\mongosh\mongosh.exe")
    )

    $gh = $null
    if (-not $SkipRemote) {
        $gh = Resolve-ToolPath -Name "gh" -Candidates @(
            "C:\Program Files\GitHub CLI\gh.exe"
        )
        if (-not $gh) {
            throw "gh.exe not found on PATH or C:\Program Files\GitHub CLI\gh.exe."
        }
    }

    $inventory = Get-MongoInventory -MongoshPath $mongosh -Uri $MongoUri -TargetDatabases $Databases
    if (-not $inventory) {
        throw "mongosh.exe is required to verify database inventory before backup."
    }

    $reqEntry = $inventory.databases.PSObject.Properties[$RequiredDatabase]
    if (-not $reqEntry -or -not $reqEntry.Value.present) {
        throw "Required database '$RequiredDatabase' does not exist in MongoDB."
    }
    $reqColCount = @($reqEntry.Value.collections.PSObject.Properties).Count
    if ($reqColCount -lt 1) {
        throw "Required database '$RequiredDatabase' has 0 collections; refusing empty backup."
    }

    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
    $stagingDir = Join-Path $BackupDir ".staging-$tag"
    $finalDir = Join-Path $BackupDir $tag
    New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null

    $dbRecords = [System.Collections.Generic.List[object]]::new()
    $uploadFiles = [System.Collections.Generic.List[string]]::new()
    $checksumLines = [System.Collections.Generic.List[string]]::new()
    $totalBytes = [int64]0

    try {
        foreach ($dbName in $Databases) {
            $entryProp = $inventory.databases.PSObject.Properties[$dbName]
            $present = ($null -ne $entryProp -and $entryProp.Value.present -eq $true)
            if (-not $present) {
                $dbRecords.Add([ordered]@{
                    name        = $dbName
                    present     = $false
                    file        = $null
                    bytes       = 0
                    sha256      = $null
                    collections = @{}
                })
                continue
            }

            $fileName = "$dbName.archive.gz"
            $archivePath = Join-Path $stagingDir $fileName
            $dumpOut = & $mongodump "--uri=$MongoUri" "--db=$dbName" "--archive=$archivePath" "--gzip" 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $archivePath)) {
                throw "mongodump failed for '$dbName' (exit $LASTEXITCODE): $($dumpOut -join ' ')"
            }

            $uncompressedBytes = Test-GzipIntegrity -Path $archivePath
            $item = Get-Item -LiteralPath $archivePath
            $sha256 = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
            $totalBytes += $item.Length

            $colsMap = [ordered]@{}
            $docTotal = [int64]0
            foreach ($cp in $entryProp.Value.collections.PSObject.Properties) {
                $colsMap[$cp.Name] = [int64]$cp.Value
                $docTotal += [int64]$cp.Value
            }

            $dbRecords.Add([ordered]@{
                name               = $dbName
                present            = $true
                file               = $fileName
                bytes              = $item.Length
                uncompressed_bytes = $uncompressedBytes
                sha256             = $sha256
                collection_count   = $colsMap.Count
                document_count     = $docTotal
                collections        = $colsMap
            })
            $checksumLines.Add("$sha256  $fileName")
            $uploadFiles.Add($archivePath)
        }

        $manifest = [ordered]@{
            schema_version  = 1
            tag             = $tag
            created_at_utc  = $atUtc
            host            = $env:COMPUTERNAME
            mongo_version   = [string]$inventory.mongo_version
            mongodump_tool  = (& $mongodump --version | Select-Object -First 1).Trim()
            total_bytes     = $totalBytes
            databases       = @($dbRecords)
        }

        $manifestPath = Join-Path $stagingDir "manifest.json"
        $sumsPath = Join-Path $stagingDir "SHA256SUMS.txt"
        Set-Content -LiteralPath $manifestPath -Value ($manifest | ConvertTo-Json -Depth 8) -Encoding utf8NoBOM
        Set-Content -LiteralPath $sumsPath -Value ($checksumLines -join "`n") -Encoding utf8NoBOM

        Move-Item -LiteralPath $stagingDir -Destination $finalDir
    } catch {
        Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }

    # Re-point upload paths to the finalized directory
    $finalUploadFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($rec in $dbRecords) {
        if ($rec.present -and $rec.file) {
            $finalUploadFiles.Add((Join-Path $finalDir $rec.file))
        }
    }
    $finalUploadFiles.Add((Join-Path $finalDir "manifest.json"))
    $finalUploadFiles.Add((Join-Path $finalDir "SHA256SUMS.txt"))

    $remoteUrl = $null
    $remoteRetained = $null
    if (-not $SkipRemote) {
        $prevGhToken = $env:GH_TOKEN
        $scopedToken = & $gh auth token --user $GhUser 2>$null
        if ([string]::IsNullOrWhiteSpace($scopedToken)) {
            throw "Failed to retrieve gh auth token for user '$GhUser'."
        }
        $env:GH_TOKEN = $scopedToken.Trim()
        try {
            $repoInfo = Assert-PrivateGitHubRepo -GhPath $gh -Repo $RemoteRepo

            $bt = '`'
            $noteLines = @(
                "Automated GodBrain MongoDB backup ($bt$tag$bt)",
                "",
                "- Host: $bt$($env:COMPUTERNAME)$bt",
                "- MongoDB: $bt$($inventory.mongo_version)$bt",
                "- Total compressed size: $([math]::Round($totalBytes / 1MB, 2)) MB",
                "",
                "| Database | Collections | Documents | Size (MB) | SHA-256 (prefix) |",
                "| --- | ---: | ---: | ---: | --- |"
            )
            foreach ($rec in $dbRecords) {
                if ($rec.present) {
                    $mb = [math]::Round($rec.bytes / 1MB, 2)
                    $shortSha = $rec.sha256.Substring(0, 12)
                    $noteLines += "| $bt$($rec.name)$bt | $($rec.collection_count) | $($rec.document_count) | $mb | $bt$shortSha$bt |"
                }
            }
            $notes = $noteLines -join "`n"

            $ghArgs = @(
                "release", "create", $tag,
                "--repo", $RemoteRepo,
                "--title", "MongoDB Backup $tag",
                "--notes", $notes
            ) + @($finalUploadFiles)

            $relOut = & $gh @ghArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "gh release create failed (exit $LASTEXITCODE): $($relOut -join ' ')"
            }
            $remoteUrl = ($relOut | Where-Object { $_ -match '^https://' } | Select-Object -Last 1)
            if (-not $remoteUrl) { $remoteUrl = "$($repoInfo.url)/releases/tag/$tag" }

            # Prune old remote releases only after the new upload succeeded
            $listRaw = & $gh release list --repo $RemoteRepo --limit 100 --json tagName 2>&1
            if ($LASTEXITCODE -eq 0) {
                $relList = @(($listRaw -join "`n") | ConvertFrom-Json)
                $allRemoteTags = @($relList | ForEach-Object { $_.tagName })
                $toDeleteRemote = @(Select-PruningCandidates -Tags $allRemoteTags -KeepCount $KeepRemote)
                foreach ($oldTag in $toDeleteRemote) {
                    & $gh release delete $oldTag --repo $RemoteRepo --yes --cleanup-tag 2>&1 | Out-Null
                }
                $remoteRetained = (@($allRemoteTags | Where-Object { $_ -match '^mongo-\d{8}-\d{6}Z$' }).Count - $toDeleteRemote.Count)
            }
        } finally {
            if ($null -eq $prevGhToken) {
                Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
            } else {
                $env:GH_TOKEN = $prevGhToken
            }
        }
    }

    # Prune old local backups only after everything succeeded
    $localDirs = @(Get-ChildItem -LiteralPath $BackupDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^mongo-\d{8}-\d{6}Z$' })
    $toDeleteLocal = @(Select-PruningCandidates -Tags @($localDirs | ForEach-Object { $_.Name }) -KeepCount $KeepLocal)
    foreach ($oldName in $toDeleteLocal) {
        Remove-Item -LiteralPath (Join-Path $BackupDir $oldName) -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Clean stale staging dirs older than 24h
    Get-ChildItem -LiteralPath $BackupDir -Directory -Filter ".staging-*" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -lt $nowUtc.AddHours(-24) } |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

    $localRetained = $localDirs.Count - $toDeleteLocal.Count

    $receipt = [ordered]@{
        status          = "ok"
        at_utc          = $atUtc
        tag             = $tag
        last_ok_at_utc  = $atUtc
        last_ok_tag     = $tag
        local_dir       = $finalDir
        remote_repo     = if ($SkipRemote) { $null } else { $RemoteRepo }
        remote_url      = $remoteUrl
        total_bytes     = $totalBytes
        local_retained  = $localRetained
        remote_retained = $remoteRetained
        databases       = @($dbRecords | ForEach-Object {
            [ordered]@{
                name             = $_.name
                present          = $_.present
                bytes            = $_.bytes
                sha256           = $_.sha256
                collection_count = if ($_.present) { $_.collection_count } else { 0 }
                document_count   = if ($_.present) { $_.document_count } else { 0 }
            }
        })
        error           = $null
    }

    $mbTotal = [math]::Round($totalBytes / 1MB, 2)
    $logLine = "$atUtc OK tag=$tag bytes=$totalBytes (${mbTotal}MB) local=$localRetained remote=$(if ($SkipRemote) { 'skipped' } else { $remoteRetained })"
    Write-BackupReceipt -LogsDir $logsDir -Payload $receipt -LogLine $logLine
    Write-Host "Backup complete: $tag (${mbTotal} MB) -> $finalDir$(if ($remoteUrl) { " | $remoteUrl" })"
} catch {
    $errMsg = $_.Exception.Message
    $receipt = [ordered]@{
        status         = "failed"
        at_utc         = $atUtc
        tag            = $tag
        last_ok_at_utc = $priorOk.last_ok_at_utc
        last_ok_tag    = $priorOk.last_ok_tag
        remote_repo    = if ($SkipRemote) { $null } else { $RemoteRepo }
        error          = $errMsg
    }
    try {
        Write-BackupReceipt -LogsDir $logsDir -Payload $receipt -LogLine "$atUtc FAILED tag=$tag error=$errMsg"
    } catch {
        # Best effort logging
    }
    throw
} finally {
    if ($hasLock) {
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
