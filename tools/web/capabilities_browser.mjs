// Focused Playwright browser verification for WASM capability boundaries (#386):
// external file drops, gesture-gated general clipboard, bounded persistence across
// reload, and Worker DOM/clipboard/storage non-ownership under WebGPU and Canvas 2D.
import assert from "node:assert/strict";
import { chromiumOptions } from "./browser_options.mjs";
import { serve } from "./serve.mjs";

const { chromium } = await import(process.env.NANOUI_PLAYWRIGHT_MODULE ?? "playwright");
const browser = await chromium.launch(chromiumOptions());
let server;

const workerTestScript = `
import { bindFileDrop, createClipboard, createStorage } from "./capabilities.js";
self.onmessage = async () => {
  const drop = bindFileDrop(null);
  const clip = createClipboard(globalThis.document);
  const storage = createStorage(globalThis.localStorage);
  self.postMessage({
    dropOk: drop.ok,
    dropReason: drop.reason,
    clipWrite: await clip.writeText("x"),
    clipRead: await clip.readText(),
    storageGet: storage.get("k"),
    storageSet: storage.set("k", "v"),
  });
};
`;

try {
  server = await serve();
  for (const cpu of [false, true]) {
    const context = await browser.newContext({ viewport: { width: 460, height: 360 } });
    const page = await context.newPage();
    const errors = [];
    page.on("pageerror", e => errors.push(e.message));

    await page.addInitScript(useCpu => {
      if (useCpu) Object.defineProperty(navigator, "gpu", { value: undefined });
      // In-memory mock clipboard strictly scoped to this isolated test context.
      window.__mockClip = { value: "", allow: true, calls: 0 };
      Object.defineProperty(Navigator.prototype, "clipboard", {
        configurable: true,
        get() {
          return {
            async writeText(text) {
              window.__mockClip.calls++;
              if (!window.__mockClip.allow) throw new DOMException("Denied", "NotAllowedError");
              window.__mockClip.value = String(text);
            },
            async readText() {
              window.__mockClip.calls++;
              if (!window.__mockClip.allow) throw new DOMException("Denied", "NotAllowedError");
              return window.__mockClip.value;
            },
          };
        },
      });
    }, cpu);

    await page.route("**/capabilities-worker-test.js", route =>
      route.fulfill({ contentType: "text/javascript", body: workerTestScript }),
    );

    await page.goto(server.url + "/capabilities.html");
    await page.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
    assert.equal(await page.evaluate(() => !window.nanoui.gpu), cpu);

    // 1. Gesture-gated clipboard without active userActivation must fail cleanly without calling mock.
    const noGesture = await page.evaluate(async () => {
      const orig = Object.getOwnPropertyDescriptor(Navigator.prototype, "userActivation");
      Object.defineProperty(navigator, "userActivation", {
        configurable: true,
        get: () => ({ isActive: false, hasBeenActive: false }),
      });
      try {
        return await window.nanouiCaps.writeClipDirect("early");
      } finally {
        if (orig) Object.defineProperty(navigator, "userActivation", orig);
        else delete navigator.userActivation;
      }
    });
    assert.deepEqual(noGesture, { ok: false, reason: "gesture_required" });
    assert.equal(await page.evaluate(() => window.__mockClip.calls), 0);
    await page.getByText("ClipR:0 ClipW:0 ClipText: ClipErr:gesture_required", { exact: true }).waitFor();

    // 2. External file drop boundaries: hover, leave cancel, valid drop, oversized reject, non-file ignore.
    const hover = await page.evaluate(() => {
      const canvas = document.querySelector("canvas");
      const dt = new DataTransfer();
      dt.items.add(new File(["hello"], "hover.txt", { type: "text/plain" }));
      const ev = new DragEvent("dragover", { bubbles: true, cancelable: true, dataTransfer: dt });
      canvas.dispatchEvent(ev);
      return { prevented: ev.defaultPrevented, hover: window.nanoui.exports.cap_drop_hover() };
    });
    assert.deepEqual(hover, { prevented: true, hover: 1 });

    await page.evaluate(() => {
      const canvas = document.querySelector("canvas");
      canvas.dispatchEvent(new DragEvent("dragleave", { bubbles: true }));
    });
    assert.equal(await page.evaluate(() => window.nanoui.exports.cap_drop_hover()), 0);

    await page.evaluate(() => {
      const canvas = document.querySelector("canvas");
      const dt = new DataTransfer();
      dt.items.add(new File(["hello world"], "note.txt", { type: "text/plain" }));
      canvas.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt }));
    });
    await page.getByText("Drops:1 bytes:11 hover:false", { exact: true }).waitFor();
    await page.getByText("DropFile:note.txt DropErr:", { exact: true }).waitFor();

    // Oversized file (> 256B cap) must reject without altering prior drop bytes/count.
    await page.evaluate(() => {
      const canvas = document.querySelector("canvas");
      const dt = new DataTransfer();
      dt.items.add(new File([new Uint8Array(257)], "huge.bin", { type: "application/octet-stream" }));
      canvas.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt }));
    });
    await page.getByText("DropFile:note.txt DropErr:too_large", { exact: true }).waitFor();
    assert.equal(await page.evaluate(() => window.nanoui.exports.cap_drop_count()), 1);
    assert.equal(await page.evaluate(() => window.nanoui.exports.cap_drop_bytes()), 11);

    // Non-file text drag/drop must be ignored without preventDefault or incrementing drops.
    const textDrop = await page.evaluate(() => {
      const canvas = document.querySelector("canvas");
      const dt = new DataTransfer();
      dt.setData("text/plain", "not a file");
      const ev = new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: dt });
      canvas.dispatchEvent(ev);
      return { prevented: ev.defaultPrevented, count: window.nanoui.exports.cap_drop_count() };
    });
    assert.deepEqual(textDrop, { prevented: false, count: 1 });

    // 3. Trusted gesture clipboard write/read, too_large, and permission_denied handling.
    await page.locator("#copy-note").click();
    await page.locator("#paste-note").click();
    await page.getByText("ClipR:1 ClipW:1 ClipText:from wasm cap ClipErr:", { exact: true }).waitFor();
    assert.equal(await page.evaluate(() => window.__mockClip.value), "from wasm cap");

    const clipTooLarge = await page.evaluate(() => window.nanouiCaps.writeClipDirect("y".repeat(40)));
    assert.deepEqual(clipTooLarge, { ok: false, reason: "too_large" });
    await page.getByText("ClipR:1 ClipW:1 ClipText:from wasm cap ClipErr:too_large", { exact: true }).waitFor();

    await page.evaluate(() => { window.__mockClip.allow = false; });
    await page.locator("#copy-note").click();
    await page.getByText("ClipR:1 ClipW:1 ClipText:from wasm cap ClipErr:permission_denied", { exact: true }).waitFor();

    // 4. Bounded persistence: WASM Increment -> Save -> full page.reload() -> quota overflow preserves old value.
    const inc = page.getByRole("button", { name: "Increment" });
    await inc.focus();
    await page.keyboard.press("Enter");
    await page.getByText("Count: 1", { exact: true }).waitFor();
    await page.locator("#save-count").click();
    await page.waitForTimeout(50);

    await page.reload();
    await page.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
    await page.getByText("Count: 1", { exact: true }).waitFor();
    assert.equal(await page.evaluate(() => window.nanoui.exports.cap_count()), 1);

    await page.locator("#save-oversized").click();
    await page.getByText("StorageErr:quota_exceeded", { exact: true }).waitFor();
    assert.deepEqual(await page.evaluate(() => window.nanouiCaps.readStorage("count")), { ok: true, value: "1" });

    // Storage SecurityError fallback leaves state intact without uncaught errors.
    await page.evaluate(() => {
      Storage.prototype.setItem = () => { throw new DOMException("blocked", "SecurityError"); };
    });
    await page.locator("#save-count").click();
    await page.getByText("StorageErr:storage_unavailable", { exact: true }).waitFor();

    // 5. Dedicated Worker non-ownership check.
    const workerOutcome = await page.evaluate(() => new Promise(resolve => {
      const w = new Worker("./capabilities-worker-test.js", { type: "module" });
      w.onmessage = ({ data }) => { w.terminate(); resolve(data); };
      w.postMessage("run");
    }));
    assert.deepEqual(workerOutcome, {
      dropOk: false,
      dropReason: "unavailable",
      clipWrite: { ok: false, reason: "worker_unsupported" },
      clipRead: { ok: false, reason: "worker_unsupported" },
      storageGet: { ok: false, reason: "worker_unsupported" },
      storageSet: { ok: false, reason: "worker_unsupported" },
    });

    // Idle check: callbacks do not churn when idle.
    await page.waitForTimeout(250);
    const cbBefore = await page.evaluate(() => window.nanoui.host.stats.callbacks);
    await page.waitForTimeout(250);
    assert.equal(await page.evaluate(() => window.nanoui.host.stats.callbacks), cbBefore);

    assert.deepEqual(errors, []);
    console.log(`PASS capabilities boundaries (drop, clipboard, storage, worker) on ${cpu ? "Canvas 2D" : "WebGPU"}`);
    await page.evaluate(() => window.nanoui.destroy());
    await page.close();
    await context.close();
  }
} finally {
  await browser.close();
  await server?.close();
}
