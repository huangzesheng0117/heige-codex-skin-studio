import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

for (const shell of ["powershell.exe", "pwsh.exe"]) {
  test(`supervisor only observes official app launches, including legacy flags and watcher recovery (${shell})`, {
    skip: process.platform !== "win32",
  }, () => {
    const result = spawnSync(shell, [
      "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
      fileURLToPath(new URL("./windows-supervisor.test.ps1", import.meta.url)),
    ], { encoding: "utf8", timeout: 15_000, windowsHide: true });
    assert.equal(result.error, undefined);
    assert.equal(result.status, 0, result.stderr || result.stdout);
    assert.equal(JSON.parse(result.stdout).passed, 13);
  });

  test(`supervisor preserves UTF-8 from a watcher under a legacy console (${shell})`, {
    skip: process.platform !== "win32",
  }, async (t) => {
    const root = await mkdtemp(join(tmpdir(), "heige-log-"));
    t.after(() => rm(root, { recursive: true, force: true, maxRetries: 3 }));
    const source = await readFile(new URL("../scripts/windows/supervise-auto-load.ps1", import.meta.url), "utf8");
    // Only run the pipe and log functions, never the real loop, mutex or app.
    const setup = source.slice(0, source.indexOf("$createdNew = $false"));
    assert.ok(setup.includes("function Invoke-SupervisorWatcher") && !setup.includes("Mutex]::new"));
    await mkdir(join(root, "lib"));
    await writeFile(join(root, "lib/common.ps1"), "function Disable-ExternalCodexCliOverride {}");
    const phrase = "皮肤已应用并通过主窗口健康校验：见泷原放课后";
    await writeFile(join(root, "auto-load.ps1"), "\uFEFFparam($Theme,$Port)\n[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)\nWrite-Host '" + phrase + "'");
    await writeFile(join(root, "fixture.ps1"), "\uFEFF" + setup + "\nInvoke-SupervisorWatcher\n");
    const command = "[Console]::OutputEncoding=[Text.Encoding]::GetEncoding(936)\n& (Join-Path $env:APPDATA 'fixture.ps1')";
    const result = spawnSync(shell, ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand",
      Buffer.from(command, "utf16le").toString("base64")], {
      env: { ...process.env, APPDATA: root }, encoding: "utf8", timeout: 15_000, windowsHide: true,
    });
    assert.equal(result.status, 0, result.stderr);
    const log = await readFile(join(root, "HeiGeCodexSkinStudio/auto-load.log"), "utf8");
    assert.ok(log.includes("WATCHER OUTPUT " + phrase), log);
  });
}
