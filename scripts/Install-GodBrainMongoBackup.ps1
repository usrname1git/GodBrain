# Register the daily GodBrainMongoBackup scheduled task (current user, Limited, hidden via run_hidden.exe).
# Runs daily at 04:00 (StartWhenAvailable catches up if the machine was asleep).
# Skips automatically if cs2.exe is actively running.

[CmdletBinding()]
param(
    [string]$At = "04:00",
    [switch]$Unregister,
    [switch]$Disable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$taskName = "GodBrainMongoBackup"
$repo = Split-Path -Parent $PSScriptRoot
$backupScript = Join-Path $PSScriptRoot "Backup-GodBrainMongo.ps1"

if ($Unregister) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task $taskName"
    return
}

if (-not (Test-Path -LiteralPath $backupScript)) {
    throw "Missing $backupScript"
}

$hidden = Join-Path $repo "godbrain_core\cpp_tools\run_hidden.exe"
if (-not (Test-Path -LiteralPath $hidden)) {
    throw "Missing $hidden (run Install-GodBrainWatch.ps1 or build run_hidden.cpp first)"
}

$pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
$shell = if ($pwsh) { $pwsh.Source } else { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

$action = New-ScheduledTaskAction -Execute $hidden `
    -Argument "`"$shell`" -NoProfile -WindowStyle Hidden -NonInteractive -File `"$backupScript`" -RepoRoot `"$repo`"" `
    -WorkingDirectory $repo

$trigger = New-ScheduledTaskTrigger -Daily -At $At
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
$settings.Enabled = (-not [bool]$Disable)

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

Write-Host "Registered $taskName for $env:USERNAME daily at $At (StartWhenAvailable=True, enabled=$(-not [bool]$Disable))."
Write-Host "Logs/status: $(Join-Path $repo 'logs\last-mongo-backup.json')"
Write-Host "Remove with: .\scripts\Install-GodBrainMongoBackup.ps1 -Unregister"
