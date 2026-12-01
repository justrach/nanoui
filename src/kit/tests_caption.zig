//! The caption buttons through the Tester: each clicks into its window
//! call, the maximise button shows "restore" once the window is zoomed, a
//! window that cannot be maximised gets no button for it.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");

/// A window as far as the caption is concerned: it counts what it's asked.
const Win = struct {
    minimized: u32 = 0,
    zooms: u32 = 0,
    closed: u32 = 0,
    zoomed: bool = false,

    pub fn minimize(w: *Win) void {
        w.minimized += 1;
    }
    pub fn zoom(w: *Win) void {
        w.zooms += 1;
        w.zoomed = !w.zoomed;
    }
    pub fn close(w: *Win) void {
        w.closed += 1;
    }
    pub fn isMaximized(w: *const Win) bool {
        return w.zoomed;
    }
};

const App = struct {
    win: *Win,
    maximizable: bool = true,
    /// The buttons' boxes, as last laid out, left to right.
    rects: [3]?ui.Rect = .{ null, null, null },
    /// Whether the bar sits at the window's top right (`fixed`), as the
    /// gallery puts it, or in a row in the layout.
    fixed: bool = false,

    fn view(a: *App, c: *ui.Context) void {
        c.title_bar_height = 40;
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer root.end();
        if (a.fixed) {
            // Only as wide and as tall as the buttons, at the window's top
            // right, as the gallery puts them over its page heading.
            const buttons = (if (a.maximizable) @as(f32, 3) else 2) * kit.caption.width;
            const bar = ui.div(c).row().fixed().offset(c.size.w - buttons, 0).h(kit.caption.height).itemsStretch();
            defer bar.end();
            kit.captionButtons(c, a.win, .{ .maximizable = a.maximizable });
        } else {
            const head = ui.div(c).row().wFull().h(c.title_bar_height).itemsCenter();
            defer head.end();
            ui.spacer(c);
            kit.captionButtons(c, a.win, .{ .maximizable = a.maximizable });
        }
        a.rects = .{ null, null, null };
        for (0..3) |i| {
            const id = c.print("cap-{d}", .{i});
            _ = id;
        }
    }
};

fn setup(a: *App, win: *Win, t: *ui.Tester) !void {
    a.* = .{ .win = win };
    try t.init(testing.allocator, .init(a, App.view), .{ .width = 600, .height = 400 });
    t.settle(1);
}

test "caption buttons: minimize, maximize (then restore) and close reach the window" {
    var win: Win = .{};
    var a: App = undefined;
    var t: ui.Tester = undefined;
    try setup(&a, &win, &t);
    defer t.deinit();
    // The bar is 40 tall at the window's top; the three buttons are 46 wide
    // at its right end, left to right.
    const w = kit.caption.width;
    const y = 20;
    t.click(600 - 2.5 * w, y); // minimize
    try testing.expectEqual(@as(u32, 1), win.minimized);
    try testing.expectEqual(@as(u32, 0), win.zooms);
    t.click(600 - 1.5 * w, y); // maximize
    try testing.expectEqual(@as(u32, 1), win.zooms);
    try testing.expect(win.zoomed);
    t.settle(0.3);
    t.click(600 - 1.5 * w, y); // restore
    try testing.expectEqual(@as(u32, 2), win.zooms);
    try testing.expect(!win.zoomed);
    t.click(600 - 0.5 * w, y); // close
    try testing.expectEqual(@as(u32, 1), win.closed);
    try testing.expectEqual(@as(u32, 1), win.minimized);
    try testing.expectEqual(@as(u32, 2), win.zooms);
}

test "caption buttons: a window that cannot be maximized gets no button for it" {
    var win: Win = .{};
    var a: App = undefined;
    var t: ui.Tester = undefined;
    try setup(&a, &win, &t);
    defer t.deinit();
    a.maximizable = false;
    t.settle(0.3);
    // Two buttons at the right: minimize then close.
    const w = kit.caption.width;
    t.click(600 - 1.5 * w, 20);
    try testing.expectEqual(@as(u32, 1), win.minimized);
    try testing.expectEqual(@as(u32, 0), win.zooms);
    t.click(600 - 0.5 * w, 20);
    try testing.expectEqual(@as(u32, 1), win.closed);
}

test "caption buttons: they sit in a fixed bar, as the gallery puts them" {
    var win: Win = .{};
    var a: App = undefined;
    var t: ui.Tester = undefined;
    try setup(&a, &win, &t);
    defer t.deinit();
    a.fixed = true;
    t.settle(0.3);
    const w = kit.caption.width;
    t.click(600 - 0.5 * w, 20);
    try testing.expectEqual(@as(u32, 1), win.closed);
    try testing.expectEqual(@as(u32, 0), win.minimized);
}
