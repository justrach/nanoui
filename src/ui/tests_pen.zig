//! A pen's samples reach the view once and only once (a frame built again
//! sees none), and a box that takes
//! the pen says so where a host's touch code looks (`ui.penDraws`: the hot
//! node's `pen_input`, as iOS reads it to keep a Pencil from scrolling).
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");

const Pad = struct {
    seen: usize = 0,
    pressed: bool = false,

    pub fn view(s: *Pad, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        const pad = ui.div(c).wFull().h(200);
        const it = pad.interaction();
        ui.penDraws(c, pad.index);
        s.pressed = it.pressed;
        s.seen += c.input.pen_samples.items().len;
        pad.end();
        const below = ui.div(c).wFull().h(100);
        _ = below.interaction();
        below.end();
    }
};

test "a pen canvas is the hot node's, and its samples are spent by a frame" {
    const gpa = testing.allocator;
    var s: Pad = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Pad.view), .{ .width = 200, .height = 300 });
    defer t.deinit();
    t.moveTo(50, 50);
    const c = &t.ctx;
    try testing.expect(c.hot != 0 and c.nodes.items[c.hot_index].pen_input);
    t.moveTo(50, 250);
    try testing.expect(c.hot != 0 and !c.nodes.items[c.hot_index].pen_input);

    s.seen = 0;
    c.input.pen = .{ .pressure = 0.5, .contact = true };
    for (0..3) |i| c.input.pen_samples.push(.{ .at = .{ .x = 50, .y = 40 + @as(f32, @floatFromInt(i)) }, .pen = c.input.pen.? });
    t.down(50, 50);
    try testing.expect(s.pressed);
    try testing.expectEqual(@as(usize, 3), s.seen);
    try testing.expectEqual(@as(usize, 0), c.input.pen_samples.items().len);
    // A frame built again for the press spent them: none came twice.
    s.seen = 0;
    t.move(60, 60);
    try testing.expectEqual(@as(usize, 0), s.seen);
    t.up();
}
