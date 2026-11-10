$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\graceful-exit.ps1')
$script:passed = 0
function Assert-True($Value, [string]$Label) {
    if (-not $Value) { throw "Assertion failed: $Label" }
    $script:passed++
}
function Reset-Fixture {
    $script:started=0; $script:registered=0; $script:shutdowns=0; $script:ended=0; $script:targetReads=0
    $script:missing=$false; $script:stays=$false; $script:shutdownFails=$false; $script:registerFails=$false; $script:endFails=$false
    $script:target = [pscustomobject]@{ProcessId=777;StartTimeFileTime=123456789;ExecutablePath='C:\fixture\ChatGPT.exe';SessionId=1;UserSid='S-fixture'}
    $script:affected = @([pscustomobject]@{ProcessId=777;StartTimeFileTime=123456789;SessionId=1;ApplicationType=1})
    $script:changeOnRecheck=$false
    $script:windowReads=0; $script:windowNotReady=$false; $script:windowLosesReady=$false
    $script:hidden=$false; $script:windowClass='Chrome_WidgetWin_1'; $script:windowSized=$true; $script:windowHung=$false
    $script:windowChangesHandle=$false; $script:windowBecomesVisible=$false
    $script:visibleAux=$false; $script:extraHiddenChrome=$false
    $script:ageSeconds=10; $script:evidenceReads=0; $script:evidenceReady=$true; $script:evidenceLosesReady=$false
}
function Get-AppExitIdentity {
    param($ProcessId)
    if($ProcessId -eq $PID) { return [pscustomobject]@{ProcessId=$PID;SessionId=1;UserSid='S-fixture'} }
    $script:targetReads++
    if($script:missing -or ($script:shutdowns -gt 0 -and -not $script:stays)){return $null}
    if($script:changeOnRecheck -and $script:targetReads -ge 3){$script:target.StartTimeFileTime++}
    return $script:target
}
function Start-AppExitSession { $script:started++; return [uint32]123 }
function Register-AppExitTarget {
    param($Handle,$ProcessId,$StartTimeFileTime)
    Assert-True ($Handle -eq 123 -and $ProcessId -eq 777 -and $StartTimeFileTime -eq 123456789) 'only exact target is registered'
    $script:registered++
    if($script:registerFails){throw 'fixture register failed'}
}
function Get-AppExitAffected {
    param($Handle)
    foreach($entry in $script:affected){
        $entry | Add-Member -Force NoteProperty AppStatus $(if($script:shutdowns -gt 0){16}else{1})
        $entry | Add-Member -Force NoteProperty Restartable $true
    }
    return $script:affected
}
function Get-AppExitWindows {
    param($ProcessId)
    $script:windowReads++
    [pscustomobject]@{
        Handle=$(if($script:windowChangesHandle -and $script:windowReads -gt 1){'5678'}else{'1234'})
        ClassName=$script:windowClass;Sized=$script:windowSized;Hung=$script:windowHung
        Enabled=(-not $script:windowNotReady -and -not ($script:windowLosesReady -and $script:windowReads -gt 1))
        Visible=(-not $script:hidden -or ($script:windowBecomesVisible -and $script:windowReads -gt 1))
    }
    if($script:visibleAux){[pscustomobject]@{Handle='1';ClassName='IME';Sized=$true;Hung=$false;Enabled=$true;Visible=$true}}
    if($script:extraHiddenChrome){[pscustomobject]@{Handle='901';ClassName='Chrome_WidgetWin_1';Sized=$true;Hung=$false;Enabled=$true;Visible=$false}}
}
function Get-AppExitUtcNow { [DateTime]::FromFileTimeUtc(123456789).AddSeconds($script:ageSeconds) }
function Get-AppStartupEvidence {
    param($ProcessId,$ExecutablePath,$StartTimeFileTime)
    $script:evidenceReads++
    [pscustomobject]@{Ready=($script:evidenceReady -and -not ($script:evidenceLosesReady -and $script:evidenceReads -gt 1));Reason='fixture-evidence';EvidenceKind='official-log';ReadyAtUtc=[DateTime]::FromFileTimeUtc(123456789).AddSeconds(2)}
}
function Send-AppExitRequest {
    param($Handle)
    $script:shutdowns++
    if($script:shutdownFails){throw [ComponentModel.Win32Exception]::new(351,'fixture normal shutdown refused (351)')}
}
function End-AppExitSession { param($Handle) $script:ended++; if($script:endFails){throw 'fixture session cleanup failed'} }
function Start-Sleep { param($Milliseconds) }
function Invoke-Fixture {
    param([switch]$ProbeOnly,[switch]$AllowHiddenStartup,[string]$ExpectedWindowHandle='', [string]$ExpectedWindowMode='')
    $script:failure=$null; $script:result=$null; $script:exception=$null
    try { $script:result=Request-AppGracefulExit -ProcessId 777 -ExecutablePath 'C:\fixture\ChatGPT.exe' -StartTimeFileTime 123456789 -ExitTimeoutSeconds 0.01 -ProbeOnly:$ProbeOnly -AllowHiddenStartup:$AllowHiddenStartup -ExpectedWindowHandle $ExpectedWindowHandle -ExpectedWindowMode $ExpectedWindowMode }
    catch { $script:failure=$_.Exception.Message; $script:exception=$_.Exception }
}

Reset-Fixture; Invoke-Fixture
Assert-True ($script:result.exited -and $script:result.status -eq 'exited') 'normal exit verified'
Assert-True ($script:shutdowns -eq 1 -and $script:ended -eq 1) 'one request and session cleanup'

Reset-Fixture; $script:missing=$true; Invoke-Fixture
Assert-True ($script:result.status -eq 'already-exited' -and $script:started -eq 0) 'already-exited target causes no RM operation'

foreach($property in @('ProcessId','StartTimeFileTime','ExecutablePath','SessionId','UserSid')){
    Reset-Fixture
    if($property -in @('ExecutablePath','UserSid')){$script:target.$property='C:\wrong\other.exe'}else{$script:target.$property++}
    Invoke-Fixture
    Assert-True ($script:failure -and $script:started -eq 0 -and $script:shutdowns -eq 0) "identity mismatch $property fails before RM session"
}

foreach($problem in @('empty','extra','pid','time','session','service')){
    Reset-Fixture
    switch($problem){
        'empty' {$script:affected=@()}
        'extra' {$script:affected=@($script:affected[0],$script:affected[0])}
        'pid' {$script:affected[0].ProcessId++}
        'time' {$script:affected[0].StartTimeFileTime++}
        'session' {$script:affected[0].SessionId++}
        'service' {$script:affected[0].ApplicationType=3}
    }
    Invoke-Fixture
    Assert-True ($script:failure -like '*exactly the requested application*' -and $script:shutdowns -eq 0 -and $script:ended -eq 1) "affected list $problem fails closed and ends session"
}

Reset-Fixture; $script:changeOnRecheck=$true; Invoke-Fixture
Assert-True ($script:failure -like '*PID was reused*' -and $script:shutdowns -eq 0 -and $script:ended -eq 1) 'PID reuse during discovery cancels shutdown'

Reset-Fixture; $script:registerFails=$true; Invoke-Fixture
Assert-True ($script:failure -like '*register failed*' -and $script:shutdowns -eq 0 -and $script:ended -eq 1) 'registration failure cleans up session'

Reset-Fixture; $script:shutdownFails=$true; $script:stays=$true; Invoke-Fixture
Assert-True ($script:failure -like '*shutdown refused*' -and $script:shutdowns -eq 1 -and $script:ended -eq 1) 'normal shutdown rejection is preserved without fallback'
$diagnostics=$script:exception.Data['AppExitDiagnostics']
Assert-True ($diagnostics.nativeCode -eq 351 -and $diagnostics.shutdownAttempted) 'native failure code and attempted flag preserved'
Assert-True ($diagnostics.affectedAfter.Count -eq 1 -and $diagnostics.affectedAfter[0].AppStatus -eq 16 -and $diagnostics.affectedAfter[0].Restartable) 'failed same-session RM state captured before cleanup'

Reset-Fixture; $script:shutdownFails=$true; $script:endFails=$true; $script:stays=$true; Invoke-Fixture
$diagnostics=$script:exception.Data['AppExitDiagnostics']
Assert-True ($script:failure -like '*shutdown refused*' -and $diagnostics.nativeCode -eq 351 -and $diagnostics.shutdownAttempted -and $diagnostics.cleanupError -like '*cleanup failed*') 'cleanup failure cannot replace shutdown rejection or attempted state'

Reset-Fixture; $script:endFails=$true; Invoke-Fixture
$diagnostics=$script:exception.Data['AppExitDiagnostics']
Assert-True ($script:failure -like '*cleanup failed*' -and $diagnostics.shutdownAttempted -and $script:shutdowns -eq 1) 'cleanup failure after normal exit still preserves attempted state'

Reset-Fixture; $script:stays=$true; Invoke-Fixture
Assert-True ($script:failure -like '*not forced to stop*' -and $script:shutdowns -eq 1 -and $script:ended -eq 1) 'non-exiting app is left running'

Reset-Fixture; $script:windowNotReady=$true; Invoke-Fixture
Assert-True ($script:result.status -eq 'not-ready' -and -not $script:result.shutdownAttempted -and $script:started -eq 0) 'cold-start process without responsive GUI does not consume a shutdown'
Assert-True ($script:result.processId -eq 777 -and $script:result.startTimeFileTime -ceq '123456789') 'not-ready result preserves exact target identity'

foreach($type in @(0,5)){
    Reset-Fixture; $script:affected[0].ApplicationType=$type; Invoke-Fixture
    Assert-True ($script:result.status -eq 'not-ready' -and -not $script:result.shutdownAttempted -and $script:shutdowns -eq 0 -and $script:ended -eq 1) "unready RM type $type causes no shutdown"
}

Reset-Fixture; Invoke-Fixture -ProbeOnly
Assert-True ($script:result.status -eq 'ready' -and -not $script:result.shutdownAttempted -and $script:shutdowns -eq 0 -and $script:ended -eq 1) 'readiness-only probe never issues shutdown'

Reset-Fixture; $script:windowLosesReady=$true; Invoke-Fixture
Assert-True ($script:result.status -eq 'not-ready' -and $script:result.reason -eq 'window-became-unready' -and -not $script:result.shutdownAttempted -and $script:shutdowns -eq 0 -and $script:ended -eq 1) 'actual exit rechecks readiness and leaves an unready window untouched'

Reset-Fixture; $script:hidden=$true; Invoke-Fixture
Assert-True ($script:result.status -eq 'not-ready' -and $script:started -eq 0 -and $script:evidenceReads -eq 0) 'hidden windows require explicit startup authority'

Reset-Fixture; $script:hidden=$true; Invoke-Fixture -AllowHiddenStartup -ProbeOnly -ExpectedWindowHandle '1234' -ExpectedWindowMode 'hidden-startup'
Assert-True ($script:result.status -eq 'ready' -and $script:result.windowMode -eq 'hidden-startup' -and $script:result.windowHandle -eq '1234' -and $script:shutdowns -eq 0 -and $script:evidenceReads -eq 2) 'hidden probe independently verifies official evidence twice without shutdown'

Reset-Fixture; $script:hidden=$true; $script:affected[0].ApplicationType=2; Invoke-Fixture -AllowHiddenStartup
Assert-True ($script:result.exited -and $script:result.windowMode -eq 'hidden-startup' -and $script:shutdowns -eq 1 -and $script:evidenceReads -eq 2) 'fresh hidden GUI with official evidence can normally exit once'

foreach($age in @(-1,181)){
    Reset-Fixture; $script:hidden=$true; $script:ageSeconds=$age; Invoke-Fixture -AllowHiddenStartup
    Assert-True ($script:result.reason -eq 'hidden-startup-outside-fresh-window' -and $script:started -eq 0 -and $script:evidenceReads -eq 0) "hidden session age $age cannot bypass fresh window"
}

foreach($problem in @('class','size','hung','disabled','evidence')){
    Reset-Fixture; $script:hidden=$true
    switch($problem){
        'class' {$script:windowClass='OwlElectron_NotifyIconHostWindow'}
        'size' {$script:windowSized=$false}
        'hung' {$script:windowHung=$true}
        'disabled' {$script:windowNotReady=$true}
        'evidence' {$script:evidenceReady=$false}
    }
    Invoke-Fixture -AllowHiddenStartup
    Assert-True ($script:result.status -eq 'not-ready' -and $script:started -eq 0 -and $script:shutdowns -eq 0) "hidden $problem failure leaves the app untouched"
}

Reset-Fixture; $script:hidden=$true; $script:evidenceLosesReady=$true; Invoke-Fixture -AllowHiddenStartup
Assert-True ($script:result.status -eq 'not-ready' -and -not $script:result.shutdownAttempted -and $script:shutdowns -eq 0 -and $script:ended -eq 1 -and $script:evidenceReads -eq 2) 'official evidence is checked again immediately before shutdown'

foreach($type in @(0,5)){
    Reset-Fixture; $script:hidden=$true; $script:affected[0].ApplicationType=$type; Invoke-Fixture -AllowHiddenStartup
    Assert-True ($script:result.reason -eq 'rm-app-not-gui-ready' -and $script:shutdowns -eq 0 -and $script:ended -eq 1) "hidden RM type $type remains rejected"
}

Reset-Fixture; Invoke-Fixture -ExpectedWindowHandle 'other' -ExpectedWindowMode 'visible'
Assert-True ($script:result.reason -eq 'window-state-mismatch' -and $script:started -eq 0) 'stale expected window handle cancels before RM registration'

Reset-Fixture; Invoke-Fixture -ExpectedWindowHandle '1234' -ExpectedWindowMode 'hidden-startup'
Assert-True ($script:result.reason -eq 'window-state-mismatch' -and $script:started -eq 0 -and $script:result.windowMode -eq 'visible') 'visible window cannot reuse hidden startup stability'

Reset-Fixture; $script:windowChangesHandle=$true; Invoke-Fixture
Assert-True ($script:result.reason -eq 'window-state-changed' -and $script:shutdowns -eq 0 -and -not $script:result.shutdownAttempted) 'window replacement during helper never reuses readiness'

Reset-Fixture; $script:hidden=$true; $script:windowBecomesVisible=$true; Invoke-Fixture -AllowHiddenStartup
Assert-True ($script:result.reason -eq 'window-state-changed' -and $script:result.windowMode -eq 'visible' -and $script:shutdowns -eq 0) 'hidden-to-visible transition during helper is not closed'

Reset-Fixture; $script:windowClass='IME'; Invoke-Fixture -AllowHiddenStartup
Assert-True ($script:result.status -eq 'not-ready' -and $script:started -eq 0 -and $script:evidenceReads -eq 0) 'visible IME alone never qualifies as an application window'

Reset-Fixture; $script:visibleAux=$true; Invoke-Fixture -ProbeOnly
Assert-True ($script:result.status -eq 'ready' -and $script:result.windowMode -eq 'visible' -and $script:result.windowHandle -eq '1234') 'visible auxiliary window cannot replace the visible Chrome main window'

Reset-Fixture; $script:hidden=$true; $script:visibleAux=$true; Invoke-Fixture -AllowHiddenStartup -ProbeOnly
Assert-True ($script:result.status -eq 'ready' -and $script:result.windowMode -eq 'hidden-startup' -and $script:evidenceReads -eq 2) 'visible IME neither bypasses evidence nor blocks valid hidden startup'

Reset-Fixture; $script:hidden=$true; $script:visibleAux=$true; $script:evidenceReady=$false; Invoke-Fixture -AllowHiddenStartup
Assert-True ($script:result.status -eq 'not-ready' -and $script:started -eq 0 -and $script:evidenceReads -eq 1) 'visible IME does not authorize a hidden Chrome window without evidence'

foreach($unready in @('hung','disabled')){
    Reset-Fixture; $script:extraHiddenChrome=$true
    if($unready -eq 'hung'){$script:windowHung=$true}else{$script:windowNotReady=$true}
    Invoke-Fixture -AllowHiddenStartup
    Assert-True ($script:result.reason -eq 'visible-window-not-ready' -and $script:started -eq 0 -and $script:evidenceReads -eq 0) "visible $unready Chrome cannot fall back to another hidden window"
}
[pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
