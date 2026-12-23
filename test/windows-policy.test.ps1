$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\auto-load-policy.ps1')
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Action($State, [int]$Seconds, [bool]$Connected = $true, [string]$Key = 'app1', [bool]$Debug = $false) {
    Get-AutoLoadAction -State $State -Now $script:epoch.AddSeconds($Seconds) -AppKey $Key -CdpReady $Connected -HasDebugPort $Debug
}
$script:epoch = [DateTime]'2026-11-06T08:00:00Z'

$s = New-AutoLoadPolicy
Assert-Equal (Action $s 0) 'health' 'initial health'
Assert-Equal (Action $s 10) 'wait' 'health interval'
Assert-Equal (Action $s 15) 'health' 'continuous health with unchanged CDP'
[void](Register-AutoLoadFailure $s $script:epoch.AddSeconds(16))
Assert-Equal (Action $s 20) 'wait' 'CDP-ready failures obey backoff'
Assert-Equal (Action $s 31) 'health' 'backoff expires'

$s = New-AutoLoadPolicy
foreach ($delay in @(15,30,60,120,120)) {
    Assert-Equal (Register-AutoLoadFailure $s $script:epoch) $delay 'exponential backoff'
}
Reset-AutoLoadFailures $s
Assert-Equal $s.Failures 0 'verified health resets failures'
Assert-Equal (Register-AutoLoadFailure $s $script:epoch) 15 'recovery resets delay'

$s = New-AutoLoadPolicy
Assert-Equal (Action $s 0 $false) 'wait' 'startup grace first probe'
Assert-Equal (Action $s 8 $false) 'wait' 'startup grace second probe'
Assert-Equal (Action $s 16 $false) 'manual' 'new non-debug app is never automatically closed'
Assert-Equal (Action $s 3600 $false) 'wait' 'manual instruction does not spam or escalate to restart'
Assert-Equal (Action $s 3601 $true) 'health' 'manual wait still detects a recovered endpoint'

$s = New-AutoLoadPolicy
foreach ($second in @(0, 8)) { [void](Get-AutoLoadAction -State $s -Now $script:epoch.AddSeconds($second) -AppKey 'fresh' -CdpReady $false -HasDebugPort $false -CanRecover $true) }
Assert-Equal (Get-AutoLoadAction -State $s -Now $script:epoch.AddSeconds(16) -AppKey 'fresh' -CdpReady $false -HasDebugPort $false -CanRecover $true) 'recover' 'only persisted-policy-approved fresh session recovers after grace and probes'
$s = New-AutoLoadPolicy -ProtectedAppKey 'maintenance'
foreach ($second in @(0, 8)) { [void](Get-AutoLoadAction -State $s -Now $script:epoch.AddSeconds($second) -AppKey 'maintenance' -CdpReady $false -HasDebugPort $false -CanRecover $true) }
Assert-Equal (Get-AutoLoadAction -State $s -Now $script:epoch.AddSeconds(16) -AppKey 'maintenance' -CdpReady $false -HasDebugPort $false -CanRecover $true) 'manual' 'explicit maintenance protection overrides fresh-session eligibility'

$s = New-AutoLoadPolicy -ProtectedAppKey 'app1'
[void](Action $s 0 $false)
[void](Action $s 8 $false)
Assert-Equal (Action $s 16 $false) 'manual' 'existing app never auto-restarts'
Assert-Equal (Action $s 18 $false) 'wait' 'manual advice logged once'

$s = New-AutoLoadPolicy
[void](Action $s 0 $false 'app1' $true)
[void](Action $s 8 $false 'app1' $true)
Assert-Equal (Action $s 16 $false 'app1' $true) 'manual' 'debug-enabled busy app never restarts'

$s = New-AutoLoadPolicy
[void](Action $s 0)
[void](Action $s 20 $false)
[void](Action $s 22 $false)
Assert-Equal (Action $s 24 $false) 'manual' 'formerly connected app never restarts'
Assert-Equal (Action $s 25 $false '') 'wait' 'no process means no launch'
[void](Action $s 26 $false 'app1')
[void](Action $s 35 $false 'app1')
Assert-Equal (Action $s 42 $false 'app1') 'manual' 'protected identity survives observation gap'

$s = New-AutoLoadPolicy
foreach ($second in @(0,20,40)) {
    Assert-Equal (Request-AutoLoadRepair $s $script:epoch.AddSeconds($second) inject) $true 'injection budget accepts first three'
}
Assert-Equal (Request-AutoLoadRepair $s $script:epoch.AddSeconds(50) inject) $false 'fourth injection suppressed'
Assert-Equal $s.BudgetReport $true 'first suppression announced'
[void](Request-AutoLoadRepair $s $script:epoch.AddSeconds(70) inject)
Assert-Equal $s.BudgetReport $false 'no repeated suppression log spam'
[void](Action $s 80 $false 'replacement')
Assert-Equal (Request-AutoLoadRepair $s $script:epoch.AddSeconds(80) inject) $false 'churn does not reset budget'
Assert-Equal (Action $s 100 $false 'replacement') 'wait' 'replacement still requires enough failed probes'
Assert-Equal (Action $s 102 $false 'replacement') 'manual' 'process churn never authorizes closure'
Assert-Equal (Request-AutoLoadRepair $s $script:epoch.AddSeconds(300) inject) $true 'rolling budget expires'

$memory = New-ThemeChoiceMemory 'default'
$healthy = [pscustomobject]@{targetId='a';themeId='chosen';ready=$true;healthy=$true;paused=$false}
Assert-Equal @(Get-ThemeRepairPlan $memory @($healthy)).Count 0 'healthy chosen theme is not replaced'
$missing = [pscustomobject]@{targetId='b';themeId=$null;ready=$true;healthy=$false;paused=$false;healthIssues=@('style missing')}
$plan = @(Get-ThemeRepairPlan $memory @($missing))
Assert-Equal $plan[0].Theme 'chosen' 'replacement renderer uses last selection'
Assert-Equal $plan[0].TargetId 'b' 'repair targets only broken window'
$paused = [pscustomobject]@{targetId='b';themeId=$null;ready=$true;healthy=$false;paused=$true}
Assert-Equal @(Get-ThemeRepairPlan $memory @($paused)).Count 0 'native mode is intentional'
Assert-Equal @(Get-ThemeRepairPlan $memory @($missing)).Count 0 'native intent survives missing marker'
$newChoice = [pscustomobject]@{targetId='b';themeId='other';ready=$true;healthy=$false;paused=$false}
Assert-Equal @(Get-ThemeRepairPlan $memory @($newChoice))[0].Theme 'other' 'explicit choice clears old pause memory'
$churning = [pscustomobject]@{targetId='c';themeId=$null;ready=$false;healthy=$false;paused=$false;healthIssues=@('target vanished')}
Assert-Equal @(Get-ThemeRepairPlan $memory @($churning))[0].Ready $false 'unready targets wait instead of inject'
$secondHealthy = [pscustomobject]@{targetId='d';themeId='second';ready=$true;healthy=$true;paused=$false}
$plans = @(Get-ThemeRepairPlan $memory @($healthy,$secondHealthy,$missing))
Assert-Equal $plans.Count 1 'healthy windows excluded from targeted repairs'

$memory = New-ThemeChoiceMemory 'default'
$pending = [pscustomobject]@{targetId='slow';documentId=1;themeId='chosen';ready=$true;healthy=$false;paused=$false;healthIssues=@('hero-decode-timeout');heroDecode=@{status='pending';reason='timeout'}}
$plans = @(Get-ThemeRepairPlan $memory @($pending))
Assert-Equal $plans.Count 1 'pending is retained so an empty repair plan cannot imply health'
Assert-Equal $plans[0].Pending $true 'decode timeout alone waits'
Assert-Equal $plans[0].Theme 'chosen' 'pending preserves the chosen theme'
$pending.healthIssues = @('hero-decode-timeout','main-surface-opaque')
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending))[0].Pending $false 'a real structural problem still repairs alongside timeout'
$pending.healthIssues = @('hero-load-failed')
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending))[0].Pending $false 'real load failure remains repairable'
$pending.healthIssues = @('hero-decode-failed')
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending))[0].Pending $false 'real decode failure remains repairable'
$pending.healthIssues = @()
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending))[0].Pending $false 'unknown unhealthy status is not silently accepted as waiting'
$pending.healthIssues = @('hero-decode-timeout'); $pending.ready = $false
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending))[0].Pending $false 'renderer readiness is still required'
$pending.ready = $true; $pending.paused = $true
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending)).Count 0 'native pause intention still wins over diagnostics'
$pending.paused = $false; $pending.healthy = $true; $pending.healthIssues = @()
Assert-Equal @(Get-ThemeRepairPlan $memory @($pending)).Count 0 'later verified health clears the pending plan'
$s = New-AutoLoadPolicy
foreach ($i in 1..3) { Assert-Equal (Request-AutoLoadRepair -State $s -Now $script:epoch -Kind base) $true 'base budget' }
Assert-Equal (Request-AutoLoadRepair -State $s -Now $script:epoch -Kind base) $false 'base paint storm is limited'
Assert-Equal (Request-AutoLoadRepair -State $s -Now $script:epoch -Kind inject) $true 'base paints never exhaust the full repair budget'
[pscustomobject]@{ passed = $script:passed } | ConvertTo-Json -Compress
