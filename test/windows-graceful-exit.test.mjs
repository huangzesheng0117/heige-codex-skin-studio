import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const windowsOnly = { skip: process.platform !== "win32" };
const entry = fileURLToPath(new URL("../scripts/windows/request-app-exit.ps1", import.meta.url));
const policyFixture = fileURLToPath(new URL("./windows-graceful-exit.test.ps1", import.meta.url));
const psArgs = ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"];
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

test("normal-exit policy refuses identity/resource changes and always closes its RM session", windowsOnly, async () => {
  const { stdout } = await execFileAsync("powershell.exe", [...psArgs, "-File", policyFixture], { windowsHide: true, timeout: 15_000 });
  assert.equal(JSON.parse(stdout).passed, 77);
});

test("exit helper emits only success JSON or a nonzero structured error", windowsOnly, async (t) => {
  const root = await realpath(await mkdtemp(join(tmpdir(), "heige-exit-contract-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(join(root, "lib"));
  const script = join(root, "request-app-exit.ps1");
  await copyFile(entry, script);
  for (const failure of [false, true]) {
    await writeFile(join(root, "lib/graceful-exit.ps1"), failure
      ? "function Request-AppGracefulExit { throw 'fixture refusal' }"
      : "function Request-AppGracefulExit { [pscustomobject]@{status='exited';exited=$true;processId=777} }");
    let code = 0, stdout, stderr;
    try {
      ({ stdout, stderr } = await execFileAsync("powershell.exe", [...psArgs, "-File", script,
        "-ProcessId", "777", "-ExecutablePath", "C:\\fixture\\ChatGPT.exe", "-StartTimeFileTime", "123456789",
      ], { windowsHide: true, timeout: 10_000 }));
    } catch (error) { ({ code, stdout, stderr } = error); }
    assert.equal(code, failure ? 1 : 0);
    if (failure) {
      assert.equal(stdout, "");
      const failureResult = JSON.parse(stderr);
      assert.match(failureResult.message, /fixture refusal/);
      assert.equal(failureResult.shutdownAttempted, null, "Unknown failure stages cannot claim shutdown was never attempted");
    } else {
      assert.equal(stderr, "");
      assert.equal(JSON.parse(stdout).exited, true);
    }
  }
});

async function nativeExitFixture(t, fullyHidden = false) {
  const root = await realpath(await mkdtemp(join(tmpdir(), "heige-native-exit-")));
  const ready = join(root, "ready.json"), events = join(root, "events.txt"), stop = join(root, "stop");
  const fixture = join(root, "hidden-fixture.exe");
  const source = join(root, "hidden-fixture.cs"), compiler = join(root, "compile.ps1");
  await writeFile(source, `
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public sealed class HiddenExitFixture : Form {
  private readonly string events;
  public HiddenExitFixture(string events) {
    this.events=events; ShowInTaskbar=false; Opacity=0; FormBorderStyle=FormBorderStyle.None;
    StartPosition=FormStartPosition.Manual; Location=new Point(-32000,-32000); Size=new Size(1,1);
  }
  protected override bool ShowWithoutActivation { get { return true; } }
  protected override void WndProc(ref Message message) {
    if(message.Msg==0x11) { File.AppendAllText(events,"QUERY\\n"); message.Result=new IntPtr(1); return; }
    if(message.Msg==0x16 && message.WParam!=IntPtr.Zero) { File.AppendAllText(events,"END\\n"); Application.Exit(); message.Result=new IntPtr(1); return; }
    if(message.Msg==0x10) { File.AppendAllText(events,"CLOSE\\n"); Hide(); message.Result=IntPtr.Zero; return; }
    base.WndProc(ref message);
  }
}
public static class FixtureProgram {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] private static extern int RegisterApplicationRestart(string commandLine, int flags);
  [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr window,int command);
  [STAThread] public static void Main(string[] args) {
    File.AppendAllText(args[1],"BEGIN\\n");
    Microsoft.Win32.SystemEvents.SessionEnding+=(sender,e)=>File.AppendAllText(args[1],"QUERY_SYSTEM\\n");
    Microsoft.Win32.SystemEvents.SessionEnded+=(sender,e)=>{ File.AppendAllText(args[1],"END_SYSTEM\\n"); Application.Exit(); };
    RegisterApplicationRestart(null,0);
    using(var form=new HiddenExitFixture(args[1])) using(var timer=new Timer()) {
      form.FormClosing+=(sender,e)=>File.AppendAllText(args[1],"FORM_CLOSING "+e.CloseReason+"\\n");
      var clock=Stopwatch.StartNew();
      timer.Interval=100;
      timer.Tick+=(sender,e)=>{ if(File.Exists(args[2]) || clock.Elapsed.TotalSeconds>25) { File.AppendAllText(args[1],"TIMER_EXIT\\n"); Application.Exit(); } };
      timer.Start();
      if (Boolean.Parse("${fullyHidden ? "true" : "false"}")) {
        var hwnd=form.Handle;
        form.Visible=false;
        using(var process=Process.GetCurrentProcess()) File.WriteAllText(args[0],process.Id+"\\n"+process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()+"\\n"+form.Handle.ToInt64().ToString());
        Application.Run();
      } else {
      form.Shown+=(sender,e)=>{
        ShowWindow(form.Handle,4); // Offscreen, zero-opacity, no taskbar; native GUI ready without user-visible UI.
        using(var process=Process.GetCurrentProcess()) File.WriteAllText(args[0],process.Id+"\\n"+process.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()+"\\n"+form.Handle.ToInt64().ToString());
      };
      Application.Run(form);
      }
      File.AppendAllText(args[1],"DONE\\n");
    }
  }
}
`);
  await writeFile(compiler, "param($Source,$Output)\n$ErrorActionPreference='Stop'\nAdd-Type -TypeDefinition (Get-Content -LiteralPath $Source -Raw) -ReferencedAssemblies System.Windows.Forms,System.Drawing -OutputAssembly $Output -OutputType WindowsApplication\n");
  await execFileAsync("powershell.exe", [...psArgs, "-File", compiler, "-Source", source, "-Output", fixture], { windowsHide: true, timeout: 15_000 });
  const child = spawn(fixture, [ready, events, stop], { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
  let childOutput = "";
  child.stdout.on("data", (data) => { childOutput += data; });
  child.stderr.on("data", (data) => { childOutput += data; });
  const childDone = new Promise((resolve) => child.once("exit", (code) => resolve(code)));
  t.after(async () => {
    // A fixture-owned timer handles cleanup; never terminate another process.
    await writeFile(stop, "done");
    let timeout;
    try { await Promise.race([childDone, new Promise((resolve) => { timeout = setTimeout(resolve, 27_000); })]); }
    finally { clearTimeout(timeout); }
    await rm(root, { recursive: true, force: true });
  });
  let identity;
  for (let attempt = 0; attempt < 100; attempt++) {
    try {
      const [pid, fileTime, windowHandle] = (await readFile(ready, "utf8")).trim().split(/\r?\n/);
      if (pid && fileTime && windowHandle) { identity = { pid: Number(pid), fileTime, windowHandle, path: fixture }; break; }
    }
    catch (error) { if (error.code !== "ENOENT" && !(error instanceof SyntaxError)) throw error; }
    if (child.exitCode !== null) break;
    await sleep(50);
  }
  assert.ok(identity, childOutput || "hidden fixture did not become ready");
  assert.equal(identity.pid, child.pid, "RM may target only the process created by this fixture");
  let fixtureEntry = entry;
  if (!fullyHidden) {
    // Only class eligibility is mapped in this test wrapper. The PID, exact
    // HWND, identity checks, visibility and actual RM shutdown remain native.
    // Production Chrome/IME eligibility has separate policy assertions.
    fixtureEntry = join(root, "fixture-visible-exit.ps1");
    const lib = fileURLToPath(new URL("../scripts/windows/lib/graceful-exit.ps1", import.meta.url));
    await writeFile(fixtureEntry, `param([int]$ProcessId,[string]$ExecutablePath,[long]$StartTimeFileTime,[double]$ExitTimeoutSeconds=5,[switch]$ProbeOnly)
$ErrorActionPreference='Stop'
. '${lib.replaceAll("'", "''")}'
function Get-AppExitWindows {
  param([int]$ProcessId)
  if($ProcessId -ne ${child.pid}){throw 'not the owned fixture'}
  $windows=@([HeiGeCodexSkin.SafeRestartManager]::Windows($ProcessId))
  foreach($window in $windows){if($window.Handle -eq '${identity.windowHandle}'){$window.ClassName='Chrome_WidgetWin_1'}}
  $windows
}
Request-AppGracefulExit -ProcessId $ProcessId -ExecutablePath $ExecutablePath -StartTimeFileTime $StartTimeFileTime -ExitTimeoutSeconds $ExitTimeoutSeconds -ProbeOnly:$ProbeOnly | ConvertTo-Json -Depth 8 -Compress
`);
  }
  const probe = await execFileAsync("powershell.exe", [...psArgs, "-File", fixtureEntry,
    "-ProcessId", String(child.pid), "-ExecutablePath", identity.path,
    "-StartTimeFileTime", String(identity.fileTime), "-ProbeOnly",
  ], { windowsHide: true, timeout: 15_000 });
  const readiness = JSON.parse(probe.stdout);
  assert.equal(readiness.status, fullyHidden ? "not-ready" : "ready", probe.stdout);
  assert.equal(readiness.shutdownAttempted, false);
  assert.equal(readiness.startTimeFileTime, identity.fileTime);
  assert.doesNotMatch(await readFile(events, "utf8"), /QUERY|END/);
  let exitEntry = fixtureEntry;
  if (fullyHidden) {
    // The fixture is deliberately not a packaged Chrome app and must not pass
    // the production hidden-startup exception. Exercise the actual native RM
    // primitives with exact fixture identity and a sole GUI resource instead.
    const guarded = await execFileAsync("powershell.exe", [...psArgs, "-File", entry,
      "-ProcessId", String(child.pid), "-ExecutablePath", identity.path,
      "-StartTimeFileTime", identity.fileTime, "-ProbeOnly", "-AllowHiddenStartup",
    ], { windowsHide: true, timeout: 15_000 });
    assert.equal(JSON.parse(guarded.stdout).status, "not-ready");
    assert.doesNotMatch(await readFile(events, "utf8"), /QUERY|END/);
    exitEntry = join(root, "fixture-only-rm.ps1");
    const lib = fileURLToPath(new URL("../scripts/windows/lib/graceful-exit.ps1", import.meta.url));
    await writeFile(exitEntry, `param([int]$ProcessId,[string]$ExecutablePath,[long]$StartTimeFileTime,[double]$ExitTimeoutSeconds)
$ErrorActionPreference='Stop'
. '${lib.replaceAll("'", "''")}'
$caller=Get-AppExitIdentity -ProcessId $PID
$target=Get-AppExitIdentity -ProcessId $ProcessId
Assert-AppExitIdentity $target $caller $ProcessId $ExecutablePath $StartTimeFileTime
$windows=@(Get-AppExitWindows -ProcessId $ProcessId)
if(@($windows|Where-Object Visible).Count -ne 0){throw 'fixture became visible'}
$handle=Start-AppExitSession
try {
  Register-AppExitTarget -Handle $handle -ProcessId $ProcessId -StartTimeFileTime $StartTimeFileTime
  $affected=@(Get-AppExitAffected -Handle $handle)
  if($affected.Count -ne 1 -or $affected[0].ProcessId -ne $ProcessId -or $affected[0].StartTimeFileTime -ne $StartTimeFileTime -or $affected[0].SessionId -ne $caller.SessionId -or $affected[0].ApplicationType -notin @(1,2)){throw 'fixture RM resource mismatch'}
  Assert-AppExitIdentity (Get-AppExitIdentity -ProcessId $ProcessId) $caller $ProcessId $ExecutablePath $StartTimeFileTime
  $clock=[Diagnostics.Stopwatch]::StartNew()
  Send-AppExitRequest -Handle $handle
  while((Get-AppExitIdentity -ProcessId $ProcessId) -and $clock.Elapsed.TotalSeconds -lt $ExitTimeoutSeconds){Start-Sleep -Milliseconds 50}
  [pscustomobject]@{exited=($null -eq (Get-AppExitIdentity -ProcessId $ProcessId));elapsedMs=$clock.Elapsed.TotalMilliseconds;applicationType=$affected[0].ApplicationType;allWindowsHidden=$true}|ConvertTo-Json -Compress
} finally { End-AppExitSession -Handle $handle }
`);
  }
  const { stdout } = await execFileAsync("powershell.exe", [...psArgs, "-File", exitEntry,
    "-ProcessId", String(child.pid), "-ExecutablePath", identity.path,
    "-StartTimeFileTime", String(identity.fileTime), "-ExitTimeoutSeconds", "5",
  ], { windowsHide: true, timeout: 45_000 });
  assert.equal(JSON.parse(stdout).exited, true);
  if (fullyHidden) {
    const native = JSON.parse(stdout);
    assert.equal(native.applicationType, 2);
    assert.equal(native.allWindowsHidden, true);
    assert.ok(native.elapsedMs < 5000, stdout);
  }
  assert.equal(await childDone, 0, childOutput);
  const messages = await readFile(events, "utf8");
  assert.match(messages, /QUERY/, "Native fixture trace: " + messages + "; helper: " + stdout + "; child: " + childOutput);
  assert.match(messages, /END/);
  assert.doesNotMatch(messages, /CLOSE/);
  assert.doesNotMatch(messages, /TIMER_EXIT/);
}

test("native Restart Manager normally exits only an owned offscreen GUI fixture", windowsOnly, async (t) => nativeExitFixture(t));
test("native Restart Manager delivers normal session exit to a completely invisible GUI fixture", windowsOnly, async (t) => nativeExitFixture(t, true));
