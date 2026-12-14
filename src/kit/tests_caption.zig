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

test "caption buttons: the close glyph turns white only over its red fill" {
    var win: Win = .{};
    var a: App = undefined;
    var t: ui.Tester = undefined;
    try setup(&a, &win, &t);
    defer t.deinit();
    try testing.expectEqual(t.ctx.theme.text, try closeColor(&t));
    t.move(600 - 0.5 * kit.caption.width, 20);
    t.settle(0.3);
    try testing.expectEqual(ui.Color.white, try closeColor(&t));
}

fn closeColor(t: *ui.Tester) !ui.Color {
    for (t.ctx.nodes.items) |n| {
        if (n.content == .icon and std.mem.eql(u8, n.content.icon.name, "xmark")) return n.content.icon.color;
    }
    return error.MissingCloseButton;
}

test "caption buttons: the maximize one draws 'restore' once the window is zoomed" {
    var win: Win = .{};
    var a: App = undefined;
    var t: ui.Tester = undefined;
    try setup(&a, &win, &t);
    defer t.deinit();
    // The glyph names, left to right, are the only state-dependent thing the
    // buttons do: `isMaximized` exists for this switch.
    try testing.expectEqualStrings("minus", iconName(&t, 0));
    try testing.expectEqualStrings("square", iconName(&t, 1));
    try testing.expectEqualStrings("xmark", iconName(&t, 2));
    t.click(600 - 1.5 * kit.caption.width, 20);
    t.settle(0.3);
    try testing.expectEqualStrings("minus", iconName(&t, 0));
    try testing.expectEqualStrings("square.on.square", iconName(&t, 1));
    try testing.expectEqualStrings("xmark", iconName(&t, 2));
    // And back.
    t.click(600 - 1.5 * kit.caption.width, 20);
    t.settle(0.3);
    try testing.expectEqualStrings("square", iconName(&t, 1));
}

/// The `i`th icon in the frame, in draw order — the buttons are the only
/// icons in this view, so the order is minimise, maximise or restore, close.
fn iconName(t: *ui.Tester, i: usize) []const u8 {
    var seen: usize = 0;
    for (t.ctx.nodes.items) |n| {
        const ic = switch (n.content) {
            .icon => |ic| ic,
            else => continue,
        };
        if (seen == i) return ic.name;
        seen += 1;
    }
    return "";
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
