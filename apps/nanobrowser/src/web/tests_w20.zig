//! Wave 20 regression tests: zero-alloc CoreText widths + Stack primary attrs,
//! content-addressed scoped webfont caching, incremental layout margin-collapse
//! replay + unadopt child preservation, HTMLFastPathParser table/form/legend/SVG
//! attributes, and querySelector subtree_tag_bloom pruning.

const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const dom = @import("../dom.zig");
const dom_flags = @import("../dom_flags.zig");
const html = @import("../html/html.zig");
const fast_fragment = @import("../html/fast_fragment.zig");
const box = @import("../layout/box.zig");
const lay_mod = @import("../layout/layout.zig");
const lu = @import("../layout/tests_util.zig");
const font_cache = @import("../font_cache.zig");
const perf = @import("../perf_rules.zig");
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

test "w20 incremental layout margin-collapse replay and unadopt child preservation" {
    var t = try lu.T.init();
    defer t.deinit();
    var a1 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a1.deinit();
    var a2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a2.deinit();

    const wrap = try t.div(t.body, .{});
    const spacer = try t.div(wrap, .{ .height = lu.px(10), .margin_bottom = lu.px(20) });
    const card_a = try t.el(wrap, "article", .{ .display = .block, .margin_top = lu.px(10) });
    const inner_a = try t.div(card_a, .{ .height = lu.px(15), .margin_top = lu.px(25), .margin_bottom = lu.px(12) });
    const empty_c = try t.div(wrap, .{ .margin_top = lu.px(15), .margin_bottom = lu.px(30) });
    const card_b = try t.el(wrap, "section", .{ .display = .block, .padding_top = lu.px(4), .margin_top = lu.px(8) });
    const inner_b = try t.div(card_b, .{ .height = lu.px(20), .margin_bottom = lu.px(14) });
    const tail = try t.div(wrap, .{ .height = lu.px(10), .margin_top = lu.px(5) });

    // Pass 1: cold layout.
    t.tree = try lay_mod.runCached(a1.allocator(), t.doc, .{ .width = 800, .height = 600 }, lu.measurer, false);
    try t.rect(card_a, 0, 35, 800, 15);
    try t.rect(inner_a, 0, 35, 800, 15);
    try t.rect(card_b, 0, 80, 800, 24);
    try t.rect(inner_b, 0, 84, 800, 20);
    try t.rect(tail, 0, 118, 800, 10);
    _ = empty_c;

    // Pass 2: mutate only `spacer` height (+20px, same margin_bottom=20).
    // `card_a`, `empty_c`, `card_b`, `tail` are all adopted via Subcase A!
    var spacer_st = spacer.computed.?.*;
    spacer_st.height = lu.px(30);
    const s2 = try t.doc.arena.create(@TypeOf(spacer_st));
    s2.* = spacer_st;
    spacer.computed = s2;
    dom_flags.markSubtreeLayoutDirty(spacer);

    _ = a2.reset(.retain_capacity);
    const adopted_before_2 = perf.prof_lay_adopted;
    t.tree = try lay_mod.runCached(a2.allocator(), t.doc, .{ .width = 800, .height = 600 }, lu.measurer, true);
    try std.testing.expect(perf.prof_lay_adopted >= adopted_before_2 + 4);
    try t.rect(card_a, 0, 55, 800, 15);
    try t.rect(card_b, 0, 100, 800, 24);
    try t.rect(tail, 0, 138, 800, 10);

    // Pass 3: change spacer's bottom margin (20 -> 50) -> `card_a` unadopts due to incoming strut mismatch,
    // while `card_b` (with `no_top_collapse`) replays via Subcase B!
    var spacer_st3 = spacer.computed.?.*;
    spacer_st3.margin_bottom = lu.px(50);
    const s3 = try t.doc.arena.create(@TypeOf(spacer_st3));
    s3.* = spacer_st3;
    spacer.computed = s3;
    dom_flags.markSubtreeLayoutDirty(spacer);

    _ = a1.reset(.free_all);
    const adopted_before_3 = perf.prof_lay_adopted;
    t.tree = try lay_mod.runCached(a1.allocator(), t.doc, .{ .width = 800, .height = 600 }, lu.measurer, true);
    try std.testing.expect(perf.prof_lay_adopted > adopted_before_3);
    try t.rect(card_a, 0, 80, 800, 15);
    try t.rect(inner_a, 0, 80, 800, 15);
    try t.rect(card_b, 0, 125, 800, 24);
    try t.rect(tail, 0, 163, 800, 10);

    // Pass 4: width change (800 -> 400) causes `wrap` to unadopt in `flowChild`,
    // yet clean children inside `rebuildAdoptedContents` still have `prev_gen` and get adopted cleanly before resizing!
    _ = a2.reset(.retain_capacity);
    const adopted_before_4 = perf.prof_lay_adopted;
    t.tree = try lay_mod.runCached(a2.allocator(), t.doc, .{ .width = 400, .height = 600 }, lu.measurer, true);
    try std.testing.expect(perf.prof_lay_adopted > adopted_before_4);
    try t.rect(card_a, 0, 80, 400, 15);
    try t.rect(card_b, 0, 125, 400, 24);
    try t.rect(tail, 0, 163, 400, 10);

    // Cold-layout parity check at width=400.
    _ = a1.reset(.free_all);
    t.tree = try lay_mod.run(a1.allocator(), t.doc, .{ .width = 400, .height = 600 }, lu.measurer);
    try t.rect(card_a, 0, 80, 400, 15);
    try t.rect(card_b, 0, 125, 400, 24);
    try t.rect(tail, 0, 163, 400, 10);
}

test "w20 fast_fragment context table form legend and prefixed svg attributes" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<table id="tbl"><tbody id="tb"></tbody></table>
        \\<form id="outer_form"><div id="inside_form"></div></form>
        \\<div id="host"></div>
    );

    const doc = r.page().doc;
    const tb = doc.getElementById("tb").?;
    const tb_src = "  <tr><td>a</td><th>b</th></tr>\n";
    const fast_tb = (try fast_fragment.tryParseFragment(doc, tb, tb_src)).?;
    const slow_tb = try html.parseFragmentWith(doc, tb, tb_src, .{ .scripting = false });
    try expectSameTree(fast_tb, slow_tb);

    // Invalid content directly in <tbody> must bail cleanly to null.
    try std.testing.expect((try fast_fragment.tryParseFragment(doc, tb, "<div>bad</div>")) == null);
    try std.testing.expect((try fast_fragment.tryParseFragment(doc, tb, "badtext")) == null);

    // Form and legend outside <form> stay on fast path; nested <form> inside <form> bails cleanly.
    const host = doc.getElementById("host").?;
    const form_src = "<form id=\"f1\"><fieldset><legend>Info</legend><input name=\"q\"></fieldset></form>";
    const fast_form = (try fast_fragment.tryParseFragment(doc, host, form_src)).?;
    const slow_form = try html.parseFragmentWith(doc, host, form_src, .{ .scripting = false });
    try expectSameTree(fast_form, slow_form);

    try std.testing.expect((try fast_fragment.tryParseFragment(doc, doc.getElementById("inside_form").?, "<form><span>x</span></form>")) == null);
    try std.testing.expect((try fast_fragment.tryParseFragment(doc, host, "<p><legend>L</legend></p>")) != null);

    // SVG prefixed foreign attributes keep exact lowercase names on fast path.
    const svg_src = "<svg viewBox=\"0 0 10 10\"><use xlink:href=\"#icon\" xml:space=\"preserve\"/></svg>";
    const fast_svg = (try fast_fragment.tryParseFragment(doc, host, svg_src)).?;
    const slow_svg = try html.parseFragmentWith(doc, host, svg_src, .{ .scripting = false });
    try expectSameTree(fast_svg, slow_svg);
    const use_el = fast_svg.first_child.?.first_child.?;
    try std.testing.expectEqualStrings("#icon", use_el.attr("xlink:href").?);
    try std.testing.expectEqualStrings("preserve", use_el.attr("xml:space").?);
    try r.expectNoErrors();
}

test "w20 querySelector subtree_tag_bloom pruning on html svg fragment and selector lists" {
    var r: Run = undefined;
    try r.start();
    defer r.stop();
    try r.html(
        \\<!doctype html>
        \\<div id="wrap">
        \\  <section><span class="hit" data-k="v">S</span></section>
        \\  <svg width="20" height="20"><defs><clipPath id="cp"><rect width="4" height="4"/></clipPath></defs><path d="M0 0"/></svg>
        \\  <form><input type="text"><button type="button">Go</button></form>
        \\</div>
    );
    try r.expectJs(
        \\(() => {
        \\  if (!document.querySelector('clippath')) return 'missing-clippath';
        \\  if (!document.querySelector('rect')) return 'missing-rect';
        \\  if (document.querySelector('table')) return 'unexpected-table';
        \\  if (document.querySelector('span.hit').textContent !== 'S') return 'tag-class';
        \\  if (document.querySelectorAll('span[data-k="v"]').length !== 1) return 'attr-tag';
        \\  if (document.querySelectorAll('input, button, select').length !== 2) return 'multi';
        \\  const f = document.createRange().createContextualFragment('<ul><li>1</li><li>2</li></ul>');
        \\  if (f.querySelectorAll('li').length !== 2) return 'frag';
        \\  return 'ok';
        \\})()
    ,
        "ok",
    );
    try r.expectNoErrors();
}

test "w20 scoped font unscoped_hash, sharedWordKey, and width cache equivalence" {
    var st1: box.Style = .{};
    st1.font_family = "@1/Inter, Helvetica";
    var st2: box.Style = .{};
    st2.font_family = "@99/Inter, Helvetica";
    var st_multi1: box.Style = .{};
    st_multi1.font_family = "@4/Foo, @4/Bar, Helvetica";
    var st_multi2: box.Style = .{};
    st_multi2.font_family = "@18/Foo, @18/Bar, Helvetica";
    var st_literal: box.Style = .{};
    st_literal.font_family = "foo@bar";

    const f1 = box.fontOf(&st1);
    const f2 = box.fontOf(&st2);
    try std.testing.expect(f1.isScoped() and f2.isScoped());
    try std.testing.expect(f1.key() != f2.key());
    try std.testing.expectEqual(f1.sharedKey(42), f2.sharedKey(42));
    try std.testing.expectEqual(f1.sharedWordKey("Speedometer", 42), f2.sharedWordKey("Speedometer", 42));
    try std.testing.expect(f1.sharedKey(42) != f1.sharedKey(43));

    const fm1 = box.fontOf(&st_multi1);
    const fm2 = box.fontOf(&st_multi2);
    try std.testing.expectEqual(fm1.sharedKey(7), fm2.sharedKey(7));

    const flit = box.fontOf(&st_literal);
    try std.testing.expect(flit.sharedKey(7) != 0);

    font_cache.syncZoom(1);
    const sk = f1.sharedWordKey("Hello", 12345);
    font_cache.putWidth(sk, 42.5);
    try std.testing.expectEqual(@as(?f32, 42.5), font_cache.getWidth(f2.sharedWordKey("Hello", 12345)));
    try std.testing.expectEqual(@as(?f32, null), font_cache.getWidth(f2.sharedWordKey("Hello", 54321)));
}
