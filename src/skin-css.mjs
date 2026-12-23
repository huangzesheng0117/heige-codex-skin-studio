import { buildMadokaNotebookCss } from "./madoka-css.mjs";
import { buildMadokaAfterSchoolCss, buildMadoHomuCss, buildMoonlightCrystalCss } from "./magical-presets-css.mjs";

const DEFAULT_COLORS = {
  accent: "#24c9d7",
  secondary: "#ef8fd3",
  surface: "#f7fbff",
  text: "#17344f",
};

function color(value, fallback) {
  const result = value ?? fallback;
  if (!/^#[0-9a-f]{3,8}$/i.test(result)) throw new Error(`无效主题颜色：${result}`);
  return result;
}

function copy(value, fallback = "") {
  return JSON.stringify(typeof value === "string" ? value : fallback);
}

const DATA_URL = /^data:image\/(?:png|jpeg|webp);base64,[a-z0-9+/=]+$/i;

// 26.1218 moved the native backing into a boxless page wrapper and paints
// its fill on ::before. Only the empty, decorative native plate is eligible.
// Keep the outline on ::after, dialogs and sidebar surfaces intact.
export const SHELL_BACKING = 'div[data-app-shell-surface-backing="true"][aria-hidden="true"]:empty:not([role], [popover], [inert], :is(aside, dialog, [role="dialog"], [popover], [inert]) *)';

function shellBackground(scope) {
  const plate = `${scope} [data-app-shell-workspace] ${SHELL_BACKING}`;
  return `
${scope} [data-app-shell-frame][data-app-shell-page-surface="true"] {
  background-image: none !important;
}

${plate},
${plate}::before {
  background-color: transparent !important;
}`;
}

function palette(theme, heroDataUrl) {
  if (!DATA_URL.test(heroDataUrl)) {
    throw new Error("hero 必须是本地 PNG、JPEG 或 WebP 数据");
  }
  return `
  --heige-accent: ${color(theme.colors?.accent, DEFAULT_COLORS.accent)};
  --heige-secondary: ${color(theme.colors?.secondary, DEFAULT_COLORS.secondary)};
  --heige-surface: ${color(theme.colors?.surface, DEFAULT_COLORS.surface)};
  --heige-text: ${color(theme.colors?.text, DEFAULT_COLORS.text)};
  --heige-hero: url(${JSON.stringify(heroDataUrl)});`;
}

// Standalone first paint. No page markers, menu, observers or message styles.
// The full theme or a native-mode marker immediately disables these rules.
export function buildBaseCss({ theme, heroDataUrl }) {
  const scope = ':root:not([data-heige-codex-skin]):not([data-heige-codex-skin-paused="true"])';
  const position = ["madoka-after-school", "madohomu", "moonlight-crystal"].includes(theme.decorations?.preset)
    ? "center 42%" : "right center";
  return `${scope} {${palette(theme, heroDataUrl)}
  --color-background-button-primary: var(--heige-accent) !important;
}
${scope} #root {
  min-height: 100vh;
  color: var(--heige-text) !important;
  background: var(--heige-surface) var(--heige-hero) ${position} / cover no-repeat fixed !important;
}
${scope} main[data-app-shell-main-surface] { background-color: transparent !important; }
${shellBackground(scope)}`;
}

export function buildSkinCss({ theme, heroDataUrl, logoDataUrl = null, polaroidDataUrl = null }) {
  if (logoDataUrl !== null && !DATA_URL.test(logoDataUrl)) {
    throw new Error("logo 必须是本地 PNG、JPEG 或 WebP 数据");
  }
  if (polaroidDataUrl !== null && !DATA_URL.test(polaroidDataUrl)) {
    throw new Error("polaroid 必须是本地 PNG、JPEG 或 WebP 数据");
  }
  const id = String(theme.id ?? "custom").replace(/[^a-z0-9_-]/gi, "");
  const decorationCss = {
    "madoka-notebook": buildMadokaNotebookCss,
    "madoka-after-school": buildMadokaAfterSchoolCss,
    "madohomu": buildMadoHomuCss,
    "moonlight-crystal": buildMoonlightCrystalCss,
  }[theme.decorations?.preset]?.() ?? "";

  return `/* HEIGE_CODEX_SKIN:${id} */
:root[data-codex-window-type="electron"] {
  color-scheme: light !important;${palette(theme, heroDataUrl)}
  --color-background-surface: transparent !important;
  --color-background-panel: color-mix(in srgb, var(--heige-surface) 52%, transparent) !important;
  --color-background-button-primary: var(--heige-accent) !important;
  --color-text-foreground: var(--heige-text) !important;
  --color-border: color-mix(in srgb, var(--heige-accent) 45%, transparent) !important;
}

#root {
  color: var(--heige-text) !important;
  background:
    linear-gradient(90deg, color-mix(in srgb, var(--heige-surface) 96%, transparent) 0 22%, transparent 46%),
    linear-gradient(180deg, transparent 0 45%, color-mix(in srgb, var(--heige-surface) 78%, transparent) 78% 100%),
    var(--heige-hero) right center / cover no-repeat fixed !important;
}

#root::before {
  position: fixed;
  z-index: 20;
  top: 76px;
  left: max(380px, 24vw);
  content: ${copy(theme.copy?.brand)};
  color: var(--heige-accent);
  font: 800 clamp(16px, 2vw, 30px)/1.2 ui-rounded, system-ui;
  text-shadow: 0 2px 10px white;
  pointer-events: none;
}

#root::after {
  position: fixed;
  z-index: 20;
  top: 120px;
  left: max(380px, 24vw);
  max-width: 42vw;
  content: ${copy(theme.copy?.headline)};
  color: var(--heige-text);
  font: 750 clamp(18px, 2.7vw, 42px)/1.15 ui-rounded, system-ui;
  text-shadow: 0 2px 12px white;
  pointer-events: none;
}

.app-shell-left-panel {
  background: color-mix(in srgb, var(--heige-surface) 88%, transparent) !important;
  border-right: 1px solid color-mix(in srgb, var(--heige-accent) 45%, transparent) !important;
  backdrop-filter: blur(20px) saturate(1.12);
}

${shellBackground(':root[data-heige-codex-skin]')}

[data-app-shell-main-surface],
[data-heige-role="main-surface"],
main[class*="MainContentSurface"],
.main-surface,
.browser-main-surface {
  background: linear-gradient(180deg, transparent 0 40%, color-mix(in srgb, var(--heige-surface) 74%, transparent) 100%) !important;
}

.composer-surface-chrome,
[data-user-message-bubble],
[data-codex-approval-surface] {
  color: var(--heige-text) !important;
  border-color: color-mix(in srgb, var(--heige-accent) 48%, transparent) !important;
  background: color-mix(in srgb, var(--heige-surface) 84%, transparent) !important;
  box-shadow: 0 8px 24px color-mix(in srgb, var(--heige-accent) 18%, transparent) !important;
  backdrop-filter: blur(18px) saturate(1.08);
}

/*
 * Newer Codex builds wrap each assistant message in a response annotation.
 * Keep the outer response transparent so the hero stays visible, then give
 * only the readable message itself a compact translucent card.
 */
[data-local-conversation-final-assistant] {
  background: transparent !important;
  border-color: transparent !important;
  box-shadow: none !important;
  backdrop-filter: none !important;
}

[data-response-annotation-conversation] {
  box-sizing: border-box;
  padding: 10px 12px;
  border: 1px solid color-mix(in srgb, var(--heige-accent) 28%, transparent);
  border-radius: 12px;
  background: color-mix(in srgb, var(--heige-surface) 78%, transparent) !important;
  box-shadow: 0 6px 18px color-mix(in srgb, var(--heige-accent) 11%, transparent);
  backdrop-filter: blur(12px) saturate(1.05);
}

[data-app-action-sidebar-thread-active="true"] {
  background: linear-gradient(90deg, color-mix(in srgb, var(--heige-accent) 22%, transparent), color-mix(in srgb, var(--heige-secondary) 16%, transparent)) !important;
}

[data-content-search-unit-key$=":assistant"] {
  position: relative;
  isolation: isolate;
  color: color-mix(in srgb, var(--heige-text) 92%, #111) !important;
  text-shadow: 0 1px 1px color-mix(in srgb, var(--heige-surface) 92%, transparent);
}

[data-content-search-unit-key$=":assistant"]::before {
  content: "";
  position: absolute;
  z-index: -1;
  inset: -10px -12px;
  border: 1px solid color-mix(in srgb, var(--heige-accent) 22%, transparent);
  border-radius: 10px;
  background: color-mix(in srgb, var(--heige-surface) 86%, transparent);
  box-shadow: 0 6px 18px color-mix(in srgb, var(--heige-text) 9%, transparent);
  backdrop-filter: blur(14px) saturate(.92);
  pointer-events: none;
}

[data-local-conversation-final-assistant] [data-content-search-unit-key$=":assistant"]::before {
  content: none;
}
${logoDataUrl === null ? "" : `
/* 侧栏工作区标题换品牌 Logo，按钮仍可点开模式切换 */
.app-shell-left-panel button[aria-haspopup="menu"][aria-label*="ChatGPT"] {
  background: url(${JSON.stringify(logoDataUrl)}) left center / contain no-repeat !important;
  width: 214px;
  height: 78px !important;
  margin: 4px 0 0;
}
.app-shell-left-panel button[aria-haspopup="menu"][aria-label*="ChatGPT"] > span,
.app-shell-left-panel button[aria-haspopup="menu"][aria-label*="ChatGPT"] > svg {
  visibility: hidden;
}
`}${polaroidDataUrl === null ? "" : `
/* 右下角拍立得挂件，点击穿透 */
body::after {
  content: "";
  position: fixed;
  right: 20px;
  bottom: 24px;
  width: 200px;
  height: 300px;
  background: url(${JSON.stringify(polaroidDataUrl)}) center / contain no-repeat;
  pointer-events: none;
  z-index: 15;
  filter: drop-shadow(0 12px 26px color-mix(in srgb, var(--heige-text) 24%, transparent));
}
`}${decorationCss}`;
}
