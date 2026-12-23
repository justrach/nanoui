import { chromium } from 'playwright';
import assert from 'node:assert/strict';
import { checkGalleryKeyboard } from './gallery_keyboard.mjs';
import { checkSemantics } from './semantics_browser.mjs';
import { checkWebGL } from './webgl_browser.mjs';
import { checkWorker } from './worker_browser.mjs';
import { serve } from './serve.mjs';
import { chromiumOptions } from './browser_options.mjs';
const host = await serve();
const browser = await chromium.launch(chromiumOptions());
try {
  const context = await browser.newContext({ viewport:{width:420,height:300}, deviceScaleFactor:2 });
  const page = await context.newPage();
  const errors = [];
  page.on('pageerror', e=>errors.push(e.message));
  await page.addInitScript(() => {
    const scissor = GPURenderPassEncoder.prototype.setScissorRect;
    window.damageScissors = 0;
    GPURenderPassEncoder.prototype.setScissorRect = function (...args) {
      window.damageScissors++;
      return scissor.apply(this, args);
    };
  });
  await page.goto(host.url+'/index.html');
  await page.waitForFunction(()=>window.nanoui?.exports.nanoui_web_frames()>1);
  const compare = async () => {
    const png = await page.screenshot({scale:"device"});
    return page.evaluate(async(data)=>{
    const r=window.nanoui, e=r.exports, canvas=document.querySelector('canvas');
    await r.gpu.check();
    const scratch=document.createElement('canvas');scratch.width=canvas.width;scratch.height=canvas.height;
    const bitmap=await createImageBitmap(new Blob([Uint8Array.from(atob(data),c=>c.charCodeAt(0))],{type:'image/png'}));
    const ctx=scratch.getContext('2d');ctx.drawImage(bitmap,0,0);bitmap.close();
    const rgba=ctx.getImageData(0,0,canvas.width,canvas.height).data;
    const ptr=e.nanoui_web_snapshot();
    if(!ptr)throw Error('CPU snapshot failed');
    const bgra=new Uint8Array(e.memory.buffer,ptr,rgba.length);
    let sum=0,worst=0,off=0;
    for(let i=0;i<rgba.length;i++){const c=i%4;const j=c===0?i+2:c===2?i-2:i;const d=Math.abs(rgba[i]-bgra[j]);sum+=d;worst=Math.max(worst,d);off+=Number(d>8);}
    return {mean:sum/rgba.length,worst,off,width:canvas.width,height:canvas.height};
  },png.toString("base64")); };
  { const result=await compare(); console.log(result); assert.ok(result.mean<0.05); }
  assert.equal(await page.evaluate(()=>Number(window.nanoui.exports.counter_value())),0);
  const scissors = await page.evaluate(()=>window.damageScissors);
  const unhovered = await page.screenshot({scale:"device"});
  await page.mouse.move(207,185);
  await page.waitForFunction(before=>window.damageScissors>before,scissors);
  await page.waitForTimeout(300);
  assert.ok((await compare()).mean<0.05, 'damaged hover matches pixels from a full repaint');
  assert.ok(!unhovered.equals(await page.screenshot({scale:"device"})), 'hover changes pixels');
  // Leaving the canvas with no button held clears the hover.
  await page.evaluate(()=>document.querySelector('canvas').dispatchEvent(new PointerEvent('pointerleave',{pointerType:'mouse',buttons:0})));
  await page.waitForTimeout(300);
  assert.ok(unhovered.equals(await page.screenshot({scale:"device"})), 'pointer leave clears hover');
  await page.mouse.click(207,185);
  await page.waitForTimeout(500);
  { const result=await compare(); console.log(result); assert.ok(result.mean<0.05); }
  assert.equal(await page.evaluate(()=>Number(window.nanoui.exports.counter_value())),1);
  const unchanged = await page.evaluate(()=>{
    const r=window.nanoui;
    const before={ui:r.exports.nanoui_web_frames(),gpu:r.gpu.stats.frames};
    r.requestFrame();
    return before;
  });
  await page.waitForFunction(before=>window.nanoui.exports.nanoui_web_frames()>before,unchanged.ui);
  assert.equal(await page.evaluate(()=>window.nanoui.gpu.stats.frames),unchanged.gpu,'unchanged frame skipped GPU submission');
  const before=await page.evaluate(()=>window.nanoui.host.stats.callbacks);
  await page.waitForTimeout(1000);
  assert.equal(await page.evaluate(()=>window.nanoui.host.stats.callbacks),before,'idle callbacks');
  await page.setViewportSize({width:600,height:400});
  await page.waitForTimeout(500);
  const resized=await compare();assert.equal(resized.width,1200);assert.equal(resized.height,800);assert.ok(resized.mean<0.05);
  const generation=await page.evaluate(()=>window.nanoui.gpu.generation);
  await page.evaluate(()=>window.nanoui.host.debugLoseDevice());
  await page.waitForFunction(g=>window.nanoui.gpu.generation>g,generation);
  await page.waitForTimeout(500);
  { const result=await compare(); console.log(result); assert.ok(result.mean<0.05); }
  await page.evaluate(async()=>{await window.nanoui.gpu.check();window.nanoui.destroy();if(window.nanoui.gpu.objects.size!==1)throw Error('GPU handle leak');});
  await page.evaluate(async()=>{
    const {start}=await import('./nanoui.js');const adapter=await navigator.gpu.requestAdapter();
    const device=await adapter.requestDevice();
    const runtime=await start({canvas:document.querySelector('canvas'),url:'./counter.wasm',device});
    if(runtime.device!==device)throw Error('Injected device was replaced');
    window.nanoui=runtime;
  });
  await page.waitForTimeout(200);
  await page.evaluate(async()=>{
    const r=window.nanoui;const old=r.device;
    const adapter=await navigator.gpu.requestAdapter();const next=await adapter.requestDevice();
    // A frame queued before the replacement must not draw while its
    // pipelines compile.
    r.requestFrame();
    await r.setDevice(next);if(r.device!==next||r.gpu.generation!==2)throw Error('Injected replacement failed');
    old.destroy();
  });
  await page.waitForTimeout(300);
  {const result=await compare();assert.ok(result.mean<0.05);}
  await page.evaluate(()=>{const r=window.nanoui;r.destroy();r.device.destroy();});
  await checkWorker(context, host.url, errors);
  const scaleOne=await browser.newContext({viewport:{width:420,height:300},deviceScaleFactor:1});
  const low=await scaleOne.newPage();low.on('pageerror',e=>errors.push(e.message));
  await low.goto(host.url+'/index.html');
  await low.waitForFunction(()=>window.nanoui?.exports.nanoui_web_frames()>1);
  const dimensions=await low.evaluate(async()=>{
    await window.nanoui.gpu.check();
    const c=document.querySelector('canvas');return [c.width,c.height];
  });
  assert.deepEqual(dimensions,[420,300]);
  await low.evaluate(()=>window.nanoui.destroy());await scaleOne.close();
  const gallery = await context.newPage();
  gallery.on('pageerror', e => errors.push(e.message));
  await checkGalleryKeyboard(gallery, host.url);
  await gallery.close();
  const unavailable = await context.newPage();
  await unavailable.addInitScript(() => Object.defineProperty(navigator, 'gpu', { value: undefined }));
  await unavailable.goto(host.url + '/counter.html');
  await unavailable.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
  assert.equal(await unavailable.evaluate(() => window.nanoui.gpu === null), true);
  await unavailable.close();
  // Canvas 2D renders at most at scale 2, even on a DPR 3 phone.
  const dense = await browser.newContext({ viewport: { width: 420, height: 300 }, deviceScaleFactor: 3 });
  const densePage = await dense.newPage();
  await densePage.addInitScript(() => Object.defineProperty(navigator, 'gpu', { value: undefined }));
  await densePage.goto(host.url + '/counter.html');
  await densePage.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
  assert.deepEqual(await densePage.evaluate(() => [window.nanoui.canvas.width, window.nanoui.canvas.height]), [840, 600]);
  await densePage.mouse.click(207, 185);
  await densePage.waitForFunction(() => window.nanoui.exports.counter_value() === 1n);
  await dense.close();
  const failover = await context.newPage();
  failover.on('pageerror', e => errors.push(e.message));
  await failover.goto(host.url + '/counter.html');
  await failover.waitForFunction(() => window.nanoui?.gpu?.stats.frames > 0);
  await failover.mouse.click(207,185);
  await failover.waitForFunction(() => window.nanoui.exports.counter_value() === 1n);
  await failover.evaluate(() => {
    const runtime = window.nanoui;
    const { canvas, gpu } = runtime;
    canvas.focus();
    window.beforeFailover = { runtime, canvas, gpu, frames: runtime.exports.nanoui_web_frames() };
    navigator.gpu.requestAdapter = async () => null;
    runtime.host.debugLoseDevice();
  });
  await failover.waitForFunction(() => !window.nanoui.gpu &&
    window.nanoui.exports.nanoui_web_frames() > window.beforeFailover.frames);
  await failover.evaluate(() => {
    const { runtime, canvas, gpu } = window.beforeFailover;
    if (window.nanoui !== runtime || runtime.device !== undefined || gpu.objects.size !== 0 ||
        gpu.imports.device_generation() !== 0 || canvas.isConnected || document.activeElement !== runtime.canvas)
      throw new Error('Failover did not retain the runtime and focus or retire the lost device');
    if (runtime.exports.counter_value() !== 1n) throw new Error('Counter state was lost');
    const pixels = runtime.canvas.getContext('2d').getImageData(0, 0, 840, 600).data;
    if (!pixels.some((value, i) => i % 4 === 0 && value !== pixels[0]))
      throw new Error('No visible Canvas 2D content');
  });
  await failover.mouse.click(207,185);
  await failover.waitForFunction(() => window.nanoui.exports.counter_value() === 2n);
  await failover.setViewportSize({ width: 360, height: 240 });
  await failover.waitForFunction(() => window.nanoui.canvas.width === 720 && window.nanoui.canvas.height === 480);
  await failover.waitForFunction(async () => {
    const before = window.nanoui.host.stats.callbacks;
    await new Promise(resolve => setTimeout(resolve, 300));
    return window.nanoui.host.stats.callbacks === before;
  });
  await failover.evaluate(() => window.nanoui.destroy());
  await failover.close();

  const composing = await context.newPage();
  composing.on('pageerror', e => errors.push(e.message));
  await composing.goto(host.url + '/gallery.html');
  await composing.waitForFunction(() => window.nanoui?.gpu?.stats.frames > 0);
  await composing.locator('canvas').focus();
  await composing.keyboard.press('Control+k');
  await composing.waitForFunction(() => document.activeElement.tagName === 'TEXTAREA');
  const ime = await composing.context().newCDPSession(composing);
  await ime.send('Input.imeSetComposition', { text: 'も', selectionStart: 1, selectionEnd: 1 });
  await composing.evaluate(async () => {
    window.composingEditor = document.activeElement;
    if (window.composingEditor.style.opacity !== '1') throw new Error('Composition did not start');
    const adapter = await navigator.gpu.requestAdapter();
    const replacement = await adapter.requestDevice();
    replacement.destroy();
    // Stall recovery until the pending input has committed.
    navigator.gpu.requestAdapter = () => new Promise(resolve => {
      window.failRecovery = () => resolve({ features: adapter.features, requestDevice: async () => replacement });
    });
    window.nanoui.host.debugLoseDevice();
  });
  await composing.waitForFunction(() => !!window.failRecovery);
  await ime.send('Input.insertText', { text: '日本' });
  await composing.evaluate(() => window.failRecovery());
  await composing.waitForFunction(() => !window.nanoui.gpu &&
    window.nanoui.exports.gallery_palette_query_bytes() === 6);
  assert.equal(await composing.evaluate(() => document.activeElement === window.composingEditor), true);
  await composing.keyboard.press('Escape');
  await composing.waitForFunction(() => window.nanoui.exports.gallery_palette_query_bytes() === -1 &&
    document.activeElement === window.nanoui.canvas);
  await composing.evaluate(() => window.nanoui.destroy());
  await composing.close();

  await checkWebGL(browser, host.url, errors);
  await checkSemantics(browser, host.url, errors);
  const closing = await context.newPage();
  closing.on('pageerror', e => errors.push(e.message));
  await closing.goto(host.url + '/counter.html');
  await closing.waitForFunction(() => window.nanoui?.gpu?.stats.frames > 0);
  await closing.evaluate(async () => {
    const runtime = window.nanoui;
    const adapter = await navigator.gpu.requestAdapter();
    const device = await adapter.requestDevice();
    navigator.gpu.requestAdapter = () => new Promise(resolve => {
      window.completeRecovery = async () => {
        resolve({ features: adapter.features, requestDevice: async () => device });
        return device.lost;
      };
    });
    runtime.host.debugLoseDevice();
  });
  await closing.waitForFunction(() => !!window.completeRecovery);
  await closing.evaluate(() => {
    const runtime = window.nanoui;
    window.closingCanvas = runtime.canvas;
    runtime.destroy();
    window.completeRecovery().then(info => { window.lateDeviceReason = info.reason; });
  });
  await closing.waitForFunction(() => window.lateDeviceReason === 'destroyed', undefined, { timeout: 5000 });
  assert.equal(await closing.evaluate(() => window.nanoui.canvas === window.closingCanvas &&
    window.nanoui.exports.nanoui_web_frames() === 0), true);
  await closing.close();
  // The surface follows the browser's color scheme, live.
  for (const cpu of [false, true]) {
    const scheme = await browser.newContext({ viewport: { width: 420, height: 300 }, colorScheme: 'dark' });
    const themed = await scheme.newPage();
    themed.on('pageerror', e => errors.push(e.message));
    if (cpu) await themed.addInitScript(() => Object.defineProperty(navigator, 'gpu', { value: undefined }));
    await themed.goto(host.url + '/counter.html');
    await themed.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
    const corner = async () => {
      const png = await themed.locator('canvas').screenshot();
      return themed.evaluate(async data => {
        const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
        const bitmap = await createImageBitmap(new Blob([bytes], { type: 'image/png' }));
        const scratch = new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d');
        scratch.drawImage(bitmap, 0, 0);
        return Array.from(scratch.getImageData(4, 4, 1, 1).data.slice(0, 3));
      }, png.toString('base64'));
    };
    // Polls the drawn pixel rather than waiting a fixed time for the frame.
    const cornerBecomes = async (want, message, tolerance = 0) => {
      let got;
      for (const end = Date.now() + 5000; Date.now() < end; await themed.waitForTimeout(25)) {
        got = await corner();
        if (got.every((v, i) => Math.abs(v - want[i]) <= tolerance)) return;
      }
      assert.deepEqual(got, want, message);
    };
    await cornerBecomes([0x1c, 0x1c, 0x1e], 'dark scheme background');
    await themed.waitForFunction(() => document.documentElement.style.colorScheme === 'dark');
    assert.equal(await themed.evaluate(() => getComputedStyle(document.body).backgroundColor), 'rgb(28, 28, 30)');
    await themed.emulateMedia({ colorScheme: 'light' });
    await cornerBecomes([0xf5, 0xf5, 0xf7], 'light scheme background after a live change');
    await themed.waitForFunction(() => document.documentElement.style.colorScheme === 'light');
    assert.equal(await themed.evaluate(() => getComputedStyle(document.body).backgroundColor), 'rgb(245, 245, 247)');
    await themed.evaluate(() => document.documentElement.style.setProperty('color-scheme', 'light dark', 'important'));
    await themed.emulateMedia({ colorScheme: 'dark' });
    await cornerBecomes([0x1c, 0x1c, 0x1e], 'host still follows a second live change');
    await themed.waitForFunction(() => document.documentElement.style.colorScheme === 'dark');
    await themed.evaluate(() => window.nanoui.destroy());
    assert.equal(await themed.evaluate(() => document.documentElement.style.colorScheme), 'light dark');
    assert.equal(await themed.evaluate(() => document.documentElement.style.getPropertyPriority('color-scheme')), 'important');
    assert.equal(await themed.evaluate(() => document.documentElement.style.getPropertyValue('--nanoui-background')), '');
    await themed.emulateMedia({ colorScheme: 'dark' });
    await themed.goto(host.url + '/appearance-probe.html');
    await themed.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 1 ||
      window.nanoui?.host.stats.callbacks > 1 || document.documentElement.style.colorScheme === 'light');
    await cornerBecomes([0x22, 0x44, 0x66], 'fixed light wins over dark view and browser');
    assert.equal(await themed.evaluate(() => getComputedStyle(document.body).backgroundColor), 'rgb(34, 68, 102)');
    assert.equal(await themed.evaluate(() => document.documentElement.style.colorScheme), 'light');
    await themed.evaluate(() => {
      window.nanoui.exports.appearance_translucent();
      window.nanoui.requestFrame();
    });
    await themed.waitForFunction(() => getComputedStyle(document.body).backgroundColor !== 'rgb(34, 68, 102)');
    assert.equal(await themed.evaluate(() => getComputedStyle(document.body).backgroundColor), 'rgb(123, 123, 124)');
    await cornerBecomes([123, 123, 124], 'translucent root blends to the shell color', 1);
    if (cpu) await themed.evaluate(async () => {
      const { start } = await import('./nanoui.js');
      const canvas = document.createElement('canvas');
      document.body.append(canvas);
      try {
        await start({ canvas, url: './counter.wasm', cpu: true, themeRoot: document.documentElement });
        throw new Error('Second host unexpectedly acquired an active theme root');
      } catch (error) {
        if (!error.message.includes('themeRoot already belongs')) throw error;
      }
      document.documentElement.style.setProperty('color-scheme', 'dark', 'important');
      window.nanoui.destroy();
      if (document.documentElement.style.getPropertyValue('color-scheme') !== 'dark')
        throw new Error('Teardown overwrote the embedder’s updated color scheme');
      const next = await start({ canvas, url: './counter.wasm', cpu: true, themeRoot: document.documentElement });
      next.destroy();
    });
    await scheme.close();
  }
  // Characters no bundled font has are drawn with the browser's fonts.
  const glyphs = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  glyphs.on('pageerror', e => errors.push(e.message));
  await glyphs.addInitScript(() => {
    window.measuredGlyphClusters = [];
    const proto = OffscreenCanvasRenderingContext2D.prototype;
    const measureText = proto.measureText;
    proto.measureText = function(text) {
      if (text.includes('\u20e3')) window.measuredGlyphClusters.push(text);
      return measureText.call(this, text);
    };
  });
  await glyphs.goto(host.url + '/index.html?app=gallery');
  await glyphs.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
  await glyphs.mouse.click(88, 160); // Typography: 日本語, emoji clusters
  await glyphs.waitForFunction(() => window.nanoui.host.stats.fallbackGlyphs >= 4);
  assert.ok(await glyphs.evaluate(() => window.measuredGlyphClusters.includes('1️⃣')));
  await glyphs.close();
  // Without OffscreenCanvas they stay boxes, and the frame still finishes.
  const bare = await browser.newPage({ viewport: { width: 1200, height: 900 } });
  bare.on('pageerror', e => errors.push(e.message));
  await bare.addInitScript(() => {
    delete globalThis.OffscreenCanvas;
    window.bareErrors = [];
    addEventListener('error', e => window.bareErrors.push(e.message));
  });
  await bare.goto(host.url + '/index.html?app=gallery');
  await bare.waitForFunction(() => window.nanoui?.exports.nanoui_web_frames() > 0);
  const bareFrames = await bare.evaluate(() => window.nanoui.exports.nanoui_web_frames());
  await bare.mouse.click(88, 160);
  await bare.waitForFunction(n => window.bareErrors.length > 0 || window.nanoui.exports.nanoui_web_frames() > n + 1, bareFrames);
  assert.deepEqual(await bare.evaluate(() => [window.bareErrors, window.nanoui.host.stats.fallbackGlyphs]), [[], undefined]);
  await bare.close();
  assert.deepEqual(errors,[]);
  console.log('PASS canvas, click, idle, resize/DPR, device loss, disposal, Worker input, idle, keyboard, recovery, decline and teardown, Gallery keyboard, Canvas 2D startup, Canvas 2D scale cap, live Canvas 2D failover, WebGL2 pixels, context loss and failover, IME across failover, password editor, ARIA states, focus in a tap, overlay placement, teardown during recovery, system color scheme, browser fallback glyphs');
} finally { await browser.close(); await host.close(); }
