import { readFile } from "node:fs/promises";
import { execFile } from "node:child_process";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { CdpSession, fetchRendererTargets } from "./cdp-client.mjs";
import { findActiveMain, isMainTarget } from "./injector.mjs";

const afterSchoolTheme = "madoka-after-school-2k";
const result = (state, reason, samples = 0) => ({ state, reason, samples });

// Executed only in the selected renderer. No page text, URLs, screenshots or
// DOM snapshots leave this function. Only coordinates, layout and RGB can return.
async function planSamples(request, original, findMain, previous) {
  const stop = (state, reason) => ({ state, reason, samples: 0 });
  const html = document.documentElement;
  const page = () => ({ home: "home", task: "chat" }[html.dataset.heigeMadokaPage] ?? "unknown");
  const active = () => performance.timeOrigin === request.documentId
    && html.dataset.heigeCodexSkin === request.themeId && html.dataset.heigeCodexSkinPaused !== "true"
    && (!request.pageKind || request.pageKind === page());
  if (!active()) return stop("pending", "target-changed");
  if (document.visibilityState !== "visible") return stop("pending", "window-hidden");
  if (!document.hasFocus()) return stop("pending", "window-inactive");
  if (page() === "unknown") return stop("pending", "page-unknown");
  const main = findMain();
  const root = document.getElementById("root");
  if (!main || !root || document.readyState === "loading") return stop("pending", "main-not-ready");
  if (document.querySelector(':modal, [popover]:popover-open, [role="dialog"][aria-modal="true"]')) {
    return stop("pending", "modal-open");
  }
  if (visualViewport?.scale !== 1 || visualViewport.offsetLeft || visualViewport.offsetTop || scrollX || scrollY
    || !Number.isFinite(devicePixelRatio) || devicePixelRatio < 0.5 || devicePixelRatio > 8) {
    return stop("pending", "viewport-unsettled");
  }
  const style = getComputedStyle(root);
  const mainStyle = getComputedStyle(main);
  const hero = 'url("' + original + '")';
  if (!style.backgroundImage.endsWith(", " + hero)
    || (style.backgroundImage.slice(0, -hero.length).match(/linear-gradient\(/g) || []).length !== 2
    || style.backgroundSize !== "auto, auto, cover" || style.backgroundPosition !== "0% 0%, 0% 0%, 50% 42%"
    || style.backgroundAttachment !== "scroll, scroll, fixed" || style.backgroundRepeat !== "repeat, repeat, no-repeat"
    || !mainStyle.backgroundImage.startsWith("linear-gradient(")) return stop("mismatch", "hero-style-changed");

  const box = main.getBoundingClientRect();
  const surfaceSelector = '[data-app-shell-main-surface],[data-heige-role="main-surface"],.main-surface,.browser-main-surface';
  if (main.parentElement?.closest(surfaceSelector)) return stop("pending", "ambiguous-surfaces");
  // The two washes on #root and the wash on main use their own padding
  // boxes. Only the photo is fixed to the viewport.
  function gradientBox(node, css) {
    const b = node.getBoundingClientRect();
    const left = parseFloat(css.borderLeftWidth), top = parseFloat(css.borderTopWidth);
    return [b.left + left, b.top + top, b.width - left - parseFloat(css.borderRightWidth),
      b.height - top - parseFloat(css.borderBottomWidth)];
  }
  const rootArea = gradientBox(root, style), mainArea = gradientBox(main, mainStyle);
  if ([rootArea, mainArea].some(area => area.some(v => !Number.isFinite(v)) || area[2] <= 0 || area[3] <= 0)) {
    return stop("pending", "viewport-unsettled");
  }
  const metric = [innerWidth, innerHeight, devicePixelRatio, box.x, box.y, box.width, box.height, page(), rootArea, mainArea,
    window.screenX, window.screenY];
  if (previous && JSON.stringify(previous.metric) !== JSON.stringify(metric)) return stop("pending", "viewport-changed");
  // Only use the outer fifths of the active main. Require a large structural
  // container at the pixel; a narrow card, code block, button or text fails closed.
  function clearMargin(x, y) {
    const hit = document.elementFromPoint(x + 0.5, y + 0.5);
    if (!hit || !main.contains(hit) || hit.closest('a,button,input,textarea,select,[contenteditable="true"],article,pre,[role="dialog"],[role="menu"],[role="button"],[data-message-id]')) return null;
    const trail = [];
    for (let node = hit; node && main.contains(node); node = node.parentElement) {
      if (trail.length >= 32 * 6 || node.childNodes.length > 128) return null;
      if (!["DIV", "MAIN", "SECTION"].includes(node.tagName)) return null;
      if (node !== main && node.matches(surfaceSelector)) return null;
      const rect = node.getBoundingClientRect();
      // Chromium gives display:contents wrappers a zero rectangle. Their
      // children and text still participate in hit testing and stability.
      const boxless = !rect.width && !rect.height && getComputedStyle(node).display === "contents";
      if (!boxless && (rect.width < box.width * 0.72 || rect.height < 36)) return null;
      for (const child of node.childNodes) {
        if (child.nodeType !== Node.TEXT_NODE || !child.length) continue;
        const range = document.createRange();
        range.selectNodeContents(child);
        if ([...range.getClientRects()].some(r => x + 1 >= r.left && x <= r.right && y + 1 >= r.top && y <= r.bottom)) return null;
      }
      trail.push(rect.x, rect.y, rect.width, rect.height, node.scrollLeft, node.scrollTop);
    }
    return trail;
  }
  if (previous) {
    for (const point of previous.points) {
      const trail = clearMargin(point.x, point.y);
      if (!trail || JSON.stringify(trail) !== JSON.stringify(point.trail)) return stop("pending", "margin-changed");
    }
    return { stable: true };
  }
  const image = new Image();
  image.src = original;
  await image.decode();
  if (!active() || document.visibilityState !== "visible" || !document.hasFocus()) return stop("pending", "target-changed");
  // Independently project the bundled WebP into a bounded, detached reference.
  // Pick locally flat pixels to tolerate device-scale rounding and resampling.
  const canvas = document.createElement("canvas");
  const ratio = Math.min(1, 1024 / innerWidth, 768 / innerHeight);
  canvas.width = Math.ceil(innerWidth * ratio);
  canvas.height = Math.ceil(innerHeight * ratio);
  const ctx = canvas.getContext("2d", { willReadFrequently: true });
  const scale = Math.max(innerWidth / image.width, innerHeight / image.height);
  const width = image.width * scale, height = image.height * scale;
  ctx.drawImage(image, (innerWidth - width) * 0.5 * ratio, (innerHeight - height) * 0.42 * ratio, width * ratio, height * ratio);
  // Independent copy of the published After School color reference. Render
  // in CSS paint order (back to front) to catch either lost or extra washes.
  // The original --heige-surface is #fff9fb.
  const home = page() === "home";
  function wash([x, y, w, h], horizontal, stops) {
    const gx = x * ratio, gy = y * ratio;
    const gradient = ctx.createLinearGradient(gx, gy, gx + (horizontal ? w * ratio : 0), gy + (horizontal ? 0 : h * ratio));
    for (const [offset, color] of stops) gradient.addColorStop(offset, color);
    ctx.fillStyle = gradient;
    ctx.fillRect(gx, gy, w * ratio, h * ratio);
  }
  const white = alpha => `rgba(255,255,255,${alpha})`;
  const paper = alpha => `rgba(255,249,251,${alpha})`;
  const startWhite = white(home ? .03 : .02);
  wash(rootArea, false, [[0, startWhite], [home ? .50 : .68, startWhite], [1, paper(home ? .54 : .30)]]);
  wash(rootArea, true, [[0, home ? "rgba(255,250,252,.18)" : "rgba(255,250,252,.17)"],
    [home ? .36 : .44, white(.02)], [1, "rgba(255,248,251,.10)"]]);
  if (home) wash(mainArea, false, [[0, white(.02)], [.59, white(.02)], [1, paper(.48)]]);
  else wash(mainArea, true, [[0, paper(.20)], [.45, white(.02)], [1, paper(.12)]]);
  const data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
  const points = [];
  for (const side of [0, 1]) {
    for (let band = 0; band < 3; band++) {
      const candidates = [];
      for (let i = 0; i < 8; i++) {
        for (let j = 0; j < 7; j++) {
          const x = Math.floor(box.x + box.width * ((side ? 0.80 : 0.045) + i * 0.02));
          const y = Math.floor(box.y + box.height * (0.19 + band * 0.20 + j * 0.02));
          const cx = Math.floor((x + 0.5) * ratio), cy = Math.floor((y + 0.5) * ratio);
          if (cx < 3 || cy < 3 || cx + 3 >= canvas.width || cy + 3 >= canvas.height) continue;
          const offset = 4 * (cy * canvas.width + cx);
          const rgb = [...data.slice(offset, offset + 3)];
          let spread = 0;
          for (let row = -2; row <= 2; row++) {
            for (let col = -2; col <= 2; col++) {
              const index = offset + 4 * (row * canvas.width + col);
              for (let c = 0; c < 3; c++) spread = Math.max(spread, Math.abs(data[index + c] - rgb[c]));
            }
          }
          if (spread > 6) continue;
          // Include a highlight alongside enough darker pixels to reveal an
          // added white frame on a theme that already has a light wash.
          const luma = rgb.reduce((a, b) => a + b) / 3;
          const desiredLuma = band === 1 ? 150 : side === 0 && band === 2 ? 225 : 40;
          const score = Math.abs(luma - desiredLuma) + spread * 2;
          candidates.push({ x, y, rgb, score });
        }
      }
      for (const { x, y, rgb } of candidates.sort((a, b) => a.score - b.score)) {
        const trail = clearMargin(x, y);
        if (trail) { points.push({ x, y, rgb, trail, side }); break; }
      }
    }
  }
  if ([0, 1].some(side => points.filter(p => p.side === side).length < 2)
    || !points.some(p => points.some(q => p.rgb.some((v, c) => Math.abs(v - q.rgb[c]) >= 40)))) {
    return stop("pending", "insufficient-margins");
  }
  return { points, metric };
}

// A cropped surface snapshot can resize the real Electron view. The installed
// verifier only evaluates read-only page expressions and asks Windows for
// individual colours. Never fall back to a screenshot, even on helper failure.
export function physicalMargins({ points, metric }) {
  const [w, h, dpr] = metric;
  if (![w, h].every(v => Number.isInteger(v) && v > 0 && v <= 65536)
    || !Number.isFinite(dpr) || dpr < 0.5 || dpr > 8 || points.length < 4 || points.length > 6) return null;
  const width = Math.round(w * dpr), height = Math.round(h * dpr);
  const xy = [];
  for (const { x, y } of points) {
    if (!Number.isInteger(x) || x < 0 || x >= w || !Number.isInteger(y) || y < 0 || y >= h) return null;
    xy.push(Math.floor((x + 0.5) * dpr), Math.floor((y + 0.5) * dpr));
  }
  return [width, height, ...xy];
}

const helper = fileURLToPath(new URL("../scripts/windows/lib/read-margin-colors.ps1", import.meta.url));
const pending = reason => result("pending", reason);

async function readWindowsMargins({ owner, coords, stillValid, timeoutMs }) {
  if (process.platform !== "win32" || !/^[1-9]\d{0,9}:[1-9]\d{0,18}:[1-9]\d{0,18}$/.test(owner)) {
    return pending("window-unverified");
  }
  const shell = join(process.env.SystemRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
  return new Promise(resolve => {
    // Load the native reader before the last page check. The pipe receives
    // only the expected process/window, dimensions and 4-6 point coordinates.
    const child = execFile(shell, ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden",
      "-ExecutionPolicy", "Bypass", "-File", helper], {
      windowsHide: true, timeout: timeoutMs, maxBuffer: 1024, encoding: "utf8",
    }, (error, out) => {
      if (error || !/^READY\r?\n/.test(out)) return resolve(pending("reader-unavailable"));
      const data = out.slice(5).trim();
      if (["window-unverified", "window-inactive", "window-changed", "window-occluded",
        "viewport-unsettled", "reader-unavailable"].includes(data)) return resolve(pending(data));
      if (!/^[0-9A-F]{6}(,[0-9A-F]{6}){3,5}$/.test(data)) return resolve(pending("reader-unavailable"));
      // Win32 COLORREF encodes red in the low byte.
      resolve(data.split(",").map(value => {
        const color = Number.parseInt(value, 16);
        return [color & 255, (color >> 8) & 255, (color >> 16) & 255];
      }));
    });
    child.stdin.on("error", () => resolve(pending("reader-unavailable")));
    // No screen access until the renderer confirms that the original margins
    // are still clear after the helper's startup delay.
    child.stdout.once("data", async () => {
      try {
        if (await stillValid()) {
          child.stdin.end([owner, ...coords].join(":") + "\n");
          return;
        }
        resolve(pending("target-changed-during-sample"));
      } catch {
        resolve(pending("probe-unavailable"));
      }
      child.stdin.end();
    });
  });
}

export async function verifyVisual({ port, targetId, themeId, documentId, pageKind, owner }, {
  discover = fetchRendererTargets, Session = CdpSession, readMargins = readWindowsMargins,
} = {}) {
  if (themeId !== afterSchoolTheme) return result("unsupported", "no-pixel-baseline");
  const deadline = Date.now() + 6500;
  function remaining() {
    const ms = deadline - Date.now();
    if (ms <= 0) throw new Error();
    return Math.min(2500, ms);
  }
  let session;
  try {
    const targets = await discover(port, { timeoutMs: remaining() });
    const target = targets.find(t => isMainTarget(t) && t.id === targetId);
    if (!target) return result("pending", "target-unavailable");
    session = new Session(target.webSocketDebuggerUrl, { connectTimeoutMs: remaining(), commandTimeoutMs: remaining() });
    await session.open();
    const asset = await readFile(new URL("../themes/madoka-after-school-2k/hero.webp", import.meta.url));
    const url = "data:image/webp;base64," + asset.toString("base64");
    const snapshot = (previous) => session.evaluate("(" + planSamples.toString() + ")("
      + JSON.stringify({ themeId, documentId, pageKind }) + "," + JSON.stringify(url) + ","
      + findActiveMain.toString() + "," + JSON.stringify(previous) + ")", { timeoutMs: remaining() });
    const plan = await snapshot(null);
    if (plan.state) return plan;
    const coords = physicalMargins(plan);
    if (!coords) return pending("insufficient-margins");
    const stillValid = async () => (await snapshot(plan)).stable === true;
    if (deadline <= Date.now()) return pending("probe-unavailable");
    const pixels = await readMargins({ owner, coords, stillValid, timeoutMs: Math.min(4000, deadline - Date.now()) });
    if (pixels?.state === "pending") return pixels;
    if (!Array.isArray(pixels) || pixels.length !== plan.points.length
      || !pixels.every(p => Array.isArray(p) && p.length === 3 && p.every(c => Number.isInteger(c) && c >= 0 && c <= 255))) {
      return pending("reader-unavailable");
    }
    if (!await stillValid()) return pending("target-changed-during-sample");
    const differences = plan.points.map(({ rgb }, i) =>
      rgb.reduce((sum, c, j) => sum + Math.abs(c - pixels[i][j]), 0) / 3);
    const errors = differences.toSorted((a, b) => a - b);
    const central = Math.floor(errors.length / 2);
    const error = Math.round((errors[central] + errors[Math.floor((errors.length - 1) / 2)]) / 2);
    // One stray decorative glyph or transient composited pixel is inconclusive.
    if (errors.every(e => e <= 9)) return { ...result("passed", "theme-pixels-match", errors.length), error };
    if (errors.filter(e => e >= 18).length >= Math.ceil(errors.length * 2 / 3)) {
      return { ...result("mismatch", "theme-pixels-differ", errors.length), error };
    }
    return { ...result("pending", "mixed-pixel-evidence", errors.length), error };
  } catch {
    // Renderer errors can contain page data; never propagate them to watcher logs.
    return result("pending", "probe-unavailable");
  } finally {
    session?.close();
  }
}
