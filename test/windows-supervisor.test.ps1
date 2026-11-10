$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$supervisorPath = Join-Path $PSScriptRoot '..\scripts\windows\supervise-auto-load.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($supervisorPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw ($errors.Message -join '; ') }
# Run the production orchestration with only mocked launcher/watcher calls.
# Never execute supervisor setup, a real launcher, or app/process operations.
$definition = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Invoke-SupervisorLoop'
}, $true)
if (-not $definition) { throw 'Supervisor loop function not found' }
. ([scriptblock]::Create($definition.Extent.Text))
$Theme = 'chosen'
$Port = 9341
$RestartDelaySeconds = 5
$disabledPath = 'mock-disabled'
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Reset-Mocks {
    $script:boots = 0
    $script:watches = 0
    $script:sleeps = 0
    $script:disabled = $false
    $script:watchFails = $false
    $script:events = [System.Collections.Generic.List[string]]::new()
    $script:messages = [System.Collections.Generic.List[string]]::new()
}
function Test-Path { param($LiteralPath) return $script:disabled }
function Write-SupervisorLog([string]$Message) { $script:messages.Add($Message) }
function Start-Sleep { param($Seconds) $script:sleeps++ }
function Invoke-SupervisorBootstrap {
    $script:boots++
    $script:events.Add('bootstrap')
    throw 'App launch is forbidden in the supervisor fixture'
}
function Invoke-SupervisorWatcher {
    $script:watches++
    $script:events.Add("watch$($script:watches)")
    if ($script:watches -ge 2) { $script:disabled = $true }
    if ($script:watchFails -and $script:watches -eq 1) { throw 'fixture watcher failed' }
    return 7
}

Reset-Mocks
Invoke-SupervisorLoop -LaunchOnStart
Assert-Equal $script:boots 0 'legacy startup flag never launches an app'
Assert-Equal $script:watches 2 'watcher failure is supervised'
Assert-Equal $script:sleeps 1 'watcher replacement retains restart delay'
Assert-Equal ($script:events -join ',') 'watch1,watch2' 'only health observers are started'
Assert-Equal @($script:messages | Where-Object { $_ -like 'BOOT observer only*' }).Count 1 'official-entry observation is logged once'

Reset-Mocks
Invoke-SupervisorLoop
Assert-Equal $script:boots 0 'maintenance reload never launches app'
Assert-Equal $script:watches 2 'maintenance still supervises watcher'
Assert-Equal @($script:messages | Where-Object { $_ -like 'BOOT observer only*' }).Count 1 'maintenance observation is logged'

Reset-Mocks
$script:watchFails = $true
Invoke-SupervisorLoop -LaunchOnStart
Assert-Equal $script:boots 0 'watcher invocation exception never reboots app'
Assert-Equal $script:watches 2 'watcher exception recovers through supervised loop'
Assert-Equal @($script:messages | Where-Object { $_ -like '*watcher invocation failed*fixture watcher failed*' }).Count 1 'watcher invocation error remains observable'

Reset-Mocks
$script:disabled = $true
Invoke-SupervisorLoop -LaunchOnStart
Assert-Equal $script:boots 0 'already disabled supervisor does not bootstrap'
Assert-Equal $script:watches 0 'already disabled supervisor does not run watcher'
[pscustomobject]@{passed=$script:passed}|ConvertTo-Json -Compress
