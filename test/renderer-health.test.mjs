import assert from "node:assert/strict";
import test from "node:test";
import vm from "node:vm";

import { buildSkinStatusExpression } from "../src/injector.mjs";
import { buildSkinMenuScript } from "../src/skin-menu.mjs";

const heroUrl = "data:image/png;base64,AAAA";

function probeFixture(overrides = {}) {
  const html = { dataset: { heigeCodexSkin: "demo", ...overrides.dataset } };
  const root = { getBoundingClientRect: () => ({ width: 1000, height: 800 }) };
  const main = { getBoundingClientRect: () => ({ width: 1000, height: 800 }) };
  const hiddenMain = { getBoundingClientRect: () => ({ width: 0, height: 0 }) };
  const style = { get textContent() { return overrides.styleText ?? "#root { background: ... }"; } };
  const document = {
    documentElement: html,
    readyState: overrides.readyState ?? "complete",
    visibilityState: overrides.visibilityState ?? "visible",
    querySelectorAll: (selector) => selector.startsWith("#")
      ? Array.from({ length: selector.endsWith("style")
        ? overrides.styleCount ?? 1 : overrides.menuCount ?? 1 }, () => style)
      : overrides.noMain || (overrides.surfaceSelector && !selector.includes(overrides.surfaceSelector))
        ? [] : overrides.hiddenFirstMain ? [hiddenMain, main] : [main],
    querySelector: () => overrides.noMain ? null : main,
    getElementById: () => root,
  };
  const images = [];
  class Image {
    naturalWidth = overrides.emptyImage ? 0 : 3840;
    naturalHeight = 2160;
    complete = overrides.complete ?? true;
    constructor() { images.push(this); }
    decode() {
      if (overrides.decodeImpl) return overrides.decodeImpl(this);
      if (overrides.decode === "reject") return Promise.reject(overrides.error ?? new Error("bad image"));
      if (overrides.decode === "hang") return new Promise(() => {});
      if (overrides.decode === "load-error") {
        this.naturalWidth = 0;
        this.naturalHeight = 0;
        this.onerror?.();
        return new Promise(() => {});
      }
      return Promise.resolve();
    }
  }
  const context = vm.createContext({
    document, Image, setTimeout, clearTimeout,
    performance: { timeOrigin: overrides.documentId ?? 1234 },
    getComputedStyle: (node) => node === html
      ? { getPropertyValue: () => overrides.hero ?? `url("${heroUrl}")` }
      : node === root ? { backgroundImage: overrides.rootBackground ?? overrides.hero ?? `url("${heroUrl}")` }
        : { backgroundColor: overrides.mainBackground ?? "rgba(0, 0, 0, 0)" },
  });
  return { context, images, run: async () => JSON.parse(JSON.stringify(await vm.runInContext(
    buildSkinStatusExpression({ decodeTimeoutMs: overrides.decodeTimeoutMs ?? 8 }), context,
  ))) };
}

async function probe(overrides = {}) { return probeFixture(overrides).run(); }

test("health probe verifies the effective image and transparent content surface", async () => {
  const { heroDecode, ...health } = await probe();
  assert.deepEqual(health, {
    installed: true, menu: true, themeId: "demo", ready: true,
    healthy: true, paused: false, healthIssues: [], documentId: 1234, pageKind: "unknown",
  });
  assert.equal(heroDecode.status, "decoded");
  assert.equal(heroDecode.reason, null);
  assert.equal(heroDecode.naturalWidth, 3840);
  const covered = await probe({ mainBackground: "rgb(255, 255, 255)" });
  assert.equal(covered.healthy, false);
  assert.deepEqual(covered.healthIssues, ["main-surface-opaque"]);
  assert.equal((await probe({ mainBackground: "color(srgb 1 1 1 / 0.2)" })).healthy, true);
  const unused = await probe({ rootBackground: "none" });
  assert.deepEqual(unused.healthIssues, ["hero-style-not-applied"]);
});

test("health probe detects missing and duplicate style/menu nodes", async () => {
  for (const count of [0, 2]) {
    const result = await probe({ styleCount: count, menuCount: count });
    assert.equal(result.healthy, false);
    assert.ok(result.healthIssues.includes("style-missing-or-duplicated"));
    assert.ok(result.healthIssues.includes("menu-missing-or-duplicated"));
  }
});

function backingFixture({ known = true, nodeStyle = {}, workspaceStyle = {}, frameSurface, area, content = false, role, followed = false, ...options } = {}) {
  const fixture = probeFixture(options);
  const { document, getComputedStyle: existingStyle } = fixture.context;
  const main = document.querySelector("main");
  const root = document.getElementById("root");
  const rect = { left: 100, top: 10, right: 1000, bottom: 800, width: 900, height: 790 };
  const transparent = {
    visibility: "visible", opacity: "1", display: "block", position: "relative",
    zIndex: "auto", backgroundColor: "rgba(0, 0, 0, 0)", backgroundImage: "none",
  };
  const workspace = {
    parentElement: root, hasAttribute: (name) => name === "data-app-shell-workspace"
      || (name === "data-app-shell-frame" && frameSurface !== undefined),
    getAttribute: (name) => name === "data-app-shell-page-surface" ? frameSurface : null,
    getBoundingClientRect: () => rect,
  };
  const backing = {
    tagName: "DIV", childNodes: content ? [{}] : [], parentElement: workspace,
    getAttribute: (name) => known && name === "data-app-shell-surface-backing" ? "true" : null,
    hasAttribute: (name) => name === "role" && Boolean(role),
    getBoundingClientRect: () => area ?? rect,
  };
  main.parentElement = workspace;
  main.previousElementSibling = followed ? null : backing;
  main.getBoundingClientRect = () => rect;
  fixture.context.getComputedStyle = (node) => {
    if (node === backing) return { ...transparent, position: "absolute", pointerEvents: "none", backgroundColor: "white", ...nodeStyle };
    if (node === workspace) return { ...transparent, ...workspaceStyle };
    return existingStyle(node);
  };
  return fixture;
}

test("opaque sibling backing is detected independently of decoded hero and transparent main", async () => {
  const result = await backingFixture().run();
  assert.equal(result.heroDecode.status, "decoded");
  assert.deepEqual(result.healthIssues, ["background-occluded"]);
  assert.equal(result.backgroundDiagnostic.layer, "surface-backing");
  assert.equal(result.backgroundDiagnostic.coveragePercent, 100);
  assert.equal(result.backgroundDiagnostic.signature, "background-occluded:surface-backing:opaque-color");
  const clear = await backingFixture({ nodeStyle: { backgroundColor: "color(srgb 1 1 1 / 0)" } }).run();
  assert.equal(clear.healthy, true);
  assert.equal(clear.backgroundDiagnostic, undefined);
});

test("an unknown decorative backing is diagnostic only and omits DOM or image data", async () => {
  const unknown = await backingFixture({ known: false, nodeStyle: {
    backgroundColor: "transparent", backgroundImage: 'url("private-image-location")',
  } }).run();
  assert.deepEqual(unknown.healthIssues, ["background-layout-unknown"]);
  assert.equal(unknown.backgroundDiagnostic.paint, "image");
  assert.equal(JSON.stringify(unknown).includes("private-image-location"), false);
  const noBox = backingFixture();
  noBox.context.document.getElementById("root").getBoundingClientRect = () => ({ width: 0, height: 0 });
  const noRootPaint = await noBox.run();
  assert.deepEqual(noRootPaint.healthIssues, ["background-layout-unknown"]);
  assert.equal(noRootPaint.backgroundDiagnostic.layer, "root");
});

test("small, hidden and interactive panels do not count as theme backings", async () => {
  for (const settings of [
    { area: { left: 0, top: 10, right: 130, bottom: 800 } },
    { nodeStyle: { visibility: "hidden" } }, { nodeStyle: { opacity: "0" } },
    { workspaceStyle: { opacity: "0" } }, { workspaceStyle: { opacity: "0.5" } },
    { nodeStyle: { pointerEvents: "auto" } }, { known: false, role: "dialog" },
    { known: false, content: true }, { known: false, followed: true },
    { dataset: { heigeCodexSkinPaused: "true" } },
  ]) {
    assert.equal((await backingFixture(settings).run()).healthy, true, JSON.stringify(settings));
  }
});

test("background visibility distinguishes translucent frame gradients and uncertain painted ancestors", async () => {
  const transparentBacking = { backgroundColor: "transparent" };
  const translucent = "linear-gradient(90deg, color(srgb 1 1 1 / 0.5), rgba(255, 255, 255, 0.2) 100%)";
  for (const settings of [
    { nodeStyle: { ...transparentBacking, backgroundImage: translucent } },
    { nodeStyle: transparentBacking, workspaceStyle: { backgroundImage: translucent } },
  ]) {
    assert.equal((await backingFixture(settings).run()).healthy, true);
  }
  const opaque = "linear-gradient(rgb(255, 255, 255), rgb(25, 25, 25))";
  const result = await backingFixture({ nodeStyle: transparentBacking, workspaceStyle: { backgroundImage: opaque } }).run();
  assert.deepEqual(result.healthIssues, ["background-layout-unknown"]);
  assert.equal(result.backgroundDiagnostic.layer, "content-ancestor");
  assert.equal(result.backgroundDiagnostic.paint, "gradient");
});

test("the full workspace frame's uniform half-white tint is reported as a layout warning", async () => {
  const run = (image, frameSurface) => backingFixture({
    frameSurface, nodeStyle: { backgroundColor: "transparent" }, workspaceStyle: { backgroundImage: image },
  }).run();
  const white = "color(srgb 1 1 1 / 0.5)";
  const tint = `linear-gradient(${white}, ${white})`;
  for (const image of [tint, "linear-gradient(rgba(255, 255, 255, 0.5), rgba(255, 255, 255, 0.5))"]) {
    const washed = await run(image, "true");
    assert.equal(washed.heroDecode.status, "decoded");
    assert.deepEqual(washed.healthIssues, ["background-layout-unknown"]);
    assert.equal(washed.backgroundDiagnostic.paint, "white-frame-wash");
  }
  for (const [image, surface] of [[tint, undefined], [tint, "false"], ["none", "true"],
    [`linear-gradient(${white}, color(srgb 1 1 1 / 0.2))`, "true"]]) {
    assert.equal((await run(image, surface)).healthy, true);
  }
});

test("health probe distinguishes bounded waiting, load failure and decode failure", async () => {
  for (const [decode, issue, status, reason] of [
    ["reject", "hero-decode-failed", "failed", "decode-error"],
    ["hang", "hero-decode-timeout", "pending", "timeout"],
    ["load-error", "hero-load-failed", "failed", "load-error"],
  ]) {
    const result = await probe({ decode });
    assert.equal(result.healthy, false);
    assert.equal(result.ready, true, "image waiting must not change DOM readiness");
    assert.deepEqual(result.healthIssues, [issue]);
    assert.equal(result.heroDecode.status, status);
    assert.equal(result.heroDecode.reason, reason);
    assert.ok(result.heroDecode.elapsedMs >= 0);
  }
  assert.ok((await probe({ hero: "none" })).healthIssues.includes("hero-data-missing"));
  const empty = await probe({ emptyImage: true });
  assert.deepEqual(empty.healthIssues, ["hero-decode-failed"]);
  assert.equal(empty.heroDecode.reason, "empty-image");
  const rejectedEmpty = await probe({ emptyImage: true, decode: "reject" });
  assert.deepEqual(rejectedEmpty.healthIssues, ["hero-load-failed"], "completed broken images are a load failure even before onerror arrives");
});

test("pending decode is reused and late completion becomes healthy without reinjection", async () => {
  let finish;
  const fixture = probeFixture({ visibilityState: "hidden", decodeImpl: () => new Promise((resolve) => { finish = resolve; }) });
  const first = await fixture.run();
  const second = await fixture.run();
  assert.deepEqual(first.healthIssues, ["hero-decode-timeout"]);
  assert.equal(first.heroDecode.reused, false);
  assert.equal(second.heroDecode.reused, true);
  assert.equal(second.heroDecode.visibilityState, "hidden");
  assert.equal(fixture.images.length, 1);
  finish();
  const settled = await fixture.run();
  assert.equal(settled.healthy, true);
  assert.equal(settled.heroDecode.status, "decoded");
  const cached = await fixture.run();
  assert.equal(cached.healthy, true);
  assert.equal(cached.heroDecode.reused, true);
  assert.equal(fixture.images.length, 1);
});

test("decode rejection after timeout is observed, and a subsequent probe retries the resource", async () => {
  let reject;
  const overrides = { decodeImpl: () => new Promise((_, fail) => { reject = fail; }) };
  const fixture = probeFixture(overrides);
  assert.equal((await fixture.run()).heroDecode.status, "pending");
  reject(Object.assign(new Error("do not expose this image data"), { name: "EncodingError" }));
  await new Promise((resolve) => setImmediate(resolve));
  overrides.decodeImpl = () => Promise.resolve();
  const failed = await fixture.run();
  assert.deepEqual(failed.healthIssues, ["hero-decode-failed"]);
  assert.equal(failed.heroDecode.errorName, "EncodingError");
  assert.equal(failed.heroDecode.reused, true, "a late failure is reported before another probe starts");
  const retry = await fixture.run();
  assert.equal(retry.healthy, true);
  assert.equal(retry.heroDecode.reused, false);
  assert.equal(fixture.images.length, 2);
});

test("a new hero and document invalidate the cache without stale completion changing the current image", async () => {
  let finishOld;
  const overrides = { decodeImpl: () => new Promise((resolve) => { finishOld = resolve; }) };
  const fixture = probeFixture(overrides);
  assert.equal((await fixture.run()).heroDecode.status, "pending");
  overrides.hero = 'url("data:image/png;base64,BBBB")';
  overrides.decodeImpl = () => Promise.resolve();
  assert.equal((await fixture.run()).healthy, true);
  finishOld();
  const afterOld = await fixture.run();
  assert.equal(afterOld.healthy, true);
  assert.equal(afterOld.heroDecode.reused, true);
  assert.equal(fixture.images.length, 2);
  fixture.context.performance.timeOrigin = 9999;
  assert.equal((await fixture.run()).heroDecode.reused, false);
  fixture.context.document = { ...fixture.context.document };
  assert.equal((await fixture.run()).heroDecode.reused, false);
  assert.equal(fixture.images.length, 4);
});

test("theme, source and pause changes during decode cannot validate the old snapshot", async () => {
  for (const change of ["theme-and-hero", "theme", "hero", "pause", "native"]) {
    let finish;
    const overrides = { decodeTimeoutMs: 1000, decodeImpl: () => new Promise((resolve) => { finish = resolve; }) };
    const fixture = probeFixture(overrides);
    const pending = fixture.run();
    await new Promise((resolve) => setImmediate(resolve));
    const dataset = fixture.context.document.documentElement.dataset;
    if (change.includes("theme")) dataset.heigeCodexSkin = "second";
    if (change.includes("hero")) overrides.hero = 'url("data:image/png;base64,BBBB")';
    if (change === "pause") dataset.heigeCodexSkinPaused = "true";
    if (change === "native") { delete dataset.heigeCodexSkin; overrides.styleText = ""; }
    finish();
    const result = await pending;
    assert.equal(result.healthy, false, change);
    assert.equal(result.ready, false, change);
    assert.equal(result.themeId, dataset.heigeCodexSkin ?? null, "report the current selection");
    assert.equal(result.paused, change === "pause" || change === "native", change);
    assert.equal(result.heroDecode, null, "old decode must not be attributed to a new selection");
    assert.deepEqual(result.healthIssues, ["main-not-ready"], change);
    if (change === "theme-and-hero") {
      overrides.decodeImpl = () => Promise.resolve();
      const current = await fixture.run();
      assert.equal(current.healthy, true);
      assert.equal(current.themeId, "second");
      assert.equal(current.heroDecode.reused, false);
      assert.equal(fixture.images.length, 2);
    }
  }
});

test("structure and effective root background are checked again after decode", async () => {
  for (const [mutation, issue] of [
    [{ menuCount: 0 }, "menu-missing-or-duplicated"],
    [{ styleCount: 2 }, "style-missing-or-duplicated"],
    [{ styleText: "" }, "style-missing-or-duplicated"],
    [{ rootBackground: "none" }, "hero-style-not-applied"],
    [{ mainBackground: "rgb(255, 255, 255)" }, "main-surface-opaque"],
    [{ noMain: true }, "main-not-ready"],
  ]) {
    let finish;
    const overrides = { decodeTimeoutMs: 1000, decodeImpl: () => new Promise((resolve) => { finish = resolve; }) };
    const fixture = probeFixture(overrides);
    const pending = fixture.run();
    await new Promise((resolve) => setImmediate(resolve));
    Object.assign(overrides, mutation);
    finish();
    const result = await pending;
    assert.equal(result.healthy, false, issue);
    assert.equal(result.ready, issue !== "main-not-ready", issue);
    assert.deepEqual(result.healthIssues, [issue]);
  }
  let finish;
  const fixture = probeFixture({ decodeTimeoutMs: 1000, decodeImpl: () => new Promise((resolve) => { finish = resolve; }) });
  const pending = fixture.run();
  await new Promise((resolve) => setImmediate(resolve));
  fixture.context.document.getElementById = () => ({});
  finish();
  const replacedRoot = await pending;
  assert.equal(replacedRoot.healthy, false);
  assert.equal(replacedRoot.ready, false);
  assert.deepEqual(replacedRoot.healthIssues, ["main-not-ready"]);
});

test("decode diagnostics omit image data and arbitrary exception text or names", async () => {
  const secret = "data:image/png;base64,private";
  const result = await probe({ decode: "reject", error: Object.assign(new Error(secret), { name: secret }) });
  assert.equal(result.heroDecode.errorName, "Error");
  assert.equal(JSON.stringify(result).includes(secret), false);
  assert.equal(JSON.stringify(result).includes(heroUrl), false);
});

test("structural damage remains actionable while image decoding is pending", async () => {
  const result = await probe({ decode: "hang", menuCount: 0 });
  assert.deepEqual(result.healthIssues, ["menu-missing-or-duplicated", "hero-decode-timeout"]);
  assert.equal(result.healthy, false);
  assert.equal(result.ready, true);
});

test("loading or non-main pages are not repair-ready", async () => {
  for (const override of [{ noMain: true }, { readyState: "loading" }]) {
    const result = await probe(override);
    assert.equal(result.ready, false);
    assert.deepEqual(result.healthIssues, ["main-not-ready"]);
  }
});

test("hidden history surfaces do not hide a later active main from the probe", async () => {
  const result = await probe({ hiddenFirstMain: true });
  assert.equal(result.ready, true);
  assert.equal(result.healthy, true);
  assert.deepEqual(result.healthIssues, []);
});

test("health probe supports semantic, CSS-module and legacy main surfaces", async () => {
  for (const surfaceSelector of [
    "main[data-app-shell-main-surface]", 'main[class*="MainContentSurface"]',
    'main[data-heige-role="main-surface"]', "main.main-surface", ".browser-main-surface",
  ]) {
    const result = await probe({ surfaceSelector, hiddenFirstMain: true });
    assert.equal(result.ready, true, surfaceSelector);
    assert.equal(result.healthy, true, surfaceSelector);
  }
});

test("document identity changes even when a renderer target is reused", async () => {
  const first = await probe({ documentId: 1000 });
  const reloaded = await probe({ documentId: 2000 });
  assert.equal(first.documentId, 1000);
  assert.equal(reloaded.documentId, 2000);
  assert.equal(first.themeId, reloaded.themeId);
  assert.equal(first.healthy, reloaded.healthy);
});

test("explicit pause and legacy native selection are respected without requiring images", async () => {
  const explicit = await probe({
    dataset: { heigeCodexSkin: undefined, heigeCodexSkinPaused: "true" },
    styleCount: 0, menuCount: 0, hero: "none", mainBackground: "rgb(255, 255, 255)",
  });
  assert.equal(explicit.paused, true);
  assert.equal(explicit.healthy, true);
  assert.deepEqual(explicit.healthIssues, []);
  const legacy = await probe({ dataset: { heigeCodexSkin: undefined }, styleText: "", hero: "none" });
  assert.equal(legacy.paused, true);
  assert.equal(legacy.healthy, true);
});

function menuDocument() {
  const nodes = [];
  class Element {
    constructor(tag) {
      this.tagName = tag;
      this.children = [];
      this.dataset = {};
      this.style = { removeProperty() {}, setProperty() {} };
      nodes.push(this);
    }
    appendChild(node) { node.parentElement = this; this.children.push(node); return node; }
    append(...children) { for (const node of children) this.appendChild(node); }
    insertBefore(node, before) {
      node.parentElement = this;
      this.children.splice(this.children.indexOf(before), 0, node);
    }
    remove() {
      if (this.parentElement) this.parentElement.children.splice(this.parentElement.children.indexOf(this), 1);
      this.parentElement = null;
    }
    get firstChild() { return this.children[0]; }
    getBoundingClientRect() { return { width: 1000, height: 800 }; }
    querySelector(selector) { return selector === "span + span" ? this.children[1] : null; }
    addEventListener() {}
  }
  return {
    readyState: "complete",
    documentElement: new Element("html"),
    head: new Element("head"), body: new Element("body"),
    createElement: (tag) => new Element(tag),
    getElementById: (id) => nodes.find((node) => node.id === id && node.parentElement),
    querySelectorAll: (selector) => nodes.filter((node) => node.parentElement && (
      selector.startsWith("#") ? node.id === selector.slice(1)
        : selector.startsWith("main[") && node.tagName === "main"
    )),
  };
}

test("reinjection removes duplicate style/menu nodes and restores healthy status", async () => {
  const document = menuDocument();
  const styleId = "heige-codex-skin-style";
  const menuId = "heige-codex-skin-menu";
  const main = document.createElement("main");
  const appRoot = document.createElement("div");
  appRoot.id = "root";
  document.body.append(appRoot);
  appRoot.append(main);
  document.documentElement.dataset.heigeCodexSkin = "demo";
  for (let index = 0; index < 3; index += 1) {
    const style = document.createElement("style");
    style.id = styleId;
    style.textContent = "stale theme";
    document.head.append(style);
  }
  const firstStyle = document.getElementById(styleId);
  for (let index = 0; index < 4; index += 1) {
    const menu = document.createElement("div");
    menu.id = menuId;
    document.body.append(menu);
  }
  const unrelated = document.createElement("style");
  unrelated.id = "app-owned-style";
  document.head.append(unrelated);
  let destroys = 0;
  const context = vm.createContext({
    document,
    window: { __heigeCodexSkin: { destroy() {
      destroys += 1;
      document.getElementById(menuId)?.remove();
    } } },
    localStorage: { getItem: () => null },
    performance: { timeOrigin: 1234 },
    Image: class { naturalWidth = 3840; naturalHeight = 2160; decode() { return Promise.resolve(); } },
    setTimeout, clearTimeout, setInterval, clearInterval,
    getComputedStyle: (node) => node === document.documentElement
      ? { getPropertyValue: () => `url("${heroUrl}")` }
      : node === appRoot ? { backgroundImage: `url("${heroUrl}")` }
        : { backgroundColor: "rgba(0, 0, 0, 0)" },
  });
  const statusExpression = buildSkinStatusExpression();
  const before = await vm.runInContext(statusExpression, context);
  assert.equal(before.healthy, false);
  assert.ok(before.healthIssues.includes("style-missing-or-duplicated"));
  assert.ok(before.healthIssues.includes("menu-missing-or-duplicated"));
  const script = buildSkinMenuScript({
    styleId, menuId, activeId: "demo",
    entries: [{ id: "demo", css: `#root { background-image: url("${heroUrl}") }` }],
  });
  vm.runInContext(script, context);
  assert.equal(destroys, 1, "existing cleanup callback must still run");
  assert.equal(document.querySelectorAll("#" + styleId).length, 1);
  assert.equal(document.querySelectorAll("#" + menuId).length, 1);
  assert.equal(document.getElementById(styleId), firstStyle, "retain the original style node");
  assert.match(firstStyle.textContent, /background-image/);
  assert.equal(document.getElementById(unrelated.id), unrelated);
  assert.equal((await vm.runInContext(statusExpression, context)).healthy, true);
  vm.runInContext(script, context);
  assert.equal(document.querySelectorAll("#" + styleId).length, 1);
  assert.equal(document.querySelectorAll("#" + menuId).length, 1);
  assert.equal((await vm.runInContext(statusExpression, context)).healthy, true);
  context.window.__heigeCodexSkin.destroy();
});

test("native selection pauses the watchdog and choosing another or custom theme resumes it", () => {
  const document = menuDocument();
  const context = vm.createContext({ document, window: {},
    localStorage: { getItem: () => null, removeItem() {} },
    setInterval, clearInterval,
  });
  vm.runInContext(buildSkinMenuScript({
    styleId: "heige-codex-skin-style", menuId: "heige-codex-skin-menu", activeId: "one",
    entries: [{ id: "one", css: "#root {color:red}" }, { id: "two", css: "#root {color:blue}" }],
  }), context);
  const api = context.window.__heigeCodexSkin;
  api.clearTheme();
  assert.equal(document.documentElement.dataset.heigeCodexSkinPaused, "true");
  assert.equal(document.documentElement.dataset.heigeCodexSkin, undefined);
  api.setTheme("two");
  assert.equal(document.documentElement.dataset.heigeCodexSkinPaused, undefined);
  assert.equal(document.documentElement.dataset.heigeCodexSkin, "two");
  api.clearTheme();
  api.applyCustomTheme({ name: "Custom", dataUrl: heroUrl, colors: {
    accent: "#123456", secondary: "#654321", surface: "#ffffff", text: "#000000",
  } });
  assert.equal(document.documentElement.dataset.heigeCodexSkinPaused, undefined);
  assert.equal(document.documentElement.dataset.heigeCodexSkin, "custom-upload");
  api.destroy();
});
