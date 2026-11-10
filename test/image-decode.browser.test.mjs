import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { CdpSession, fetchRendererTargets } from "../src/cdp-client.mjs";
import { buildSkinStatusExpression } from "../src/injector.mjs";

// Use an existing endpoint, but change only a disposable offscreen iframe.
// The actual app theme, conversation and process are never replaced.
const port = Number(process.env.HEIGE_TEST_CDP_PORT);

test("image health distinguishes pending decoding from broken resources in Chromium", {
  skip: !port && "set HEIGE_TEST_CDP_PORT to an already-running Chromium CDP port",
  timeout: 30_000,
}, async (t) => {
  const target = (await fetchRendererTargets(port)).find(({ url }) =>
    url.startsWith("app://") && !/avatar-overlay|detached-window/.test(url));
  assert.ok(target, "a main app renderer must be available");
  const session = new CdpSession(target.webSocketDebuggerUrl);
  const frameName = `heige-image-test-${process.pid}-${Date.now()}`;
  const bytes = await readFile(new URL("../themes/madoka-after-school-2k/hero.webp", import.meta.url));
  const hero = `data:image/webp;base64,${bytes.toString("base64")}`;
  try {
    await session.open();
    await session.evaluate(`(() => {
      const frame = document.createElement("iframe");
      frame.id = frame.name = ${JSON.stringify(frameName)};
      frame.setAttribute("aria-hidden", "true");
      frame.tabIndex = -1;
      frame.style.cssText = "position:fixed;left:-20000px;top:0;width:1000px;height:800px;border:0;pointer-events:none";
      document.body.appendChild(frame);
    })()`);
    const findFrame = (tree) => tree.frame.name === frameName ? tree.frame
      : tree.childFrames?.map(findFrame).find(Boolean);
    const frame = findFrame((await session.send("Page.getFrameTree")).frameTree);
    assert.ok(frame);
    const { executionContextId } = await session.send("Page.createIsolatedWorld", {
      frameId: frame.id, worldName: frameName,
    });
    const evaluate = async (expression) => {
      const result = await session.send("Runtime.evaluate", {
        expression, contextId: executionContextId, awaitPromise: true, returnByValue: true,
      });
      assert.equal(result.exceptionDetails, undefined, result.exceptionDetails?.exception?.description);
      return result.result.value;
    };
    await evaluate(`(() => {
      document.documentElement.dataset.heigeCodexSkin = "decode-fixture";
      document.head.innerHTML = '<style id="heige-codex-skin-style">html,body,#root,main{margin:0;width:100%;height:100%} main{background-color:transparent}</style>';
      document.body.innerHTML = '<div id="root"><main class="main-surface"></main></div><div id="heige-codex-skin-menu"></div>';
      window.__nativeImage = Image;
      window.__imageCount = 0;
      window.__decodeGates = [];
      window.__delayDecode = false;
      window.Image = function (...args) {
        window.__imageCount++;
        const image = new window.__nativeImage(...args);
        const decode = image.decode.bind(image);
        image.decode = () => decode().then(() => window.__delayDecode
          ? new Promise((resolve) => window.__decodeGates.push(resolve)) : undefined);
        return image;
      };
    })()`);
    const setHero = async (url) => evaluate(`(() => {
      const cssUrl = ${JSON.stringify(`url("${url}")`)};
      document.documentElement.style.setProperty("--heige-hero", cssUrl);
      document.getElementById("root").style.backgroundImage = cssUrl;
    })()`);

    await t.test("valid native decoding is reused for the unchanged source", async () => {
      await setHero(hero);
      const first = await evaluate(buildSkinStatusExpression());
      assert.equal(first.healthy, true);
      assert.equal(first.heroDecode.status, "decoded");
      assert.equal(first.heroDecode.naturalWidth, 3840);
      const second = await evaluate(buildSkinStatusExpression());
      assert.equal(second.healthy, true);
      assert.equal(second.heroDecode.reused, true);
      assert.equal(await evaluate("window.__imageCount"), 1);
    });

    await t.test("a deadline waits for the same decode and observes its late success", async () => {
      await evaluate("window.__delayDecode = true");
      await setHero(`${hero}#delayed`);
      const first = await evaluate(buildSkinStatusExpression({ decodeTimeoutMs: 10 }));
      assert.equal(first.healthy, false);
      assert.equal(first.ready, true);
      assert.deepEqual(first.healthIssues, ["hero-decode-timeout"]);
      assert.equal(first.heroDecode.status, "pending");
      const second = await evaluate(buildSkinStatusExpression({ decodeTimeoutMs: 10 }));
      assert.equal(second.healthy, false);
      assert.equal(second.heroDecode.reused, true);
      assert.equal(await evaluate("window.__imageCount"), 2);
      // Native decoding still runs; only its successful resolution is gated.
      await evaluate("new Promise((resolve) => setTimeout(resolve, 100))");
      assert.equal(await evaluate("window.__decodeGates.length"), 1);
      await evaluate("window.__delayDecode = false; window.__decodeGates.splice(0).forEach(resolve => resolve())");
      const settled = await evaluate(buildSkinStatusExpression());
      assert.equal(settled.healthy, true);
      assert.equal(settled.heroDecode.status, "decoded");
      assert.equal(await evaluate("window.__imageCount"), 2);
    });

    await t.test("a theme switch while decoding cannot report stale success", async () => {
      await evaluate("window.__delayDecode = true");
      await setHero(`${hero}#in-flight-switch`);
      const pending = evaluate(buildSkinStatusExpression());
      await evaluate("new Promise((resolve) => setTimeout(resolve, 100))");
      assert.equal(await evaluate("window.__decodeGates.length"), 1);
      await evaluate('document.documentElement.dataset.heigeCodexSkin = "replacement-fixture"');
      await setHero("data:image/webp;base64,AAAA");
      await evaluate("window.__delayDecode = false; window.__decodeGates.splice(0).forEach(resolve => resolve())");
      const stale = await pending;
      assert.equal(stale.healthy, false);
      assert.equal(stale.ready, false);
      assert.equal(stale.themeId, "replacement-fixture");
      assert.deepEqual(stale.healthIssues, ["main-not-ready"]);
    });

    await t.test("invalid native image bytes report a failure, never a timeout or cached success", async () => {
      await setHero("data:image/webp;base64,AAAA");
      const failed = await evaluate(buildSkinStatusExpression());
      assert.equal(failed.healthy, false);
      assert.equal(failed.heroDecode.status, "failed");
      assert.ok(failed.healthIssues.some((issue) => ["hero-load-failed", "hero-decode-failed"].includes(issue)));
      assert.ok(!failed.healthIssues.includes("hero-decode-timeout"));
      assert.equal(failed.heroDecode.naturalWidth, 0);
      assert.ok(!JSON.stringify(failed).includes("data:image"));
    });
  } finally {
    try { await session.evaluate(`document.getElementById(${JSON.stringify(frameName)})?.remove()`); }
    finally { session.close(); }
  }
});
