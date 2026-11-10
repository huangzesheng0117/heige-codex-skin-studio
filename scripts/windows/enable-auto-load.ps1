param(
    [ValidatePattern("^[a-z0-9][a-z0-9-]*$")][string]$Theme = "madoka-notebook",
    [ValidateRange(1024, 65535)][int]$Port = 9341,
    [switch]$NoStart,
    [switch]$DeferCurrentCodex
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib\common.ps1")
. (Join-Path $PSScriptRoot "lib\startup-registration.ps1")

$supervisor = Join-Path $PSScriptRoot "supervise-auto-load.ps1"
$studioRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$stateRoot = Join-Path $env:APPDATA "HeiGeCodexSkinStudio"
$pidPath = Join-Path $stateRoot "auto-load.pid"
$supervisorPidPath = Join-Path $stateRoot "auto-load-supervisor.pid"
$stopPath = Join-Path $stateRoot "auto-load.stop"
$disabledPath = Join-Path $stateRoot "auto-load.disabled"
$deferPath = Join-Path $stateRoot "auto-load.defer-pids"
$taskName = "HeiGeCodexSkinAutoLoad"
$powershell = (Get-Process -Id $PID).Path
# Both maintenance and logon start only the observer. ChatGPT continues to
# launch through its official entry points under the user's control.
$arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$supervisor`" -Theme `"$Theme`" -Port $Port"

function Start-SupervisorDetached {
    param(
        [Parameter(Mandatory = $true)][string]$ExecutablePath,
        [Parameter(Mandatory = $true)][string]$ArgumentList
    )

    # Ask the local WMI provider to create the process in the interactive user
    # session. Its process tree is independent of ChatGPT's job, so closing or
    # updating ChatGPT cannot terminate the automatic theme loader with it.
    if ($ExecutablePath.Contains('"')) {
        throw "The PowerShell executable path contains an unsupported quote."
    }
    $commandLine = "`"$ExecutablePath`" $ArgumentList"
    $created = Invoke-CimMethod `
        -ClassName Win32_Process `
        -MethodName Create `
        -Arguments @{ CommandLine = $commandLine } `
        -ErrorAction Stop
    if ($created.ReturnValue -ne 0 -or -not $created.ProcessId) {
        throw "Could not start the detached theme supervisor (Win32 error $($created.ReturnValue))."
    }
    return [int]$created.ProcessId
}

New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
Set-Content -LiteralPath $disabledPath -Value "restart" -Encoding ASCII

if (Test-Path -LiteralPath $pidPath) {
    Set-Content -LiteralPath $stopPath -Value "restart" -Encoding ASCII
}
for ($i = 0; $i -lt 600; $i++) {
    if (
        -not (Test-Path -LiteralPath $pidPath) -and
        -not (Test-Path -LiteralPath $supervisorPidPath)
    ) { break }
    Start-Sleep -Milliseconds 100
}

foreach ($processPidPath in @($pidPath, $supervisorPidPath)) {
    if (Test-Path -LiteralPath $processPidPath) {
        $ownerPid = Get-Content -LiteralPath $processPidPath -ErrorAction SilentlyContinue
        if (-not (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $processPidPath -Force
        }
    }
}
if ((Test-Path -LiteralPath $pidPath) -or (Test-Path -LiteralPath $supervisorPidPath)) {
    throw 'The existing theme loader is still exiting naturally. Stop markers were retained; retry enable after it exits. No task or app process was force-stopped.'
}
if (Test-Path -LiteralPath $stopPath) { Remove-Item -LiteralPath $stopPath -Force }
if (Test-Path -LiteralPath $disabledPath) { Remove-Item -LiteralPath $disabledPath -Force }

if ($DeferCurrentCodex) {
    $app = Get-CodexApp
    $currentPids = @(Get-CodexProcesses -AppPath $app | Select-Object -ExpandProperty Id)
    if ($currentPids.Count -gt 0 -and -not (Test-Cdp -Port $Port)) {
        Set-Content -LiteralPath $deferPath -Value $currentPids -Encoding ASCII
    } elseif (Test-Path -LiteralPath $deferPath) {
        Remove-Item -LiteralPath $deferPath -Force
    }
} elseif (Test-Path -LiteralPath $deferPath) {
    Remove-Item -LiteralPath $deferPath -Force
}

$registration = Set-ThemeStartupRegistration -StudioRoot $studioRoot -PowerShellPath $powershell -Theme $Theme -Port $Port -StateRoot $stateRoot
$startupMode = $registration.Mode
if (-not $NoStart) {
    $detachedSupervisorPid = Start-SupervisorDetached -ExecutablePath $powershell -ArgumentList $arguments
}

Write-Host "Automatic theme loading is enabled for the current user."
Write-Host "Theme: $Theme"
Write-Host "Startup mode: $startupMode"
Write-Host "Legacy desktop launcher migration: $($registration.DesktopShortcutMigration.Status)"
Write-Host "Native startup: $($registration.NativeState.Status); backup: $($registration.BackupPath)"
if ($detachedSupervisorPid) { Write-Host "Supervisor PID: $detachedSupervisorPid" }
