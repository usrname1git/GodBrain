# Restore or verify a GodBrain MongoDB backup snapshot (local folder or private GitHub Release).
# - Verifies every archive's SHA-256 against manifest.json before touching MongoDB.
# - Use -VerifyOnly to restore into temporary scratch DBs, compare collection/document counts, and drop scratch DBs.
# - Live restores require explicit -ConfirmLiveRestore.

[CmdletBinding()]
param(
    [string]$Tag = "latest",
    [string]$LocalDir = "",
    [string]$RemoteRepo = "usrname1git/godbrain-vault-backup",
    [string]$GhUser = "usrname1git",
    [string[]]$Databases = @(),
    [string]$MongoUri = $(if ($env:MONGODB_URI) { $env:MONGODB_URI } else { "mongodb://127.0.0.1:27017" }),
    [switch]$VerifyOnly,
    [switch]$ConfirmLiveRestore
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $VerifyOnly -and -not $ConfirmLiveRestore) {
    throw "Specify either -VerifyOnly (safe scratch-DB verification) or -ConfirmLiveRestore (replaces live DBs)."
}
if ($VerifyOnly -and $ConfirmLiveRestore) {
    throw "Cannot combine -VerifyOnly and -ConfirmLiveRestore."
}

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

$mongorestore = Resolve-ToolPath -Name "mongorestore" -Candidates @(
    "C:\Tools\mongodb-database-tools\bin\mongorestore.exe"
)
if (-not $mongorestore) {
    throw "mongorestore.exe not found. Expected C:\Tools\mongodb-database-tools\bin\mongorestore.exe or PATH."
}

$mongosh = Resolve-ToolPath -Name "mongosh" -Candidates @(
    (Join-Path $env:LOCALAPPDATA "Programs\mongosh\mongosh.exe")
)
if ($VerifyOnly -and -not $mongosh) {
    throw "mongosh.exe is required for -VerifyOnly count verification."
}

$tempDownloadDir = $null
$sourceDir = $LocalDir

try {
    if ([string]::IsNullOrWhiteSpace($sourceDir)) {
        $gh = Resolve-ToolPath -Name "gh" -Candidates @("C:\Program Files\GitHub CLI\gh.exe")
        if (-not $gh) { throw "gh.exe not found." }

        $prevGhToken = $env:GH_TOKEN
        $scopedToken = & $gh auth token --user $GhUser 2>$null
        if ([string]::IsNullOrWhiteSpace($scopedToken)) {
            throw "Failed to retrieve gh auth token for user '$GhUser'."
        }
        $env:GH_TOKEN = $scopedToken.Trim()
        try {
            $resolvedTag = $Tag
            if ($resolvedTag -eq "latest") {
                $listRaw = & $gh release list --repo $RemoteRepo --limit 50 --json tagName 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "Failed to list releases in $RemoteRepo`: $($listRaw -join ' ')"
                }
                $relList = @(($listRaw -join "`n") | ConvertFrom-Json)
                $resolvedTag = ($relList | Where-Object { $_.tagName -match '^mongo-\d{8}-\d{6}Z$' } |
                    Sort-Object -Property tagName -Descending | Select-Object -First 1).tagName
                if (-not $resolvedTag) {
                    throw "No mongo-* backup releases found in $RemoteRepo."
                }
            }

            $tempDownloadDir = Join-Path $env:TEMP ("gb-mongo-restore-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
            New-Item -ItemType Directory -Path $tempDownloadDir -Force | Out-Null
            Write-Host "Downloading release '$resolvedTag' from $RemoteRepo..."
            $dlOut = & $gh release download $resolvedTag --repo $RemoteRepo --dir $tempDownloadDir 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "gh release download failed (exit $LASTEXITCODE): $($dlOut -join ' ')"
            }
            $sourceDir = $tempDownloadDir
        } finally {
            if ($null -eq $prevGhToken) {
                Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
            } else {
                $env:GH_TOKEN = $prevGhToken
            }
        }
    }

    $manifestPath = Join-Path $sourceDir "manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        throw "Missing manifest.json in $sourceDir"
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json

    $entries = @($manifest.databases | Where-Object { $_.present -eq $true })
    if ($Databases.Count -gt 0) {
        $entries = @($entries | Where-Object { $Databases -contains $_.name })
    }
    if ($entries.Count -eq 0) {
        throw "No matching present databases found in manifest."
    }

    # Verify SHA-256 of every archive before running mongorestore
    foreach ($entry in $entries) {
        $archivePath = Join-Path $sourceDir $entry.file
        if (-not (Test-Path -LiteralPath $archivePath)) {
            throw "Missing archive file: $archivePath"
        }
        $actualSha = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualSha -ne $entry.sha256.ToLowerInvariant()) {
            throw "SHA-256 mismatch for $($entry.file)! Expected $($entry.sha256), got $actualSha"
        }
        Write-Host "SHA-256 OK: $($entry.file) ($($actualSha.Substring(0, 12))...)"
    }

    if ($VerifyOnly) {
        $suffix = [guid]::NewGuid().ToString("N").Substring(0, 8)
        $createdScratch = [System.Collections.Generic.List[string]]::new()
        try {
            foreach ($entry in $entries) {
                $dbName = [string]$entry.name
                $scratchDb = "gb_verify_${dbName}_${suffix}"
                $createdScratch.Add($scratchDb)
                $archivePath = Join-Path $sourceDir $entry.file

                $out = & $mongorestore "--uri=$MongoUri" "--gzip" "--archive=$archivePath" `
                    "--nsFrom=$dbName.*" "--nsTo=$scratchDb.*" "--drop" 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "mongorestore failed for '$dbName' -> '$scratchDb' (exit $LASTEXITCODE): $($out -join ' ')"
                }

                # Compare collection names and document counts against manifest
                $verifyJs = @'
const target = process.env.GB_SCRATCH_DB;
const d = db.getSiblingDB(target);
const cols = {};
for (const c of d.getCollectionNames().sort()) {
  cols[c] = d.getCollection(c).countDocuments({});
}
print(JSON.stringify(cols));
'@
                $prevScratch = $env:GB_SCRATCH_DB
                $env:GB_SCRATCH_DB = $scratchDb
                try {
                    $raw = & $mongosh $MongoUri --quiet --eval $verifyJs 2>&1
                    if ($LASTEXITCODE -ne 0) {
                        throw "mongosh count check failed for '$scratchDb': $($raw -join ' ')"
                    }
                    $line = ($raw | Where-Object { $_ -is [string] -and $_.TrimStart().StartsWith("{") } | Select-Object -Last 1)
                    $restoredCols = $line | ConvertFrom-Json
                } finally {
                    if ($null -eq $prevScratch) {
                        Remove-Item Env:GB_SCRATCH_DB -ErrorAction SilentlyContinue
                    } else {
                        $env:GB_SCRATCH_DB = $prevScratch
                    }
                }

                foreach ($expectedCol in $entry.collections.PSObject.Properties) {
                    $restoredProp = $restoredCols.PSObject.Properties[$expectedCol.Name]
                    $actualCount = if ($restoredProp) { [int64]$restoredProp.Value } else { -1 }
                    $expectedCount = [int64]$expectedCol.Value
                    if ($actualCount -ne $expectedCount) {
                        throw "Count mismatch on $dbName.$($expectedCol.Name): expected $expectedCount, restored $actualCount"
                    }
                }
                Write-Host "VERIFIED RESTORE OK: $dbName ($($entry.collection_count) collections, $($entry.document_count) docs)"
            }
            Write-Host "All $($entries.Count) database(s) verified cleanly from backup tag '$($manifest.tag)'."
        } finally {
            foreach ($scratchDb in $createdScratch) {
                $prevScratch = $env:GB_SCRATCH_DB
                $env:GB_SCRATCH_DB = $scratchDb
                try {
                    & $mongosh $MongoUri --quiet --eval "db.getSiblingDB(process.env.GB_SCRATCH_DB).dropDatabase()" 2>&1 | Out-Null
                } finally {
                    if ($null -eq $prevScratch) {
                        Remove-Item Env:GB_SCRATCH_DB -ErrorAction SilentlyContinue
                    } else {
                        $env:GB_SCRATCH_DB = $prevScratch
                    }
                }
            }
        }
    } else {
        foreach ($entry in $entries) {
            $dbName = [string]$entry.name
            $archivePath = Join-Path $sourceDir $entry.file
            Write-Host "Restoring live database '$dbName' from $($entry.file)..."
            $out = & $mongorestore "--uri=$MongoUri" "--gzip" "--archive=$archivePath" "--nsInclude=$dbName.*" "--drop" 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "Live mongorestore failed for '$dbName' (exit $LASTEXITCODE): $($out -join ' ')"
            }
            Write-Host "Restored live database '$dbName' OK."
        }
        Write-Host "Live restore complete from backup tag '$($manifest.tag)'."
    }
} finally {
    if ($tempDownloadDir -and (Test-Path -LiteralPath $tempDownloadDir)) {
        Remove-Item -LiteralPath $tempDownloadDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
