//! Emoji through Pango (`linux/glyphs.zig`). Skipped where the system has
//! no Pango or no emoji font.
const std = @import("std");
const testing = std.testing;
const glyphs = @import("glyphs.zig");
const tt = @import("../ui/text_tt.zig");
const glyph_fallback = @import("../ui/glyph_fallback.zig");

fn hooksWithEmoji() !glyph_fallback.Hooks {
    const h = glyphs.hooks() orelse return error.SkipZigTest;
    if (h.measure(h.ctx, "\u{1f44d}", 20) == 0) return error.SkipZigTest;
    return h;
}

test "linux glyphs: emoji are drawn in color, other text as its coverage" {
    const gpa = testing.allocator;
    const h = try hooksWithEmoji();
    var images: @import("../ui/images.zig").Images = .{ .gpa = gpa };
    defer images.deinit();
    var cache: glyph_fallback.Cache = .{};
    defer cache.deinit(gpa);
    // A thumbs up, one with a skin tone, a flag, a heart told to be an emoji.
    for ([_][]const u8{ "\u{1f44d}", "\u{1f44d}\u{1f3fd}", "\u{1f1ee}\u{1f1f9}", "\u{2764}\u{fe0f}" }) |s| {
        const p = cache.place(gpa, &images, h, s, 20, 2) orelse return error.NotDrawn;
        try testing.expect(p.color);
        try testing.expect(p.w > 10 and p.w < 40 and p.h > 10 and p.h < 40);
        try testing.expect(p.ascent > 0 and p.ascent <= p.h);
    }
    const letter = cache.place(gpa, &images, h, "a", 20, 2) orelse return error.NotDrawn;
    try testing.expect(!letter.color);
}

test "linux glyphs: the thumb is yellow, not blue" {
    const h = try hooksWithEmoji();
    const r = h.box(h.ctx, "\u{1f44d}", 40).?;
    const rgba = try testing.allocator.alloc(u8, @as(usize, r.width) * r.height * 4);
    defer testing.allocator.free(rgba);
    try testing.expect(h.draw(h.ctx, "\u{1f44d}", 40, r, rgba));
    var sum: [4]u64 = @splat(0);
    for (rgba, 0..) |v, i| sum[i % 4] += v;
    try testing.expect(sum[3] > 0);
    try testing.expect(sum[0] > sum[2]);
    // The pixel of room `around` leaves is enough: no ink is cut off.
    for (0..r.width) |x| {
        try testing.expectEqual(0, rgba[x * 4 + 3]);
        try testing.expectEqual(0, rgba[((r.height - 1) * r.width + x) * 4 + 3]);
    }
}

test "linux glyphs: a character no font has is not drawn as a box" {
    const h = glyphs.hooks() orelse return error.SkipZigTest;
    // A noncharacter.
    try testing.expectEqual(0, h.measure(h.ctx, "\u{10ffff}", 20));
    try testing.expectEqual(null, h.box(h.ctx, "\u{10ffff}", 20));
}

test "linux glyphs: with the installed fonts, each emoji is one glyph of the system's" {
    var ts = tt.TextSystem.init(testing.allocator);
    defer ts.deinit();
    _ = try hooksWithEmoji();
    glyphs.install(&ts);
    // Text fonts have the smile, the heart and the bolt in outline.
    for ([_][]const u8{ "\u{1f604}", "\u{2764}\u{fe0f}", "\u{26a1}", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", "1\u{fe0f}\u{20e3}" }) |s| {
        const lay = ts.layout(s, .{ .size = 16 });
        try testing.expectEqual(1, lay.glyphs.len);
        try testing.expectEqual(s.len, lay.glyphs[0].host);
        try testing.expect(lay.width > 8 and lay.width < 32);
    }
    for (ts.layout("plain", .{ .size = 16 }).glyphs) |g| try testing.expectEqual(0, g.host);
}
