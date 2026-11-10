# Recovery identities and budgets survive watcher replacement. This journal
# contains only process identities, timestamps and protection reasons.
function New-FreshStartState {
    @{ Version = 1; Attempts = @{}; Protected = @{}; Fresh = @{}; Readiness = @{}; PendingRecovery = $null; Dirty = $false; PersistenceHealthy = $true }
}

function Read-FreshStartState {
    param([string]$Path)
    $state = New-FreshStartState
    if (-not (Test-Path -LiteralPath $Path)) { return $state }
    $saved = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($saved.Version -ne 1 -or $null -eq $saved.Attempts -or $null -eq $saved.Protected) {
        throw 'Unsupported or incomplete recovery journal; automatic app recovery is disabled.'
    }
    foreach ($item in $saved.Attempts.PSObject.Properties) {
        if ($item.Name -notmatch '^\d+:\d+$') { throw 'Invalid process identity in recovery journal.' }
        $attemptedAt = if ($item.Value -is [DateTime]) { $item.Value } else {
            [DateTime]::Parse($item.Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        }
        $state.Attempts[$item.Name] = $attemptedAt.ToUniversalTime()
    }
    foreach ($item in $saved.Protected.PSObject.Properties) {
        if ($item.Name -notmatch '^\d+:\d+$' -or $item.Value -isnot [string]) { throw 'Invalid protected identity in recovery journal.' }
        $state.Protected[$item.Name] = $item.Value
    }
    if ($null -ne $saved.Fresh) {
        foreach ($item in $saved.Fresh.PSObject.Properties) {
            if ($item.Name -notmatch '^\d+:\d+$') { throw 'Invalid fresh-start identity.' }
            $state.Fresh[$item.Name] = @{
                StartedUtc = ([DateTime]$item.Value.StartedUtc).ToUniversalTime()
                FirstObservedUtc = ([DateTime]$item.Value.FirstObservedUtc).ToUniversalTime()
            }
        }
    }
    if ($null -ne $saved.PendingRecovery) {
        if ($saved.PendingRecovery.SourceKey -notmatch '^\d+:\d+$') { throw 'Invalid pending recovery identity.' }
        $state.PendingRecovery = @{
            SourceKey = $saved.PendingRecovery.SourceKey
            RequestedUtc = ([DateTime]$saved.PendingRecovery.RequestedUtc).ToUniversalTime()
        }
    }
    return $state
}

function Save-FreshStartState {
    param([hashtable]$State, [string]$Path)
    if (-not $State.PersistenceHealthy) { throw 'Recovery journal is unavailable; app recovery stays disabled.' }
    if (-not $State.Dirty) { return }
    $attempts = @{}
    foreach ($key in $State.Attempts.Keys) { $attempts[$key] = $State.Attempts[$key].ToString('o') }
    $pending = $null
    if ($null -ne $State.PendingRecovery) {
        $pending = @{ SourceKey = $State.PendingRecovery.SourceKey; RequestedUtc = $State.PendingRecovery.RequestedUtc.ToString('o') }
    }
    $fresh = @{}
    foreach ($key in $State.Fresh.Keys) {
        $fresh[$key] = @{ StartedUtc = $State.Fresh[$key].StartedUtc.ToString('o'); FirstObservedUtc = $State.Fresh[$key].FirstObservedUtc.ToString('o') }
    }
    $json = @{ Version = 1; Attempts = $attempts; Protected = $State.Protected; Fresh = $fresh; PendingRecovery = $pending } | ConvertTo-Json -Depth 5
    $temporaryPath = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporaryPath, $json, [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporaryPath, $Path, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temporaryPath, $Path) }
        $State.Dirty = $false
    } catch {
        $State.PersistenceHealthy = $false
        throw
    } finally {
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue }
    }
}

function Protect-FreshStartSession {
    param([hashtable]$State, [string]$Key, [string]$Reason)
    if ($Key -and -not $State.Protected.ContainsKey($Key)) {
        $State.Protected[$Key] = $Reason
        $State.Dirty = $true
    }
}

function Get-FreshStartDecision {
    param(
        [hashtable]$State, [string]$Key, [DateTime]$Now,
        [DateTime]$StartedUtc = [DateTime]::MinValue,
        [bool]$MetadataKnown = $false, [bool]$CdpReady = $false,
        [bool]$HasDebugPort = $false, [int]$FreshSeconds = 120,
        [bool]$WindowReady = $false, [string]$WindowHandle = '', [switch]$Observe,
        [string]$WindowMode = 'visible',
        [int]$StartupWaitSeconds = 180,
        [int]$Maximum = 3, [int]$WindowSeconds = 300
    )
    $Now = $Now.ToUniversalTime()
    if ($StartedUtc -ne [DateTime]::MinValue) { $StartedUtc = $StartedUtc.ToUniversalTime() }
    $reason = ''
    $waiting = $false
    if ($Key -match '^\d+:\d+$' -and ($CdpReady -or $HasDebugPort)) {
        Protect-FreshStartSession $State $Key 'session already has or previously had debugging'
    }
    if (-not $Key) { $reason = 'no running app' }
    elseif (-not $MetadataKnown -or $Key -notmatch '^\d+:\d+$') {
        $reason = 'process metadata is unknown'; $waiting = $true
        $State.Readiness.Remove($Key)
    }
    else {
        if ($null -ne $State.PendingRecovery -and $State.PendingRecovery.SourceKey -ne $Key) {
            # An automatic successor (or competing user launch) belongs to the
            # same recovery chain and must never be closed a second time.
            if (($Now - $State.PendingRecovery.RequestedUtc).TotalSeconds -lt 300) {
                Protect-FreshStartSession $State $Key 'successor or competing launch of an already attempted recovery'
            }
            $State.PendingRecovery = $null
            $State.Dirty = $true
        }
        if ($State.Protected.ContainsKey($Key)) { $reason = $State.Protected[$Key] }
        elseif ($State.Attempts.ContainsKey($Key)) { $reason = 'this exact session already used its single recovery attempt' }
        elseif ($StartedUtc -eq [DateTime]::MinValue -or ($Now - $StartedUtc).TotalSeconds -lt 0) {
            $reason = 'process start time is invalid'
        } elseif (-not $State.Fresh.ContainsKey($Key) -and ($Now - $StartedUtc).TotalSeconds -gt $FreshSeconds) {
            $reason = 'existing session is outside the fresh-start window'
            Protect-FreshStartSession $State $Key $reason
        } else {
            if (-not $State.Fresh.ContainsKey($Key)) {
                $State.Fresh[$Key] = @{ StartedUtc = $StartedUtc; FirstObservedUtc = $Now }
                $State.Dirty = $true
            }
            if (($Now - $State.Fresh[$Key].StartedUtc).TotalSeconds -gt $StartupWaitSeconds) {
                $reason = "main window did not become ready within ${StartupWaitSeconds}s of process startup"
                Protect-FreshStartSession $State $Key $reason
            } elseif (-not $State.PersistenceHealthy) { $reason = 'recovery journal unavailable' }
            elseif (@($State.Attempts.Values | Where-Object { ($Now - $_).TotalSeconds -lt $WindowSeconds }).Count -ge $Maximum) {
                $reason = "recovery budget exhausted ($Maximum attempts in ${WindowSeconds}s)"
            } else {
                if (-not $WindowReady -or [string]::IsNullOrEmpty($WindowHandle) -or $WindowHandle -eq '0' -or
                    $WindowMode -notin @('visible', 'hidden-startup')) {
                    $State.Readiness.Remove($Key)
                    $reason = 'waiting for a responsive main window'; $waiting = $true
                } else {
                    if ($Observe) {
                        if (-not $State.Readiness.ContainsKey($Key) -or $State.Readiness[$Key].Handle -ne $WindowHandle -or
                            $State.Readiness[$Key].Mode -ne $WindowMode) {
                            $State.Readiness[$Key] = @{ Handle = $WindowHandle; Mode = $WindowMode; StableProbes = 0; FailedProbes = 0 }
                        }
                        $ready = $State.Readiness[$Key]
                        $ready.StableProbes++
                        if ($ready.StableProbes -ge 2 -and -not $CdpReady) { $ready.FailedProbes++ }
                    }
                    if (-not $State.Readiness.ContainsKey($Key) -or $State.Readiness[$Key].Handle -ne $WindowHandle -or
                        $State.Readiness[$Key].Mode -ne $WindowMode -or $State.Readiness[$Key].StableProbes -lt 2 -or $State.Readiness[$Key].FailedProbes -lt 3) {
                        $reason = 'waiting for stable main-window readiness and three failed CDP probes'; $waiting = $true
                    }
                }
            }
        }
    }
    [pscustomobject]@{ Allowed = [string]::IsNullOrEmpty($reason); Waiting = $waiting; Reason = $reason }
}

function Register-FreshStartAttempt {
    param([hashtable]$State, [string]$Key, [DateTime]$Now, [string]$Path)
    $Now = $Now.ToUniversalTime()
    if ($Key -notmatch '^\d+:\d+$' -or $State.Attempts.ContainsKey($Key) -or $State.Protected.ContainsKey($Key)) {
        throw 'This app session is not eligible for another recovery attempt.'
    }
    $State.Attempts[$Key] = $Now
    $State.PendingRecovery = @{ SourceKey = $Key; RequestedUtc = $Now }
    $State.Dirty = $true
    # Commit before requesting exit. If persistence fails, no app is touched.
    Save-FreshStartState -State $State -Path $Path
}

function Release-FreshStartReservation {
    param([hashtable]$State, [string]$Key, [DateTime]$ReservedUtc, [string]$Path)
    if (-not $State.Attempts.ContainsKey($Key) -or $State.Attempts[$Key] -ne $ReservedUtc.ToUniversalTime()) {
        throw 'Recovery reservation no longer matches; refusing to refund an unknown attempt.'
    }
    $State.Attempts.Remove($Key)
    if ($null -ne $State.PendingRecovery -and $State.PendingRecovery.SourceKey -eq $Key) { $State.PendingRecovery = $null }
    $State.Readiness.Remove($Key)
    $State.Dirty = $true
    Save-FreshStartState -State $State -Path $Path
}
