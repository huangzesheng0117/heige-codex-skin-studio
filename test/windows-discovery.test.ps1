$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\auto-load-policy.ps1')
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\scripts\windows\auto-load.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors.Message -join '; ') }
$wanted = @('Get-AppObservation', 'Update-ObservedAppRuntime', 'Write-AppWindowObservation')
foreach ($definition in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $wanted }, $true)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
$script:watcherSessionId = 7
$oldPath = 'C:\fake\old\ChatGPT.exe'
$newPath = 'C:\fake\new\ChatGPT.exe'
$started = [DateTime]::FromFileTimeUtc(134384256000000005)
$main = [pscustomobject]@{ ProcessId=10; ParentProcessId=1; SessionId=7; ExecutablePath=$newPath; CommandLine='ChatGPT.exe'; CreationDate=$started.AddTicks(-5) }
$unknown = [pscustomobject]@{ ProcessId=20; ParentProcessId=10; SessionId=7; ExecutablePath=$newPath; CommandLine=$null; CreationDate=$started }
$script:rows = @($main)
$script:childGone = $false
$script:responding = $true
$script:packageQueries = 0
$script:windowMode = 'visible'; $script:windowReason = 'responsive-visible-window'; $script:windowThrows = $false
$script:messages = [Collections.Generic.List[string]]::new()
function Write-AutoLoadLog([string]$Message) { $script:messages.Add($Message) }
function Get-CimInstance {
    param($ClassName, $Filter)
    $script:lastFilter = $Filter
    $script:rows
}
function Get-Process {
    param($Id)
    if ($Id -eq 20 -and $script:childGone) { Write-Error -Message 'fixture process has exited' -Category ObjectNotFound -ErrorId NoProcessFoundForGivenId -ErrorAction Stop }
    # Owned/hidden windows can have no .NET MainWindowHandle; discovery must
    # use the same native readiness gate as the normal-exit helper instead.
    [pscustomobject]@{ Id=$Id; Path=$newPath; HasExited=$false; SessionId=7; StartTime=$started; MainWindowHandle=[IntPtr]0; Responding=$script:responding }
}
function Get-AppWindowReadiness {
    param($ProcessId, $ExecutablePath, $StartTimeFileTime, [switch]$AllowHiddenStartup)
    $script:windowArguments = @{ ProcessId=$ProcessId; ExecutablePath=$ExecutablePath; StartTimeFileTime=$StartTimeFileTime; AllowHiddenStartup=[bool]$AllowHiddenStartup }
    if ($script:windowThrows) { throw 'fixture window discovery unavailable' }
    [pscustomobject]@{
        Ready=$script:responding; Handle='100'; Mode=$script:windowMode; Reason=$script:windowReason
        EvidenceKind='fixture-primary-ready'; ReadyAtUtc=$started
        Windows=@([pscustomobject]@{Handle='100';ClassName='Chrome_WidgetWin_1';Visible=($script:windowMode -eq 'visible');Enabled=$true;Hung=(-not $script:responding)})
    }
}
function Get-CodexApp { $script:packageQueries++; $newPath }
function Get-NodeRuntime { param($AppPath) "$AppPath.node" }

$observation = Get-AppObservation -AppPath $oldPath
Assert-Equal $observation.RecoverySafe $true 'known new-package main is a safe discovery'
Assert-Equal $observation.Sessions.Count 1 'discovery keeps main from a new executable path'
Assert-Equal "$($observation.Sessions[0].StartTimeFileTime)" '134384256000000005' 'identity keeps exact .NET FILETIME despite truncated CIM metadata'
Assert-Equal ($script:lastFilter -like '*SessionId=7*') $true 'discovery is scoped to the current Windows session'
Assert-Equal $observation.Sessions[0].WindowReady $true 'native visible owned window works even with zero .NET MainWindowHandle'
Assert-Equal $observation.Sessions[0].WindowMode 'visible' 'discovery carries the shared gate readiness mode'
Assert-Equal "$($script:windowArguments.StartTimeFileTime)" '134384256000000005' 'shared readiness gate receives the exact process identity'
Assert-Equal $script:windowArguments.AllowHiddenStartup $false 'old active sessions never enable hidden startup discovery'

$script:rows = @($main, $unknown)
$observation = Get-AppObservation -AppPath $oldPath
Assert-Equal $observation.RecoverySafe $false 'unknown child metadata blocks destructive recovery'
Assert-Equal $observation.Sessions.Count 1 'unknown child does not hide a known main or abort observation'
Assert-Equal (($observation.Issues -join ';') -like '*pid=20*parent=10*CommandLine*') $true 'metadata diagnostic identifies process and missing field'
$policy = New-AutoLoadPolicy
$action = Get-AutoLoadAction -State $policy -Now ([DateTime]::UtcNow) -AppKey $observation.Sessions[0].Key -CdpReady $true -HasDebugPort $false -CanRecover $observation.RecoverySafe
Assert-Equal $action 'health' 'connected CDP health remains available while recovery metadata is incomplete'

$script:childGone = $true
$observation = Get-AppObservation -AppPath $oldPath
Assert-Equal $observation.RecoverySafe $true 'already-disappeared candidate is ignored'
Assert-Equal $observation.Issues.Count 0 'process disappearance does not create a metadata failure'
$script:rows = @($main)
$script:responding = $false
$observation = Get-AppObservation -AppPath $oldPath
Assert-Equal $observation.Sessions[0].WindowReady $false 'unresponsive main cannot pass the window gate'
Assert-Equal $observation.Sessions[0].MetadataKnown $true 'window readiness is distinct from process identity'

$script:responding = $true; $script:windowMode = 'hidden-startup'; $script:windowReason = 'verified-hidden-startup'
$savedStart = $started
$started = [DateTime]::UtcNow.AddSeconds(-10); $main.CreationDate = $started
$hidden = Get-AppObservation -AppPath $newPath
Assert-Equal $script:windowArguments.AllowHiddenStartup $true 'fresh startup explicitly allows the shared hidden evidence gate'
Assert-Equal $hidden.Sessions[0].WindowMode 'hidden-startup' 'verified hidden mode is retained for stable policy and exit checks'
Write-AppWindowObservation $hidden.Sessions[0]
Write-AppWindowObservation $hidden.Sessions[0]
Assert-Equal $script:messages.Count 1 'unchanged window evidence logs once'
Assert-Equal ($script:messages[0] -like '*mode=hidden-startup*evidence=fixture-primary-ready*visible=False*') $true 'diagnostics distinguish hidden mode from a missing main window'
$hidden.Sessions[0].WindowReadiness.Windows += [pscustomobject]@{Handle='999';ClassName='IME';Visible=$true;Enabled=$true;Hung=$false}
Write-AppWindowObservation $hidden.Sessions[0]
Assert-Equal $script:messages.Count 1 'auxiliary input windows cannot spam readiness transition logs'
$script:responding = $false; $script:windowMode = 'none'; $script:windowReason = 'startup-evidence-not-ready'
$hidden = Get-AppObservation -AppPath $newPath
Assert-Equal $hidden.Sessions[0].WindowReady $false 'hidden window without startup evidence cannot become ready'
Assert-Equal $hidden.Sessions[0].WindowReadiness.Reason 'startup-evidence-not-ready' 'wait reason keeps the independent evidence result'
Write-AppWindowObservation $hidden.Sessions[0]
Assert-Equal $script:messages.Count 2 'a readiness evidence transition gets one new diagnostic'
$script:windowThrows = $true
$hidden = Get-AppObservation -AppPath $newPath
Assert-Equal $hidden.Sessions[0].WindowReady $false 'native readiness errors fail closed'
Assert-Equal ($hidden.Sessions[0].WindowReadiness.Reason -like '*fixture window discovery unavailable*') $true 'window-read errors remain diagnosable'
$started = $savedStart; $main.CreationDate = $started.AddTicks(-5)
$script:windowThrows = $false; $script:windowMode = 'visible'; $script:responding = $true

$now = [DateTime]::UtcNow
$runtime = @{ App=$oldPath; Node='old-node'; NextRefresh=$now.AddSeconds(60); NextMismatchRefresh=[DateTime]::MinValue; MismatchSignature='' }
[void](Update-ObservedAppRuntime -Runtime $runtime -Observation $observation -Now $now)
Assert-Equal $script:packageQueries 1 'new running path immediately invalidates package cache before its 60s expiry'
Assert-Equal $runtime.App $newPath 'latest package path replaces cached path'
Assert-Equal $runtime.Node "$newPath.node" 'runtime discovery follows the updated official package'
[void](Update-ObservedAppRuntime -Runtime $runtime -Observation $observation -Now $now.AddSeconds(2))
Assert-Equal $script:packageQueries 1 'stable matching package is not queried on every poll'

# Verify that the production observation/resolution block precedes action
# backoff and has no early retry guard that would hide cold startups.
$loop = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.WhileStatementAst] -and $node.Condition.Extent.Text -eq '$true' -and $node.Extent.Text -like '*$observation = Get-AppObservation*' }, $true)
$discoveryOffset = $loop.Extent.Text.IndexOf('$observation = Get-AppObservation')
$actionOffset = $loop.Extent.Text.IndexOf('$action = Get-AutoLoadAction')
Assert-Equal ($discoveryOffset -ge 0 -and $discoveryOffset -lt $actionOffset) $true 'process discovery precedes action backoff evaluation'
Assert-Equal ($loop.Extent.Text -match 'if \(\$now -lt \$policy.NextRetry\)') $false 'action backoff cannot skip process discovery'
[pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
