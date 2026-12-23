$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$watcherPath = Join-Path $PSScriptRoot '..\scripts\windows\auto-load.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($watcherPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw ($errors.Message -join '; ') }
# Extract only health wrappers. Never invoke the live watcher or launch functions.
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\auto-load-policy.ps1')
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\common.ps1')
$wanted = @('Get-ThemeStatus','Invoke-ThemeInjection','Invoke-ThemeBase','Write-ThemeHealthWait','Open-ThemeLayoutHistory','Save-ThemeLayoutEvent')
foreach ($definition in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $wanted }, $true)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}
$script:node = 'mock-node'
$cli = 'mock-cli'
$Port = 9341
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Reset-Mocks {
    $script:calls = [System.Collections.Generic.List[object]]::new()
    $script:messages = [System.Collections.Generic.List[string]]::new()
    $script:responses = [System.Collections.Generic.Queue[object]]::new()
    $script:lastHealthWaitSignature = ''
}
function Write-AutoLoadLog([string]$Message) { $script:messages.Add($Message) }
function Invoke-ThemeCli {
    param($Node,$Cli,$Arguments,$TimeoutSeconds)
    $script:calls.Add([pscustomobject]@{Arguments=$Arguments;TimeoutSeconds=$TimeoutSeconds})
    $response = $script:responses.Dequeue()
    if ($response -is [string]) { throw $response }
    return $response
}
function Result([int]$ExitCode, [string]$Output='', [string]$ErrorText='') {
    [pscustomobject]@{ExitCode=$ExitCode;Output=$Output;Error=$ErrorText}
}
function Error-Of([scriptblock]$Action) {
    try { & $Action | Out-Null; return '' } catch { return $_.Exception.Message }
}

Reset-Mocks
$script:responses.Enqueue((Result 17 '' 'raw internal error from renderer'))
Assert-Equal (Error-Of { Get-ThemeStatus }) 'Theme status failed (exit 17): probe=helper-exit' 'keep exit code without echoing renderer text'
Assert-Equal $script:calls[0].TimeoutSeconds 16 'status deadline includes room for command completion and output'
Assert-Equal $script:messages.Count 0 'status failure never logs success'

Reset-Mocks
$script:responses.Enqueue((Result 1 '' 'error probe=discovery-timeout elapsedMs=5010 private URL'))
Assert-Equal (Error-Of { Get-ThemeStatus }) 'probe=discovery-timeout elapsedMs=5010' 'bounded discovery diagnosis'
$script:responses.Enqueue((Result 0 '{bad response'))
Assert-Equal (Error-Of { Get-ThemeStatus }) 'probe=invalid-response Theme status returned invalid JSON.' 'malformed CLI status'
Assert-Equal (Get-ThemeProbeDetail @{probeFailure='unexpected content';probeElapsedMs='unknown'}) '' 'invalid probe diagnostics not forwarded'

Reset-Mocks
$script:responses.Enqueue('helper timed out')
Assert-Equal (Error-Of { Get-ThemeStatus }) 'helper timed out' 'status timeout propagated'

Reset-Mocks
$script:responses.Enqueue((Result 2 'partial output' 'injection failed'))
Assert-Equal ((Error-Of { Invoke-ThemeInjection 'chosen' 'main-a' }) -like '*exit code 2*') $true 'injection exit failure is propagated'
Assert-Equal $script:calls.Count 1 'failed injection does not run success verification'
Assert-Equal $script:calls[0].TimeoutSeconds 45 'injection deadline'
Assert-Equal ($script:calls[0].Arguments -join ' ') 'apply --theme chosen --port 9341 --target main-a' 'targeted injection'
Assert-Equal @($script:messages | Where-Object { $_ -like '*RESULT SUCCESS*' }).Count 0 'failed injection no success log'
Assert-Equal @($script:messages | Where-Object { $_ -eq 'INJECT STDERR injection failed' }).Count 1 'stderr logged accurately'

Reset-Mocks
$script:responses.Enqueue((Result 0 '{}'))
$script:responses.Enqueue((Result 0 '[{"targetId":"other","themeId":"chosen","healthy":true}]'))
Assert-Equal ((Error-Of { Invoke-ThemeInjection 'chosen' 'main-a' }) -like '*verification failed*') $true 'another healthy target does not mask requested target failure'
Assert-Equal @($script:messages | Where-Object { $_ -like '*RESULT SUCCESS*' }).Count 0 'verification failure no success log'

Reset-Mocks
$script:responses.Enqueue((Result 0 '{}'))
$script:responses.Enqueue((Result 0 '[{"targetId":"main-a","themeId":"chosen","healthy":true}]'))
Invoke-ThemeInjection 'chosen' 'main-a'
Assert-Equal $script:calls.Count 2 'successful injection verifies status'
Assert-Equal @($script:messages | Where-Object { $_ -eq 'RESULT SUCCESS mode=inject theme=chosen target=main-a.' }).Count 1 'only verified target success is logged'

Reset-Mocks
$pending = [pscustomobject]@{targetId='main-a';documentId=1;themeId='chosen';ready=$true;healthy=$false;paused=$false;healthIssues=@('hero-decode-timeout');heroDecode=@{status='pending';reason='timeout';elapsedMs=1500;complete=$false;naturalWidth=0;naturalHeight=0;visibilityState='hidden'}}
$script:responses.Enqueue((Result 0 '{}'))
$script:responses.Enqueue((Result 0 (ConvertTo-Json -InputObject @($pending) -Depth 4 -Compress)))
Assert-Equal (Error-Of { Invoke-ThemeInjection 'chosen' 'main-a' }) '' 'post-injection timeout stays pending without failure'
Assert-Equal @($script:messages | Where-Object { $_ -like '*RESULT SUCCESS*' }).Count 0 'pending verification never claims injection success'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH WAIT*reason=timeout*' }).Count 1 'pending image reason is logged'
Assert-Equal $script:calls.Count 2 'pending injection performs no repeated apply'
$pending.heroDecode.elapsedMs = 20000
Write-ThemeHealthWait @(Get-ThemeRepairPlan (New-ThemeChoiceMemory 'chosen') @($pending))
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH WAIT*' }).Count 1 'changing elapsed time does not spam waiting logs'
$pending.documentId = 2
Write-ThemeHealthWait @(Get-ThemeRepairPlan (New-ThemeChoiceMemory 'chosen') @($pending))
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH WAIT*' }).Count 2 'a replacement document gets its own waiting log'
$pending.themeId = 'different'
$script:responses.Enqueue((Result 0 '{}'))
$script:responses.Enqueue((Result 0 (ConvertTo-Json -InputObject @($pending) -Depth 4 -Compress)))
Assert-Equal ((Error-Of { Invoke-ThemeInjection 'chosen' 'main-a' }) -like '*verification failed*') $true 'pending cannot mask the wrong selected theme'
$pending.themeId = 'chosen'; $pending.healthIssues = @('hero-decode-timeout','hero-style-not-applied')
$script:responses.Enqueue((Result 0 '{}'))
$script:responses.Enqueue((Result 0 (ConvertTo-Json -InputObject @($pending) -Depth 4 -Compress)))
Assert-Equal ((Error-Of { Invoke-ThemeInjection 'chosen' 'main-a' }) -like '*verification failed*hero-style-not-applied*') $true 'pending cannot mask a real structural failure after injection'

# Exercise the production repair loop without running the watcher. An unready
# first window must not prevent a later ready, unhealthy window from repairing.
$repairLoop = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.ForEachStatementAst] -and
    $node.Variable.VariablePath.UserPath -eq 'repair' -and $node.Condition.Extent.Text -eq '$repairs'
}, $true)
if (-not $repairLoop) { throw 'Production repair loop not found' }
$script:repairTargets = [System.Collections.Generic.List[string]]::new()
function Request-AutoLoadRepair { return $true }
function Invoke-ThemeInjection {
    param([string]$SelectedTheme,[string]$TargetId)
    $script:repairTargets.Add("${TargetId}:${SelectedTheme}")
}
$policy = @{}
$repairs = @(
    [pscustomobject]@{TargetId='decode-pending';Theme='slow';Ready=$true;Pending=$true;Issues=@('hero-decode-timeout')},
    [pscustomobject]@{TargetId='loading-first';Theme='first';Ready=$false;Issues=@('loading')},
    [pscustomobject]@{TargetId='ready-second';Theme='second';Ready=$true;Issues=@('style missing')}
)
$didRepair = $false
$budgetBlocked = $false
. ([scriptblock]::Create($repairLoop.Extent.Text))
Assert-Equal $script:repairTargets.Count 1 'unready window is skipped without stopping later repairs'
Assert-Equal $script:repairTargets[0] 'ready-second:second' 'ready unhealthy window repairs its selected theme'
Assert-Equal $didRepair $true 'successful sibling repair triggers final verification'

# Execute just the production health branch with status and injection mocks.
# This catches false HEALTH OK, repeat injection, and log spam across probes.
$healthBody = $null
foreach ($conditional in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] }, $true)) {
    foreach ($clause in $conditional.Clauses) {
        if ($clause.Item1.Extent.Text -eq '$action -eq ''health''') { $healthBody = $clause.Item2.Extent.Text }
    }
}
if (-not $healthBody) { throw 'Production health branch not found' }
$runHealth = [scriptblock]::Create($healthBody.Substring(1, $healthBody.Length - 2))
function Get-ThemeStatus { return $script:healthStatus }
function Request-AutoLoadRepair { $script:budgetCalls++; return $true }
function Invoke-ThemeInjection {
    param([string]$SelectedTheme,[string]$TargetId)
    $script:repairTargets.Add("${TargetId}:${SelectedTheme}")
    $script:healthStatus = $script:afterRepair
}
Reset-Mocks
$script:repairTargets.Clear(); $script:budgetCalls = 0
$policy = New-AutoLoadPolicy; $choices = New-ThemeChoiceMemory 'default'
$lastHealthSignature = ''
$pending.healthIssues = @('hero-decode-timeout')
$script:healthStatus = @($pending)
. $runHealth
. $runHealth
Assert-Equal $script:repairTargets.Count 0 'repeated timeout-only health probes never reinject'
Assert-Equal $script:budgetCalls 0 'pending probes consume no repair budget'
Assert-Equal $policy.Failures 0 'pending probes do not create failures'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 0 'unverified pending health never reports OK'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH WAIT*' }).Count 1 'unchanged pending probes log only once'
$pending.healthy = $true; $pending.healthIssues = @()
. $runHealth
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 1 'later decoded health reports recovery'
$pending.healthy = $false; $pending.healthIssues = @('hero-decode-timeout')
. $runHealth
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH WAIT*' }).Count 2 'a new waiting transition after healthy is logged'
$broken = [pscustomobject]@{targetId='second';themeId='second-choice';ready=$true;healthy=$false;paused=$false;healthIssues=@('hero-decode-timeout','menu-missing-or-duplicated')}
$repaired = [pscustomobject]@{targetId='second';themeId='second-choice';ready=$true;healthy=$true;paused=$false;healthIssues=@()}
$script:healthStatus = @($pending,$broken); $script:afterRepair = @($pending,$repaired)
. $runHealth
Assert-Equal $script:repairTargets.Count 1 'a pending window does not block a different broken window'
Assert-Equal $script:repairTargets[0] 'second:second-choice' 'mixed real error and timeout repairs the selected theme'
Assert-Equal $script:budgetCalls 1 'only the real repair consumes the existing budget'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 1 'repaired sibling does not falsely validate the pending window'

# Use the same status, planning and budget branch as a running watcher. Carry
# the history across a simulated watcher reload while its app stays alive.
Reset-Mocks
$script:repairTargets.Clear(); $script:budgetCalls = 0
$session = @{Key='123:133125678901234567'}
$app = 'C:\Fake\OpenAI.Codex_26.1117.3838.0_x64__package\app\ChatGPT.exe'
$layoutHistory = $null
$layoutHistoryPath = Join-Path ([IO.Path]::GetTempPath()) ("heige-layout-" + [Guid]::NewGuid().ToString('N'))
$blocked = [pscustomobject]@{
    targetId='layout';documentId=100;themeId='selected';ready=$true;paused=$false;healthy=$false
    healthIssues=@('background-occluded','hero-decode-timeout')
    backgroundDiagnostic=@{signature='background-occluded:backing:solid';layer='backing';paint='solid';coveragePercent=99}
}
try {
    $script:healthStatus = @($blocked); $script:afterRepair = @($blocked)
    . $runHealth
    $blocked.backgroundDiagnostic.coveragePercent = 98
    . $runHealth
    $layoutHistory = $null
    . $runHealth
    Assert-Equal $script:repairTargets.Count 1 'known occlusion consumes exactly one repair across watcher replacement and geometry jitter'
    Assert-Equal $script:budgetCalls 1 'monitoring unchanged occlusion consumes no further repair budget'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'LAYOUT background-occluded version=26.1117.3838.0*' }).Count 1 'package version and diagnosis logged once'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 0 'occluded window cannot pass verification'
    $blocked.healthIssues = @('background-layout-unknown')
    $blocked.backgroundDiagnostic.signature = 'background-layout-unknown:decor:gradient'
    . $runHealth
    . $runHealth
    Assert-Equal $script:repairTargets.Count 1 'unrecognized layout never triggers injection'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'LAYOUT background-layout-unknown*' }).Count 1 'unrecognized layout is reported once'
    $blocked.healthIssues = @('background-occluded')
    $blocked.backgroundDiagnostic.signature = 'background-occluded:backing:solid'
    $blocked.documentId = 101
    . $runHealth
    Assert-Equal $script:repairTargets.Count 2 'new document receives a fresh allowance'
    $blocked.themeId = 'alternate'
    . $runHealth
    Assert-Equal $script:repairTargets[2] 'layout:alternate' 'changed theme uses its own allowance and selected ID'
    $blocked.healthIssues = @('background-layout-unknown','hero-load-failed')
    $script:afterRepair = @([pscustomobject]@{targetId='layout';themeId='alternate';documentId=101;ready=$true;healthy=$true;paused=$false})
    . $runHealth
    Assert-Equal $script:repairTargets.Count 4 'independent real image failure remains repairable'
    Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 1 'genuine visual recovery can pass'
} finally {
    [IO.File]::Delete($layoutHistoryPath)
}
Reset-Mocks
$script:repairTargets.Clear(); $script:budgetCalls = 0
$choices = New-ThemeChoiceMemory 'selected'
$policy = New-AutoLoadPolicy
$script:healthStatus = @([pscustomobject]@{
    targetId='moving'; ready=$false; documentId=$null; healthy=$false; paused=$false; themeId=$null
    healthIssues=@('target-unavailable'); probeFailure='evaluate-timeout'; probeElapsedMs=9012; error='private text'
})
$probeMessage = Error-Of { . $runHealth }
Assert-Equal $probeMessage 'probe=renderer-wait target=moving ready=False issues=target-unavailable probe=evaluate-timeout elapsedMs=9012' 'preserve stage and latency only'
Assert-Equal $script:budgetCalls 0 'no injection for failed probe'
Assert-Equal $script:repairTargets.Count 0 'unavailable renderer cannot be repaired blindly'
$script:healthStatus = @()
Assert-Equal ((Error-Of { . $runHealth }) -like 'probe=no-main-window *') $true 'missing main renderer is classified'
Reset-Mocks
$script:repairTargets.Clear(); $script:budgetCalls = 0
$policy = New-AutoLoadPolicy; $choices = New-ThemeChoiceMemory 'selected'
$HealthCheckSeconds = 15; $lastBaseWait = ''; $lastHealthSignature = ''
$loadingWindow = [pscustomobject]@{targetId='intro';documentId=22;ready=$false;healthy=$false;paused=$false;themeId=$null;installed=$false;menu=$false;healthIssues=@('main-not-ready');base='waiting-root'}
$script:healthStatus = @($loadingWindow)
. $runHealth
Assert-Equal $script:calls.Count 0 'no injection before the root exists'
$loadingWindow.base='eligible'
$script:responses.Enqueue((Result 0 '{"targetId":"intro","base":"active"}'))
. $runHealth
Assert-Equal ($script:calls[0].Arguments -join ' ') 'apply --stage base --theme selected --port 9341 --target intro' 'targeted base only'
$loadingWindow.base='active'
. $runHealth
. $runHealth
Assert-Equal $script:calls.Count 1 'waiting with base does not repaint'
Assert-Equal $script:budgetCalls 1 'waiting does not consume retries'
Assert-Equal $script:repairTargets.Count 0 'full injection requires a stable surface'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 0 'base alone is not full health'
Assert-Equal @($script:messages | Where-Object { $_ -like 'BASE wait*intro:22:active*' }).Count 1 'deduplicate long offline waits'
$loadingWindow.ready=$true; $loadingWindow.base=''; $loadingWindow.healthIssues=@('menu-missing-or-duplicated')
$script:afterRepair=@([pscustomobject]@{targetId='intro';documentId=22;ready=$true;paused=$false;healthy=$true;themeId='selected';healthIssues=@()})
. $runHealth
. $runHealth
Assert-Equal $script:repairTargets.Count 1 'finish once when main arrives'
Assert-Equal $script:repairTargets[0] 'intro:selected' 'choice preserved through offline startup'
Assert-Equal @($script:messages | Where-Object { $_ -like 'HEALTH OK*' }).Count 1 'only full health can pass'
[pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
