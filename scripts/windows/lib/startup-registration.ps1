# Registration only: no application/supervisor launch, stop, or restart here.
# Dot-source common.ps1 before this file.
function Get-ThemeSpecialFolder {
    param([string]$Name)
    [Environment]::GetFolderPath($Name)
}

function Get-CodexStartupDescriptor {
    $package = Get-CodexPackage
    if (-not $package) { return $null }
    if ($package.Name -cne 'OpenAI.Codex' -or $package.PackageFamilyName -cnotmatch '^OpenAI\.Codex_[a-zA-Z0-9]+$') {
        throw 'Unexpected Codex package identity; native startup was not changed.'
    }
    $manifest = Get-AppxPackageManifest -Package $package.PackageFullName -ErrorAction Stop
    $tasks = @($manifest.SelectNodes('//*[local-name()="Extension" and @Category="windows.startupTask"]/*[local-name()="StartupTask" and @TaskId="App"]'))
    if ($tasks.Count -ne 1) { throw 'Expected exactly one official Codex startupTask/App in the current package manifest.' }
    [pscustomobject]@{
        PackageFamilyName = [string]$package.PackageFamilyName
        TaskId = [string]$tasks[0].TaskId
        RegistryPath = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\' + $package.PackageFamilyName + '\App'
        ValueName = 'State'
    }
}

function Assert-CodexStartupRecord {
    param($Record)
    if ($Record.PackageFamilyName -cnotmatch '^OpenAI\.Codex_[a-zA-Z0-9]+$' -or $Record.TaskId -cne 'App' -or $Record.ValueName -cne 'State') {
        throw 'Invalid native-startup backup identity.'
    }
    $expected = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\' + $Record.PackageFamilyName + '\App'
    if ($Record.RegistryPath -cne $expected) { throw 'Invalid native-startup registry path; refusing to access another key.' }
}

function Read-CodexStartupState {
    param($Descriptor, [switch]$AllowUnexpected)
    Assert-CodexStartupRecord $Descriptor
    if (-not (Test-Path -LiteralPath $Descriptor.RegistryPath)) { return $null }
    $key = Get-Item -LiteralPath $Descriptor.RegistryPath -ErrorAction Stop
    if ('State' -notin $key.GetValueNames()) { return $null }
    $kind = [string]$key.GetValueKind('State')
    $value = $key.GetValue('State')
    if (-not $AllowUnexpected -and ($kind -ne 'DWord' -or $value -notin @(0, 1, 2, 3, 4))) {
        throw 'Unexpected native startup State value/type; no registry value was changed.'
    }
    [pscustomobject]@{ Value = $value; Kind = $kind }
}

function Write-CodexStartupState {
    param($Descriptor, [ValidateSet(2)][int]$Value)
    Assert-CodexStartupRecord $Descriptor
    Set-ItemProperty -LiteralPath $Descriptor.RegistryPath -Name State -Value $Value -Type DWord -ErrorAction Stop
}

function Get-NativeStartupBackupPath {
    param([Parameter(Mandatory = $true)][string]$StateRoot)
    if ($StateRoot.IndexOfAny([char[]]"`r`n`"") -ge 0 -or -not [IO.Path]::IsPathRooted($StateRoot)) {
        throw 'The startup state directory must be an absolute, unquoted path.'
    }
    Join-Path ([IO.Path]::GetFullPath($StateRoot)) 'native-startup-backup.json'
}

function Save-NativeStartupRecord {
    param([string]$Path, $Record)
    Assert-CodexStartupRecord $Record
    $directory = Split-Path $Path -Parent
    if ([IO.Path]::GetFileName($Path) -ne 'native-startup-backup.json') { throw 'Unexpected native-startup backup filename.' }
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $temporary = Join-Path $directory ('native-startup-backup.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $Record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $temporary -Encoding UTF8
        Move-Item -LiteralPath $temporary -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
}

function Restore-CodexNativeStartup {
    param([string]$StateRoot)
    $backupPath = Get-NativeStartupBackupPath $StateRoot
    if (-not (Test-Path -LiteralPath $backupPath)) { return [pscustomobject]@{ Status = 'no-backup'; BackupPath = $backupPath } }
    $record = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json
    Assert-CodexStartupRecord $record
    if ($record.SchemaVersion -ne 1 -or $record.OriginalValue -ne 2 -or $record.OriginalKind -ne 'DWord' -or $record.AppliedValue -ne 1 -or $record.AppliedKind -ne 'DWord') {
        throw 'Unexpected native-startup rollback values; no registry value was changed.'
    }
    if ($record.Status -notin @('prepared', 'applied')) { return [pscustomobject]@{ Status = $record.Status; BackupPath = $backupPath } }
    $current = Read-CodexStartupState $record -AllowUnexpected
    if (-not $current -or $current.Value -ne 1 -or $current.Kind -ne 'DWord') {
        Write-Warning 'Native startup was changed externally; its current State was preserved.'
        return [pscustomobject]@{ Status = 'external-change'; BackupPath = $backupPath }
    }
    Write-CodexStartupState $record 2
    $verified = Read-CodexStartupState $record
    if (-not $verified -or $verified.Value -ne 2) { throw 'Native startup restore verification failed; backup was retained.' }
    $record.Status = 'restored'
    $record.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    Save-NativeStartupRecord $backupPath $record
    [pscustomobject]@{ Status = 'restored'; BackupPath = $backupPath; State = 2; RegistryPath = $record.RegistryPath }
}

function Get-ThemeShortcut {
    param([string]$Path)
    $shell = New-Object -ComObject WScript.Shell
    $shell.CreateShortcut($Path)
}

function Remove-LegacyThemeDesktopShortcut {
    param([string]$StudioRoot, [string]$PowerShellPath)
    $path = Join-Path (Get-ThemeSpecialFolder 'Desktop') 'Codex (Theme).lnk'
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ Status = 'not-found'; Path = $path } }
    $shortcut = Get-ThemeShortcut $path
    $launcher = Join-Path $StudioRoot 'scripts\windows\launch-themed-codex.ps1'
    $expectedArguments = '^-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + [regex]::Escape($launcher) + '" -Theme "[a-z0-9][a-z0-9-]*" -Port [0-9]+$'
    if ($shortcut.TargetPath -ine $PowerShellPath -or $shortcut.Arguments -notmatch $expectedArguments -or
        $shortcut.Description -cne 'Start ChatGPT with its current bundled engine and the configured theme') {
        Write-Warning 'The existing desktop shortcut does not match the former theme launcher; it was preserved.'
        return [pscustomobject]@{ Status = 'preserved'; Path = $path }
    }
    Remove-Item -LiteralPath $path -Force
    [pscustomobject]@{ Status = 'removed'; Path = $path }
}

function New-ThemeShortcut {
    param([string]$Path, [string]$Target, [string]$Arguments, [string]$WorkingDirectory, [string]$Icon, [string]$Description)
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($Path)
    if ((Test-Path -LiteralPath $Path) -and ($shortcut.Arguments -notmatch '(?:supervise-auto-load|launch-themed-codex)\.ps1' -or [IO.Path]::GetFileName($shortcut.TargetPath) -notin @('powershell.exe', 'pwsh.exe'))) {
        throw "Existing shortcut is not owned by the theme loader and was preserved: $Path"
    }
    $shortcut.TargetPath = $Target
    $shortcut.Arguments = $Arguments
    $shortcut.WorkingDirectory = $WorkingDirectory
    $shortcut.WindowStyle = 7
    $shortcut.Description = $Description
    if ($Icon) { $shortcut.IconLocation = "$Icon,0" }
    $shortcut.Save()
}

function Set-ThemeStartupRegistration {
    param(
        [Parameter(Mandatory = $true)][string]$StudioRoot,
        [Parameter(Mandatory = $true)][string]$PowerShellPath,
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Theme = 'madoka-notebook',
        [ValidateRange(1024, 65535)][int]$Port = 9341,
        [string]$StateRoot = (Join-Path $env:APPDATA 'HeiGeCodexSkinStudio')
    )
    foreach ($path in @($StudioRoot, $PowerShellPath)) {
        if ($path.IndexOfAny([char[]]"`r`n`"") -ge 0 -or -not [IO.Path]::IsPathRooted($path) -or -not (Test-Path -LiteralPath $path)) { throw 'Invalid theme registration path.' }
    }
    $StudioRoot = [IO.Path]::GetFullPath($StudioRoot)
    if ([IO.Path]::GetFileName($PowerShellPath) -notin @('powershell.exe', 'pwsh.exe')) { throw 'Expected a PowerShell executable for theme startup.' }
    $supervisor = Join-Path $StudioRoot 'scripts\windows\supervise-auto-load.ps1'
    if (-not (Test-Path -LiteralPath $supervisor -PathType Leaf)) { throw "Missing theme watcher script: $supervisor" }
    $taskName = 'HeiGeCodexSkinAutoLoad'
    $startupShortcut = Join-Path (Get-ThemeSpecialFolder 'Startup') "$taskName.lnk"
    $arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$supervisor`" -Theme `"$Theme`" -Port $Port"
    # Migrate away from the previously proposed separate app entry point.
    # The official ChatGPT startup mechanism remains entirely user-controlled.
    $native = Restore-CodexNativeStartup -StateRoot $StateRoot
    $desktopMigration = Remove-LegacyThemeDesktopShortcut -StudioRoot $StudioRoot -PowerShellPath $PowerShellPath
    $app = Get-CodexApp
    $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $mode = 'scheduled task'
    try {
        $action = New-ScheduledTaskAction -Execute $PowerShellPath -Argument $arguments -WorkingDirectory $StudioRoot
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
        $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -RestartCount 10 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Observes official ChatGPT launches and maintains the theme; may gracefully reopen one fresh session to connect, with no separate app entry point.' -Force -ErrorAction Stop | Out-Null
        if (Test-Path -LiteralPath $startupShortcut) { Remove-Item -LiteralPath $startupShortcut -Force }
    } catch {
        # Disable only future triggers; never Stop an existing task/process.
        $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($existing) { $existing | Disable-ScheduledTask -ErrorAction Stop | Out-Null }
        Write-Warning "Scheduled Task registration unavailable; using this user's Startup folder. $($_.Exception.Message)"
        New-ThemeShortcut -Path $startupShortcut -Target $PowerShellPath -Arguments $arguments -WorkingDirectory $StudioRoot -Icon $app -Description 'HeiGe Codex Skin automatic loader'
        $mode = 'Startup folder with detached supervisor'
    }
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (Test-Path -LiteralPath $runKey) { Remove-ItemProperty -LiteralPath $runKey -Name $taskName -ErrorAction SilentlyContinue }
    [pscustomobject]@{
        Mode = $mode; TaskName = $taskName; Arguments = $arguments
        StartupShortcut = $startupShortcut; DesktopShortcutMigration = $desktopMigration
        NativeState = $native; BackupPath = $native.BackupPath
    }
}
