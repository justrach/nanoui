//! Wave 24 regression tests:
//! - Shared ARM64 IC stubs (`get_field`, `get_field_reg`, `put_field`)
//! - Native ARM64 `Array.prototype.forEach` & `map` batch stubs (params, holes, shrink, exceptions)
//! - Functional `RegExp[@@replace]` & `Object.assign` shape-merge cache
//! - Off-thread `PageReaper` page retirement with live JS worlds & arenas
//! - Comptime CSS `Prop` dispatch equivalence, `<template>` / ShadowRoot `innerHTML`, and `<select>`/`<caption>` fast fragments

const std = @import("std");
const util = @import("tests_util.zig");
const Run = util.Run;
const dom = @import("../dom.zig");
const html = @import("../html/html.zig");
const fast_fragment = @import("../html/fast_fragment.zig");
const Page = @import("../page.zig").Page;
const PageReaper = @import("../page_reaper.zig").PageReaper;
const World = @import("world.zig").World;
const prop_mod = @import("../css/prop.zig");
const css_props = @import("../css/properties.zig");
const css_values = @import("../css/values.zig");
const css_style = @import("../css/style.zig");
const style_diff = @import("../css/style_diff.zig");

test "w24 shared IC stubs: poly, mega, primitives, missing, closure accessors" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const proto = {
        \\    _v: 10,
        \\    get val() { return this._v + this.k; },
        \\    set val(x) { this._v = x * 2; }
        \\  };
        \\  const objs = [];
        \\  for (let i = 0; i < 12; i++) {
        \\    const o = Object.create(proto);
        \\    for (let j = 0; j < i; j++) o["p" + j] = j;
        \\    o.k = i + 1;
        \\    o.w = 0;
        \\    objs.push(o);
        \\  }
        \\  function readKey(o, idx) {
        \\    const m = objs[idx].k;
        \\    return o.k + (o.missing || 0) + (m - objs[idx].k);
        \\  }
        \\  let sum = 0, accSum = 0, strLenSum = 0, sliceOk = true;
        \\  const s = "abcdef";
        \\  for (let iter = 0; iter < 240; iter++) {
        \\    const idx = iter % objs.length;
        \\    const o = objs[idx];
        \\    o.w = iter;
        \\    sum += readKey(o, idx) + o.w;
        \\    o.val = idx + 1;
        \\    accSum += o.val;
        \\    strLenSum += s.length;
        \\    if (iter === 200 && s.slice(2) !== "cdef") sliceOk = false;
        \\  }
        \\  const dynProp = "k";
        \\  let regSum = 0;
        \\  for (let i = 0; i < 180; i++) regSum += objs[i % objs.length][dynProp];
        \\  return [sum, accSum, strLenSum, sliceOk, regSum].join("|");
        \\})()
    , "30240|4680|1440|true|1170");
}

test "w24 JIT Array forEach & map batch stubs: arity, holes, shrink, throw" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const xs = [];
        \\  for (let i = 1; i <= 120; i++) xs.push(i);
        \\
        \\  let hits0 = 0;
        \\  const f0 = () => { hits0++; };
        \\  const f1 = (v) => v * 2;
        \\  const f2 = (v, i) => v + i;
        \\  const f3 = (v, i, a) => v + i + a.length;
        \\  const f5 = (v, i, a, e1, e2) => (e1 === undefined && e2 === undefined ? v - i : -1);
        \\
        \\  xs.forEach(f0);
        \\  const m1 = xs.map(f1);
        \\  const m2 = xs.map(f2);
        \\  const m3 = xs.map(f3);
        \\  const m5 = xs.map(f5);
        \\
        \\  const sparse = [10, , 30];
        \\  let sparseVisits = 0;
        \\  sparse.forEach((v) => { sparseVisits += v; });
        \\  const sparseMap = sparse.map((v) => v + 1);
        \\  const holePreserved = sparseMap.length === 3 && !(1 in sparseMap) && sparseMap[0] === 11 && sparseMap[2] === 31;
        \\
        \\  const shrink = [1, 2, 3, 4, 5];
        \\  let shrinkSum = 0;
        \\  shrink.forEach((v, i, a) => { shrinkSum += v; if (i === 0) a.length = 2; if (i === 1) a.push(99); });
        \\
        \\  let caught = "";
        \\  try {
        \\    xs.forEach((v) => { if (v === 5) throw new Error("boom"); });
        \\  } catch (e) {
        \\    caught = e.message;
        \\  }
        \\  return [hits0, m1[119], m2[119], m3[0], m5[10], sparseVisits, holePreserved, shrinkSum, caught].join("|");
        \\})()
    , "120|240|239|121|1|40|true|102|boom");
}

test "w24 functional RegExp replace and Object.assign cache across GC" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    const w = r.world();
    try r.expectJs(
        \\(() => {
        \\  const reG = /(\w+)-(\d+)/g;
        \\  reG.lastIndex = 99;
        \\  const liSeen = [];
        \\  const outG = "a-1 b-22".replace(reG, (m, w, n, off, s) => {
        \\    liSeen.push(reG.lastIndex);
        \\    return w.toUpperCase() + ":" + n + "@" + off;
        \\  });
        \\  const outOnce = "a-1 b-2".replace(/(\w+)-(\d+)/, (_, w, n) => w + n);
        \\  const reY = /([a-z]+)/y;
        \\  reY.lastIndex = 2;
        \\  const outY = "xxfoo bar".replace(reY, (m, g, off) => g + "#" + off);
        \\  const empty = "ab".replace(/a*/g, (m, off) => "[" + m + ":" + off + "]");
        \\
        \\  const srcA = { a: 1, b: 2 };
        \\  const srcB = { c: 3, d: 4 };
        \\  const srcOverlap = { b: 20, e: 5 };
        \\  let assignSum = 0;
        \\  for (let i = 0; i < 60; i++) {
        \\    const o = Object.assign({}, srcA, srcB);
        \\    const o2 = Object.assign({ x: 9 }, srcA, srcOverlap);
        \\    assignSum += o.a + o.d + o2.b + o2.x;
        \\  }
        \\  return [outG, liSeen.join(","), reG.lastIndex, outOnce, outY, reY.lastIndex, empty, assignSum].join("|");
        \\})()
    , "A:1@0 B:22@4|0,0|0|a1 b-2|xxfoo#2 bar|5|[a:0][:1]b[:2]|2040");

    // Force a full GC sweep so `assign_cache` clears cleanly, then reuse cache.
    w.vm.collect();
    try r.expectJs(
        \\(() => {
        \\  let sum = 0;
        \\  const p = { k: 7 }, q = { m: 8 };
        \\  for (let i = 0; i < 40; i++) {
        \\    const o = Object.assign({ init: 1 }, p, q);
        \\    sum += o.init + o.k + o.m;
        \\  }
        \\  return String(sum);
        \\})()
    , "640");
}

test "w24 PageReaper retires live pages off-thread without leaks" {
    // Part 1: real browser navigation retirement through `Run`.
    {
        var r: Run = undefined;
        try r.start();
        defer r.stop();
        r.b.async_reap = true;
        for (0..4) |idx| {
            var buf: [256]u8 = undefined;
            const markup = try std.fmt.bufPrint(&buf, "<!doctype html><div id='n'>{d}</div><script>window.x = [1,2,3].map(v => v + {d});</script>", .{ idx, idx });
            try r.html(markup);
            r.t.frame();
        }
        r.b.reaper.deinit();
    }

    // Part 2: direct batch submission while reaper worker is active.
    const Dummy = struct {
        fn nav(_: *anyopaque, _: *Page, _: Page.Navigation) void {}
        fn redraw(_: *anyopaque) void {}
        fn loaded(_: *anyopaque, _: *Page) void {}
        fn uiCtx(_: *anyopaque) ?*@import("nanoui").ui.Context {
            return null;
        }
        fn vp(_: *anyopaque) [2]f32 {
            return .{ 800, 600 };
        }
        fn url(_: *anyopaque, _: *Page, _: bool) void {}
        fn hist(_: *anyopaque, _: *Page, _: i32) void {}
        fn retire(_: *anyopaque, p: *Page) void {
            p.busy -= 1;
        }
    };
    var dummy: u8 = 0;
    const host: Page.Host = .{
        .ctx = &dummy,
        .navigate = Dummy.nav,
        .redraw = Dummy.redraw,
        .loaded = Dummy.loaded,
        .uiContext = Dummy.uiCtx,
        .viewport = Dummy.vp,
        .urlChanged = Dummy.url,
        .history = Dummy.hist,
        .retire = Dummy.retire,
    };

    var reaper: PageReaper = .{};
    defer reaper.deinit();
    for (0..4) |_| {
        const p = try Page.create(std.testing.allocator, host);
        const w = try World.create(p);
        _ = try w.vm.eval("let s = 0; for (let i = 0; i < 20; i++) s += i; s;", "<test>");
        p.destroy();
        try std.testing.expect(p.tryDetachForReap());
        reaper.submit(p);
    }
    reaper.deinit();
}

test "w24 CSS property owner dispatch matches reference chain exhaustively" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = try dom.Document.create(alloc);
    const html_el = try doc.createElement("div");
    const svg_el = try doc.createElementNs("rect", .svg);

    const token_cases = [_][]const css_values.Token{
        &.{.{ .kind = .ident, .text = "none" }},
        &.{.{ .kind = .ident, .text = "auto" }},
        &.{.{ .kind = .dimension, .text = "px", .num = 10 }},
        &.{.{ .kind = .ident, .text = "red" }},
        &.{.{ .kind = .url, .text = "#clip" }},
    };
    const parent: css_style.Style = .{};
    const base: css_style.Style = .{};

    for ([_]*dom.Node{ html_el, svg_el }) |node| {
        for (token_cases) |toks| {
            for (std.enums.values(prop_mod.Prop)) |p| {
                var s_fast: css_style.Style = .{};
                var s_ref: css_style.Style = .{};
                var ctx_fast: css_values.Ctx = .{ .style = &s_fast, .parent = &parent, .base = &base, .node = node, .arena = alloc };
                var ctx_ref: css_values.Ctx = .{ .style = &s_ref, .parent = &parent, .base = &base, .node = node, .arena = alloc };
                const ok_fast = css_props.apply(&ctx_fast, p, toks);
                const ok_ref = css_props.applyReference(&ctx_ref, p, toks);
                try std.testing.expectEqual(ok_ref, ok_fast);
                try std.testing.expectEqual(css_style.Style.hasTransform(&s_ref), s_fast.hasTransform());
                try std.testing.expectEqual(style_diff.compare(&s_ref, &s_fast), .none);
                try std.testing.expectEqual(ctx_ref.has_content, ctx_fast.has_content);
            }
        }
    }
}

test "w24 template innerHTML, ShadowRoot innerHTML, and select/caption fast fragments" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div id='host'></div>");
    try r.expectJs(
        \\(() => {
        \\  const tpl = document.createElement("template");
        \\  tpl.innerHTML = "<tr><td>A</td></tr>";
        \\  const trTag = tpl.content.firstChild ? tpl.content.firstChild.tagName : "null";
        \\  tpl.innerHTML = "<div class='x'><span>ok</span></div>";
        \\  const divClass = tpl.content.firstChild.className;
        \\  const sr = document.getElementById("host").attachShadow({ mode: "open" });
        \\  sr.innerHTML = "<select><optgroup label='g'><option value='1'>One</option></optgroup></select><table><caption>Cap</caption><tbody><tr><td>X</td></tr></tbody></table>";
        \\  return [trTag, divClass, sr.querySelector("optgroup option").textContent, sr.querySelector("table caption").textContent].join("|");
        \\})()
    , "TR|x|One|Cap");

    // Fast-path vs full HTML5 parser exact equivalence on `<select>`, `<optgroup>`, `<option>`, `<caption>`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = try dom.Document.create(alloc);
    const div_ctx = try doc.createElement("div");

    const fast_ok = try fast_fragment.tryParseFragment(
        doc,
        div_ctx,
        "<select><optgroup label=\"G\"><option value=\"1\">One</option></optgroup></select><table><caption>Cap</caption><tbody><tr><td>C</td></tr></tbody></table>",
    );
    try std.testing.expect(fast_ok != null);
    const full_ok = try html.parseFragmentWith(
        doc,
        div_ctx,
        "<select><optgroup label=\"G\"><option value=\"1\">One</option></optgroup></select><table><caption>Cap</caption><tbody><tr><td>C</td></tr></tbody></table>",
        .{ .scripting = false },
    );
    const s_fast = try html.serialize(alloc, fast_ok.?, true);
    const s_full = try html.serialize(alloc, full_ok, true);
    try std.testing.expectEqualStrings(s_full, s_fast);

    // Nested elements inside `<option>` must bail cleanly (`null`) to full WHATWG parser.
    const bail_opt = try fast_fragment.tryParseFragment(doc, div_ctx, "<select><option><b>x</b></option></select>");
    try std.testing.expect(bail_opt == null);
}
