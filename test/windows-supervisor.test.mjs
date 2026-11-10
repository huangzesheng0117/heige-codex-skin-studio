import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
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
}
