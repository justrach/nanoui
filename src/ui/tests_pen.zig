//! A pen's samples reach the view once and only once (a frame built again
//! sees none), and a box that takes
//! the pen says so where a host's touch code looks (`ui.penDraws`: the hot
//! node's `pen_input`, as iOS reads it to keep a Pencil from scrolling).
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const pen_samples = @import("pen_samples.zig");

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

test "a pen lands on a canvas with the pointer there, and moves no pointer elsewhere" {
    var s: Pad = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Pad.view), .{ .width = 200, .height = 300 });
    defer t.deinit();
    t.moveTo(20, 230);
    const c = &t.ctx;
    const below = c.hot;
    try testing.expect(!pen_samples.lands(c, .{ .x = 50, .y = 280 }));
    try testing.expectEqual(ui.Point{ .x = 20, .y = 230 }, c.input.mouse);
    try testing.expectEqual(below, c.hot);
    try testing.expect(pen_samples.lands(c, .{ .x = 50, .y = 50 }));
    try testing.expectEqual(ui.Point{ .x = 50, .y = 50 }, c.input.mouse);
    try testing.expect(c.hot != below and pen_samples.overCanvas(c));
}

/// A page that scrolls, and what its view saw of the pen.
const Page = struct {
    samples: usize = 0,
    revised: usize = 0,
    gestures: usize = 0,

    fn view(s: *Page, c: *ui.Context) void {
        s.samples += c.input.pen_samples.items().len;
        s.revised += c.input.pen_revised.items().len;
        if (c.input.pen_gesture != null) s.gestures += 1;
        ui.scroll(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        for (0..100) |i| {
            ui.keyInt(c, i);
            ui.textf(c, .{}, "Line {d}", .{i});
        }
    }
};

test "a scroll the last scene can shift is built for what the pen said, once" {
    var s: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Page.view), .{ .width = 200, .height = 160 });
    defer t.deinit();
    const in = &t.ctx.input;
    const point: ui.PenSample = .{ .at = .{ .x = 50, .y = 50 }, .pen = .{ .contact = true } };
    t.scroll(50, 80, -10);
    try testing.expect(t.ctx.stats.retained);

    in.pen_samples.push(point);
    t.scroll(50, 80, -10);
    try testing.expectEqual(@as(usize, 1), s.samples);
    in.pen_revised.push(point);
    t.scroll(50, 80, -10);
    try testing.expectEqual(@as(usize, 1), s.revised);
    in.pen_gesture = .{ .kind = .tap, .preferred = .switch_eraser };
    t.scroll(50, 80, -10);
    try testing.expectEqual(@as(usize, 1), s.gestures);
    try testing.expect(!in.pendingPen());

    // A pen that scrolls draws nothing: its path is dropped, the scene shifts.
    in.pen_samples.push(point);
    in.pen_predicted.push(point);
    in.dropPenPath();
    t.scroll(50, 80, -10);
    try testing.expect(t.ctx.stats.retained);
    try testing.expectEqual(@as(usize, 1), s.samples);
    try testing.expectEqual(@as(usize, 0), in.pen_predicted.items().len);
}
