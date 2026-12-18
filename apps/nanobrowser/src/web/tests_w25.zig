//! Wave 25 regression tests:
//! - Inline ARM64 `fast_proto_data` & `is_transition` ICs, `preventExtensions` / `is_proto` bailout, and Proxy IC bailout
//! - Long-branch fused truthiness (`emitCbnzTo` / `emitCbzTo`) & `gosub_count > 512` (`prof_jit_dis_sync == 0`)
//! - Iterative `callNonClosure` unwrap for `Function.prototype.call` / `apply`
//! - Incremental `tryDiffSheets` (removal / replacement / reorder) and non-stylesheet `<link>` `loader.forget` without `restyleAll`
//! - `TextSystem` MRU `FastCache` width & kerning equivalence across `restyleAll`

const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const util = @import("tests_util.zig");
const Run = util.Run;
const perf_rules = @import("../perf_rules.zig");

test "w25 inline ARM64 fast_proto_data, is_transition, bailouts, and Proxy IC" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  const base = { scale: 3, off: 5 };
        \\  function readProto(o) { return o.scale * 2 + o.off; }
        \\  function makeItem(x) {
        \\    const o = {};
        \\    o.a = x;
        \\    o.b = x + 1;
        \\    o.c = x + 2;
        \\    return o;
        \\  }
        \\  const inst = Object.create(base);
        \\  let pSum = 0;
        \\  for (let i = 0; i < 300; i++) {
        \\    pSum += readProto(inst);
        \\    if (i === 100) base.scale = 4;
        \\    if (i === 200) inst.off = 10;
        \\  }
        \\  let tSum = 0;
        \\  for (let i = 0; i < 300; i++) {
        \\    const item = makeItem(i & 7);
        \\    tSum += item.a + item.b + item.c;
        \\  }
        \\  const sealed = Object.preventExtensions({ a: 1 });
        \\  function addB(o, v) { o.b = v; }
        \\  for (let i = 0; i < 200; i++) addB({}, i);
        \\  addB(sealed, 99);
        \\  const sealOk = !("b" in sealed) && sealed.a === 1;
        \\  const protoCandidate = {};
        \\  for (let i = 0; i < 150; i++) addB({}, i);
        \\  const child = Object.create(protoCandidate);
        \\  addB(protoCandidate, 77);
        \\  const protoOk = child.b === 77 && protoCandidate.b === 77;
        \\  let traps = 0;
        \\  function readX(o) { return o.x; }
        \\  function writeX(o, v) { o.x = v; }
        \\  const pxTarget = { x: 1 };
        \\  const px = new Proxy(pxTarget, {
        \\    get(t, k) { if (k === "x") traps++; return t[k]; },
        \\    set(t, k, v) { if (k === "x") traps++; t[k] = v; return true; }
        \\  });
        \\  const plain = { x: 10 };
        \\  let pxSum = 0;
        \\  for (let i = 0; i < 250; i++) {
        \\    const cur = (i & 1) ? px : plain;
        \\    writeX(cur, i);
        \\    pxSum += readX(cur);
        \\  }
        \\  return [pSum, tSum, sealOk, protoOk, traps, pxTarget.x, plain.x, pxSum > 0].join("|");
        \\})()
    , "4193|4026|true|true|250|249|248|true");
}

test "w25 long-branch fused truthiness and gosub > 512 keep prof_jit_dis_sync == 0" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    const dis_before = perf_rules.prof_jit_dis_sync;
    try r.expectJs(
        \\(() => {
        \\  const pad = "s = (s + 1) | 0;".repeat(16000);
        \\  const src =
        \\    "let s = 0;" +
        \\    "if (flag) { " + pad + " }" +
        \\    "if (box.flag) { s += 100; }" +
        \\    "if (!flag) { s += 7; }" +
        \\    "return s;";
        \\  const bigFn = new Function("flag", "box", src);
        \\  const a = bigFn(true, { flag: true });
        \\  const b = bigFn(false, { flag: false });
        \\  const c = bigFn(true, { flag: false });
        \\  let tryBody = "let x = 0, y = 0;";
        \\  for (let i = 0; i < 600; i++) tryBody += "try { x += 1; } finally { y += 2; }";
        \\  tryBody += "return x + y;";
        \\  const gosubFn = new Function(tryBody);
        \\  const g1 = gosubFn();
        \\  const g2 = gosubFn();
        \\  const g3 = gosubFn();
        \\  return [a, b, c, g1, g2, g3].join("|");
        \\})()
    , "16100|7|16000|1800|1800|1800");
    try std.testing.expectEqual(dis_before, perf_rules.prof_jit_dis_sync);
}

test "w25 callNonClosure iterative fn.call and fn.apply unwrap" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div></div>");
    try r.expectJs(
        \\(() => {
        \\  function sum(a, b, c) { return (this ? this.base : 0) + a + (b === undefined ? 5 : b) + c; }
        \\  const ctx = { base: 100 };
        \\  const c1 = sum.call(ctx, 1, 2, 3);
        \\  const c2 = Function.prototype.call.call(sum, ctx, 4, 5, 6);
        \\  const a1 = sum.apply(ctx, [1, 2, 3]);
        \\  const a2 = (function(a, b, c) { "use strict"; return this !== null ? 0 : (a === undefined ? 9 : a); }).apply(null, null);
        \\  function forwardSloppy() { return sum.apply(ctx, arguments); }
        \\  function forwardStrict() { "use strict"; return sum.apply(ctx, arguments); }
        \\  const fs1 = forwardSloppy(10, 20, 30);
        \\  const fs2 = forwardStrict(10, 20, 30);
        \\  function holeCheck(a, b, c) { return (1 in arguments) + ":" + arguments.length + ":" + (a + (b === undefined ? 5 : b) + c); }
        \\  const holey = [10, , 30];
        \\  const h1 = holeCheck.apply(null, holey);
        \\  const big = new Array(75);
        \\  for (let i = 0; i < 75; i++) big[i] = i;
        \\  function takeLast() { return arguments.length + ":" + arguments[74]; }
        \\  const b75 = takeLast.apply(null, big);
        \\  const bound = sum.bind({ base: 200 }, 1);
        \\  const bc = bound.apply(ctx, [2, 3]);
        \\  let threw = false;
        \\  try { ({}).apply(null, [1]); } catch (e) { threw = e instanceof TypeError; }
        \\  let notFnThrew = false;
        \\  try { Function.prototype.apply.call(123, null, []); } catch (e) { notFnThrew = e instanceof TypeError; }
        \\  return [c1, c2, a1, a2, fs1, fs2, h1, b75, bc, threw, notFnThrew].join("|");
        \\})()
    , "106|115|106|9|160|160|true:3:45|75:74|206|true|true");
}

test "w25 tryDiffSheets removal replacement reorder and canonical link forget without restyleAll" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><html><head>
        \\<style id="s1">.a { width: 110px; } .b { width: 150px; }</style>
        \\<style id="s2">.b { width: 220px; }</style>
        \\<link id="lnk" rel="canonical" href="https://example.com/1">
        \\</head><body>
        \\<div id="da" class="a"></div><div id="db" class="b"></div>
        \\</body></html>
    );
    try r.expectJs("getComputedStyle(da).width + '|' + getComputedStyle(db).width", "110px|220px");
    r.t.frame();
    const r0 = perf_rules.prof_restyle_all;

    // 1. Mutating canonical link href must not force restyleAll.
    _ = try r.eval("lnk.setAttribute('href', 'https://example.com/2'); 0");
    r.t.frame();
    try std.testing.expectEqual(r0, perf_rules.prof_restyle_all);

    // 2. Removing #s2 increments back to #s1 rule (150px) via tryDiffSheets without restyleAll.
    try r.expectJs(
        \\(() => { s2.remove(); return getComputedStyle(da).width + '|' + getComputedStyle(db).width; })()
    , "110px|150px");
    r.t.frame();
    try std.testing.expectEqual(r0, perf_rules.prof_restyle_all);

    // 3. Adding and replacing #s3 via textContent updates without restyleAll.
    try r.expectJs(
        \\(() => {
        \\  const s3 = document.createElement('style');
        \\  s3.id = 's3';
        \\  s3.textContent = '.b { width: 330px; }';
        \\  document.head.appendChild(s3);
        \\  const w1 = getComputedStyle(db).width;
        \\  s3.textContent = '.b { width: 440px; }';
        \\  const w2 = getComputedStyle(db).width;
        \\  return w1 + '|' + w2;
        \\})()
    , "330px|440px");
    r.t.frame();
    try std.testing.expectEqual(r0, perf_rules.prof_restyle_all);

    // 4. Direct sheet slice reordering via Engine.setSheets swaps cascade winners without restyleAll.
    const eng = &r.page().engine;
    try std.testing.expectEqual(@as(usize, 2), eng.sheets.len);
    const sh0 = eng.sheets[0];
    const sh1 = eng.sheets[1];
    eng.setSheets(&.{ sh1, sh0 });
    try r.expectJs("getComputedStyle(db).width", "150px");
    r.t.frame();
    try std.testing.expectEqual(r0, perf_rules.prof_restyle_all);
    eng.setSheets(&.{ sh0, sh1 });
    try r.expectJs("getComputedStyle(db).width", "440px");
    r.t.frame();
    try std.testing.expectEqual(r0, perf_rules.prof_restyle_all);
}

test "w25 TextSystem FastCache width and kerning equivalence across restyleAll" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html><html><head><style>
        \\span { display: inline-block; font-size: 16px; }
        \\.k { letter-spacing: 2px; }
        \\.t { font-variant-numeric: tabular-nums; }
        \\.f { font-family: 'Helvetica Neue', Arial, sans-serif; }
        \\</style></head><body>
        \\<span id="w1">Hello World</span>
        \\<span id="w2">AV WA To</span>
        \\<span id="w3" class="k">Tracking</span>
        \\<span id="w4">caf&#233; na&#239;ve</span>
        \\<span id="w5" class="t">0123456789</span>
        \\<span id="w6" class="f">Stack Family</span>
        \\</body></html>
    );

    const before = try r.eval(
        \\(() => [w1, w2, w3, w4, w5, w6].map(e => Math.round(e.getBoundingClientRect().width * 100)).join('|'))()
    );
    const before_owned = try std.testing.allocator.dupe(u8, before);
    defer std.testing.allocator.free(before_owned);

    r.page().doc.touchStyle();
    r.t.frame();

    const after = try r.eval(
        \\(() => [w1, w2, w3, w4, w5, w6].map(e => Math.round(e.getBoundingClientRect().width * 100)).join('|'))()
    );
    try std.testing.expectEqualStrings(before_owned, after);

    if (comptime builtin.os.tag == .macos and @hasDecl(@TypeOf(r.t.text.*), "spaceKernAscii")) {
        const ts = r.t.text;
        const styles = [_]nanoui.ui.TextStyle{
            .{ .size = 16 },
            .{ .size = 16, .family = "Helvetica Neue, Arial" },
            .{ .size = 16, .tracking = 1.5 },
            .{ .size = 16, .tabular = true },
            .{ .size = 16, .ligatures = false },
        };
        for (styles) |st| {
            const w_a = ts.width("AV WA To 123", st);
            const w_b = ts.width("AV WA To 123", st);
            try std.testing.expectEqual(w_a, w_b);
            try std.testing.expect(w_a > 0);
            const u_a = ts.width("café", st);
            const u_b = ts.width("café", st);
            try std.testing.expectEqual(u_a, u_b);
            const k_a = ts.spaceKernAscii(st, 'A', 'V');
            const k_b = ts.spaceKernAscii(st, 'A', 'V');
            try std.testing.expectEqual(k_a, k_b);
        }
    }
}
