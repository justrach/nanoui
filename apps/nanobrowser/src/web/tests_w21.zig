//! Wave 21 regression tests:
//! - JIT precompile + `CbRunner` immediate compile + `hasOwnProperty`/`RegExp.test` intrinsics + exotic IC caching
//! - JSON SWAR `parse`/`stringify` & `String.prototype.replaceAll` ASCII fast path
//! - Shadow-DOM / interior OOF boundary tracking & relayout (`<slot>` & `@container` bailouts)
//! - `TextPieceCache` reuse after `.space` with kerning parity
//! - Single-pass `fast_fragment` parity with `html.parseFragmentWith`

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

test "w21 JIT precompile, CbRunner hot callbacks, builtins, and exotic IC caching" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<div id="wrap"><span name="alpha" id="s0">A</span><span name="beta" id="s1">B</span><span name="getItem" id="s2">C</span></div>
        \\<script>
        \\  function onceInit(x) { return x * 2 + 1; }
        \\  function sumLoop(arr) {
        \\    let s = 0;
        \\    for (let i = 0; i < arr.length; i++) s += arr[i];
        \\    return s;
        \\  }
        \\  window.__onceRes = onceInit(20);
        \\  window.__sumRes = sumLoop([1, 2, 3, 4, 5]);
        \\</script>
        \\<script type="module">
        \\  function modDouble(v) { return v + v; }
        \\  let total = 0;
        \\  for (let i = 0; i < 40; i++) total += modDouble(i);
        \\  window.__modRes = total;
        \\</script>
    );

    try r.waitJs("window.__modRes === 1560");
    try r.expectJs("window.__onceRes + ',' + window.__sumRes + ',' + window.__modRes", "41,15,1560");

    try r.expectJs(
        \\(() => {
        \\  // CbRunner.initCount hot callback path (map / filter / reduce + closure + len == 1 fallback)
        \\  const base = [1, 2, 3, 4, 5, 6, 7, 8];
        \\  const bias = 10;
        \\  const mapped = base.map((x, idx) => x * 2 + idx + bias);
        \\  const filtered = mapped.filter(v => v % 2 === 0);
        \\  const reduced = filtered.reduce((acc, v) => acc + v, 5);
        \\  const single = [9].map(x => x + 1);
        \\  if (mapped.join(',') !== '12,15,18,21,24,27,30,33') return 'map:' + mapped.join(',');
        \\  if (filtered.join(',') !== '12,18,24,30') return 'filter:' + filtered.join(',');
        \\  if (reduced !== 89 || single[0] !== 10) return 'reduce:' + reduced + '/' + single[0];
        \\
        \\  // Object.prototype.hasOwnProperty.call + RegExp.prototype.test hot loops (JIT intrinsics)
        \\  const proto = { inherited: 1 };
        \\  const obj = Object.create(proto);
        \\  obj.alpha = 11;
        \\  Object.defineProperty(obj, 'hiddenOwn', { value: 22, enumerable: false });
        \\  const hasOwn = Object.prototype.hasOwnProperty;
        \\  let ownScore = 0;
        \\  for (let i = 0; i < 320; i++) {
        \\    if (hasOwn.call(obj, 'alpha')) ownScore += 1;
        \\    if (hasOwn.call(obj, 'hiddenOwn')) ownScore += 2;
        \\    if (hasOwn.call(obj, 'inherited')) ownScore += 100;
        \\    if (hasOwn.call(obj, 'missing')) ownScore += 1000;
        \\  }
        \\  if (ownScore !== 320 * 3) return 'hasOwn:' + ownScore;
        \\
        \\  const rePlain = /^[a-z]+_[0-9]+$/;
        \\  const reGlobal = /foo[0-9]/g;
        \\  let reHits = 0;
        \\  let globalSeq = [];
        \\  for (let i = 0; i < 300; i++) {
        \\    if (rePlain.test(i % 2 === 0 ? 'item_42' : 'BAD')) reHits++;
        \\  }
        \\  const sample = 'foo1 bar foo2';
        \\  globalSeq.push(reGlobal.test(sample), reGlobal.lastIndex, reGlobal.test(sample), reGlobal.lastIndex, reGlobal.test(sample), reGlobal.lastIndex);
        \\  if (reHits !== 150) return 'reHits:' + reHits;
        \\  if (globalSeq.join(',') !== 'true,4,true,13,false,0') return 'reGlobal:' + globalSeq.join(',');
        \\
        \\  // Exotic Storage & HTMLCollection prototype method IC + symbol lookup + non-reserved named lookup
        \\  localStorage.clear();
        \\  localStorage.setItem('getItem', 'stored_val');
        \\  localStorage.setItem('alpha', 'A1');
        \\  let stOk = 0;
        \\  for (let i = 0; i < 300; i++) {
        \\    if (localStorage.getItem('alpha') === 'A1' && localStorage.getItem('getItem') === 'stored_val') stOk++;
        \\  }
        \\  if (stOk !== 300 || typeof localStorage.getItem !== 'function') return 'storage:' + stOk;
        \\
        \\  const coll = document.getElementById('wrap').children;
        \\  let collScore = 0;
        \\  for (let i = 0; i < 300; i++) {
        \\    if (coll.item(0).id === 's0' && coll.namedItem('beta').id === 's1') collScore++;
        \\  }
        \\  const iterType = typeof coll[Symbol.iterator];
        \\  if (collScore !== 300 || iterType !== 'function' || coll.namedItem('getItem').id !== 's2' || coll.alpha.id !== 's0') {
        \\    return 'coll:' + collScore + '/' + iterType + '/' + (coll.alpha && coll.alpha.id);
        \\  }
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w21 JSON SWAR parse/stringify and String.prototype.replaceAll ASCII fast path" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html("<!doctype html><div>json</div>");
    try r.expectJs(
        \\(() => {
        \\  // Large clean ASCII (>32 bytes for SWAR 8-byte chunks), escaped ASCII, and UTF-8
        \\  const cleanLong = 'abcdefghijklmnopqrstuvwxyz_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_clean_payload';
        \\  const utf8Text = 'héllo 🌍 world 🚀 café\n"quoted"\\slash\t\u0041';
        \\  const srcObj = {
        \\    longKeyABCDEFGHIJKLMNOPQRSTUVWXYZ: cleanLong,
        \\    shortKey: 42,
        \\    flag: true,
        \\    nil: null,
        \\    escaped: utf8Text,
        \\    nested: { a: [], b: {}, c: [1, cleanLong, false] },
        \\    'bad\n"key': 'ok'
        \\  };
        \\  const compact = JSON.stringify(srcObj);
        \\  const parsed = JSON.parse(compact);
        \\  if (parsed.longKeyABCDEFGHIJKLMNOPQRSTUVWXYZ !== cleanLong) return 'clean';
        \\  if (parsed.escaped !== utf8Text) return 'utf8:' + JSON.stringify(parsed.escaped);
        \\  if (parsed['bad\n"key'] !== 'ok' || parsed.nested.c[1] !== cleanLong) return 'nested';
        \\
        \\  const pretty = JSON.stringify({ clean: 'abcdef0123456789abcdef', emptyArr: [], emptyObj: {}, esc: 'a"b' }, null, 2);
        \\  const parsedPretty = JSON.parse(pretty);
        \\  if (!pretty.includes('\n  "clean": "abcdef0123456789abcdef"') || parsedPretty.esc !== 'a"b') return 'pretty:' + pretty;
        \\
        \\  const rev = JSON.parse('{"a":1,"b":"x"}', (k, v) => (k === 'a' ? v * 10 : v));
        \\  if (rev.a !== 10 || rev.b !== 'x') return 'rev';
        \\
        \\  // String.prototype.replaceAll: clean ASCII SWAR path, `$` special patterns, empty, UTF-8
        \\  const hay = '0123456789_alpha_abcdefghijklmnopqrstuvwxyz_alpha_0123456789_alpha_tail';
        \\  const repClean = hay.replaceAll('alpha', 'OMEGA_LONG');
        \\  if (repClean !== '0123456789_OMEGA_LONG_abcdefghijklmnopqrstuvwxyz_OMEGA_LONG_0123456789_OMEGA_LONG_tail') return 'rep1:' + repClean;
        \\  if ('ab_ab'.replaceAll('ab', '$$-$&-$\'') !== '$-ab-_ab_$-ab-') return 'repDollar1:' + 'ab_ab'.replaceAll('ab', '$$-$&-$\'');
        \\  if ('ab_ab'.replaceAll('ab', '$$-$&') !== '$-ab_$-ab') return 'repDollar2';
        \\  if ('abc'.replaceAll('', '-') !== '-a-b-c-') return 'repEmpty';
        \\  if ('café-café-!'.replaceAll('café', 'thé') !== 'thé-thé-!') return 'repUtf8';
        \\  if ('plain_no_match_0123456789abcdef'.replaceAll('zzz', 'q') !== 'plain_no_match_0123456789abcdef') return 'repMiss';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w21 shadow-DOM & interior OOF relayout plus slot and container bailouts" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();

    try r.html(
        \\<!doctype html>
        \\<div id="host" style="position:relative;width:300px;height:120px"></div>
        \\<div id="outer" style="width:300px"><div id="pop" style="position:fixed;right:20px;bottom:20px"><span id="badge">1</span></div></div>
        \\<div id="slotHost" style="width:260px"><span id="slotted">A</span></div>
        \\<script>
        \\  const sr = document.getElementById('host').attachShadow({ mode: 'open' });
        \\  sr.innerHTML = '<div id="oof" style="position:absolute;top:8px;left:12px">one</div>';
        \\  window.__sr = sr;
        \\  window.__oof = sr.getElementById('oof');
        \\
        \\  const slotSr = document.getElementById('slotHost').attachShadow({ mode: 'open' });
        \\  slotSr.innerHTML = '<div id="slotOof" style="position:absolute;top:10px;left:10px"><slot></slot></div>';
        \\  window.__slotOof = slotSr.getElementById('slotOof');
        \\</script>
    );

    const doc = r.page().doc;
    try r.expectJs(
        \\(() => {
        \\  window.__w1 = window.__oof.getBoundingClientRect().width;
        \\  window.__p1 = document.getElementById('pop').getBoundingClientRect().width;
        \\  window.__sw1 = window.__slotOof.getBoundingClientRect().width;
        \\  return (window.__w1 > 0 && window.__p1 > 0 && window.__sw1 > 0) ? 'ok' : 'zero';
        \\})()
    ,
        "ok",
    );
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node == null);

    // Case A: Mutate text inside an OOF element in a ShadowRoot without reading layout first.
    _ = try r.eval("window.__oof.firstChild.data = 'one two three four five six'; 0");
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node != null);

    try r.expectJs("window.__oof.getBoundingClientRect().width > window.__w1", "true");
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node == null);

    // Also append a styled child element inside `#oof` (`noteLayoutChange` + interior OOF).
    try r.expectJs(
        \\(() => {
        \\  window.__w1b = window.__oof.getBoundingClientRect().width;
        \\  const sp = document.createElement('span');
        \\  sp.style.paddingLeft = '25px';
        \\  sp.textContent = 'tail';
        \\  window.__oof.appendChild(sp);
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node != null);

    try r.expectJs("window.__oof.getBoundingClientRect().width > window.__w1b", "true");
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node == null);

    // Case B: Mutate an interior child inside a fixed-position box cleanly triggers OOF relayout.
    _ = try r.eval("document.getElementById('badge').textContent = '1234567890123'; 0");
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node != null);

    try r.expectJs("document.getElementById('pop').getBoundingClientRect().width > window.__p1", "true");
    try std.testing.expect(!doc.layout_dirty);
    try std.testing.expect(doc.oof_dirty_node == null);

    // Case C1: OOF containing <slot> bails cleanly so slotted light-DOM mutations update geometry.
    try r.expectJs(
        \\(() => {
        \\  document.getElementById('slotted').textContent = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAA';
        \\  const sw2 = window.__slotOof.getBoundingClientRect().width;
        \\  return sw2 > window.__sw1 ? 'ok' : 'sw:' + window.__sw1 + '->' + sw2;
        \\})()
    ,
        "ok",
    );

    // Case C2: Page with @container rules bails cleanly out of OOF-only flush.
    try r.html(
        \\<!doctype html>
        \\<style>
        \\  .cq { container-type: inline-size; width: 220px; }
        \\  @container (min-width: 180px) { .ct { color: rgb(7, 8, 9); } }
        \\</style>
        \\<div class="cq"><span id="cqt" class="ct">hi</span></div>
        \\<div id="absCq" style="position:absolute;top:0;left:0">one</div>
    );
    try r.expectJs(
        \\(() => {
        \\  const el = document.getElementById('absCq');
        \\  const w0 = el.getBoundingClientRect().width;
        \\  el.firstChild.data = 'one two three four';
        \\  const w1 = el.getBoundingClientRect().width;
        \\  const col = getComputedStyle(document.getElementById('cqt')).color;
        \\  return (w1 > w0 && col === 'rgb(7, 8, 9)') ? 'ok' : w0 + '->' + w1 + '/' + col;
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w21 TextPieceCache after space preserves layout and wrapping widths" {
    var r_warm: Run = undefined;
    try r_warm.start();
    defer r_warm.stop();

    const box_html =
        "<div id='b1' style='width:220px;font:20px Helvetica,sans-serif'>" ++
        "To Av Wa LT alpha beta <span id='m1'>To</span> <span id='m2'>Av</span> <span id='m3'>Wa</span> <span id='m4'>alpha</span>" ++
        "</div>";

    try r_warm.html("<!doctype html>" ++ box_html);
    try r_warm.expectJs(
        \\(() => {
        \\  const ids = ['b1', 'm1', 'm2', 'm3', 'm4'];
        \\  window.__r1 = ids.map(id => {
        \\    const rc = document.getElementById(id).getBoundingClientRect();
        \\    return [rc.x, rc.y, rc.width, rc.height];
        \\  });
        \\  const b2 = document.getElementById('b1').cloneNode(true);
        \\  b2.id = 'b2';
        \\  const spans = b2.querySelectorAll('span');
        \\  spans[0].id = 'n1'; spans[1].id = 'n2'; spans[2].id = 'n3'; spans[3].id = 'n4';
        \\  document.body.appendChild(b2);
        \\  const b1Rc = document.getElementById('b1').getBoundingClientRect();
        \\  const b2Rc = document.getElementById('b2').getBoundingClientRect();
        \\  const r2 = ['b2', 'n1', 'n2', 'n3', 'n4'].map(id => {
        \\    const rc = document.getElementById(id).getBoundingClientRect();
        \\    return [rc.x, rc.y, rc.width, rc.height];
        \\  });
        \\  for (let i = 0; i < r2.length; i++) {
        \\    const dx1 = window.__r1[i][0] - b1Rc.x;
        \\    const dx2 = r2[i][0] - b2Rc.x;
        \\    const dy1 = window.__r1[i][1] - b1Rc.y;
        \\    const dy2 = r2[i][1] - b2Rc.y;
        \\    if (Math.abs(dx1 - dx2) > 0.02 || Math.abs(dy1 - dy2) > 0.02) return 'pos:' + i + ':' + dx1 + '/' + dx2 + ',' + dy1 + '/' + dy2;
        \\    if (Math.abs(window.__r1[i][2] - r2[i][2]) > 0.02 || Math.abs(window.__r1[i][3] - r2[i][3]) > 0.02) {
        \\      return 'dim:' + i + ':' + window.__r1[i][2] + '/' + r2[i][2];
        \\    }
        \\  }
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r_warm.expectNoErrors();
}

test "w21 fast_fragment single-pass parity with html.parseFragmentWith" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html("<!doctype html><div id='host'></div>");

    const doc = r.page().doc;
    const host = doc.getElementById("host").?;

    const sp16 = "                ";
    const tab8 = "\t\t\t\t\t\t\t\t";
    const sp64 = "\n" ++ sp16 ++ sp16 ++ sp16 ++ sp16;
    const sp65 = sp64 ++ " ";
    const tabs24 = "\n" ++ tab8 ++ tab8 ++ tab8;

    const cases = [_][]const u8{
        // Clean ASCII (>32 bytes), entities, unquoted attrs, boolean attrs, duplicates
        "<div class=card data-id=42 disabled data-id=99><span title='a &amp; b' data-q=\"x &lt; y &quot;z&quot;\">plain_ascii_chunk_longer_than_32_bytes_here &amp; Tom &#x2605; Jerry</span></div>",
        // Multi-class & single-class bloom + whitespace edge cases
        "<ul class=\"  list-item  active  \"><li class=\"primary\">one</li><li class=\"   \">two</li></ul>",
        // Static newline indentation interning bounds (64 spaces, 65 spaces fallback, 24 tabs)
        "<div>" ++ sp64 ++ "<span>64sp</span>" ++ sp65 ++ "<span>65sp</span>" ++ tabs24 ++ "<span>24tab</span>\n</div>",
        // SVG nested elements & camelCase attribute name mapping
        "<div class=\"icon\"><svg viewBox=\"0 0 24 24\" preserveAspectRatio=\"xMidYMid meet\"><path d=\"M0 0L24 24\"/></svg></div>",
        // Single & double quotes + valueless attributes + >32 byte clean unescaped attr value
        "<input type=text readonly value=\"clean_attribute_value_over_32_bytes_long\" placeholder='hi'>",
    };

    for (cases) |src| {
        const fast = (try fast_fragment.tryParseFragment(doc, host, src)).?;
        const slow = try html.parseFragmentWith(doc, host, src, .{ .scripting = false });
        try expectSameTree(fast, slow);
    }

    // Verify class metadata (single class, multi-class bloom) populated in the fused loop.
    const multi_frag = (try fast_fragment.tryParseFragment(doc, host, "<div class=\"active primary\"><span class=\" only \">x</span></div>")).?;
    const outer_div = multi_frag.first_child.?;
    try std.testing.expect(!outer_div.class_single);
    try std.testing.expect(outer_div.class_filter != 0);
    const inner_span = outer_div.first_child.?;
    try std.testing.expect(inner_span.class_single);
    try std.testing.expectEqualStrings("only", inner_span.class_src[0..inner_span.class_src_len]);
    try std.testing.expect(inner_span.class_filter != 0);
}
