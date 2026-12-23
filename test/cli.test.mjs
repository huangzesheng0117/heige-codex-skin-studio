import assert from "node:assert/strict";
import test from "node:test";

import { runCli } from "../src/cli.mjs";

function deps(overrides = {}) {
  return {
    bundledThemesRoot: "/bundle/themes",
    userThemesRoot: "/user/themes",
    listThemes: async () => [{ id: "madoka-notebook", name: "Madoka", path: "/bundle/themes/madoka-notebook" }],
    loadTheme: async (path) => ({ manifest: { id: path.split("/").at(-1) }, heroPath: "/tmp/hero.png" }),
    applySkin: async ({ loadedTheme, activeThemeId, port }) => ({
      applied: 1,
      themeId: activeThemeId ?? loadedTheme.manifest.id,
      fallbackId: loadedTheme.manifest.id,
      port,
    }),
    removeSkin: async () => ({ removed: 1 }),
    skinStatus: async () => [{ installed: true, themeId: "madoka-notebook" }],
    createSingleImageTheme: async ({ imagePath, name }) => ({ id: "new-skin", imagePath, name }),
    ...overrides,
  };
}

test("lists and applies the bundled Madoka preset by default", async () => {
  assert.deepEqual(await runCli(["list"], deps()), [{ id: "madoka-notebook", name: "Madoka", path: "/bundle/themes/madoka-notebook" }]);
  assert.deepEqual(await runCli(["apply"], deps()), {
    applied: 1,
    themeId: "madoka-notebook",
    fallbackId: "madoka-notebook",
    port: 9341,
  });
});

test("the watcher's targeted base stage reads only the requested local preset", async () => {
  const options = deps({
    listThemes: async () => [{id:"demo", path:"/demo"}, {id:"second", path:"/second"}],
    loadTheme: async path => { assert.equal(path, "/demo"); return {manifest:{id:"demo"}}; },
    applySkin: async input => input,
  });
  const args = ["apply", "--stage", "base", "--theme", "demo"];
  await assert.rejects(runCli(args, options), /--target/);
  const request = await runCli([...args, "--target", "primary"], options);
  assert.equal(request.baseOnly, true);
  assert.equal(request.targetId, "primary");
  assert.equal(request.themes, undefined);
});

test("uses the bundled default as a bootstrap for the stored custom theme", async () => {
  assert.deepEqual(await runCli(["apply", "--theme", "custom-upload"], deps()), {
    applied: 1,
    themeId: "custom-upload",
    fallbackId: "madoka-notebook",
    port: 9341,
  });
});

test("creates a skin directly from one image", async () => {
  assert.deepEqual(
    await runCli(["create", "--image", "/tmp/art.webp", "--name", "Fast Skin"], deps()),
    { id: "new-skin", imagePath: "/tmp/art.webp", name: "Fast Skin" },
  );
});

test("passes an explicit repair target without changing the requested theme", async () => {
  const result = await runCli(["apply", "--theme", "madoka-notebook", "--target", "main-two"], deps({
    applySkin: async ({ targetId, activeThemeId }) => ({ targetId, activeThemeId }),
  }));
  assert.deepEqual(result, { targetId: "main-two", activeThemeId: "madoka-notebook" });
});

test("rejects unknown commands and missing options", async () => {
  await assert.rejects(() => runCli(["create", "--image", "/tmp/a.png"], deps()), /--name/);
  await assert.rejects(() => runCli(["launch"], deps()), /未知命令/);
});

test("visual verification binds the requested main window, document and page", async () => {
  const args = ["verify-visual", "--target", "task-window", "--theme", "madoka-after-school-2k", "--document", "123.45", "--page", "chat"];
  assert.deepEqual(await runCli(args, deps({ verifyVisual: async request => request })), {
    targetId: "task-window", themeId: "madoka-after-school-2k", documentId: 123.45, pageKind: "chat", port: 9341,
  });
  await assert.rejects(() => runCli(["verify-visual", "--theme", "madoka-after-school-2k"]), /--target/);
  await assert.rejects(() => runCli([...args, "--page", "other"]), /--page/);
  const owner = "123:134418116347081413:456";
  assert.equal((await runCli([...args, "--owner", owner], deps({ verifyVisual: async x => x }))).owner, owner);
  await assert.rejects(() => runCli([...args, "--owner", "bad:1:2"]), /--owner/);
  assert.deepEqual(await runCli([...args, "--theme", "custom-upload"]), {
    state: "unsupported", reason: "no-pixel-baseline", samples: 0,
  });
});
