$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\fresh-start-policy.ps1')
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\scripts\windows\auto-load.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors.Message -join '; ') }
$wanted = @('Invoke-RecoveryExitRequest', 'Wait-AppRecoveryExit', 'Protect-RecoverySuccessor', 'Invoke-NewAppRecovery')
$script:fixtureScriptsRoot = Join-Path $PSScriptRoot '..\scripts\windows'
foreach ($definition in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $wanted }, $true)) {
    # An AST-created scriptblock has no source-file PSScriptRoot. Preserve
    # the production directory resolution explicitly in this isolated fixture.
    . ([scriptblock]::Create($definition.Extent.Text.Replace('$PSScriptRoot', '$script:fixtureScriptsRoot')))
}
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Error-Of([scriptblock]$Action) { try { & $Action | Out-Null; '' } catch { $_.Exception.Message } }
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) "heige-recovery-flow-$([Guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory($fixtureRoot)
$recoveryPath = Join-Path $fixtureRoot 'state.json'
$stopPath = Join-Path $fixtureRoot 'stop'
$disabledPath = Join-Path $fixtureRoot 'disabled'
$Port = 9341; $MaxRelaunchAttempts = 3; $RelaunchWindowSeconds = 300
$script:helperPowerShell = 'mock-powershell'
$script:app = 'C:\fake\ChatGPT.exe'
$old = [pscustomobject]@{ Key='77:134384256000000005'; Id=77; StartTimeFileTime=[long]134384256000000005; StartedUtc=[DateTime]::UtcNow.AddSeconds(-10); AppPath=$script:app; MetadataKnown=$true; HasDebugPort=$false; WindowReady=$true; WindowHandle='100'; WindowMode='visible' }
$next = [pscustomobject]@{ Key='88:134384256000000015'; Id=88; StartTimeFileTime=[long]134384256000000015; StartedUtc=[DateTime]::UtcNow.AddSeconds(-1); AppPath=$script:app; MetadataKnown=$true; HasDebugPort=$false; WindowReady=$true; WindowHandle='200'; WindowMode='visible' }
function Write-AutoLoadLog([string]$Message) { $script:messages.Add($Message) }
function Write-StartupWait([string]$Key, [string]$Reason) { Write-AutoLoadLog "WAIT STARTUP $Key $Reason" }
function Invoke-ThemeCli {
    param($Node, $Cli, $Arguments, $TimeoutSeconds)
    $script:helperArguments = $Arguments
    $script:helperDeadline = $TimeoutSeconds
    return [pscustomobject]@{ ExitCode=0; Output=$script:helperOutput; Error='' }
}
function Get-CodexApp { $script:app }
function Get-AppSession { param($AppPath) $script:current }
function Test-Cdp {
    param($Port)
    $script:probes++
    return $script:ready -or ($script:recoverOnSecondProbe -and $script:probes -ge 2)
}
function Get-RemainingAppProcesses {
    param($AppPath)
    if ($script:remainingQueue.Count -gt 0) { $script:remaining = @($script:remainingQueue.Dequeue()) }
    $script:remaining
}
function Start-Sleep { param($Milliseconds) $script:sleeps++ }
function Invoke-RecoveryApply {
    param($SelectedTheme)
    $script:activations++
    $script:current = $next
    if ($script:applyFails) { throw 'fixture theme verification failed after activation' }
}
function Reset-Mocks {
    if ([IO.File]::Exists($recoveryPath)) { [IO.File]::Delete($recoveryPath) }
    $script:messages = [Collections.Generic.List[string]]::new()
    $script:remainingQueue = [Collections.Generic.Queue[object]]::new()
    $script:remaining = @()
    $script:current = $old
    $script:ready = $false; $script:recoverOnSecondProbe = $false; $script:probes = 0
    $script:requests = 0; $script:activations = 0; $script:sleeps = 0
    $script:helperFails = $false; $script:applyFails = $false; $script:probeNotReady = $false; $script:actualNotReady = $false
    $script:probeWindowChanged = $false
    $old.WindowMode = 'visible'
    $script:helperOutput = '{"status":"exited","exited":true,"processId":77,"startTimeFileTime":"134384256000000005","shutdownAttempted":true}'
    $script:state = New-FreshStartState
    foreach ($probe in 1..4) {
        [void](Get-FreshStartDecision -State $script:state -Key $old.Key -Now ([DateTime]::UtcNow) -StartedUtc $old.StartedUtc -MetadataKnown $true -WindowReady $true -WindowHandle $old.WindowHandle -Observe)
    }
}
try {
    Reset-Mocks
    $receipt = Invoke-RecoveryExitRequest -Session $old
    Assert-Equal $script:helperDeadline 60 'normal-exit helper has a hard deadline'
    Assert-Equal $script:helperArguments[([array]::IndexOf($script:helperArguments, '-StartTimeFileTime') + 1)] '134384256000000005' 'precise FILETIME is passed as a decimal string'
    Assert-Equal $script:helperArguments[([array]::IndexOf($script:helperArguments, '-ExpectedWindowHandle') + 1)] '100' 'stable window identity reaches the exit helper'
    Assert-Equal ($script:helperArguments -contains '-AllowHiddenStartup') $false 'visible mode never implicitly enables hidden shutdown'
    $old.WindowMode = 'hidden-startup'
    [void](Invoke-RecoveryExitRequest -Session $old -ProbeOnly)
    Assert-Equal ($script:helperArguments -contains '-AllowHiddenStartup') $true 'hidden startup is explicitly enabled only for that observed mode'
    Assert-Equal $script:helperArguments[([array]::IndexOf($script:helperArguments, '-ExpectedWindowMode') + 1)] 'hidden-startup' 'helper rechecks the exact stable readiness mode'
    $old.WindowMode = 'visible'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'RECOVERY EXIT pid=77 status=exited*' }).Count 1 'real helper processId receipt is accepted'
    $script:helperOutput = '{"status":"not-ready","exited":false,"processId":77,"startTimeFileTime":"134384256000000005","shutdownAttempted":false}'
    Assert-Equal (Invoke-RecoveryExitRequest -Session $old -ProbeOnly).status 'not-ready' 'probe-only not-ready is a successful non-destructive receipt'
    Assert-Equal $script:helperArguments[-1] '-ProbeOnly' 'probe-only flag reaches the helper'
    $script:helperOutput = '{"status":"not-ready","processId":77,"startTimeFileTime":"134384256000000006","shutdownAttempted":false}'
    Assert-Equal ((Error-Of { Invoke-RecoveryExitRequest -Session $old }) -like '*receipt identity*') $true 'wrong exact creation time cannot authorize a refund'
    $script:helperOutput = '{"status":"not-ready","processId":77,"startTimeFileTime":"134384256000000005","shutdownAttempted":null}'
    Assert-Equal ((Error-Of { Invoke-RecoveryExitRequest -Session $old }) -like '*shutdown state*') $true 'unknown shutdown state cannot authorize a refund'

    # Replace only the exit adapter after testing its real JSON contract. All
    # orchestration below remains production code; no app/process is touched.
    function Invoke-RecoveryExitRequest {
        param($Session, [switch]$ProbeOnly)
        if ($ProbeOnly) {
            $status = if ($script:probeNotReady) { 'not-ready' } else { 'ready' }
            $mode = if ($script:probeWindowChanged) {
                if ($Session.WindowMode -eq 'hidden-startup') { 'visible' } else { 'hidden-startup' }
            } else { $Session.WindowMode }
            return [pscustomobject]@{ status=$status; processId=$Session.Id; startTimeFileTime="$($Session.StartTimeFileTime)"; shutdownAttempted=$false; reason='fixture readiness'; windowMode=$mode; windowHandle=$Session.WindowHandle }
        }
        $script:requests++
        $saved = Read-FreshStartState $recoveryPath
        if (-not $saved.Attempts.ContainsKey($Session.Key) -or $null -eq $saved.PendingRecovery) { throw 'attempt was not persisted before exit' }
        if ($script:actualNotReady) { return [pscustomobject]@{ status='not-ready'; processId=$Session.Id; startTimeFileTime="$($Session.StartTimeFileTime)"; shutdownAttempted=$false; reason='fixture readiness changed' } }
        if ($script:helperFails) { throw 'fixture RM cleanup failed' }
        [pscustomobject]@{ status='exited'; exited=$true; processId=$Session.Id; startTimeFileTime="$($Session.StartTimeFileTime)"; shutdownAttempted=$true }
    }

    Reset-Mocks
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:requests 1 'fresh confirmed session receives one normal exit request'
    Assert-Equal $script:activations 1 'confirmed exit is paired with one safe activation'
    Assert-Equal (Read-FreshStartState $recoveryPath).Protected.ContainsKey($next.Key) $true 'automatic no-debug successor is persisted as protected'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'RESULT SUCCESS mode=recovery*' }).Count 1 'verified activation reports success'

    Reset-Mocks
    $script:ready = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:requests 0 'recovered CDP cancels exit request'
    Assert-Equal $script:activations 0 'recovered CDP cancels activation'

    Reset-Mocks
    $script:recoverOnSecondProbe = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:requests 0 'CDP is rechecked after reserving the durable attempt'

    Reset-Mocks
    $script:current = $next
    Assert-Equal ((Error-Of { Invoke-NewAppRecovery $old $script:app chosen $script:state }) -like '*identity changed*') $true 'changed exact process identity aborts recovery'
    Assert-Equal $script:requests 0 'replacement process is never sent the old exit request'

    Reset-Mocks
    $script:state.PersistenceHealthy = $false
    Assert-Equal ((Error-Of { Invoke-NewAppRecovery $old $script:app chosen $script:state }) -like '*journal unavailable*') $true 'unavailable journal blocks recovery'
    Assert-Equal $script:requests 0 'journal failure never closes app'

    Reset-Mocks
    $script:helperFails = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:activations 1 'helper cleanup error still completes activation when independent discovery confirms exit'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'RECOVERY EXIT WARNING*fixture RM cleanup failed*' }).Count 1 'helper error is preserved in warning log'

    Reset-Mocks
    $script:helperFails = $true
    $script:remaining = @([pscustomobject]@{ CommandLine='ChatGPT.exe'; ExecutablePath=$script:app })
    Assert-Equal ((Error-Of { Invoke-NewAppRecovery $old $script:app chosen $script:state }) -like '*Original app session declined*') $true 'still-running original main is distinguished from a competing launch'
    Assert-Equal $script:activations 0 'no competing activation when original main remains'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'RECOVERY EXIT ERROR*fixture RM cleanup failed*' }).Count 1 'helper failure stays observable when the original main remains'
    Assert-Equal $script:state.Protected.ContainsKey($old.Key) $false 'exit rejection does not mislabel original session as user competition'
    Assert-Equal $script:state.Attempts.ContainsKey($old.Key) $true 'actual failed shutdown remains consumed and cannot be retried'

    Reset-Mocks
    $script:probeNotReady = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:requests 0 'failed readiness probe never requests shutdown'
    Assert-Equal $script:state.Attempts.Count 0 'failed readiness probe does not consume attempt budget'
    Assert-Equal $script:activations 0 'failed readiness probe does not activate app'

    Reset-Mocks
    $old.WindowMode = 'hidden-startup'
    $script:state.Readiness[$old.Key].Mode = 'hidden-startup'
    $script:probeWindowChanged = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:requests 0 'a hidden startup becoming visible during the probe cancels shutdown'
    Assert-Equal $script:state.Attempts.Count 0 'probe mode mismatch consumes no recovery reservation'
    Assert-Equal $script:state.Readiness.ContainsKey($old.Key) $false 'probe mode mismatch requires fresh stable observations'

    Reset-Mocks
    $script:actualNotReady = $true
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal (Read-FreshStartState $recoveryPath).Attempts.Count 0 'explicit actual not-ready with no shutdown refunds the persisted reservation'
    Assert-Equal $script:activations 0 'actual not-ready keeps current app running'
    Assert-Equal $script:state.Readiness.ContainsKey($old.Key) $false 'readiness race requires new stable observations before another probe'

    Reset-Mocks
    $script:remainingQueue.Enqueue(@([pscustomobject]@{ CommandLine='ChatGPT.exe --type=renderer'; ExecutablePath=$script:app }))
    $script:remainingQueue.Enqueue(@())
    Invoke-NewAppRecovery $old $script:app chosen $script:state
    Assert-Equal $script:sleeps 1 'brief child cleanup is allowed to finish'
    Assert-Equal $script:activations 1 'activation follows child cleanup'

    Reset-Mocks
    $script:remaining = @([pscustomobject]@{ CommandLine=$null; ExecutablePath=$script:app })
    Assert-Equal ((Error-Of { Invoke-NewAppRecovery $old $script:app chosen $script:state }) -like '*Unknown app process*') $true 'unknown remaining process fails closed'
    Assert-Equal $script:activations 0 'unknown process blocks activation'

    Reset-Mocks
    $script:applyFails = $true
    Assert-Equal ((Error-Of { Invoke-NewAppRecovery $old $script:app chosen $script:state }) -like '*verification failed*') $true 'apply verification error is propagated'
    Assert-Equal (Read-FreshStartState $recoveryPath).Protected.ContainsKey($next.Key) $true 'apply failure still protects its successor'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'RESULT SUCCESS*' }).Count 0 'failed apply never reports success'
    [pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
} finally {
    if ([IO.File]::Exists($recoveryPath)) { [IO.File]::Delete($recoveryPath) }
    [IO.Directory]::Delete($fixtureRoot)
}
