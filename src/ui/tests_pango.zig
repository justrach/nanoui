//! The GTK engine without a display. CI and tools/linux.Dockerfile install
//! Noto CJK and Color Emoji so a missing glyph cannot pass as a rendered one.
const std = @import("std");
const t = std.testing;
const text = @import("text.zig");
const Style = @import("types.zig").TextStyle;
const style: Style = .{ .size = 20 };

test "Pango resolves generic families independently of the default face" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    ts.setFamilies("Sans", null);
    for ([_][2][]const u8{
        .{ "ui-serif", "Serif" },
        .{ "ui-monospace", "Monospace" },
        .{ "sans-serif", "Sans" },
    }) |pair| {
        try t.expect(ts.hasLocalFont(pair[0]));
        var actual: [128]u8 = undefined;
        var expected: [128]u8 = undefined;
        try t.expectEqualStrings(ts.familyName(.{ .family = pair[1] }, &expected), ts.familyName(.{ .family = pair[0] }, &actual));
    }
}

test "Pango chooses CJK punctuation, with and without a named family" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    if (!ts.hasLocalFont("Noto Sans CJK SC")) return error.SkipZigTest;
    const sample = "macOS、Windows 中文 日本語 한글";
    for ([_]?[]const u8{ null, "Noto Sans CJK SC" }) |family| {
        const st: Style = .{ .size = 18, .family = family };
        const lay = ts.layout(sample, st);
        try t.expect(lay.geometry != null);
        var comma = false;
        for (lay.glyphs) |g| {
            try t.expect(g.glyph != 0);
            if (g.index == 5) {
                comma = true;
                try t.expect(ts.glyph(g, 0, 0) != null);
                if (family != null) try t.expectEqual(ts.font(st).id, g.font);
            }
        }
        try t.expect(comma);
        const rows = ts.wrap(sample, st, lay.width);
        try t.expectEqual(@as(usize, 1), rows.len);
        try t.expectApproxEqAbs(lay.width, rows[0].shaped.?.width, 0.01);
    }
}

test "Pango stores gray masks and actual color emoji at both scales" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    try t.expect(ts.backend == .pango);
    if (ts.backend.pango.api.pango_version() < 15000 or !ts.hasLocalFont("Noto Color Emoji")) return error.SkipZigTest;
    const lay = ts.layout("A 😀", .{ .family = "Noto Color Emoji", .size = style.size });
    try t.expectEqual(@as(usize, 3), lay.glyphs.len);
    try t.expect(lay.glyphs[2].x > lay.glyphs[1].x);
    try t.expect(lay.glyphs[2].color);
    for ([_]f32{ 1, 2 }) |scale| {
        ts.setScale(scale);
        try t.expect(ts.glyph(lay.glyphs[1], 0, 0) == null);
        const sp = ts.glyph(lay.glyphs[0], 0, 0).?;
        try t.expect(sp.y < 0 and sp.y + sp.h >= 0);
        const gen = ts.atlas.generation;
        try t.expectEqual(sp, ts.glyph(lay.glyphs[0], 0, 0).?);
        try t.expectEqual(gen, ts.atlas.generation);
        const emoji = ts.colorGlyph(lay.glyphs[2], 0).?;
        try t.expect(emoji.w > 10 and emoji.w < 45);
        const px = ts.images.pixels;
        var i: usize = 0;
        while (i < px.len) : (i += 4) if (px[i + 3] != 0 and px[i] != px[i + 2]) break;
        try t.expect(i < px.len);
        ts.images.invalidateAtlas();
        ts.atlas.reset();
    }
}

test "Pango carets and bidi ranges are byte based" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const cases = [_]struct { []const u8, bool }{
        .{ "office", false }, .{ "e\u{301}", false },
        .{ "👨‍👩‍👦", false },
        .{ "مرحبا", true },
        .{ "שלום", true },
    };
    for (cases) |case| {
        const s, const rtl = case;
        const lay = ts.layout(s, style);
        try t.expectEqual(@as(usize, 0), ts.indexAt(s, style, if (rtl) lay.width + 1 else -1));
        try t.expectEqual(s.len, ts.indexAt(s, style, if (rtl) -1 else lay.width + 1));
        try t.expectApproxEqAbs(if (rtl) lay.width else @as(f32, 0), ts.caretX(s, style, 0), 0.01);
        try t.expectApproxEqAbs(if (rtl) @as(f32, 0) else lay.width, ts.caretX(s, style, s.len), 0.01);
        var i: usize = 0;
        while (i < s.len) {
            try t.expectEqual(i, ts.indexAt(s, style, ts.caretX(s, style, i)));
            i = @import("text_selection.zig").graphemeEnd(s, i);
        }
    }
    const mixed = "abc אבג def";
    const n = ts.layout(mixed, style).geometry.?;
    const ranges = n.ranges(1, "abc א".len);
    defer ranges.deinit();
    try t.expect(ranges.count >= 2);
    try t.expect(ranges.get(0)[1] < ranges.get(1)[0]);
    try t.expect(ts.width("a\x00b\xff", style) > ts.width("a", style));
}

test "Pango refreshes pending faces and respects their coverage" {
    const registry = @import("font_registry.zig");
    const bytes = try @import("tt/testfont.zig").build(t.allocator, .{ .family = "Later", .advance = 800 });
    defer t.allocator.free(bytes);
    const family = "test-pango-pending";
    try registry.registerFace(t.allocator, .{ .family = family, .pending = true, .ranges = &.{.{ 'a', 'b' }} });
    defer registry.unregisterFamilies(family);
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const st: Style = .{ .size = 10, .family = family };
    try t.expect(!ts.familyHasChar(family, 'a'));
    const before = ts.width("ab", st);
    try registry.fillFace(family, 0, bytes, null);
    ts.syncFonts();
    try t.expect(ts.familyHasChar(family, 'a'));
    try t.expect(!ts.familyHasChar(family, 'c'));
    try t.expectApproxEqAbs(@as(f32, 16), ts.width("ab", st), 0.01);
    registry.unregisterFamilies(family);
    ts.syncFonts();
    try t.expectApproxEqAbs(before, ts.width("ab", st), 0.01);
}

test "Pango ignores a rejected file without losing the other app fonts" {
    const registry = @import("font_registry.zig");
    const sfnt = @import("tt/sfnt.zig");
    const bytes = try @import("tt/testfont.zig").build(t.allocator, .{ .advance = 900 });
    defer t.allocator.free(bytes);
    const family = "test-pango-valid";
    try registry.registerFace(t.allocator, .{ .family = family, .bytes = bytes });
    defer registry.unregisterFamilies(family);
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const st: Style = .{ .size = 10, .family = family };
    try t.expectApproxEqAbs(@as(f32, 18), ts.width("ab", st), 0.01);

    // A valid sfnt directory with empty tables gets as far as Fontconfig.
    var tables: [5]sfnt.Table = undefined;
    for (&tables, [_]*const [4]u8{ "head", "maxp", "cmap", "hhea", "hmtx" }) |*table, tag| {
        table.* = .{ .tag = sfnt.tag(tag), .data = "" };
    }
    const bad = try sfnt.assemble(t.allocator, 0x00010000, &tables);
    defer t.allocator.free(bad);
    const broken = "test-pango-rejected";
    try registry.registerFace(t.allocator, .{ .family = broken, .bytes = bad });
    defer registry.unregisterFamilies(broken);
    ts.beginFrame();
    try t.expect(!ts.familyHasChar(broken, 'a'));
    try t.expect(ts.familyHasChar(family, 'a'));
    try t.expectApproxEqAbs(@as(f32, 18), ts.width("ab", st), 0.01);
}

test "Pango does not report system fallback characters for a missing local face" {
    const registry = @import("font_registry.zig");
    const name = "test-pango-local";
    try registry.registerFace(t.allocator, .{ .family = name, .local = "does-not-exist-nanoui-8712" });
    defer registry.unregisterFamilies(name);
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    try t.expect(!ts.familyHasChar(name, 'a'));
    try t.expect(ts.width("a", .{ .family = name }) > 0);
}

test "Pango local full and PostScript names select the requested face even at normal CSS weight" {
    const registry = @import("font_registry.zig");
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    if (!ts.hasFamily("Noto Serif")) return error.SkipZigTest;
    ts.setFamilies("Sans", null);
    const sample = "Welcome iii WWW";
    const bold = ts.width(sample, .{ .family = "Noto Serif", .weight = .bold, .size = 20 });
    if (bold == ts.width(sample, .{ .family = "Noto Serif", .size = 20 })) return error.SkipZigTest;
    for ([_][]const u8{ "Noto Serif Bold", "NotoSerif-Bold" }) |local| {
        const name = "test-pango-exact";
        try registry.registerFace(t.allocator, .{ .family = name, .local = local });
        defer registry.unregisterFamilies(name);
        ts.syncFonts();
        try t.expect(ts.hasLocalFont(local));
        try t.expect(!ts.hasFamily(local));
        try t.expect(!ts.familyHasChar(local, 'W'));
        try t.expect(ts.familyHasChar(name, 'W'));
        const st: Style = .{ .family = name, .size = 20 };
        var buf: [128]u8 = undefined;
        try t.expectEqualStrings("Noto Serif", ts.familyName(st, &buf));
        try t.expectApproxEqAbs(bold, ts.width(sample, st), 0.01);
    }
}

test "Pango falls through a missing family to the theme's per-character faces" {
    const registry = @import("font_registry.zig");
    const family = "test-pango-theme";
    defer registry.unregisterFamilies(family);
    for ([_]u16{ 900, 1000 }, "ab") |advance, ch| {
        const bytes = try @import("tt/testfont.zig").build(t.allocator, .{ .advance = advance });
        defer t.allocator.free(bytes);
        try registry.registerFace(t.allocator, .{ .family = family, .bytes = bytes, .ranges = &.{.{ ch, ch }} });
    }
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    ts.setFamilies(family, family);
    for ([_]bool{ false, true }) |mono| {
        const st: Style = .{ .family = "missing-nanoui-theme-test", .size = 10, .mono = mono };
        try t.expectApproxEqAbs(@as(f32, 19), ts.width("ab", st), 0.01);
        try t.expectApproxEqAbs(@as(f32, 19), ts.wrap("ab", st, 100)[0].width, 0.01);
    }

    // With the pre-1.46 API a family lookup enumerates the whole map.
    // Imported faces are already known even if enumeration is unavailable.
    const p = @import("../linux/pango.zig");
    const old = p.optional.pango_font_map_get_family;
    defer p.optional.pango_font_map_get_family = old;
    p.optional.pango_font_map_get_family = null;
    const e = &ts.backend.pango;
    const real = e.api;
    var api = real.*;
    api.pango_font_map_list_families = struct {
        fn empty(_: p.P, list: *?[*]p.P, count: *i32) callconv(.c) void {
            list.* = null;
            count.* = 0;
        }
    }.empty;
    e.api = &api;
    defer e.api = real;
    try t.expectApproxEqAbs(@as(f32, 76), ts.width("abababab", .{ .family = family, .size = 10 }), 0.01);
}

test "Pango keeps tab stops, number spacing, and logical text around a bidi cut" {
    const ui = @import("ui.zig");
    const Label = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            ui.row(c, .{ .width = .{ .px = 100 } });
            ui.text(c, "אבגדהוזחטיכלמנסעפצקרשת", .{ .size = 15, .truncate = .middle });
            ui.end(c);
        }
    };
    var label: Label = .{};
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&label, Label.view), .{});
    defer tester.deinit();
    const ts = tester.text;
    const st: Style = .{ .size = 13, .tabular = true };
    try t.expectApproxEqAbs(ts.width("111", st), ts.width("888", st), 0.01);
    try t.expectApproxEqAbs(4 * ts.width(" ", st), ts.width("\t", st), 0.01);
    for (tester.ctx.nodes.items) |node| if (node.content == .text) {
        const tx = node.content.text;
        try t.expect(std.mem.startsWith(u8, tx.str, "א") and std.mem.endsWith(u8, tx.str, "ת"));
        try t.expect(std.mem.indexOf(u8, tx.str, "…") != null);
        try t.expect(ts.width(tx.str, tx.style) <= 100.5);
        return;
    };
    return error.NoLabel;
}

test "Pango keeps ligatures when an unrelated family has a unicode range" {
    const registry = @import("font_registry.zig");
    const bytes = try @import("tt/testfont.zig").build(t.allocator, .{ .family = "Joined", .ligature = "fi", .ligature_advance = 600 });
    defer t.allocator.free(bytes);
    try registry.registerFace(t.allocator, .{ .family = "joined-a", .bytes = bytes });
    defer registry.unregisterFamilies("joined-a");
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const st: Style = .{ .size = 30, .family = "joined-a" };
    const before = ts.layout("fi", st);
    try t.expectEqual(@as(usize, 1), before.glyphs.len);
    try registry.registerFace(t.allocator, .{ .family = "unrelated-b", .bytes = bytes, .ranges = &.{.{ 'f', 'f' }} });
    defer registry.unregisterFamilies("unrelated-b");
    ts.syncFonts();
    const after = ts.layout("fi", st);
    try t.expectEqual(@as(usize, 1), after.glyphs.len);
    try t.expectApproxEqAbs(before.width, after.width, 0.01);
}

test "Pango field layouts survive zoom and font changes later in the build" {
    const ui = @import("ui.zig");
    const Editor = struct {
        buf: ui.TextBuffer = .{},
        area: bool = false,
        zoom: f32 = 1,
        font: ?[]const u8 = null,
        fn view(e: *@This(), c: *ui.Context) void {
            if (e.area) {
                _ = ui.textArea(c, &e.buf, .{ .width = .{ .px = 480 } });
            } else {
                _ = ui.textField(c, &e.buf, .{ .multiline = true, .width = .{ .px = 480 } });
            }
            c.setZoom(e.zoom);
            c.text.setFamilies(e.font, null);
        }
    };
    var e: Editor = .{};
    defer e.buf.deinit();
    e.buf.set("wwwwwwwwwwww\nwwwwwwwwwwww");
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&e, Editor.view), .{ .width = 560 });
    defer tester.deinit();
    for (0..8) |i| {
        e.area = i >= 4;
        e.zoom = if (i % 4 == 0) 1 else 1.25;
        e.font = if (i % 4 == 2) "sans-serif" else null;
        tester.frame();
        var count: usize = 0;
        for (tester.instances.items) |inst| {
            if (inst.kind == @import("gpu.zig").Kind.text) count += 1;
        }
        try t.expectEqual(@as(usize, 24), count);
    }
}

test "Pango field measurement uses the wrapped width and accessible ranges are visual" {
    const ui = @import("ui.zig");
    const Editor = struct {
        buf: ui.TextBuffer = .{},
        fn view(e: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &e.buf, .{ .multiline = true, .size = 18, .width = .{ .px = 110 }, .max_lines = 8 });
        }
    };
    const first = "abc אבג ";
    const sample = first ++ "morewords\nשלום";
    var e: Editor = .{};
    defer e.buf.deinit();
    e.buf.set(sample);
    e.buf.focus();
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&e, Editor.view), .{ .width = 400 });
    defer tester.deinit();
    tester.frame();
    const f = tester.ctx.focused_text.?;
    const access = @import("access_range.zig");
    var rects: [8]ui.Rect = undefined;
    const n = access.rangeRects(&tester.ctx, f.id, .{ .start = sample.len - "שלום".len, .end = sample.len }, &rects);
    try t.expectEqual(@as(usize, 1), n);
    try t.expect(rects[0].w > 0);
    try t.expect(access.rangeRects(&tester.ctx, f.id, .{ .start = 1, .end = "abc א".len }, &rects) >= 2);
    const wrapped = tester.text.wrap(sample, f.style.?, 90);
    try t.expectEqual(first.len, wrapped[0].end);
    const box = tester.findText(first) orelse return error.MissingRow;
    try t.expectApproxEqAbs(wrapped[0].width, box.w, 1);
}

test "Pango accumulates more than an i32 of advances" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const st: Style = .{ .size = 24, .ligatures = false };
    const advance = ts.width("WWWW", st) / 4;
    try t.expect(advance >= 1);
    const count: usize = @intFromFloat(@ceil(2097152 / advance));
    const s = try t.allocator.alloc(u8, @max(120000, count + 16));
    defer t.allocator.free(s);
    @memset(s, 'W');
    const lay = ts.layout(s, st);
    try t.expectEqual(s.len, lay.glyphs.len);
    try t.expect(lay.width > 2097152);
    try t.expect(lay.glyphs[s.len - 1].x > lay.glyphs[s.len - 2].x);
    try t.expectApproxEqAbs(lay.width, ts.caretX(s, st, s.len), 1);
    try t.expectEqual(s.len, ts.indexAt(s, st, lay.width));
}

test "Pango single lines keep separator byte positions without missing glyphs" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    for ([_][]const u8{ "a\nb", "a\rb", "a\r\nb" }) |s| {
        const lay = ts.layout(s, style);
        const spaces = if (s.len == 3) "a b" else "a  b";
        try t.expectApproxEqAbs(ts.width(spaces, style), lay.width, 0.01);
        const last = lay.glyphs[lay.glyphs.len - 1];
        try t.expectEqual(s.len - 1, last.index);
        try t.expectEqual(s.len - 1, ts.indexAt(s, style, last.x));
        for (lay.glyphs) |g| try t.expect(g.glyph != 0);
    }
    const rows = ts.wrap("a\r\nb", style, 500);
    try t.expectEqual(@as(usize, 2), rows.len);
    try t.expectEqual(@as(usize, 3), rows[1].start);
}

test "Pango line iterator keeps empty lines and each row's own layout" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const s = "first\n\nשלום\nlast\n";
    const expected = [_][]const u8{ "first", "", "שלום", "last", "" };
    const rows = ts.wrap(s, style, 500);
    try t.expectEqual(expected.len, rows.len);
    for (rows, expected) |row, str| {
        try t.expectEqualStrings(str, s[row.start..row.end]);
        try t.expectApproxEqAbs(ts.width(str, style), row.shaped.?.width, 0.01);
    }
}

test "Pango native ellipsis supplies byte ranges without changing the cached paragraph" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    const s = "01234567890123456789";
    for ([_]@import("types.zig").Truncate{ .ellipsis, .middle }) |mode| {
        const st: Style = .{ .size = 16, .mono = true, .truncate = mode };
        const original = ts.layout(s, st);
        const room = ts.width("012345678…", st) + 1;
        const cut = original.geometry.?.ellipsize(room, mode == .middle) orelse return error.NoEllipsis;
        try t.expect(cut.head > 0 and cut.head < cut.tail);
        try t.expectEqual(mode == .middle, cut.tail < s.len);
        c.begin();
        const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .color = c.theme.text } }, null);
        text.fit(&c, i, room);
        const shown = c.node(i).content.text;
        try t.expectEqualStrings(s, shown.says());
        try t.expectEqualStrings(s[0..cut.head], shown.str[0..cut.head]);
        try t.expectEqualStrings(text.ellipsis, shown.str[cut.head..][0..text.ellipsis.len]);
        try t.expectEqualStrings(s[cut.tail..], shown.str[cut.head + text.ellipsis.len ..]);
        try t.expectApproxEqAbs(original.width, text.xAt(original, s.len), 0.01);

        // Compare cached cluster positions with native cuts at different
        // widths, including uneven advances, ligatures and midpoint ties.
        const middle = mode == .middle;
        const dots = ts.width(text.ellipsis, style);
        for ([_][]const u8{ "Welcome WWW iiii", "office fi fr EEEEEEEE", s }) |sample| {
            const n = ts.layout(sample, style).geometry.?;
            var w = dots;
            while (w + 1 < n.layout.width) : (w += 2.5) {
                const fast = n.quickCut(sample, w, dots, middle) orelse break;
                try t.expectEqual(n.ellipsize(w, middle) orelse return error.NoEllipsis, fast);
            }
        }
    }
}

test "Pango native ellipsis keeps source graphemes whole after single-line cleanup" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    const s = "abc\r\ndefghijklmnop";
    const st: Style = .{ .size = 16, .mono = true, .truncate = .ellipsis };
    c.begin();
    const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .color = c.theme.text } }, null);
    text.fit(&c, i, ts.width("abc …", st) + 0.25);
    try t.expectEqualStrings("abc…", c.node(i).content.text.str);
}

test "Pango middle ellipsis preserves a whole ZWJ emoji when one fits" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    const family = "👨‍👩‍👦";
    const st: Style = .{ .size = 20, .truncate = .middle };
    const room = ts.width(family ++ "…", st) + ts.width(family, st) * 0.5;
    c.begin();
    const s = family ++ family ++ family ++ family;
    const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .color = c.theme.text } }, null);
    text.fit(&c, i, room);
    const cut = c.node(i).content.text.str;
    try t.expect(std.mem.eql(u8, cut, family ++ "…") or std.mem.eql(u8, cut, "…" ++ family));
}

test "Pango fits the reshaped Arabic letters next to a middle or final ellipsis" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    const room = 62;
    for ([_][]const u8{ "تجربة النصوص العربية الطويلة", "بسم الله الرحمن الرحيم" }) |s| {
        for ([_]f32{ 20, 24, 30 }) |size| {
            for ([_]@import("types.zig").Truncate{ .ellipsis, .middle }) |mode| {
                const st: Style = .{ .size = size, .truncate = mode };
                // Check both the initial cut and reuse from the truncation cache.
                for (0..2) |_| {
                    c.begin();
                    const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .color = c.theme.text } }, null);
                    text.fit(&c, i, room);
                    const cut = c.node(i).content.text.str;
                    try t.expect(std.mem.indexOf(u8, cut, text.ellipsis) != null);
                    try t.expect(std.unicode.utf8ValidateSlice(cut));
                    try t.expect(ts.width(cut, st) <= room);
                }
            }
        }
    }
}

test "Pango max_lines skips zero-width clusters without caching each candidate" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    const gaps: [1024][3]u8 = @splat("\u{200b}".*);
    const s = "Visible" ++ std.mem.asBytes(&gaps) ++ "\nHidden";
    const st: Style = .{ .size = 18, .wrap = true, .max_lines = 1 };
    const room = ts.width("Visible", st) + 0.5;
    c.begin();
    const lines = ts.wrap(s, st, room);
    const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .lines = lines[0..1], .color = c.theme.text } }, null);
    const before = ts.layouts.count();
    text.fitLines(&c, i, room);
    const shown = c.node(i).content.text;
    try t.expect(std.mem.endsWith(u8, shown.str, text.ellipsis));
    try t.expect(shown.lines[0].width <= room);
    try t.expect(ts.layouts.count() - before < 10);
}

test "Pango RTL truncation counts the advance of an empty tab glyph" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const s = "אב\tגדהוזחט";
    // There is room for both letters and an ellipsis, but not the tab.
    const prefix = ts.width("אב", style);
    const tab = ts.width("אב\t", style) - prefix;
    try t.expect(tab > 0);
    const room = prefix + tab / 2 + ts.width(text.ellipsis, style) + 0.5;
    var c = @import("context.zig").Context.init(t.allocator, &ts);
    defer c.deinit();
    c.begin();
    const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = style, .color = c.theme.text } }, null);
    text.fit(&c, i, room);
    const cut = c.node(i).content.text.str;
    try t.expectEqualStrings("אב…", cut);
    try t.expect(ts.width(cut, style) <= room);
}

test "Pango caret and hits stay on a middle soft-wrapped line in both directions" {
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    inline for (.{ "abc ", "שלום " }, 0..) |word, i| {
        const s = word ++ word ++ word ++ word ++ word ++ word;
        const rows = ts.wrap(s, style, ts.width(word, style) + 1);
        try t.expect(rows.len >= 3);
        const row = rows[1];
        try t.expectEqual(row.end, rows[2].start);
        const geom = row.shaped.?.geometry.?;
        const edge = geom.caret(row.end - row.start);
        try t.expectApproxEqAbs(if (i == 0) row.width else @as(f32, 0), edge, 0.01);
        try t.expectEqual(row.end - row.start, geom.hit(edge + if (i == 0) @as(f32, 1) else -1));
        try t.expectEqual(@as(usize, 0), geom.hit(geom.caret(0)));
    }
}

test "Pango retries failed app fonts only when the registry changes" {
    const registry = @import("font_registry.zig");
    const bytes = try @import("tt/testfont.zig").build(t.allocator, .{ .family = "Sync", .advance = 1000 });
    defer t.allocator.free(bytes);
    const family = "test-pango-sync";
    defer registry.unregisterFamilies(family);
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    try t.expect(ts.backend == .pango);
    const e = &ts.backend.pango;
    const real = e.api;
    var api = real.*;
    api.FcInitLoadConfigAndFonts = struct {
        fn fail() callconv(.c) ?*anyopaque {
            return null;
        }
    }.fail;
    e.api = &api;
    defer e.api = real;
    try registry.registerFace(t.allocator, .{ .family = family, .bytes = bytes });
    ts.beginFrame();
    try t.expect(ts.fontsCurrent());
    try t.expect(e.files.map == null);
    try t.expect(!ts.familyHasChar(family, 'a'));
    try t.expect(ts.width("abc", .{ .family = family }) > 0);
    const generation = e.generation;
    e.api = real;
    ts.beginFrame();
    try t.expectEqual(generation, e.generation);
    try t.expect(e.files.map == null);
    try registry.registerFace(t.allocator, .{ .family = family, .bytes = bytes, .italic = true });
    ts.beginFrame();
    try t.expect(e.files.map != null);
    try t.expect(ts.familyHasChar(family, 'a'));
    try t.expectApproxEqAbs(@as(f32, 30), ts.width("abc", .{ .family = family, .size = 10 }), 0.01);
}

test "Pango draws new outlines when an app replaces a font" {
    const registry = @import("font_registry.zig");
    const tf = @import("tt/testfont.zig");
    const family = "test-replace";
    var ts = text.TextSystem.init(t.allocator, .{ .pango = null });
    defer ts.deinit();
    const st: Style = .{ .family = family, .size = 40 };
    for ([_]u16{ 400, 900, 500, 1000 }) |advance| {
        const bytes = try tf.build(t.allocator, .{ .family = family, .advance = advance });
        defer t.allocator.free(bytes);
        try registry.registerFace(t.allocator, .{ .family = family, .bytes = bytes });
        defer registry.unregisterFamilies(family);
        ts.beginFrame();
        const lay = ts.layout("a", st);
        const sp = ts.glyph(lay.glyphs[0], 0, 0).?;
        const expected = st.size * @as(f32, @floatFromInt(advance)) / 1000;
        try t.expectApproxEqAbs(expected, lay.width, 0.01);
        // The box in the fixture has a 50-unit inset on each side.
        try t.expectApproxEqAbs(expected - 4, sp.w, 2);
    }
}
