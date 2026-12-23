param([ValidateSet('FlyClash', 'Diodos', 'Disable', 'Status')][string]$Mode = 'Status')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$path = Get-DesktopProxyPreferencePath
if ($Mode -eq 'Disable') {
    [IO.File]::Delete($path)
} elseif ($Mode -ne 'Status') {
    $provider = if ($Mode -eq 'FlyClash') { 'FlyClash' } else { 'Diodos' }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $provider)
        if ([IO.File]::Exists($path)) {
            [IO.File]::Replace($temp, $path, [System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($temp, $path) }
    } finally { [IO.File]::Delete($temp) }
}
$selected = Get-DesktopProxyProvider
if ($selected) {
    Write-Output "Desktop proxy compatibility: $selected (checked on the next managed MSIX launch)."
} else {
    Write-Output 'Desktop proxy compatibility: disabled.'
}
