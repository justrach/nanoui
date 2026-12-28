//! A TV's home screen in native UI, for the Apple TV (`-Dtarget=aarch64-tvos-simulator`,
//! `zig build run-tv`): shelves of cards that scroll sideways, a search field
//! and a button bar. The Siri Remote moves the focus between them (swipes
//! and the clickpad's arrows), Select opens a card, Play/Pause plays it and
//! Menu goes back. On a Mac or a PC the arrow keys do the same.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const shelves = [_][]const u8{ "Continue watching", "Dailies", "Selects" };
const per_shelf = 10;

const Home = struct {
    opened: ?[2]usize = null,
    playing: bool = false,
    search: ui.TextBuffer = .{},
    /// An arrow key the view didn't take, for after the frame (computers).
    arrow: ?ui.focus_move.Direction = null,

    fn view(h: *Home, c: *ui.Context) void {
        // The remote's Play/Pause, and Menu closing what is open.
        if (c.input.shortcut) |sc| {
            if (sc.key == ui.Shortcut.play_pause and h.opened != null) {
                h.playing = !h.playing;
                c.shortcut_taken = true;
                c.changed = true;
            } else if (sc.key == ui.Shortcut.escape and h.opened != null) {
                h.opened = null;
                h.playing = false;
                c.shortcut_taken = true;
                c.changed = true;
            }
        }
        // The focus shows as a ring, as on a TV (where the backend sets it).
        if (c.focus_ring == null) c.focus_ring = .{ .color = c.theme.accent, .width = 4 };
        // The keyboard's arrows move the focus too, where there is no remote.
        if (@import("builtin").os.tag != .tvos) h.arrow = arrowKey(c) orelse h.arrow;
        ui.column(c, .{ .width = .fill, .height = .fill, .padding = .xy(80, 60), .gap = 36 });
        defer ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 24, .align_items = .center });
        ui.text(c, "Alchemist Review", .{ .size = 44, .weight = .bold });
        ui.div(c).grow().end();
        _ = ui.textField(c, &h.search, .{ .placeholder = "Search", .size = 26, .width = .{ .px = 360 } });
        _ = ui.button(c, "Settings", .{ .size = 26, .variant = .secondary });
        ui.end(c);
        if (h.opened) |o| return h.detail(c, o);
        // The shelves scroll up and down, each one sideways.
        ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 12 });
        defer ui.end(c);
        for (shelves, 0..) |title, si| shelf(c, h, title, si);
    }

    fn detail(h: *Home, c: *ui.Context, o: [2]usize) void {
        ui.textf(c, .{ .size = 36, .weight = .semibold }, "{s}: shot {d}", .{ shelves[o[0]], o[1] + 1 });
        ui.text(c, if (h.playing) "Playing. Play/Pause pauses, Menu goes back." else "Paused. Play/Pause plays, Menu goes back.", .{ .size = 26 });
        ui.row(c, .{ .gap = 24 });
        defer ui.end(c);
        if (ui.button(c, if (h.playing) "Pause" else "Play", .{ .size = 28, .variant = .primary }).clicked) h.playing = !h.playing;
        if (ui.button(c, "Back", .{ .size = 28, .variant = .secondary }).clicked) {
            h.opened = null;
            h.playing = false;
        }
    }
};

fn shelf(c: *ui.Context, h: *Home, title: []const u8, si: usize) void {
    ui.text(c, title, .{ .size = 30, .weight = .semibold });
    const row = c.open(.{ .direction = .row, .width = .fill, .gap = 40, .padding = .xy(24, 24), .scroll_x = true }, title);
    defer c.end();
    _ = row;
    for (0..per_shelf) |i| {
        const card = c.open(.{
            .width = .{ .px = 320 },
            .height = .{ .px = 180 },
            .radius = 16,
            .padding = .all(20),
            .justify = .end,
            .background = c.theme.surface,
        }, c.print("{s}-{d}", .{ title, i }));
        const it = c.interact(card, .{ .focusable = true });
        c.addA11y(card, .button, c.print("{s}, shot {d}", .{ title, i + 1 }), "", false, true);
        // Focused, a card grows a little, as tvOS's do.
        const grow = c.animate(it.id, 0, if (it.focused) 1 else 0, 18);
        c.node(card).style.scale = 1 + 0.08 * grow;
        c.node(card).style.shadow = .{ .color = c.theme.shadow.alpha(0.6 * grow), .blur = 30, .y = 14 };
        ui.textf(c, .{ .size = 24, .weight = .medium }, "Shot {d}", .{i + 1});
        if (it.clicked) {
            h.opened = .{ si, i };
            c.changed = true;
        }
        c.end();
    }
}

/// An arrow key, taken to move the focus, for the same app on a computer.
fn arrowKey(c: *ui.Context) ?ui.focus_move.Direction {
    const dir: ui.focus_move.Direction = if (c.input.shortcut) |sc| switch (sc.key) {
        ui.Shortcut.up => .up,
        ui.Shortcut.down => .down,
        ui.Shortcut.left => .left,
        ui.Shortcut.right => .right,
        else => return null,
    } else if (c.input.key) |k| switch (k) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        else => return null,
    } else return null;
    if (c.input.shortcut != null) c.shortcut_taken = true;
    c.input.key = null;
    return dir;
}

/// Between frames, with the frame's boxes laid out: the focus moves (a
/// tvOS build's backend does this itself, for the remote).
fn afterFrame(ptr: *anyopaque, c: *ui.Context) void {
    const h: *Home = @ptrCast(@alignCast(ptr));
    const dir = h.arrow orelse return;
    h.arrow = null;
    if (ui.focus_move.move(c, dir)) c.frameIn(0);
}

pub fn main(init: std.process.Init) !void {
    var home: Home = .{};
    var view: ui.View = .init(&home, Home.view);
    view.after_frame = afterFrame;
    const app = try nanoui.App.create(init, .{ .name = "TV" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "TV",
        .width = 1280,
        .height = 720,
        .theme = ui.Theme.dark_theme,
        .content = .{ .view = view },
    });
    try app.run();
}
