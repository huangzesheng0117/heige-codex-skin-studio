$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\startup-evidence.ps1')
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Message) {
    if ($Actual -ne $Expected) { throw "$Message expected=$Expected actual=$Actual" }
    $script:passed++
}
$testRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('heige-evidence-test-' + [Guid]::NewGuid().ToString('N'))))
$script:caseNumber = 0
$script:originalRead = ${function:Read-AppStartupEvidenceEvents}
function Get-AppStartupEvidenceNow { $script:fixture.Now }
function Get-AppStartupEvidenceLocalData { $script:fixture.LocalData }
function Get-AppStartupEvidencePackage { $script:fixture.Package }
function Get-AppStartupEvidenceProcess { param([int]$ProcessId) $script:fixture.Process }
function Read-AppStartupEvidenceEvents {
    param([string]$Path, [int]$MaximumBytes)
    $script:fixture.Reads++
    & $script:originalRead @PSBoundParameters
}
function New-Fixture {
    param([DateTime]$Start = [DateTime]::Parse('2026-11-08T23:16:12.4874333Z').ToUniversalTime())
    $script:caseNumber++
    $caseRoot = Join-Path $testRoot "case-$script:caseNumber"
    $packageRoot = Join-Path $caseRoot 'official-package'
    $localData = Join-Path $caseRoot 'Local'
    [void][IO.Directory]::CreateDirectory((Join-Path $packageRoot 'app'))
    $exe = Join-Path $packageRoot 'app\ChatGPT.exe'
    [IO.File]::WriteAllText($exe, 'fixture; never executed')
    $script:fixture = @{
        Started = $Start; Now = $Start.AddSeconds(40); LocalData = $localData; Reads = 0
        Package = [pscustomobject]@{ Name = 'OpenAI.Codex'; PublisherId = '2p2nqsd0c76g0'; PackageFamilyName = 'OpenAI.Codex_2p2nqsd0c76g0'; InstallLocation = $packageRoot }
        Process = [pscustomobject]@{ ProcessId = 4321; ExecutablePath = $exe; StartTimeFileTime = $Start.ToFileTimeUtc(); SessionId = 1; CallerSessionId = 1 }
    }
    $script:appStartupEvidenceCache = @{}
}
function Event-Line {
    param([string]$Kind, [double]$Seconds, [int]$WindowId = 2, [string]$Appearance = 'primary')
    $timestamp = $script:fixture.Started.AddSeconds($Seconds).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
    if ($Kind -eq 'ready') { return "$timestamp info [window-manager] window ready-to-show appearance=$Appearance hostId=local startupElapsedMs=200 webContentsId=$WindowId windowId=$WindowId" }
    return "$timestamp info [electron-message-handler] [startup][renderer] app routes mounted after 4400ms rendererWebContentsId=$WindowId rendererWindowAppearance=$Appearance rendererWindowFocused=false rendererWindowId=$WindowId rendererWindowVisible=false"
}
function Add-Log {
    param([string[]]$Lines, [DateTime]$Day = $script:fixture.Started, [int]$LogProcessId = 4321, [string]$Thread = 't0', [switch]$NoFinalNewline)
    $root = Join-Path $script:fixture.LocalData 'Packages\OpenAI.Codex_2p2nqsd0c76g0\LocalCache\Local\Codex\Logs'
    $directory = Join-Path $root $Day.ToString('yyyy/MM/dd', [Globalization.CultureInfo]::InvariantCulture)
    [void][IO.Directory]::CreateDirectory($directory)
    $name = "codex-desktop-11111111-1111-1111-1111-111111111111-$LogProcessId-$Thread-i1-231613-0.log"
    $path = Join-Path $directory $name
    $text = $Lines -join "`n"
    if (-not $NoFinalNewline) { $text += "`n" }
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
    return $path
}
function Evidence {
    Get-AppStartupEvidence -ProcessId 4321 -ExecutablePath $script:fixture.Process.ExecutablePath -StartTimeFileTime $script:fixture.Started.ToFileTimeUtc()
}
try {
    New-Fixture
    $first = Evidence
    Assert-Equal $first.Ready $false 'no log is not evidence'
    Assert-Equal $first.Reason 'primary-startup-evidence-pending' 'pending reason is fixed'
    [void](Add-Log @((Event-Line ready 8), (Event-Line routes 14)))
    Assert-Equal (Evidence).Ready $false 'negative result is throttled'
    $script:fixture.Now = $script:fixture.Now.AddSeconds(5)
    $ready = Evidence
    Assert-Equal $ready.Ready $true 'hidden primary ready plus routes establishes readiness'
    Assert-Equal $ready.EvidenceKind 'primary-ready-and-routes-mounted' 'evidence kind is explicit'
    Assert-Equal $ready.ReadyAtUtc.ToString("HH:mm:ss.fff") '23:16:26.487' 'routes timestamp is the readiness time'
    $reads = $script:fixture.Reads
    Assert-Equal (Evidence).Ready $true 'positive evidence is reusable within the fresh window'
    Assert-Equal $script:fixture.Reads $reads 'cached success does not scan again'
    $script:fixture.Now = $script:fixture.Started.AddSeconds(181)
    Assert-Equal (Evidence).Ready $false 'cached evidence cannot authorize an old session'
    Assert-Equal (Evidence).Reason 'outside-startup-window' 'expired session has a fixed rejection reason'

    foreach ($lines in @(
        ,@((Event-Line ready 8)),
        ,@((Event-Line ready 8 1), (Event-Line routes 14 2)),
        ,@((Event-Line ready 8 2 'detached'), (Event-Line routes 14)),
        ,@((Event-Line ready 8), (Event-Line routes 14 2 'avatarOverlay')),
        ,@((Event-Line routes 8), (Event-Line ready 14)),
        ,@((Event-Line ready -2), (Event-Line routes 14)),
        ,@((Event-Line ready 8), (Event-Line routes 50))
    )) {
        New-Fixture
        [void](Add-Log $lines)
        Assert-Equal (Evidence).Ready $false 'incomplete, auxiliary, old, future or mismatched events do not authorize'
    }
    New-Fixture
    [void](Add-Log @((Event-Line ready 8), (Event-Line routes 14)) -LogProcessId 14321)
    [void](Add-Log @((Event-Line ready 8), (Event-Line routes 14)) -Thread 't1')
    Assert-Equal (Evidence).Ready $false 'PID substring and worker logs are excluded'
    Assert-Equal $script:fixture.Reads 0 'unrelated logs are never read'

    New-Fixture ([DateTime]::Parse('2026-11-08T23:59:50Z').ToUniversalTime())
    [void](Add-Log @((Event-Line ready 8)))
    [void](Add-Log @((Event-Line routes 14)) -Day $script:fixture.Now)
    Assert-Equal (Evidence).Ready $true 'start and current UTC directories support midnight crossing'

    New-Fixture
    [void](Add-Log @((Event-Line ready 8), (Event-Line routes 14)) -NoFinalNewline)
    Assert-Equal (Evidence).Ready $false 'a partial last line is not accepted'
    New-Fixture
    [void](Add-Log @((Event-Line ready 8), ((Event-Line routes 14) + ('x' * 5000))))
    Assert-Equal (Evidence).Ready $false 'large configuration-like lines are ignored'
    New-Fixture
    [void](Add-Log @(('x' * 1MB), (Event-Line ready 8), (Event-Line routes 14)))
    Assert-Equal (Evidence).Ready $false 'events beyond the bounded prefix are not read'

    foreach ($mutation in @('publisher', 'family', 'path', 'identity', 'session')) {
        New-Fixture
        [void](Add-Log @((Event-Line ready 8), (Event-Line routes 14)))
        switch ($mutation) {
            'publisher' { $script:fixture.Package.PublisherId = 'untrusted' }
            'family' { $script:fixture.Package.PackageFamilyName = '..\untrusted' }
            'path' { $script:fixture.Package.InstallLocation = Join-Path $testRoot 'different-package' }
            'identity' { $script:fixture.Process.StartTimeFileTime++ }
            'session' { $script:fixture.Process.SessionId = 2 }
        }
        $rejected = Evidence
        Assert-Equal $rejected.Ready $false "unconfirmed $mutation is rejected"
        Assert-Equal $script:fixture.Reads 0 'unconfirmed context opens no logs'
        Assert-Equal $rejected.Reason 'official-process-unconfirmed' 'context errors do not expose paths or contents'
    }
    New-Fixture
    $script:fixture.Now = $script:fixture.Started.AddSeconds(-1)
    Assert-Equal (Evidence).Ready $false 'future start is rejected'
    Assert-Equal $script:fixture.Reads 0 'future start opens no logs'
    $serialized = $ready | ConvertTo-Json -Compress
    Assert-Equal ($serialized -match 'data:|rendererWindow|ChatGPT.exe|fixture') $false 'only fixed result fields leave the parser'
    [pscustomobject]@{ passed = $script:passed } | ConvertTo-Json -Compress
} finally {
    if (Test-Path -LiteralPath $testRoot) {
        $resolved = (Resolve-Path -LiteralPath $testRoot).Path
        if ($resolved -ne $testRoot -or -not $resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase)) { throw 'Refusing cleanup outside the isolated temporary workspace' }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
