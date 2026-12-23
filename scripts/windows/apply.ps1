param(
    [ValidatePattern("^[a-z0-9][a-z0-9-]*$")][string]$Theme = "madoka-notebook",
    [ValidateRange(1024, 65535)][int]$Port = $(if ($env:HEIGE_CODEX_SKIN_PORT) { [int]$env:HEIGE_CODEX_SKIN_PORT } else { 9341 }),
    [switch]$AllowRestart,
    [ValidateRange(0.01, 60)][double]$VerificationTimeoutSeconds = 30
)
. (Join-Path $PSScriptRoot "lib\common.ps1")

$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$cli = Join-Path $root "src\cli.mjs"
# Node writes UTF-8. Decode it consistently even from legacy PowerShell hosts.
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding
$PSNativeCommandUseErrorActionPreference = $false

Start-CodexWithCdp -Port $Port -AllowRestart:$AllowRestart
$node = Get-NodeRuntime -AppPath (Get-CodexApp)
# Cold renderer discovery may extend twice to 90s. Leave room for loading
# assets, applying once and draining the child pipes after that deadline.
$applied = Invoke-ThemeCli -Node $node -Cli $cli -Arguments @('apply', '--theme', $Theme, '--port', "$Port") -TimeoutSeconds 110
if (-not [string]::IsNullOrWhiteSpace($applied.Output)) { Write-Output $applied.Output.TrimEnd() }
if (-not [string]::IsNullOrWhiteSpace($applied.Error)) { Write-Output $applied.Error.TrimEnd() }
if ($applied.ExitCode -ne 0) {
    if ($applied.Error -match 'probe=base-active\b') {
        throw 'probe=base-active Local wallpaper is installed. Waiting for the main surface before completing the theme.'
    }
    throw "Theme injection failed with exit code $($applied.ExitCode); theme success was not verified."
}

# Startup can replace the renderer after injection. Require two healthy
# observations of the same main targets, not only a successful CLI response.
$verification = [System.Diagnostics.Stopwatch]::StartNew()
$lastHealthyTargets = $null
$lastProblem = "No ready main renderer"
$lastValidStatus = $null
$lastProbeError = $null
while ($verification.Elapsed.TotalSeconds -lt $VerificationTimeoutSeconds) {
    try {
        $remaining = $VerificationTimeoutSeconds - $verification.Elapsed.TotalSeconds
        if ($remaining -lt 0.01) { break }
        $checked = Invoke-ThemeCli -Node $node -Cli $cli -Arguments @('status', '--port', "$Port") -TimeoutSeconds ([Math]::Min(16, $remaining))
        if ($checked.ExitCode -ne 0) { throw "Theme status failed with exit code $($checked.ExitCode): $($checked.Error.Trim())" }
        $status = @($checked.Output | ConvertFrom-Json)
        # Keep the last renderer evidence independently from CLI/transport
        # failures. A final probe with only a short deadline remaining must
        # not replace a useful image diagnosis with a helper timeout.
        $details = @($status | ForEach-Object {
            $decode = if ($_.heroDecode) {
                $_.heroDecode | Select-Object status, reason, elapsedMs, complete, naturalWidth, naturalHeight, visibilityState, reused, errorName
            } else { $null }
            [pscustomobject]@{
                targetId = $_.targetId; documentId = $_.documentId; themeId = $_.themeId
                ready = $_.ready; healthy = $_.healthy; paused = $_.paused
                healthIssues = @($_.healthIssues); heroDecode = $decode
                probeFailure = $_.probeFailure; probeElapsedMs = $_.probeElapsedMs
            }
        })
        $lastValidStatus = ConvertTo-Json -InputObject $details -Depth 5 -Compress
        $lastProbeError = $null
        $invalid = @($status | Where-Object { -not $_.ready -or -not $_.healthy -or $_.themeId -ne $Theme })
        if ($status.Count -gt 0 -and $invalid.Count -eq 0) {
            $targets = (@($status | ForEach-Object { "$($_.targetId):$($_.documentId):$($_.themeId)" } | Sort-Object) -join ",")
            if ($targets -eq $lastHealthyTargets) {
                if ($verification.Elapsed.TotalSeconds -ge $VerificationTimeoutSeconds) {
                    $lastProblem = "Second healthy observation arrived after the verification deadline"
                    break
                }
                Write-Output "皮肤已应用并通过主窗口健康校验：$Theme"
                return
            }
            $lastHealthyTargets = $targets
            $lastProblem = "Waiting for a second stable main-renderer observation"
        } else {
            $lastHealthyTargets = $null
            $issues = @($status | ForEach-Object { $_.healthIssues } | Where-Object { $_ })
            $failures = @($issues | Where-Object { $_ -notin @('main-not-ready', 'target-unavailable', 'hero-decode-timeout') })
            $wrongTheme = @($status | Where-Object { $_.ready -and $_.themeId -ne $Theme })
            if ($failures.Count -gt 0 -or $wrongTheme.Count -gt 0) {
                $lastProblem = "Main renderer health checks reported problems or a different theme; see last valid status"
            } elseif ($issues -contains 'hero-decode-timeout') {
                $lastProblem = "Waiting for image decoding confirmation (hero-decode-timeout); image failure has not been established"
            } else {
                $lastProblem = "Waiting for a ready main renderer and complete theme health confirmation"
            }
        }
    } catch {
        $lastHealthyTargets = $null
        $lastProbeError = $_.Exception.Message
    }
    $sleepMs = [int][Math]::Max(0, [Math]::Min(2000, [Math]::Floor(($VerificationTimeoutSeconds - $verification.Elapsed.TotalSeconds) * 1000)))
    if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
}
$evidence = if ($null -ne $lastValidStatus) { " Last valid status: $lastValidStatus." } else { ' No valid main-renderer status was received.' }
$probeFailure = if ($lastProbeError) { " Last status probe error (separate from renderer health): $lastProbeError." } else { '' }
throw "Theme verification did not succeed within $VerificationTimeoutSeconds seconds: $lastProblem.$evidence$probeFailure No success was reported; background health checks may continue without restarting the app."
