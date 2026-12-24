//! What an app and the macOS runtime library must share (`src/rt_state.zig`).
//! Linked as an app is, with nanoui's code twice; a test binary has it once
//! and passes either way. No window is shown.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

extern "c" fn CFRunLoopRunInMode(mode: *const anyopaque, seconds: f64, return_after: bool) i32;
extern "c" const kCFRunLoopDefaultMode: *const anyopaque;

fn runFor(seconds: f64) void {
    _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

/// Whether `ready` says so within five seconds: a loaded machine may take a
/// while, and what is lost never comes.
fn waitFor(ctx: anytype, comptime ready: fn (@TypeOf(ctx)) bool) bool {
    for (0..500) |_| {
        if (ready(ctx)) return true;
        runFor(0.01);
    }
    return ready(ctx);
}

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "shared", .{});
    }
};

fn ask(w: *nano.Window) void {
    w.redrawFromAnyThread();
}

fn answered(w: *nano.Window) bool {
    return !w.surface.?.wake_pending.load(.acquire);
}

fn unwatched(w: *nano.Window) bool {
    const wake = &w.surface.?.wake;
    return wake.pending == 0 and !wake.watching;
}

/// The window's surface is in the runtime's list. The first ask was lost,
/// and it left `wake_pending` set, so every later one was too.
fn redraws(app: *nano.App) !void {
    var page: Page = .{};
    const w = try app.newWindow(.{ .title = "redraw", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const s = w.surface.?;
    for (0..2) |_| {
        const thread = try std.Thread.spawn(.{}, ask, .{w});
        thread.join();
        if (!s.wake_pending.load(.acquire)) return error.RedrawNotAsked;
        if (!waitFor(w, answered)) return error.RedrawFromAnyThreadLost;
    }
    // `Window.redraw` starts the display link, watched for one that stops:
    // the watch is this copy's, and has to find the surface to end.
    s.setPaced(true);
    const ended = waitFor(w, unwatched);
    s.setPaced(false);
    if (!ended) return error.WatchNeverEnded;
    w.close();
    runFor(0.05);
}

const Fired = struct {
    count: usize = 0,

    fn run(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Fired = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
    }

    fn once(self: *Fired) bool {
        return self.count > 0;
    }
};

/// The app sets the timer; the runtime closes the window.
fn timers(app: *nano.App) !void {
    var page: Page = .{};
    var kept: Fired = .{};
    var closed: Fired = .{};
    const open = try app.newWindow(.{ .title = "open", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const closing = try app.newWindow(.{ .title = "closing", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    _ = try closing.after(30, &closed, Fired.run);
    _ = try open.after(60, &kept, Fired.run);
    closing.close();
    if (!waitFor(&kept, Fired.once)) return error.TimerLost;
    runFor(0.1);
    if (closed.count != 0) return error.TimerOutlivedItsWindow;
    open.close();
    runFor(0.05);
}

const Text = struct {
    fn view(_: *Text, c: *ui.Context) void {
        _ = c.open(.{ .direction = .row, .align_items = .start }, null);
        defer c.end();
        ui.text(c, "abcd", .{ .size = 20, .family = "runtime-state" });
    }
};

/// The app brings a font; the runtime lays the text out. Every character of
/// this one is 0.9 em wide, which no system font's `abcd` comes near.
fn fonts(gpa: std.mem.Allocator) !void {
    const bytes = try ui.test_font.build(gpa, .{ .family = "Runtime State", .advance = 900 });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "runtime-state", .bytes = bytes });
    defer ui.unregisterFontFamilies("runtime-state");
    var text: Text = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&text, Text.view), .{});
    defer t.deinit();
    const rect = t.findText("abcd") orelse return error.TextNotFound;
    if (@abs(rect.w - 72) > 0.5) return error.FontNotShared;
}

pub fn main(init: std.process.Init) !void {
    const app = try nano.App.create(init, .{ .name = "Runtime state", .activation = .accessory, .quit_on_last_window_closed = false });
    defer app.destroy();
    try redraws(app);
    try timers(app);
    try fonts(init.gpa);
}
