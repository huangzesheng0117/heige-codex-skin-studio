# Restart Manager is used only for a uniquely identified process. No files or
# services are registered, and no forced shutdown/restart operation is exposed.
. (Join-Path $PSScriptRoot 'startup-evidence.ps1')

function Initialize-AppExitNative {
    if ('HeiGeCodexSkin.SafeRestartManager' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

namespace HeiGeCodexSkin {
    public sealed class ExitIdentity {
        public int ProcessId;
        public long StartTimeFileTime;
        public string ExecutablePath;
        public int SessionId;
        public string UserSid;
    }
    public sealed class AffectedApplication {
        public int ProcessId;
        public long StartTimeFileTime;
        public uint SessionId;
        public int ApplicationType;
        public uint AppStatus;
        public bool Restartable;
        public string ApplicationName;
        public string ServiceName;
    }
    public sealed class ExitWindow {
        public string Handle;
        public string ClassName;
        public bool Visible;
        public bool Enabled;
        public bool Hung;
        public bool Sized;
        public bool Ready;
    }
    public static class SafeRestartManager {
        [StructLayout(LayoutKind.Sequential)]
        private struct FileTime { public uint Low; public uint High; }
        [StructLayout(LayoutKind.Sequential)]
        private struct UniqueProcess { public int ProcessId; public FileTime Started; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ProcessInfo {
            public UniqueProcess Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string AppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string ServiceName;
            public int ApplicationType;
            public uint AppStatus;
            public uint SessionId;
            [MarshalAs(UnmanagedType.Bool)] public bool Restartable;
        }
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern uint RmStartSession(out uint handle, uint flags, StringBuilder key);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern uint RmRegisterResources(uint handle, uint files, string[] names,
            uint applications, UniqueProcess[] processes, uint services, string[] serviceNames);
        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        private static extern uint RmGetList(uint handle, out uint needed, ref uint count,
            [In, Out] ProcessInfo[] applications, ref uint rebootReasons);
        [DllImport("rstrtmgr.dll")]
        private static extern uint RmShutdown(uint handle, uint flags, IntPtr callback);
        [DllImport("rstrtmgr.dll")]
        private static extern uint RmEndSession(uint handle);
        [DllImport("advapi32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr handle);
        private delegate bool EnumWindowCallback(IntPtr window, IntPtr data);
        [StructLayout(LayoutKind.Sequential)]
        private struct Rect { public int Left, Top, Right, Bottom; }
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowCallback callback, IntPtr data);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsHungAppWindow(IntPtr window);
        [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr window, out Rect rectangle);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder name, int size);

        private static void Check(uint result, string operation) {
            if (result != 0) throw new Win32Exception((int)result, operation + " failed (" + result + "). No forced shutdown was requested.");
        }
        public static ExitIdentity Identity(int processId) {
            Process process;
            try { process = Process.GetProcessById(processId); }
            catch (ArgumentException) { return null; }
            using (process) {
                if (process.HasExited) return null;
                IntPtr token;
                if (!OpenProcessToken(process.Handle, 8, out token)) throw new Win32Exception(Marshal.GetLastWin32Error());
                try {
                    using (WindowsIdentity identity = new WindowsIdentity(token)) {
                        return new ExitIdentity {
                            ProcessId = processId,
                            StartTimeFileTime = process.StartTime.ToUniversalTime().ToFileTimeUtc(),
                            ExecutablePath = process.MainModule.FileName,
                            SessionId = process.SessionId,
                            UserSid = identity.User.Value
                        };
                    }
                } finally { CloseHandle(token); }
            }
        }
        public static ExitWindow[] Windows(int processId) {
            var windows = new System.Collections.Generic.List<ExitWindow>();
            EnumWindows(delegate(IntPtr window, IntPtr data) {
                uint owner;
                GetWindowThreadProcessId(window, out owner);
                if (owner != processId) return true;
                bool visible = IsWindowVisible(window), enabled = IsWindowEnabled(window), hung = IsHungAppWindow(window);
                Rect bounds;
                bool sized = GetWindowRect(window, out bounds) && bounds.Right > bounds.Left && bounds.Bottom > bounds.Top;
                var name = new StringBuilder(256);
                GetClassName(window, name, name.Capacity);
                windows.Add(new ExitWindow {
                    Handle = window.ToInt64().ToString(), ClassName = name.ToString(),
                    Visible = visible, Enabled = enabled, Hung = hung, Sized = sized,
                    Ready = visible && enabled && !hung && sized
                });
                return true;
            }, IntPtr.Zero);
            return windows.ToArray();
        }
        public static uint Start() {
            uint handle;
            Check(RmStartSession(out handle, 0, new StringBuilder(33)), "RmStartSession");
            return handle;
        }
        public static void Register(uint handle, int processId, long started) {
            ulong value = unchecked((ulong)started);
            UniqueProcess target = new UniqueProcess {
                ProcessId = processId,
                Started = new FileTime { Low = (uint)value, High = (uint)(value >> 32) }
            };
            Check(RmRegisterResources(handle, 0, null, 1, new UniqueProcess[] { target }, 0, null), "RmRegisterResources");
        }
        public static AffectedApplication[] List(uint handle) {
            uint needed = 0, count = 0, rebootReasons = 0;
            uint result = RmGetList(handle, out needed, ref count, null, ref rebootReasons);
            for (int attempt = 0; result == 234 && attempt < 3; attempt++) {
                if (needed > 64) throw new InvalidOperationException("Restart Manager returned an unexpectedly broad resource list.");
                ProcessInfo[] entries = new ProcessInfo[needed];
                count = needed;
                result = RmGetList(handle, out needed, ref count, entries, ref rebootReasons);
                if (result == 0) {
                    if (rebootReasons != 0) throw new InvalidOperationException("Restart Manager requires a system reboot; shutdown was refused.");
                    AffectedApplication[] output = new AffectedApplication[count];
                    for (int i = 0; i < count; i++) {
                        output[i] = new AffectedApplication {
                            ProcessId = entries[i].Process.ProcessId,
                            StartTimeFileTime = unchecked((long)(((ulong)entries[i].Process.Started.High << 32) | entries[i].Process.Started.Low)),
                            SessionId = entries[i].SessionId,
                            ApplicationType = entries[i].ApplicationType,
                            AppStatus = entries[i].AppStatus,
                            Restartable = entries[i].Restartable,
                            ApplicationName = entries[i].AppName,
                            ServiceName = entries[i].ServiceName
                        };
                    }
                    return output;
                }
            }
            Check(result, "RmGetList");
            if (rebootReasons != 0) throw new InvalidOperationException("Restart Manager requires a system reboot; shutdown was refused.");
            return new AffectedApplication[0];
        }
        public static void Shutdown(uint handle) { Check(RmShutdown(handle, 0, IntPtr.Zero), "RmShutdown"); }
        public static void End(uint handle) { Check(RmEndSession(handle), "RmEndSession"); }
    }
}
'@ | Out-Null
}

function Get-AppExitIdentity {
    param([int]$ProcessId)
    Initialize-AppExitNative
    [HeiGeCodexSkin.SafeRestartManager]::Identity($ProcessId)
}
function Start-AppExitSession { Initialize-AppExitNative; [HeiGeCodexSkin.SafeRestartManager]::Start() }
function Register-AppExitTarget {
    param([uint32]$Handle, [int]$ProcessId, [long]$StartTimeFileTime)
    [HeiGeCodexSkin.SafeRestartManager]::Register($Handle, $ProcessId, $StartTimeFileTime)
}
function Get-AppExitAffected { param([uint32]$Handle) [HeiGeCodexSkin.SafeRestartManager]::List($Handle) }
function Get-AppExitWindows { param([int]$ProcessId) [HeiGeCodexSkin.SafeRestartManager]::Windows($ProcessId) }
function Send-AppExitRequest { param([uint32]$Handle) [HeiGeCodexSkin.SafeRestartManager]::Shutdown($Handle) }
function End-AppExitSession { param([uint32]$Handle) [HeiGeCodexSkin.SafeRestartManager]::End($Handle) }

function Get-AppExitNativeErrorCode {
    param($Exception)
    while ($Exception) {
        if ($Exception -is [ComponentModel.Win32Exception]) { return $Exception.NativeErrorCode }
        $Exception = $Exception.InnerException
    }
    return $null
}

function Assert-AppExitIdentity {
    param($Identity, $Caller, [int]$ProcessId, [string]$ExecutablePath, [long]$StartTimeFileTime)
    if ($Identity.ProcessId -ne $ProcessId -or $Identity.StartTimeFileTime -ne $StartTimeFileTime) {
        throw 'Target identity changed or PID was reused; shutdown refused.'
    }
    if (-not [string]::Equals([IO.Path]::GetFullPath($Identity.ExecutablePath), $ExecutablePath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Target executable does not match the expected app; shutdown refused.'
    }
    if ($Identity.SessionId -ne $Caller.SessionId -or $Identity.UserSid -ne $Caller.UserSid) {
        throw 'Target is not in the current user and Windows session; shutdown refused.'
    }
}

function Get-AppExitUtcNow { [DateTime]::UtcNow }

# Shared by the watcher and the independently launched exit helper. Hidden
# startup is an explicit, short-lived exception with official launch evidence;
# a background window alone never authorizes an exit.
function Get-AppWindowReadiness {
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [Parameter(Mandatory = $true)][string]$ExecutablePath,
        [Parameter(Mandatory = $true)][long]$StartTimeFileTime,
        [switch]$AllowHiddenStartup
    )
    if (-not [IO.Path]::IsPathRooted($ExecutablePath)) { throw 'An absolute expected executable path is required.' }
    $caller = Get-AppExitIdentity -ProcessId $PID
    $target = Get-AppExitIdentity -ProcessId $ProcessId
    $result = [pscustomobject]@{
        Ready = $false; Handle = '0'; Mode = 'none'; Reason = 'process-exited'
        EvidenceKind = $null; ReadyAtUtc = $null; Windows = @()
    }
    if (-not $target) { return $result }
    Assert-AppExitIdentity $target $caller $ProcessId ([IO.Path]::GetFullPath($ExecutablePath)) $StartTimeFileTime
    $windows = @(Get-AppExitWindows -ProcessId $ProcessId)
    $result.Windows = $windows
    $visible = @($windows | Where-Object { $_.ClassName -eq 'Chrome_WidgetWin_1' -and $_.Visible -and $_.Enabled -and -not $_.Hung -and $_.Sized } | Sort-Object { [long]$_.Handle })
    if ($visible.Count -gt 0) {
        $result.Ready = $true; $result.Handle = "$($visible[0].Handle)"
        $result.Mode = 'visible'; $result.Reason = 'responsive-visible-window'
        return $result
    }
    $result.Reason = 'no-responsive-visible-window'
    if (-not $AllowHiddenStartup) { return $result }
    # Never use a hidden auxiliary window to bypass an unresponsive visible UI.
    if (@($windows | Where-Object { $_.ClassName -eq 'Chrome_WidgetWin_1' -and $_.Visible }).Count -gt 0) {
        $result.Reason = 'visible-window-not-ready'; return $result
    }
    $age = ((Get-AppExitUtcNow) - [DateTime]::FromFileTimeUtc($StartTimeFileTime)).TotalSeconds
    if ($age -lt 0 -or $age -gt 180) {
        $result.Reason = 'hidden-startup-outside-fresh-window'; return $result
    }
    $hidden = @($windows | Where-Object {
        -not $_.Visible -and $_.Enabled -and -not $_.Hung -and $_.Sized -and $_.ClassName -eq 'Chrome_WidgetWin_1'
    } | Sort-Object { [long]$_.Handle })
    if ($hidden.Count -eq 0) { $result.Reason = 'no-qualified-hidden-startup-window'; return $result }
    $evidence = Get-AppStartupEvidence -ProcessId $ProcessId -ExecutablePath $ExecutablePath -StartTimeFileTime $StartTimeFileTime
    $result.EvidenceKind = $evidence.EvidenceKind; $result.ReadyAtUtc = $evidence.ReadyAtUtc
    if (-not $evidence.Ready) { $result.Reason = "hidden-startup-evidence: $($evidence.Reason)"; return $result }
    $result.Ready = $true; $result.Handle = "$($hidden[0].Handle)"
    $result.Mode = 'hidden-startup'; $result.Reason = 'official-hidden-startup-ready'
    return $result
}

function New-AppExitReceipt {
    param([string]$Status, [bool]$Exited, [int]$ProcessId, [long]$StartTimeFileTime,
        [bool]$ShutdownAttempted = $false, $Readiness = $null, [string]$Reason = '', $Affected = @())
    [pscustomobject]@{
        status = $Status; exited = $Exited; processId = $ProcessId; startTimeFileTime = "$StartTimeFileTime"
        shutdownAttempted = $ShutdownAttempted
        windowMode = if ($Readiness) { $Readiness.Mode } else { 'none' }
        windowHandle = if ($Readiness) { "$($Readiness.Handle)" } else { '0' }
        reason = if ($Reason) { $Reason } elseif ($Readiness) { $Readiness.Reason } else { $null }
        diagnostics = @{ readiness = $Readiness; affected = @($Affected) }
    }
}

function Request-AppGracefulExit {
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
    if (-not [IO.Path]::IsPathRooted($ExecutablePath)) { throw 'An absolute expected executable path is required.' }
    $expectedPath = [IO.Path]::GetFullPath($ExecutablePath)
    if ($ProcessId -eq $PID) { throw 'The exit helper cannot target itself.' }
    $caller = Get-AppExitIdentity -ProcessId $PID
    $target = Get-AppExitIdentity -ProcessId $ProcessId
    if (-not $target) { return New-AppExitReceipt 'already-exited' $true $ProcessId $StartTimeFileTime }
    Assert-AppExitIdentity $target $caller $ProcessId $expectedPath $StartTimeFileTime
    $initialReadiness = Get-AppWindowReadiness -ProcessId $ProcessId -ExecutablePath $expectedPath -StartTimeFileTime $StartTimeFileTime -AllowHiddenStartup:$AllowHiddenStartup
    $readiness = $initialReadiness
    $windows = @($readiness.Windows)
    if (-not $readiness.Ready) {
        return New-AppExitReceipt 'not-ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness
    }
    if (($ExpectedWindowHandle -and $readiness.Handle -ne $ExpectedWindowHandle) -or ($ExpectedWindowMode -and $readiness.Mode -ne $ExpectedWindowMode)) {
        return New-AppExitReceipt 'not-ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness -Reason 'window-state-mismatch'
    }
    $handle = Start-AppExitSession
    $shutdownAttempted = $false
    $affected = @()
    $failure = $null
    try {
        Register-AppExitTarget -Handle $handle -ProcessId $ProcessId -StartTimeFileTime $StartTimeFileTime
        $affected = @(Get-AppExitAffected -Handle $handle)
        $target = Get-AppExitIdentity -ProcessId $ProcessId
        if (-not $target) { return New-AppExitReceipt 'already-exited' $true $ProcessId $StartTimeFileTime }
        Assert-AppExitIdentity $target $caller $ProcessId $expectedPath $StartTimeFileTime
        if ($affected.Count -ne 1 -or $affected[0].ProcessId -ne $ProcessId -or
            $affected[0].StartTimeFileTime -ne $StartTimeFileTime -or
            $affected[0].SessionId -ne $caller.SessionId) {
            throw 'Restart Manager did not confirm exactly the requested application; shutdown refused.'
        }
        if ($affected[0].ApplicationType -in @(0, 5)) {
            return New-AppExitReceipt 'not-ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness -Reason 'rm-app-not-gui-ready' -Affected $affected
        }
        if ($affected[0].ApplicationType -notin @(1, 2)) { throw 'Restart Manager did not confirm exactly the requested application; shutdown refused.' }
        # Both probing and actual shutdown use the same final gate. A renderer
        # or window disappearing after the earlier probe cannot consume the
        # caller's single normal-reopen allowance.
        $readiness = Get-AppWindowReadiness -ProcessId $ProcessId -ExecutablePath $expectedPath -StartTimeFileTime $StartTimeFileTime -AllowHiddenStartup:$AllowHiddenStartup
        $windows = @($readiness.Windows)
        if (-not $readiness.Ready) {
            return New-AppExitReceipt 'not-ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness -Reason 'window-became-unready' -Affected $affected
        }
        if ($readiness.Handle -ne $initialReadiness.Handle -or $readiness.Mode -ne $initialReadiness.Mode) {
            return New-AppExitReceipt 'not-ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness -Reason 'window-state-changed' -Affected $affected
        }
        if ($ProbeOnly) {
            return New-AppExitReceipt 'ready' $false $ProcessId $StartTimeFileTime -Readiness $readiness -Affected $affected
        }
        $shutdownAttempted = $true
        Send-AppExitRequest -Handle $handle
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ($wait.Elapsed.TotalSeconds -lt $ExitTimeoutSeconds) {
            $remaining = Get-AppExitIdentity -ProcessId $ProcessId
            if (-not $remaining) { return New-AppExitReceipt 'exited' $true $ProcessId $StartTimeFileTime -ShutdownAttempted $true -Readiness $readiness -Affected $affected }
            Assert-AppExitIdentity $remaining $caller $ProcessId $expectedPath $StartTimeFileTime
            Start-Sleep -Milliseconds 100
        }
        throw "The application did not finish its normal exit within $ExitTimeoutSeconds seconds; it was not forced to stop."
    } catch {
        $failure = $_
        $after = @()
        $listError = $null
        # Preserve status from the SAME RM session before EndSession destroys
        # the failed shutdown's diagnostic state. Never issue another shutdown.
        try { $after = @(Get-AppExitAffected -Handle $handle) } catch { $listError = $_.Exception.Message }
        $failure.Exception.Data['AppExitDiagnostics'] = [pscustomobject]@{
            shutdownAttempted = $shutdownAttempted
            nativeCode = Get-AppExitNativeErrorCode -Exception $failure.Exception
            windowMode = $readiness.Mode; windowHandle = "$($readiness.Handle)"; readiness = $readiness
            affectedBefore = $affected; affectedAfter = $after
            affectedAfterError = $listError; windows = $windows
        }
        throw $failure
    } finally {
        try { End-AppExitSession -Handle $handle } catch {
            $cleanupFailure = $_
            if ($failure) {
                # Cleanup cannot replace a shutdown failure or erase the fact
                # that a normal shutdown was already requested.
                $failure.Exception.Data['AppExitDiagnostics'] | Add-Member -Force NoteProperty cleanupError $cleanupFailure.Exception.Message
            } else {
                $cleanupFailure.Exception.Data['AppExitDiagnostics'] = [pscustomobject]@{
                    shutdownAttempted = $shutdownAttempted
                    nativeCode = Get-AppExitNativeErrorCode -Exception $cleanupFailure.Exception
                    windowMode = $readiness.Mode; windowHandle = "$($readiness.Handle)"; readiness = $readiness
                    affectedBefore = $affected; windows = $windows
                    cleanupError = $cleanupFailure.Exception.Message
                }
                throw $cleanupFailure
            }
        }
    }
}
