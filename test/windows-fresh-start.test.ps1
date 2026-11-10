$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\fresh-start-policy.ps1')
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Error-Of([scriptblock]$Action) { try { & $Action | Out-Null; '' } catch { $_.Exception.Message } }
$epoch = [DateTime]'2026-11-07T08:00:00Z'
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) "heige-recovery-policy-$([Guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory($fixtureRoot)
$path = Join-Path $fixtureRoot 'state.json'
function Decision($State, [string]$Key = '10:134384256000000005', [int]$Age = 10, [int]$Seconds = 0, [bool]$Known = $true, [bool]$Debug = $false, [bool]$Connected = $false) {
    foreach ($probe in 1..4) {
        $decision = Get-FreshStartDecision -State $State -Key $Key -Now $epoch.AddSeconds($Seconds) -StartedUtc $epoch.AddSeconds($Seconds - $Age) -MetadataKnown $Known -HasDebugPort $Debug -CdpReady $Connected -WindowReady $true -WindowHandle '100' -Observe
    }
    $decision
}
try {
    $s = New-FreshStartState
    Assert-Equal (Decision $s).Allowed $true 'fresh official startup is eligible'
    $s = New-FreshStartState
    Assert-Equal (Decision $s '10:134384256000000005' 121).Allowed $false 'old existing session is protected'
    Assert-Equal (Decision $s).Allowed $false 'old protection cannot be removed by later observations'
    Assert-Equal (Decision (New-FreshStartState) '10:134384256000000005' 10 0 $false).Allowed $false 'unknown metadata cannot authorize shutdown'
    Assert-Equal (Decision (New-FreshStartState) '').Allowed $false 'no app cannot authorize activation'
    foreach ($mode in @('debug', 'connected')) {
        $s = New-FreshStartState
        $decision = Decision $s '10:134384256000000005' 10 0 $true ($mode -eq 'debug') ($mode -eq 'connected')
        Assert-Equal $decision.Allowed $false "$mode app is protected"
        Save-FreshStartState $s $path
        $restored = Read-FreshStartState $path
        Assert-Equal (Decision $restored).Allowed $false "$mode protection survives watcher replacement and a missing endpoint"
    }
    $s = New-FreshStartState
    Register-FreshStartAttempt $s '10:134384256000000005' $epoch $path
    $s = Read-FreshStartState $path
    Assert-Equal (Decision $s).Allowed $false 'exact process attempt survives watcher replacement'
    Assert-Equal $s.Attempts.ContainsKey('10:134384256000000005') $true 'FILETIME is stored as an exact string key'
    Assert-Equal ((Error-Of { Register-FreshStartAttempt $s '10:134384256000000005' $epoch $path }) -like '*another recovery*') $true 'second attempt is rejected before persistence'
    Assert-Equal (Decision $s '11:134384256000000015').Allowed $false 'automatic successor is protected across watcher replacement even without debug flags'
    Save-FreshStartState $s $path
    Assert-Equal (Decision (Read-FreshStartState $path) '11:134384256000000015').Allowed $false 'successor protection is persistent'
    Assert-Equal (Decision $s '10:134384256000000025').Allowed $true 'PID reuse with a different exact creation time is a distinct session'
    $s = New-FreshStartState
    foreach ($index in 1..3) {
        Register-FreshStartAttempt $s "${index}:134384256000000005" $epoch.AddSeconds($index * 10) $path
        $s.PendingRecovery = $null
        $s.Dirty = $true
        Save-FreshStartState $s $path
    }
    $s = Read-FreshStartState $path
    Assert-Equal (Decision $s '4:134384256000000005' 10 50).Allowed $false 'three attempts in five minutes block a fourth after watcher reload'
    Assert-Equal (Decision $s '5:134384256000000005' 10 311).Allowed $true 'rolling recovery budget expires for a new startup'
    Assert-Equal (Decision $s '1:134384256000000005' 10 311).Allowed $false 'single-session attempt never expires with the global budget'
    $s = New-FreshStartState
    $failedPath = Join-Path $fixtureRoot 'missing\state.json'
    Assert-Equal ([string]::IsNullOrEmpty((Error-Of { Register-FreshStartAttempt $s '30:134384256000000005' $epoch $failedPath }))) $false 'journal write failure is surfaced before any exit request'
    Assert-Equal $s.PersistenceHealthy $false 'write failure disables further recovery'
    $s.PendingRecovery = $null
    Assert-Equal (Decision $s '31:134384256000000005').Allowed $false 'new identities cannot bypass failed persistence'
    $s = New-FreshStartState
    $coldKey = '40:134384256000000005'
    $coldStart = $epoch.AddSeconds(-10)
    $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch -StartedUtc $coldStart -MetadataKnown $true -WindowReady $false -Observe
    Assert-Equal $cold.Waiting $true 'cold startup waits for its main window'
    Assert-Equal $s.Attempts.Count 0 'waiting for a window does not consume an attempt'
    Save-FreshStartState $s $path
    $s = Read-FreshStartState $path
    foreach ($probe in 1..3) {
        $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(120 + $probe) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '200' -Observe
        Assert-Equal $cold.Allowed $false 'fresh tracking survives 120s but readiness still needs stable window and three subsequent failures'
    }
    $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(124) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '200' -Observe
    Assert-Equal $cold.Allowed $true 'tracked cold startup can recover after 120s and before its 180s deadline'
    $changed = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(124) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '202'
    Assert-Equal $changed.Waiting $true 'pre-exit recheck cannot use stability from a replaced window'
    $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(125) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '201' -Observe
    Assert-Equal $cold.Waiting $true 'replacement window must establish readiness again'
    $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(171) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $false -Observe
    Assert-Equal $cold.Waiting $false 'startup deadline becomes manual protection rather than endless waiting'
    Assert-Equal $s.Protected.ContainsKey($coldKey) $true '180s startup timeout never closes a late active window'
    foreach ($probe in 1..4) {
        $cold = Get-FreshStartDecision -State $s -Key $coldKey -Now $epoch.AddSeconds(172) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '201' -WindowMode 'hidden-startup' -Observe
    }
    Assert-Equal $cold.Allowed $false 'new hidden-startup support cannot unlock an already protected identity'
    $s = New-FreshStartState
    $hiddenKey = '41:134384256000000005'
    $hidden = Get-FreshStartDecision -State $s -Key $hiddenKey -Now $epoch -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '300' -WindowMode 'hidden-startup' -Observe
    Assert-Equal $hidden.Waiting $true 'verified hidden startup still requires repeated stable observations'
    foreach ($probe in 1..3) {
        $hidden = Get-FreshStartDecision -State $s -Key $hiddenKey -Now $epoch.AddSeconds($probe) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '300' -WindowMode 'hidden-startup' -Observe
    }
    Assert-Equal $hidden.Allowed $true 'verified hidden startup can use the same bounded fresh-session recovery'
    $changed = Get-FreshStartDecision -State $s -Key $hiddenKey -Now $epoch.AddSeconds(4) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '300' -WindowMode 'visible'
    Assert-Equal $changed.Waiting $true 'pre-exit recheck rejects a mode change even when the handle stays the same'
    $changed = Get-FreshStartDecision -State $s -Key $hiddenKey -Now $epoch.AddSeconds(4) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '300' -WindowMode 'visible' -Observe
    Assert-Equal $changed.Waiting $true 'first visible observation cannot reuse hidden readiness'
    Assert-Equal $s.Readiness[$hiddenKey].StableProbes 1 'mode transition restarts the stability counter'
    $changed = Get-FreshStartDecision -State $s -Key $hiddenKey -Now $epoch.AddSeconds(5) -StartedUtc $coldStart -MetadataKnown $true -WindowReady $true -WindowHandle '300' -WindowMode 'unknown' -Observe
    Assert-Equal $changed.Allowed $false 'unknown readiness modes fail closed'
    $s = New-FreshStartState
    Register-FreshStartAttempt $s '50:134384256000000005' $epoch $path
    Assert-Equal ([string]::IsNullOrEmpty((Error-Of { Release-FreshStartReservation $s '50:134384256000000005' $epoch.AddSeconds(1) $path }))) $false 'refund cannot release a different reservation'
    Release-FreshStartReservation $s '50:134384256000000005' $epoch $path
    $s = Read-FreshStartState $path
    Assert-Equal $s.Attempts.Count 0 'explicit no-shutdown outcome refunds only its own persisted reservation'
    Assert-Equal ($null -eq $s.PendingRecovery) $true 'refunded reservation leaves no successor chain'
    [IO.File]::WriteAllText($path, '{bad json')
    Assert-Equal ([string]::IsNullOrEmpty((Error-Of { Read-FreshStartState $path }))) $false 'corrupt journal is never silently reset'
    [pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
} finally {
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    [IO.Directory]::Delete($fixtureRoot)
}
