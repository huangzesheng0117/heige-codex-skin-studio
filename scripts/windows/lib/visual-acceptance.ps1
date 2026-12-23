# This journal describes individual rendered surfaces in the running package.
# A successful check for one window, document, theme or page never clears another.
function Open-VisualAcceptance {
    param([string]$Path, [string]$Revision)
    $journal = @{ Path=$Path; Revision=$Revision; Version=''; Session=''; Records=@{}; Dirty=$false; Writable=$true }
    if (-not [IO.File]::Exists($Path)) { return $journal }
    try {
        if ([IO.FileInfo]::new($Path).Length -gt 65536) { throw 'oversize' }
        $saved = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -ErrorAction Stop
        if ($saved.schema -ne 1 -or $saved.revision -cne $Revision) { return $journal }
        $records = @($saved.records | Where-Object { $_ })
        if ($records.Count -gt 64) { throw 'too many records' }
        foreach ($r in $records) {
            if (-not $r.PSObject.Properties['lostAt']) { Add-Member -InputObject $r -NotePropertyName lostAt -NotePropertyValue 0L }
            if ($r.key -cnotmatch '^[A-Za-z0-9_.:-]{1,100}\|[0-9.]{1,30}\|[a-z0-9-]{1,100}\|(home|chat|unknown)$' -or
                $r.state -cnotin @('pending','passed','needs-adaptation','unsupported') -or
                $r.reason -cnotmatch '^[a-z0-9-]{1,80}$' -or $r.attempt -notin (0..4) -or
                [long]$r.due -lt 0 -or [long]$r.due -gt [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds() -or
                [long]$r.lostAt -lt 0 -or [long]$r.lostAt -gt [DateTimeOffset]::UtcNow.AddMinutes(1).ToUnixTimeSeconds() -or
                [long]$r.updated -lt 0 -or [int]$r.samples -notin (0..100)) { throw 'invalid record' }
            $journal.Records[$r.key] = $r
        }
        $journal.Version = $saved.version
        $journal.Session = $saved.session
    } catch {
        $journal.Records.Clear()
        Write-AutoLoadLog 'VISUAL previous compatibility record unreadable; scheduling a fresh read-only check.'
    }
    return $journal
}

function Save-VisualAcceptance {
    param([hashtable]$Journal)
    if (-not $Journal.Dirty -or -not $Journal.Writable) { return }
    $tmp = "$($Journal.Path).$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $payload = [ordered]@{ schema=1; revision=$Journal.Revision; version=$Journal.Version; session=$Journal.Session; records=@($Journal.Records.Values) }
        [IO.File]::WriteAllText($tmp, ($payload | ConvertTo-Json -Depth 4 -Compress), [Text.UTF8Encoding]::new($false))
        Publish-ThemeObservation -Temporary $tmp -Path $Journal.Path
        $Journal.Dirty = $false
    } catch {
        $Journal.Writable = $false
        Write-AutoLoadLog 'VISUAL compatibility record write failed; using memory for this watcher session.'
    } finally { try { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch {} }
}

function Set-VisualAcceptanceSession {
    param([hashtable]$Journal, $Session)
    if (-not $Session.MetadataKnown -or -not $Session.Key -or
        $Session.AppPath -notmatch '\\OpenAI\.Codex_(\d+\.\d+\.\d+\.\d+)_[^\\]+\\app\\ChatGPT\.exe$') { return $false }
    $version = $Matches[1]
    if ($Journal.Version -cne $version -or $Journal.Session -cne $Session.Key) {
        $Journal.Version = $version; $Journal.Session = $Session.Key
        $Journal.Records.Clear(); $Journal.Dirty = $true
        Write-AutoLoadLog "VISUAL awaiting version=$version session=$($Session.Key) revision=$($Journal.Revision)."
        Save-VisualAcceptance $Journal
    }
    return $true
}

function Test-VisualEndpointOwner {
    param($Session, [int]$Port)
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -LocalAddress 127.0.0.1 -ErrorAction Stop)
        if ($listeners.Count -ne 1 -or $listeners[0].OwningProcess -ne $Session.Id) { return $false }
        $process = Get-Process -Id $Session.Id -ErrorAction Stop
        return $process.Path -eq $Session.AppPath -and $process.StartTime.ToUniversalTime().ToFileTimeUtc() -eq $Session.StartTimeFileTime
    } catch { return $false }
}

function Get-VisualAcceptanceRevision {
    param([string]$Root)
    # The release version alone misses locally installed fixes. Hash the actual
    # rendering and verification rules once at watcher startup.
    $src = Join-Path $Root 'src'
    $inputs = @(Get-ChildItem -LiteralPath $src -Filter '*.mjs' -File | Sort-Object Name)
    $inputs += Get-Item -LiteralPath (Join-Path $PSScriptRoot 'visual-acceptance.ps1')
    $inputs += Get-Item -LiteralPath (Join-Path $PSScriptRoot 'read-margin-colors.ps1')
    $inputs += Get-ChildItem -LiteralPath (Join-Path $Root 'themes') -File -Recurse |
        Where-Object { $_.Name -in @('theme.json','hero.webp') } | Sort-Object FullName
    $parts = foreach ($file in $inputs) { (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($parts -join ':')))).Replace('-','').Substring(0,24) }
    finally { $sha.Dispose() }
}

# A failed status command has no document ID. Keep the first missed observation
# across retries and watcher restarts, independently for each existing target.
function Update-VisualContact {
    param([hashtable]$Journal, [array]$Status, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $time = $Now.ToUnixTimeSeconds()
    $reachable = @{}
    foreach ($entry in $Status) {
        if ($entry.targetId -and $entry.documentId) { $reachable[$entry.targetId] = $true }
    }
    foreach ($record in $Journal.Records.Values) {
        if ($record.state -eq 'unsupported') { continue }
        $target = $record.key.Split('|')[0]
        if (-not $reachable.ContainsKey($target)) {
            if (-not $record.lostAt) {
                $record.lostAt = $time
                $Journal.Dirty = $true
            }
            continue
        }
        if (-not $record.lostAt) { continue }
        $gap = $time - [long]$record.lostAt
        $record.lostAt = 0L
        $Journal.Dirty = $true
        if ($gap -lt 60) { continue }
        # Refresh all pages of the returning target, only when each is visible.
        # A confirmed mismatch remains open until actual evidence clears it.
        if ($record.state -ne 'needs-adaptation') {
            $record.state = 'pending'; $record.reason = 'contact-restored'; $record.samples = 0
        }
        $record.due = 0L; $record.attempt = 0; $record.updated = $time
        Write-AutoLoadLog "VISUAL recheck scope=$($record.key) reason=contact-restored gapSeconds=$gap."
    }
}

function Register-VisualContactLoss {
    param([hashtable]$Journal)
    if (-not $Journal -or -not $Journal.Records.Count) { return }
    Update-VisualContact -Journal $Journal -Status @()
    Save-VisualAcceptance $Journal
}

function Invoke-VisualAcceptance {
    param([hashtable]$Journal, $Session, [array]$Status, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $time = $Now.ToUnixTimeSeconds()
    $probed = $false
    Update-VisualContact -Journal $Journal -Status $Status -Now $Now
    foreach ($entry in $Status) {
        if ($entry.targetId -cnotmatch '^[A-Za-z0-9_.:-]{1,100}$' -or -not $entry.documentId) { continue }
        $doc = ([double]$entry.documentId).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
        $prefix = "$($entry.targetId)|$doc|"
        if ($entry.paused) {
            # Native mode has no theme ID. Discard receipts for this document
            # once so re-enabling the theme gets a fresh check.
            foreach ($key in @($Journal.Records.Keys)) {
                if ($key.StartsWith($prefix,[StringComparison]::Ordinal)) {
                    $Journal.Records.Remove($key); $Journal.Dirty = $true
                }
            }
            continue
        }
        if (-not $entry.ready) {
            # The main surface can disappear before the theme or page marker
            # comes back. A pass for any former page of that document is stale.
            foreach ($previous in $Journal.Records.Values) {
                if ($previous.key.StartsWith($prefix,[StringComparison]::Ordinal) -and $previous.reason -cne 'structure-not-ready') {
                    $previous.state = 'pending'; $previous.reason = 'structure-not-ready'; $previous.samples = 0
                    $previous.due = 0; $previous.attempt = 0; $previous.updated = $time
                    $Journal.Dirty = $true
                    Write-AutoLoadLog "VISUAL pending version=$($Journal.Version) scope=$($previous.key) reason=structure-not-ready samples=0."
                }
            }
        }
        if ($entry.themeId -cnotmatch '^[a-z0-9][a-z0-9-]{0,99}$') { continue }
        $page = if ($entry.pageKind -cin @('home','chat')) { $entry.pageKind } else { 'unknown' }
        $key = "$($entry.targetId)|$doc|$($entry.themeId)|$page"
        $record = $Journal.Records[$key]
        if (-not $record) {
            if ($Journal.Records.Count -ge 64) {
                $oldest = $Journal.Records.Values | Sort-Object updated | Select-Object -First 1
                $Journal.Records.Remove($oldest.key)
            }
            $record = [pscustomobject]@{key=$key; state='pending'; reason='awaiting'; attempt=0; due=0L; updated=$time; samples=0; lostAt=0L}
            $Journal.Records[$key] = $record; $Journal.Dirty = $true
        }
        $detail = ''
        $layout = Get-ThemeLayoutIssue $entry
        if ($layout) {
            $state = 'needs-adaptation'; $reason = $layout; $samples = 0
        } elseif (-not $entry.ready -or -not $entry.healthy) {
            $state = 'pending'; $reason = 'structure-not-ready'; $samples = 0
        } else {
            # Layout/structural findings invalidate previous visual evidence. If
            # they clear, verify pixels again even if the document ID is stable.
            if ($record.reason -in @('background-occluded','background-layout-unknown','structure-not-ready')) {
                $record.attempt = 0; $record.due = 0; $record.state = 'pending'; $record.reason = 'awaiting'; $Journal.Dirty = $true
            }
            if ($record.state -in @('passed','unsupported')) { continue }
            $confirmed = $record.state -eq 'needs-adaptation'
            if ($entry.heroDecode.visibilityState -ne 'visible') {
                if ($confirmed) { continue }
                $state = 'pending'; $reason = 'window-hidden'; $samples = 0
            } elseif ($entry.windowFocused -eq $false -or $Session.WindowHandle -notmatch '^[1-9][0-9]*$') {
                if ($confirmed) { continue }
                $state = 'pending'; $reason = 'window-inactive'; $samples = 0
            } else {
                if ($probed -or $time -lt [long]$record.due) { continue }
                $probed = $true
                try {
                    if (-not (Test-VisualEndpointOwner $Session $Port)) { throw 'identity uncertain' }
                    $owner = "$($Session.Key):$($Session.WindowHandle)"
                    $result = Invoke-ThemeCli -Node $script:node -Cli $cli -Arguments @('verify-visual','--target',$entry.targetId,'--theme',$entry.themeId,'--document',$doc,'--page',$page,'--port',"$Port",'--owner',$owner) -TimeoutSeconds 12
                    if ($result.ExitCode -ne 0 -or $result.Output.Length -gt 2048) { throw 'no visual receipt' }
                    $receipt = $result.Output | ConvertFrom-Json -ErrorAction Stop
                    if ($receipt.state -cnotin @('passed','mismatch','pending','unsupported') -or
                        $receipt.reason -cnotmatch '^[a-z0-9-]{1,80}$' -or
                        ($receipt.samples -isnot [int] -and $receipt.samples -isnot [long]) -or
                        [int]$receipt.samples -lt 0 -or [int]$receipt.samples -gt 100 -or
                        ($receipt.state -in @('passed','mismatch') -and [int]$receipt.samples -lt 4 -and
                            -not ($receipt.state -ceq 'mismatch' -and $receipt.reason -ceq 'hero-style-changed' -and [int]$receipt.samples -eq 0)) -or
                        -not (Test-VisualEndpointOwner $Session $Port)) { throw 'invalid or stale visual receipt' }
                    $state = $receipt.state; $reason = $receipt.reason; $samples = [int]$receipt.samples
                    if ($receipt.error -is [int] -or $receipt.error -is [long]) {
                        if ($receipt.error -ge 0 -and $receipt.error -le 255) { $detail = " medianRgbError=$($receipt.error)" }
                    }
                } catch {
                    $state = 'pending'; $reason = 'probe-unavailable'; $samples = 0
                }
                if ($state -eq 'mismatch') {
                    $confirm = if ($reason -ceq 'hero-style-changed') { 'confirm-style-mismatch' } else { 'confirm-mismatch' }
                    if ($confirmed -or $record.reason -ceq $confirm) { $state = 'needs-adaptation' }
                    else { $state = 'pending'; $reason = $confirm }
                }
                if ($confirmed -and $state -eq 'pending') {
                    # A modal, transient sampling failure or insufficient margin
                    # supplies no evidence of recovery. Keep the original alert.
                    $record.due = $time + 60
                    $Journal.Dirty = $true
                    continue
                }
                if ($state -eq 'needs-adaptation') {
                    $record.attempt = if ($confirmed) { [Math]::Min(4, (1 + [int]$record.attempt)) } else { 1 }
                    $delay = @(60,300,900,1800)[$record.attempt - 1]
                    $record.due = $time + $delay
                    $record.updated = $time
                    $detail += " retryIn=$($delay)s"
                    $Journal.Dirty = $true
                } elseif ($state -eq 'pending') {
                    $record.attempt = [Math]::Min(4, (1 + [int]$record.attempt))
                    $delay = if ($reason -in @('confirm-mismatch','confirm-style-mismatch')) { 15 } else { @(30,120,600,1800)[$record.attempt - 1] }
                    $record.due = $time + $delay
                    $Journal.Dirty = $true
                }
            }
        }
        if ($record.state -cne $state -or $record.reason -cne $reason -or ($state -eq 'needs-adaptation' -and -not $layout)) {
            Write-AutoLoadLog "VISUAL $state version=$($Journal.Version) theme=$($entry.themeId) page=$page target=$($entry.targetId) reason=$reason samples=$samples$detail."
            $record.state = $state; $record.reason = $reason; $record.samples = $samples; $record.updated = $time
            if ($state -in @('passed','unsupported') -or $layout -or $reason -in @('window-hidden','window-inactive','structure-not-ready')) { $record.attempt = 0; $record.due = 0 }
            $Journal.Dirty = $true
        }
    }
    Save-VisualAcceptance $Journal
}
