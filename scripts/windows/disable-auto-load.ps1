$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib\startup-registration.ps1")
$stateRoot = Join-Path $env:APPDATA "HeiGeCodexSkinStudio"
$pidPath = Join-Path $stateRoot "auto-load.pid"
$supervisorPidPath = Join-Path $stateRoot "auto-load-supervisor.pid"
$stopPath = Join-Path $stateRoot "auto-load.stop"
$disabledPath = Join-Path $stateRoot "auto-load.disabled"
$deferPath = Join-Path $stateRoot "auto-load.defer-pids"
$runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
$runName = "HeiGeCodexSkinAutoLoad"
$taskName = "HeiGeCodexSkinAutoLoad"
$startupShortcut = Join-Path ([Environment]::GetFolderPath("Startup")) "$taskName.lnk"

if (Test-Path -LiteralPath $runKey) {
    Remove-ItemProperty -Path $runKey -Name $runName -ErrorAction SilentlyContinue
}
if (Test-Path -LiteralPath $startupShortcut) {
    Remove-Item -LiteralPath $startupShortcut -Force
}

New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
# Disable future triggers without stopping a running scheduled task. Its job
# may contain ChatGPT launched at logon, which must stay under user control.
Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue |
    Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
Set-Content -LiteralPath $disabledPath -Value "disable" -Encoding ASCII
Set-Content -LiteralPath $stopPath -Value "disable" -Encoding ASCII
for ($i = 0; $i -lt 100; $i++) {
    if (
        -not (Test-Path -LiteralPath $pidPath) -and
        -not (Test-Path -LiteralPath $supervisorPidPath)
    ) { break }
    Start-Sleep -Milliseconds 100
}

$registeredTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($registeredTask -and $registeredTask.State -eq 'Running') {
    Write-Warning 'The theme logon task is still exiting naturally; future triggers are disabled. No app/task process was force-stopped.'
}
# Keep the disabled registration. Unregistering a task that just changed state
# is unnecessary and could affect descendants launched under its job.

foreach ($processPidPath in @($pidPath, $supervisorPidPath)) {
    if (Test-Path -LiteralPath $processPidPath) {
        $ownerPid = Get-Content -LiteralPath $processPidPath -ErrorAction SilentlyContinue
        if (-not (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $processPidPath -Force
        }
    }
}

if (
    -not (Test-Path -LiteralPath $pidPath) -and
    -not (Test-Path -LiteralPath $supervisorPidPath)
) {
    if (Test-Path -LiteralPath $stopPath) { Remove-Item -LiteralPath $stopPath -Force }
    if (Test-Path -LiteralPath $disabledPath) { Remove-Item -LiteralPath $disabledPath -Force }
} else {
    Write-Warning "The stop markers were kept because an automatic-loader process is still running."
}
if (Test-Path -LiteralPath $deferPath) { Remove-Item -LiteralPath $deferPath -Force }
$nativeRestore = Restore-CodexNativeStartup -StateRoot $stateRoot
$studioRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$desktopMigration = Remove-LegacyThemeDesktopShortcut -StudioRoot $studioRoot -PowerShellPath (Get-Process -Id $PID).Path
Write-Host "Native startup: $($nativeRestore.Status); backup: $($nativeRestore.BackupPath)"
Write-Host "Legacy desktop launcher migration: $($desktopMigration.Status)"

Write-Host "Automatic theme loading is disabled."
Write-Host "The current Codex appearance is unchanged until Codex restarts or the skin is paused."
