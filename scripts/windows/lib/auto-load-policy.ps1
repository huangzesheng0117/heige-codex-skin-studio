# Pure policy functions: no filesystem, process or network side effects.
function New-AutoLoadPolicy {
    # Explicit maintenance protection remains compatible with older callers.
    param([string]$ProtectedAppKey = '')
    @{
        AppKey = ''; FirstSeen = [DateTime]::MinValue; CdpFailures = 0
        Failures = 0; NextRetry = [DateTime]::MinValue; LastProbeIssue = ''
        NextHealth = [DateTime]::MinValue; ManualNotified = $false
        ProtectedAppKey = $ProtectedAppKey
        Injections = [System.Collections.Generic.Queue[DateTime]]::new()
        BasePaints = [System.Collections.Generic.Queue[DateTime]]::new()
        BudgetReports = @{}
        BudgetReport = $false; BudgetRetryAt = [DateTime]::MinValue
    }
}

function Get-AutoLoadAction {
    param(
        [hashtable]$State, [DateTime]$Now, [string]$AppKey,
        [bool]$CdpReady, [bool]$HasDebugPort, [bool]$CanRecover = $false,
        [int]$HealthSeconds = 15, [int]$StartupGraceSeconds = 15,
        [int]$RequiredFailures = 3
    )
    if ($State.AppKey -ne $AppKey) {
        $State.AppKey = $AppKey
        $State.FirstSeen = $Now
        $State.CdpFailures = 0
        $State.ManualNotified = $false
        $State.NextHealth = [DateTime]::MinValue
        # Retry budgets and failure backoff survive process/renderer replacement.
    }
    if ($CdpReady) {
        $State.CdpFailures = 0
        if ($Now -lt $State.NextRetry -or $Now -lt $State.NextHealth) { return 'wait' }
        $State.NextHealth = $Now.AddSeconds($HealthSeconds)
        return 'health'
    }
    $State.CdpFailures++
    if (-not $AppKey -or $Now -lt $State.NextRetry -or
        $State.CdpFailures -lt $RequiredFailures -or
        ($Now - $State.FirstSeen).TotalSeconds -lt $StartupGraceSeconds) { return 'wait' }
    # A separate persisted policy must authorize the exact fresh process.
    if ($CanRecover -and -not $HasDebugPort -and $State.ProtectedAppKey -ne $AppKey) { return 'recover' }
    if ($State.ManualNotified) { return 'wait' }
    $State.ManualNotified = $true
    return 'manual'
}

function Register-AutoLoadFailure {
    param([hashtable]$State, [DateTime]$Now)
    $State.Failures++
    $delay = [int][Math]::Min(120, 15 * [Math]::Pow(2, [Math]::Min(3, $State.Failures - 1)))
    $State.NextRetry = $Now.AddSeconds($delay)
    $State.NextHealth = [DateTime]::MinValue
    return $delay
}

function Reset-AutoLoadFailures {
    param([hashtable]$State)
    $State.Failures = 0
    $State.LastProbeIssue = ''
    $State.NextRetry = [DateTime]::MinValue
    $State.ManualNotified = $false
}

function Request-AutoLoadRepair {
    param(
        [hashtable]$State, [DateTime]$Now,
        [ValidateSet('inject','base')][string]$Kind,
        [int]$Maximum = 3, [int]$WindowSeconds = 300
    )
    # Do not let PowerShell enumerate an empty queue into $null.
    $history = $State.Injections
    # A slow or repeatedly replaced loading screen cannot exhaust full repairs.
    if ($Kind -eq 'base') { $history = $State.BasePaints }
    $State.BudgetReport = $false
    while ($history.Count -gt 0 -and ($Now - $history.Peek()).TotalSeconds -ge $WindowSeconds) {
        [void]$history.Dequeue()
    }
    if ($history.Count -ge $Maximum) {
        $retryAt = $history.Peek().AddSeconds($WindowSeconds)
        $State.BudgetRetryAt = $retryAt
        if ($State.BudgetReports[$Kind] -ne $retryAt) {
            $State.BudgetReport = $true
            $State.BudgetReports[$Kind] = $retryAt
        }
        return $false
    }
    $State.BudgetReports.Remove($Kind)
    $history.Enqueue($Now)
    return $true
}

function New-ThemeChoiceMemory {
    param([string]$DefaultTheme)
    @{ Selected = @{}; Paused = @{}; LastTheme = $DefaultTheme; AllPaused = $false }
}

function Test-ThemeDecodePending {
    param($Entry)
    $issues = @($Entry.healthIssues | Where-Object { $_ })
    # A decode deadline is inconclusive, not evidence that reinjection helps.
    # Any other issue must still reach the normal bounded repair path.
    return ($Entry.ready -and -not $Entry.healthy -and $issues.Count -gt 0 -and
        @($issues | Where-Object { $_ -ne 'hero-decode-timeout' }).Count -eq 0)
}

function Get-ThemeLayoutIssue {
    param($Entry)
    # Other real failures (e.g. a broken image or a missing menu) retain
    # their normal bounded repair. A pending decode requires no injection.
    $issues = @($Entry.healthIssues | Where-Object { $_ -and $_ -ne 'hero-decode-timeout' })
    if (-not $Entry.ready -or $Entry.healthy -or $Entry.paused -or $issues.Count -eq 0) { return }
    if (@($issues | Where-Object { $_ -notin @('background-occluded','background-layout-unknown') }).Count) { return }
    if ($issues -contains 'background-layout-unknown') { return 'background-layout-unknown' }
    return 'background-occluded'
}

function Get-ThemeProbeDetail {
    param($Entry)
    # Avoid forwarding arbitrary renderer error text, even on a failed probe.
    if ($Entry.probeFailure -cnotmatch '^(connect|evaluate)-(timeout|disconnected|refused|replaced|invalid-response|failed)$') { return '' }
    $detail = " probe=$($Entry.probeFailure)"
    if ("$($Entry.probeElapsedMs)" -cmatch '^\d{1,9}$') { $detail += " elapsedMs=$($Entry.probeElapsedMs)" }
    return $detail
}

function Get-ThemeRepairPlan {
    param([hashtable]$Memory, [array]$Status)
    foreach ($entry in $Status) {
        if ($entry.paused) { $Memory.Paused[$entry.targetId] = $true }
        elseif ($entry.themeId) {
            $Memory.Selected[$entry.targetId] = $entry.themeId
            $Memory.LastTheme = $entry.themeId
            $Memory.Paused.Remove($entry.targetId)
            $Memory.AllPaused = $false
        }
    }
    if ($Status.Count -gt 0 -and @($Status | Where-Object { -not $_.paused }).Count -eq 0) {
        $Memory.AllPaused = $true
    }
    foreach ($entry in $Status) {
        if ($entry.paused -or $entry.healthy -or $Memory.Paused.ContainsKey($entry.targetId) -or $Memory.AllPaused) { continue }
        $selected = $Memory.LastTheme
        if ($Memory.Selected.ContainsKey($entry.targetId)) { $selected = $Memory.Selected[$entry.targetId] }
        if ($entry.themeId) { $selected = $entry.themeId }
        $base = ''
        if (-not $entry.ready -and -not $entry.installed -and -not $entry.menu -and -not $entry.themeId -and
            $entry.base -in @('waiting-root','eligible','active') -and
            @($entry.healthIssues).Count -eq 1 -and $entry.healthIssues[0] -eq 'main-not-ready') {
            $base = $entry.base
        }
        [pscustomobject]@{
            TargetId = $entry.targetId; Theme = $selected
            Base = $base
            Ready = [bool]$entry.ready; Issues = @($entry.healthIssues)
            DocumentId = $entry.documentId; Decode = $entry.heroDecode
            ProbeDetail = Get-ThemeProbeDetail $entry
            Pending = Test-ThemeDecodePending -Entry $entry
            LayoutIssue = Get-ThemeLayoutIssue $entry
            Layout = $entry.backgroundDiagnostic
        }
    }
}
