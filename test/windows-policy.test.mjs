import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import test from "node:test";

for (const shell of ["powershell.exe", "pwsh.exe"]) test(`watcher policy safely handles health, churn, budgets and user choices (${shell})`, {
  skip: process.platform !== "win32",
}, () => {
  const result = spawnSync(shell, [
    "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
    fileURLToPath(new URL("./windows-policy.test.ps1", import.meta.url)),
  ], { encoding: "utf8", timeout: 15_000 });
  assert.equal(result.error, undefined);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  const summary = JSON.parse(result.stdout);
  assert.equal(summary.passed, 58);
});
