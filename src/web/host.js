import { createFilePicker } from "./files.js";
import { bindInput } from "./input.js";
import { createSemantics } from "./semantics.js";

// How long a lost WebGL2 context may take to come back. Browsers try again
// about once a second, and give up on a GPU that keeps failing.
const restoreMs = 5000;

// Canvas lifecycle and event delivery. Applications opt in to keyboard
// events so they can keep the browser's own shortcuts where appropriate.
// Characters no registered font has are drawn with the browser's fonts.
let glyphCanvas, glyphContext;
const themeOwners = new WeakMap();
const glyphDecoder = new TextDecoder();
const glyphFont = px => `${px}px system-ui, -apple-system, "Segoe UI", "Noto Sans", "Noto Sans CJK SC", "PingFang SC", "Hiragino Sans", "Microsoft YaHei", sans-serif`;
// Without OffscreenCanvas (or its 2D context) there is no fallback: the
// helpers answer 0 and those characters stay missing-glyph boxes.
function glyphs() {
  if (glyphContext === undefined) {
    glyphContext = null;
    try {
      if (typeof OffscreenCanvas === "function") {
        glyphCanvas = new OffscreenCanvas(64, 64);
        glyphContext = glyphCanvas.getContext("2d", { willReadFrequently: true }) ?? null;
      }
    } catch { glyphContext = null; }
  }
  return glyphContext;
}

export function createHost(canvas, options = {}) {
  const decoder = new TextDecoder();
  const themeStyle = options.themeRoot?.style;
  const themeProperties = ['color-scheme', '--nanoui-background'];
  let previousTheme, appliedTheme;
  const files = canvas.ownerDocument ? createFilePicker(canvas.ownerDocument) : null;
  let semantics, zigFile;
  let cpu = options.cpu;
  let webgl = false, webglFallback = options.webglFallback && !options.forceCpu;
  let lastResize;
  let runtime, context, frame = null, timer = null, unbindInput, unbindScheme, unbindContext;
  let stopped = false, lost = false, paused = true, generation = 0, forceRecovery = false;
  let inputEvents = [];
  const unwind = Symbol("nanoui.run");
  const stats = { callbacks: 0 };
  const raf = options.requestAnimationFrame ?? globalThis.requestAnimationFrame.bind(globalThis);
  const glyphText = (ptr, len) => glyphDecoder.decode(new Uint8Array(runtime.exports.memory.buffer, ptr, len));
  const caf = options.cancelAnimationFrame ?? globalThis.cancelAnimationFrame.bind(globalThis);
  function request() {
    if (stopped || lost || paused || frame !== null) return;
    if (timer !== null) { clearTimeout(timer); timer = null; }
    frame = raf(time => {
      frame = null;
      stats.callbacks++;
      // A device replacement pauses until its pipelines compile; a frame
      // queued before it must not draw with the placeholders.
      if (!stopped && !lost && !paused) {
        // Preserve button transitions across frames. A quick down/up in
        // one browser task must still produce a pressed frame for drags.
        while (inputEvents.length) {
          const event = inputEvents.shift();
          if (event[0] === "pinch") runtime.exports.nanoui_web_pinch(...event.slice(1));
          else if (event[0] === "key") runtime.exports.nanoui_web_key(...event.slice(1));
          else if (event[0] === "access") runtime.exports.nanoui_web_access(...event.slice(1));
          else if (event[0] === "text") {
            const [, id, bytes, cut] = event;
            if (bytes.length <= 65536) {
              const e = runtime.exports;
              new Uint8Array(e.memory.buffer, e.nanoui_web_text_buffer(), bytes.length).set(bytes);
              e.nanoui_web_text(id, bytes.length, cut);
            }
          } else runtime.exports.nanoui_web_pointer(...event);
          if (event[0] !== 0 && !(event[0] === "key" && event[1] === 3)) break;
        }
        const submitted = runtime.gpu?.stats.frames;
        const more=runtime.exports.nanoui_web_frame(time);
        const sample=runtime.gpu?.stats.samples.at(-1);
        if(sample && runtime.gpu?.stats.frames !== submitted)sample.log_index=runtime.exports.nanoui_web_last_record();
        if(more || inputEvents.length)request();
      }
    });
  }
  function after(ms) {
    if (stopped || lost || frame !== null || timer !== null) return;
    timer = setTimeout(() => { timer = null; request(); }, Math.max(0, ms));
  }
  function resize(width, height, scale = options.scale ?? globalThis.devicePixelRatio ?? 1) {
    if (stopped || !runtime) return;
    if (width === undefined) {
      const rect = canvas.getBoundingClientRect?.();
      width = Math.round((rect?.width ?? canvas.width / scale) * scale);
      height = Math.round((rect?.height ?? canvas.height / scale) * scale);
    }
    if (![width, height, scale].every(Number.isFinite) || width < 1 || height < 1 || scale <= 0) return;
    lastResize = [width, height, scale];
    // Phones report DPR 3; the CPU raster costs per pixel, so it renders at
    // most at cpuMaxScale and the browser scales the canvas up.
    const cpuMaxScale = options.cpuMaxScale ?? 2;
    if (cpu && scale > cpuMaxScale) {
      const ratio = cpuMaxScale / scale;
      width = Math.max(1, Math.round(width * ratio));
      height = Math.max(1, Math.round(height * ratio));
      scale = cpuMaxScale;
    }
    if (cpu && width * height > 4096 * 4096) {
      const ratio = Math.sqrt((4096 * 4096) / (width * height));
      width = Math.max(1, Math.floor(width * ratio));
      height = Math.max(1, Math.floor(height * ratio));
      scale *= ratio;
    }
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
    runtime.exports.nanoui_web_resize(width, height, scale);
  }
  function pointer(kind, x, y, button = 0, mods = 0, clicks = 1) {
    if (stopped || lost) return;
    const event=[kind,x,y,button,mods,clicks];
    if(kind===0 && inputEvents.at(-1)?.[0]===0)inputEvents[inputEvents.length-1]=event;
    else inputEvents.push(event);
    request();
  }
  function pinch(x, y, factor, dx = 0, dy = 0) {
    if (stopped || lost || !Number.isFinite(factor) || factor <= 0) return;
    const last = inputEvents.at(-1);
    if (last?.[0] === "pinch") {
      last[1] = x;
      last[2] = y;
      last[3] *= factor;
      last[4] += dx;
      last[5] += dy;
    } else inputEvents.push(["pinch", x, y, factor, dx, dy]);
    request();
  }
  function wheel(x, y, dx, dy) {
    if (!stopped && !lost) runtime.exports.nanoui_web_wheel(x, y, dx, dy);
  }
  function key(kind, code, mods, typed = 0) {
    if (stopped) return;
    if (kind === 2) {
      // If focus is gone, releases still need to arrive after recovery.
      if (lost) inputEvents.length = 0;
    } else if (lost) return;
    inputEvents.push(["key", kind, code, mods, typed]);
    request();
  }
  async function pickFromZig(id, options) {
    if (!files || stopped || zigFile) return;
    const e = runtime.exports;
    const token = e.nanoui_web_file_begin(id) >>> 0;
    if (!token) return;
    const request = { token, abort: new AbortController() };
    zigFile = request;
    let status = 2;
    try {
      const file = await files.pickFile({
        accept: options.accept,
        maxBytes: options.max_bytes,
        signal: request.abort.signal,
      });
      if (zigFile !== request || stopped) return;
      status = 0;
      if (file) {
        const name = new TextEncoder().encode(file.name);
        if (name.length === 0 || name.length > 4096) {
          status = 2;
        } else {
          const ptr = e.nanoui_web_file_reserve(token, name.length, file.bytes.length);
          status = 4;
          if (ptr) {
            const out = new Uint8Array(e.memory.buffer, ptr, name.length + file.bytes.length);
            out.set(name);
            out.set(file.bytes, name.length);
            status = 1;
          }
        }
      }
    } catch (error) {
      if (error instanceof RangeError) status = 3;
      else if (error.name === "InvalidStateError") status = 5;
      else if (error.name === "NotAllowedError") status = 6;
    } finally {
      if (zigFile === request) {
        zigFile = null;
        if (!stopped) e.nanoui_web_file_finish(token, status);
      }
    }
  }

  function configure() {
    context.configure({ device: runtime.gpu.device, format: options.format,
      alphaMode: "opaque", usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_SRC | GPUTextureUsage.COPY_DST });
    runtime.gpu.setCanvas(context);
  }
  function cancelFrame() {
    if (frame !== null) { caf(frame); frame = null; }
    if (timer !== null) { clearTimeout(timer); timer = null; }
  }
  function detachListeners() {
    unbindInput?.();
    unbindInput = null;
    unbindScheme?.();
    unbindScheme = null;
    unbindContext?.();
    unbindContext = null;
  }
  // Null where the browser or the build (without -Dwebgl) has no WebGL2: the
  // canvas has no context then and can still take a 2D one.
  function webglContext(target) {
    if (!webglFallback || !runtime.exports.nanoui_web_use_webgl) return null;
    return target.getContext("webgl2", { alpha: false, antialias: false, depth: false });
  }
  function useFallback(replacement) {
    const nextWebgl = webglContext(replacement);
    const nextContext = nextWebgl ?? (options.cpuFallback ? replacement.getContext("2d", { alpha: false }) : null);
    if (!nextContext) return false;
    const previous = canvas;
    const restoreFocus = previous.ownerDocument?.activeElement === previous;
    if (nextWebgl) {
      runtime.webgl.setContext(nextWebgl);
      if (runtime.exports.nanoui_web_use_webgl()) {
        webglFallback = false;
        return false;
      }
    } else runtime.exports.nanoui_web_use_cpu();
    const gpu = runtime.gpu;
    if (gpu) {
      const device = gpu.device;
      context.unconfigure();
      gpu.retire();
      device.destroy();
      runtime.gpu = null;
    }
    webgl = !!nextWebgl;
    cpu = !webgl;
    lost = false;
    detachListeners();
    if (previous.ownerDocument) {
      replacement.style.touchAction = previous.style.touchAction;
      previous.replaceWith(replacement);
    }
    canvas = replacement;
    context = nextContext;
    semantics?.setCanvas(replacement);
    host.listen();
    if (restoreFocus) replacement.focus({ preventScroll: true });
    request();
    return true;
  }
  async function recoverOnFallback(operation, error) {
    if (stopped || operation !== generation) return;
    const triedWebgl = webglFallback;
    if (webglFallback || options.cpuFallback) {
      // A canvas keeps its context type. In a Worker, the embedder must
      // transfer a fresh canvas from the page that owns the visible element.
      try {
        const replacement = canvas.ownerDocument
          ? canvas.parentNode && canvas.cloneNode(false)
          : await options.replaceOffscreenCanvas?.();
        if (stopped || operation !== generation) return;
        if (replacement && replacement !== canvas && useFallback(replacement)) return;
      } catch (fallbackError) {
        error = fallbackError;
      }
    }
    // That canvas has a WebGL2 context now, so Canvas 2D needs another.
    if (triedWebgl && !webglFallback) return recoverOnFallback(operation, new Error("Could not create WebGL2 renderer"));
    options.onError?.(error);
  }
  function loseRenderer() {
    lost = true;
    runtime.exports.nanoui_web_device_lost();
    cancelFrame();
    // A release can arrive while rendering is suspended. Preserve input
    // already committed by the browser's semantic editor.
    runtime.exports.nanoui_web_cancel_input();
    inputEvents = inputEvents.filter(([kind]) => kind === "text" || kind === "access");
  }
  // The browser takes a WebGL2 context away and gives the same one back.
  function watchContext() {
    const target = canvas, gl = context;
    let waiting = null;
    generation++;
    const onLost = event => {
      event.preventDefault(); // Without this it is never restored.
      loseRenderer();
      clearTimeout(waiting);
      waiting = setTimeout(giveUp, restoreMs);
      options.onDeviceLost?.({ reason: "unknown", message: event.statusMessage });
    };
    const onRestored = () => {
      clearTimeout(waiting);
      startWebgl();
    };
    const giveUp = async () => {
      webglFallback = false;
      // A context restored while the page supplies a canvas comes too late.
      target.removeEventListener("webglcontextrestored", onRestored);
      await recoverOnFallback(generation, new Error("The browser did not restore the WebGL2 context"));
      if (stopped || canvas !== target) return;
      // Without Canvas 2D, a late context is still better than none.
      target.addEventListener("webglcontextrestored", onRestored);
      if (!gl.isContextLost()) onRestored();
    };
    target.addEventListener("webglcontextlost", onLost);
    target.addEventListener("webglcontextrestored", onRestored);
    unbindContext = () => {
      clearTimeout(waiting);
      target.removeEventListener("webglcontextlost", onLost);
      target.removeEventListener("webglcontextrestored", onRestored);
    };
  }
  // At startup, and again when a lost context is restored.
  async function startWebgl(atStart = false) {
    if (!webgl) return;
    lost = !!runtime.exports.nanoui_web_use_webgl();
    if (!lost) return request();
    webglFallback = false;
    const error = new Error("Could not create WebGL2 renderer");
    if (atStart && !options.cpuFallback) throw error;
    await recoverOnFallback(generation, error);
  }
  function watchDevice() {
    const device = runtime.gpu.device;
    const current = ++generation;
    device.lost.then(async info => {
      if (stopped || current !== generation) return;
      loseRenderer();
      const recover = info.reason !== "destroyed" || forceRecovery;
      forceRecovery = false;
      options.onDeviceLost?.(info);
      if (options.ownsDevice && recover && !stopped && current === generation) {
        let operation = current;
        try {
          const next = await options.acquireDevice();
          if (stopped || current !== generation) {
            next.destroy();
            return;
          }
          operation = ++generation;
          await replaceDevice(next, operation);
        } catch (error) {
          await recoverOnFallback(operation, error);
        }
      }
    });
  }
  async function replaceDevice(device, operation) {
    paused = true;
    cancelFrame();
    const previous = runtime.device;
    runtime.gpu.setDevice(device);
    if (options.ownsDevice && previous !== device) previous.destroy();
    configure();
    if (runtime.exports.nanoui_web_device()) throw new Error("Could not recreate WebGPU renderer");
    await Promise.race([
      runtime.gpu.ready(),
      device.lost.then(info => { throw new Error(info.message || "Replacement WebGPU device was lost"); }),
    ]);
    if (stopped || operation !== generation) return;
    lost = false; paused = false;
    watchDevice();
    request();
  }
  async function setDevice(device) {
    if (stopped) return;
    if (cpu || webgl) throw new Error(`The canvas is using its ${webgl ? "WebGL2" : "CPU"} renderer`);
    await replaceDevice(device, ++generation);
  }
  const host = {
    get canvas() { return canvas; },
    get renderer() { return webgl ? "WebGL2" : cpu ? "Canvas 2D" : "WebGPU"; },
    pickFile: options => files?.pickFile(options) ?? Promise.reject(new Error("File picking requires a document")),
    pickFileBlob: options => files?.pickFileBlob(options) ?? Promise.reject(new Error("File picking requires a document")),
    stats, unwind, requestFrame: request, resize, pointer, wheel, pinch, key, setDevice, startWebgl,
    imports: {
      cancel_file(token) {
        if (zigFile?.token !== (token >>> 0)) return;
        const request = zigFile;
        zigFile = null;
        request.abort.abort();
      },
      cpu_backend: () => Number(cpu),
      webgl_backend: () => Number(webgl),
      semantics_enabled: () => Number(!!semantics),
      publish_semantics(ptr, len) {
        const bytes = new Uint8Array(runtime.exports.memory.buffer, ptr, len);
        semantics?.publish(decoder.decode(bytes));
      },
      present_cpu(ptr, width, height) {
        if (!context || stopped) return;
        // Zig wrote opaque RGBA; ImageData can view WASM memory directly.
        const pixels = new Uint8ClampedArray(runtime.exports.memory.buffer, ptr, width * height * 4);
        context.putImageData(new ImageData(pixels, width, height), 0, 0);
      },
      prefers_dark: () => Number(!!globalThis.matchMedia?.("(prefers-color-scheme: dark)").matches),
      page_theme(dark, r, g, b, alpha) {
        if (!themeStyle) return;
        const channels = [r, g, b].map(c => Math.round(255 * Math.max(0, Math.min(1, c))));
        if (appliedTheme) themeProperties.forEach((name, index) => {
          const value = themeStyle.getPropertyValue(name);
          const priority = themeStyle.getPropertyPriority(name);
          if (value !== appliedTheme[index] || priority) previousTheme[index] = [name, value, priority];
        });
        themeStyle.setProperty("color-scheme", dark ? "dark" : "light");
        themeStyle.setProperty("--nanoui-background", `rgba(${channels.join(", ")}, ${alpha})`);
        appliedTheme = themeProperties.map(name => themeStyle.getPropertyValue(name));
      },
      request_frame: request, request_after: after, now_ms: () => performance.now(), run_forever() { throw unwind; },
      glyph_measure(ptr, len, size) {
        const g = glyphs();
        if (!g) return 0;
        g.font = glyphFont(size);
        return g.measureText(glyphText(ptr, len)).width;
      },
      glyph_box(ptr, len, px, out) {
        const g = glyphs();
        if (!g) return 0;
        g.font = glyphFont(px);
        const m = g.measureText(glyphText(ptr, len));
        const left = Math.ceil(m.actualBoundingBoxLeft ?? 0) + 1;
        const right = Math.ceil(m.actualBoundingBoxRight ?? m.width) + 1;
        const ascent = Math.ceil(m.actualBoundingBoxAscent ?? m.fontBoundingBoxAscent ?? px * 0.9) + 1;
        const descent = Math.ceil(m.actualBoundingBoxDescent ?? m.fontBoundingBoxDescent ?? px * 0.25) + 1;
        new Float32Array(runtime.exports.memory.buffer, out, 4).set([left + right, ascent + descent, ascent, left]);
        return 1;
      },
      glyph_draw(ptr, len, px, out, width, height, ascent, left) {
        const g = glyphs();
        if (!g) return 0;
        stats.fallbackGlyphs = (stats.fallbackGlyphs ?? 0) + 1;
        if (glyphCanvas.width < width) glyphCanvas.width = width;
        if (glyphCanvas.height < height) glyphCanvas.height = height;
        g.clearRect(0, 0, width, height);
        g.font = glyphFont(px);
        g.fillStyle = "#fff";
        g.textBaseline = "alphabetic";
        g.fillText(glyphText(ptr, len), left, ascent);
        const pixels = g.getImageData(0, 0, width, height).data;
        new Uint8Array(runtime.exports.memory.buffer, out, width * height * 4).set(pixels);
        return 1;
      },
    },
    attach(value) {
      runtime = value;
      if (themeStyle) {
        if (themeOwners.has(themeStyle)) throw new Error("This themeRoot already belongs to a NanoUI host");
        previousTheme = themeProperties.map(name => [name, themeStyle.getPropertyValue(name), themeStyle.getPropertyPriority(name)]);
        themeOwners.set(themeStyle, host);
      }
      if (options.semantics && canvas.ownerDocument) {
        semantics = createSemantics(canvas, event => {
          if (stopped) return;
          inputEvents.push(event);
          request();
        }, pickFromZig);
      }
      if (cpu) {
        context = webglContext(canvas);
        if (context) {
          runtime.webgl.setContext(context);
          webgl = true;
          cpu = false;
          return;
        }
        if (webglFallback && !options.cpuFallback) throw new Error("WebGPU and WebGL2 are unavailable", { cause: options.deviceError });
        context = canvas.getContext("2d", { alpha: false });
        if (!context) throw new Error("Canvas 2D context is unavailable");
        return;
      }
      context = canvas.getContext("webgpu");
      if (!context) throw new Error("Canvas WebGPU context is unavailable");
      configure();
      runtime.gpu.onTiming(sample=>{
        if(sample.log_index!==undefined && sample.log_index!==0xffffffff)runtime.exports.nanoui_web_gpu_time(sample.log_index,sample.gpu_ms);
      });
      watchDevice();
    },
    listen() {
      paused = false;
      if (webgl) watchContext();
      resize(...(lastResize ?? [options.width, options.height, options.scale]));
      if (canvas.getBoundingClientRect) {
        unbindInput = bindInput(canvas, { pointer, pinch, wheel, key, resize }, {
          keyboard: options.keyboard,
          keyTargets: semantics ? [canvas, semantics.root] : [canvas],
          scale: options.scale,
          focusAt: (x, y) => semantics?.editorAt(x, y),
        });
        if (globalThis.matchMedia) {
          const schemeMedia = matchMedia("(prefers-color-scheme: dark)");
          const onScheme = () => runtime.exports.nanoui_web_theme_changed?.();
          schemeMedia.addEventListener("change", onScheme);
          unbindScheme = () => schemeMedia.removeEventListener("change", onScheme);
        }
      }
    },
    debugLoseDevice() { forceRecovery = true; runtime.gpu.device.destroy(); },
    destroy() {
      if (stopped) return;
      stopped = true; generation++;
      if (themeStyle && themeOwners.get(themeStyle) === host) {
        themeOwners.delete(themeStyle);
        if (appliedTheme) previousTheme.forEach(([name, value, priority], index) => {
          if (themeStyle.getPropertyValue(name) === appliedTheme[index] && !themeStyle.getPropertyPriority(name))
            themeStyle.setProperty(name, value, priority);
        });
      }
      inputEvents.length=0;
      cancelFrame();
      detachListeners();
      files?.destroy();
      zigFile = null;
      semantics?.destroy();
      runtime?.exports.nanoui_web_destroy();
      context?.unconfigure?.();
      runtime?.gpu?.dispose();
      if (options.ownsDevice) runtime?.device?.destroy();
    },
  };
  return host;
}
