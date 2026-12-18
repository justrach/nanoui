//! Wave 18 tests: ancestor-positional cousin isolation, mid/keyframes stylesheet append,
//! native cross-frame proxy fast paths, and fast fragment `<pre>` / `<svg>` / `<table>` parity.

const std = @import("std");
const dom = @import("../dom.zig");
const html = @import("../html/html.zig");
const fast_fragment = @import("../html/fast_fragment.zig");
const util = @import("tests_util.zig");
const Run = util.Run;

fn expectSameTree(a: *const dom.Node, b: *const dom.Node) anyerror!void {
    try std.testing.expectEqual(a.kind, b.kind);
    try std.testing.expectEqual(a.ns, b.ns);
    try std.testing.expectEqualStrings(a.tag, b.tag);
    try std.testing.expectEqualStrings(a.data, b.data);
    try std.testing.expectEqual(a.attrs.items.len, b.attrs.items.len);
    for (a.attrs.items, b.attrs.items) |aa, ba| {
        try std.testing.expectEqualStrings(aa.name, ba.name);
        try std.testing.expectEqualStrings(aa.value, ba.value);
    }
    var ca = a.first_child;
    var cb = b.first_child;
    while (ca != null or cb != null) {
        try std.testing.expect(ca != null and cb != null);
        try expectSameTree(ca.?, cb.?);
        ca = ca.?.next;
        cb = cb.?.next;
    }
}

test "w18 ancestor positional isolates cousins without disabling sibling sharing" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<style>
        \\  #wrap > :nth-child(2n) .item { color: rgb(200, 10, 20); }
        \\  .item { color: rgb(1, 2, 3); }
        \\</style>
        \\<div id="wrap">
        \\  <div id="odd"><span id="o1" class="item">1</span><span id="o2" class="item">2</span></div>
        \\  <div id="even"><span id="e1" class="item">3</span><span id="e2" class="item">4</span></div>
        \\</div>
    );
    try r.expectJs(
        \\(() => {
        \\  const col = (id) => getComputedStyle(document.getElementById(id)).color;
        \\  if (col('o1') !== 'rgb(1, 2, 3)' || col('o2') !== 'rgb(1, 2, 3)') return 'odd:' + col('o1') + '/' + col('o2');
        \\  if (col('e1') !== 'rgb(200, 10, 20)' || col('e2') !== 'rgb(200, 10, 20)') return 'even:' + col('e1') + '/' + col('e2');
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    const p = r.page();
    const ix = p.engine.index.?;
    try std.testing.expect(!ix.unshareable_subj.universal);
    const o1 = p.doc.getElementById("o1").?;
    const o2 = p.doc.getElementById("o2").?;
    const e1 = p.doc.getElementById("e1").?;
    const e2 = p.doc.getElementById("e2").?;
    try std.testing.expect(ix.cousin_unshare_subj.mayMatch(e1));
    try std.testing.expectEqual(o1.computed.?, o2.computed.?);
    try std.testing.expectEqual(e1.computed.?, e2.computed.?);
    try r.expectNoErrors();
}

test "w18 insertRule on keyframes sheet with trailing sheet avoids restyleAll" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<style id="s1">@keyframes spin { from { opacity: 0; } to { opacity: 1; } } .base { color: rgb(10, 20, 30); }</style>
        \\<style id="s2">.later { font-weight: 700; }</style>
        \\<div id="box" class="base later">x</div>
    );
    try r.expectJs("getComputedStyle(document.getElementById('box')).color", "rgb(10, 20, 30)");
    const gen0 = r.page().engine.generation;
    try r.expectJs(
        \\(() => {
        \\  const s1 = document.getElementById('s1');
        \\  const box = document.getElementById('box');
        \\  s1.sheet.insertRule('.added { background-color: rgb(40, 50, 60); }', s1.sheet.cssRules.length);
        \\  box.classList.add('added');
        \\  const cs = getComputedStyle(box);
        \\  if (cs.backgroundColor !== 'rgb(40, 50, 60)') return 'bg:' + cs.backgroundColor;
        \\  if (cs.fontWeight !== '700') return 'fw:' + cs.fontWeight;
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try std.testing.expectEqual(gen0, r.page().engine.generation);
    try r.expectNoErrors();
}

test "w18 native cross-frame proxy get set call and SecurityError" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<body>
        \\  <iframe id="f" srcdoc="<span id='s0'>a</span><span id='s1'>b</span>" onload="window._fDone = (window._fDone || 0) + 1"></iframe>
        \\  <iframe id="xf" src="data:text/html,<p>x</p>" onload="window._xfDone = (window._xfDone || 0) + 1"></iframe>
        \\</body>
    );
    try r.waitJs("window._fDone && window._xfDone && document.getElementById('f').contentDocument && document.getElementById('f').contentDocument.getElementById('s1')");
    try r.expectJs(
        \\(() => {
        \\  const f = document.getElementById('f');
        \\  const xf = document.getElementById('xf');
        \\  const fw = f.contentWindow;
        \\  if (fw.document !== f.contentDocument) return 'doc_id';
        \\  const doc = fw.document;
        \\  const s0 = doc.getElementById('s0');
        \\  s0.title = 'hi';
        \\  if (s0.title !== 'hi') return 'set_get:' + s0.title;
        \\  s0.setAttribute('data-k', 'v');
        \\  if (s0.getAttribute('data-k') !== 'v') return 'attr';
        \\  const list = doc.querySelectorAll('span');
        \\  if (list[1].id !== 's1') return 'idx:' + (list[1] && list[1].id);
        \\  if (typeof fw.setTimeout.bind(fw) !== 'function') return 'bind';
        \\
        \\  let rErr = '';
        \\  try { void xf.contentWindow.secretProp; } catch (e) { rErr = e && e.name; }
        \\  if (rErr !== 'SecurityError') return 'rErr:' + rErr;
        \\  let wErr = '';
        \\  try { xf.contentWindow.secretProp = 1; } catch (e) { wErr = e && e.name; }
        \\  if (wErr !== 'SecurityError') return 'wErr:' + wErr;
        \\  if (typeof xf.contentWindow.postMessage !== 'function') return 'pm';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w18 fast_fragment pre svg and table match full HTML5 fragment parser" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div id='ctx'></div>");
    const doc = r.page().doc;
    const ctx = doc.getElementById("ctx").?;
    const a = std.testing.allocator;

    const cases = [_][]const u8{
        "<pre id=\"p\">\nline1\n  line2</pre><pre><code>\nkept</code></pre>",
        "<svg viewBox=\"0 0 24 24\" width=\"24\"><defs><linearGradient id=\"g\" gradientUnits=\"userSpaceOnUse\"><stop offset=\"0%\" stop-color=\"#fff\"/></linearGradient></defs><g><path d=\"M0 0L10 10\" fill=\"url(#g)\"/></g></svg>",
        "<table class=\"grid\"><thead><tr><th>H1</th><th>H2</th></tr></thead><tbody>\n  <tr><td>A</td><td>B</td></tr>\n</tbody></table>",
    };

    for (cases) |src| {
        const fast = (try fast_fragment.tryParseFragment(doc, ctx, src)) orelse return error.FastPathBailed;
        const slow = try html.parseFragmentWith(doc, ctx, src, .{ .scripting = false });
        const s_fast = try html.serialize(a, fast, false);
        defer a.free(s_fast);
        const s_slow = try html.serialize(a, slow, false);
        defer a.free(s_slow);
        try std.testing.expectEqualStrings(s_slow, s_fast);
        try expectSameTree(slow, fast);
    }

    try std.testing.expect((try fast_fragment.tryParseFragment(doc, ctx, "<table>stray<tr><td>x</td></tr></table>")) == null);
    try r.expectNoErrors();
}
