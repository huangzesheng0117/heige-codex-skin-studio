import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

for (const shell of ["powershell.exe", "pwsh.exe"]) {
  test("MSIX proxy stays opt-in, verifies the selected service and falls back once (" + shell + ")", {
    skip: process.platform !== "win32",
  }, (t) => {
    const home = mkdtempSync(join(tmpdir(), "heige-proxy-"));
    t.after(() => rmSync(home, { recursive: true, force: true }));
    const result = spawnSync(shell, [
      "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
      fileURLToPath(new URL("./windows-desktop-proxy.test.ps1", import.meta.url)), "-Scratch", home,
    ], { encoding: "utf8", timeout: 20_000, windowsHide: true });
    assert.equal(result.error, undefined);
    assert.equal(result.status, 0, result.stderr || result.stdout);
    assert.ok(JSON.parse(result.stdout).passed >= 30);
  });
}
