import { readFile } from "node:fs/promises";
import { extname } from "node:path";

import { CdpSession, fetchRendererTargets, waitForRendererTargets } from "./cdp-client.mjs";
import { buildBaseCss, buildSkinCss, SHELL_BACKING } from "./skin-css.mjs";
import { buildSkinMenuScript, CSS_SENTINELS, CUSTOM_THEME_ID } from "./skin-menu.mjs";

const STYLE_ID = "heige-codex-skin-style";
const MENU_ID = "heige-codex-skin-menu";
const BASE_ID = "heige-codex-skin-base";
const BACKDROP_EXPRESSION = `((root, main, find) => (${inspectBackdrop.toString()})(root, main, find, ${JSON.stringify(SHELL_BACKING)}))`;
const MIME = {
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".svg": "image/svg+xml",
};
// Auxiliary windows share the app:// origin but must not count as a healthy
// main window or receive theme repairs intended for a different task window.
export function isMainTarget(target) {
  try {
    const url = new URL(target.url);
    const route = new URL(url.searchParams.get("initialRoute") || "/", "https://route.invalid");
    return url.protocol === "app:" && url.pathname === "/index.html"
      && !["/avatar-overlay", "/detached-window"].includes(route.pathname.replace(/\/$/, ""));
  } catch {
    return false;
  }
}

export function findActiveMain() {
  return [...document.querySelectorAll('main[data-app-shell-main-surface], main[data-heige-role="main-surface"], main[class*="MainContentSurface"], main.main-surface, .browser-main-surface')].find((node) => {
    const bounds = node.getBoundingClientRect();
    if (bounds.width <= 0 || bounds.height <= 0 || node.closest?.('[hidden], [aria-hidden="true"]')) return false;
    if (node.checkVisibility && !node.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    const style = getComputedStyle(node);
    return style.display !== "none"
      && style.visibility !== "hidden" && style.visibility !== "collapse";
  });
}

// Keep status read-only. Both the early writer and the watcher recheck the
// same eligibility conditions, including native mode and an existing menu.
function baseState(styleId, menuId, baseId) {
  const html = document.documentElement;
  if (!html || html.dataset.heigeCodexSkinPaused === "true" || html.dataset.heigeCodexSkin
    || document.getElementById(styleId) || document.getElementById(menuId)) return null;
  if (!document.head || !document.getElementById("root")) return "waiting-root";
  const base = document.getElementById(baseId);
  return base?.sheet && !base.sheet.disabled && base.firstChild?.length ? "active" : "eligible";
}

const BASE_STATE = `(() => (${baseState.toString()})(${JSON.stringify(STYLE_ID)}, ${JSON.stringify(MENU_ID)}, ${JSON.stringify(BASE_ID)}))`;
const READINESS_EXPRESSION = `(() => {
  const main = (${findActiveMain.toString()})();
  const rect = main?.getBoundingClientRect();
  return {
    ready: document.readyState !== "loading" && Boolean(document.getElementById("root"))
      && Boolean(rect && rect.width > 0 && rect.height > 0),
    documentId: performance.timeOrigin,
    currentTheme: document.documentElement?.dataset.heigeCodexSkin ?? null,
    base: ${BASE_STATE}()
  };
})()`;

async function waitForMainTargets(wait, port, {
  Session, targetId, paintBase, timeoutMs = 30_000, maxWaitMs = timeoutMs, pollMs = 400, stableMs = 1200,
} = {}) {
  const started = Date.now();
  const limit = started + maxWaitMs;
  let deadline = started + timeoutMs;
  let sawMain = false;
  let signature = null;
  let stableSince = 0;
  const attempted = new Set();
  const painted = new Set();
  let lastError = "main renderer is not ready";
  while (true) {
    const remainingMs = Math.max(1, deadline - Date.now());
    let waitingWithBase = false;
    try {
      const targets = (await wait(port, { timeoutMs: remainingMs }))
        .filter((target) => isMainTarget(target) && (!targetId || target.id === targetId));
      if (targets.length) sawMain = true;
      const readiness = await evaluateTargets(targets, READINESS_EXPRESSION, Session, { deadline });
      for (const [i, state] of readiness.entries()) {
        const key = targets[i].id + ":" + state?.documentId;
        if (!state) continue;
        state.startedWithBase = state.base === "active" || painted.has(key);
        if (state.base !== "eligible" || attempted.has(key)) continue;
        // A failed or replaced renderer must not receive hundreds of image
        // payloads in the cold-start loop. The watcher can retry separately.
        attempted.add(key);
        const result = await paintBase(targets[i], state.documentId, deadline);
        if (result === "active") {
          painted.add(key);
          state.startedWithBase = true;
          state.base = result;
        }
      }
      const pending = readiness.filter(value => !value?.ready);
      waitingWithBase = pending.length > 0 && pending.every(value => value?.base === "active");
      if (targets.length > 0 && readiness.every((value) => value?.ready)) {
        const nextSignature = targets.map((target, index) => `${target.id}:${readiness[index].documentId}`).sort().join("|");
        if (signature !== nextSignature) {
          signature = nextSignature;
          stableSince = Date.now();
        }
        if (Date.now() <= deadline && Date.now() - stableSince >= stableMs) {
          return { targets, readiness, basePaints: painted.size };
        }
        lastError = "main renderer has not settled";
      } else {
        signature = null;
        lastError = targetId ? `main renderer ${targetId} is missing or not ready` : "main renderer is not ready";
      }
    } catch (error) {
      signature = null;
      lastError = error.message;
    }
    if (Date.now() + pollMs >= deadline) {
      // Extend only a cold start with evidence of a real main renderer in
      // this interval. Never retry the injection or extend a targeted repair.
      if (targetId || !sawMain || deadline >= limit || Date.now() >= limit) {
        if (waitingWithBase) throw new Error("probe=base-active waiting for main surface");
        throw new Error(`等待稳定的 Codex 主窗口 renderer 超时：${lastError} (waited=${Date.now() - started}ms)`);
      }
      deadline = Math.min(limit, deadline + timeoutMs);
      sawMain = false;
    }
    await new Promise((resolve) => setTimeout(resolve, pollMs));
  }
}

async function evaluateTargets(targets, expression, Session, { deadline, onStage, evaluateMs = 5000 } = {}) {
  const values = [];
  for (const target of targets) {
    const remainingTimeout = (cap = 5000) => {
      if (deadline === undefined) return cap;
      const remaining = deadline - Date.now();
      if (remaining <= 0) throw new Error("renderer deadline exceeded");
      return Math.min(cap, remaining);
    };
    onStage?.("connect");
    const session = new Session(target.webSocketDebuggerUrl, {
      connectTimeoutMs: remainingTimeout(), commandTimeoutMs: remainingTimeout(),
    });
    try {
      await session.open();
      onStage?.("evaluate");
      values.push(await session.evaluate(expression, { timeoutMs: remainingTimeout(evaluateMs) }));
    } finally {
      session.close();
    }
  }
  return values;
}

async function assetDataUrl(path, field) {
  if (!path) return null;
  const mime = MIME[extname(path).toLowerCase()];
  if (!mime) throw new Error(`不支持的 ${field} 图片类型`);
  const bytes = await readFile(path);
  return `data:${mime};base64,${bytes.toString("base64")}`;
}

async function themeEntry(loadedTheme, cachedHero) {
  const heroDataUrl = cachedHero ?? await assetDataUrl(loadedTheme.heroPath, "hero");
  const logoDataUrl = await assetDataUrl(loadedTheme.logoPath, "logo");
  const polaroidDataUrl = await assetDataUrl(loadedTheme.polaroidPath, "polaroid");
  const decorationAssets = loadedTheme.decorationPaths
    ? Object.fromEntries(
      await Promise.all(
        Object.entries(loadedTheme.decorationPaths).map(async ([key, path]) => [
          key,
          await assetDataUrl(path, `decorations.${key}`),
        ]),
      ),
    )
    : null;
  return {
    id: loadedTheme.manifest.id,
    name: loadedTheme.manifest.name,
    accent: loadedTheme.manifest.colors?.accent,
    css: buildSkinCss({ theme: loadedTheme.manifest, heroDataUrl, logoDataUrl, polaroidDataUrl }),
    decorations: decorationAssets
      ? { preset: loadedTheme.manifest.decorations.preset, assets: decorationAssets }
      : null,
  };
}

// Only the selected local wallpaper is sent before the app has a main surface.
// Ignore stale responses during navigation and never replace a user's choice.
function mountBase(getState, id, expectedDocument, css, customTemplate, tokens) {
  if (performance.timeOrigin !== expectedDocument) return "replaced";
  const state = getState();
  if (state !== "eligible") return state;
  if (customTemplate) {
    try {
      const saved = JSON.parse(localStorage.getItem("heigeCodexCustomTheme"));
      const keys = ["accent", "secondary", "surface", "text"];
      if (/^data:image\/(?:png|jpeg|webp);base64,[a-z0-9+/=]+$/i.test(saved?.dataUrl)
        && keys.every(k => /^#[0-9a-f]{3,8}$/i.test(saved.colors?.[k]))) {
        css = customTemplate.replace(tokens.hero, saved.dataUrl);
        for (const k of keys) css = css.replaceAll(tokens[k], saved.colors[k]);
      }
    } catch { /* The bundled fallback remains available without storage. */ }
  }
  const style = document.getElementById(id) ?? document.createElement("style");
  style.id = id;
  style.textContent = css;
  if (!style.isConnected) document.head.appendChild(style);
  if (style.sheet) style.sheet.disabled = false;
  return getState();
}

export async function applySkin({ loadedTheme, themes, activeThemeId, targetId, port, baseOnly = false, deps = {} }) {
  const wait = deps.waitForRendererTargets ?? waitForRendererTargets;
  const Session = deps.Session ?? CdpSession;
  const menuThemes = themes?.length ? themes : [loadedTheme];
  const fallbackId = loadedTheme.manifest.id;
  const themeId = activeThemeId ?? fallbackId;
  const hero = await assetDataUrl(loadedTheme.heroPath, "hero");
  const baseCss = buildBaseCss({ theme: loadedTheme.manifest, heroDataUrl: hero });
  const customBase = themeId === CUSTOM_THEME_ID
    ? buildBaseCss({ theme: { colors: CSS_SENTINELS }, heroDataUrl: CSS_SENTINELS.hero }) : null;
  const paintBase = async (target, documentId, deadline) => {
    const args = [BASE_ID, documentId, baseCss, customBase, CSS_SENTINELS];
    const expression = `(${mountBase.toString()})(${BASE_STATE}, ...${JSON.stringify(args)})`;
    const [state] = await evaluateTargets([target], expression, Session, { deadline });
    return state;
  };
  if (baseOnly) {
    if (!targetId) throw new Error("Base paint requires a main target");
    const fetchTargets = deps.fetchRendererTargets ?? fetchRendererTargets;
    const deadline = Date.now() + 10_000;
    const target = (await fetchTargets(port, { timeoutMs: 4000 })).find(t => t.id === targetId && isMainTarget(t));
    if (!target) return { base: "replaced", targetId };
    const [snapshot] = await evaluateTargets([target], READINESS_EXPRESSION, Session, { deadline });
    const base = snapshot.base === "eligible" ? await paintBase(target, snapshot.documentId, deadline) : snapshot.base;
    return { base, targetId };
  }
  const started = Date.now();
  const { targets, readiness, basePaints } = await waitForMainTargets(wait, port, {
    Session, targetId, paintBase,
    timeoutMs: deps.waitTimeoutMs ?? 30_000,
    maxWaitMs: deps.maxWaitMs ?? deps.waitTimeoutMs ?? 90_000,
    pollMs: deps.pollMs ?? 400,
    stableMs: deps.stableMs ?? 1200,
  });
  const readinessMs = Date.now() - started;
  const entries = [];
  for (const theme of menuThemes) entries.push(await themeEntry(theme, theme === loadedTheme ? hero : null));
  // 自定义上传主题的客户端 CSS 模板：哨兵值占位，页面内替换，和内置主题同一套模板
  const cssTemplate = buildSkinCss({
    theme: {
      id: CSS_SENTINELS.id,
      name: "custom",
      colors: {
        accent: CSS_SENTINELS.accent,
        secondary: CSS_SENTINELS.secondary,
        surface: CSS_SENTINELS.surface,
        text: CSS_SENTINELS.text,
      },
      copy: null,
    },
    heroDataUrl: CSS_SENTINELS.hero,
  });
  const menuScript = buildSkinMenuScript({
    entries,
    activeId: themeId,
    fallbackId,
    styleId: STYLE_ID,
    menuId: MENU_ID,
    cssTemplate,
  });
  const expression = `((expectedDocument, fromBase, expectedTheme) => {
    if (performance.timeOrigin !== expectedDocument || !(${findActiveMain.toString()})()
      || !document.getElementById("root") || document.readyState === "loading") return false;
    if (fromBase && !${BASE_STATE}()) return false;
    if (${Boolean(targetId)} && (document.documentElement.dataset.heigeCodexSkinPaused === "true"
      || (document.documentElement.dataset.heigeCodexSkin ?? null) !== expectedTheme)) return false;
    const hadTheme = Boolean(document.documentElement.dataset.heigeCodexSkin);
    const result = ${menuScript};
    document.getElementById(${JSON.stringify(BASE_ID)})?.remove();
    if (hadTheme) (${installBackingRepair.toString()})(${findActiveMain.toString()}, ${findRenamedBacking.toString()}, ${BACKDROP_EXPRESSION});
    return result;
  })`;
  for (const [index, target] of targets.entries()) {
    const snapshot = readiness[index];
    const call = `${expression}(...${JSON.stringify([snapshot.documentId, !!snapshot.startedWithBase, snapshot.currentTheme])})`;
    const [applied] = await evaluateTargets([target], call, Session);
    if (applied === false) throw new Error("Main document or theme selection changed before full apply");
  }
  return { applied: targets.length, themeId, menuThemes: entries.map(({ id }) => id), targets: targets.map(({ id }) => id), readinessMs, basePaints };
}

export async function removeSkin({ port, deps = {} }) {
  const fetchTargets = deps.fetchRendererTargets ?? fetchRendererTargets;
  const Session = deps.Session ?? CdpSession;
  const expression = `(() => {
    window.__heigeCodexSkin?.destroy?.();
    document.getElementById(${JSON.stringify(BASE_ID)})?.remove();
    document.getElementById(${JSON.stringify(STYLE_ID)})?.remove();
    document.getElementById(${JSON.stringify(MENU_ID)})?.remove();
    delete document.documentElement.dataset.heigeCodexSkin;
    document.documentElement.dataset.heigeCodexSkinPaused = "true";
    delete window.__heigeCodexSkin;
    return true;
  })()`;
  const targets = await fetchTargets(port);
  const values = await evaluateTargets(targets, expression, Session);
  return { removed: values.length };
}

// Only these bounded labels may be copied into the watcher log. Raw CDP
// exceptions can contain application URLs, page text or script fragments.
function probeFailure(stage, error) {
  const message = String(error?.message ?? "");
  let code = "failed";
  if (/timed? out|timeout|deadline exceeded/i.test(message)) code = "timeout";
  else if (/ECONNREFUSED/i.test(message)) code = "refused";
  else if (/ECONNRESET|closed|disconnected/i.test(message)) code = "disconnected";
  else if (/context.*destroyed|target.*(?:gone|replaced)|replacement/i.test(message)) code = "replaced";
  else if (/malformed|invalid json/i.test(message)) code = "invalid-response";
  return stage + "-" + code;
}

export async function skinStatus({ port, deps = {} }) {
  const fetchTargets = deps.fetchRendererTargets ?? fetchRendererTargets;
  const Session = deps.Session ?? CdpSession;
  const expression = buildSkinStatusExpression({ decodeTimeoutMs: deps.decodeTimeoutMs ?? 1500 });
  const started = Date.now();
  const deadline = started + 12_000;
  let targets;
  try {
    targets = (await fetchTargets(port, { timeoutMs: 5000 })).filter(isMainTarget);
  } catch (error) {
    throw new Error("probe=" + probeFailure("discovery", error) + " elapsedMs=" + (Date.now() - started), { cause: error });
  }
  return Promise.all(targets.map(async (target) => {
    let stage = "connect";
    try {
      const [value] = await evaluateTargets([target], expression, Session, {
        deadline, evaluateMs: 9000, onStage: (name) => { stage = name; },
      });
      return { ...value, targetId: target.id, url: target.url };
    } catch (error) {
      // Renderer replacement during startup is not a failure of every window.
      return {
        targetId: target.id, url: target.url, documentId: null, installed: false, menu: false,
        themeId: null, ready: false, healthy: false, paused: false,
        healthIssues: ["target-unavailable"], error: error.message,
        probeFailure: probeFailure(stage, error), probeElapsedMs: Date.now() - started,
      };
    }
  }));
}

// Keep the probe self-contained so CDP and DOM fixtures execute identical code.
export function buildSkinStatusExpression({ decodeTimeoutMs = 1500 } = {}) {
  return `(${inspectSkinDocument.toString()})(${JSON.stringify(STYLE_ID)}, ${JSON.stringify(MENU_ID)}, ${JSON.stringify(decodeTimeoutMs)}, ${findActiveMain.toString()}, ${BACKDROP_EXPRESSION}, ${findRenamedBacking.toString()}, ${BASE_STATE})`;
}

// Recognize one plate in the direct-main or shared-frame workspace, without
// requiring the old backing selector. Unknown structures remain diagnostic only.
function findRenamedBacking(main, ownedMarker) {
  if (!main?.matches?.("main[data-app-shell-main-surface]")) return null;
  const wrapper = main.parentElement;
  const page = wrapper?.parentElement;
  const frame = page?.parentElement;
  let branch = main;
  if (!wrapper.hasAttribute("data-app-shell-workspace")) {
    if (wrapper.tagName !== "DIV" || !page?.matches("div[data-app-shell-page-surface]") || getComputedStyle(page).display !== "contents"
      || !frame?.matches("div[data-app-shell-shared-local-frame]") || getComputedStyle(frame).display !== "contents") return null;
    branch = frame;
  }
  const workspace = branch.parentElement;
  if (!workspace?.hasAttribute("data-app-shell-workspace")
    || workspace.children.length > 32 || !document.getElementById("root")?.contains(workspace)
    || workspace.closest('dialog, [role="dialog"], [popover], [inert]')) return null;
  const content = branch === main ? main : wrapper;
  const rect = content.getBoundingClientRect();
  if (branch !== main) {
    const inner = main.getBoundingClientRect();
    if (Math.abs(inner.left - rect.left) > 1 || Math.abs(inner.right - rect.right) > 1
      || Math.abs(inner.bottom - rect.bottom) > 1 || inner.top < rect.top - 1 || inner.top > rect.top + 12) return null;
  }
  let node = branch.previousElementSibling;
  if (branch !== main && node?.tagName === "ASIDE") {
    const sidebar = node.getBoundingClientRect();
    if (sidebar.right > rect.left + 1 && sidebar.left < rect.right - 1) return null;
    node = node.previousElementSibling;
  }
  if (!node || node.tagName !== "DIV" || node.getAttribute("aria-hidden") !== "true" || node.childNodes.length
    || node.shadowRoot || node.hasAttribute("data-app-shell-surface-backing")) return null;
  const marker = "data-heige-verified-backing";
  if (!node.getAttributeNames().every(name => ["class", "style", "aria-hidden"].includes(name)
    || /^data-app-shell-(?:[a-z][a-z0-9]*-)*(?:underlay|background|plate|backing)$/.test(name)
    || (name === marker && ownedMarker && node.getAttribute(name) === ownedMarker))) return null;
  const style = getComputedStyle(node);
  if (style.position !== "absolute" || style.pointerEvents !== "none" || style.visibility !== "visible"
    || !node.checkVisibility?.({ opacityProperty: true, visibilityProperty: true })
    || style.opacity !== "1" || !["auto", "0"].includes(style.zIndex) || style.backgroundImage !== "none"
    || style.filter !== "none" || style.backdropFilter !== "none" || style.transform !== "none"
    || style.maskImage !== "none" || style.clipPath !== "none" || style.boxShadow !== "none"
    || style.mixBlendMode !== "normal" || style.outlineStyle !== "none"
    || ["Top", "Right", "Bottom", "Left"].some(side => parseFloat(style["border" + side + "Width"]) > 0)
    || node.getAnimations().length
    || node.style.getPropertyPriority("background-color") === "important") return null;
  // Only accept Chromium's canonical, fully opaque RGB serialization.
  if (!/^rgb\(\d+, \d+, \d+\)$/.test(style.backgroundColor)) return null;
  for (const pseudo of ["::before", "::after"]) {
    const paint = getComputedStyle(node, pseudo);
    if (["none", "normal"].includes(paint.content)) continue;
    // The shared frame plate has an empty ::after whose only visible paint is
    // its half-pixel inset outline. Changing the host color keeps that intact.
    if (branch === main || pseudo !== "::after" || paint.content !== '""' || paint.position !== "absolute"
      || paint.inset !== "0px" || paint.pointerEvents !== "none" || paint.backgroundColor !== "rgba(0, 0, 0, 0)"
      || paint.backgroundImage !== "none" || paint.filter !== "none" || paint.backdropFilter !== "none"
      || paint.maskImage !== "none" || paint.outlineStyle !== "none" || paint.mixBlendMode !== "normal"
      || ["Top", "Right", "Bottom", "Left"].some(side => parseFloat(paint["border" + side + "Width"]) > 0)
      || !/^(?:rgba?|color)\([^()]+\) 0px 0px 0px (?:0(?:\.\d+)?|1)px inset$/.test(paint.boxShadow)) return null;
  }
  const bounds = node.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0 || ["left", "right", "top", "bottom"].some(edge =>
    Math.abs(rect[edge] - bounds[edge]) > 1)) return null;
  for (const sibling of workspace.children) {
    if (sibling === node || sibling === branch) continue;
    if (getComputedStyle(sibling).display === "contents") return null;
    const box = sibling.getBoundingClientRect();
    const width = Math.max(0, Math.min(rect.right, box.right) - Math.max(rect.left, box.left));
    const height = Math.max(0, Math.min(rect.bottom, box.bottom) - Math.max(rect.top, box.top));
    if (width * height >= 0.9 * rect.width * rect.height) return null;
  }
  return node;
}

// Only a deliberate apply/repair installs a rule. The ordinary status probe
// below is read-only. Do not change application styles or borrow its attributes.
function installBackingRepair(findMain, findBacking, inspectBackground) {
  if (!document.documentElement.dataset.heigeCodexSkin || document.documentElement.dataset.heigeCodexSkinPaused === "true") return;
  const main = findMain();
  const node = findBacking(main);
  if (!node || inspectBackground(document.getElementById("root"), main, () => node)?.layer !== "renamed-workspace-backing"
    || !globalThis.crypto?.getRandomValues || !("adoptedStyleSheets" in document)) return;
  const attr = "data-heige-verified-backing";
  const token = crypto.getRandomValues(new Uint32Array(4)).join("-");
  const sheet = new CSSStyleSheet();
  sheet.replaceSync(`html[data-heige-codex-skin]:not([data-heige-codex-skin-paused="true"])
    [data-app-shell-workspace] > div[${attr}="${token}"][aria-hidden="true"]:empty:has(
      + main[data-app-shell-main-surface], + [data-app-shell-shared-local-frame], + aside + [data-app-shell-shared-local-frame]
    ) { background-color: transparent !important; }`);
  const skin = window.__heigeCodexSkin;
  const destroyMenu = skin.destroy;
  const destroy = () => { stop(); destroyMenu(); };
  const stop = () => {
    changes.disconnect();
    sizes.disconnect();
    document.head.removeEventListener("load", check, true);
    if (node.getAttribute(attr) === token) node.removeAttribute(attr);
    document.adoptedStyleSheets = document.adoptedStyleSheets.filter(item => item !== sheet);
    if (skin.destroy === destroy) skin.destroy = destroyMenu;
  };
  const check = () => {
    // Inspect the application's current paint, including changes to its CSS.
    // Disabling a constructed stylesheet does not produce DOM mutations.
    sheet.disabled = true;
    if (!node.isConnected || node.getAttribute(attr) !== token || findMain() !== main || findBacking(main, token) !== node) { stop(); return; }
    sheet.disabled = false;
  };
  const changes = new MutationObserver(check);
  const sizes = new ResizeObserver(check);
  node.setAttribute(attr, token);
  document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
  // Fail closed if the cascade (or a content policy) prevents this rule.
  if (getComputedStyle(node).backgroundColor !== "rgba(0, 0, 0, 0)") { stop(); return; }
  for (let ancestor = main.parentElement; ancestor; ancestor = ancestor.parentElement) {
    changes.observe(ancestor, { attributes: true, childList: true });
    sizes.observe(ancestor);
  }
  changes.observe(main, { attributes: true });
  sizes.observe(main);
  for (const sibling of node.parentElement.children) {
    if (sibling.contains(main)) continue; // keep the branch's childList observer
    changes.observe(sibling, { attributes: true, childList: sibling === node });
    sizes.observe(sibling);
  }
  changes.observe(document.head, { subtree: true, childList: true, characterData: true, attributes: true });
  document.head.addEventListener("load", check, true);
  skin.destroy = destroy;
}

// Computed backgrounds and hit-testing on main miss pointer-events:none siblings.
// Inspect only its short shell ancestry and prior decorative siblings. Unknown
// paint is diagnostic only: never recommend rewriting arbitrary UI surfaces.
function inspectBackdrop(root, main, findBacking, backingSelector) {
  const rect = main.getBoundingClientRect();
  const diagnostic = (issue, layer, paint, coveragePercent) => ({
    issue, layer, paint, coveragePercent, signature: [issue, layer, paint].join(":"),
  });
  const rootBox = root.getBoundingClientRect();
  if (rootBox.width <= 0 || rootBox.height <= 0) {
    return diagnostic("background-layout-unknown", "root", "no-box", 0);
  }
  const colorAlpha = (color) => {
    if (!color || color === "transparent") return 0;
    const match = /(?:\/\s*|^rgba\([^,]+,[^,]+,[^,]+,\s*)([\d.]+)(%)?\s*\)$/.exec(color);
    return match ? Number(match[1]) / (match[2] ? 100 : 1) : 1;
  };
  const gradientAlpha = (image) => {
    // Computed linear gradients normally contain canonical CSS color functions.
    // Complex or layered images stay indeterminate; do not parse URLs or infer
    // that a gradient is opaque merely because it is present.
    if (image.length > 2048 || !/^linear-gradient\([^()]*?(?:(?:rgba?|color|oklab|oklch|lab|lch)\([^()]*\)[^()]*)+\)$/.test(image)) return null;
    const stops = [];
    const remainder = image.slice(16, -1).replace(/(?:rgba?|color|oklab|oklch|lab|lch)\([^()]*\)/g, (stop) => {
      stops.push(stop);
      return "#";
    }).replace(/^(?:to (?:top|right|bottom|left)(?: (?:top|right|bottom|left))?|[-.\d]+(?:deg|grad|rad|turn)),\s*/, "");
    // Require every stop to be a parsed color. A named color, calc(), hint or
    // interpolation syntax we cannot resolve makes the result inconclusive.
    if (!remainder.split(",").every(stop => /^\s*#(?:\s+[-.\d]+(?:%|px)?){0,2}\s*$/.test(stop))) return null;
    const alphas = stops.map(colorAlpha);
    // Chromium serializes the official light frame tint as color(srgb ...)
    // or rgba(...), depending on how the author specified the white stops.
    if (stops.length === 2 && stops.every((stop, i) =>
      /^(?:rgba\(255,\s*255,\s*255,|color\(srgb 1 1 1 \/)/.test(stop)
      && Math.abs(alphas[i] - 0.5) < 0.005)) return "half-white";
    if (alphas.every(alpha => alpha < 0.98)) return "translucent";
    return alphas.every(alpha => alpha >= 0.98) ? "opaque" : null;
  };
  const paintedArea = (node, style, layer, host = null) => {
    // A negative ::before stays above #root inside the isolated workspace.
    // Its host provides bounds only when the pseudo fills the entire plate.
    if (style.display === "none" || style.visibility !== "visible"
      || Number(style.opacity) < 0.98 || (!host && Number(style.zIndex) < 0)) return null;
    const b = node.getBoundingClientRect();
    const width = Math.max(0, Math.min(rect.right, b.right) - Math.max(rect.left, b.left));
    const height = Math.max(0, Math.min(rect.bottom, b.bottom) - Math.max(rect.top, b.top));
    const coverage = width * height / (rect.width * rect.height);
    if (!(coverage >= 0.9)) return null;
    // Ancestor opacity applies to the painted group, even when this box's
    // own opacity is 1. Stop at the carrier: opacity above it affects both.
    if (node.checkVisibility && !node.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return null;
    const opaque = colorAlpha(style.backgroundColor) >= 0.98;
    const image = style.backgroundImage;
    const gradient = image && image.includes("gradient(");
    if (!opaque && (!image || image === "none")) return null;
    const gradientKind = gradient ? gradientAlpha(image) : null;
    const frameWash = gradientKind === "half-white" && layer === "content-ancestor"
      && node.hasAttribute("data-app-shell-frame") && node.getAttribute("data-app-shell-page-surface") === "true"
      && b.width >= rootBox.width * 0.9 && b.height >= rootBox.height * 0.9;
    if (!opaque && (gradientKind === "translucent" || (gradientKind === "half-white" && !frameWash))) return null;
    if (!opaque && !gradient && layer === "content-ancestor") return null;
    let opacity = Number(style.opacity) * (host ? Number(host.opacity) : 1);
    if (opacity < 0.98) return null;
    for (let p = node.parentElement; p && p !== root; p = p.parentElement) {
      opacity *= Number(getComputedStyle(p).opacity);
      if (opacity < 0.98) return null;
    }
    const paint = opaque ? "opaque-color" : frameWash ? "white-frame-wash" : gradient ? "gradient" : "image";
    const issue = ["surface-backing", "surface-backing-before"].includes(layer) && opaque && (!image || image === "none")
      ? "background-occluded" : "background-layout-unknown";
    return diagnostic(issue, layer, paint, Math.round(100 * coverage));
  };
  let unknown = null;
  const inferred = findBacking(main);
  let renamed = null;
  let branch = main;
  for (let depth = 0; branch && branch !== root && depth < 16; depth++) {
    const parent = branch.parentElement;
    if (!parent) break;
    if (parent !== root && !unknown) {
      unknown = paintedArea(parent, getComputedStyle(parent), "content-ancestor");
    }
    let sibling = branch.previousElementSibling;
    for (let i = 0; sibling && i < 16; i++, sibling = sibling.previousElementSibling) {
      const plate = sibling.matches?.(backingSelector) && parent.closest("[data-app-shell-workspace]");
      const known = plate || (parent.hasAttribute("data-app-shell-workspace")
        && sibling.getAttribute("data-app-shell-surface-backing") === "true");
      // An interactive panel, modal or hidden preload must not be treated as
      // a backing. Infer only empty, absolutely positioned decorative boxes.
      if (!known && (sibling.tagName !== "DIV" || sibling.childNodes.length
        || sibling.hasAttribute("role") || sibling.hasAttribute("popover") || sibling.hasAttribute("inert"))) continue;
      const style = getComputedStyle(sibling);
      if (style.pointerEvents !== "none" || !["absolute", "fixed"].includes(style.position)) continue;
      const finding = paintedArea(sibling, style, known ? "surface-backing" : "decorative-sibling");
      if (finding?.issue === "background-occluded") return finding;
      if (plate) {
        for (const part of ["before", "after"]) {
          const paint = getComputedStyle(sibling, "::" + part);
          if (paint.content !== '""' || paint.position !== "absolute" || paint.inset !== "0px"
            || paint.pointerEvents !== "none" || paint.transform !== "none" || paint.maskImage !== "none") continue;
          const layer = paintedArea(sibling, paint, "surface-backing-" + part, style);
          if (layer?.issue === "background-occluded") return layer;
          unknown ??= layer;
        }
      }
      if (sibling === inferred && finding?.paint === "opaque-color") {
        renamed = diagnostic("background-occluded", "renamed-workspace-backing", finding.paint, finding.coveragePercent);
        continue;
      }
      unknown ??= finding;
    }
    branch = parent;
  }
  return unknown ?? renamed;
}

async function inspectSkinDocument(styleId, menuId, decodeTimeoutMs, findMain, inspectBackground, findBacking, getBaseState) {
  const html = document.documentElement;
  const styles = document.querySelectorAll("#" + styleId);
  const menus = document.querySelectorAll("#" + menuId);
  const themeId = html.dataset.heigeCodexSkin ?? null;
  const legacyNative = !themeId && styles.length === 1 && menus.length === 1
    && !styles[0].textContent.trim();
  const paused = html.dataset.heigeCodexSkinPaused === "true" || legacyNative;
  // New builds retain hidden history/swipe pages before the active main. A
  // background window may itself be hidden, but its active surface has bounds.
  const main = findMain();
  const root = document.getElementById("root");
  const rect = main?.getBoundingClientRect();
  const ready = document.readyState !== "loading" && Boolean(root)
    && Boolean(rect && rect.width > 0 && rect.height > 0);
  const state = {
    installed: styles.length > 0, menu: menus.length > 0, themeId, ready,
    pageKind: html.dataset.heigeMadokaPage === "home" ? "home" : html.dataset.heigeMadokaPage === "task" ? "chat" : "unknown",
    documentId: performance.timeOrigin, windowFocused: document.hasFocus?.(),
    healthy: false, paused, healthIssues: [], heroDecode: null,
  };
  if (!ready) {
    if (!paused && !state.installed && !state.menu) state.base = getBaseState();
    state.healthIssues.push("main-not-ready");
    return state;
  }
  if (paused) {
    state.healthy = true;
    return state;
  }
  const hero = getComputedStyle(html).getPropertyValue("--heige-hero").trim();
  const heroMatch = /^url\((?:"([^"]*)"|'([^']*)'|([^)]*))\)$/.exec(hero);
  const heroUrl = heroMatch?.slice(1).find((part) => part !== undefined)?.trim();
  if (!heroUrl?.startsWith("data:image/")) {
    state.healthIssues.push("hero-data-missing");
  } else {
    // A background renderer can defer decode completion. Keep one probe for
    // this document and image so later checks can observe its eventual result
    // instead of starting the same work again after every bounded wait.
    const cacheKey = Symbol.for("heige.codex.skin.heroProbe.v1");
    const now = () => typeof performance.now === "function" ? performance.now() : Date.now();
    let probe = globalThis[cacheKey];
    const reused = Boolean(probe && probe.document === document
      && probe.documentId === state.documentId && probe.url === heroUrl
      && (probe.status !== "failed" || !probe.failureReported));
    if (!reused) {
      probe = {
        document, documentId: state.documentId, url: heroUrl, image: null,
        status: "pending", reason: null, errorName: null, failureReported: false,
        startedAt: now(), endedAt: null, completion: null,
      };
      globalThis[cacheKey] = probe;
      const current = probe;
      let complete;
      current.completion = new Promise((resolve) => { complete = resolve; });
      const settle = (status, reason = null, error = null) => {
        if (current.status !== "pending") return;
        current.status = status;
        current.reason = reason;
        current.endedAt = now();
        // Error messages and arbitrary names can contain the full data URL.
        const standardNames = ["Error", "TypeError", "RangeError", "SyntaxError", "EncodingError",
          "AbortError", "InvalidStateError", "NotSupportedError", "SecurityError", "NetworkError", "TimeoutError"];
        current.errorName = error ? standardNames.includes(error.name) ? error.name : "Error" : null;
        if (current.image) current.image.onerror = null;
        complete();
      };
      try {
        const image = new Image();
        current.image = image;
        image.onerror = () => settle("failed", "load-error");
        image.src = heroUrl;
        Promise.resolve().then(() => image.decode()).then(() => {
          if (!image.naturalWidth || !image.naturalHeight) settle("failed", "empty-image");
          else settle("decoded");
        }, (error) => settle("failed", image.complete && (!image.naturalWidth || !image.naturalHeight)
          ? "load-error" : "decode-error", error));
      } catch (error) {
        settle("failed", "decode-error", error);
      }
    }
    let timer;
    try {
      if (probe.status === "pending") {
        await Promise.race([
          probe.completion,
          new Promise((resolve) => { timer = setTimeout(resolve, decodeTimeoutMs); }),
        ]);
      }
    } finally {
      clearTimeout(timer);
    }
    state.heroDecode = {
      status: probe.status, reason: probe.status === "pending" ? "timeout" : probe.reason,
      elapsedMs: Math.round(Math.max(0, (probe.endedAt ?? now()) - probe.startedAt)),
      complete: probe.image?.complete === true,
      naturalWidth: probe.image?.naturalWidth ?? 0, naturalHeight: probe.image?.naturalHeight ?? 0,
      visibilityState: document.visibilityState ?? "unknown", reused, errorName: probe.errorName,
    };
    if (probe.status === "pending") state.healthIssues.push("hero-decode-timeout");
    else if (probe.status === "failed") {
      state.healthIssues.push(probe.reason === "load-error" ? "hero-load-failed" : "hero-decode-failed");
      // Preserve a failure that arrived after a previous bounded wait until
      // one status call has reported it; the following probe may retry.
      probe.failureReported = true;
    }
  }
  // Decoding yields to the renderer. Theme selection, pause and DOM replacement
  // during that wait invalidate the old snapshot, even if its image decoded.
  const currentHtml = document.documentElement;
  const currentRoot = document.getElementById("root");
  const currentStyles = document.querySelectorAll("#" + styleId);
  const currentMenus = document.querySelectorAll("#" + menuId);
  const currentThemeId = currentHtml.dataset.heigeCodexSkin ?? null;
  const currentNative = !currentThemeId && currentStyles.length === 1 && currentMenus.length === 1
    && !currentStyles[0].textContent.trim();
  const currentPaused = currentHtml.dataset.heigeCodexSkinPaused === "true" || currentNative;
  const currentHero = getComputedStyle(currentHtml).getPropertyValue("--heige-hero").trim();
  state.installed = currentStyles.length > 0;
  state.menu = currentMenus.length > 0;
  state.themeId = currentThemeId;
  state.paused = currentPaused;
  if (currentHtml !== html || currentRoot !== root || findMain() !== main
    || document.readyState === "loading" || currentThemeId !== themeId
    || currentPaused !== paused || currentHero !== hero) {
    state.ready = false;
    state.healthIssues = ["main-not-ready"];
    state.heroDecode = null;
    return state;
  }
  const imageIssues = state.healthIssues;
  state.healthIssues = [];
  if (currentStyles.length !== 1 || !currentStyles[0]?.textContent.trim()) state.healthIssues.push("style-missing-or-duplicated");
  if (currentMenus.length !== 1) state.healthIssues.push("menu-missing-or-duplicated");
  if (!currentThemeId) state.healthIssues.push("theme-id-missing");
  if (heroUrl?.startsWith("data:image/") && !getComputedStyle(currentRoot).backgroundImage.includes(heroUrl)) {
    state.healthIssues.push("hero-style-not-applied");
  }
  state.healthIssues.push(...imageIssues);
  const background = getComputedStyle(main).backgroundColor;
  const alphaMatch = /\/\s*([\d.]+)(%)?\s*\)$/.exec(background)
    ?? /^rgba\([^,]+,[^,]+,[^,]+,\s*([\d.]+)(%)?\s*\)$/.exec(background);
  const alpha = background === "transparent" ? 0
    : alphaMatch ? Number(alphaMatch[1]) / (alphaMatch[2] ? 100 : 1) : 1;
  if (alpha >= 0.98) state.healthIssues.push("main-surface-opaque");
  if (currentThemeId && heroUrl?.startsWith("data:image/")) {
    const diagnostic = inspectBackground(currentRoot, main, findBacking);
    if (diagnostic) {
      state.backgroundDiagnostic = diagnostic;
      state.healthIssues.push(diagnostic.issue);
    }
  }
  state.healthy = state.healthIssues.length === 0;
  return state;
}
