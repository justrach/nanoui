//! Require a real DirectWrite layout: a silent TrueType fallback must fail.
const std = @import("std");
const t = std.testing;
const text = @import("text.zig");
const ui = @import("ui.zig");
const d3d = @import("tests_d3d11.zig");
const style: ui.TextStyle = .{ .family = "Segoe UI", .size = 20 };

test "DirectWrite line maps surrogate pairs, combining marks and bidi ranges" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const sample = "A😀中";
    const lay = ts.layout(sample, style);
    const n = lay.geometry orelse return error.NotNative;
    try t.expectEqualSlices(u32, &.{ 0, 1, 1, 5, 8 }, n.paragraph.bytes);
    for ([_]usize{ 0, 1, 5, 8 }, [_]u32{ 0, 1, 3, 4 }) |byte, u| {
        try t.expectEqual(u, n.paragraph.unit(byte));
        try t.expectEqual(byte, n.hit(n.caret(byte)));
    }
    try t.expectApproxEqAbs(lay.width, n.caret(sample.len), 0.01);
    for ([_][]const u8{ "office", "e\u{301}", "سلام", "A\tB", "abc אבג def" }) |s| {
        const line = ts.layout(s, style);
        try t.expect(line.geometry != null and line.glyphs.len > 0);
        for (line.glyphs) |g| {
            try t.expect(g.native and g.index < g.cluster_end and g.cluster_end <= s.len);
            try t.expect(std.unicode.utf8ValidateSlice(s[g.index..g.cluster_end]));
        }
    }
    const mixed = ts.layout("abc אבג def", style);
    var ranges = text.ranges(mixed, 1, "abc א".len, 0);
    defer ranges.deinit();
    const a = ranges.next() orelse return error.MissingRange;
    const b = ranges.next() orelse return error.MissingRange;
    try t.expect(a[1] < b[0]);
    try t.expect(mixed.geometry != null);
}

test "DirectWrite keeps one native paragraph across styled rows, whitespace and DPI changes" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const s = "one two three  \n\nA😀中\tend\n";
    const spans = [_]ui.Span{.{ .start = 2, .end = 13, .weight = .bold }};
    const lines = ts.wrapAttributed(s, .{ .size = 16, .tracking = 0.2, .tabular = true }, &spans, 70);
    try t.expect(lines.len >= 5);
    const saved = text.Wrapped.init(&ts, lines[0]).ref();
    const initial = saved.get(&ts) orelse return error.NotNative;
    for (lines) |line| {
        const l = line.shaped orelse return error.MissingRow;
        try t.expect(l.geometry.?.paragraph == initial.geometry.?.paragraph);
        try t.expect(std.unicode.utf8ValidateSlice(s[line.start..line.end]));
        for (l.glyphs) |g| try t.expect(g.cluster_end <= line.end - line.start);
    }
    try t.expectEqual(s.len, lines[lines.len - 1].start);
    ts.setScale(1.25);
    try t.expect(saved.get(&ts) == null);
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        ts.setScale(scale);
        for ([_]f32{ 15, 16, 17 }) |size| {
            const line = ts.layout("Test 01", .{ .size = size / scale });
            try t.expect(line.geometry != null);
            try t.expectApproxEqAbs(line.width, text.xAt(line, 7), 0.01);
            if (size <= 16) try t.expectEqual(@as(u8, 1), ts.positions(line.glyphs[0]));
            try t.expect(ts.glyph(line.glyphs[0], 0, 0) != null);
        }
    }
    try t.expectEqual(@as(usize, 0), ts.atlas.native.failures);
}

test "DirectWrite wrap measures visible text but keeps trailing spaces editable" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const word = ts.width("AB", style);
    const rows = ts.wrap("AB  AB", style, word + 0.25);
    try t.expectEqual(2, rows.len);
    try t.expectEqual(4, rows[0].end);
    const lay = rows[0].shaped orelse return error.MissingRow;
    const n = lay.geometry orelse return error.NotNative;
    try t.expectApproxEqAbs(word, rows[0].width, 0.01);
    try t.expectApproxEqAbs(word, lay.width, 0.01);
    try t.expect(n.caret(4) > n.caret(3) and n.caret(3) > word);
    try t.expectEqual(3, n.hit(n.caret(3)));
    try t.expectApproxEqAbs(ts.width("AB  ", style), n.caret(4), 0.01);

    // Line metrics count UTF-16 units, including the CRLF.
    const hard = ts.wrap("A😀  \r\nB", style, 300);
    try t.expectApproxEqAbs(ts.width("A😀", style), hard[0].width, 0.01);
    try t.expectEqual("A😀  ".len, hard[0].end);
}

test "DirectWrite CPU and D3D11 draw the same layout at fractional scales" {
    const Scene = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            ui.text(c, "office 12 مرحبا", .{ .size = 14 });
            ui.text(c, "A😀 34", .{ .size = 20 });
        }
    };
    var shared: @import("tester_shared.zig").Shared = .{ .gpa = t.allocator, .renderer = {}, .text = .init(t.allocator, .directwrite) };
    defer shared.deinit();
    var scene: Scene = .{};
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| for ([_]bool{ true, false }) |solid| {
        var tester: ui.Tester = undefined;
        var theme = ui.Theme.light;
        if (!solid) theme.background = .transparent;
        try tester.init(t.allocator, .init(&scene, Scene.view), .{ .width = 260, .height = 80, .scale = scale, .theme = theme, .shared = &shared });
        defer tester.deinit();
        for (0..3) |_| tester.frame();
        try t.expect(tester.text.layout("office 12 مرحبا", .{ .size = 14 }).geometry != null);
        try t.expect(tester.text.layout("A😀 34", .{ .size = 20 }).geometry != null);
        try t.expect(tester.text.direct.?.faces.items.len > 0);
        try d3d.compare(&tester, .{ .mean = 2, .worst = 3, .off_in = 0 });
    };
}

test "DirectWrite emoji selectors and joined clusters preserve color and alpha" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    ts.setScale(1);
    for (ts.layout("❤︎", style).glyphs) |g| try t.expect(!g.color);
    for ([_][]const u8{ "😀", "❤️", "👍🏽", "👨‍👩‍👧‍👦" }) |s| {
        const l = ts.layout(s, style);
        try t.expect(l.geometry != null);
        var found = false;
        try t.expectEqual(s.len, @import("text_selection.zig").graphemeEnd(s, 0));
        for (l.glyphs) |g| {
            if (!g.color) continue;
            const sp = ts.colorGlyph(g, 0) orelse continue;
            try t.expectEqual(@as(u32, 0), g.index);
            try t.expectEqual(s.len, g.cluster_end);
            try t.expectEqual(sp, ts.colorGlyph(g, 0).?);
            const img = ts.images.pictures();
            const side: f32 = @floatFromInt(img.size);
            const x0: usize = @intFromFloat(@round(sp.uv[0] * side));
            const y0: usize = @intFromFloat(@round(sp.uv[1] * side));
            var clear = false;
            var color = false;
            for (0..@as(usize, @intFromFloat(sp.h))) |y| {
                for (0..@as(usize, @intFromFloat(sp.w))) |x| {
                    const b = img.pixels[4 * ((y0 + y) * img.size + x0 + x) ..][0..4];
                    if (b[3] == 0) clear = true;
                    try t.expect(@max(b[0], b[1], b[2]) <= b[3]);
                    if (b[0] != b[2]) color = true;
                }
            }
            try t.expect(clear and color);
            found = true;
        }
        if (!found) {
            std.debug.print("no color for {s}, glyphs {any}\n", .{ s, l.glyphs });
            return error.MissingColor;
        }
        try t.expectEqual(s.len, l.geometry.?.hit(l.width + 1));
    }
}

test "DirectWrite retries color glyphs when the next paint has decode budget" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const g = ts.layout("🌈", style).glyphs[0];
    try t.expect(g.native and g.color);
    ts.images.beginPaint();
    ts.images.decodes_left = 0;
    try t.expect(ts.colorGlyph(g, 0) == null);
    try t.expect(ts.images.wants_frame);
    ts.images.beginPaint();
    try t.expect(ts.colorGlyph(g, 0) != null);
}

test "DirectWrite layout failure only falls back for the failed paragraph" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const initial = ts.layout("Test", style);
    try t.expect(initial.geometry != null);
    const native = initial.glyphs[0];
    try t.expect(native.native);
    try t.expect(ts.layout("\xff", style).geometry == null);
    const rows = ts.wrap("Test\n\xff", style, 200);
    try t.expectEqual(2, rows.len);
    const fallback = rows[0].shaped orelse return error.MissingFallback;
    try t.expect(fallback.geometry == null and !fallback.glyphs[0].native);
    try t.expect(ts.glyph(native, 0, 0) != null);
    try t.expect(ts.glyph(fallback.glyphs[0], 0, 0) != null);
    try t.expect(ts.layout("Test", style).geometry != null);
    try t.expect(ts.layout("New", style).geometry != null);
    try t.expect(ts.wrap("New", style, 200)[0].shaped.?.geometry != null);
}

test "DirectWrite initialization failure keeps the TrueType path available" {
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    ts.atlas.native.unavailable = true;
    const line = ts.layout("Test", style);
    try t.expect(line.geometry == null and !line.glyphs[0].native);
    try t.expect(ts.wrap("Test", style, 200)[0].shaped == null);
    try t.expect(ts.glyph(line.glyphs[0], 0, 0) != null);
    try t.expect(ts.atlas.native.factory == null);
}

test "DirectWrite private font range, alias, replacement and retained row lifetime" {
    const registry = @import("font_registry.zig");
    const alias = "NanoPrivateDw";
    defer registry.unregisterFamilies(alias);
    var ts = text.TextSystem.init(t.allocator, .directwrite);
    defer ts.deinit();
    const custom: ui.TextStyle = .{ .family = alias ++ ", Segoe UI", .size = 20 };
    var saved: text.LayoutRef = .{};
    for ([_]u16{ 800, 400 }) |width| {
        const font = try @import("tt/testfont.zig").build(t.allocator, .{ .family = "Test Private", .advance = width });
        defer t.allocator.free(font);
        try registry.registerFace(t.allocator, .{ .family = alias, .bytes = font, .ranges = &.{.{ 'A', 'A' }} });
        ts.syncFonts();
        try t.expect(saved.get(&ts) == null);
        const l = ts.layout("AB", custom);
        try t.expect(l.geometry != null);
        try t.expectEqual(@as(usize, 2), l.glyphs.len);
        try t.expectApproxEqAbs(@as(f32, @floatFromInt(width)) / 50, l.glyphs[0].advance, 0.01);
        try t.expect(l.glyphs[0].font != l.glyphs[1].font);
        try t.expect(ts.glyph(l.glyphs[0], 0, 0) != null);
        const expected = l.glyphs[0].advance;
        ts.setFamilies(custom.family, null);
        const themed = ts.layout("AB", .{ .size = 20 });
        try t.expectEqual(expected, themed.glyphs[0].advance);
        try t.expect(themed.glyphs[0].font != themed.glyphs[1].font);
        const explicit = ts.layout("AB", style);
        try t.expect(explicit.glyphs[0].font == explicit.glyphs[1].font);
        try t.expect(explicit.glyphs[0].font != themed.glyphs[0].font);
        saved = text.Wrapped.init(&ts, ts.wrap("AB", custom, 50)[0]).ref();
        registry.unregisterFamilies(alias);
        ts.syncFonts();
        try t.expect(saved.get(&ts) == null);
    }
}

test "DirectWrite applies the preferred Han locale to characters and punctuation only" {
    const Com = @import("dwrite.zig").Com;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    inline for (.{ "zh-Hans", "zh-Hant", "ja-JP", "ko-KR" }) |tag| {
        var ts = text.TextSystem.init(t.allocator, .directwrite);
        defer ts.deinit();
        const languages = &ts.direct.?.languages;
        @memcpy(languages.locale[0..5], L("en-US"));
        try t.expect(!languages.take(&languages.locale));
        try t.expect(languages.take(L("en-GB\x00" ++ tag ++ "\x00ja")));
        const line = ts.layout("A中。", style);
        const l = (line.geometry orelse return error.NotNative).paragraph.native;
        for (0..3) |i| {
            var buf: [85]u16 = undefined;
            if (l.method(57, *const fn (*Com, u32, [*]u16, u32, ?*anyopaque) callconv(.winapi) i32)(l, @intCast(i), &buf, buf.len, null) < 0) return error.MissingLocale;
            const expected: []const u16 = if (i == 0) L("en-US") else L(tag);
            const actual = std.mem.sliceTo(&buf, 0);
            try t.expectEqual(expected.len, actual.len);
            for (expected, actual) |a, b| try t.expectEqual(std.ascii.toLower(@intCast(a)), std.ascii.toLower(@intCast(b)));
        }
        const han = line.glyphs[1];
        const face = ts.direct.?.faces.items[han.font].ptr;
        var names: ?*Com = null;
        if (face.method(40, *const fn (*Com, *?*Com) callconv(.winapi) i32)(face, &names) < 0) return error.MissingFamily;
        defer names.?.release();
        var family: [256]u16 = undefined;
        if (names.?.method(8, *const fn (*Com, u32, [*]u16, u32) callconv(.winapi) i32)(names.?, 0, &family, family.len) < 0) return error.MissingName;
        const name = try std.unicode.utf16LeToUtf8Alloc(t.allocator, std.mem.sliceTo(&family, 0));
        defer t.allocator.free(name);
        std.debug.print("{s} -> {s} ({d}) ", .{ tag, name, han.glyph });
        try t.expect(han.glyph != 0 and han.font != line.glyphs[0].font);
    }
}

test "DirectWrite rows retain native metrics for tabs, trailing spaces and RTL" {
    const dw = @import("dwrite.zig");
    const refs = dw.testOwnerReferences();
    for (0..5) |_| {
        var ts = text.TextSystem.init(t.allocator, .directwrite);
        defer ts.deinit();
        for ([_][]const u8{ "abc   ", "A\tB", "\t", "A\t\t", "سلام", "אבג", "中文，标点。" }) |s| {
            const l = ts.layout(s, style);
            const n = l.geometry orelse return error.NotNative;
            try t.expect(l.glyphs.len > 0);
            const rtl = l.glyphs[0].rtl;
            var sum: f32 = 0;
            for (l.glyphs) |g| sum += g.advance;
            if (@abs(sum - l.width) > 0.01) std.debug.print("for {s}: {any}\n", .{ s, l.glyphs });
            try t.expectApproxEqAbs(sum, l.width, 0.01);
            try t.expectApproxEqAbs(if (rtl) l.width else @as(f32, 0), n.caret(0), 0.01);
            try t.expectApproxEqAbs(if (rtl) @as(f32, 0) else l.width, n.caret(s.len), 0.01);
            try t.expectEqual(@as(usize, 0), n.hit(n.caret(0)));
            try t.expectEqual(s.len, n.hit(n.caret(s.len)));
        }
    }
    try t.expectEqual(refs, dw.testOwnerReferences());
}

test "DirectWrite composition and accessible ranges use the drawn line after DPI and font changes" {
    const Scene = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &s.buf, .{ .width = .{ .px = 300 }, .size = 15 });
        }
    };
    var scene: Scene = .{};
    defer scene.buf.deinit();
    const prefix = "A😀";
    scene.buf.set(prefix);
    scene.buf.focus();
    var shared: ui.TesterShared = .{ .gpa = t.allocator, .renderer = {}, .text = .init(t.allocator, .directwrite) };
    defer shared.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&scene, Scene.view), .{ .shared = &shared });
    defer tester.deinit();
    tester.settle(0.1);
    scene.buf.want_caret = prefix.len;
    tester.frame();
    tester.textOps(&.{.{ .set_marked = .{ .text = "中文", .sel_start = 3, .sel_len = 0 } }});
    for ([_]f32{ 1, 1.25, 1.5, 2, 1 }, 0..) |scale, i| {
        tester.scale = scale;
        tester.text.setScale(scale);
        tester.theme.font = if (i < 2) "Segoe UI" else "Consolas";
        tester.settle(0.1);
        const f = tester.ctx.focused_text.?;
        const row = tester.text.layout(f.text, f.style.?);
        const n = row.geometry orelse return error.NotNative;
        const origin = f.lines.?.origin.x;
        try t.expectEqual(prefix.len + 3, f.caret);
        try t.expectApproxEqAbs(origin + n.caret(f.caret), f.caret_rect.x, 0.01);
        try t.expectApproxEqAbs(origin + n.caret(prefix.len), f.clause_rect.?.x, 0.01);
        var rects: [4]ui.Rect = undefined;
        const count = @import("access_range.zig").rangeRects(&tester.ctx, f.id, .{ .start = prefix.len, .end = f.caret }, &rects);
        try t.expectEqual(@as(usize, 1), count);
        try t.expectApproxEqAbs(f.clause_rect.?.x, rects[0].x, 0.01);
        try t.expectApproxEqAbs(f.caret_rect.x, rects[0].x + rects[0].w, 0.01);
    }
}

test "DirectWrite truncation reshapes both bidi ends and the last visible row" {
    const Scene = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const col = ui.div(c).column().w(126);
            defer col.end();
            const s = "office אבג 中文标点，👨‍👩‍👧‍👦 more words for another row ending here";
            ui.text(c, s, .{ .size = 17, .truncate = .ellipsis });
            ui.text(c, s, .{ .size = 17, .truncate = .middle });
            ui.text(c, s, .{ .size = 17, .wrap = true, .max_lines = 2 });
        }
    };
    var shared: ui.TesterShared = .{ .gpa = t.allocator, .renderer = {}, .text = .init(t.allocator, .directwrite) };
    defer shared.deinit();
    var scene: Scene = .{};
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&scene, Scene.view), .{ .shared = &shared });
    defer tester.deinit();
    for (0..2) |_| {
        tester.frame();
        var cuts: usize = 0;
        for (tester.ctx.nodes.items) |node| if (node.content == .text) {
            const tx = node.content.text;
            try t.expect(std.unicode.utf8ValidateSlice(tx.str));
            const dots = std.mem.indexOf(u8, tx.str, "…") orelse return error.MissingDots;
            try t.expect(tx.whole.len > tx.str.len);
            if (tx.style.truncate == .middle) try t.expect(dots > 0 and dots + "…".len < tx.str.len);
            if (tx.style.wrap) try t.expectEqual(@as(usize, 2), tx.lines.len);
            const last = if (tx.style.wrap) tx.lines[1].start else 0;
            const shaped = tester.text.layout(tx.str[last..], tx.style);
            try t.expect(shaped.geometry != null);
            try t.expect(shaped.width <= 126.5);
            cuts += 1;
        };
        try t.expectEqual(@as(usize, 3), cuts);
    }
}

test "DirectWrite colors the Gallery globe in both the editor and the preview" {
    const Scene = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const col = ui.div(c).column().wFull();
            defer col.end();
            _ = ui.textArea(c, &s.buf, .{ .size = 15, .max_lines = 3, .bare = false });
            ui.text(c, s.buf.text(), .{ .size = 32, .family = "system-ui, sans-serif", .wrap = true, .leading = 1.15 });
        }
    };
    var scene: Scene = .{};
    defer scene.buf.deinit();
    scene.buf.set("World · 世界 · せかい · 세계 🌏");
    var tester: ui.Tester = undefined;
    try tester.init(t.allocator, .init(&scene, Scene.view), .{ .width = 620, .height = 140 });
    defer tester.deinit();
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        tester.scale = scale;
        tester.text.setScale(scale);
        tester.settle(0.1);
        const pixels = try tester.render(t.allocator);
        defer pixels.deinit(t.allocator);
        var globes: usize = 0;
        for (tester.instances.items) |quad| {
            if (quad.kind != @import("gpu.zig").Kind.color_text) continue;
            globes += 1;
            var blue = false;
            var green = false;
            const left: usize = @intFromFloat(@max(0, quad.rect[0] * scale));
            const top: usize = @intFromFloat(@max(0, quad.rect[1] * scale));
            const width: usize = @intFromFloat(quad.rect[2] * scale);
            const height: usize = @intFromFloat(quad.rect[3] * scale);
            for (top..@min(top + height, pixels.height)) |y| {
                for (left..@min(left + width, pixels.width)) |x| {
                    const px = pixels.bytes[4 * (y * pixels.width + x) ..][0..4];
                    blue = blue or px[0] > px[2] +| 40;
                    green = green or px[1] > px[2] +| 40;
                }
            }
            try t.expect(blue and green);
        }
        try t.expectEqual(@as(usize, 2), globes);
        try d3d.compare(&tester, .{ .mean = 2, .worst = 3, .off_in = 0 });
    }
}
