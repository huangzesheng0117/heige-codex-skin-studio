import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { fileURLToPath } from "node:url";

for (const shell of ["powershell.exe", "pwsh.exe"]) {
  test(`upgrade visual acceptance follows the running build and each page (${shell})`, {
    skip: process.platform !== "win32",
  }, () => {
    const result = spawnSync(shell, [
      "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
      fileURLToPath(new URL("./windows-visual-acceptance.test.ps1", import.meta.url)),
    ], { encoding: "utf8", timeout: 15_000 });
    assert.equal(result.error, undefined);
    assert.equal(result.status, 0, result.stderr || result.stdout);
    assert.equal(result.stdout.trim(), "verified");
  });
}
