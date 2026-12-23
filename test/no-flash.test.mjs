import assert from "node:assert/strict";
import { readdir, readFile } from "node:fs/promises";
import test from "node:test";

import { physicalMargins, verifyVisual } from "../src/visual-compat.mjs";

const request = {
  port: 9341, targetId: "fixture", themeId: "madoka-after-school-2k",
  documentId: 1, pageKind: "chat", owner: "1:1:1",
};
const points = Array.from({ length: 6 }, (_, i) => ({
  x: i < 3 ? 200 : 900, y: 100 + i * 70, rgb: [i * 32, 128, 200],
}));
const plan = { points, metric: [1024, 800, 2] };

function fixture(readMargins, { stable = true, planValue = plan } = {}) {
  const calls = [];
  const deps = {
    discover: async () => [{ id: "fixture", type: "page", url: "app://-/index.html" }],
    Session: class {
      open() {}
      close() { calls.push("close"); }
      evaluate() {
        calls.push("evaluate");
        return calls.length === 1 ? planValue : { stable };
      }
      send(method) { calls.push(method); throw new Error("Unexpected command"); }
    },
    ...(readMargins && { readMargins }),
  };
  return { calls, run: (args = {}) => verifyVisual({ ...request, ...args }, deps) };
}

test("installed code cannot ask Chromium for a screenshot or emulate a smaller viewport", async () => {
  for (const relative of ["../src/", "../scripts/windows/"]) {
    const root = new URL(relative, import.meta.url);
    for (const name of await readdir(root, { recursive: true })) {
      if (!/\.(?:mjs|ps1)$/i.test(name)) continue;
      const source = await readFile(new URL(name.replaceAll("\\", "/"), root), "utf8");
      assert.doesNotMatch(source,
        /Page\.(?:captureScreenshot|startScreencast)|captureBeyondViewport|Emulation\.(?:set|clear)DeviceMetricsOverride|\.capturePage\(/i,
        name);
    }
  }
});

test("physical points include the pixel centre at fractional and high DPI", () => {
  for (const [dpr, w, h, x, y] of [[1,1024,800,200,100], [1.25,1280,1000,250,125], [2,2048,1600,401,201]]) {
    const args = physicalMargins({ ...plan, metric: [1024, 800, dpr] });
    assert.deepEqual(args.slice(0, 4), [w, h, x, y]);
    assert.equal(args.length, 14);
  }
  assert.equal(physicalMargins({ ...plan, metric: [1024,800,NaN] }), null);
  assert.equal(physicalMargins({ ...plan, points: points.slice(0, 3) }), null);
  assert.equal(physicalMargins({ ...plan, points: [...points, points[0]] }), null);
  for (const x of [-1, 1024, 1.1]) {
    assert.equal(physicalMargins({ ...plan, points: [{ ...points[0], x }, ...points.slice(1)] }), null);
  }
});

test("native comparison verifies stable margins twice and returns aggregates only", async () => {
  const { calls, run } = fixture(async ({ owner, coords, stillValid }) => {
    assert.equal(owner, request.owner);
    assert.equal(await stillValid(), true);
    assert.deepEqual(coords, physicalMargins(plan));
    return points.map(p => p.rgb);
  });
  assert.deepEqual(await run(), { state: "passed", reason: "theme-pixels-match", samples: 6, error: 0 });
  assert.deepEqual(calls, ["evaluate", "evaluate", "evaluate", "close"]);
});

test("an obscured, moving or stale window cannot pass or trigger fallback capture", async () => {
  const stale = fixture(async () => points.map(p => p.rgb), { stable: false });
  assert.equal((await stale.run()).reason, "target-changed-during-sample");
  for (const reader of [
    async () => { throw new Error("unavailable"); },
    async () => null,
    async () => points.map(() => [0, 1, 256]),
    async () => points.slice(1).map(p => p.rgb),
    async () => ({ state: "pending", reason: "window-occluded", samples: 0 }),
  ]) {
    const { calls, run } = fixture(reader);
    const state = await run();
    assert.equal(state.state, "pending");
    assert.equal(state.samples, 0);
    assert.deepEqual(calls, ["evaluate", "close"]);
  }
  const { run } = fixture();
  assert.equal((await run({ owner: undefined })).reason, "window-unverified");
});

test("Windows helper rejects a foreign handle without returning any pixels", {
  skip: process.platform !== "win32",
}, async () => {
  const { run } = fixture();
  assert.deepEqual(await run(), { state: "pending", reason: "window-inactive", samples: 0 });
});
