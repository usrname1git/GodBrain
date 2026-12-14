# Offline tests for GodBrain MongoDB backup/restore scripts (no live MongoDB writes or GitHub calls).

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptsDir = $PSScriptRoot
$targets = @(
    (Join-Path $scriptsDir "Backup-GodBrainMongo.ps1"),
    (Join-Path $scriptsDir "Restore-GodBrainMongo.ps1"),
    (Join-Path $scriptsDir "Install-GodBrainMongoBackup.ps1")
)

$failures = 0
function Assert-True {
    param([bool]$Cond, [string]$Message)
    if ($Cond) {
        Write-Host "PASS: $Message"
    } else {
        Write-Host "FAIL: $Message"
        $script:failures++
    }
}

# 1. PowerShell syntax parse check on all three scripts
foreach ($file in $targets) {
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors) | Out-Null
    Assert-True ($parseErrors.Count -eq 0) "Syntax parse clean: $(Split-Path -Leaf $file)"
}

# 2. Dot-source Backup-GodBrainMongo.ps1 to test pure helpers
. (Join-Path $scriptsDir "Backup-GodBrainMongo.ps1")

# 2a. Retention pruning selects only oldest matching mongo-* tags and ignores unrelated tags
$tags = @(
    "v1.0.0",
    "mongo-20261201-040000Z",
    "mongo-20261203-040000Z",
    "mongo-20261202-040000Z",
    "mongo-20261205-040000Z",
    "mongo-20261204-040000Z",
    "notes"
)
$prune = @(Select-PruningCandidates -Tags $tags -KeepCount 3)
Assert-True ($prune.Count -eq 2 -and $prune[0] -eq "mongo-20261202-040000Z" -and $prune[1] -eq "mongo-20261201-040000Z") `
    "Retention pruning keeps newest 3 mongo-* tags and ignores non-backup tags"

$pruneNone = @(Select-PruningCandidates -Tags @("mongo-20261205-040000Z") -KeepCount 7)
Assert-True ($pruneNone.Count -eq 0) "Retention pruning deletes nothing when below KeepCount"

# 2b. Gzip integrity verifier accepts valid gzip and rejects corrupted/truncated data
$tmpDir = Join-Path $env:TEMP ("gb-mongo-test-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
try {
    $goodGz = Join-Path $tmpDir "good.gz"
    $fs = [System.IO.File]::Create($goodGz)
    $gz = New-Object System.IO.Compression.GZipStream($fs, [System.IO.Compression.CompressionMode]::Compress)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("godbrain-bson-fixture-payload")
    $gz.Write($bytes, 0, $bytes.Length)
    $gz.Dispose()
    $fs.Dispose()

    $uncomp = Test-GzipIntegrity -Path $goodGz
    Assert-True ($uncomp -eq $bytes.Length) "Test-GzipIntegrity accepts valid gzip ($uncomp bytes)"

    $badGz = Join-Path $tmpDir "bad.gz"
    [System.IO.File]::WriteAllBytes($badGz, [byte[]](1..32))
    $rejected = $false
    try {
        Test-GzipIntegrity -Path $badGz | Out-Null
    } catch {
        $rejected = $true
    }
    Assert-True $rejected "Test-GzipIntegrity rejects corrupted non-gzip file"

    # 2c. Fail-closed privacy guard rejects a public repo response using a fake gh stub
    $fakeGh = Join-Path $tmpDir "fake-gh.cmd"
    Set-Content -LiteralPath $fakeGh -Value '@echo {"name":"x","isPrivate":false,"url":"https://github.com/u/x"}' -Encoding ascii
    $blockedPublic = $false
    try {
        Assert-PrivateGitHubRepo -GhPath $fakeGh -Repo "u/x" | Out-Null
    } catch {
        if ($_.Exception.Message -match "NOT private") { $blockedPublic = $true }
    }
    Assert-True $blockedPublic "Assert-PrivateGitHubRepo fails closed on public repo"

    Set-Content -LiteralPath $fakeGh -Value '@echo {"name":"x","isPrivate":true,"url":"https://github.com/u/x"}' -Encoding ascii
    $okRepo = Assert-PrivateGitHubRepo -GhPath $fakeGh -Repo "u/x"
    Assert-True ($okRepo.isPrivate -eq $true) "Assert-PrivateGitHubRepo passes on private repo"

    # 2d. Restore script refuses to run without -VerifyOnly or -ConfirmLiveRestore
    $refusedLive = $false
    try {
        & (Join-Path $scriptsDir "Restore-GodBrainMongo.ps1") -LocalDir $tmpDir 2>$null
    } catch {
        if ($_.Exception.Message -match "VerifyOnly|ConfirmLiveRestore") { $refusedLive = $true }
    }
    Assert-True $refusedLive "Restore-GodBrainMongo.ps1 refuses to run without explicit mode switch"
} finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    throw "$failures test(s) failed."
}
Write-Host "ALL TESTS PASSED."
