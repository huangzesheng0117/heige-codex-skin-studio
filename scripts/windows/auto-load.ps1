param(
    [ValidatePattern("^[a-z0-9][a-z0-9-]*$")][string]$Theme = "madoka-notebook",
    [ValidateRange(1024, 65535)][int]$Port = 9341,
    [ValidateRange(1, 60)][int]$PollSeconds = 2,
    [ValidateRange(5, 300)][int]$HealthCheckSeconds = 15,
    [ValidateRange(1, 10)][int]$MaxRelaunchAttempts = 3,
    [ValidateRange(30, 3600)][int]$RelaunchWindowSeconds = 300,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
. (Join-Path $PSScriptRoot 'lib\auto-load-policy.ps1')
. (Join-Path $PSScriptRoot 'lib\visual-acceptance.ps1')
. (Join-Path $PSScriptRoot 'lib\fresh-start-policy.ps1')
. (Join-Path $PSScriptRoot 'lib\graceful-exit.ps1')
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding

$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$cli = Join-Path $root 'src\cli.mjs'
$stateRoot = Join-Path $env:APPDATA 'HeiGeCodexSkinStudio'
$logPath = Join-Path $stateRoot 'auto-load.log'
$pidPath = Join-Path $stateRoot 'auto-load.pid'
$stopPath = Join-Path $stateRoot 'auto-load.stop'
$deferPath = Join-Path $stateRoot 'auto-load.defer-pids'
$recoveryPath = Join-Path $stateRoot 'auto-load.recovery.json'
$layoutHistoryPath = Join-Path $stateRoot 'auto-load.layout-history'
$disabledPath = Join-Path $stateRoot 'auto-load.disabled'
$script:helperPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:watcherSessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
$mutexName = 'Local\HeiGeCodexSkinStudioAutoLoad'
New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null

function Write-AutoLoadLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $logPath -Value "$(Get-Date -Format o) $Message" -Encoding UTF8 } catch {}
}

function Write-StartupWait {
    param([string]$Key, [string]$Reason)
    $signature = "${Key}:$Reason"
    if ($script:lastStartupWait -ne $signature) {
        Write-AutoLoadLog "WAIT STARTUP identity=$Key $Reason; no shutdown attempt consumed."
        $script:lastStartupWait = $signature
    }
}

function Write-AppWindowObservation {
    param($Session)
    $window = $Session.WindowReadiness
    # IME and other auxiliary windows may appear on every keystroke. Only the
    # selected window and relevant Chromium main windows explain readiness.
    $candidates = ($window.Windows | Where-Object {
        $_.ClassName -eq 'Chrome_WidgetWin_1' -or "$($_.Handle)" -eq "$($window.Handle)"
    } | ForEach-Object {
        "handle=$($_.Handle),class=$($_.ClassName),visible=$($_.Visible),enabled=$($_.Enabled),hung=$($_.Hung)"
    } | Sort-Object) -join ';'
    $signature = "$($Session.Key):$($window.Ready):$($window.Mode):$($window.Handle):$($window.Reason):$($window.EvidenceKind):$candidates"
    if ($signature -eq $script:lastWindowObservationSignature) { return }
    Write-AutoLoadLog "WINDOW identity=$($Session.Key) ready=$($window.Ready) mode=$($window.Mode) handle=$($window.Handle) reason=$($window.Reason) evidence=$($window.EvidenceKind) readyAt=$($window.ReadyAtUtc) candidates=[$candidates]."
    $script:lastWindowObservationSignature = $signature
}

function Get-AppObservation {
    param([string]$AppPath)
    $name = [System.IO.Path]::GetFileName($AppPath).Replace("'", "''")
    $issues = [Collections.Generic.List[string]]::new()
    $sessions = [Collections.Generic.List[object]]::new()
    try { $candidates = @(Get-CimInstance Win32_Process -Filter "Name='$name' AND SessionId=$script:watcherSessionId" -ErrorAction Stop) }
    catch {
        return [pscustomobject]@{ Sessions = @(); RecoverySafe = $false; Issues = @("process discovery unavailable: $($_.Exception.Message)") }
    }
    foreach ($candidate in $candidates) {
        $missing = @('ExecutablePath', 'CommandLine', 'CreationDate' | Where-Object { [string]::IsNullOrWhiteSpace("$($candidate.$_)") })
        # Known child processes need no app-level identity lookup. Unknown
        # candidates still block recovery, but must not stop CDP health checks.
        if ($missing.Count -eq 0 -and $candidate.CommandLine -match '\s--type=') { continue }
        try {
            $process = Get-Process -Id $candidate.ProcessId -ErrorAction Stop
            if ($process.HasExited) { continue }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoProcessFoundForGivenId*' -or $_.CategoryInfo.Category -eq 'ObjectNotFound') { continue }
            $issues.Add("pid=$($candidate.ProcessId) parent=$($candidate.ParentProcessId) identity unavailable: $($_.Exception.Message)")
            continue
        }
        if ($missing.Count -gt 0) {
            $issues.Add("pid=$($candidate.ProcessId) parent=$($candidate.ParentProcessId) missing=$($missing -join ',')")
            continue
        }
        try {
            $startedUtc = $process.StartTime.ToUniversalTime()
            if ($process.Path -ne $candidate.ExecutablePath -or $process.SessionId -ne $script:watcherSessionId -or
                [Math]::Abs(($startedUtc - $candidate.CreationDate.ToUniversalTime()).TotalMilliseconds) -gt 1) {
                throw 'identity changed during discovery'
            }
            # Keep exact .NET FILETIME, not the truncated CIM timestamp.
            $fileTime = $startedUtc.ToFileTimeUtc()
            $window = [pscustomobject]@{ Ready = $false; Handle = '0'; Mode = 'none'; Reason = 'window-probe-unavailable'; Windows = @(); EvidenceKind = ''; ReadyAtUtc = $null }
            try {
                $age = ([DateTime]::UtcNow - $startedUtc).TotalSeconds
                $window = Get-AppWindowReadiness -ProcessId $candidate.ProcessId -ExecutablePath $process.Path `
                    -StartTimeFileTime $fileTime -AllowHiddenStartup:($age -ge 0 -and $age -le 180)
            } catch { $window.Reason = "window-probe-failed: $($_.Exception.Message)" }
            $sessions.Add([pscustomobject]@{
                Key = "$($candidate.ProcessId):$fileTime"
                Id = $candidate.ProcessId; StartTimeFileTime = $fileTime; StartedUtc = $startedUtc
                AppPath = $process.Path; MetadataKnown = $true
                HasDebugPort = $candidate.CommandLine -match '--remote-debugging-(?:port|pipe)(?:=|\s|$)'
                WindowReady = [bool]$window.Ready; WindowHandle = "$($window.Handle)"
                WindowMode = $window.Mode; WindowReadiness = $window
            })
        } catch { $issues.Add("pid=$($candidate.ProcessId) parent=$($candidate.ParentProcessId) $($_.Exception.Message)") }
    }
    if ($sessions.Count -gt 1) { $issues.Add('multiple main app processes are present') }
    [pscustomobject]@{ Sessions = @($sessions.ToArray()); RecoverySafe = $issues.Count -eq 0; Issues = @($issues.ToArray()) }
}

function Get-AppSession {
    param([string]$AppPath)
    $observation = Get-AppObservation -AppPath $AppPath
    if (-not $observation.RecoverySafe) { throw "App recovery identity is uncertain: $($observation.Issues -join '; ')" }
    $matching = @($observation.Sessions | Where-Object { $_.AppPath -eq $AppPath })
    if ($matching.Count -eq 1) { return $matching[0] }
    return $null
}

function Update-ObservedAppRuntime {
    param([hashtable]$Runtime, $Observation, [DateTime]$Now)
    $matching = @($Observation.Sessions | Where-Object { $_.AppPath -eq $Runtime.App })
    $otherPaths = @($Observation.Sessions | Where-Object { $_.AppPath -ne $Runtime.App } | ForEach-Object { $_.AppPath } | Sort-Object -Unique)
    $signature = $otherPaths -join '|'
    $mismatch = $matching.Count -eq 0 -and $otherPaths.Count -gt 0
    $refreshForMismatch = $mismatch -and ($signature -ne $Runtime.MismatchSignature -or $Now -ge $Runtime.NextMismatchRefresh)
    if ($Now -lt $Runtime.NextRefresh -and -not $refreshForMismatch) { return $false }
    # The normal 60s refresh is only a fallback. A known main process at a new
    # path invalidates the cached package immediately, with 5s retries while
    # Windows package registration is still catching up.
    $Runtime.MismatchSignature = $signature
    $Runtime.NextMismatchRefresh = $Now.AddSeconds(5)
    $Runtime.NextRefresh = $Now.AddSeconds(60)
    $appPath = Get-CodexApp
    $nodePath = Get-NodeRuntime -AppPath $appPath
    $Runtime.App = $appPath; $Runtime.Node = $nodePath
    return $true
}

function Get-RemainingAppProcesses {
    param([string]$AppPath)
    $name = [IO.Path]::GetFileName($AppPath).Replace("'", "''")
    # Include child processes and other installed versions. A user's competing
    # launch or tray process must prevent us from activating another instance.
    @(Get-CimInstance Win32_Process -Filter "Name='$name' AND SessionId=$script:watcherSessionId" -ErrorAction Stop)
}

function Invoke-RecoveryExitRequest {
    param($Session, [switch]$ProbeOnly)
    $arguments = @('-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PSScriptRoot 'request-app-exit.ps1'), '-ProcessId', "$($Session.Id)",
        '-ExecutablePath', $Session.AppPath, '-StartTimeFileTime', "$($Session.StartTimeFileTime)",
        '-ExpectedWindowHandle', "$($Session.WindowHandle)", '-ExpectedWindowMode', "$($Session.WindowMode)")
    if ($Session.WindowMode -eq 'hidden-startup') { $arguments += '-AllowHiddenStartup' }
    if ($ProbeOnly) { $arguments += '-ProbeOnly' }
    $result = Invoke-ThemeCli -Node $script:helperPowerShell -Cli '-NoProfile' -Arguments $arguments -TimeoutSeconds 60
    if ($result.ExitCode -ne 0) { throw "Normal app exit failed (exit $($result.ExitCode)): $($result.Error) $($result.Output)" }
    $receipt = $result.Output | ConvertFrom-Json -ErrorAction Stop
    if ($receipt.processId -ne $Session.Id -or "$($receipt.startTimeFileTime)" -cne "$($Session.StartTimeFileTime)" -or $receipt.shutdownAttempted -isnot [bool]) {
        throw "Exit helper receipt identity or shutdown state was not confirmed: $($result.Output)"
    }
    if ($receipt.status -eq 'not-ready' -and $receipt.shutdownAttempted -eq $false) { return $receipt }
    if ($ProbeOnly -and $receipt.status -eq 'ready' -and $receipt.shutdownAttempted -eq $false) { return $receipt }
    if ($receipt.exited -ne $true -or $receipt.status -notin @('exited', 'already-exited')) { throw "App exit was not confirmed: $($result.Output)" }
    if ($ProbeOnly) { return $receipt }
    Write-AutoLoadLog "RECOVERY EXIT pid=$($Session.Id) status=$($receipt.status); no force-stop was used."
    return $receipt
}

function Invoke-RecoveryApply {
    param([string]$SelectedTheme)
    # Without AllowRestart, this entry point refuses to close a competing app.
    & (Join-Path $PSScriptRoot 'apply.ps1') -Theme $SelectedTheme -Port $Port |
        ForEach-Object { Write-AutoLoadLog "RECOVERY APPLY $_" }
}

function Wait-AppRecoveryExit {
    param($Session, [hashtable]$RecoveryState, [double]$TimeoutSeconds = 10)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $remaining = @(Get-RemainingAppProcesses -AppPath $Session.AppPath)
        if ($remaining.Count -eq 0) { return }
        if (@($remaining | Where-Object { [string]::IsNullOrWhiteSpace($_.CommandLine) -or [string]::IsNullOrWhiteSpace($_.ExecutablePath) }).Count -gt 0) {
            throw 'Unknown app process metadata remains after exit; no activation is permitted.'
        }
        $mains = @($remaining | Where-Object { $_.CommandLine -notmatch '\s--type=' })
        if ($mains.Count -gt 0) {
            $originalRemains = $false; $competingMain = $false
            foreach ($main in $mains) {
                $existing = Get-AppSession -AppPath $main.ExecutablePath
                if ($existing -and $existing.Key -eq $Session.Key) { $originalRemains = $true }
                elseif ($existing) {
                    $competingMain = $true
                    Protect-FreshStartSession $RecoveryState $existing.Key 'user launched another app during recovery'
                }
            }
            if (-not $originalRemains -and -not $competingMain) {
                if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw 'App process discovery did not settle before the exit deadline; no activation was attempted.' }
                Start-Sleep -Milliseconds 250
                continue
            }
            $RecoveryState.PendingRecovery = $null
            $RecoveryState.Dirty = $true
            Save-FreshStartState $RecoveryState $recoveryPath
            if ($originalRemains -and -not $competingMain) {
                throw 'Original app session declined or did not complete normal exit; its single attempted recovery remains consumed, and it will not be closed again.'
            }
            throw 'A new user launch was detected; leaving it running without activation.'
        }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw 'App child processes did not finish exiting within 10 seconds; no activation was attempted.' }
        Start-Sleep -Milliseconds 250
    }
}

function Protect-RecoverySuccessor {
    param([hashtable]$RecoveryState)
    try {
        $successor = Get-AppSession -AppPath (Get-CodexApp)
        if ($successor) {
            Protect-FreshStartSession $RecoveryState $successor.Key 'automatic recovery successor; never close again even if theme verification fails'
            $RecoveryState.PendingRecovery = $null
            $RecoveryState.Dirty = $true
            Save-FreshStartState $RecoveryState $recoveryPath
        }
    } catch {
        # The already-committed pending chain protects a later observation.
        Write-AutoLoadLog "RECOVERY successor protection remains pending: $($_.Exception.Message)"
    }
}

function Invoke-NewAppRecovery {
    param($Session, [string]$AppPath, [string]$SelectedTheme, [hashtable]$RecoveryState)
    if ((Test-Path -LiteralPath $stopPath) -or (Test-Path -LiteralPath $disabledPath)) { return }
    if (Test-Cdp -Port $Port) {
        Protect-FreshStartSession $RecoveryState $Session.Key 'endpoint recovered before exit request'
        Save-FreshStartState $RecoveryState $recoveryPath
        Write-AutoLoadLog 'RECOVERY cancelled because the debug endpoint recovered.'
        return
    }
    if ((Get-CodexApp) -ne $AppPath) { throw 'Installed app changed before recovery; rediscovering without closing the session.' }
    $current = Get-AppSession -AppPath $AppPath
    if (-not $current -or $current.Key -ne $Session.Key -or $current.AppPath -ne $Session.AppPath) {
        throw 'App identity changed before recovery; no exit request was sent.'
    }
    $decision = Get-FreshStartDecision -State $RecoveryState -Key $current.Key -Now ([DateTime]::UtcNow) `
        -StartedUtc $current.StartedUtc -MetadataKnown $current.MetadataKnown -HasDebugPort $current.HasDebugPort `
        -WindowReady $current.WindowReady -WindowHandle $current.WindowHandle `
        -WindowMode $current.WindowMode `
        -Maximum $MaxRelaunchAttempts -WindowSeconds $RelaunchWindowSeconds
    if ($decision.Waiting) { Write-StartupWait $current.Key $decision.Reason; return }
    if (-not $decision.Allowed) { throw "App recovery cancelled: $($decision.Reason)." }
    $probe = Invoke-RecoveryExitRequest -Session $current -ProbeOnly
    if ($probe.status -eq 'not-ready') {
        $RecoveryState.Readiness.Remove($current.Key)
        Write-StartupWait $current.Key "normal-exit readiness probe: $($probe.reason)"
        return
    }
    if ($probe.exited -eq $true) {
        Write-AutoLoadLog "RECOVERY cancelled: session $($current.Key) exited before any shutdown request."
        return
    }
    if ($probe.windowMode -ne $current.WindowMode -or "$($probe.windowHandle)" -cne "$($current.WindowHandle)") {
        $RecoveryState.Readiness.Remove($current.Key)
        Write-StartupWait $current.Key 'window mode or handle changed during the normal-exit readiness probe; stability must be observed again'
        return
    }
    $reservedUtc = [DateTime]::UtcNow
    Register-FreshStartAttempt -State $RecoveryState -Key $current.Key -Now $reservedUtc -Path $recoveryPath
    if (Test-Cdp -Port $Port) {
        Protect-FreshStartSession $RecoveryState $current.Key 'endpoint recovered after attempt was reserved'
        $RecoveryState.PendingRecovery = $null
        $RecoveryState.Dirty = $true
        Save-FreshStartState $RecoveryState $recoveryPath
        Write-AutoLoadLog 'RECOVERY cancelled because the endpoint recovered before the normal exit request.'
        return
    }
    Write-AutoLoadLog "RECOVERY normal-exit-once pid=$($current.Id) identity=$($current.Key) executable=$AppPath."
    $exitError = $null
    try {
        $receipt = Invoke-RecoveryExitRequest -Session $current
        if ($receipt.status -eq 'not-ready' -and $receipt.shutdownAttempted -eq $false) {
            # The adapter already verified exit0, exact PID/FILETIME and a
            # Boolean shutdownAttempted. Failed or uncertain calls never refund.
            Release-FreshStartReservation $RecoveryState $current.Key $reservedUtc $recoveryPath
            Write-StartupWait $current.Key "normal-exit readiness changed: $($receipt.reason)"
            return
        }
    }
    catch {
        $exitError = $_.Exception.Message
        Write-AutoLoadLog "RECOVERY EXIT ERROR $exitError"
    }
    # The helper can report an error after the app has already exited (for
    # example during RM cleanup). Finish the paired launch only if independent
    # process discovery confirms that all app processes have actually exited.
    Wait-AppRecoveryExit -Session $current -RecoveryState $RecoveryState
    if ($exitError) { Write-AutoLoadLog "RECOVERY EXIT WARNING $exitError All app processes are now gone; safe official activation will continue." }
    if ((Test-Path -LiteralPath $stopPath) -or (Test-Path -LiteralPath $disabledPath)) {
        Write-AutoLoadLog 'RECOVERY activation cancelled by a loader stop/disable request.'
        return
    }
    try { Invoke-RecoveryApply -SelectedTheme $SelectedTheme }
    finally { Protect-RecoverySuccessor -RecoveryState $RecoveryState }
    Write-AutoLoadLog "RESULT SUCCESS mode=recovery theme=$SelectedTheme; official app activation and theme verification completed."
}

function Get-ThemeStatus {
    $result = Invoke-ThemeCli -Node $script:node -Cli $cli -Arguments @('status', '--port', "$Port") -TimeoutSeconds 16
    if ($result.ExitCode -ne 0) {
        if ($result.Error -match 'probe=discovery-[a-z-]+ elapsedMs=\d+') { throw $Matches[0] }
        throw "Theme status failed (exit $($result.ExitCode)): probe=helper-exit"
    }
    if (-not [string]::IsNullOrWhiteSpace($result.Error)) { Write-AutoLoadLog "STATUS STDERR $($result.Error.Trim())" }
    if ([string]::IsNullOrWhiteSpace($result.Output)) { throw 'probe=empty-response Theme status returned no JSON.' }
    try { @($result.Output | ConvertFrom-Json -ErrorAction Stop) }
    catch { throw 'probe=invalid-response Theme status returned invalid JSON.' }
}

function Write-ThemeHealthWait {
    param([array]$Pending)
    # Elapsed time and visibility can change every probe. Deduplicate on the
    # actual target/document/theme/reason transition rather than those values.
    $signature = ($Pending | ForEach-Object {
        "$($_.TargetId):$($_.DocumentId):$($_.Theme):$($_.Issues -join ','):$($_.Decode.reason)"
    } | Sort-Object) -join ';'
    if ($signature -eq $script:lastHealthWaitSignature) { return }
    $details = ($Pending | ForEach-Object {
        "target=$($_.TargetId) document=$($_.DocumentId) theme=$($_.Theme) issues=$($_.Issues -join ',') decode=$($_.Decode.status) reason=$($_.Decode.reason) elapsedMs=$($_.Decode.elapsedMs) complete=$($_.Decode.complete) size=$($_.Decode.naturalWidth)x$($_.Decode.naturalHeight) visibility=$($_.Decode.visibilityState)"
    }) -join '; '
    Write-AutoLoadLog "HEALTH WAIT $details; image verification remains pending, with no further injection requested."
    $script:lastHealthWaitSignature = $signature
}

# Keep notices and consumed attempts for the running official process across
# watcher reloads. Only a different verified process starts a fresh history.
function Open-ThemeLayoutHistory {
    param([string]$SessionKey, [string]$Path)
    $history = @{ SessionKey = $SessionKey; Events = @{}; Path = $Path; Writable = $true }
    try {
        if ([IO.File]::Exists($Path)) {
            $lines = [IO.File]::ReadAllLines($Path)
            if ($lines.Length -gt 0 -and $lines[0] -ceq $SessionKey) {
                foreach ($line in $lines) { $history.Events[$line] = $true }
                $history.Events.Remove($SessionKey)
            }
        }
    } catch {
        $history.Writable = $false
        Write-AutoLoadLog "LAYOUT automatic repair deferred: layout history could not be read."
    }
    return $history
}

function Save-ThemeLayoutEvent {
    param([hashtable]$History, [string]$Event)
    if ($History.Events.ContainsKey($Event)) { return $false }
    $History.Events[$Event] = $true
    if (-not $History.Writable) { return $false }
    $path = $History.Path
    $temporary = "$path.$PID.tmp"
    try {
        [IO.File]::WriteAllLines($temporary, [string[]](@($History.SessionKey) + @($History.Events.Keys)))
        Publish-ThemeObservation -Temporary $temporary -Path $path
        return $true
    } catch {
        $History.Writable = $false
        Write-AutoLoadLog "LAYOUT automatic repair deferred: layout history could not be saved."
        return $false
    }
}

function Invoke-ThemeBase {
    param([string]$SelectedTheme, [string]$TargetId)
    $arguments = @('apply', '--stage', 'base', '--theme', $SelectedTheme, '--port', "$Port", '--target', $TargetId)
    $result = Invoke-ThemeCli -Node $script:node -Cli $cli -Arguments $arguments -TimeoutSeconds 16
    if ($result.ExitCode -ne 0) { throw "Base theme failed (exit $($result.ExitCode))." }
    $receipt = $result.Output | ConvertFrom-Json -ErrorAction Stop
    if ($receipt.targetId -ceq $TargetId -and $receipt.base -eq 'active') {
        Write-AutoLoadLog "BASE applied target=$TargetId theme=$SelectedTheme source=local; full theme pending."
    }
}

function Invoke-ThemeInjection {
    param([string]$SelectedTheme, [string]$TargetId)
    $arguments = @('apply', '--theme', $SelectedTheme, '--port', "$Port", '--target', $TargetId)
    $result = Invoke-ThemeCli -Node $script:node -Cli $cli -Arguments $arguments -TimeoutSeconds 45
    foreach ($line in @($result.Output -split '\r?\n')) { if ($line) { Write-AutoLoadLog "INJECT $line" } }
    foreach ($line in @($result.Error -split '\r?\n')) { if ($line) { Write-AutoLoadLog "INJECT STDERR $line" } }
    if ($result.ExitCode -ne 0) { throw "Theme injection failed with exit code $($result.ExitCode)." }
    $verified = @(Get-ThemeStatus | Where-Object { $_.targetId -eq $TargetId })
    if ($verified.Count -eq 1 -and $verified[0].themeId -eq $SelectedTheme -and
        (Test-ThemeDecodePending -Entry $verified[0])) {
        $pending = @(Get-ThemeRepairPlan -Memory (New-ThemeChoiceMemory $SelectedTheme) -Status $verified)
        Write-ThemeHealthWait -Pending $pending
        return
    }
    if ($verified.Count -eq 1 -and $verified[0].themeId -eq $SelectedTheme -and
        (Get-ThemeLayoutIssue $verified[0])) {
        # The next status read handles this layout. Do not count a layout
        # incompatibility as a transient CLI failure or announce success.
        return
    }
    if ($verified.Count -ne 1 -or -not $verified[0].healthy -or $verified[0].themeId -ne $SelectedTheme) {
        $issues = ($verified | ForEach-Object { "issues=$($_.healthIssues -join ',') decode=$($_.heroDecode.status) reason=$($_.heroDecode.reason)$(Get-ThemeProbeDetail $_)" }) -join '; '
        throw "Theme verification failed after injection (target=$TargetId); waiting for the renderer to settle. $issues"
    }
    Write-AutoLoadLog "RESULT SUCCESS mode=inject theme=$SelectedTheme target=$TargetId."
}

$createdNew = $false
$mutex = [System.Threading.Mutex]::new($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-AutoLoadLog 'WATCHER already running; duplicate process exiting.'
    $mutex.Dispose()
    exit 0
}
$stopReason = 'process shutdown'
try {
    if ((Test-Path -LiteralPath $logPath) -and (Get-Item -LiteralPath $logPath).Length -gt 1MB) {
        Move-Item -LiteralPath $logPath -Destination "$logPath.old" -Force
    }
    Set-Content -LiteralPath $pidPath -Value $PID -Encoding ASCII
    $studioVersion = 'unknown'
    try {
        $version = (Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version
        if ($version -cmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$') { $studioVersion = $version }
    } catch {}
    Write-AutoLoadLog "WATCHER started pid=$PID theme=$Theme port=$Port poll=$($PollSeconds)s health=$($HealthCheckSeconds)s policy=12 studio=$studioVersion visual=windows-margin-pixels stages=base,full."
    $ignoredCodexCliOverride = Disable-ExternalCodexCliOverride
    if (-not [string]::IsNullOrWhiteSpace($ignoredCodexCliOverride)) {
        Write-AutoLoadLog 'RUNTIME bundled Codex enforced; inherited CODEX_CLI_PATH was ignored for watcher descendants.'
    }
    $app = Get-CodexApp
    $script:node = Get-NodeRuntime -AppPath $app
    $runtime = @{ App = $app; Node = $script:node; NextRefresh = [DateTime]::UtcNow.AddSeconds(60); NextMismatchRefresh = [DateTime]::MinValue; MismatchSignature = '' }
    $policy = New-AutoLoadPolicy
    try { $recoveryState = Read-FreshStartState -Path $recoveryPath }
    catch {
        $recoveryState = New-FreshStartState
        $recoveryState.PersistenceHealthy = $false
        Write-AutoLoadLog "RECOVERY DISABLED journal could not be read: $($_.Exception.Message) Theme health checks remain active."
    }
    $choices = New-ThemeChoiceMemory -DefaultTheme $Theme
    $layoutHistory = $null
    $visualJournal = $null
    try {
        $visualRevision = Get-VisualAcceptanceRevision $root
        $visualJournal = Open-VisualAcceptance (Join-Path $stateRoot 'auto-load.visual-acceptance.json') $visualRevision
    } catch { Write-AutoLoadLog 'VISUAL compatibility rules unavailable; ordinary theme monitoring continues.' }
    $visualError = $false
    $lastHealthSignature = ''
    $lastBaseWait = ''
    $script:lastHealthWaitSignature = ''
    $lastDiscoveryIssue = ''
    $script:lastWindowObservationSignature = ''
    $deferredProcessIds = @()
    if (Test-Path -LiteralPath $deferPath) {
        foreach ($line in @(Get-Content -LiteralPath $deferPath)) {
            $parsedPid = 0
            if ([int]::TryParse("$line", [ref]$parsedPid) -and $parsedPid -gt 0) { $deferredProcessIds += $parsedPid }
        }
        if ($deferredProcessIds.Count -eq 0) { Remove-Item -LiteralPath $deferPath -Force }
    }

    while ($true) {
        if (Test-Path -LiteralPath $stopPath) {
            $stopReason = "stop request: $((Get-Content -LiteralPath $stopPath -Raw).Trim())"
            break
        }
        if ($deferredProcessIds.Count -gt 0) {
            $deferredProcessIds = @($deferredProcessIds | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
            if ($deferredProcessIds.Count -gt 0) {
                if ($Once) { $stopReason = 'once completed while deferring existing session'; break }
                Start-Sleep -Seconds $PollSeconds
                continue
            }
            Remove-Item -LiteralPath $deferPath -Force -ErrorAction SilentlyContinue
            Write-AutoLoadLog 'WATCHER deferred session ended; automatic loading is active.'
        }
        $action = 'probe'
        $session = $null
        $receivedStatus = $false
        try {
            $now = [DateTime]::UtcNow
            # Discovery continues during CLI/recovery backoff so a new package
            # or process cannot lose its entire fresh-start observation window.
            $observation = Get-AppObservation -AppPath $app
            try {
                if (Update-ObservedAppRuntime -Runtime $runtime -Observation $observation -Now $now) {
                    $app = $runtime.App; $script:node = $runtime.Node
                }
            } catch {
                $observation.RecoverySafe = $false
                $observation.Issues += "installed runtime could not be refreshed: $($_.Exception.Message)"
            }
            $issueSignature = $observation.Issues -join '; '
            if ($issueSignature -ne $lastDiscoveryIssue) {
                if ($issueSignature) { Write-AutoLoadLog "DISCOVERY recovery paused: $issueSignature. CDP health observation continues." }
                elseif ($lastDiscoveryIssue) { Write-AutoLoadLog 'DISCOVERY process metadata is complete again.' }
                $lastDiscoveryIssue = $issueSignature
            }
            $matchingSessions = @($observation.Sessions | Where-Object { $_.AppPath -eq $app })
            $session = if ($matchingSessions.Count -eq 1) { $matchingSessions[0] } else { $null }
            if ($session) { Write-AppWindowObservation -Session $session }
            $acceptVisual = $false
            if ($visualJournal -and $session -and $observation.RecoverySafe) {
                $acceptVisual = Set-VisualAcceptanceSession $visualJournal $session
            }
            $key = if ($session) { $session.Key } else { '' }
            if ($key -ne $policy.AppKey) {
                $choices = New-ThemeChoiceMemory -DefaultTheme $choices.LastTheme
                $lastHealthSignature = ''
                $script:lastHealthWaitSignature = ''
                if ($session) { Write-AutoLoadLog "APP observed pid=$($session.Id) executable=$app debug=$($session.HasDebugPort)." }
            }
            $cdpReady = Test-Cdp -Port $Port
            if (-not $cdpReady -or -not $acceptVisual) { Register-VisualContactLoss $visualJournal }
            $now = [DateTime]::UtcNow
            $debug = $false
            if ($session) { $debug = $session.HasDebugPort }
            $recoveryDecision = [pscustomobject]@{ Allowed = $false; Waiting = $false; Reason = 'no running app' }
            if ($session) {
                $recoveryDecision = Get-FreshStartDecision -State $recoveryState -Key $session.Key -Now $now `
                    -StartedUtc $session.StartedUtc -MetadataKnown ($session.MetadataKnown -and $observation.RecoverySafe) -CdpReady $cdpReady -HasDebugPort $debug `
                    -WindowReady $session.WindowReady -WindowHandle $session.WindowHandle -Observe `
                    -WindowMode $session.WindowMode `
                    -Maximum $MaxRelaunchAttempts -WindowSeconds $RelaunchWindowSeconds
                if ($recoveryState.Dirty -and $recoveryState.PersistenceHealthy) {
                    try { Save-FreshStartState -State $recoveryState -Path $recoveryPath }
                    catch {
                        $recoveryDecision = [pscustomobject]@{ Allowed = $false; Waiting = $false; Reason = 'recovery journal could not be saved' }
                        Write-AutoLoadLog "RECOVERY DISABLED journal save failed: $($_.Exception.Message) Theme health checks remain active."
                    }
                }
            }
            $actionArgs = @{
                State = $policy; Now = $now; AppKey = $key; CdpReady = $cdpReady
                HasDebugPort = $debug; CanRecover = $recoveryDecision.Allowed; HealthSeconds = $HealthCheckSeconds
            }
            $action = Get-AutoLoadAction @actionArgs
            if ($recoveryDecision.Waiting -and -not $cdpReady) {
                $policy.ManualNotified = $false
                Write-StartupWait $key $recoveryDecision.Reason
            } elseif ($action -eq 'manual') {
                Write-AutoLoadLog "WAIT MANUAL CDP unavailable pid=$($session.Id) debug=$debug port=$Port reason=$($recoveryDecision.Reason); leaving the app running. Fully exit ChatGPT, including its tray/background process, then reopen it from the official Windows entry point."
            } elseif ($action -eq 'recover') {
                Invoke-NewAppRecovery -Session $session -AppPath $app -SelectedTheme $choices.LastTheme -RecoveryState $recoveryState
                $policy.NextHealth = [DateTime]::MinValue
            } elseif ($action -eq 'health') {
                $status = @(Get-ThemeStatus)
                if ($status.Count -eq 0) { throw 'probe=no-main-window Main renderer is not ready; waiting without restarting ChatGPT.' }
                $receivedStatus = $true
                $repairs = @(Get-ThemeRepairPlan -Memory $choices -Status $status)
                if (@($repairs | Where-Object Base).Count -eq 0) { $lastBaseWait = '' }
                if (@($repairs | Where-Object Pending).Count -eq 0) { $script:lastHealthWaitSignature = '' }
                $didRepair = $false
                $budgetBlocked = $false
                foreach ($repair in $repairs) {
                    # A rebuilding window must not block repairs in other,
                    # already-ready windows. Report unresolved targets below.
                    if (-not $repair.Ready -or $repair.Pending) { continue }
                    if ($repair.LayoutIssue) {
                        # A CDP layout check is read-only until this session's
                        # exact identity is known and its allowance is saved.
                        if (-not $session.Key) { continue }
                        if ($null -eq $layoutHistory -or $layoutHistory.SessionKey -cne $session.Key) {
                            $layoutHistory = Open-ThemeLayoutHistory $session.Key $layoutHistoryPath
                        }
                        $version = if ($app -match 'OpenAI\.Codex_([\d.]+)_') { $Matches[1] } else { 'unknown' }
                        $layoutKey = "$version|$($repair.TargetId)|$($repair.DocumentId)|$($repair.Theme)|$($repair.LayoutIssue)|$($repair.Layout.signature)"
                        if (Save-ThemeLayoutEvent $layoutHistory "notice|$layoutKey") {
                            Write-AutoLoadLog "LAYOUT $($repair.LayoutIssue) version=$version target=$($repair.TargetId) document=$($repair.DocumentId) theme=$($repair.Theme) signature=$($repair.Layout.signature) layer=$($repair.Layout.layer) paint=$($repair.Layout.paint) coverage=$($repair.Layout.coveragePercent)%."
                        }
                        if ($repair.LayoutIssue -eq 'background-layout-unknown' -or -not $layoutHistory.Writable -or
                            $layoutHistory.Events.ContainsKey("attempt|$layoutKey")) { continue }
                    }
                    if (-not (Request-AutoLoadRepair -State $policy -Now ([DateTime]::UtcNow) -Kind inject)) {
                        if ($policy.BudgetReport) { Write-AutoLoadLog "INJECT suppressed after 3 attempts in 300s; retryAfter=$($policy.BudgetRetryAt.ToString('o'))." }
                        $budgetBlocked = $true
                        break
                    }
                    if ($repair.LayoutIssue -and -not (Save-ThemeLayoutEvent $layoutHistory "attempt|$layoutKey")) { continue }
                    Write-AutoLoadLog "HEALTH repair target=$($repair.TargetId) theme=$($repair.Theme) issues=$($repair.Issues -join ',')."
                    Invoke-ThemeInjection -SelectedTheme $repair.Theme -TargetId $repair.TargetId
                    $didRepair = $true
                }
                # A new document can appear after the initial apply process
                # has exited. Give ready windows priority and paint only the
                # root of loading ones. Never wait for their main here.
                foreach ($item in $repairs) {
                    if ($item.Base -ne 'eligible') { continue }
                    if (-not (Request-AutoLoadRepair -State $policy -Now ([DateTime]::UtcNow) -Kind base)) {
                        if ($policy.BudgetReport) { Write-AutoLoadLog "BASE suppressed after 3 attempts in 300s; retryAfter=$($policy.BudgetRetryAt.ToString('o'))." }
                        break
                    }
                    Invoke-ThemeBase -SelectedTheme $item.Theme -TargetId $item.TargetId
                    $didRepair = $true
                }
                $final = $status
                if ($didRepair) { $final = @(Get-ThemeStatus) }
                $remaining = @(Get-ThemeRepairPlan -Memory $choices -Status $final)
                if ($acceptVisual) {
                    try {
                        Invoke-VisualAcceptance $visualJournal $session $final
                        $visualError = $false
                    } catch {
                        if (-not $visualError) { Write-AutoLoadLog 'VISUAL verification deferred after a monitor error; ordinary health checks continue.' }
                        $visualError = $true
                    }
                }
                # Only verified healthy or intentional-native state clears backoff.
                if ($final.Count -gt 0 -and $remaining.Count -eq 0) {
                    $signature = ($final | ForEach-Object { "$($_.targetId):$($_.documentId):$($_.themeId):$($_.paused)" }) -join ','
                    if ($signature -ne $lastHealthSignature -or $policy.Failures -gt 0) {
                        Write-AutoLoadLog "HEALTH OK targets=$signature scope=structure."
                        $lastHealthSignature = $signature
                    }
                    Reset-AutoLoadFailures -State $policy
                    $script:lastHealthWaitSignature = ''
                } elseif ($remaining.Count -gt 0 -and @($remaining | Where-Object { -not $_.Pending -and -not $_.LayoutIssue -and -not $_.Base }).Count -eq 0) {
                    $loading = @($remaining | Where-Object Base)
                    if ($loading.Count -gt 0) {
                        $signature = ($loading | ForEach-Object { "$($_.TargetId):$($_.DocumentId):$($_.Base)" }) -join ','
                        if ($signature -cne $lastBaseWait) {
                            Write-AutoLoadLog "BASE wait targets=$signature; full theme pending main surface."
                            $lastBaseWait = $signature
                        }
                        $policy.NextHealth = [DateTime]::UtcNow.AddSeconds([Math]::Min(5, [int]$HealthCheckSeconds))
                    }
                    # Layout and decode observations keep their normal cadence.
                    $decoding = @($remaining | Where-Object Pending)
                    if ($decoding.Count -gt 0) { Write-ThemeHealthWait -Pending $decoding }
                    $lastHealthSignature = ''
                } elseif (-not $budgetBlocked) {
                    $unresolved = ($remaining | ForEach-Object { "target=$($_.TargetId) ready=$($_.Ready) issues=$($_.Issues -join ',')$($_.ProbeDetail)" }) -join '; '
                    if (@($remaining | Where-Object { $_.Ready -or $_.Issues.Count -ne 1 -or $_.Issues[0] -notin @('main-not-ready','target-unavailable') }).Count -eq 0) {
                        throw "probe=renderer-wait $unresolved"
                    }
                    throw "Theme health is not ready or remains unhealthy; rediscovering after backoff. $unresolved"
                }
            }
        } catch {
            $problem = $_.Exception.Message
            if ($action -eq 'health' -and -not $receivedStatus) { Register-VisualContactLoss $visualJournal }
            if ($action -eq 'recover' -and $problem -match '^probe=base-active\b') {
                Write-AutoLoadLog 'BASE applied during startup; waiting for the main surface without relaunch.'
                $policy.NextHealth = [DateTime]::MinValue
                if ($Once) { break }
                Start-Sleep -Seconds $PollSeconds
                continue
            }
            $delay = Register-AutoLoadFailure -State $policy -Now ([DateTime]::UtcNow)
            if ($action -eq 'health' -and $problem -match '^probe=(renderer-wait|no-main-window|discovery-[a-z-]+|helper-timeout|output-timeout)\b') {
                $issue = $problem -replace ' elapsedMs=\d+', ''
                if ($issue -cne $policy.LastProbeIssue -or $policy.Failures -eq 3 -or $policy.Failures % 5 -eq 0) {
                    Write-AutoLoadLog "HEALTH WAIT consecutive=$($policy.Failures) retryIn=$($delay)s $problem"
                }
                $policy.LastProbeIssue = $issue
            } else {
                Write-AutoLoadLog "RESULT FAILED action=$action retryIn=$($delay)s $problem"
            }
        }
        if ($Once) { $stopReason = 'once completed'; break }
        Start-Sleep -Seconds $PollSeconds
    }
} finally {
    Write-AutoLoadLog "WATCHER stopped pid=$PID reason=$stopReason."
    if ((Test-Path -LiteralPath $pidPath) -and "$(Get-Content -LiteralPath $pidPath -ErrorAction SilentlyContinue)" -eq "$PID") {
        Remove-Item -LiteralPath $pidPath -Force
    }
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
