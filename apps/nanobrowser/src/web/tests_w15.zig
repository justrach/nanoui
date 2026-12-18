//! Wave 15 tests: layout subtree adoption, container/scope style sharing,
//! dictionary-prototype / Symbol / Reflect / DOM JIT intrinsics, and SVG paths.
const std = @import("std");
const util = @import("tests_util.zig");
const testing = std.testing;
const Run = util.Run;

test "w15 DOM, Reflect, Symbol, and dict-proto JIT intrinsics" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<div id="root" class="alpha beta" data-x="yes"><span>a</span>text<b id="last">b</b></div>
        \\<a id="lnk" rel="noopener noreferrer"></a>
        \\<svg id="sv" viewBox="0 0 10 10"><rect id="rc" width="5" height="5"/></svg>
    );
    try r.expectJs(
        \\(() => {
        \\  const root = document.getElementById('root');
        \\  const lnk = document.getElementById('lnk');
        \\  const sv = document.getElementById('sv');
        \\  sv.setAttribute('gradientUnits', 'userSpaceOnUse');
        \\  const detached = document.createElement('div');
        \\  const host = document.createElement('div');
        \\  const sr = host.attachShadow({ mode: 'open' });
        \\  const sChild = document.createElement('span');
        \\  sr.appendChild(sChild);
        \\  root.appendChild(host);
        \\  const frag = document.createDocumentFragment();
        \\  const fEl = document.createElement('i');
        \\  fEl.id = 'inFrag';
        \\  frag.appendChild(fEl);
        \\  let sum = 0;
        \\  for (let i = 0; i < 80; i++) {
        \\    if (root.isConnected && !detached.isConnected && sChild.isConnected) sum += 1;
        \\    if (root.id === 'root' && detached.id === '') sum += 1;
        \\    if (root.className === 'alpha beta' && detached.className === '') sum += 1;
        \\    if (root.getAttribute('DATA-X') === 'yes' && root.getAttribute('missing') === null) sum += 1;
        \\    if (root.hasAttribute('data-x') && !root.hasAttribute('nope')) sum += 1;
        \\    if (sv.getAttribute('gradientUnits') === 'userSpaceOnUse' && sv.getAttribute('gradientunits') === null) sum += 1;
        \\    if (root.classList.contains('beta') && !root.classList.contains('gamma')) sum += 1;
        \\    if (lnk.relList.contains('noopener') && !lnk.relList.contains('other')) sum += 1;
        \\    if (document.getElementById('last')?.id === 'last' && document.getElementById('missing') === null) sum += 1;
        \\    if (frag.getElementById('inFrag') === fEl && frag.lastElementChild === fEl) sum += 1;
        \\    if (root.lastElementChild === host && detached.lastElementChild === null) sum += 1;
        \\  }
        \\  root.removeChild(host);
        \\  return sum + ':' + sChild.isConnected + ':' + (root.lastElementChild.id);
        \\})()
    , "880:false:last");

    try r.expectJs(
        \\(() => {
        \\  const dictProto = {};
        \\  for (let i = 0; i < 48; i++) dictProto['k' + i] = i;
        \\  const child = Object.create(dictProto);
        \\  const p = new Proxy(child, {});
        \\  const syms = [Symbol('a'), Symbol('b')];
        \\  let total = 0;
        \\  const readDict = o => o.k45;
        \\  const readSym = s => s.description;
        \\  const refGet = (o, k) => Reflect.get(o, k, o);
        \\  const refSet = (o, k, v) => Reflect.set(o, k, v, o);
        \\  for (let i = 0; i < 80; i++) {
        \\    if (i === 40) dictProto.k45 = 100;
        \\    if (i === 60) delete dictProto.k45;
        \\    total += (readDict(child) ?? 0) + (readDict(p) ?? 0) + (refGet(p, 'k40') || 0);
        \\    refSet(p, 'dyn', i);
        \\    if (readSym(syms[i & 1]) === (i & 1 ? 'b' : 'a')) total += 1;
        \\  }
        \\  return total + ':' + child.dyn;
        \\})()
    , "10880:79");
}

test "w15 style inline decl buffer handles <= 16 and > 16 properties" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div id='el'></div>");
    try r.expectJs(
        \\(() => {
        \\  const el = document.getElementById('el');
        \\  for (let i = 0; i < 20; i++) el.style.setProperty('--v' + i, 'value_' + i + '_long_padding_text_1234567890');
        \\  const old = el.style.removeProperty('--v3');
        \\  return el.style.length + ':' + old + ':' + el.style.getPropertyValue('--v19') + ':' + el.style.item(0);
        \\})()
    , "19:value_3_long_padding_text_1234567890:value_19_long_padding_text_1234567890:--v0");
}

test "w15 layout subtree adoption with ShadowRoot slot, ul/li, table, and @container" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html><style>
        \\@container (min-width: 9000px) { .card { color: rgb(255, 0, 0); } }
        \\.box { width: 120px; height: 20px; }
        \\</style>
        \\<div id="host"></div>
        \\<ul id="ul"><li>One</li><li id="li2">Two</li></ul>
        \\<div id="tblwrap"><table><tr><td id="td1">Cell</td></tr></table></div>
        \\<div class="card">A</div><div class="card">B</div>
        \\<div id="tail" class="box">T</div>
        \\<script>
        \\  const sr = document.getElementById('host').attachShadow({ mode: 'open' });
        \\  sr.innerHTML = '<style>.in { padding: 4px; }</style><div class="in"><slot></slot></div>';
        \\  const s = document.createElement('div');
        \\  s.id = 'slotted'; s.style.height = '18px';
        \\  document.getElementById('host').appendChild(s);
        \\</script>
    );
    try r.expectJs("document.getElementById('slotted').getBoundingClientRect().height", "18");
    try r.expectJs("(() => { const y0 = document.getElementById('tail').getBoundingClientRect().top; document.getElementById('slotted').style.height = '48px'; return Math.round(document.getElementById('tail').getBoundingClientRect().top - y0); })()", "30");
    try r.expectJs("(() => { document.getElementById('li2').textContent = 'Two updated'; return document.getElementById('td1').getBoundingClientRect().height > 0 && document.querySelectorAll('.card').length === 2; })()", "true");
}
