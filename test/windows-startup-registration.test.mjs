import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import test from "node:test";

for (const shell of ["pwsh.exe", "powershell.exe"]) {
  test(`startup registration safely handles logon, backup and rollback in ${shell}`, {
    skip: process.platform !== "win32",
  }, () => {
    const result = spawnSync(shell, ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
      fileURLToPath(new URL("./windows-startup-registration.test.ps1", import.meta.url)),
    ], { encoding: "utf8", timeout: 20_000, windowsHide: true });
    assert.equal(result.error, undefined);
    assert.equal(result.status, 0, result.stderr || result.stdout);
    const summary = JSON.parse(result.stdout.trim().split(/\r?\n/).at(-1));
    assert.ok(summary.passed >= 30);
  });
}
