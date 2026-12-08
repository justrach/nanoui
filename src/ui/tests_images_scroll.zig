//! Pictures scrolled past: the atlas packs each as it comes into view, not
//! every frame, and what is drawn is still the right picture.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const images = @import("images.zig");

/// Eight different pictures, each 1200×750, under paragraphs. Shown 560
/// points wide at scale 2, each is kept 1024 pixels wide and takes a shelf of
/// the 2048-pixel atlas to itself: three fit, fewer than what is in view and
/// in the retained-scroll skirt together.
const Shots = struct {
    px: [8][]u8,

    fn view(s: *Shots, c: *ui.Context) void {
        _ = c.open(.{ .direction = .column, .width = .fill, .height = .fill, .scroll = true, .padding = .all(20), .gap = 12 }, null);
        defer c.end();
        for (s.px, 0..) |px, k| {
            ui.text(c, c.print("Paragraph {d} of the answer, with some words to wrap.", .{k}), .{});
            _ = ui.image(c, .{ .key = c.print("shot{d}", .{k}), .source = .{ .pixels = .{ .bgra = px, .width = 1200, .height = 750 } }, .max_width = 560, .max_height = 420, .radius = 0 });
        }
    }

    fn init(gpa: std.mem.Allocator) !Shots {
        var s: Shots = undefined;
        for (&s.px, 0..) |*px, k| {
            px.* = gpa.alloc(u8, 1200 * 750 * 4) catch |e| {
                for (s.px[0..k]) |done| gpa.free(done);
                return e;
            };
            for (0..1200 * 750) |i| px.*[i * 4 ..][0..4].* = color(k);
        }
        return s;
    }

    fn deinit(s: *Shots, gpa: std.mem.Allocator) void {
        for (s.px) |px| gpa.free(px);
    }
};

/// Picture `k`'s color, BGRA, opaque.
fn color(k: usize) [4]u8 {
    return .{ @intCast(20 + k * 30), @intCast(230 - k * 25), @intCast((k * 97) % 256), 255 };
}

/// Forty steps down, forty back up.
fn step(t: *ui.Tester, i: usize) void {
    t.scroll(300, 300, if (i < 40) -60 else 60);
}

test "scrolling past many large pictures packs each as it comes, not every frame" {
    const gpa = testing.allocator;
    var s = try Shots.init(gpa);
    defer s.deinit(gpa);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Shots.view), .{ .width = 760, .height = 700 });
    defer t.deinit();
    t.settle(1);
    const im = &t.text.images;
    try testing.expectEqual(images.size, im.side);
    const before = im.generation;
    for (0..80) |i| {
        const packs = im.generation;
        step(&t, i);
        // At most one picture comes into view a step: the others stay put.
        try testing.expect(im.generation - packs <= 1);
    }
    // Each picture packed once on the way down and once on the way back.
    try testing.expect(im.generation - before <= 16);
    // The atlas kept to its limit.
    try testing.expectEqual(images.size, im.side);
}

test "pictures scrolled past and back are still the right ones" {
    const gpa = testing.allocator;
    var s = try Shots.init(gpa);
    defer s.deinit(gpa);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Shots.view), .{ .width = 760, .height = 700 });
    defer t.deinit();
    t.settle(1);
    var checked: usize = 0;
    for (0..81) |i| {
        if (i > 0) step(&t, i - 1);
        if (i % 4 != 0) continue;
        const px = try t.render(gpa);
        defer px.deinit(gpa);
        for (t.ctx.nodes.items) |n| switch (n.content) {
            .image => |im| {
                const k = for (0..8) |k| {
                    var name: [8]u8 = undefined;
                    if (im.key == images.Images.key(std.fmt.bufPrint(&name, "shot{d}", .{k}) catch unreachable)) break k;
                } else unreachable;
                const cx = n.rect.x + n.rect.w / 2;
                const cy = n.rect.y + n.rect.h / 2;
                if (cy < 10 or cy > 690) continue;
                const p = px.bytes[(@as(usize, @intFromFloat(cy * 2)) * px.width + @as(usize, @intFromFloat(cx * 2))) * 4 ..][0..4];
                const want = color(k);
                for (0..4) |ch| try testing.expect(@abs(@as(i16, p[ch]) - want[ch]) <= 2);
                checked += 1;
            },
            else => {},
        };
    }
    try testing.expect(checked > 20);
}
