# Read-only, bounded evidence for an official MSIX application's fresh startup.
# This library is standalone: exit helpers need not import common.ps1.
function Get-AppStartupEvidenceNow { [DateTime]::UtcNow }
function Get-AppStartupEvidenceLocalData { [Environment]::GetFolderPath('LocalApplicationData') }
function Get-AppStartupEvidencePackage {
    Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop |
        Sort-Object Version -Descending | Select-Object -First 1
}
function Get-AppStartupEvidenceProcess {
    param([int]$ProcessId)
    $process = Get-Process -Id $ProcessId -ErrorAction Stop
    if ($process.HasExited) { return $null }
    [pscustomobject]@{
        ProcessId = $process.Id; ExecutablePath = $process.Path
        StartTimeFileTime = $process.StartTime.ToUniversalTime().ToFileTimeUtc()
        SessionId = $process.SessionId; CallerSessionId = (Get-Process -Id $PID).SessionId
    }
}
function New-AppStartupEvidenceResult {
    param([bool]$Ready, [string]$Reason, $ReadyAtUtc = $null, $EvidenceKind = $null)
    [pscustomobject]@{ Ready = $Ready; Reason = $Reason; ReadyAtUtc = $ReadyAtUtc; EvidenceKind = $EvidenceKind }
}

function Get-AppStartupEvidenceContext {
    param([int]$ProcessId, [string]$ExecutablePath, [long]$StartTimeFileTime)
    if (-not [IO.Path]::IsPathRooted($ExecutablePath)) { throw 'invalid-executable-path' }
    $package = Get-AppStartupEvidencePackage
    if (-not $package -or $package.Name -ne 'OpenAI.Codex' -or
        $package.PublisherId -ne '2p2nqsd0c76g0' -or
        $package.PackageFamilyName -cne "OpenAI.Codex_$($package.PublisherId)" -or
        -not [IO.Path]::IsPathRooted($package.InstallLocation)) { throw 'official-package-unconfirmed' }
    $expected = [IO.Path]::GetFullPath((Join-Path $package.InstallLocation 'app\ChatGPT.exe'))
    $actual = [IO.Path]::GetFullPath($ExecutablePath)
    if (-not [string]::Equals($expected, $actual, [StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $expected -PathType Leaf)) { throw 'official-executable-mismatch' }
    $process = Get-AppStartupEvidenceProcess -ProcessId $ProcessId
    if (-not $process -or $process.ProcessId -ne $ProcessId -or
        $process.StartTimeFileTime -ne $StartTimeFileTime -or
        $process.SessionId -ne $process.CallerSessionId -or
        -not [string]::Equals([IO.Path]::GetFullPath($process.ExecutablePath), $actual, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'process-identity-unconfirmed'
    }
    $localData = Get-AppStartupEvidenceLocalData
    if (-not [IO.Path]::IsPathRooted($localData)) { throw 'local-data-unconfirmed' }
    [pscustomobject]@{
        LogRoot = [IO.Path]::GetFullPath((Join-Path $localData "Packages\$($package.PackageFamilyName)\LocalCache\Local\Codex\Logs"))
        ExecutablePath = $actual
    }
}

function Get-AppStartupEvidenceFiles {
    param([string[]]$Directories, [int]$ProcessId)
    $pattern = '^codex-desktop-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-' +
        [regex]::Escape("$ProcessId") + '-t0-i\d+-\d{6}-\d+\.log$'
    $candidates = @()
    foreach ($directory in $Directories) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        # GetFiles uses a PID-specific filesystem filter before the exact name
        # validation; unrelated sessions and worker logs are never opened.
        foreach ($path in [IO.Directory]::GetFiles($directory, "codex-desktop-*-$ProcessId-t0-*.log", [IO.SearchOption]::TopDirectoryOnly)) {
            if ([IO.Path]::GetFileName($path) -notmatch $pattern) { continue }
            $item = Get-Item -LiteralPath $path -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            $candidates += $item
        }
    }
    @($candidates | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 8)
}

function Read-AppStartupEvidenceEvents {
    param([string]$Path, [int]$MaximumBytes)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        $length = [int][Math]::Min($MaximumBytes, $stream.Length)
        $buffer = New-Object byte[] $length
        $read = 0
        while ($read -lt $length) {
            $count = $stream.Read($buffer, $read, $length - $read)
            if ($count -eq 0) { break }
            $read += $count
        }
        $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $lastNewline = $text.LastIndexOf("`n")
        if ($lastNewline -lt 0) { return }
        $text = $text.Substring(0, $lastNewline + 1)
        $reader = [IO.StringReader]::new($text)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                # Runtime configuration and conversation payloads are neither
                # parsed nor returned. A partial final line is not evidence.
                if ($line.Length -gt 4096 -or $line.Length -lt 30) { continue }
                if ($line -match '^(?<time>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z) info \[window-manager\] window ready-to-show (?<fields>.+)$') {
                    $timestamp = $Matches.time; $fields = $Matches.fields; $kind = 'window-ready'
                    if ($fields -notmatch '(?:^|\s)appearance=primary(?:\s|$)') { continue }
                    if ($fields -notmatch '(?:^|\s)windowId=(\d+)(?:\s|$)') { continue }
                    $windowId = $Matches[1]
                } elseif ($line -match '^(?<time>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z) info \[electron-message-handler\] \[startup\]\[renderer\] app routes mounted after \d+ms (?<fields>.+)$') {
                    $timestamp = $Matches.time; $fields = $Matches.fields; $kind = 'routes-mounted'
                    if ($fields -notmatch '(?:^|\s)rendererWindowAppearance=primary(?:\s|$)') { continue }
                    if ($fields -notmatch '(?:^|\s)rendererWindowId=(\d+)(?:\s|$)') { continue }
                    $windowId = $Matches[1]
                } else { continue }
                $eventTime = [DateTime]::MinValue
                if (-not [DateTime]::TryParseExact($timestamp, "yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture,
                    ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$eventTime)) { continue }
                [pscustomobject]@{ TimeUtc = $eventTime; WindowId = $windowId; Kind = $kind }
            }
        } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-AppStartupEvidence {
    param(
        [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$ProcessId,
        [Parameter(Mandatory = $true)][string]$ExecutablePath,
        [Parameter(Mandatory = $true)][ValidateRange(1, 9223372036854775807)][long]$StartTimeFileTime
    )
    $now = (Get-AppStartupEvidenceNow).ToUniversalTime()
    try { $started = [DateTime]::FromFileTimeUtc($StartTimeFileTime) }
    catch { return New-AppStartupEvidenceResult $false 'invalid-start-time' }
    $age = ($now - $started).TotalSeconds
    if ($age -lt 0 -or $age -gt 180) { return New-AppStartupEvidenceResult $false 'outside-startup-window' }
    try { $context = Get-AppStartupEvidenceContext $ProcessId $ExecutablePath $StartTimeFileTime }
    catch { return New-AppStartupEvidenceResult $false 'official-process-unconfirmed' }
    if (-not (Get-Variable appStartupEvidenceCache -Scope Script -ErrorAction SilentlyContinue)) { $script:appStartupEvidenceCache = @{} }
    $key = "$ProcessId`:$StartTimeFileTime`:$($context.ExecutablePath)"
    foreach ($oldKey in @($script:appStartupEvidenceCache.Keys)) {
        if ($script:appStartupEvidenceCache[$oldKey].ExpiresUtc -lt $now) { $script:appStartupEvidenceCache.Remove($oldKey) }
    }
    $cached = $script:appStartupEvidenceCache[$key]
    if ($cached -and $now -ge $cached.CheckedUtc -and ($cached.Result.Ready -or $now -lt $cached.NextScanUtc)) {
        return New-AppStartupEvidenceResult $cached.Result.Ready $cached.Result.Reason $cached.Result.ReadyAtUtc $cached.Result.EvidenceKind
    }
    $result = New-AppStartupEvidenceResult $false 'primary-startup-evidence-pending'
    try {
        $directories = @(@($started, $now) | ForEach-Object { Join-Path $context.LogRoot $_.ToString('yyyy/MM/dd', [Globalization.CultureInfo]::InvariantCulture) } | Select-Object -Unique)
        $budget = 4MB
        $events = @()
        foreach ($file in @(Get-AppStartupEvidenceFiles $directories $ProcessId)) {
            if ($budget -le 0) { break }
            $maximum = [int][Math]::Min(1MB, $budget)
            $budget -= $maximum
            $events += @(Read-AppStartupEvidenceEvents $file.FullName $maximum | Where-Object {
                $_.TimeUtc -ge $started -and $_.TimeUtc -le $now -and $_.TimeUtc -le $started.AddSeconds(180)
            })
        }
        $readyWindows = @{}
        foreach ($event in @($events | Sort-Object TimeUtc)) {
            if ($event.Kind -eq 'window-ready') { $readyWindows[$event.WindowId] = $event.TimeUtc }
            elseif ($event.Kind -eq 'routes-mounted' -and $readyWindows.ContainsKey($event.WindowId) -and
                $event.TimeUtc -ge $readyWindows[$event.WindowId]) {
                $result = New-AppStartupEvidenceResult $true 'primary-startup-ready' $event.TimeUtc 'primary-ready-and-routes-mounted'
                break
            }
        }
    } catch { $result = New-AppStartupEvidenceResult $false 'startup-evidence-unavailable' }
    if ($script:appStartupEvidenceCache.Count -ge 16) {
        $oldest = $script:appStartupEvidenceCache.Keys | Sort-Object { $script:appStartupEvidenceCache[$_].CheckedUtc } | Select-Object -First 1
        $script:appStartupEvidenceCache.Remove($oldest)
    }
    $script:appStartupEvidenceCache[$key] = @{
        CheckedUtc = $now; NextScanUtc = $now.AddSeconds(5); ExpiresUtc = $started.AddSeconds(180); Result = $result
    }
    return $result
}
