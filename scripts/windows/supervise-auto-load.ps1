param(
    [ValidatePattern("^[a-z0-9][a-z0-9-]*$")][string]$Theme = "madoka-notebook",
    [ValidateRange(1024, 65535)][int]$Port = 9341,
    [ValidateRange(1, 60)][int]$RestartDelaySeconds = 5,
    [switch]$LaunchOnStart
)

$ErrorActionPreference = "Stop"
# The watcher emits UTF-8 even under a Chinese legacy console code page.
# PowerShell uses Console.OutputEncoding when reading a native child pipe.
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding
. (Join-Path $PSScriptRoot "lib\common.ps1")
$ignoredCodexCliOverride = Disable-ExternalCodexCliOverride

$watcher = Join-Path $PSScriptRoot "auto-load.ps1"
$stateRoot = Join-Path $env:APPDATA "HeiGeCodexSkinStudio"
$logPath = Join-Path $stateRoot "auto-load.log"
$pidPath = Join-Path $stateRoot "auto-load-supervisor.pid"
$disabledPath = Join-Path $stateRoot "auto-load.disabled"
$mutexName = "Local\HeiGeCodexSkinStudioAutoLoadSupervisor"
$powershell = (Get-Process -Id $PID).Path

New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null

function Write-SupervisorLog {
    param([string]$Message)
    try {
        Add-Content -LiteralPath $logPath -Value "$(Get-Date -Format o) $Message" -Encoding UTF8
    } catch {
        # Logging must never stop the supervisor.
    }
}

function Invoke-SupervisorWatcher {
    & $powershell `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -WindowStyle Hidden `
        -File $watcher `
        -Theme $Theme `
        -Port $Port |
        ForEach-Object { Write-SupervisorLog "WATCHER OUTPUT $_" }
    return $LASTEXITCODE
}

function Invoke-SupervisorLoop {
    param([switch]$LaunchOnStart)

    # Keep the old argument compatible, but never proactively start the app.
    # The user starts ChatGPT from its official Windows entry point.
    Write-SupervisorLog 'BOOT observer only; waiting for the official ChatGPT entry point. Legacy LaunchOnStart is ignored.'

    while (-not (Test-Path -LiteralPath $disabledPath)) {
        try {
            $watcherExitCode = Invoke-SupervisorWatcher
        } catch {
            $watcherExitCode = 'exception'
            Write-SupervisorLog "SUPERVISOR watcher invocation failed: $($_.Exception.Message)"
        }
        if (Test-Path -LiteralPath $disabledPath) { break }
        Write-SupervisorLog (
            "SUPERVISOR watcher exited code=$watcherExitCode; " +
            "restarting in ${RestartDelaySeconds}s."
        )
        Start-Sleep -Seconds $RestartDelaySeconds
    }
}

$createdNew = $false
$mutex = [System.Threading.Mutex]::new($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-SupervisorLog "SUPERVISOR already running; duplicate process exiting."
    $mutex.Dispose()
    exit 0
}

try {
    Set-Content -LiteralPath $pidPath -Value $PID -Encoding ASCII
    Write-SupervisorLog "SUPERVISOR started pid=$PID theme=$Theme port=$Port launchOnStart=$LaunchOnStart."
    if (-not [string]::IsNullOrWhiteSpace($ignoredCodexCliOverride)) {
        Write-SupervisorLog "RUNTIME bundled Codex enforced; inherited CODEX_CLI_PATH was ignored for supervisor descendants."
    }

    Invoke-SupervisorLoop -LaunchOnStart:$LaunchOnStart
} finally {
    Write-SupervisorLog "SUPERVISOR stopped pid=$PID."
    if (Test-Path -LiteralPath $pidPath) {
        $ownerPid = Get-Content -LiteralPath $pidPath -ErrorAction SilentlyContinue
        if ("$ownerPid" -eq "$PID") { Remove-Item -LiteralPath $pidPath -Force }
    }
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
