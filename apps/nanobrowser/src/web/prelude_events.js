// Events: DOMException, Event base, EventTarget, Window.event, and dispatch, in JS.
// Listeners live on the target under a hidden symbol using Object.create(null) maps.
// Event subclasses and native hooks live in `prelude_events_sub.js`.
(function ($, g) {
"use strict";
const def = (o, name, v) => $.defHidden(o, name, v);
$.def = def;
$.ep = 0;

const codes = { IndexSizeError: 1, HierarchyRequestError: 3, WrongDocumentError: 4, InvalidCharacterError: 5, NoModificationAllowedError: 7, NotFoundError: 8, NotSupportedError: 9, InvalidStateError: 11, SyntaxError: 12, InvalidModificationError: 13, NamespaceError: 14, InvalidAccessError: 15, SecurityError: 18, NetworkError: 19, AbortError: 20, QuotaExceededError: 22, TimeoutError: 23, DataCloneError: 25 };

class DOMException extends Error {
  constructor(message = "", name = "Error") {
    super(message);
    def(this, "name", String(name));
    def(this, "code", codes[name] || 0);
  }
}
def(g, "DOMException", DOMException);
$.hook("domException", (message, name) => new DOMException(message, name));

const F_STOP = 1, F_STOP_NOW = 2, F_PASSIVE = 4, F_ACTIVE = 8, F_CANCELED = 16, F_COMPOSED = 32, F_HAS_INLINE = 64;
const F_CTRL = 128, F_SHIFT = 256, F_ALT = 512, F_META = 1024, F_REPEAT = 2048, F_COMPOSING = 4096, F_NOT_PRIMARY = 8192, F_VIEW_WIN = 16384;

// Private state also brands events from another same-origin realm (`prelude_frames.js`).
const STATE = Symbol("state");
const state = $.eventState = (event) => {
  const s = event && event[STATE];
  return (s && s.owner === event ? s : null) || $.remoteEventState?.(event);
};
const reqState = (event) => {
  const s = state(event);
  if (!s) throw new TypeError("Illegal invocation");
  return s;
};
const matOf = (slot) => $.materializePath(slot);

class Event {
  constructor(type, init) {
    if (arguments.length === 0) throw new TypeError("Event: 1 argument required");
    def(this, STATE, { owner: this, f: init && init.composed ? F_COMPOSED : 0, slot: -1, path: null, activePath: null, mat: null, ext: null, ts: $.now() });
    this.type = String(type);
    this.bubbles = !!(init && init.bubbles);
    this.cancelable = !!(init && init.cancelable);
    this.target = null;
    this.currentTarget = null;
    this.eventPhase = 0;
    this.isTrusted = false;
  }
  get composed() { return (reqState(this).f & F_COMPOSED) !== 0; }
  set composed(v) { const st = reqState(this); if (v) st.f |= F_COMPOSED; else st.f &= ~F_COMPOSED; }
  get timeStamp() { return reqState(this).ts; }
  set timeStamp(v) { reqState(this).ts = v; }
  get defaultPrevented() { return (state(this).f & F_CANCELED) !== 0; }
  get srcElement() { return this.target; }
  get cancelBubble() { return (state(this).f & F_STOP) !== 0; }
  set cancelBubble(v) { if (v) state(this).f |= F_STOP; }
  get returnValue() { return (state(this).f & F_CANCELED) === 0; }
  set returnValue(v) { if (!v) this.preventDefault(); }
  stopPropagation() { state(this).f |= F_STOP; }
  stopImmediatePropagation() { state(this).f |= F_STOP | F_STOP_NOW; }
  preventDefault() { const st = state(this); if (this.cancelable && (st.f & F_PASSIVE) === 0) st.f |= F_CANCELED; }
  composedPath() {
    const st = state(this);
    let p = st.path;
    if (!p && st.slot >= 0 && st.mat) p = st.path = st.mat(st.slot) || st.activePath;
    return p ? p.slice() : [];
  }
  initEvent(type, bubbles, cancelable) {
    const st = state(this);
    if (st.f & F_ACTIVE) return;
    this.type = String(type);
    this.bubbles = !!bubbles;
    this.cancelable = !!cancelable;
    st.f &= ~(F_STOP | F_STOP_NOW | F_CANCELED);
  }
}
for (const [name, value] of [["NONE", 0], ["CAPTURING_PHASE", 1], ["AT_TARGET", 2], ["BUBBLING_PHASE", 3]]) {
  Object.defineProperty(Event, name, { value, enumerable: true });
  Object.defineProperty(Event.prototype, name, { value, enumerable: true });
}
def(g, "Event", Event);
Object.assign($, { STATE, reqState, Event, F_COMPOSED, F_CTRL, F_SHIFT, F_ALT, F_META, F_REPEAT, F_COMPOSING, F_NOT_PRIMARY, F_VIEW_WIN });

const LS = Symbol("listeners");
const HANDLERS = Symbol("handlers");
const targetOf = (t) => (t === undefined || t === null ? g : t);

function addEventListener(type, cb, opts) {
  const t = targetOf(this);
  if (cb === null || cb === undefined) return;
  type = String(type);
  const capture = typeof opts === "boolean" ? opts : !!(opts && opts.capture);
  const once = !!(opts && typeof opts === "object" && opts.once);
  const passive = !!(opts && typeof opts === "object" && opts.passive);
  const signal = opts && typeof opts === "object" ? opts.signal : undefined;
  if (signal && signal.aborted) return;
  let map = t[LS];
  if (!map) { map = Object.create(null); def(t, LS, map); $.markTarget(t); }
  let list = map[type];
  if (!list) { list = []; map[type] = list; }
  for (let i = 0; i < list.length; i++) {
    const l = list[i];
    if (l.cb === cb && l.capture === capture) return;
  }
  const l = { cb, capture, once, passive, removed: false, handler: false };
  list.push(l);
  $.ep++;
  $.listen(type);
  if (signal) signal.addEventListener("abort", () => removeFrom(t, type, l));
}

function removeFrom(t, type, l) {
  l.removed = true;
  const map = t[LS]; if (!map) return;
  const list = map[type]; if (!list) return;
  const i = list.indexOf(l);
  if (i >= 0) list.splice(i, 1);
}

function removeEventListener(type, cb, opts) {
  const t = targetOf(this);
  const map = t[LS]; if (!map) return;
  type = String(type);
  const list = map[type]; if (!list) return;
  const capture = typeof opts === "boolean" ? opts : !!(opts && opts.capture);
  for (let i = 0; i < list.length; i++) {
    const l = list[i];
    if (l.cb === cb && l.capture === capture) return removeFrom(t, type, l);
  }
}

function pathOf(target, type) { return $.eventPath(target, type); }
function report(e) { $.reportError(e); }

function compileInline(t, type, src) {
  const names = [], values = [];
  const scopes = [t];
  if (t.form) scopes.push(t.form);
  if (t.ownerDocument) scopes.push(t.ownerDocument);
  const seen = new Set(["event", "this"]);
  for (const m of src.matchAll(/(^|[^.\w$])([A-Za-z_$][\w$]*)/g)) {
    const name = m[2];
    if (seen.has(name)) continue;
    seen.add(name);
    if (name in g && !(name in t)) continue;
    for (const s of scopes) {
      if (name in s && !/^(?:if|else|for|while|do|return|function|var|let|const|new|typeof|void|delete|in|of|this|null|true|false|try|catch|finally|throw|switch|case|default|break|continue|class|with|yield|await|async|instanceof|super|export|import|extends)$/.test(name)) {
        names.push(name);
        const v = s[name];
        values.push(typeof v === "function" ? v.bind(s) : v);
        break;
      }
    }
  }
  const f = new Function("event", ...names, src);
  return function (ev) { return f.call(this, ev, ...values); };
}

function handlerStore(t) {
  let s = t[HANDLERS];
  if (!s) { s = Object.create(null); def(t, HANDLERS, s); $.markTarget(t); }
  return s;
}

function inlineHandler(t, type, src) {
  const s = handlerStore(t);
  const key = "attr:" + type;
  const c = s[key];
  if (c && c.src === src) return c.f;
  let f = null;
  try { f = compileInline(t, type, src); } catch (e) { report(e); }
  s[key] = { src, f };
  return f;
}

const windowBodyEvents = new Set(["load", "unload", "beforeunload", "resize", "scroll", "hashchange", "popstate", "message", "pageshow", "pagehide", "online", "offline", "error", "focus", "blur"]);

function callHandler(t, ev, f) {
  try {
    let r;
    if (t === g && ev.type === "error" && ev instanceof g.ErrorEvent) {
      r = f.call(t, ev.message, ev.filename, ev.lineno, ev.colno, ev.error);
      if (r === true) ev.preventDefault();
      return;
    }
    r = f.call(t, ev);
    if (ev.type === "beforeunload") return;
    if (r === false) ev.preventDefault();
  } catch (e) { report(e); }
}

function runHandler(t, ev) {
  const s = t[HANDLERS];
  const type = ev.type;
  if (!s && t === g && !windowBodyEvents.has(type)) return;
  const src = t === g ? (windowBodyEvents.has(type) && g.document && g.document.body ? $.inlineAttr(g.document.body, type) : null) : $.inlineAttr(t, type);
  if (!s && src === null) return;
  const key = "prop:" + type;
  if (s && s[key] !== undefined && s["src:" + type] === src) {
    if (typeof s[key] === "function") callHandler(t, ev, s[key]);
    else if (s[key] && typeof s[key].handleEvent === "function") callHandler(t, ev, (e) => s[key].handleEvent(e));
    return;
  }
  if (src !== null) {
    const f = inlineHandler(t, type, src);
    if (f) callHandler(t, ev, f);
  }
}

function invoke(t, ev, phase, st) {
  if (st.f & F_STOP) return;
  const map = t[LS];
  if (phase === 1) {
    if (!map) return;
    const list = map[ev.type];
    if (!list || list.length === 0) return;
    ev.currentTarget = t;
    ev.eventPhase = 1;
  } else {
    ev.currentTarget = t;
    ev.eventPhase = phase;
    if ((st.f & F_HAS_INLINE) !== 0 || t[HANDLERS] !== undefined) runHandler(t, ev);
    if ((st.f & F_STOP_NOW) !== 0 || !map) return;
  }
  const list = map[ev.type]; if (!list || list.length === 0) return;
  if (list.length === 1) {
    const l = list[0];
    if (l.removed || (phase === 1 && !l.capture) || (phase === 3 && l.capture)) return;
    if (l.once) removeFrom(t, ev.type, l);
    if (l.passive) st.f |= F_PASSIVE; else st.f &= ~F_PASSIVE;
    try {
      const cb = l.cb;
      if (typeof cb === "function") cb.call(t, ev);
      else if (typeof cb.handleEvent === "function") cb.handleEvent(ev);
    } catch (e) { report(e); }
    st.f &= ~F_PASSIVE;
    return;
  }
  let any = false;
  for (let i = 0; i < list.length; i++) {
    const l = list[i];
    if (!l.removed && !(phase === 1 && !l.capture) && !(phase === 3 && l.capture)) { any = true; break; }
  }
  if (!any) return;
  const copy = list.slice();
  for (let i = 0; i < copy.length; i++) {
    const l = copy[i];
    if (l.removed) continue;
    if (phase === 1 && !l.capture) continue;
    if (phase === 3 && l.capture) continue;
    if (l.once) removeFrom(t, ev.type, l);
    if (l.passive) st.f |= F_PASSIVE; else st.f &= ~F_PASSIVE;
    try {
      const cb = l.cb;
      if (typeof cb === "function") cb.call(t, ev);
      else if (typeof cb.handleEvent === "function") cb.handleEvent(ev);
    } catch (e) { report(e); }
    st.f &= ~F_PASSIVE;
    if (st.f & F_STOP_NOW) break;
  }
}

let currentGlobalEvent = undefined;
const wp = (g.Window && g.Window.prototype) || g;
Object.defineProperty(wp, "event", {
  configurable: true, enumerable: true,
  get() { return currentGlobalEvent; },
  set(v) { Object.defineProperty(targetOf(this), "event", { value: v, writable: true, enumerable: true, configurable: true }); },
});

const pathPool = [[], [], [], [], [], [], [], []];
let poolDepth = 0;
function dispatch(target, ev, st = state(ev)) {
  ev.target = target;
  st.f = (st.f | F_ACTIVE) & ~(F_STOP | F_STOP_NOW | F_HAS_INLINE);
  let slot = -1, path, pooled = null;
  if (poolDepth < 8) {
    pooled = pathPool[poolDepth++];
    const rc = $.pushPath(target, ev.type, pooled);
    if (rc >= 0) {
      slot = rc >> 1;
      if (rc & 1) st.f |= F_HAS_INLINE;
      path = pooled;
      st.slot = slot;
      st.mat = matOf;
      st.activePath = path;
      st.path = null;
    } else {
      pooled.length = 0;
      poolDepth--;
      pooled = null;
    }
  }
  if (!pooled) {
    path = pathOf(target, ev.type);
    st.slot = -1;
    st.mat = null;
    st.path = path;
    st.f |= F_HAS_INLINE;
  }
  let ep = $.ep;
  const savedEvent = currentGlobalEvent;
  currentGlobalEvent = ev;
  for (let i = path.length - 1; i > 0; i--) {
    const cur = path[i];
    invoke(cur, ev, 1, st);
    if (ep !== $.ep && slot >= 0) {
      ep = $.ep;
      path = st.path || (st.path = $.materializePath(slot) || path);
      st.f |= F_HAS_INLINE;
      i = path.indexOf(cur);
    }
  }
  invoke(target, ev, 2, st);
  if (ep !== $.ep && slot >= 0) {
    ep = $.ep;
    path = st.path || (st.path = $.materializePath(slot) || path);
    st.f |= F_HAS_INLINE;
  }
  if (ev.bubbles) {
    for (let i = 1; i < path.length; i++) {
      const cur = path[i];
      invoke(cur, ev, 3, st);
      if (ep !== $.ep && slot >= 0) {
        ep = $.ep;
        path = st.path || (st.path = $.materializePath(slot) || path);
        st.f |= F_HAS_INLINE;
        i = path.indexOf(cur);
      }
    }
  }
  currentGlobalEvent = savedEvent;
  if (slot >= 0) $.popPath();
  if (pooled) { pooled.length = 0; poolDepth--; }
  st.f &= ~F_ACTIVE;
  ev.currentTarget = null;
  ev.eventPhase = 0;
  st.path = null;
  st.activePath = null;
  st.mat = null;
  st.slot = -1;
  return (st.f & F_CANCELED) === 0;
}

function dispatchEvent(ev) {
  const st = state(ev);
  if (!st) throw new TypeError("dispatchEvent: parameter 1 is not of type 'Event'");
  if (st.f & F_ACTIVE) throw new DOMException("The event is already being dispatched.", "InvalidStateError");
  return dispatch(targetOf(this), ev, st);
}
$.dispatch = dispatch;

const et = EventTarget.prototype;
def(et, "addEventListener", addEventListener);
def(et, "removeEventListener", removeEventListener);
def(et, "dispatchEvent", dispatchEvent);

function eventDesc(type) {
  return {
    configurable: true, enumerable: true,
    get() {
      const t = targetOf(this);
      const s = t[HANDLERS];
      const src = t === g ? null : $.inlineAttr(t, type);
      if (s && s["prop:" + type] !== undefined && (t === g || s["src:" + type] === src)) return s["prop:" + type];
      return src === null ? null : inlineHandler(t, type, src);
    },
    set(v) {
      const t = targetOf(this);
      const s = handlerStore(t);
      s["prop:" + type] = typeof v === "function" || (v && typeof v === "object") ? v : null;
      s["src:" + type] = t === g ? (g.document && g.document.body ? $.inlineAttr(g.document.body, type) : null) : $.inlineAttr(t, type);
      $.ep++;
      $.listen(type);
    },
  };
}
const allEvents = ["abort", "animationcancel", "animationend", "animationiteration", "animationstart", "auxclick", "beforeinput", "blur", "cancel", "canplay", "canplaythrough", "change", "click", "close", "contextmenu", "copy", "cut", "dblclick", "drag", "dragend", "dragenter", "dragleave", "dragover", "dragstart", "drop", "durationchange", "emptied", "ended", "error", "focus", "focusin", "focusout", "formdata", "gotpointercapture", "input", "invalid", "keydown", "keypress", "keyup", "load", "loadeddata", "loadedmetadata", "loadstart", "lostpointercapture", "mousedown", "mouseenter", "mouseleave", "mousemove", "mouseout", "mouseover", "mouseup", "paste", "pause", "play", "playing", "pointercancel", "pointerdown", "pointerenter", "pointerleave", "pointermove", "pointerout", "pointerover", "pointerup", "progress", "ratechange", "reset", "resize", "scroll", "scrollend", "seeked", "seeking", "select", "selectionchange", "stalled", "submit", "suspend", "timeupdate", "toggle", "touchcancel", "touchend", "touchmove", "touchstart", "transitioncancel", "transitionend", "transitionrun", "transitionstart", "volumechange", "waiting", "wheel"];
const windowOnly = ["afterprint", "beforeprint", "beforeunload", "hashchange", "languagechange", "message", "messageerror", "offline", "online", "pagehide", "pageshow", "popstate", "rejectionhandled", "storage", "unhandledrejection", "unload"];
for (const t of allEvents) { const name = "on" + t, d = eventDesc(t); Object.defineProperty(HTMLElement.prototype, name, d); Object.defineProperty(SVGElement.prototype, name, d); Object.defineProperty(Document.prototype, name, d); Object.defineProperty(g, name, d); }
for (const t of windowOnly) { const name = "on" + t, d = eventDesc(t); Object.defineProperty(g, name, d); Object.defineProperty(HTMLBodyElement.prototype, name, d); }
Object.defineProperty(Document.prototype, "onreadystatechange", eventDesc("readystatechange"));
})
