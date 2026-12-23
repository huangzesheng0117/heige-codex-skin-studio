import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";

import { CdpSession } from "../src/cdp-client.mjs";
import { applySkin, buildSkinStatusExpression, removeSkin } from "../src/injector.mjs";
import { buildSkinCss } from "../src/skin-css.mjs";
import { buildSkinMenuScript } from "../src/skin-menu.mjs";
import { loadTheme } from "../src/theme-schema.mjs";
import { verifyVisual } from "../src/visual-compat.mjs";

// Only use an isolated browser with a fresh profile. Nothing is injected into
// Codex, and screenshots only contain these synthetic fixtures.
const installedBrowsers = [process.env.ProgramFiles, process.env["ProgramFiles(x86)"]]
  .filter(Boolean)
  .flatMap((root) => [
    join(root, "Google/Chrome/Application/chrome.exe"),
    join(root, "Microsoft/Edge/Application/msedge.exe"),
  ]);
const executable = process.env.HEIGE_TEST_CHROMIUM || installedBrowsers.find(existsSync);
const themeIds = ["madoka-after-school-2k", "madoka-notebook", "madohomu", "moonlight-crystal-2k"];

async function connectToTestPage(profile) {
  for (let attempt = 0; attempt < 100; attempt++) {
    const text = await readFile(join(profile, "DevToolsActivePort"), "utf8").catch(() => "");
    const port = Number(text.split(/\s+/)[0]);
    if (port) {
      const res = await fetch(`http://127.0.0.1:${port}/json/list`, { signal: AbortSignal.timeout(3000) });
      const target = (await res.json()).find((tab) => tab.url === "about:blank" && tab.type === "page");
      if (target) return target;
    }
    await delay(100);
  }
  throw new Error("The isolated test browser did not open a page");
}

function fixture(layout, page, { contentsWrapper = false } = {}) {
  if (layout === "layered") {
    // 26.1218: only ::before paints the surface. The outline is independent.
    return fixture("workspace", page, { contentsWrapper })
      .replace("</style>", `
        [data-app-shell-workspace]{isolation:isolate}
        .shell-backing::before,.shell-backing::after{content:"";position:absolute;inset:0;border-radius:inherit}
        .shell-backing::before{z-index:-1;background:oklab(0.999994 -0.000614352 -0.00268368)}
        .shell-backing::after{z-index:45;outline:1px solid #bbb}
      </style>`)
      .replace('<div class="bg-surface shell-backing"', `<div data-app-shell-shared-local-frame style="display:contents">
        <div data-app-shell-page-surface="true" style="display:contents"><div class="shell-backing"`)
      .replace("</main>", "</main></div></div>");
  }
  const frameAttribute = layout === "workspace" ? 'data-app-shell-frame data-app-shell-page-surface="true"' : "";
  const backing = layout === "workspace"
    ? '<div class="bg-surface shell-backing" aria-hidden="true" data-app-shell-surface-backing="true"></div>' : "";
  const home = page === "home" ? '<div role="main"><i data-testid="home-icon"></i></div>' : "";
  // The 26.1117 workspace places full-size hit targets under several boxless
  // layout wrappers. The fixture must exercise those ancestors during sampling.
  const content = contentsWrapper
    ? '<div style="display:contents">'.repeat(4) + '<div style="height:100%">' + home + "</div>" + "</div>".repeat(4)
    : home;
  const main = layout === "workspace" ? 'data-app-shell-main-surface="default"' : 'class="main-surface"';
  return `<!DOCTYPE html><html data-codex-window-type="electron"><head><style>
    html,body,#root,.shell-frame,[data-app-shell-workspace],main,[role=main]{height:100%;margin:0}
    [data-app-shell-workspace]{position:relative}
    :root{--app-shell-sidebar-docked-background:#ffffff80}
    html[data-codex-window-type="electron"]:root [data-app-shell-frame][data-app-shell-page-surface="true"]{
      background-image:linear-gradient(var(--app-shell-sidebar-docked-background),var(--app-shell-sidebar-docked-background))
    }
    .shell-backing{position:absolute;inset:0 0 0 100px;pointer-events:none}
    .bg-surface,main{background-color:#fff}
    main{position:relative;margin-left:100px}
    aside,[role=dialog]{position:absolute;z-index:12}
    aside{inset:0 auto 0 0;width:100px}
    [role=dialog]{right:20px;bottom:20px;width:50px;height:40px}
  </style></head><body><div id="root"><div class="shell-frame" ${frameAttribute}><div data-app-shell-workspace>
    ${backing}<aside class="bg-surface"></aside><main ${main}>${content}</main>
    <div role="dialog" class="bg-surface"></div>
  </div></div></div></body></html>`;
}

async function pixels(session) {
  const { data } = await session.send("Page.captureScreenshot", { format: "png", fromSurface: true });
  // Read the compositor's PNG. Drawing the hero itself here would miss the bug.
  return session.evaluate(`(async () => {
    const image = new Image();
    image.src = "data:image/png;base64,${data}";
    await image.decode();
    const canvas = document.createElement("canvas");
    canvas.width = image.width; canvas.height = image.height;
    const ctx = canvas.getContext("2d"); ctx.drawImage(image, 0, 0);
    const rgb = (x, y) => Array.from(ctx.getImageData(x, y, 1, 1).data).slice(0, 3);
    return { left: rgb(362, 193), right: rgb(608, 193), lowerLeft: rgb(225, 250),
      lowerRight: rgb(665, 250), sidebar: rgb(48, 196), dialog: rgb(754, 360) };
  })()`);
}

function assertHeroVisible({ left, right, sidebar, dialog }) {
  // Each theme has its own translucent wash. Test the two hero hues instead of
  // relying on a byte-exact golden image tied to one Chromium version.
  assert.ok(left[0] - left[2] > 25, `expected the red half of the hero, got ${left}`);
  assert.ok(right[2] - right[0] > 25, `expected the blue half of the hero, got ${right}`);
  assert.deepEqual(sidebar, [255, 255, 255], "sidebar surface must stay opaque");
  assert.deepEqual(dialog, [255, 255, 255], "dialog surface must stay opaque");
}

function assertMatchesReference(actual, reference, description) {
  for (const point of ["left", "right", "lowerLeft", "lowerRight"]) {
    const differences = actual[point].map((value, channel) => Math.abs(value - reference[point][channel]));
    assert.ok(Math.max(...differences) <= 3,
      `${description} at ${point}: expected RGB ${reference[point]}, got ${actual[point]}`);
  }
}

// The released 1.1.1 After School theme painted two gradients on its root
// and one on the main area. Keep this stand-alone reference independent of
// the generator and the runtime verifier so a change to both cannot pass.
function releasedAfterSchoolPage(page, heroUrl) {
  const [horizontal, vertical, main] = page === "home" ? [
    "linear-gradient(90deg, rgba(255,250,252,.18), rgba(255,255,255,.02) 36%, rgba(255,248,251,.1))",
    "linear-gradient(180deg, rgba(255,255,255,.03) 0 50%, rgba(255,249,251,.54))",
    "linear-gradient(180deg, rgba(255,255,255,.02) 0 59%, rgba(255,249,251,.48))",
  ] : [
    "linear-gradient(90deg, rgba(255,250,252,.17), rgba(255,255,255,.02) 44%, rgba(255,248,251,.1))",
    "linear-gradient(180deg, rgba(255,255,255,.02) 0 68%, rgba(255,249,251,.30))",
    "linear-gradient(90deg, rgba(255,249,251,.20), rgba(255,255,255,.02) 45%, rgba(255,249,251,.12))",
  ];
  return `<!doctype html><style>
    html,body,section,main{height:100%;margin:0}
    section{background:${horizontal},${vertical},url("${heroUrl}") center 42% / cover no-repeat fixed}
    main{margin-left:100px;background:${main}}
  </style><section><main></main></section>`;
}

test("workspace backing preserves visible hero pixels on legacy and current Windows layouts", {
  skip: !executable && "set HEIGE_TEST_CHROMIUM to a Chromium executable",
  timeout: 60_000,
}, async (t) => {
  assert.ok(existsSync(executable), "HEIGE_TEST_CHROMIUM must name an installed browser executable");
  const profile = await mkdtemp(join(tmpdir(), "heige-backing-pixels-"));
  const browser = spawn(executable, ["--headless=new", "--no-first-run", "--no-default-browser-check",
    "--disable-extensions", "--disable-background-networking", "--remote-debugging-address=127.0.0.1",
    "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { windowsHide: true, stdio: "ignore" });
  const exited = new Promise((resolve) => { browser.once("exit", resolve); browser.once("error", resolve); });
  let session;
  try {
    const target = await connectToTestPage(profile);
    session = new CdpSession(target.webSocketDebuggerUrl);
    await session.open();
    await session.send("Emulation.setDeviceMetricsOverride", { width: 800, height: 400, deviceScaleFactor: 1, mobile: false });
    const { hero, blank } = await session.evaluate(`(() => {
      const canvas = document.createElement("canvas"); canvas.width=800; canvas.height=400;
      const blank = canvas.toDataURL();
      const ctx = canvas.getContext("2d"); ctx.fillStyle="red"; ctx.fillRect(0,0,400,400);
      ctx.fillStyle="blue"; ctx.fillRect(400,0,400,400); return { hero: canvas.toDataURL(), blank };
    })()`);
    const entries = await Promise.all(themeIds.map(async (id) => {
      const theme = JSON.parse(await readFile(new URL(`../themes/${id}/theme.json`, import.meta.url), "utf8"));
      return { id, css: buildSkinCss({ theme, heroDataUrl: hero }), decorations: {
        preset: theme.decorations.preset,
        assets: Object.fromEntries(Object.keys(theme.decorations.assets).map(key => [key, blank])),
      } };
    }));
    const menu = buildSkinMenuScript({ entries, activeId: themeIds[0],
      styleId: "heige-codex-skin-style", menuId: "heige-codex-skin-menu" });
    const status = buildSkinStatusExpression();
    const { frameTree } = await session.send("Page.getFrameTree");
    const legacyColors = new Map();
    for (const layout of ["legacy", "workspace", "layered"]) {
      for (const page of ["home", "task"]) {
        await t.test(`${layout} ${page}`, async () => {
          await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id, html: fixture(layout, page) });
          await session.evaluate(menu);
          for (const id of themeIds) {
            await session.evaluate(`window.__heigeCodexSkin.setTheme(${JSON.stringify(id)})`);
            assert.equal(await session.evaluate("document.documentElement.dataset.heigeMadokaPage"), page);
            const actual = await pixels(session);
            assertHeroVisible(actual);
            const sampleKey = `${id} ${page}`;
            if (layout === "legacy") legacyColors.set(sampleKey, actual);
            else assertMatchesReference(actual, legacyColors.get(sampleKey), sampleKey);
            const visible = await session.evaluate(status);
            assert.equal(visible.healthy, true, JSON.stringify(visible.healthIssues));
            assert.equal(visible.pageKind, page === "task" ? "chat" : "home");
            assert.equal(visible.heroDecode.status, "decoded");
          }
          if (layout === "workspace") {
            const before = await pixels(session);
            // Reintroduce the original fault in isolation. The theme remains
            // applied and its root image still decodes while the two hues vanish.
            await session.evaluate(`document.querySelector("[data-app-shell-surface-backing]").style
              .setProperty("background-color", "white", "important")`);
            const covered = await pixels(session);
            assert.ok(Math.max(...covered.left) - Math.min(...covered.left) < 25);
            assert.ok(Math.max(...covered.right) - Math.min(...covered.right) < 25);
            assert.deepEqual(covered.sidebar, before.sidebar);
            assert.deepEqual(covered.dialog, before.dialog);
            const occluded = await session.evaluate(status);
            assert.equal(occluded.healthy, false);
            assert.equal(occluded.heroDecode.status, "decoded");
            assert.deepEqual(occluded.healthIssues, ["background-occluded"]);
            await session.evaluate('document.querySelector(".shell-backing").removeAttribute("data-app-shell-surface-backing")');
            const unknown = await session.evaluate(status);
            assert.equal(unknown.healthy, false);
            assert.deepEqual(unknown.healthIssues, ["background-layout-unknown"]);
            await session.evaluate(`(() => {
              const backing = document.querySelector(".shell-backing");
              backing.setAttribute("data-app-shell-surface-backing", "true");
              backing.style.removeProperty("background-color");
            })()`);
            const restored = await session.evaluate(status);
            assert.equal(restored.healthy, true, JSON.stringify(restored.healthIssues));
            assertHeroVisible(await pixels(session));
          }
          if (layout === "layered") {
            const paint = (part, prop) => session.evaluate(`getComputedStyle(document.querySelector(".shell-backing"),"::${part}").${prop}`);
            assert.equal(await paint("before", "backgroundColor"), "rgba(0, 0, 0, 0)");
            assert.equal(await paint("after", "outlineStyle"), "solid");
            await session.evaluate(`(() => {
              const test = document.createElement("style");
              test.id = "counterexample";
              test.textContent = "#root .shell-backing::before{background:white!important}";
              document.head.append(test);
            })()`);
            const covered = await session.evaluate(status);
            assert.equal(covered.heroDecode.status, "decoded");
            assert.deepEqual(covered.healthIssues, ["background-occluded"]);
            assert.equal(covered.backgroundDiagnostic.layer, "surface-backing-before");
            assert.equal(covered.backgroundDiagnostic.coveragePercent, 100);
            assert.ok((await pixels(session)).left.every(v => v > 245));
            await session.evaluate('document.getElementById("counterexample").textContent="#root .shell-backing::after{background:white!important}"');
            const future = await session.evaluate(status);
            assert.deepEqual(future.healthIssues, ["background-layout-unknown"]);
            assert.equal(future.backgroundDiagnostic.layer, "surface-backing-after");
            await session.evaluate('document.getElementById("counterexample").remove()');
            for (const attr of ["role", "popover", "inert"]) {
              await session.evaluate(`document.querySelector(".shell-backing").setAttribute("${attr}", "dialog")`);
              assert.notEqual(await paint("before", "backgroundColor"), "rgba(0, 0, 0, 0)");
              await session.evaluate(`document.querySelector(".shell-backing").removeAttribute("${attr}")`);
            }
            assertHeroVisible(await pixels(session));
          }
          await session.evaluate("window.__heigeCodexSkin.clearTheme()");
          const native = await pixels(session);
          assert.deepEqual(native.left, [255, 255, 255]);
          assert.deepEqual(native.right, [255, 255, 255]);
          if (layout === "workspace") {
            assert.match(await session.evaluate('getComputedStyle(document.querySelector("[data-app-shell-frame]")).backgroundImage'),
              /linear-gradient/, "native mode restores the original frame tint");
            assert.equal(await session.evaluate('getComputedStyle(document.querySelector("[data-app-shell-surface-backing]")).backgroundColor'),
              "rgb(255, 255, 255)", "native mode restores the backing itself");
          }
          await session.evaluate(`window.__heigeCodexSkin.setTheme(${JSON.stringify(themeIds[0])})`);
          await removeSkin({ deps: { fetchRendererTargets: async () => [target] } });
          assert.deepEqual(await pixels(session), native, "CLI pause must restore the native pixels");
        });
      }
    }
    await t.test("offline: paint at root, finish on a stable surface and recover a replaced document", async () => {
      const frameId = frameTree.frame.id;
      const pageTarget = { ...target, url: "app://-/index.html" };
      const discover = async () => [pageTarget];
      // Closing a second DevTools client resets Chromium's emulated network
      // state. Keep a single test session for the entire offline interval.
      class OfflineSession {
        open() {}
        close() {}
        evaluate(...args) { return session.evaluate(...args); }
      }
      const deps = { Session: OfflineSession, fetchRendererTargets: discover, waitForRendererTargets: discover, stableMs: 20, pollMs: 20 };
      const setOffline = offline => session.send("Network.emulateNetworkConditions",
        { offline, latency: 0, downloadThroughput: -1, uploadThroughput: -1 });
      const shell = async (page) => {
        await session.send("Page.setDocumentContent", { frameId, html: fixture("layered", page) });
        await session.evaluate('window.testMain = document.querySelector("main"); window.testMain.remove()');
      };
      const showMain = () => session.evaluate('document.querySelector(".shell-backing").after(window.testMain)');
      const count = () => session.evaluate(`["base","style","menu"].map(s =>
        document.querySelectorAll("#heige-codex-skin-" + s).length)`);
      const load = id => loadTheme(fileURLToPath(new URL(`../themes/${id}`, import.meta.url)));
      await session.send("Network.enable");
      await setOffline(true);
      try {
        for (const id of themeIds) {
          const loadedTheme = await load(id);
          await shell("home");
          assert.equal(await session.evaluate("navigator.onLine"), false);
          assert.equal((await session.evaluate(status)).base, "eligible");
          assert.deepEqual(await count(), [0, 0, 0], "status must remain read-only");
          let visits = 0, early, earlyCount, colors;
          const result = await applySkin({ loadedTheme, deps: { ...deps, waitForRendererTargets: async () => {
            visits++;
            if (visits === 2) {
              early = await session.evaluate(status);
              earlyCount = await count();
              await session.evaluate(`(async () => {
                const img = new Image();
                img.src = getComputedStyle(document.documentElement).getPropertyValue("--heige-hero").trim().slice(5,-2);
                await img.decode();
              })()`);
              colors = await pixels(session);
            }
            if (visits === 3) await showMain();
            return discover();
          } } });
          assert.equal(early.base, "active");
          assert.equal(early.healthy, false);
          assert.deepEqual(earlyCount, [1, 0, 0]);
          assert.ok([colors.left, colors.right, colors.lowerLeft, colors.lowerRight].some(rgb => Math.min(...rgb) < 210), id);
          assert.equal(result.basePaints, 1);
          assert.equal(result.applied, 1);
          assert.deepEqual(await count(), [0, 1, 1]);
          const full = await session.evaluate(status);
          assert.equal(full.themeId, id);
          assert.equal(await session.evaluate("navigator.onLine"), false, id);
          assert.equal(full.healthy, true, JSON.stringify(full.healthIssues));
          assert.equal(full.heroDecode.status, "decoded");
          assert.equal(full.pageKind, "home");
          await removeSkin({ deps });
        }
        // Simulate a newly created document after the original cold-start
        // helper has exited. Base-only calls must be short and idempotent.
        const args = { loadedTheme: await load(themeIds[0]), targetId: target.id, deps };
        const base = () => applySkin({ ...args, baseOnly: true });
        await session.send("Page.setDocumentContent", { frameId, html: "<!doctype html><body></body>" });
        assert.equal((await base()).base, "waiting-root");
        assert.deepEqual(await count(), [0, 0, 0]);
        await shell("task");
        assert.equal((await base()).base, "active");
        await session.evaluate('window.currentBase=document.querySelector("#heige-codex-skin-base");void 0');
        assert.equal((await base()).base, "active");
        assert.equal(await session.evaluate('window.currentBase === document.querySelector("#heige-codex-skin-base")'), true);
        await removeSkin({ deps });
        assert.equal((await base()).base, null, "pause wins over a queued early paint");
        assert.deepEqual(await count(), [0, 0, 0]);
        await shell("task");
        assert.equal((await base()).base, "active");
        await showMain();
        assert.equal((await applySkin(args)).basePaints, 0);
        assert.deepEqual(await count(), [0, 1, 1]);
        const final = await session.evaluate(status);
        assert.equal(final.pageKind, "chat");
        assert.equal(final.healthy, true);
        assert.equal(await session.evaluate("navigator.onLine"), false);
        const offline = await pixels(session);
        await setOffline(false);
        assert.equal(await session.evaluate("navigator.onLine"), true);
        assertMatchesReference(await pixels(session), offline, "online transition");
        assert.equal((await session.evaluate(status)).healthy, true);
        assert.deepEqual(await count(), [0, 1, 1]);
        await removeSkin({ deps });
      } finally {
        await setOffline(false);
        await session.send("Network.disable");
      }
    });
    await t.test("a renamed solid plate can be repaired without modifying native inline styles", async () => {
      const id = themeIds[0];
      const theme = JSON.parse(await readFile(new URL(`../themes/${id}/theme.json`, import.meta.url), "utf8"));
      const heroPath = join(profile, "two-colors.png");
      await writeFile(heroPath, Buffer.from(hero.split(",")[1], "base64"));
      const repair = () => applySkin({ loadedTheme: { manifest: theme, heroPath }, targetId: target.id,
        deps: { stableMs: 0, waitForRendererTargets: async () => [{ ...target, url: "app://-/index.html" }] } });
      await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id, html: fixture("workspace", "task") });
      await session.evaluate(menu);
      await session.evaluate(`(() => {
        const plate = document.querySelector(".shell-backing");
        document.querySelector("main").before(plate);
        plate.removeAttribute("data-app-shell-surface-backing");
        plate.setAttribute("data-app-shell-underlay", "");
        plate.style.backgroundColor = "white";
      })()`);
      const before = await session.evaluate('document.querySelector(".shell-backing").outerHTML');
      const issue = await session.evaluate(status);
      assert.deepEqual(issue.healthIssues, ["background-occluded"]);
      assert.equal(issue.backgroundDiagnostic.layer, "renamed-workspace-backing");
      assert.equal(await session.evaluate('document.querySelector(".shell-backing").outerHTML'), before, "status is read-only");
      await repair();
      const restored = await session.evaluate(status);
      assert.equal(restored.healthy, true, JSON.stringify(restored.healthIssues));
      assertHeroVisible(await pixels(session));
      const nativeColor = 'getComputedStyle(document.querySelector(".shell-backing")).backgroundColor';
      await session.evaluate('window.__heigeCodexSkin.clearTheme()');
      assert.equal(await session.evaluate(nativeColor), "rgb(255, 255, 255)");
      await session.evaluate(`window.__heigeCodexSkin.setTheme(${JSON.stringify(id)})`);
      assertHeroVisible(await pixels(session));
      // A framework can recycle the original element into a real surface.
      await session.evaluate('document.querySelector(".shell-backing").setAttribute("role", "dialog")');
      assert.equal(await session.evaluate(nativeColor), "rgb(255, 255, 255)");
      assert.equal(await session.evaluate('document.querySelector("[data-heige-verified-backing]") !== null'), false);
      await session.evaluate('document.querySelector(".shell-backing").removeAttribute("role")');
      assert.equal(await session.evaluate('document.querySelector(".shell-backing").outerHTML'), before);
      // Captured Windows layout: sidebar between the plate and a contents-only
      // frame, another contents page, then a box with an 8px top inset on main.
      const sharedFrame = fixture("workspace", "task")
        .replace('data-app-shell-surface-backing="true"', 'data-app-shell-workspace-plate')
        .replace('<main data-app-shell-main-surface="default"></main>',
          '<div data-app-shell-shared-local-frame><div data-app-shell-page-surface><div class="content-box"><main data-app-shell-main-surface="default"></main></div></div></div>')
        .replace('</style>', `
          [data-app-shell-shared-local-frame],[data-app-shell-page-surface]:not([data-app-shell-frame]){display:contents}
          .content-box{position:absolute;inset:0 0 0 100px}
          .content-box main{top:8px;height:calc(100% - 8px);margin:0}
          .shell-backing::after{content:"";position:absolute;inset:0;pointer-events:none;box-shadow:inset 0 0 0 .5px #f09}
        </style>`);
      const shell = async (extraCss = "") => {
        await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id,
          html: sharedFrame.replace("</style>", extraCss + "</style>") });
        await session.evaluate(menu);
      };
      await shell();
      assert.equal((await session.evaluate(status)).backgroundDiagnostic?.layer, "renamed-workspace-backing");
      const decoration = 'getComputedStyle(document.querySelector(".shell-backing"), "::after").boxShadow';
      const rim = await session.evaluate(decoration);
      await repair();
      assertHeroVisible(await pixels(session));
      assert.equal((await session.evaluate(status)).healthy, true);
      assert.equal(await session.evaluate(decoration), rim);
      await session.evaluate(`(() => {
        const frame = document.querySelector("[data-app-shell-shared-local-frame]");
        const replacement = frame.firstElementChild.cloneNode(true);
        replacement.removeAttribute("data-app-shell-page-surface");
        frame.replaceChildren(replacement);
      })()`);
      assert.equal(await session.evaluate(nativeColor), "rgb(255, 255, 255)", "withdraw the rule on a replaced contents branch");
      assert.equal(await session.evaluate('document.querySelector("[data-heige-verified-backing]") !== null'), false);
      await shell();
      await repair();
      await removeSkin({ deps: { fetchRendererTargets: async () => [target] } });
      assert.equal(await session.evaluate(nativeColor), "rgb(255, 255, 255)");
      assert.equal(await session.evaluate('document.querySelector("[data-heige-verified-backing]") !== null'), false);
      for (const incompatible of [
        '.shell-backing::after{background:red}', '.shell-backing::after{box-shadow:inset 0 0 0 8px red}',
        '.content-box main{top:32px;height:calc(100% - 32px)}', 'aside{width:200px}',
        '[data-app-shell-shared-local-frame]{display:block}',
      ]) {
        await shell(incompatible);
        assert.notEqual((await session.evaluate(status)).backgroundDiagnostic?.layer, "renamed-workspace-backing", incompatible);
        await repair();
        assert.equal(await session.evaluate('document.querySelector("[data-heige-verified-backing]") !== null'), false, incompatible);
      }
      // Duplicate covering layers, altered geometry, content, CSS paint and
      // interactive/accessibility semantics all disqualify this repair.
      for (const alter of [
        'plate.before(plate.cloneNode())', 'plate.style.left = "90px"', 'plate.append(document.createTextNode("x"))',
        'plate.style.backgroundImage = "linear-gradient(red, blue)"', 'plate.style.pointerEvents = "auto"',
        'plate.setAttribute("aria-label", "busy")', 'plate.setAttribute("tabindex", "-1")',
        'plate.removeAttribute("aria-hidden")', 'plate.style.opacity = "0.9"',
        'plate.style.setProperty("background-color", "white", "important")',
        `document.head.append(Object.assign(document.createElement("style"), {textContent: ".shell-backing::before{content:'x'}"}))`,
      ]) {
        await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id, html: fixture("workspace", "task") });
        await session.evaluate(menu);
        await session.evaluate(`(() => {const plate = document.querySelector(".shell-backing"); document.querySelector("main").before(plate);
          plate.removeAttribute("data-app-shell-surface-backing"); ${alter}; })()`);
        const probe = await session.evaluate(status);
        assert.notEqual(probe.backgroundDiagnostic?.layer, "renamed-workspace-backing", alter);
        await repair();
        assert.equal(await session.evaluate('document.querySelector("[data-heige-verified-backing]") !== null'), false, alter);
      }
    });
    await t.test("After School matches the released soft background on the home and chat pages", async () => {
      const id = "madoka-after-school-2k";
      const asset = await readFile(new URL(`../themes/${id}/hero.webp`, import.meta.url));
      const url = `data:image/webp;base64,${asset.toString("base64")}`;
      const theme = JSON.parse(await readFile(new URL(`../themes/${id}/theme.json`, import.meta.url), "utf8"));
      const entry = { ...entries.find((item) => item.id === id), css: buildSkinCss({ theme, heroDataUrl: url }) };
      const apply = buildSkinMenuScript({ entries: [entry], activeId: id,
        styleId: "heige-codex-skin-style", menuId: "heige-codex-skin-menu" });
      for (const page of ["home", "task"]) {
        await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id, html: releasedAfterSchoolPage(page, url) });
        await session.evaluate(`(async()=>{const i=new Image(); i.src=${JSON.stringify(url)}; await i.decode()})()`);
        const released = await pixels(session);
        for (const layout of ["legacy", "workspace", "layered"]) {
          await session.send("Page.setDocumentContent", { frameId: frameTree.frame.id, html: fixture(layout, page, { contentsWrapper: true }) });
          await session.evaluate(apply);
          assertMatchesReference(await pixels(session), released, `After School release vs. ${layout} ${page}`);
        }
        const state = await session.evaluate(status);
        assert.equal(state.heroDecode.status, "decoded");
        assert.equal(state.healthy, true, JSON.stringify(state.healthIssues));
        let captures = 0;
        let afterCapture;
        class TestPageSession {
          open() {}
          close() {}
          evaluate(...args) { return session.evaluate(...args); }
          send(method) { throw new Error("Verification issued a CDP command: " + method); }
        }
        // Headless fixtures have no Windows foreground window. Only this
        // test reads an uncut compositor frame, never a real conversation.
        async function readMargins({ coords, stillValid }) {
          assert.ok(await stillValid());
          const [width, height, ...xy] = coords;
          const { data } = await session.send("Page.captureScreenshot", {
            format: "png", fromSurface: true, captureBeyondViewport: false,
          });
          const values = await session.evaluate(`(async () => {
            const image = new Image(); image.src = "data:image/png;base64,${data}"; await image.decode();
            const canvas = document.createElement("canvas");
            canvas.width = image.width; canvas.height = image.height;
            const ctx = canvas.getContext("2d", { willReadFrequently: true });
            ctx.drawImage(image, 0, 0);
            const xy = ${JSON.stringify(xy)}, pixels = [];
            for (let k = 0; k < xy.length; k += 2) {
              pixels.push([...ctx.getImageData(xy[k], xy[k+1], 1, 1).data].slice(0, 3));
            }
            return { width: image.width, height: image.height, pixels };
          })()`);
          assert.deepEqual([values.width, values.height], [width, height]);
          captures += values.pixels.length;
          if (afterCapture) await afterCapture();
          return values.pixels;
        }
        const request = { port: 9341, targetId: target.id, themeId: id, documentId: state.documentId,
          pageKind: page === "task" ? "chat" : "home" };
        const check = (overrides) => verifyVisual({ ...request, ...overrides }, { Session: TestPageSession, readMargins,
          discover: async () => [{ ...target, url: "app://-/index.html" }] });
        // The test browser is headless. Emulate focus only on this isolated blank page.
        if (!await session.evaluate("document.hasFocus()")) {
          assert.equal((await check()).reason, "window-inactive");
          assert.equal(captures, 0);
          await session.send("Emulation.setFocusEmulationEnabled", { enabled: true });
        }
        const pass = await check();
        assert.equal(pass.state, "passed", JSON.stringify(pass));
        assert.ok(captures >= 4 && captures <= 6);
        await session.evaluate(`(() => {
          const article = document.createElement("article");
          article.id = "sampled-content"; article.style.cssText = "position:absolute;inset:0;z-index:100";
          article.textContent = "Sample conversation text";
          document.querySelector("main").append(article);
        })()`);
        captures = 0;
        assert.equal((await check()).reason, "insufficient-margins", "a content area covers both margins");
        assert.equal(captures, 0, "conversation content must be excluded before any capture");
        await session.evaluate('document.getElementById("sampled-content").remove()');
        await session.evaluate('document.querySelector("main").style.setProperty("background","transparent","important")');
        assert.equal((await check()).state, "mismatch", page + " missing its main-area soft light");
        await session.evaluate('document.querySelector("#root").style.setProperty("background","var(--heige-hero) center 42% / cover no-repeat fixed","important")');
        assert.equal((await check()).state, "mismatch", page + " painting the bare WebP");
        await session.evaluate('document.querySelector("main").style.removeProperty("background"); document.querySelector("#root").style.removeProperty("background")');
        if (page === "task") {
          for (const deviceScaleFactor of [1.25, 2]) {
            await session.send("Emulation.setDeviceMetricsOverride", { width: 800, height: 400, deviceScaleFactor, mobile: false });
            const scaled = await check();
            assert.equal(scaled.state, "passed", "DPR " + deviceScaleFactor + " " + JSON.stringify(scaled));
          }
          const frame = 'document.querySelector("[data-app-shell-frame]").style';
          await session.evaluate(frame + '.setProperty("background-image", "linear-gradient(#ffffff80,#ffffff80)", "important")');
          const washed = await check();
          assert.equal(washed.state, "mismatch", "the compositor reveals an additional official frame wash");
          assert.ok(washed.samples >= 4);
          await session.evaluate(frame + '.setProperty("background-color", "white", "important")');
          const covered = await check();
          assert.equal(covered.state, "mismatch", "the compositor reveals an opaque frame");
          assert.ok(covered.samples >= 4);
          await session.evaluate(frame + '.cssText = ""');
          captures = 0;
          await session.evaluate('document.querySelector("#root").style.setProperty("background-position","center center","important")');
          assert.deepEqual(await check(), { state: "mismatch", reason: "hero-style-changed", samples: 0 });
          await session.evaluate('document.querySelector("#root").style.removeProperty("background-position")');
          assert.equal((await check({ pageKind: "home" })).state, "pending");
          assert.equal((await check({ documentId: state.documentId + 1 })).state, "pending");
          await session.evaluate('document.querySelector("[role=dialog]").setAttribute("aria-modal","true")');
          assert.equal((await check()).reason, "modal-open");
          assert.equal(captures, 0, "stale identity or a modal must suppress all capture");
          await session.evaluate('document.querySelector("[role=dialog]").removeAttribute("aria-modal")');
          afterCapture = () => session.evaluate('document.documentElement.dataset.heigeCodexSkinPaused="true"');
          assert.equal((await check()).reason, "target-changed-during-sample");
          await session.evaluate('delete document.documentElement.dataset.heigeCodexSkinPaused');
        }
      }
    });
  } finally {
    if (session) {
      await session.send("Browser.close").catch(() => {});
      session.close();
    }
    if (browser.pid && browser.exitCode === null && browser.signalCode === null) {
      // Browser.close can race the socket closing. Give our isolated child a
      // moment to exit before cleaning up its temporary profile.
      await Promise.race([exited, delay(1500, undefined, { ref: false })]);
      if (browser.exitCode === null && browser.signalCode === null) browser.kill();
    }
    await exited;
    await rm(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 150 });
  }
});
