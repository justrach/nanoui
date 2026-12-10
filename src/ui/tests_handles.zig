//! A selection's handles (`handles.zig`), and how text selects under a finger:
//! a press doesn't select, since it may be a scroll; two taps do.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const handles = @import("handles.zig");
const gpu = @import("gpu.zig");

const Field = struct {
    buf: ui.TextBuffer = .{},
    multiline: bool = false,
    fn view(k: *@This(), c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(10) });
        defer ui.end(c);
        c.focus = c.peekId(null);
        _ = ui.textField(c, &k.buf, .{ .width = .{ .px = 220 }, .multiline = k.multiline });
    }
};

const Page = struct {
    fn view(_: *@This(), c: *ui.Context) void {
        ui.column(c, .{ .padding = .all(10), .selectable = true, .width = .fill });
        defer ui.end(c);
        ui.text(c, "first words here", .{});
        ui.text(c, "second words there", .{});
    }
};

fn fieldWith(t: *ui.Tester, f: *Field, text: []const u8, anchor: usize, caret: usize) !void {
    try t.init(testing.allocator, .init(f, Field.view), .{ .width = 300, .height = 200 });
    _ = f.buf.replace(0, 0, text);
    f.buf.want_selection = .{ anchor, caret };
    t.frame();
    t.frame();
}

test "a field's selection has both ends, in order, wherever its caret is" {
    var f: Field = .{};
    defer f.buf.deinit();
    var t: ui.Tester = undefined;
    try fieldWith(&t, &f, "hello world", 11, 6);
    defer t.deinit();
    const e = handles.ends(&t.ctx).?;
    try testing.expect(e.start.?.x < e.end.?.x);
    try testing.expectEqual(e.start.?.y, e.end.?.y);
    try testing.expect(e.start.?.h > 0);
    // No selection, no handles.
    f.buf.want_selection = .{ 3, 3 };
    t.frame();
    t.frame();
    try testing.expect(handles.ends(&t.ctx) == null);
}

test "a multiline field's ends are on their own lines" {
    var f: Field = .{ .multiline = true };
    defer f.buf.deinit();
    var t: ui.Tester = undefined;
    try fieldWith(&t, &f, "one\ntwo\nthree", 1, 10);
    defer t.deinit();
    const e = handles.ends(&t.ctx).?;
    try testing.expect(e.end.?.y > e.start.?.y);
    try testing.expectEqual(@as(f32, 2) * e.start.?.h, e.end.?.y - e.start.?.y);
}

test "a finger takes a handle it's nearest, within Apple's target" {
    const e: handles.Ends = .{ .start = .{ .x = 100, .y = 50, .w = 0, .h = 20 }, .end = .{ .x = 130, .y = 50, .w = 0, .h = 20 } };
    try testing.expectEqual(handles.Which.start, handles.at(e, .{ .x = 106, .y = 60 }).?);
    try testing.expectEqual(handles.Which.end, handles.at(e, .{ .x = 124, .y = 60 }).?);
    try testing.expectEqual(handles.Which.start, handles.at(e, .{ .x = 80, .y = 40 }).?);
    try testing.expectEqual(handles.Which.end, handles.at(e, .{ .x = 150, .y = 60 }).?);
    // Inside the selection, past a handle's own reach, a finger is on the
    // words: holding there picks them up to move them.
    try testing.expect(handles.at(e, .{ .x = 112, .y = 60 }) == null);
    try testing.expect(handles.at(e, .{ .x = 170, .y = 60 }) == null);
    try testing.expect(handles.at(e, .{ .x = 100, .y = 100 }) == null);
    // The grip is the line's middle, wherever the finger landed on it.
    try testing.expectEqual(types_y(handles.grip(e, .end).?), 60);
    // An end scrolled out of view can't be taken.
    try testing.expect(handles.at(.{ .end = e.end }, .{ .x = 100, .y = 60 }) == null);
}

fn types_y(p: anytype) f32 {
    return p.y;
}

test "a custom editor can receive holds on a distinct selection hit target" {
    const Context = ui.Context;
    var text: @import("text.zig").TextSystem = undefined;
    var c: Context = .init(testing.allocator, &text);
    defer c.deinit();
    c.focused_text = .{ .id = 4, .text = "a word", .caret = 0, .anchor = 0, .marked = null, .caret_rect = .{}, .selection_hit = 8 };
    c.hot = 8;
    try testing.expect(handles.overText(&c));
    c.hot = 4;
    try testing.expect(handles.overText(&c));
    c.hot = 9;
    try testing.expect(!handles.overText(&c));
}

test "dragging the start handle holds the far endpoint in either selection direction" {
    const e: handles.Ends = .{ .start = .{ .x = 30, .y = 30, .w = 0, .h = 20 }, .end = .{ .x = 70, .y = 30, .w = 0, .h = 20 } };
    const drag = handles.Drag.begin(e, .{ .x = 28, .y = 45 }).?;
    try testing.expectEqual(handles.Which.start, drag.which);
    try testing.expectEqual(@as(f32, 40), drag.position(.{ .x = 38, .y = 45 }).x);
    const f: @import("input.zig").FocusedText = .{ .id = 1, .text = "hello world", .caret = 8, .anchor = 2, .marked = null, .caret_rect = .{} };
    const range = drag.range(f).select;
    try testing.expectEqual(@as(usize, 8), range.anchor);
    try testing.expectEqual(@as(usize, 2), range.caret);
}

test "the handles are painted: a bar and a knob at each end" {
    var f: Field = .{};
    defer f.buf.deinit();
    var t: ui.Tester = undefined;
    try fieldWith(&t, &f, "hello world", 0, 5);
    defer t.deinit();
    var out: std.ArrayList(gpu.Instance) = .empty;
    defer out.deinit(testing.allocator);
    handles.paint(testing.allocator, &out, &t.ctx);
    try testing.expectEqual(@as(usize, 4), out.items.len);
}

test "under a finger a press doesn't select, and two taps do" {
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 300, .height = 200 });
    defer t.deinit();
    t.ctx.selection.touch = true;
    const at = t.findText("first words here").?;
    t.click(at.x + at.w / 2, at.y + at.h / 2);
    t.frame();
    try testing.expect(handles.ends(&t.ctx) == null);
    t.doubleClick(at.x + at.w / 2, at.y + at.h / 2);
    t.frame();
    const e = handles.ends(&t.ctx).?;
    try testing.expect(e.end.?.x > e.start.?.x);
    try testing.expectEqualStrings("words", t.ctx.selection.text.items);
    // Scrolling and other presses leave it; the platform lets it go on a tap.
    t.click(at.x + at.w / 2, at.y + at.h / 2);
    t.frame();
    try testing.expectEqualStrings("words", t.ctx.selection.text.items);
}

test "a finger still down doesn't pull a word's end back under it" {
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 300, .height = 200 });
    defer t.deinit();
    t.ctx.selection.touch = true;
    const at = t.findText("first words here").?;
    t.moveTo(at.x + at.w / 2, at.y + at.h / 2);
    t.ctx.input.click_count = 2;
    t.ctx.pointerDown();
    t.frame();
    t.frame();
    t.frame();
    try testing.expectEqualStrings("words", t.ctx.selection.text.items);
    t.ctx.pointerUp();
    t.frame();
}

test "with a pointer, a press still starts a selection" {
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 300, .height = 200 });
    defer t.deinit();
    const at = t.findText("first words here").?;
    t.drag(at.x + 1, at.y + at.h / 2, at.x + at.w / 2, at.y + at.h / 2);
    t.frame();
    try testing.expect(t.ctx.selection.text.items.len > 0);
}

test "a selection across texts has its ends in both" {
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 300, .height = 200 });
    defer t.deinit();
    const a = t.findText("first words here").?;
    const b = t.findText("second words there").?;
    t.drag(a.x + a.w / 2, a.y + a.h / 2, b.x + b.w / 2, b.y + b.h / 2);
    t.frame();
    const e = handles.ends(&t.ctx).?;
    try testing.expect(e.end.?.y > e.start.?.y);
}

test "secondary clicks in an area preserve a selected word and select another" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{});
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set("alpha beta gamma");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.settle(0.1);
    const line = t.findText(s.buf.text()).?;
    const style: @import("types.zig").TextStyle = .{ .size = 13 };
    const x = t.text.width("alpha be", style);
    t.secondaryClick(line.x + x, line.y + line.h / 2);
    try testing.expectEqual(s.buf.last_id, t.ctx.focus);
    const beta = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 6), beta.anchor);
    try testing.expectEqual(@as(usize, 10), beta.caret);

    s.buf.want_selection = .{ 10, 0 };
    t.frame();
    t.rightClick(line.x + x, line.y + line.h / 2);
    const same = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 10), same.anchor);
    try testing.expectEqual(@as(usize, 0), same.caret);

    const gamma_x = t.text.width("alpha beta ga", style);
    t.ctx.input.ctrl = true;
    t.click(line.x + gamma_x, line.y + line.h / 2);
    t.ctx.input.ctrl = false;
    const ctrl = t.ctx.focused_text.?;
    if (@import("keys.zig").mac) {
        try testing.expectEqual(@as(usize, 11), ctrl.anchor);
        try testing.expectEqual(@as(usize, 16), ctrl.caret);
    } else {
        try testing.expectEqual(ctrl.anchor, ctrl.caret);
    }
}

test "a hold on a text area's selection selects the word under the finger" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            _ = ui.textArea(c, &s.buf, .{});
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set("alpha beta gamma");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{});
    defer t.deinit();
    t.ctx.selection.touch = true;
    s.buf.focus();
    s.buf.want_selection = .{ 0, 16 };
    t.settle(0.1);
    try testing.expectEqual(s.buf.last_id, t.ctx.focus);
    const line = t.findText(s.buf.text()).?;
    const style: @import("types.zig").TextStyle = .{ .size = 13 };
    const x = line.x + t.text.width("alpha beta ga", style);
    // The finger landed on the selection, so it pressed nothing (iOS keeps
    // the selection); then it held still, and the hold presses twice.
    t.moveTo(x, line.y + line.h / 2);
    try testing.expect(!t.ctx.input.down);
    handles.holdPress(&t.ctx);
    t.frame();
    const word = t.ctx.focused_text.?;
    try testing.expectEqual(@as(usize, 11), word.anchor);
    try testing.expectEqual(@as(usize, 16), word.caret);
    t.ctx.pointerUp();
    t.frame();
}

const tap_menu = @import("tap_menu.zig");

/// A text area with a button beside it, for taps beside its selection.
const AreaBeside = struct {
    buf: ui.TextBuffer = .{},
    button: u64 = 0,
    fn view(s: *@This(), c: *ui.Context) void {
        ui.row(c, .{ .padding = .all(10), .gap = 8 });
        defer ui.end(c);
        _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 160 } });
        s.button = ui.button(c, "Go", .{}).id;
    }
};

fn areaBeside(t: *ui.Tester, s: *AreaBeside) !void {
    s.buf.set("one\ntwo\nthree");
    try t.init(testing.allocator, .init(s, AreaBeside.view), .{ .width = 300, .height = 200 });
    t.ctx.selection.touch = true;
    s.buf.focus();
    // From after "o" on the first line to after "thr" on the last.
    s.buf.want_selection = .{ 1, 11 };
    t.settle(0.1);
}

test "a tap beside a selection over lines presses what is there" {
    var s: AreaBeside = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try areaBeside(&t, &s);
    defer t.deinit();
    const f = t.ctx.focused_text.?;
    const e: handles.Ends = .{ .start = f.ends.?[0], .end = f.ends.?[1] };
    const go = t.findText("Go").?;
    const beside: @import("types.zig").Point = .{ .x = go.x + go.w / 2, .y = e.start.?.y + e.start.?.h * 1.5 };
    // Between the selection's first and last lines, any x is on it.
    try testing.expect(tap_menu.inside(e, beside));
    var tap: tap_menu.Tap = .{};
    try testing.expect(!tap_menu.landedOn(&tap, &t.ctx, beside, false));
    try testing.expectEqual(s.button, t.ctx.hot);
    try testing.expect(!tap.on_selection);
    // On the field's middle line, the tap is the selection's.
    const middle: @import("types.zig").Point = .{ .x = e.start.?.x, .y = beside.y };
    try testing.expect(tap_menu.landedOn(&tap, &t.ctx, middle, false));
    try testing.expect(tap.on_selection);
}

test "a tap and hold recognize a composing editor's separate hit target" {
    var s: AreaBeside = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try areaBeside(&t, &s);
    defer t.deinit();
    const f = &t.ctx.focused_text.?;
    f.selection_hit = s.button;
    f.marked = .{ 0, 3 };
    const go = t.findText("Go").?;
    const p: @import("types.zig").Point = .{ .x = go.x + go.w / 2, .y = f.ends.?[0].y + f.ends.?[0].h * 1.5 };
    var tap: tap_menu.Tap = .{};
    try testing.expect(tap_menu.landedOn(&tap, &t.ctx, p, false));
    try testing.expect(handles.overText(&t.ctx));
    try testing.expect(handles.takeable(&t.ctx));
    try testing.expect(!t.ctx.input.down);
    handles.holdPress(&t.ctx);
    try testing.expect(t.ctx.input.pressed and t.ctx.input.down);
    try testing.expectEqual(@as(u32, 2), t.ctx.input.click_count);
}

test "a finger takes a handle only over nothing or its own field" {
    var s: AreaBeside = .{};
    defer s.buf.deinit();
    var t: ui.Tester = undefined;
    try areaBeside(&t, &s);
    defer t.deinit();
    const f = t.ctx.focused_text.?;
    t.ctx.hot = f.id;
    try testing.expect(handles.takeable(&t.ctx));
    t.ctx.hot = 0;
    try testing.expect(handles.takeable(&t.ctx));
    // A button within a handle's reach is pressed, not the handle.
    t.ctx.hot = s.button;
    try testing.expect(!handles.takeable(&t.ctx));
    // A custom editor's own hit target is the field's.
    t.ctx.focused_text.?.selection_hit = s.button;
    try testing.expect(handles.takeable(&t.ctx));
}
