//! Toggles and checkboxes take keyboard focus: Tab reaches them, Space or
//! Return flips them, and visible focus shows the focus ring.
const std = @import("std");
const ui = @import("ui.zig");
const testing = std.testing;

const Settings = struct {
    wifi: bool = false,
    agree: bool = false,
    flips: [2]u32 = .{ 0, 0 },

    fn view(s: *Settings, c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(20), .gap = 12 });
        defer ui.end(c);
        if (ui.toggle(c, "Wi-Fi", &s.wifi)) s.flips[0] += 1;
        if (ui.checkbox(c, "Agree", &s.agree)) s.flips[1] += 1;
    }
};

fn start(t: *ui.Tester, s: *Settings) !void {
    try t.init(testing.allocator, .init(s, Settings.view), .{ .width = 240, .height = 140, .scale = 1 });
    t.ctx.focus_ring = .{ .color = .hex(0xff0000), .width = 2 };
    t.frame();
}

test "tab reaches the toggle, then the checkbox" {
    var s: Settings = .{};
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 2), t.ctx.last_focusable_ids.items.len);
    const ids: [2]u64 = t.ctx.last_focusable_ids.items[0..2].*;
    const label = t.findText("Agree").?;
    t.key(.tab);
    try testing.expectEqual(ids[0], t.ctx.focus);
    try testing.expect(try ringShown(&t));
    t.key(.tab);
    try testing.expectEqual(ids[1], t.ctx.focus);
    try testing.expect(try ringShown(&t));
    try testing.expectEqual([2]u32{ 0, 0 }, s.flips);
    // The ring is drawn around the control, not in its place.
    try testing.expectEqual(label, t.findText("Agree").?);
}

test "space flips a focused toggle and checkbox once" {
    var s: Settings = .{};
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.key(.tab);
    t.typeText(" ");
    try testing.expect(s.wifi);
    t.key(.tab);
    try testing.expect(t.shortcut(.{ .key = ' ' }));
    try testing.expect(s.agree);
    try testing.expectEqual([2]u32{ 1, 1 }, s.flips);
}

test "return flips a focused toggle and checkbox once" {
    var s: Settings = .{};
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    t.key(.tab);
    t.key(.enter);
    try testing.expect(s.wifi);
    t.key(.tab);
    t.key(.enter);
    try testing.expect(s.agree);
    try testing.expectEqual([2]u32{ 1, 1 }, s.flips);
}

test "a click flips a toggle and checkbox and focuses them without a ring" {
    var s: Settings = .{};
    var t: ui.Tester = undefined;
    try start(&t, &s);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 2), t.ctx.last_focusable_ids.items.len);
    const ids: [2]u64 = t.ctx.last_focusable_ids.items[0..2].*;
    try t.clickText("Wi-Fi");
    try testing.expect(s.wifi);
    try testing.expectEqual(ids[0], t.ctx.focus);
    try t.clickText("Agree");
    try testing.expect(s.agree);
    try testing.expectEqual(ids[1], t.ctx.focus);
    try testing.expect(!try ringShown(&t));
    try testing.expectEqual([2]u32{ 1, 1 }, s.flips);
}

/// The ring's red, left of the controls (which start at x 20): outside
/// them, where their own boxes would cover a border.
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
