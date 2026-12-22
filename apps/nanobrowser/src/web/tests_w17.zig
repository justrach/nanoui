//! Wave 17 tests: large ARM64 JIT functions, inline `put_global` & `array_append`,
//! sloppy callback `thisArg`, 4096 non-dict properties, 2-way `mega_ic`,
//! native `WindowProperties`, `Proxy` trap keys, CSS value interning,
//! zero-scroll fast path, and inductive cousin style sharing.

const std = @import("std");
const util = @import("tests_util.zig");
const Run = util.Run;

test "w17 large JIT, put_global, array_append, non-dict 1500 props, 2-way mega_ic, Proxy & sloppy thisArg" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<body></body>
        \\<script>
        \\  var w17Glob = 10;
        \\  const w17Const = 20;
        \\  let w17Let = 30;
        \\  Object.defineProperty(globalThis, 'w17Acc', {
        \\    get() { return this._w17Acc || 0; },
        \\    set(v) { this._w17Acc = v * 2; },
        \\    configurable: true,
        \\  });
        \\  function bumpGlobals() {
        \\    w17Glob = w17Glob + 1;
        \\    w17Let = w17Let + 2;
        \\    w17Acc = 7;
        \\    return w17Glob + w17Let + w17Acc;
        \\  }
        \\  let w17GlobTdzOk = false;
        \\  function hitTdz() { w17GlobTdz = 1; }
        \\  try { hitTdz(); } catch (e) { w17GlobTdzOk = e instanceof ReferenceError; }
        \\  let w17GlobTdz = 7;
        \\</script>
    );
    try r.expectJs(
        \\(() => {
        \\  // 1. Inline put_global / get_global + const/TDZ/accessor fallbacks:
        \\  if (!w17GlobTdzOk) return 'glob_tdz_flag';
        \\  let gSum = 0;
        \\  for (let i = 0; i < 40; i++) gSum += bumpGlobals();
        \\  if (w17Glob !== 50 || w17Let !== 110 || w17Acc !== 14) return 'glob:' + [w17Glob, w17Let, w17Acc].join(',');
        \\  let constErr = false;
        \\  try { w17Const = 99; } catch (e) { constErr = e instanceof TypeError; }
        \\  if (!constErr) return 'const_err';
        \\  let tdzErr = false;
        \\  try { (() => { tdzHit = 5; let tdzHit = 1; })(); } catch (e) { tdzErr = e instanceof ReferenceError; }
        \\  if (!tdzErr) return 'tdz_err';
        \\
        \\  // 2. Large JIT function (>20KB bytecode) + deep block env (>16) + array_append (>8) + define_elem:
        \\  let src = 'let acc = 0; for (let k = 0; k < n; k++) { ';
        \\  for (let i = 0; i < 700; i++) src += 'if ((k & 3) === ' + (i & 3) + ') acc += ' + ((i % 7) + 1) + '; ';
        \\  src += '} let deep = 0; ';
        \\  for (let d = 0; d < 20; d++) src += '{ let v' + d + ' = ' + d + '; ';
        \\  for (let d = 0; d < 20; d++) src += 'deep += v' + d + '; ';
        \\  for (let d = 0; d < 20; d++) src += '} ';
        \\  src += 'return acc + deep;';
        \\  const bigFn = new Function('n', src);
        \\  if (bigFn(1) <= 0 || bigFn(20) <= bigFn(1)) return 'big_fn';
        \\  const mkArr = (x) => [x, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, x + 11];
        \\  let aSum = 0;
        \\  for (let i = 0; i < 30; i++) {
        \\    const a = mkArr(i);
        \\    aSum += a.length + a[11];
        \\  }
        \\  if (aSum !== 30 * (12 + 11) + 30 * 29 / 2) return 'arr_append:' + aSum;
        \\  const mkObj = (k, v) => ({ [k]: v, fixed: v + 1 });
        \\  if (mkObj('dyn', 4).dyn !== 4 || mkObj('dyn', 4).fixed !== 5) return 'def_elem';
        \\
        \\  // 3. 1500 properties stay non-dict + 2-way mega_ic across 24 distinct shapes:
        \\  const bigObj = {};
        \\  for (let i = 0; i < 1500; i++) bigObj['p' + i] = i;
        \\  Object.defineProperty(bigObj, 'defProp', { value: 777, writable: true, enumerable: true, configurable: true });
        \\  let bSum = 0;
        \\  for (let i = 0; i < 50; i++) bSum += bigObj.p0 + bigObj.p1499 + bigObj.defProp;
        \\  if (bSum !== 50 * (0 + 1499 + 777)) return 'big_obj:' + bSum;
        \\  const shapes = [];
        \\  for (let s = 0; s < 24; s++) {
        \\    const o = {};
        \\    o['tag' + s] = s;
        \\    o.val = s * 3;
        \\    shapes.push(o);
        \\  }
        \\  let mSum = 0;
        \\  for (let i = 0; i < 96; i++) mSum += shapes[i % 24].val;
        \\  if (mSum !== 4 * (24 * 23 / 2) * 3) return 'mega2:' + mSum;
        \\
        \\  // 4. Native WindowProperties + EventTarget shadowing + own global shadowing:
        \\  const mkId = (id) => { const el = document.createElement('div'); el.id = id; document.body.appendChild(el); return el; };
        \\  const wpEl = mkId('wpDyn');
        \\  const wpShadowEl = mkId('addEventListener');
        \\  const wpOwnEl = mkId('wpOwnDyn');
        \\  if (window.wpDyn !== wpEl || wpDyn !== wpEl || !('wpDyn' in window)) return 'wp_named';
        \\  if (typeof window.addEventListener !== 'function') return 'wp_proto_shadow';
        \\  window.wpOwnDyn = 999;
        \\  if (window.wpOwnDyn !== 999) return 'wp_own_shadow';
        \\  delete window.wpOwnDyn;
        \\  if (window.wpOwnDyn !== wpOwnEl) return 'wp_own_restore';
        \\  wpEl.remove();
        \\  wpShadowEl.remove();
        \\  wpOwnEl.remove();
        \\  if (window.wpDyn !== undefined || typeof wpDyn !== 'undefined' || ('wpDyn' in window)) return 'wp_removed';
        \\
        \\  // 5. Proxy trap keys & sloppy callback primitive thisArg boxing:
        \\  function Target(x) { this.x = x; }
        \\  const log = [];
        \\  const p = new Proxy(Target, {
        \\    has(t, k) { log.push('has:' + String(k)); return k in t; },
        \\    getPrototypeOf(t) { log.push('gpo'); return Object.getPrototypeOf(t); },
        \\    setPrototypeOf(t, np) { log.push('spo'); return Object.setPrototypeOf(t, np); },
        \\    isExtensible(t) { log.push('ie'); return Object.isExtensible(t); },
        \\    preventExtensions(t) { log.push('pe'); return Object.preventExtensions(t); },
        \\    apply(t, th, args) { log.push('app'); return args[0] + 1; },
        \\    construct(t, args, nt) { log.push('con'); return new t(args[0] + 2); },
        \\  });
        \\  const inst = new p(5);
        \\  if (inst.x !== 7 || p(5) !== 6 || !('name' in p)) return 'proxy_call';
        \\  if (Object.getPrototypeOf(p) !== Function.prototype || !Object.isExtensible(p)) return 'proxy_meta';
        \\  Object.setPrototypeOf(p, Function.prototype);
        \\  Object.preventExtensions(p);
        \\  if (Object.isExtensible(p)) return 'proxy_pe';
        \\  if (log.join(',') !== 'con,app,has:name,gpo,ie,spo,pe,ie') return 'proxy_log:' + log.join(',');
        \\  function sloppyThis() { return typeof this + ':' + Number(this); }
        \\  if ([1].map(sloppyThis, 42)[0] !== 'object:42') return 'sloppy_map';
        \\  let feSeen = '';
        \\  [1].forEach(function() { feSeen = typeof this; }, 'abc');
        \\  if (feSeen !== 'object') return 'sloppy_fe';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w17 inductive cousin style sharing, style interning, and zero scroll fast path" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<style>
        \\  li > div > span { color: rgb(1, 2, 3); }
        \\  li:first-child > div > span { color: rgb(255, 0, 0); }
        \\  li:last-child > div > span { color: rgb(0, 0, 255); }
        \\  ul:first-child li:first-child span.deep { color: rgb(0, 128, 0); }
        \\  .a + .b span.sib { color: rgb(12, 34, 56); }
        \\  tr:nth-child(even) span.row { color: rgb(90, 80, 70); }
        \\</style>
        \\<div id="root">
        \\  <ul id="u1">
        \\    <li id="l0"><div><span id="s0" class="deep">0</span></div></li>
        \\    <li id="l1"><div><span id="s1" class="deep">1</span></div></li>
        \\    <li id="l2"><div><span id="s2" class="deep">2</span></div></li>
        \\    <li id="l3"><div><span id="s3" class="deep">3</span></div></li>
        \\  </ul>
        \\  <ul id="u2">
        \\    <li><div><span id="u2s0" class="deep">a</span></div></li>
        \\    <li><div><span id="u2s1" class="deep">b</span></div></li>
        \\  </ul>
        \\  <div id="sibs">
        \\    <div class="a"><div><span id="sa" class="sib">A</span></div></div>
        \\    <div class="b"><div><span id="sb" class="sib">B</span></div></div>
        \\    <div class="b"><div><span id="sc" class="sib">C</span></div></div>
        \\  </div>
        \\  <table>
        \\    <tr id="r0"><td><span id="rs0" class="row">r0</span></td></tr>
        \\    <tr id="r1"><td><span id="rs1" class="row">r1</span></td></tr>
        \\    <tr id="r2"><td><span id="rs2" class="row">r2</span></td></tr>
        \\  </table>
        \\  <div id="scroller" style="height: 20px; overflow: auto"></div>
        \\</div>
    );
    try r.expectJs(
        \\(() => {
        \\  const col = (id) => getComputedStyle(document.getElementById(id)).color;
        \\  if (col('s0') !== 'rgb(0, 128, 0)') return 's0:' + col('s0');
        \\  if (col('s1') !== 'rgb(1, 2, 3)' || col('s2') !== 'rgb(1, 2, 3)') return 'mid:' + col('s1') + '/' + col('s2');
        \\  if (col('s3') !== 'rgb(0, 0, 255)') return 's3:' + col('s3');
        \\  // ul#u2 matches li:first-child (not ul:first-child): must NOT share u1's green!
        \\  if (col('u2s0') !== 'rgb(255, 0, 0)') return 'u2s0:' + col('u2s0');
        \\  if (col('u2s1') !== 'rgb(0, 0, 255)') return 'u2s1:' + col('u2s1');
        \\  // .a + .b grandchild vs .b + .b grandchild:
        \\  if (col('sb') !== 'rgb(12, 34, 56)' || col('sc') === 'rgb(12, 34, 56)') return 'sib:' + col('sb') + '/' + col('sc');
        \\  // nth-child(even) unshareable ancestor must NOT let odd share even's span style:
        \\  if (col('rs0') === 'rgb(90, 80, 70)' || col('rs1') !== 'rgb(90, 80, 70)' || col('rs2') === 'rgb(90, 80, 70)') {
        \\    return 'nth:' + [col('rs0'), col('rs1'), col('rs2')].join('/');
        \\  }
        \\
        \\  // Incremental DOM edit: prepend new <li> before l0 so l0 stops being :first-child, then append span inside l0's div:
        \\  const u1 = document.getElementById('u1');
        \\  const freshLi = document.createElement('li');
        \\  const freshDiv = document.createElement('div');
        \\  const freshSpan = document.createElement('span');
        \\  freshSpan.id = 's_new_first';
        \\  freshSpan.className = 'deep';
        \\  freshDiv.appendChild(freshSpan);
        \\  freshLi.appendChild(freshDiv);
        \\  u1.insertBefore(freshLi, document.getElementById('l0'));
        \\  if (col('s_new_first') !== 'rgb(0, 128, 0)' || col('s0') !== 'rgb(1, 2, 3)') {
        \\    return 'inc_prepend:' + col('s_new_first') + '/' + col('s0');
        \\  }
        \\
        \\  // CSS string interning + zero-scroll fast path:
        \\  const sc = document.getElementById('scroller');
        \\  sc.style.display = 'flex';
        \\  if (sc.style.display !== 'flex' || sc.style.getPropertyValue('display') !== 'flex') return 'style_intern';
        \\  sc.scrollTop = 0;
        \\  window.scrollTo(0, 0);
        \\  if (sc.scrollTop !== 0 || window.scrollY !== 0) return 'scroll0';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}
