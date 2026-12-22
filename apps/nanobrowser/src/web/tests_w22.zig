//! Wave 22 regression tests:
//! - Exotic ICs in Baseline JIT (`style`, `getComputedStyle`, `attributes`, class-prototype `Proxy`, module namespace)
//! - `fast_setter_stub` (JS closure setters, stack preservation, strict/sloppy readonly, `id`/`textContent`/ShadowRoot `innerHTML`)
//! - DOM / Selector / `Map` / `Set` JIT intrinsics
//! - `StyleShareCache` (sibling sharing, `#anc`/`[id=...]`/`:host(#...)` non-sharing, `:empty` text reactivity)
//! - `display_layer.flatten` z-index ordering & zero-copy fast paths

const std = @import("std");
const dom = @import("../dom.zig");
const display = @import("../paint/display.zig");
const display_layer = @import("../paint/display_layer.zig");
const util = @import("tests_util.zig");
const Run = util.Run;

test "w22 exotic ICs, fast_setter_stub, and module namespace in Baseline JIT" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    const gpa = std.testing.allocator;
    const mod_src = "export let count = 10; export function inc(x) { return count + x; }";
    var enc_mod: std.ArrayList(u8) = .empty;
    defer enc_mod.deinit(gpa);
    try util.appendEncoded(gpa, &enc_mod, mod_src);

    var page_html: std.ArrayList(u8) = .empty;
    defer page_html.deinit(gpa);
    try page_html.appendSlice(gpa,
        \\<!doctype html>
        \\<div id="box" data-a="1" data-b="2" style="color: rgb(1, 2, 3); width: 20px;">hi</div>
        \\<div id="sh"></div>
        \\<script type="importmap">{"imports":{"w22mod":"data:text/javascript,
    );
    try page_html.appendSlice(gpa, enc_mod.items);
    try page_html.appendSlice(gpa,
        \\"}}</script>
        \\<script type="module">
        \\  import * as ns from "w22mod";
        \\  let sum = 0;
        \\  for (let i = 0; i < 150; i++) sum += ns.count + ns.inc(1);
        \\  let nsErr = false;
        \\  for (let i = 0; i < 150; i++) {
        \\    try { ns.count = i; } catch (e) { if (e instanceof TypeError) nsErr = true; }
        \\  }
        \\  window.__w22Mod = sum + ":" + nsErr;
        \\</script>
    );

    try r.html(page_html.items);
    try r.waitJs("window.__w22Mod !== undefined");
    try r.expectJs("window.__w22Mod", "3150:true");

    // Exotic ICs: style, getComputedStyle, attributes, class-prototype Proxy.
    try r.expectJs(
        \\(() => {
        \\  const el = document.getElementById("box");
        \\  let c = "", w = "", cs = "", alen = 0, aname = "";
        \\  for (let i = 0; i < 150; i++) {
        \\    el.style.width = (20 + (i & 3)) + "px";
        \\    c = el.style.color;
        \\    w = el.style.width;
        \\    cs = getComputedStyle(el).color;
        \\    alen = el.attributes.length;
        \\    aname = el.attributes[0].name;
        \\  }
        \\  const hadCssText = el.style.cssText.indexOf("color") !== -1;
        \\  function ProtoHolder() {}
        \\  ProtoHolder.prototype = new Proxy({ k: 10 }, {
        \\    get(t, p) { return p === "dyn" ? 33 : Reflect.get(t, p); },
        \\    set(t, p, v) { t[p] = v + 1; return true; }
        \\  });
        \\  const ph = new ProtoHolder();
        \\  class Sub {}
        \\  Object.setPrototypeOf(Sub.prototype, new Proxy({ m: 7 }, {
        \\    get(t, p) { return p === "x" ? 5 : Reflect.get(t, p); }
        \\  }));
        \\  const sub = new Sub();
        \\  let psum = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    psum += ph.k + ph.dyn + sub.m + sub.x;
        \\    ph.written = i;
        \\  }
        \\  return [c, w, cs, alen >= 3, aname.length > 0, hadCssText, psum, ph.written].join("|");
        \\})()
    , "rgb(1, 2, 3)|21px|rgb(1, 2, 3)|true|true|true|8250|150");

    // fast_setter_stub: stack value preservation, strict/sloppy readonly, id/textContent/ShadowRoot.innerHTML.
    try r.expectJs(
        \\(() => {
        \\  let log = 0;
        \\  const o1 = { set p(v) { log += v; return 999; } };
        \\  class Holder {
        \\    set q(v) { this._q = v * 2; return -1; }
        \\    get q() { return this._q; }
        \\  }
        \\  const o2 = new Holder();
        \\  let acc = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    const t = 5;
        \\    const r = (o1.p = (o2.q = i)) + t;
        \\    acc += r;
        \\  }
        \\  const roStrict = (() => {
        \\    "use strict";
        \\    const r = { get p() { return 1; } };
        \\    let err = 0;
        \\    for (let i = 0; i < 150; i++) {
        \\      try { r.p = i; } catch (e) { if (e instanceof TypeError) err++; }
        \\    }
        \\    return err;
        \\  })();
        \\  const ro = { get p() { return 7; } };
        \\  let sloppyVal = -1;
        \\  for (let i = 0; i < 150; i++) sloppyVal = (ro.p = i + 10);
        \\  const dv = document.createElement("div");
        \\  const sr = document.getElementById("sh").attachShadow({ mode: "open" });
        \\  for (let i = 0; i < 150; i++) {
        \\    dv.id = null;
        \\    dv.textContent = "tmp";
        \\    dv.textContent = null;
        \\    sr.innerHTML = "<b id='in'>" + i + "</b>";
        \\  }
        \\  return [log, o2.q, acc, roStrict, sloppyVal, ro.p, dv.id, dv.textContent, sr.firstChild.tagName, sr.firstChild.textContent].join("|");
        \\})()
    , "11175|298|11925|150|159|7|null||B|149");
}

test "w22 DOM, selector, Map, and Set Baseline JIT intrinsics" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<div id="root"><span class="a b" id="s1">hello</span><input id="inp" type="checkbox" value="v0"></div>
    );

    try r.expectJs(
        \\(() => {
        \\  const root = document.getElementById("root");
        \\  const s1 = document.getElementById("s1");
        \\  const inp = document.getElementById("inp");
        \\  const txt = s1.firstChild;
        \\  let sameCn = true, sameCh = true, tag = "", nv = "", tv = "";
        \\  for (let i = 0; i < 150; i++) {
        \\    if (root.childNodes !== root.childNodes) sameCn = false;
        \\    if (root.children !== root.children) sameCh = false;
        \\    tag = s1.tagName;
        \\    txt.data = "d" + i;
        \\    nv = txt.nodeValue;
        \\    tv = s1.nodeValue === null ? "null" : "bad";
        \\    inp.value = "val" + i;
        \\    inp.checked = (i & 1) === 0;
        \\  }
        \\  let qHit = 0, qAll = 0, mHit = 0, cHit = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    if (document.querySelector("#s1") === s1) qHit++;
        \\    qAll += document.querySelectorAll("#root > *").length;
        \\    if (s1.matches("span.a")) mHit++;
        \\    if (s1.closest("#root") === root) cHit++;
        \\  }
        \\  for (let i = 0; i < 150; i++) {
        \\    s1.classList.add("c");
        \\    s1.classList.remove("c");
        \\    s1.classList.toggle("tog", (i & 1) === 0);
        \\  }
        \\  const repl = document.createElement("em");
        \\  repl.textContent = "rep";
        \\  let cmOk = true, fragOk = true, clTag = "";
        \\  for (let i = 0; i < 150; i++) {
        \\    const cm = document.createComment("c" + i);
        \\    const fg = document.createDocumentFragment();
        \\    if (cm.nodeType !== 8 || cm.data !== "c" + i) cmOk = false;
        \\    fg.appendChild(cm);
        \\    if (fg.childNodes.length !== 1) fragOk = false;
        \\    const cl = repl.cloneNode(true);
        \\    clTag = cl.tagName + ":" + cl.textContent;
        \\  }
        \\  const oldChild = root.replaceChild(repl, s1);
        \\  const containsOk = root.contains(repl) && !root.contains(oldChild) && root.hasChildNodes();
        \\  const mp = new Map();
        \\  const st = new Set();
        \\  let mapHits = 0, setHits = 0;
        \\  for (let i = 0; i < 150; i++) {
        \\    mp.set("k" + (i & 7), i);
        \\    if (mp.has("k" + (i & 7))) mapHits += mp.get("k" + (i & 7));
        \\    st.add(i & 7);
        \\    if (st.has(i & 7)) setHits++;
        \\  }
        \\  mp.set(NaN, 42);
        \\  st.add(-0);
        \\  const zeroOk = st.has(+0) && mp.get(NaN) === 42 && mp.get("missing") === undefined;
        \\  return [sameCn, sameCh, root.children.length, tag, nv, tv, inp.value, inp.checked,
        \\    qHit, qAll, mHit, cHit, s1.classList.contains("tog"), cmOk, fragOk, clTag,
        \\    containsOk, mp.size, st.size, mapHits, setHits, zeroOk].join("|");
        \\})()
    , "true|true|2|SPAN|d149|null|val149|false|150|300|150|150|false|true|true|EM:rep|true|9|8|11175|150|true");
}

test "w22 StyleShareCache sharing, ancestor/host id non-sharing, and :empty reactivity" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<style>
        \\  .row { color: rgb(10, 20, 30); }
        \\  .child { color: rgb(0, 0, 255); }
        \\  #specific-anc .child { color: rgb(255, 0, 0); }
        \\  [id="attr-anc"] .achild { color: rgb(12, 34, 56); }
        \\  .achild { color: rgb(65, 43, 21); }
        \\  .ebox { background-color: rgb(200, 0, 0); }
        \\  .ebox:empty { background-color: rgb(0, 128, 0); }
        \\</style>
        \\<ul id="list"></ul>
        \\<div id="specific-anc"><span class="child" id="c1">a</span></div>
        \\<div id="other-anc"><span class="child" id="c2">a</span></div>
        \\<div id="other-attr-anc"><span class="achild" id="ac1">a</span></div>
        \\<div id="eb" class="ebox">a</div>
        \\<div id="specific-host"></div>
        \\<div id="plain-host"></div>
    );

    try r.expectJs(
        \\(() => {
        \\  const ul = document.getElementById("list");
        \\  for (let i = 0; i < 24; i++) {
        \\    const li = document.createElement("li");
        \\    li.className = "row";
        \\    li.textContent = "x";
        \\    ul.appendChild(li);
        \\  }
        \\  const row0 = getComputedStyle(ul.firstChild).color;
        \\  const row23 = getComputedStyle(ul.lastChild).color;
        \\  const c1 = document.getElementById("c1");
        \\  const c2 = document.getElementById("c2");
        \\  const c1Before = getComputedStyle(c1).color;
        \\  const c2Before = getComputedStyle(c2).color;
        \\  document.getElementById("other-anc").id = "specific-anc";
        \\  const c2After = getComputedStyle(c2).color;
        \\  const ac1 = document.getElementById("ac1");
        \\  const acBefore = getComputedStyle(ac1).color;
        \\  document.getElementById("other-attr-anc").setAttribute("id", "attr-anc");
        \\  const acAfter = getComputedStyle(ac1).color;
        \\  const eb = document.getElementById("eb");
        \\  const e0 = getComputedStyle(eb).backgroundColor;
        \\  eb.firstChild.data = "b";
        \\  const e1 = getComputedStyle(eb).backgroundColor;
        \\  eb.firstChild.data = "";
        \\  const e2 = getComputedStyle(eb).backgroundColor;
        \\  eb.firstChild.data = "b";
        \\  const e3 = getComputedStyle(eb).backgroundColor;
        \\  const sCss = "<style>:host(#specific-host) .sc { color: rgb(1, 2, 3); } .sc { color: rgb(4, 5, 6); }</style><span class='sc'>x</span>";
        \\  const h1 = document.getElementById("specific-host");
        \\  const h2 = document.getElementById("plain-host");
        \\  const sr1 = h1.attachShadow({ mode: "open" });
        \\  const sr2 = h2.attachShadow({ mode: "open" });
        \\  sr1.innerHTML = sCss;
        \\  sr2.innerHTML = sCss;
        \\  const sc1 = getComputedStyle(sr1.querySelector(".sc")).color;
        \\  const sc2Before = getComputedStyle(sr2.querySelector(".sc")).color;
        \\  h2.id = "specific-host";
        \\  const sc2After = getComputedStyle(sr2.querySelector(".sc")).color;
        \\  return [row0, row23, c1Before, c2Before, c2After, acBefore, acAfter,
        \\    e0, e1, e2, e3, sc1, sc2Before, sc2After].join("|");
        \\})()
    , "rgb(10, 20, 30)|rgb(10, 20, 30)|rgb(255, 0, 0)|rgb(0, 0, 255)|rgb(255, 0, 0)|rgb(65, 43, 21)|rgb(12, 34, 56)|rgb(200, 0, 0)|rgb(200, 0, 0)|rgb(0, 128, 0)|rgb(200, 0, 0)|rgb(1, 2, 3)|rgb(4, 5, 6)|rgb(1, 2, 3)");
}

test "w22 display_layer.flatten z-index ordering and fast paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scrolls: std.AutoHashMapUnmanaged(*dom.Node, [2]f32) = .empty;
    var b: display.Builder = .{ .arena = a, .m = undefined, .scrolls = &scrolls };

    const mk = struct {
        fn item(tag: f32) display.Item {
            return .{ .kind = .hit, .rect = .{ .x = tag }, .clip = 0 };
        }
    }.item;

    // Empty fast path.
    var empty_entries: display_layer.Entries = .empty;
    var empty_layer: display_layer.Layer = .{ .stacked = &empty_entries };
    try std.testing.expectEqual(@as(usize, 0), (try display_layer.flatten(&b, &empty_layer, &.{})).len);

    // Single bucket fast path (blocks only, zero-copy).
    var b_only: [2]display.Item = .{ mk(1), mk(2) };
    var blocks_layer: display_layer.Layer = .{ .stacked = &empty_entries };
    try blocks_layer.blocks.appendSlice(a, &b_only);
    const out_blocks = try display_layer.flatten(&b, &blocks_layer, &.{});
    try std.testing.expectEqual(blocks_layer.blocks.items.ptr, out_blocks.ptr);

    // Single stacked entry zero-copy fast path.
    var e1_items: [1]display.Item = .{mk(9)};
    var single_entries = [_]display_layer.Entry{.{ .z = 3, .items = &e1_items }};
    var empty_for_entry: display_layer.Layer = .{ .stacked = &empty_entries };
    const out_single = try display_layer.flatten(&b, &empty_for_entry, &single_entries);
    try std.testing.expectEqual(@as([*]const display.Item, &e1_items), out_single.ptr);

    // Multi-bucket + unsorted z-index entries around own background (CSS Appendix E order).
    var full: display_layer.Layer = .{ .own = 1, .stacked = &empty_entries };
    try full.blocks.appendSlice(a, &.{ mk(10), mk(20) });
    try full.floats.appendSlice(a, &.{mk(30)});
    try full.inlines.appendSlice(a, &.{mk(40)});
    var z_pos5 = [_]display.Item{mk(50)};
    var z_neg2 = [_]display.Item{mk(60)};
    var z_zero = [_]display.Item{mk(70)};
    var z_neg10 = [_]display.Item{mk(80)};
    var mixed = [_]display_layer.Entry{
        .{ .z = 5, .items = &z_pos5 },
        .{ .z = -2, .items = &z_neg2 },
        .{ .z = 0, .items = &z_zero },
        .{ .z = -10, .items = &z_neg10 },
    };
    const merged = try display_layer.flatten(&b, &full, &mixed);
    const want = [_]f32{ 10, 80, 60, 20, 30, 40, 70, 50 };
    try std.testing.expectEqual(want.len, merged.len);
    for (want, merged) |w, got| try std.testing.expectEqual(w, got.rect.x);
}
