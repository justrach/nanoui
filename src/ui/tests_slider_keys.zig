//! Sliders take keyboard focus: Tab reaches them, the arrow keys step them
//! a tenth of their range (as VoiceOver's swipes do), Home and End move
//! them to their ends, and visible focus shows the focus ring.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;
const Key = @import("input.zig").Key;

const Mixer = struct {
    volume: f32 = 0.6,
    speed: f32 = 3,
    changes: [2]u32 = .{ 0, 0 },
    /// The key the view saw after the sliders.
    after: ?Key = null,

    fn view(m: *Mixer, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20), .gap = 12 });
        defer ui.end(c);
        if (ui.slider(c, &m.volume, .{ .label = "Volume" })) m.changes[0] += 1;
        if (ui.slider(c, &m.speed, .{ .min = 1, .max = 10, .label = "Speed" })) m.changes[1] += 1;
        m.after = c.input.key;
    }
};

fn start(t: *ui.Tester, m: *Mixer) !void {
    try t.init(testing.allocator, .init(m, Mixer.view), .{ .width = 260, .height = 120, .scale = 1 });
    t.ctx.focus_ring = .{ .color = .hex(0xff0000), .width = 2 };
    t.frame();
}

fn ids(t: *ui.Tester) ![2]u64 {
    try testing.expectEqual(@as(usize, 2), t.ctx.last_focusable_ids.items.len);
    return t.ctx.last_focusable_ids.items[0..2].*;
}

test "tab reaches each slider and shows the ring" {
    var m: Mixer = .{};
    var t: ui.Tester = undefined;
    try start(&t, &m);
    defer t.deinit();
    const slider = try ids(&t);
    t.key(.tab);
    try testing.expectEqual(slider[0], t.ctx.focus);
    try testing.expect(try ringShown(&t));
    t.key(.tab);
    try testing.expectEqual(slider[1], t.ctx.focus);
    try testing.expect(try ringShown(&t));
    try testing.expectEqual([2]u32{ 0, 0 }, m.changes);
}

test "the arrow keys step a focused slider a tenth of its range and take the key" {
    var m: Mixer = .{};
    var t: ui.Tester = undefined;
    try start(&t, &m);
    defer t.deinit();
    t.key(.tab);
    t.key(.right);
    try testing.expectApproxEqAbs(@as(f32, 0.7), m.volume, 1e-5);
    try testing.expectEqual(@as(?Key, null), m.after);
    t.key(.up);
    try testing.expectApproxEqAbs(@as(f32, 0.8), m.volume, 1e-5);
    t.key(.left);
    t.key(.down);
    t.key(.down);
    try testing.expectApproxEqAbs(@as(f32, 0.5), m.volume, 1e-5);
    try testing.expectEqual([2]u32{ 5, 0 }, m.changes);
    t.key(.tab);
    t.key(.right);
    try testing.expectApproxEqAbs(@as(f32, 3.9), m.speed, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), m.volume, 1e-5);
}

test "home and end move a focused slider to its ends, where it keeps the arrows" {
    var m: Mixer = .{};
    var t: ui.Tester = undefined;
    try start(&t, &m);
    defer t.deinit();
    t.key(.tab);
    t.key(.tab);
    t.key(.end);
    try testing.expectEqual(@as(f32, 10), m.speed);
    t.key(.right);
    try testing.expectEqual(@as(f32, 10), m.speed);
    try testing.expectEqual(@as(?Key, null), m.after);
    t.key(.home);
    try testing.expectEqual(@as(f32, 1), m.speed);
    t.key(.left);
    try testing.expectEqual(@as(f32, 1), m.speed);
    try testing.expectEqual([2]u32{ 0, 2 }, m.changes);
}

test "an unfocused slider and a modified arrow leave the key alone" {
    var m: Mixer = .{};
    var t: ui.Tester = undefined;
    try start(&t, &m);
    defer t.deinit();
    t.key(.right);
    try testing.expectEqual(@as(f32, 0.6), m.volume);
    try testing.expectEqual(@as(?Key, .right), m.after);
    t.key(.tab);
    t.ctx.input.alt = true;
    t.key(.right);
    t.ctx.input.alt = false;
    try testing.expectEqual(@as(f32, 0.6), m.volume);
    try testing.expectEqual(@as(?Key, .right), m.after);
    try testing.expectEqual([2]u32{ 0, 0 }, m.changes);
}

test "a click focuses a slider without the ring, and the arrows then step it" {
    var m: Mixer = .{};
    var t: ui.Tester = undefined;
    try start(&t, &m);
    defer t.deinit();
    const slider = try ids(&t);
    const r = t.ctx.rects.get(slider[1]).?;
    t.click(r.x + r.w / 2, r.y + r.h / 2);
    try testing.expectEqual(slider[1], t.ctx.focus);
    try testing.expect(!try ringShown(&t));
    const clicked = m.speed;
    t.key(.left);
    try testing.expectApproxEqAbs(clicked - 0.9, m.speed, 1e-5);
}

/// The ring's red, left of the sliders (which start at x 20): outside them.
fn ringShown(t: *ui.Tester) !bool {
    const pixels = try t.render(testing.allocator);
    defer pixels.deinit(testing.allocator);
    var red: usize = 0;
    for (0..pixels.height) |y| for (0..20) |x| {
        const color = pixels.bytes[(y * pixels.width + x) * 4 ..][0..4];
        if (color[2] > 220 and color[1] < 30 and color[0] < 30) red += 1;
    };
    return red > 10;
}
