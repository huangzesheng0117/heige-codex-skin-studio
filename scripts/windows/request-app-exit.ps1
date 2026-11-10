param(
    [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$ProcessId,
    [Parameter(Mandatory = $true)][string]$ExecutablePath,
    [Parameter(Mandatory = $true)][ValidateRange(1, 9223372036854775807)][long]$StartTimeFileTime,
    [ValidateRange(0.01, 15)][double]$ExitTimeoutSeconds = 10,
    [switch]$ProbeOnly,
    [switch]$AllowHiddenStartup,
    [string]$ExpectedWindowHandle = '',
    [ValidateSet('', 'visible', 'hidden-startup')][string]$ExpectedWindowMode = ''
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try {
    . (Join-Path $PSScriptRoot 'lib\graceful-exit.ps1')
    $result = Request-AppGracefulExit -ProcessId $ProcessId -ExecutablePath $ExecutablePath -StartTimeFileTime $StartTimeFileTime -ExitTimeoutSeconds $ExitTimeoutSeconds -ProbeOnly:$ProbeOnly -AllowHiddenStartup:$AllowHiddenStartup -ExpectedWindowHandle $ExpectedWindowHandle -ExpectedWindowMode $ExpectedWindowMode
    [Console]::WriteLine(($result | ConvertTo-Json -Depth 8 -Compress))
    exit 0
} catch {
    $diagnostics = $_.Exception.Data['AppExitDiagnostics']
    [Console]::Error.WriteLine(([pscustomobject]@{
        status = 'failed'; processId = $ProcessId; startTimeFileTime = "$StartTimeFileTime"
        shutdownAttempted = if ($diagnostics) { $diagnostics.shutdownAttempted } else { $null }
        nativeCode = if ($diagnostics) { $diagnostics.nativeCode } else { $null }
        windowMode = if ($diagnostics) { $diagnostics.windowMode } else { $null }
        windowHandle = if ($diagnostics) { $diagnostics.windowHandle } else { $null }
        message = $_.Exception.Message; diagnostics = $diagnostics
    } | ConvertTo-Json -Depth 8 -Compress))
    exit 1
}
