//! Wave 16 tests: Call-1 JIT, nested bound callbacks, large apply, inline
//! `new`/`new_object` stubs, Symbol mega_ic, Proxy fast traps, zero-alloc DOM events,
//! and multi-line whitespace interning.
const util = @import("tests_util.zig");
const Run = util.Run;

test "w16 JIT new/new_object, Symbol mega_ic, Proxy traps, bound callbacks, and apply" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div id='el'></div>");
    try r.expectJs(
        \\(() => {
        \\  // Call-1 JIT (function with and without loop) + inline new_object loop (slab turnover):
        \\  const makeObj = (i) => ({ i, ok: true });
        \\  let sum = 0;
        \\  for (let i = 0; i < 4000; i++) sum += makeObj(i).i;
        \\  if (sum !== 4000 * 3999 / 2) return 'sum:' + sum;
        \\
        \\  // Nested .bind() chains with prefix args across Array higher-order methods:
        \\  function collect(a, b, c, v, idx) { return this.tag + ':' + [a, b, c, v, idx].join('/'); }
        \\  const fn1 = collect.bind({ tag: 'T1' }, 'A').bind({ tag: 'ignored' }, 'B').bind(null, 'C');
        \\  const mapped = [10, 20].map(fn1);
        \\  if (mapped[0] !== 'T1:A/B/C/10/0' || mapped[1] !== 'T1:A/B/C/20/1') return 'bind_map:' + mapped.join('|');
        \\  const filt = [1, 2, 3, 4].filter(((lo, hi, v) => v >= lo && v <= hi).bind(null, 2).bind(null, 3));
        \\  if (filt.join(',') !== '2,3') return 'bind_filter';
        \\  let fe = 0;
        \\  [5, 6].forEach((function(mul, v) { fe += this.off + mul * v; }).bind({ off: 1 }, 10));
        \\  if (fe !== 112) return 'bind_fe:' + fe;
        \\  const red = [1, 2, 3].reduce(((base, acc, v) => base + acc + v).bind(null, 10), 0);
        \\  if (red !== 36) return 'bind_red:' + red;
        \\  if ([2, 4].find(((t, v) => v === t).bind(null, 4)) !== 4) return 'bind_find';
        \\
        \\  // Function.prototype.apply up to 1500 dense args:
        \\  const bigArgs = [];
        \\  for (let i = 0; i < 1500; i++) bigArgs.push(1);
        \\  function countArgs() { return arguments.length; }
        \\  const sumArgs = function() { let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return s; };
        \\  if (countArgs.apply(null, bigArgs) !== 1500 || sumArgs.apply(null, bigArgs) !== 1500) return 'apply1500';
        \\
        \\  // ES5 constructors: cached inst_shape, primitive vs custom object return, prototype mutation:
        \\  function Pt(x, y) { this.x = x; this.y = y; }
        \\  Pt.prototype.sum = function() { return this.x + this.y; };
        \\  let psum = 0;
        \\  for (let i = 0; i < 100; i++) psum += new Pt(i, 1).sum();
        \\  if (psum !== 5050) return 'es5:' + psum;
        \\  Pt.prototype = { sum() { return 999; } };
        \\  if (new Pt(1, 2).sum() !== 999) return 'es5_mut';
        \\  function PrimRet(v) { this.v = v; return 42; }
        \\  function ObjRet(v) { this.v = v; return { custom: v }; }
        \\  if (new PrimRet(7).v !== 7 || new ObjRet(8).custom !== 8) return 'es5_ret';
        \\
        \\  // ES6 base + derived classes (.super_call + default derived .super_forward):
        \\  class Base { constructor(x) { this.x = x; } }
        \\  class Sub extends Base { constructor(x, y) { super(x); this.y = y; } }
        \\  class DefSub extends Sub {}
        \\  class ThrowPre extends Base { constructor() { return this.x; } }
        \\  const d = new DefSub(3, 4);
        \\  if (d.x !== 3 || d.y !== 4 || !(d instanceof Sub) || !(d instanceof Base)) return 'es6_sub';
        \\  let refErr = false;
        \\  try { new ThrowPre(); } catch (e) { refErr = e instanceof ReferenceError; }
        \\  if (!refErr) return 'throw_pre';
        \\
        \\  // Symbol mega_ic on plain objects, prototypes, and DOM host_exotic elements:
        \\  const symA = Symbol('a'), symB = Symbol('b'), symProto = Symbol('p');
        \\  const baseProto = { [symProto]: 77 };
        \\  const objs = [];
        \\  for (let i = 0; i < 16; i++) {
        \\    const o = Object.create(baseProto);
        \\    o['k' + (i % 6)] = i;
        \\    o[symA] = i * 2;
        \\    objs.push(o);
        \\  }
        \\  let symSum = 0;
        \\  for (let i = 0; i < 64; i++) {
        \\    const o = objs[i & 15];
        \\    symSum += o[symA] + o[symProto] + (o[symB] === undefined ? 1 : 0);
        \\  }
        \\  if (symSum !== 64 * (15 + 78)) return 'sym_mega:' + symSum;
        \\  const el = document.getElementById('el');
        \\  el[symA] = 123;
        \\  if (el[symA] !== 123) return 'dom_sym';
        \\
        \\  // Proxy fast closure traps (get/set):
        \\  const store = { v: 1 };
        \\  const px = new Proxy(store, {
        \\    get(t, k, r) { return r === px && k === 'v' ? t[k] * 10 : t[k]; },
        \\    set(t, k, val, r) { t[k] = val + (r === px ? 5 : 0); return true; },
        \\  });
        \\  let ptotal = 0;
        \\  for (let i = 0; i < 50; i++) { px.v = i; ptotal += px.v; }
        \\  if (ptotal !== 50 * 5 * 10 + 50 * 49 / 2 * 10) return 'proxy:' + ptotal;
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w16 DOM Event subclasses, window.event, el.click, mid-dispatch attr, and whitespace interning" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<div id="anc"><button id="btn">Go</button></div>
        \\<div id="host"></div>
    );
    try r.expectJs(
        \\(() => {
        \\  const anc = document.getElementById('anc');
        \\  const btn = document.getElementById('btn');
        \\
        \\  // Subclass default values, setters, and MessageEvent.ports stability:
        \\  const ce = new CustomEvent('c');
        \\  const ui = new UIEvent('u');
        \\  const ie = new InputEvent('i');
        \\  const comp = new CompositionEvent('comp');
        \\  const pe = new PointerEvent('p');
        \\  const me = new MessageEvent('msg');
        \\  if (ce.detail !== null || ui.detail !== 0 || ie.data !== null || comp.data !== '') return 'defaults';
        \\  if (pe.isPrimary !== true || pe.pointerType !== 'mouse' || pe.pointerId !== 1) return 'pointer_def';
        \\  pe.isPrimary = false; pe.clientX = 11; ui.view = window;
        \\  if (pe.isPrimary !== false || pe.clientX !== 11 || ui.view !== window) return 'mut_props';
        \\  if (me.ports !== me.ports || !Array.isArray(me.ports)) return 'msg_ports';
        \\
        \\  // window.event nested tracking + el.click() zero-alloc path:
        \\  const seen = [];
        \\  anc.addEventListener('click', (e) => {
        \\    seen.push('anc:' + (window.event === e) + ':' + e.bubbles + ':' + e.composed);
        \\  });
        \\  btn.addEventListener('click', (e) => {
        \\    seen.push('btn:' + (window.event === e));
        \\    const inner = new CustomEvent('inner', { detail: 7 });
        \\    btn.dispatchEvent(inner);
        \\    if (window.event !== e) seen.push('restored_bad');
        \\  });
        \\  btn.addEventListener('inner', (e) => seen.push('inner:' + (window.event === e) + ':' + e.detail));
        \\  if (window.event !== undefined) return 'pre_win_ev';
        \\  btn.click();
        \\  if (window.event !== undefined) return 'post_win_ev';
        \\  if (seen.join('|') !== 'btn:true|inner:true:7|anc:true:true:true') return 'click:' + seen.join('|');
        \\
        \\  // Mid-dispatch ancestor.setAttribute('onclick', ...) must invalidate fast-skip:
        \\  window.inlineHit = 0;
        \\  const onceMut = () => { anc.setAttribute('onclick', 'window.inlineHit++'); btn.removeEventListener('click', onceMut); };
        \\  btn.addEventListener('click', onceMut);
        \\  btn.click();
        \\  if (window.inlineHit !== 1) return 'mid_attr:' + window.inlineHit;
        \\
        \\  // Multi-line whitespace interning in innerHTML + Replaceable window.event:
        \\  const host = document.getElementById('host');
        \\  host.innerHTML = '<ul>\n    <li>1</li>\n    <li>2</li>\n    <li>3</li>\n  </ul>';
        \\  if (host.firstChild.childNodes.length !== 7) return 'ws:' + host.firstChild.childNodes.length;
        \\  window.event = 42;
        \\  if (window.event !== 42) return 'replaceable';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}
