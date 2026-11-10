$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\windows\lib\startup-registration.ps1')
$script:passed = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected=$Expected actual=$Actual" }
    $script:passed++
}
function Error-Of([scriptblock]$Action) {
    try { & $Action | Out-Null; return '' } catch { return $_.Exception.Message }
}
$script:package = [pscustomobject]@{ Name='OpenAI.Codex'; PackageFamilyName='OpenAI.Codex_testpublisher'; PackageFullName='OpenAI.Codex_dynamic_version' }
function Get-CodexPackage { $script:package }
function Get-AppxPackageManifest {
    param($Package)
    [xml]'<Package><Applications><Application><Extension Category="windows.startupTask"><StartupTask TaskId="App" /></Extension></Application></Applications></Package>'
}
$descriptor = Get-CodexStartupDescriptor
Assert-Equal $descriptor.RegistryPath 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\OpenAI.Codex_testpublisher\App' 'manifest/family derive exact current-user key'
$badRecord = $descriptor | Select-Object *
$badRecord.RegistryPath = 'HKLM:\Software\Other'
Assert-Equal ((Error-Of { Assert-CodexStartupRecord $badRecord }) -like '*Invalid*path*') $true 'foreign registry path rejected'
$script:package.PackageFamilyName = 'OpenAI.Codex_test\..\Other'
Assert-Equal ((Error-Of { Get-CodexStartupDescriptor }) -like '*Unexpected*identity*') $true 'family traversal rejected'
$script:package.PackageFamilyName = 'OpenAI.Codex_testpublisher'

# All native-registry and scheduling operations are isolated in memory. Only
# backup JSON and dummy launcher paths are written in a new temp directory.
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('heige-startup-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
$script:nativeState = 1
$script:nativeKind = 'DWord'
$script:writes = [Collections.Generic.List[int]]::new()
$script:failWrite = $false
function Read-CodexStartupState {
    param($Descriptor, [switch]$AllowUnexpected)
    Assert-CodexStartupRecord $Descriptor
    if ($null -eq $script:nativeState) { return $null }
    [pscustomobject]@{Value=$script:nativeState;Kind=$script:nativeKind}
}
function Write-CodexStartupState {
    param($Descriptor, [int]$Value)
    Assert-CodexStartupRecord $Descriptor
    $script:writes.Add($Value)
    $script:nativeState = $Value
    if ($script:failWrite) { $script:failWrite=$false; throw 'simulated partial registry write' }
}
try {
    $stateRoot = Join-Path $testRoot 'state'
    $backup = [pscustomobject]@{
        SchemaVersion=1; PackageFamilyName=$descriptor.PackageFamilyName
        TaskId='App'; RegistryPath=$descriptor.RegistryPath; ValueName='State'
        OriginalValue=2; OriginalKind='DWord'; AppliedValue=1; AppliedKind='DWord'
        Status='applied'; UpdatedUtc='2026-11-07T00:00:00Z'
    }
    Save-NativeStartupRecord (Get-NativeStartupBackupPath $stateRoot) $backup
    $result = Restore-CodexNativeStartup $stateRoot
    Assert-Equal $result.Status 'restored' 'migration restores former owned override'
    Assert-Equal $script:nativeState 2 'original value restored'
    [void](Restore-CodexNativeStartup $stateRoot)
    Assert-Equal $script:writes.Count 1 'repeat migration does not rewrite native state'

    Save-NativeStartupRecord (Get-NativeStartupBackupPath $stateRoot) $backup
    $script:nativeState = 0
    $result = Restore-CodexNativeStartup $stateRoot -WarningAction SilentlyContinue
    Assert-Equal $result.Status 'external-change' 'external value preserved'
    Assert-Equal $script:nativeState 0 'external disable remains unchanged'
    $script:nativeState = 1; $script:nativeKind='String'
    $result = Restore-CodexNativeStartup $stateRoot -WarningAction SilentlyContinue
    Assert-Equal $result.Status 'external-change' 'external type preserved'
    $script:nativeKind='DWord'; $script:nativeState=2
    $result = Restore-CodexNativeStartup $stateRoot -WarningAction SilentlyContinue
    Assert-Equal $result.Status 'external-change' 'externally re-enabled native startup not overwritten'

    $failureRoot = Join-Path $testRoot 'failed'
    Save-NativeStartupRecord (Get-NativeStartupBackupPath $failureRoot) $backup
    $script:nativeState=1
    $script:failWrite = $true
    Assert-Equal ((Error-Of { Restore-CodexNativeStartup $failureRoot }) -like '*simulated*') $true 'restore write error surfaces'
    Assert-Equal (Get-Content -LiteralPath (Get-NativeStartupBackupPath $failureRoot) -Raw | ConvertFrom-Json).Status 'applied' 'failed restore retains migration journal'
    $script:nativeState=3
    [void](Restore-CodexNativeStartup $stateRoot -WarningAction SilentlyContinue)
    Assert-Equal $script:nativeState 3 'administrator policy remains untouched'
    $result = Restore-CodexNativeStartup (Join-Path $testRoot 'no-record')
    Assert-Equal $result.Status 'no-backup' 'native untouched without prior backup'

    $studio = Join-Path $testRoot 'studio'
    $scripts = Join-Path $studio 'scripts\windows'
    New-Item -ItemType Directory -Path $scripts -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $scripts 'supervise-auto-load.ps1') -Value '# test only'
    $script:shortcuts = [Collections.Generic.List[object]]::new()
    $script:registered = 0; $script:registerFails=$false; $script:futureDisabled=0
    function Get-ThemeSpecialFolder { param($Name) Join-Path $testRoot $Name }
    foreach ($folder in @('Startup','Desktop')) { New-Item -ItemType Directory -Path (Join-Path $testRoot $folder) -Force | Out-Null }
    function Get-CodexApp { 'C:\LatestPackage\app\ChatGPT.exe' }
    $script:oldShortcut = [pscustomobject]@{
        TargetPath=(Get-Process -Id $PID).Path
        Arguments='-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $scripts 'launch-themed-codex.ps1') + '" -Theme "chosen" -Port 9341'
        Description='Start ChatGPT with its current bundled engine and the configured theme'
    }
    function Get-ThemeShortcut { $script:oldShortcut }
    $oldShortcutPath = Join-Path $testRoot 'Desktop\Codex (Theme).lnk'
    Set-Content -LiteralPath $oldShortcutPath -Value '# old owned shortcut fixture'
    function New-ThemeShortcut { param($Path,$Target,$Arguments,$WorkingDirectory,$Icon,$Description) $script:shortcuts.Add([pscustomobject]@{Path=$Path;Target=$Target;Arguments=$Arguments;Icon=$Icon}) }
    function New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory) $script:logonArguments=$Argument; [pscustomobject]@{Argument=$Argument} }
    function New-ScheduledTaskTrigger { [pscustomobject]@{} }
    function New-ScheduledTaskPrincipal { [pscustomobject]@{} }
    function New-ScheduledTaskSettingsSet { [pscustomobject]@{} }
    function Register-ScheduledTask { $script:registered++; if ($script:registerFails) { throw 'scheduler denied' } }
    function Get-ScheduledTask { [pscustomobject]@{State='Running'} }
    function Disable-ScheduledTask { $script:futureDisabled++ }
    # Forbid process/registration teardown, including the legacy Run registry.
    function Stop-ScheduledTask { throw 'FORBIDDEN Stop-ScheduledTask' }
    function Unregister-ScheduledTask { throw 'FORBIDDEN Unregister-ScheduledTask' }
    function Start-ScheduledTask { throw 'FORBIDDEN Start-ScheduledTask' }
    function Start-Process { throw 'FORBIDDEN Start-Process' }
    function Invoke-CimMethod { throw 'FORBIDDEN process create' }
    function Remove-ItemProperty { param($LiteralPath,$Name) Assert-Equal $Name 'HeiGeCodexSkinAutoLoad' 'only owned Run value removed' }
    $script:nativeState=2
    $registration = Set-ThemeStartupRegistration -StudioRoot $studio -PowerShellPath (Get-Process -Id $PID).Path -Theme chosen -Port 9341 -StateRoot (Join-Path $testRoot 'registered')
    Assert-Equal $registration.Mode 'scheduled task' 'scheduled task registered without launch'
    Assert-Equal ($script:logonArguments -like '* -LaunchOnStart*') $false 'logon starts observation only'
    Assert-Equal $script:shortcuts.Count 0 'no desktop launcher created'
    Assert-Equal $registration.DesktopShortcutMigration.Status 'removed' 'owned old desktop shortcut removed'
    Assert-Equal (Test-Path -LiteralPath $oldShortcutPath) $false 'owned exact file removed'
    Assert-Equal $registration.NativeState.Status 'no-backup' 'no fresh native override'
    Assert-Equal $script:nativeState 2 'official startup stays enabled'
    $migrationRoot = Join-Path $testRoot 'registered-migration'
    Save-NativeStartupRecord (Get-NativeStartupBackupPath $migrationRoot) $backup
    $script:nativeState=1
    $migration = Set-ThemeStartupRegistration -StudioRoot $studio -PowerShellPath (Get-Process -Id $PID).Path -StateRoot $migrationRoot
    Assert-Equal $migration.NativeState.Status 'restored' 'registration migrates previous native override'
    Assert-Equal $script:nativeState 2 'registration migration restores official startup'
    Set-Content -LiteralPath $oldShortcutPath -Value '# unrelated user shortcut'
    $script:oldShortcut.TargetPath='C:\Other\other.exe'
    $preserved = Remove-LegacyThemeDesktopShortcut -StudioRoot $studio -PowerShellPath (Get-Process -Id $PID).Path -WarningAction SilentlyContinue
    Assert-Equal $preserved.Status 'preserved' 'unrelated shortcut target preserved'
    Assert-Equal (Test-Path -LiteralPath $oldShortcutPath) $true 'unrelated shortcut file remains'
    $script:oldShortcut.TargetPath=(Get-Process -Id $PID).Path
    $script:oldShortcut.Arguments='-File "C:\Other\launch-themed-codex.ps1"'
    $preserved = Remove-LegacyThemeDesktopShortcut -StudioRoot $studio -PowerShellPath (Get-Process -Id $PID).Path -WarningAction SilentlyContinue
    Assert-Equal $preserved.Status 'preserved' 'unrelated launcher path preserved'
    $script:registerFails=$true; $script:nativeState=2
    $fallback = Set-ThemeStartupRegistration -StudioRoot $studio -PowerShellPath (Get-Process -Id $PID).Path -StateRoot (Join-Path $testRoot 'fallback') -WarningAction SilentlyContinue
    Assert-Equal $fallback.Mode 'Startup folder with detached supervisor' 'startup fallback registered'
    Assert-Equal $script:futureDisabled 1 'existing task only future-disabled'
    Assert-Equal ($script:shortcuts[0].Arguments -like '* -LaunchOnStart*') $false 'fallback also only observes'
    Assert-Equal ([IO.Path]::GetFileName($script:shortcuts[0].Path)) 'HeiGeCodexSkinAutoLoad.lnk' 'only observer Startup shortcut created'
    Assert-Equal $script:shortcuts[0].Icon 'C:\LatestPackage\app\ChatGPT.exe' 'observer icon uses current package'
    Assert-Equal $script:nativeState 2 'fallback preserves official startup'
    Assert-Equal ((Error-Of { Set-ThemeStartupRegistration -StudioRoot ($studio + '"') -PowerShellPath (Get-Process -Id $PID).Path }) -like '*Invalid*path*') $true 'quoted registration path rejected'
} finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved).StartsWith('heige-startup-test-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
[pscustomobject]@{passed=$script:passed} | ConvertTo-Json -Compress
