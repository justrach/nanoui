//! Text-area wheel scrolling, edge autoscroll, selection drag/drop, and Tab insertion tests.
const std = @import("std");
const ui = @import("ui.zig");
const tf = @import("textfield.zig");
const testing = std.testing;

const url = "https://example.test/one/two/three";
const cjk = "日本語の長い文章テスト";
const wrapped_doc = url ++ "\n\n" ++ cjk;

test "textArea wheel scrolls overflowing content without snapping back, and passes through when short" {
    const Overflow = struct {
        buf: ui.TextBuffer = .{},
        last: tf.Result = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const d = ui.div(c).column().sizeFull().p(10);
            defer d.end();
            s.last = ui.textArea(c, &s.buf, .{ .width = .{ .px = 90 }, .min_lines = 1, .max_lines = 2 });
        }
    };
    var s: Overflow = .{};
    defer s.buf.deinit();
    s.buf.set(wrapped_doc);
    s.buf.focus();
    s.buf.want_caret = 0;

    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Overflow.view), .{ .width = 240, .height = 200 });
    defer t.deinit();
    t.settle(0.1);

    try testing.expect(s.last.lines > 2);
    const id = s.buf.last_id;
    const box = t.ctx.rects.get(id).?;
    const lh = t.ctx.focused_text.?.caret_rect.h;
    try testing.expectEqual(@as(f32, 0), t.ctx.scroll.get(id) orelse 0);

    // Wheel scroll while focused stays scrolled across idle frames.
    t.scroll(box.x + 20, box.y + 10, -lh);
    const scrolled = t.ctx.scroll.get(id) orelse 0;
    try testing.expect(scrolled > 0);
    t.frame();
    try testing.expectApproxEqAbs(scrolled, t.ctx.scroll.get(id) orelse 0, 0.01);

    // Typing/moving caret brings the caret back into view.
    t.key(.right);
    try testing.expectEqual(@as(f32, 0), t.ctx.scroll.get(id) orelse 0);

    // Non-overflowing textArea inside a scrollable column lets wheel scroll the outer column.
    const OuterScroll = struct {
        buf: ui.TextBuffer = .{},
        fn view(o: *@This(), c: *ui.Context) void {
            const outer = ui.div(c).column().wFull().h(60);
            c.node(outer.index).style.scroll = true;
            defer outer.end();
            ui.key(c, "outer-area");
            _ = ui.textArea(c, &o.buf, .{ .width = .{ .px = 180 }, .min_lines = 1, .max_lines = 10 });
            _ = c.leaf(.{ .width = .{ .px = 20 }, .height = .{ .px = 180 } }, .none, null);
        }
    };
    var outer_s: OuterScroll = .{};
    defer outer_s.buf.deinit();
    outer_s.buf.set("short line");
    var to: ui.Tester = undefined;
    try to.init(testing.allocator, .init(&outer_s, OuterScroll.view), .{ .width = 220, .height = 80 });
    defer to.deinit();
    to.settle(0.1);
    const area_rect = to.ctx.rects.get(outer_s.buf.last_id).?;
    to.scroll(area_rect.x + 20, area_rect.y + 10, -30);
    try testing.expectEqual(@as(?f32, null), to.ctx.scroll.get(outer_s.buf.last_id));
    var scrolled_outer: f32 = 0;
    var it = to.ctx.scroll.valueIterator();
    while (it.next()) |v| scrolled_outer = @max(scrolled_outer, v.*);
    try testing.expect(scrolled_outer > 0);
}

test "textArea edge autoscroll extends selection past top and bottom edges" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        last: tf.Result = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const d = ui.div(c).column().sizeFull().p(24);
            defer d.end();
            s.last = ui.textArea(c, &s.buf, .{ .bare = false, .width = .{ .px = 110 }, .min_lines = 1, .max_lines = 2 });
        }
    };
    var s: Area = .{};
    defer s.buf.deinit();
    s.buf.set(wrapped_doc);

    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, Area.view), .{ .width = 240, .height = 240 });
    defer t.deinit();
    t.settle(0.1);

    const box = t.ctx.rects.get(s.buf.last_id).?;
    t.down(box.x + 12, box.y + 12);
    t.move(box.x + 60, box.y + box.h + 24);
    t.advance(0.45);
    const bottom_scroll = t.ctx.scroll.get(s.buf.last_id) orelse 0;
    const after_down = t.ctx.focused_text.?;
    try testing.expect(bottom_scroll > 0);
    try testing.expect(after_down.caret > url.len);
    t.up();

    // Drag upward past the top edge to scroll back up and extend toward start.
    const from_caret = t.ctx.focused_text.?.caret;
    t.down(box.x + box.w - 14, box.y + box.h - 10);
    t.move(box.x + 12, box.y - 20);
    t.advance(0.45);
    const top_scroll = t.ctx.scroll.get(s.buf.last_id) orelse 0;
    try testing.expect(top_scroll < bottom_scroll);
    try testing.expect(t.ctx.focused_text.?.caret < from_caret);
    t.up();
}

test "textArea selection drag moves, Option-copies, collapses on click, and ignores cancelled or in-selection drops" {
    const DragArea = struct {
        buf: ui.TextBuffer = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const d = ui.div(c).column().sizeFull().p(12);
            defer d.end();
            _ = ui.textArea(c, &s.buf, .{ .width = .{ .px = 280 }, .min_lines = 1, .max_lines = 4 });
        }
    };
    var s: DragArea = .{};
    defer s.buf.deinit();
    s.buf.set("alpha beta gamma");
    s.buf.focus();

    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, DragArea.view), .{ .width = 320, .height = 160 });
    defer t.deinit();
    t.settle(0.1);

    const run = t.findText("alpha beta gamma").?;
    const mid_y = run.y + run.h / 2;
    const x_in = run.x + 8;
    const x_still_in = run.x + 14;
    const x_end = run.x + run.w + 20;

    // Clicking inside an active selection without dragging collapses it cleanly.
    s.buf.want_selection = .{ 0, 5 };
    t.frame();
    t.click(x_in, mid_y);
    try testing.expectEqual(t.ctx.focused_text.?.anchor, t.ctx.focused_text.?.caret);
    try testing.expectEqualStrings("alpha beta gamma", s.buf.text());

    // Dropping inside the existing selection leaves text unchanged.
    s.buf.want_selection = .{ 0, 5 };
    t.frame();
    t.drag(x_in, mid_y, x_still_in, mid_y);
    try testing.expectEqualStrings("alpha beta gamma", s.buf.text());

    // Cancelled pointer stream aborts drag without mutating text.
    s.buf.want_selection = .{ 0, 5 };
    t.frame();
    t.down(x_in, mid_y);
    t.move(x_end, mid_y);
    t.ctx.input.pointer_cancelled = true;
    t.frame();
    t.ctx.input.pointer_cancelled = false;
    t.up();
    try testing.expectEqualStrings("alpha beta gamma", s.buf.text());

    // Dragging selection outside moves it cleanly and is undoable.
    s.buf.want_selection = .{ 0, 5 };
    t.frame();
    t.drag(x_in, mid_y, x_end, mid_y);
    try testing.expectEqualStrings(" beta gammaalpha", s.buf.text());
    try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
    try testing.expectEqualStrings("alpha beta gamma", s.buf.text());

    // Option-dragging copies selection without removing the original span.
    s.buf.want_selection = .{ 0, 5 };
    t.frame();
    t.ctx.input.alt = true;
    t.drag(x_in, mid_y, x_end, mid_y);
    t.ctx.input.alt = false;
    try testing.expectEqualStrings("alpha beta gammaalpha", s.buf.text());
}

test "textArea accepts_tab inserts tabs while Shift+Tab and backtab cycle focus" {
    const Form = struct {
        first: ui.TextBuffer = .{},
        editor: ui.TextBuffer = .{},
        last: ui.TextBuffer = .{},
        fn view(f: *@This(), c: *ui.Context) void {
            const col = ui.div(c).column().sizeFull().p(12).gap(8);
            defer col.end();
            ui.key(c, "first");
            _ = ui.textArea(c, &f.first, .{ .placeholder = "First" });
            ui.key(c, "editor");
            _ = ui.textArea(c, &f.editor, .{ .placeholder = "Editor", .accepts_tab = true, .max_lines = 4 });
            ui.key(c, "last");
            _ = ui.textField(c, &f.last, .{ .placeholder = "Last" });
        }
    };
    var f: Form = .{};
    defer f.first.deinit();
    defer f.editor.deinit();
    defer f.last.deinit();

    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Form.view), .{ .width = 320, .height = 240 });
    defer t.deinit();
    t.settle(0.1);

    try t.clickText("First");
    try testing.expectEqual(f.first.last_id, t.ctx.focus);
    t.key(.tab);
    try testing.expectEqual(f.editor.last_id, t.ctx.focus);

    t.typeText("ab");
    t.key(.tab);
    t.textOps(&.{.{ .command = .insert_tab }});
    try testing.expectEqualStrings("ab\t\t", f.editor.text());

    f.editor.want_selection = .{ 1, 3 };
    t.frame();
    t.key(.tab);
    try testing.expectEqualStrings("a\t\t", f.editor.text());

    t.ctx.input.shift = true;
    t.key(.tab);
    t.ctx.input.shift = false;
    try testing.expectEqual(f.first.last_id, t.ctx.focus);

    t.key(.tab);
    try testing.expectEqual(f.editor.last_id, t.ctx.focus);
    t.textOps(&.{.{ .command = .insert_backtab }});
    try testing.expectEqual(f.first.last_id, t.ctx.focus);
}

test "textArea asked for the keyboard takes the same frame's text, operations and key" {
    const Area = struct {
        buf: ui.TextBuffer = .{},
        last: tf.Result = .{},
        fn view(s: *@This(), c: *ui.Context) void {
            const d = ui.div(c).column().sizeFull().p(10);
            defer d.end();
            s.last = ui.textArea(c, &s.buf, .{});
        }
    };
    for ([_][]const u8{ "one2", "one3", "on" }, 0..) |want, event| {
        var s: Area = .{};
        defer s.buf.deinit();
        s.buf.set("one");
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&s, Area.view), .{});
        defer t.deinit();
        t.frame();
        try testing.expect(!s.last.focused);

        s.buf.focus();
        switch (event) {
            0 => t.typeText("2"),
            1 => t.textOps(&.{.{ .insert = "3" }}),
            else => t.key(.backspace),
        }
        try testing.expectEqualStrings(want, s.buf.text());
        try testing.expect(s.last.focused);
        try testing.expectEqual(want.len, t.ctx.focused_text.?.caret);
        // It is one step to undo, as typing into a focused area is.
        try testing.expect(t.shortcut(.{ .key = 'z', .cmd = true }));
        try testing.expectEqualStrings("one", s.buf.text());
    }
}
