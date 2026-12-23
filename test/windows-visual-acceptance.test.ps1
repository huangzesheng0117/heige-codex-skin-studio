$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\auto-load-policy.ps1')
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\common.ps1')
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\visual-acceptance.ps1')
$script:messages = [Collections.Generic.List[string]]::new()
$script:calls = [Collections.Generic.List[string]]::new()
$script:reply = '{"state":"passed","reason":"colors-match","samples":6}'
$script:owner = $true
$script:node = 'mock'
$cli = 'cli'
$Port = 9341
function Write-AutoLoadLog([string]$Message) { $script:messages.Add($Message) }
function Test-VisualEndpointOwner { return $script:owner }
function Invoke-ThemeCli {
    param($Node,$Cli,$Arguments,$TimeoutSeconds)
    if ($Arguments[0] -cne 'verify-visual' -or $TimeoutSeconds -gt 15) { throw 'unexpected CLI' }
    $script:calls.Add(($Arguments -join ' '))
    return @{ ExitCode=0; Output=$script:reply }
}
function Check([bool]$Condition, [string]$Description) {
    if (-not $Condition) { throw $Description }
}
function Entry([string]$Target, [string]$Page = 'chat') {
    return [pscustomobject]@{targetId=$Target; pageKind=$Page; themeId='selected'; documentId=1795182892915.6;
        paused=$false; ready=$true; healthy=$true; healthIssues=@(); heroDecode=@{visibilityState='visible'}}
}
$path = Join-Path ([IO.Path]::GetTempPath()) ("heige-accept-" + [Guid]::NewGuid().ToString('N') + '.json')
$session = @{MetadataKnown=$true; Key='123:9876'; WindowHandle='901'; AppPath='C:\Apps\OpenAI.Codex_1.2.3.4_x64__publisher\app\ChatGPT.exe'}
$now = [DateTimeOffset]::UtcNow.AddDays(-1)
try {
    $gate = Open-VisualAcceptance $path 'rules-v1'
    Check (Set-VisualAcceptanceSession $gate $session) 'identified app did not schedule verification'
    Check ((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).version -eq '1.2.3.4') 'running version must be journaled even before ready'
    $paused = Entry 'paused'; $paused.paused = $true
    $hidden = Entry 'hidden'; $hidden.heroDecode.visibilityState = 'hidden'
    Invoke-VisualAcceptance $gate $session @($paused,$hidden) $now
    Check ($script:calls.Count -eq 0 -and $gate.Records.Count -eq 1) 'hidden or paused window sampled'
    Check ($gate.Records.Values.reason -contains 'window-hidden') 'hidden rendering must remain pending'
    $one = Entry 'one'
    $two = Entry 'two'
    Invoke-VisualAcceptance $gate $session @($hidden,$one,$two) $now
    Check ($script:calls.Count -eq 1 -and $script:calls[0] -eq 'verify-visual --target one --theme selected --document 1795182892915.6 --page chat --port 9341 --owner 123:9876:901') 'bind target, pid, creation time, window handle and one-probe budget'
    Invoke-VisualAcceptance $gate $session @($hidden,$one,$two) $now.AddSeconds(15)
    Check ($script:calls.Count -eq 2 -and $script:calls[1] -like '*--target two *') 'independent visible windows must be verified'
    $gate = Open-VisualAcceptance $path 'rules-v1'
    [void](Set-VisualAcceptanceSession $gate $session)
    Invoke-VisualAcceptance $gate $session @($hidden,$one,$two) $now.AddSeconds(30)
    Check ($script:calls.Count -eq 2 -and @($script:messages | Where-Object { $_ -like 'VISUAL passed*' }).Count -eq 2) 'watcher reload must preserve each passed scope'
    $one.pageKind = 'home'
    $script:reply = '{"state":"mismatch","reason":"color-drift","samples":7}'
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(40)
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(42)
    Check ($script:calls.Count -eq 3 -and $gate.Records.Values.reason -contains 'confirm-mismatch') 'first drift must wait for a second observation'
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(60)
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(100)
    Check ($script:calls.Count -eq 4 -and $gate.Records.Values.state -contains 'needs-adaptation') 'confirmed mismatch must pause until its first scheduled check'
    $one.pageKind = 'chat'; $one.healthy = $false; $one.healthIssues = @('background-layout-unknown')
    Invoke-VisualAcceptance $gate $session @($one) $now
    Check ($script:calls.Count -eq 4 -and $gate.Records.Values.reason -contains 'background-layout-unknown') 'unknown layout should invalidate prior pass without sampling'
    $script:reply = '{"state":"pending","reason":"no-safe-points","samples":0}'
    $one.healthy = $true; $one.healthIssues = @()
    Invoke-VisualAcceptance $gate $session @($one) $now
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(15)
    Check ($script:calls.Count -eq 5) 'unobservable samples should back off'
    $script:reply = '{"state":"passed","reason":"colors-match","samples":6}'
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(35)
    Check ($script:calls.Count -eq 6) 'eventual visible evidence must be checked again'
    $hidden.heroDecode.visibilityState = 'visible'; $script:owner = $false
    Invoke-VisualAcceptance $gate $session @($hidden) $now
    Check ($script:calls.Count -eq 6 -and $gate.Records.Values.reason -contains 'probe-unavailable') 'unrelated listener must never be sampled'
    $script:owner = $true; $script:reply = '{"state":"passed","reason":"bogus","samples":0}'
    Invoke-VisualAcceptance $gate $session @($hidden) $now.AddSeconds(31)
    Check ($gate.Records.Values.reason -notcontains 'bogus') 'zero-evidence pass must be rejected'
    $session.AppPath = $session.AppPath.Replace('1.2.3.4','2.0.0.1')
    $session.Key = '888:12345'
    [void](Set-VisualAcceptanceSession $gate $session)
    Check ($gate.Records.Count -eq 0 -and $gate.Version -eq '2.0.0.1') 'upgrade must invalidate all previous results'
    $script:reply = '{"state":"unsupported","reason":"no-baseline","samples":0}'
    Invoke-VisualAcceptance $gate $session @($one) $now
    Invoke-VisualAcceptance $gate $session @($one) $now.AddHours(1)
    Check ($script:calls.Count -eq 8 -and $gate.Records.Values.state -contains 'unsupported') 'unsupported is distinct from pass and pending'
    $session.AppPath = $session.AppPath.Replace('2.0.0.1','1.2.3.4')
    [void](Set-VisualAcceptanceSession $gate $session)
    Check ($gate.Records.Count -eq 0) 'rollback must not revive an older pass'
    Invoke-VisualAcceptance $gate $session @($one) $now
    $gate = Open-VisualAcceptance $path 'rules-v2'
    [void](Set-VisualAcceptanceSession $gate $session)
    Check ($gate.Records.Count -eq 0) 'updated theme or verification rules force a new check'
    $script:reply = '{"state":"mismatch","reason":"hero-style-changed","samples":0}'
    Invoke-VisualAcceptance $gate $session @($one) $now
    Check ($gate.Records.Values.reason -contains 'confirm-style-mismatch') 'certain style drift is eligible for zero-sample confirmation'
    Invoke-VisualAcceptance $gate $session @($one) $now.AddSeconds(16)
    Check ($gate.Records.Values.state -contains 'needs-adaptation' -and $gate.Records.Values.reason -contains 'hero-style-changed') 'only confirmed style drift settles without screenshots'
    $one.paused = $true; $one.themeId = $null
    Invoke-VisualAcceptance $gate $session @($one) $now
    Check ($gate.Records.Count -eq 0) 'returning to native appearance must invalidate old receipts for that document'
    $one.paused = $false; $one.themeId = 'selected'
    $script:reply = '{"state":"passed","reason":"colors-match","samples":4}'
    Invoke-VisualAcceptance $gate $session @($one) $now
    Check ($gate.Records.Values.state -contains 'passed') 'resuming a theme should run a fresh check'
    $beforeLoss = $script:calls.Count
    $one.ready = $false; $one.healthy = $false; $one.themeId = $null
    $new = Entry 'unready'; $new.ready = $false; $new.healthy = $false
    Invoke-VisualAcceptance $gate $session @($one,$new) $now
    Check ($script:calls.Count -eq $beforeLoss -and $gate.Records.Count -eq 2) 'missing main surface waits without probing'
    Check (@($gate.Records.Values | Where-Object { $_.state -ne 'pending' -or $_.reason -ne 'structure-not-ready' }).Count -eq 0) 'previously passed and newly observed documents should both be pending'
    $one.themeId = 'selected'; $one.ready = $true; $one.healthy = $true
    Invoke-VisualAcceptance $gate $session @($one,$new) $now.AddSeconds(15)
    Check ($script:calls.Count -eq ($beforeLoss + 1) -and $gate.Records.Values.state -contains 'passed') 'restored main surface must be checked before passing anew'
    Check (-not (Set-VisualAcceptanceSession $gate @{MetadataKnown=$false;Key='a';AppPath=$session.AppPath})) 'unidentified process cannot bind a package'
    [IO.File]::WriteAllText($path, '{incomplete')
    $gate = Open-VisualAcceptance $path 'rules-v2'
    Check ($gate.Records.Count -eq 0 -and $gate.Writable) 'damaged receipt should recover without a false pass'
    [void](Set-VisualAcceptanceSession $gate $session)
    Check ((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).schema -eq 1) 'journal can recover atomically'

    # Replay a long loss with no document ID, including an intervening watcher
    # replacement and an unaffected main window. All calls use the CLI stub.
    $a = Entry 'a'; $b = Entry 'b'
    $lost = [pscustomobject]@{targetId='a'; documentId=$null; ready=$false; healthIssues=@('target-unavailable')}
    Invoke-VisualAcceptance $gate $session @($a) $now
    Invoke-VisualAcceptance $gate $session @($a,$b) $now.AddSeconds(15)
    $before = $script:calls.Count
    Invoke-VisualAcceptance $gate $session @($lost,$b) $now.AddSeconds(20)
    Invoke-VisualAcceptance $gate $session @($a,$b) $now.AddSeconds(79)
    Check ($script:calls.Count -eq $before) 'short outage keeps earlier receipts'
    foreach ($i in 0..35) {
        Invoke-VisualAcceptance $gate $session @($lost,$b) $now.AddSeconds(100 + $i*120)
        if ($i -eq 9) { $gate = Open-VisualAcceptance $path 'rules-v2' }
    }
    $a.heroDecode.visibilityState = 'hidden'
    Invoke-VisualAcceptance $gate $session @($a,$b) $now.AddSeconds(4441)
    Check ($script:calls.Count -eq $before -and $gate.Records.Values.reason -contains 'window-hidden') 'reconnected hidden surface remains pending'
    $a.heroDecode.visibilityState = 'visible'
    Invoke-VisualAcceptance $gate $session @($a,$b) $now.AddSeconds(4456)
    Invoke-VisualAcceptance $gate $session @($a,$b) $now.AddSeconds(4471)
    Check ($script:calls.Count -eq ($before+1) -and $script:calls[-1] -like '*--target a *') 'only the returning target is rechecked once'
    Check (@($script:messages | Where-Object {$_ -like '*contact-restored gapSeconds=4341*'}).Count -eq 1) 'outage duration recorded once from the first missed probe'
    Register-VisualContactLoss $gate
    $gate = Open-VisualAcceptance $path 'rules-v2'
    Check (@($gate.Records.Values | Where-Object { $_.lostAt -gt 0 }).Count -eq 2) 'a whole-helper failure marks both targets persistently'
    $returnTime = [DateTimeOffset]::UtcNow.AddSeconds(61)
    Invoke-VisualAcceptance $gate $session @($a,$b) $returnTime
    Check ($script:calls.Count -eq ($before+2)) 'one-probe budget after global loss'
    Invoke-VisualAcceptance $gate $session @($a,$b) $returnTime.AddSeconds(15)
    Check ($script:calls.Count -eq ($before+3)) 'second window is checked next tick'

    $gate = Open-VisualAcceptance $path 'retry-rules'
    [void](Set-VisualAcceptanceSession $gate $session)
    $script:reply = '{"state":"mismatch","reason":"theme-pixels-differ","samples":6,"error":43}'
    Invoke-VisualAcceptance $gate $session @($a) $now
    $tick = $now.AddSeconds(17)
    Invoke-VisualAcceptance $gate $session @($a) $tick
    Check ($script:messages[-1] -match 'medianRgbError=43 retryIn=60s') 'record numeric diagnostic and initial backoff'
    $script:reply = '{"state":"passed","reason":"theme-pixels-match","samples":6}'
    $a.pageKind = 'home'
    Invoke-VisualAcceptance $gate $session @($a) $tick.AddSeconds(30)
    $a.pageKind = 'chat'
    Check ($gate.Records.Values.state -contains 'needs-adaptation') 'home pass cannot clear chat alert'
    $script:reply = '{"state":"mismatch","reason":"theme-pixels-differ","samples":6}'
    foreach ($interval in @(60,300,900,1800,1800)) {
        $before = $script:calls.Count
        $tick = $tick.AddSeconds($interval)
        $gate = Open-VisualAcceptance $path 'retry-rules'
        Invoke-VisualAcceptance $gate $session @($a) $tick.AddSeconds(-1)
        Check ($script:calls.Count -eq $before) "no early retry ($interval)"
        Invoke-VisualAcceptance $gate $session @($a) $tick
        Check ($script:calls.Count -eq ($before+1) -and $gate.Records.Values.state -contains 'needs-adaptation') "scheduled retry ($interval)"
    }
    $a.heroDecode.visibilityState = 'hidden'
    $tick = $tick.AddSeconds(1800)
    Invoke-VisualAcceptance $gate $session @($a) $tick
    Check ($script:calls.Count -eq ($before+1)) 'hidden window cannot consume a scheduled retry'
    $a.heroDecode.visibilityState = 'visible'
    $script:reply = '{"state":"pending","reason":"modal-open","samples":0}'
    Invoke-VisualAcceptance $gate $session @($a) $tick.AddSeconds(15)
    Check ($gate.Records.Values.state -contains 'needs-adaptation') 'inconclusive observation does not resolve an alert'
    $script:reply = '{"state":"passed","reason":"theme-pixels-match","samples":6}'
    Invoke-VisualAcceptance $gate $session @($a) $tick.AddSeconds(75)
    Invoke-VisualAcceptance $gate $session @($a) $tick.AddHours(2)
    Check ($script:calls.Count -eq ($before+3) -and $gate.Records.Values.state -notcontains 'needs-adaptation') 'matching chat receipt clears the alert and stops retrying'

    $inactive = Entry 'unfocused'
    $inactive | Add-Member -NotePropertyName windowFocused -NotePropertyValue $false
    $before = $script:calls.Count
    Invoke-VisualAcceptance $gate $session @($inactive) $tick
    $inactive.windowFocused = $true
    $session.WindowHandle = '0'
    Invoke-VisualAcceptance $gate $session @($inactive) $tick.AddSeconds(15)
    Check ($script:calls.Count -eq $before -and $gate.Records.Values.reason -contains 'window-inactive') 'do not read another window or a missing handle'
    $session.WindowHandle = '918'
    $script:reply = '{"state":"pending","reason":"window-occluded","samples":0}'
    Invoke-VisualAcceptance $gate $session @($inactive) $tick.AddSeconds(30)
    Check ($script:calls.Count -eq ($before+1) -and $gate.Records.Values.reason -contains 'window-occluded') 'occlusion cannot count as a match or mismatch'
    $script:reply = '{"state":"passed","reason":"theme-pixels-match","samples":6}'
    Invoke-VisualAcceptance $gate $session @($inactive) $tick.AddSeconds(61)
    Check ($script:calls.Count -eq ($before+2) -and $script:calls[-1] -like "*--owner $($session.Key):918") 'reacquired window must pass a new check'

    # Hold the actual receipt without FILE_SHARE_DELETE through the initial
    # replace. Release it on the first backoff, without relying on wall time.
    $script:reader = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    $script:waits = 0
    function Start-Sleep([int]$Milliseconds) { $script:waits++; $script:reader.Dispose() }
    try {
        $gate.Dirty = $true
        Save-VisualAcceptance $gate
        Check ($script:waits -ge 1 -and $gate.Writable -and -not $gate.Dirty) 'temporary sharing violation should preserve working journal'
    } finally { $script:reader.Dispose() }
} finally { [IO.File]::Delete($path) }
'verified'
