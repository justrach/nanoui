//! Sliders take keyboard focus: Tab reaches them, the arrow keys step them
//! (a tenth of their range unless `steps` says otherwise, as VoiceOver's
//! swipes do), Home and End move them to their ends, and visible focus
//! shows the focus ring. Shift with an arrow, Page Up and Page Down take
//! `coarse_steps`. A snapped slider keeps its value on its steps, and
//! `value_text` is the value assistive technology reads.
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

/// A volume in fives, a size picked from a list of five, and an odd
/// number from 1 to 7.
const Steps = struct {
    volume: f32 = 50,
    size: f32 = 1,
    odd: f32 = 1,

    fn view(m: *Steps, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20), .gap = 12 });
        defer ui.end(c);
        _ = ui.slider(c, &m.volume, .{ .max = 100, .steps = 20, .label = "Volume" });
        _ = ui.slider(c, &m.size, .{ .max = 4, .steps = 4, .snap = true, .label = "Size" });
        _ = ui.slider(c, &m.odd, .{ .min = 1, .max = 7, .steps = 3, .snap = true, .label = "Odd" });
    }
};

test "steps sets how far the arrows and VoiceOver move a slider" {
    var m: Steps = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&m, Steps.view), .{ .width = 260, .height = 160, .scale = 1 });
    defer t.deinit();
    t.frame();
    const slider: [2]u64 = t.ctx.last_focusable_ids.items[0..2].*;
    t.key(.tab);
    t.key(.right);
    try testing.expectApproxEqAbs(@as(f32, 55), m.volume, 1e-4);
    t.ctx.a11yStep(slider[0], -1);
    t.frame();
    t.ctx.a11yStep(slider[0], -1);
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 45), m.volume, 1e-4);
}

test "a snapped slider lands on its steps when dragged, stepped or ended" {
    var m: Steps = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&m, Steps.view), .{ .width = 260, .height = 160, .scale = 1 });
    defer t.deinit();
    t.frame();
    const slider: [2]u64 = t.ctx.last_focusable_ids.items[0..2].*;
    const r = t.ctx.rects.get(slider[1]).?;
    // 67.5% of the way along the track (inside the knob's half-widths):
    // 2.7, the nearest item 3.
    t.click(r.x + 9 + (r.w - 18) * 0.675, r.y + r.h / 2);
    try testing.expectEqual(@as(f32, 3), m.size);
    t.ctx.a11yStep(slider[1], -1);
    t.frame();
    try testing.expectEqual(@as(f32, 2), m.size);
    t.key(.right);
    try testing.expectEqual(@as(f32, 3), m.size);
    t.key(.end);
    try testing.expectEqual(@as(f32, 4), m.size);
    // Off its steps (set by the app), a step lands on the nearest one.
    m.size = 1.4;
    t.key(.right);
    try testing.expectEqual(@as(f32, 2), m.size);
    m.size = 1.6;
    t.key(.left);
    try testing.expectEqual(@as(f32, 1), m.size);
    // Steps count from `min`: 1, 3, 5 and 7. 40% along is 3.4, so 3, not 4.
    const o = t.ctx.rects.get(t.ctx.last_focusable_ids.items[2]).?;
    t.click(o.x + 9 + (o.w - 18) * 0.4, o.y + o.h / 2);
    try testing.expectEqual(@as(f32, 3), m.odd);
    // The unsnapped volume keeps the drag's exact spot.
    const v = t.ctx.rects.get(slider[0]).?;
    t.click(v.x + 9 + (v.w - 18) * 0.33, v.y + v.h / 2);
    try testing.expectApproxEqAbs(@as(f32, 33), m.volume, 0.5);
    try testing.expect(m.volume != 35 and m.volume != 30);
}

/// A fine volume with a coarse Shift step, and a size read by its name.
const Coarse = struct {
    volume: f32 = 50,
    size: f32 = 1,
    const sizes = [_][]const u8{ "Small", "Medium", "Large" };

    fn view(m: *Coarse, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20), .gap = 12 });
        defer ui.end(c);
        _ = ui.slider(c, &m.volume, .{ .max = 100, .steps = 20, .coarse_steps = 5, .label = "Volume" });
        const name = sizes[@intFromFloat(m.size)];
        _ = ui.slider(c, &m.size, .{ .max = 2, .steps = 2, .snap = true, .label = "Size", .value_text = name });
    }
};

fn startCoarse(t: *ui.Tester, m: *Coarse) !void {
    try t.init(testing.allocator, .init(m, Coarse.view), .{ .width = 260, .height = 120, .scale = 1 });
    t.frame();
}

test "shift with an arrow and page up or down take a coarse step" {
    var m: Coarse = .{};
    var t: ui.Tester = undefined;
    try startCoarse(&t, &m);
    defer t.deinit();
    t.key(.tab);
    t.setMods(.{ .shift = true });
    t.key(.right);
    try testing.expectApproxEqAbs(@as(f32, 70), m.volume, 1e-4);
    t.key(.down);
    try testing.expectApproxEqAbs(@as(f32, 50), m.volume, 1e-4);
    t.setMods(.{});
    t.key(.page_up);
    try testing.expectApproxEqAbs(@as(f32, 70), m.volume, 1e-4);
    t.key(.page_down);
    t.key(.left);
    try testing.expectApproxEqAbs(@as(f32, 45), m.volume, 1e-4);
    // Without coarse steps, the coarse keys take one step.
    t.key(.tab);
    t.setMods(.{ .shift = true });
    t.key(.right);
    t.setMods(.{});
    try testing.expectEqual(@as(f32, 2), m.size);
    t.key(.page_down);
    try testing.expectEqual(@as(f32, 1), m.size);
}

test "value text is what assistive technology reads as a slider's value" {
    var m: Coarse = .{};
    var t: ui.Tester = undefined;
    try startCoarse(&t, &m);
    defer t.deinit();
    try testing.expectEqualStrings("Medium", spoken(&t, "Size").?);
    try testing.expectEqualStrings("50.0", spoken(&t, "Volume").?);
    t.key(.tab);
    t.key(.tab);
    t.key(.end);
    try testing.expectEqualStrings("Large", spoken(&t, "Size").?);
}

fn spoken(t: *ui.Tester, label: []const u8) ?[]const u8 {
    for (t.ctx.a11y_items.items) |item| if (std.mem.eql(u8, item.label, label)) return item.value;
    return null;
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
