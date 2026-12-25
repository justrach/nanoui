//! Characters no font has, handed to the host whole (`glyph_fallback.zig`).
const std = @import("std");
const testing = std.testing;
const tt = @import("text_system.zig");
const fallback = @import("glyph_fallback.zig");
const testfont = @import("tt/testfont.zig");
const text_mod = @import("text.zig");

/// A host whose glyphs are each 9 points wide, 6 × 8 pixels, baseline 6.
const Fake = struct {
    measured: usize = 0,
    last: []const u8 = "",

    fn measure(ctx: ?*anyopaque, text: []const u8, _: f32) f32 {
        const f: *Fake = @ptrCast(@alignCast(ctx.?));
        f.measured += 1;
        f.last = text;
        return 9;
    }
    fn box(_: ?*anyopaque, _: []const u8, _: f32) ?fallback.Raster {
        return .{ .width = 6, .height = 8, .ascent = 6, .left = 2 };
    }
    /// Half-covered red, unpremultiplied as a browser canvas gives it.
    fn draw(_: ?*anyopaque, _: []const u8, _: f32, _: fallback.Raster, rgba: []u8) bool {
        var i: usize = 0;
        while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &[_]u8{ 255, 0, 0, 128 });
        return true;
    }
    fn hooks(f: *Fake) fallback.Hooks {
        return .{ .ctx = f, .measure = measure, .box = box, .draw = draw };
    }
};

test "a cluster no font has is shaped as one host glyph" {
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "Inter", .advance = 500 });
    defer gpa.free(bytes);
    var ts = tt.TextSystem.init(gpa, .truetype);
    defer ts.deinit();
    ts.backend.truetype.db.scanned = true;
    ts.backend.truetype.db.bundled = @import("font_registry.zig").registered().len;
    ts.backend.truetype.db.addMemory(bytes);
    var host: Fake = .{};
    ts.fallback_glyphs = host.hooks();
    // a, 日, b, a thumbs up with its skin tone (8 bytes), c.
    const s = "a\u{65e5}b\u{1f44d}\u{1f3fd}c";
    const lay = ts.layout(s, .{ .size = 20 });
    try testing.expectEqual(@as(usize, 5), lay.glyphs.len);
    const hosted = [_]u16{ 0, 3, 0, 8, 0 };
    for (lay.glyphs, hosted) |g, len| try testing.expectEqual(len, g.host);
    try testing.expectEqual(@as(u32, 1), lay.glyphs[1].index);
    try testing.expectEqual(@as(u32, 5), lay.glyphs[3].index);
    // Each ASCII letter is 10 points (half an em of 20); each host glyph 9.
    try testing.expectApproxEqAbs(@as(f32, 10), lay.glyphs[1].x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 19), lay.glyphs[2].x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 29), lay.glyphs[3].x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 48), lay.width, 0.001);
    try testing.expectEqual(@as(usize, 2), host.measured);
    const keycap = "1️⃣";
    const keycap_layout = ts.layout(keycap, .{ .size = 20 });
    try testing.expectEqualStrings(keycap, host.last);
    try testing.expectEqual(@as(usize, 1), keycap_layout.glyphs.len);
    try testing.expectEqual(@as(u16, keycap.len), keycap_layout.glyphs[0].host);
    try testing.expectApproxEqAbs(@as(f32, 9), keycap_layout.width, 0.001);
}

test "host glyphs are white masks, emoji keep their colours" {
    const gpa = testing.allocator;
    var images: @import("images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: fallback.Cache = .{};
    defer cache.deinit(gpa);
    var host: Fake = .{};
    const text = cache.place(gpa, &images, host.hooks(), "\u{65e5}", 4, 2).?;
    try testing.expect(!text.color);
    try testing.expectApproxEqAbs(@as(f32, 3), text.w, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 4), text.h, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3), text.ascent, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), text.left, 0.001);
    const emoji = cache.place(gpa, &images, host.hooks(), "\u{1f44d}\u{1f3fd}", 4, 2).?;
    try testing.expect(emoji.color);
    var it = cache.pixels.valueIterator();
    var seen: usize = 0;
    while (it.next()) |p| {
        const px = p.*.?;
        const first = px.bgra[0..4];
        // White coverage for text; premultiplied BGRA red for emoji.
        if (px.color) {
            try testing.expectEqualSlices(u8, &.{ 0, 0, 128, 128 }, first);
        } else {
            try testing.expectEqualSlices(u8, &.{ 128, 128, 128, 128 }, first);
        }
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 2), seen);
    // A second ask is the cache's, not the host's.
    _ = cache.place(gpa, &images, host.hooks(), "\u{65e5}", 4, 2).?;
    try testing.expectEqual(@as(usize, 2), cache.pixels.count());
    try testing.expect(fallback.colored("\u{1f1ef}\u{1f1f5}"));
    try testing.expect(!fallback.colored("\u{65e5}\u{672c}"));
}

test "a host glyph after a middle ellipsis is still the host's" {
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "Inter", .advance = 500, .ranges = &.{ .{ 0x20, 0x7e }, .{ 0x2026, 0x2026 } } });
    defer gpa.free(bytes);
    var ts = tt.TextSystem.init(gpa, .truetype);
    defer ts.deinit();
    ts.backend.truetype.db.scanned = true;
    ts.backend.truetype.db.bundled = @import("font_registry.zig").registered().len;
    ts.backend.truetype.db.addMemory(bytes);
    var host: Fake = .{};
    ts.fallback_glyphs = host.hooks();
    // "abc日e" cut to "a…日e": the head keeps a, the tail starts at 日.
    const lay = ts.layout("abc\u{65e5}e", .{ .size = 20 });
    const el = ts.layout(text_mod.ellipsis, .{ .size = 20 });
    try testing.expectEqual(@as(u16, 0), el.glyphs[0].host);
    const cut: text_mod.Cut = .{ .head = 1, .tail = 3 };
    const sliced = text_mod.sliceGlyphs(gpa, lay, el, cut).?;
    defer gpa.free(sliced.glyphs);
    try testing.expectEqual(@as(usize, 4), sliced.glyphs.len);
    const shown = "a" ++ text_mod.ellipsis ++ "\u{65e5}e";
    const g = sliced.glyphs[2];
    try testing.expectEqualStrings("日", shown[g.index..g.cluster_end]);
    try testing.expectEqualStrings("…", shown[sliced.glyphs[1].index..sliced.glyphs[1].cluster_end]);
    try testing.expectEqual(@as(u16, 3), g.host);
    try testing.expectEqualStrings("\u{65e5}", shown[g.index..][0..g.host]);
    // The ellipsis sits where b was; 日 right after it.
    try testing.expectApproxEqAbs(@as(f32, 10), sliced.glyphs[1].x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 10 + el.width), g.x, 0.001);
    try testing.expectEqual(@as(u16, 0), sliced.glyphs[3].host);
}

test "a host's premultiplied pixels are premultiplied once" {
    const gpa = testing.allocator;
    var images: @import("images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: fallback.Cache = .{};
    defer cache.deinit(gpa);
    const Premultiplied = struct {
        /// Half-covered red, premultiplied as an Android bitmap holds it.
        fn draw(_: ?*anyopaque, _: []const u8, _: f32, _: fallback.Raster, rgba: []u8) bool {
            var i: usize = 0;
            while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &[_]u8{ 128, 0, 0, 128 });
            return true;
        }
    };
    var host: Fake = .{};
    var hooks = host.hooks();
    hooks.draw = Premultiplied.draw;
    hooks.premultiplied = true;
    _ = cache.place(gpa, &images, hooks, "\u{1f600}", 4, 2).?;
    var it = cache.pixels.valueIterator();
    try testing.expectEqualSlices(u8, &.{ 0, 0, 128, 128 }, it.next().?.*.?.bgra[0..4]);
}

test "a host box holds the ink with a pixel to spare" {
    // Ink 5 wide from a pixel right of the pen, 7 above the baseline, 2 below.
    const r = fallback.around(1, -7, 6, 2).?;
    try testing.expectEqual(@as(u32, 7), r.width);
    try testing.expectEqual(@as(u32, 11), r.height);
    try testing.expectEqual(@as(f32, 8), r.ascent);
    try testing.expectEqual(@as(f32, 0), r.left);
    // Ink left of the pen moves the pen right.
    try testing.expectEqual(@as(f32, 4), fallback.around(-3, -1, 2, 0).?.left);
    try testing.expect(fallback.around(0, 0, 0, 0) == null);
    try testing.expect(fallback.around(4, -2, 1, 3) == null);
}

test "a pictograph the host drew in white alone is tinted like text" {
    const gpa = testing.allocator;
    var images: @import("images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: fallback.Cache = .{};
    defer cache.deinit(gpa);
    const White = struct {
        fn straight(_: ?*anyopaque, _: []const u8, _: f32, _: fallback.Raster, rgba: []u8) bool {
            return fill(rgba, .{ 255, 255, 255, 128 });
        }
        fn premultiplied(_: ?*anyopaque, _: []const u8, _: f32, _: fallback.Raster, rgba: []u8) bool {
            return fill(rgba, .{ 128, 128, 128, 128 });
        }
        /// The first pixel stays clear, as around any glyph.
        fn fill(rgba: []u8, pixel: [4]u8) bool {
            var i: usize = 4;
            while (i < rgba.len) : (i += 4) @memcpy(rgba[i..][0..4], &pixel);
            return true;
        }
    };
    var host: Fake = .{};
    var hooks = host.hooks();
    // A telephone with the text selector: a pictograph, but not an emoji.
    const phone = "\u{260e}\u{fe0e}";
    hooks.draw = White.straight;
    try testing.expect(!cache.place(gpa, &images, hooks, phone, 4, 2).?.color);
    hooks.draw = White.premultiplied;
    hooks.premultiplied = true;
    try testing.expect(!cache.place(gpa, &images, hooks, phone, 5, 2).?.color);
    // Drawn in color all the same (no font has it as text), it keeps it.
    try testing.expect(cache.place(gpa, &images, host.hooks(), phone, 6, 2).?.color);
}

test "a system's color font is left to the host only where the host draws it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const star = 0x2b50;
    const text = try testfont.build(gpa, .{ .family = "Inter" });
    defer gpa.free(text);
    const emoji = try testfont.build(gpa, .{ .family = "Test Emoji", .ranges = &.{.{ star, star }}, .colr = true });
    defer gpa.free(emoji);
    try tmp.dir.writeFile(io, .{ .sub_path = "emoji.ttf", .data = emoji });

    for ([_]bool{ false, true }) |system_draws| {
        var ts = tt.TextSystem.init(gpa, .truetype);
        defer ts.deinit();
        try testing.expectEqual(@import("builtin").abi.isAndroid(), ts.backend.truetype.db.system_draws_color);
        ts.backend.truetype.db.system_draws_color = system_draws;
        ts.backend.truetype.db.scanned = true;
        ts.backend.truetype.db.bundled = @import("font_registry.zig").registered().len;
        ts.backend.truetype.db.addMemory(text);
        ts.backend.truetype.db.scanDir(root);
        try testing.expectEqual(@as(usize, 2), ts.backend.truetype.db.faces.items.len);
        var host: Fake = .{};
        ts.fallback_glyphs = host.hooks();
        const lay = ts.layout("a\u{2b50}", .{ .size = 20 });
        try testing.expectEqual(@as(usize, 2), lay.glyphs.len);
        // The font's own outline, or the host's three bytes.
        try testing.expectEqual(@as(u16, if (system_draws) 3 else 0), lay.glyphs[1].host);
        try testing.expectEqual(!system_draws, lay.glyphs[1].glyph != 0);
    }

    // One the app brought is drawn from its outlines everywhere.
    var ts = tt.TextSystem.init(gpa, .truetype);
    defer ts.deinit();
    ts.backend.truetype.db.system_draws_color = true;
    ts.backend.truetype.db.scanned = true;
    ts.backend.truetype.db.bundled = @import("font_registry.zig").registered().len;
    ts.backend.truetype.db.addMemory(text);
    ts.backend.truetype.db.addMemory(emoji);
    try testing.expectEqual(@as(?u32, 1), ts.backend.truetype.db.fallback(star, 400));
}
