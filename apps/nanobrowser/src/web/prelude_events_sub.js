// Event subclasses (storing optional fields lazily in `st.ext` so Event keeps 8 inline slots)
// and host event-dispatch hooks split from `prelude_events.js`.
(function ($, g) {
"use strict";
const def = $.def;
const { STATE, reqState, Event, dispatch, F_COMPOSED, F_CTRL, F_SHIFT, F_ALT, F_META, F_REPEAT, F_COMPOSING, F_NOT_PRIMARY, F_VIEW_WIN } = $;

const modFlags = (i) => (i.ctrlKey ? F_CTRL : 0) | (i.shiftKey ? F_SHIFT : 0) | (i.altKey ? F_ALT : 0) | (i.metaKey ? F_META : 0);
const getExt = (ev) => reqState(ev).ext;
const setExt = (ev, k, v) => { const st = reqState(ev); (st.ext || (st.ext = {}))[k] = v; };
const initExt = (ev, obj) => { const st = reqState(ev); if (st.ext) Object.assign(st.ext, obj); else st.ext = obj; };
const defBitAccessors = (proto, pairs) => {
  for (let i = 0; i < pairs.length; i += 2) {
    const k = pairs[i], bit = pairs[i + 1];
    Object.defineProperty(proto, k, {
      configurable: true, enumerable: true,
      get() { return (reqState(this).f & bit) !== 0; },
      set(v) { const st = reqState(this); if (v) st.f |= bit; else st.f &= ~bit; },
    });
  }
};
const accExt = (proto, defs) => {
  for (let i = 0; i < defs.length; i += 2) {
    const k = defs[i], d = defs[i + 1];
    Object.defineProperty(proto, k, {
      configurable: true, enumerable: true,
      get() { const x = getExt(this); return x && k in x ? x[k] : d; },
      set(v) { setExt(this, k, v); },
    });
  }
};

class CustomEvent extends Event {
  constructor(type, init) {
    super(type, init);
    if (init && init.detail !== undefined) setExt(this, "detail", init.detail);
  }
  initCustomEvent(type, bubbles, cancelable, detail) { this.initEvent(type, bubbles, cancelable); setExt(this, "detail", detail); }
}
accExt(CustomEvent.prototype, ["detail", null]);

class UIEvent extends Event {
  constructor(type, init) {
    super(type, init);
    if (init) {
      if (init.view) {
        if (init.view === g) reqState(this).f |= F_VIEW_WIN;
        else setExt(this, "view", init.view);
      }
      if (init.detail) setExt(this, "detail", init.detail);
    }
  }
  get which() { return 0; }
}
accExt(UIEvent.prototype, ["detail", 0]);
Object.defineProperty(UIEvent.prototype, "view", {
  configurable: true, enumerable: true,
  get() { const st = reqState(this); if (st.f & F_VIEW_WIN) return g; const x = st.ext; return x && "view" in x ? x.view : null; },
  set(v) { const st = reqState(this); if (v === g) { st.f |= F_VIEW_WIN; if (st.ext && "view" in st.ext) delete st.ext.view; } else { st.f &= ~F_VIEW_WIN; setExt(this, "view", v); } },
});

const modPairs = ["ctrlKey", F_CTRL, "shiftKey", F_SHIFT, "altKey", F_ALT, "metaKey", F_META];
const modMethod = function (k) { return { Control: this.ctrlKey, Shift: this.shiftKey, Alt: this.altKey, Meta: this.metaKey }[k] || false; };

class MouseEvent extends UIEvent {
  constructor(type, i) {
    super(type, i);
    if (!i) return;
    reqState(this).f |= modFlags(i);
    if (i.clientX || i.clientY || i.screenX || i.screenY || i.movementX || i.movementY || i.button || i.buttons || i.relatedTarget) {
      initExt(this, {
        clientX: i.clientX || 0, clientY: i.clientY || 0, screenX: i.screenX || 0, screenY: i.screenY || 0,
        movementX: i.movementX || 0, movementY: i.movementY || 0, button: i.button || 0, buttons: i.buttons || 0, relatedTarget: i.relatedTarget || null,
      });
    }
  }
  get x() { return this.clientX; }
  get y() { return this.clientY; }
  get pageX() { return this.clientX + g.scrollX; }
  get pageY() { return this.clientY + g.scrollY; }
  get offsetX() { const r = this.target && this.target.getBoundingClientRect ? this.target.getBoundingClientRect() : null; return r ? this.clientX - r.left : this.clientX; }
  get offsetY() { const r = this.target && this.target.getBoundingClientRect ? this.target.getBoundingClientRect() : null; return r ? this.clientY - r.top : this.clientY; }
  get which() { return this.button + 1; }
  getModifierState(k) { return modMethod.call(this, k); }
}
defBitAccessors(MouseEvent.prototype, modPairs);
accExt(MouseEvent.prototype, ["clientX", 0, "clientY", 0, "screenX", 0, "screenY", 0, "movementX", 0, "movementY", 0, "button", 0, "buttons", 0, "relatedTarget", null]);

class PointerEvent extends MouseEvent {
  constructor(type, i) {
    super(type, i);
    if (!i) return;
    if (i.isPrimary === false) reqState(this).f |= F_NOT_PRIMARY;
    if ((i.pointerId && i.pointerId !== 1) || (i.width && i.width !== 1) || (i.height && i.height !== 1) || i.pressure || (i.pointerType && i.pointerType !== "mouse")) {
      initExt(this, { pointerId: i.pointerId || 1, width: i.width || 1, height: i.height || 1, pressure: i.pressure || 0, tiltX: 0, tiltY: 0, pointerType: i.pointerType || "mouse" });
    }
  }
}
accExt(PointerEvent.prototype, ["pointerId", 1, "width", 1, "height", 1, "pressure", 0, "tiltX", 0, "tiltY", 0, "pointerType", "mouse"]);
Object.defineProperty(PointerEvent.prototype, "isPrimary", {
  configurable: true, enumerable: true,
  get() { return (reqState(this).f & F_NOT_PRIMARY) === 0; },
  set(v) { const st = reqState(this); if (!v) st.f |= F_NOT_PRIMARY; else st.f &= ~F_NOT_PRIMARY; },
});

class WheelEvent extends MouseEvent {
  constructor(type, i) {
    super(type, i);
    if (i && (i.deltaX || i.deltaY || i.deltaZ || i.deltaMode)) {
      initExt(this, { deltaX: i.deltaX || 0, deltaY: i.deltaY || 0, deltaZ: i.deltaZ || 0, deltaMode: i.deltaMode || 0 });
    }
  }
}
accExt(WheelEvent.prototype, ["deltaX", 0, "deltaY", 0, "deltaZ", 0, "deltaMode", 0]);
for (const [n, v] of [["DOM_DELTA_PIXEL", 0], ["DOM_DELTA_LINE", 1], ["DOM_DELTA_PAGE", 2]]) Object.defineProperty(WheelEvent, n, { value: v, enumerable: true });

class KeyboardEvent extends UIEvent {
  constructor(type, i) {
    super(type, i);
    if (!i) return;
    reqState(this).f |= modFlags(i) | (i.repeat ? F_REPEAT : 0) | (i.isComposing ? F_COMPOSING : 0);
    if (i.key || i.code || i.location || i.keyCode || i.charCode) {
      initExt(this, { key: i.key || "", code: i.code || "", location: i.location || 0, keyCode: i.keyCode || 0, charCode: i.charCode || 0 });
    }
  }
  get which() { return this.keyCode || this.charCode; }
  getModifierState(k) { return modMethod.call(this, k); }
}
defBitAccessors(KeyboardEvent.prototype, [...modPairs, "repeat", F_REPEAT, "isComposing", F_COMPOSING]);
accExt(KeyboardEvent.prototype, ["key", "", "code", "", "location", 0, "keyCode", 0, "charCode", 0]);

class InputEvent extends UIEvent {
  constructor(type, i) {
    super(type, i);
    if (!i) return;
    if (i.isComposing) reqState(this).f |= F_COMPOSING;
    if (i.data !== undefined || i.inputType) {
      initExt(this, { data: i.data !== undefined ? i.data : null, inputType: i.inputType || "" });
    }
  }
}
defBitAccessors(InputEvent.prototype, ["isComposing", F_COMPOSING]);
accExt(InputEvent.prototype, ["data", null, "inputType", ""]);

class FocusEvent extends UIEvent {
  constructor(type, i) { super(type, i); if (i && i.relatedTarget) setExt(this, "relatedTarget", i.relatedTarget); }
}
accExt(FocusEvent.prototype, ["relatedTarget", null]);

class CompositionEvent extends UIEvent {
  constructor(type, i) { super(type, i); if (i && i.data) setExt(this, "data", i.data); }
}
accExt(CompositionEvent.prototype, ["data", ""]);

class TouchEvent extends UIEvent {}
class HashChangeEvent extends Event {
  constructor(type, i) { super(type, i); if (i && (i.oldURL || i.newURL)) initExt(this, { oldURL: i.oldURL || "", newURL: i.newURL || "" }); }
}
accExt(HashChangeEvent.prototype, ["oldURL", "", "newURL", ""]);

class PopStateEvent extends Event {
  constructor(type, i) { super(type, i); if (i && i.state !== undefined) setExt(this, "state", i.state); }
}
accExt(PopStateEvent.prototype, ["state", null]);

class PageTransitionEvent extends Event {
  constructor(type, i) { super(type, i); if (i && i.persisted) setExt(this, "persisted", true); }
}
accExt(PageTransitionEvent.prototype, ["persisted", false]);

class ErrorEvent extends Event {
  constructor(type, i) {
    super(type, i);
    if (i && (i.message || i.filename || i.lineno || i.colno || i.error !== undefined)) {
      initExt(this, { message: i.message || "", filename: i.filename || "", lineno: i.lineno || 0, colno: i.colno || 0, error: i.error !== undefined ? i.error : null });
    }
  }
}
accExt(ErrorEvent.prototype, ["message", "", "filename", "", "lineno", 0, "colno", 0, "error", null]);

class MessageEvent extends Event {
  constructor(type, i) {
    super(type, i);
    if (i && (i.data !== undefined || i.origin || i.lastEventId || i.source || i.ports)) {
      initExt(this, { data: i.data !== undefined ? i.data : null, origin: i.origin || "", lastEventId: i.lastEventId || "", source: i.source || null, ports: i.ports || [] });
    }
  }
}
accExt(MessageEvent.prototype, ["data", null, "origin", "", "lastEventId", "", "source", null]);
Object.defineProperty(MessageEvent.prototype, "ports", {
  configurable: true, enumerable: true,
  get() { const st = reqState(this); const x = st.ext || (st.ext = {}); return "ports" in x ? x.ports : (x.ports = []); },
  set(v) { setExt(this, "ports", v); },
});

class PromiseRejectionEvent extends Event {
  constructor(type, i) { super(type, i); if (i && (i.promise !== undefined || i.reason !== undefined)) initExt(this, { promise: i.promise, reason: i.reason }); }
}
accExt(PromiseRejectionEvent.prototype, ["promise", undefined, "reason", undefined]);

class StorageEvent extends Event {
  constructor(type, i) {
    super(type, i);
    if (i && (i.key || i.oldValue || i.newValue || i.url || i.storageArea)) {
      initExt(this, { key: i.key || null, oldValue: i.oldValue || null, newValue: i.newValue || null, url: i.url || "", storageArea: i.storageArea || null });
    }
  }
}
accExt(StorageEvent.prototype, ["key", null, "oldValue", null, "newValue", null, "url", "", "storageArea", null]);

class AnimationEvent extends Event {
  constructor(type, i) { super(type, i); if (i && (i.animationName || i.elapsedTime || i.pseudoElement)) initExt(this, { animationName: i.animationName || "", elapsedTime: i.elapsedTime || 0, pseudoElement: i.pseudoElement || "" }); }
}
accExt(AnimationEvent.prototype, ["animationName", "", "elapsedTime", 0, "pseudoElement", ""]);

class TransitionEvent extends Event {
  constructor(type, i) { super(type, i); if (i && (i.propertyName || i.elapsedTime || i.pseudoElement)) initExt(this, { propertyName: i.propertyName || "", elapsedTime: i.elapsedTime || 0, pseudoElement: i.pseudoElement || "" }); }
}
accExt(TransitionEvent.prototype, ["propertyName", "", "elapsedTime", 0, "pseudoElement", ""]);

class SubmitEvent extends Event {
  constructor(type, i) { super(type, i); if (i && i.submitter) setExt(this, "submitter", i.submitter); }
}
accExt(SubmitEvent.prototype, ["submitter", null]);

class BeforeUnloadEvent extends Event {}
class ClipboardEvent extends Event {
  constructor(type, i) { super(type, i); if (i && i.clipboardData) setExt(this, "clipboardData", i.clipboardData); }
}
accExt(ClipboardEvent.prototype, ["clipboardData", null]);

class DragEvent extends MouseEvent {
  constructor(type, i) { super(type, i); if (i && i.dataTransfer) setExt(this, "dataTransfer", i.dataTransfer); }
}
accExt(DragEvent.prototype, ["dataTransfer", null]);

for (const c of [CustomEvent, UIEvent, MouseEvent, PointerEvent, WheelEvent, KeyboardEvent, InputEvent, FocusEvent, CompositionEvent, TouchEvent, HashChangeEvent, PopStateEvent, PageTransitionEvent, ErrorEvent, MessageEvent, PromiseRejectionEvent, StorageEvent, AnimationEvent, TransitionEvent, SubmitEvent, BeforeUnloadEvent, ClipboardEvent, DragEvent]) def(g, c.name, c);

$.hook("fire", (target, type, bubbles, cancelable) => {
  let e;
  if (type === "input") e = new InputEvent(type, { bubbles, cancelable, inputType: "insertText" });
  else if (type === "submit") e = new SubmitEvent(type, { bubbles, cancelable });
  else e = new Event(type, { bubbles, cancelable });
  e.isTrusted = true;
  return dispatch(target, e);
});

$.hook("fireAnimation", (target, type, name, elapsed, pseudo) => {
  const e = type.startsWith("transition")
    ? new TransitionEvent(type, { bubbles: true, propertyName: name, elapsedTime: elapsed, pseudoElement: pseudo })
    : new AnimationEvent(type, { bubbles: true, animationName: name, elapsedTime: elapsed, pseudoElement: pseudo });
  e.isTrusted = true;
  return dispatch(target, e);
});

const trusted = (e) => { e.isTrusted = true; return e; };
let buttonsDown = 0;
const fireMouse = (target, type, x, y, ctrlKey, shiftKey, altKey, metaKey, related) => {
  const pointer = type === "mousedown" ? "pointerdown" : type === "mouseup" ? "pointerup" : null;
  if (type === "mousedown") buttonsDown = 1;
  const init = { bubbles: true, cancelable: true, composed: true, view: g, clientX: x, clientY: y, screenX: x, screenY: y, ctrlKey, shiftKey, altKey, metaKey, buttons: buttonsDown, button: 0, detail: type === "click" || pointer ? 1 : 0, relatedTarget: related || null };
  if (type === "mouseup") buttonsDown = 0;
  if (pointer) dispatch(target, trusted(new PointerEvent(pointer, init)));
  const e = new (type === "click" || type === "auxclick" || type === "contextmenu" ? PointerEvent : MouseEvent)(type, init);
  return dispatch(target, trusted(e));
};
$.hook("fireMouse", fireMouse);
$.hook("fireClick", (target) => {
  const e = new MouseEvent("click");
  e.bubbles = true;
  e.cancelable = true;
  e[STATE].f = F_COMPOSED | F_VIEW_WIN;
  return dispatch(target, e);
});

$.hook("firePointerMove", (old, now, x, y) => {
  const init = (extra) => Object.assign({ bubbles: true, cancelable: true, composed: true, view: g, clientX: x, clientY: y, screenX: x, screenY: y, buttons: buttonsDown }, extra);
  const both = (t, name, i) => {
    dispatch(t, trusted(new PointerEvent("pointer" + name, i)));
    dispatch(t, trusted(new MouseEvent("mouse" + name, i)));
  };
  if (old !== now) {
    if (old && old.isConnected) both(old, "out", init({ relatedTarget: now }));
    if (old && old.isConnected) for (let n = old; n && n.nodeType === 1 && !(now && n.contains(now)); n = n.parentElement) both(n, "leave", init({ relatedTarget: now, bubbles: false, cancelable: false }));
    if (now) both(now, "over", init({ relatedTarget: old }));
    if (now) {
      const entered = [];
      for (let n = now; n && n.nodeType === 1 && !(old && n.contains(old)); n = n.parentElement) entered.push(n);
      for (let i = entered.length - 1; i >= 0; i--) both(entered[i], "enter", init({ relatedTarget: old, bubbles: false, cancelable: false }));
    }
  }
  if (now) both(now, "move", init({}));
});

$.hook("fireWheel", (target, x, y, dx, dy, ctrlKey, shiftKey, altKey, metaKey) => dispatch(target, trusted(new WheelEvent("wheel", { bubbles: true, cancelable: true, composed: true, view: g, clientX: x, clientY: y, deltaX: dx, deltaY: dy, ctrlKey, shiftKey, altKey, metaKey }))));

$.hook("fireFocus", (old, now) => {
  if (old) {
    dispatch(old, trusted(new FocusEvent("blur", { view: g, relatedTarget: now })));
    dispatch(old, trusted(new FocusEvent("focusout", { bubbles: true, view: g, relatedTarget: now })));
  }
  if (now) {
    dispatch(now, trusted(new FocusEvent("focus", { view: g, relatedTarget: old })));
    dispatch(now, trusted(new FocusEvent("focusin", { bubbles: true, view: g, relatedTarget: old })));
  }
});

const keyCodes = { Backspace: 8, Tab: 9, Enter: 13, Escape: 27, PageUp: 33, PageDown: 34, End: 35, Home: 36, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, Delete: 46, F1: 112, F2: 113, F3: 114, F4: 115, F5: 116, F6: 117, F7: 118, F8: 119, F9: 120, F10: 121, F11: 122, F12: 123 };
function codeFor(key) {
  if (key.length === 1) {
    const c = key.toUpperCase();
    if (c >= "A" && c <= "Z") return "Key" + c;
    if (c >= "0" && c <= "9") return "Digit" + c;
    if (c === " ") return "Space";
    return "";
  }
  return key;
}
$.hook("fireKey", (target, key, printable, ctrlKey, shiftKey, altKey, metaKey) => {
  const keyCode = keyCodes[key] || (key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0);
  const init = { bubbles: true, cancelable: true, composed: true, view: g, key, code: codeFor(key), keyCode, ctrlKey, shiftKey, altKey, metaKey };
  const go = dispatch(target, trusted(new KeyboardEvent("keydown", init)));
  if (go && (printable || key === "Enter")) {
    dispatch(target, trusted(new KeyboardEvent("keypress", Object.assign({}, init, { charCode: key === "Enter" ? 13 : key.charCodeAt(0), keyCode: key === "Enter" ? 13 : key.charCodeAt(0) }))));
  }
  dispatch(target, trusted(new KeyboardEvent("keyup", init)));
  return go;
});

$.hook("reportError", (e) => { $.reportError(e); });
$.reportError = (e) => {
  const isErr = e instanceof Error;
  const message = isErr ? `${e.name}: ${e.message}` : "Uncaught " + String(e);
  const ev = new ErrorEvent("error", { bubbles: false, cancelable: true, message, filename: "", lineno: 0, colno: 0, error: e });
  ev.isTrusted = true;
  let handled = false;
  try { handled = !dispatch(g, ev); } catch (x) {}
  if (!handled) $.log(3, "Uncaught " + (isErr && e.stack ? e.stack : message));
};
$.hook("unhandled", (promise, reason) => {
  const ev = new PromiseRejectionEvent("unhandledrejection", { cancelable: true, promise, reason });
  ev.isTrusted = true;
  if (dispatch(g, ev)) {
    const isErr = reason instanceof Error;
    $.log(3, "Uncaught (in promise) " + (isErr && reason.stack ? reason.stack : String(reason)));
  }
});
})
