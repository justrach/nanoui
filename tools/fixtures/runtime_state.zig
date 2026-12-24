//! What an app and the macOS runtime library must share (`src/rt_state.zig`),
//! and the errors that must not pass between them (`rt.ownIo`): the two
//! number their errors apart. Linked as an app is, with nanoui's code twice;
//! a test binary has it once and passes either way. No window is shown.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

extern "c" fn CFRunLoopRunInMode(mode: *const anyopaque, seconds: f64, return_after: bool) i32;
extern "c" const kCFRunLoopDefaultMode: *const anyopaque;

fn runFor(seconds: f64) void {
    _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

/// Whether `ready` says so within twenty seconds: a loaded machine may take a
/// while (WebKit's processes most of all), and what is lost never comes.
fn waitFor(ctx: anytype, comptime ready: fn (@TypeOf(ctx)) bool) bool {
    for (0..2000) |_| {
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

/// A page's call that fails. The runtime hears the page and answers it; the
/// error is the app's own, and in no list of the runtime's.
const Titles = struct {
    said: [128]u8 = undefined,
    len: ?usize = null,

    pub fn set(_: *Titles, title: []const u8) !void {
        if (title.len == 0) return error.RuntimeStateEmptyTitle;
    }

    pub fn hear(self: *Titles, text: []const u8) void {
        const n = @min(text.len, self.said.len);
        @memcpy(self.said[0..n], text[0..n]);
        self.len = n;
    }

    fn heard(self: *Titles) bool {
        return self.len != null;
    }
};

fn callErrors(app: *nano.App) !void {
    var titles: Titles = .{};
    try app.bind(&titles);
    const w = try app.newWindow(.{ .title = "call", .visible = false, .content = .{ .page = .{
        .url = "/index.html",
        .private = true,
        .assets = &.{.{ .path = "/index.html", .data =
        \\<!doctype html><script>
        \\nanoui.call("Titles.set", "").then(() => "no error", (e) => e.message).then((said) => nanoui.call("Titles.hear", said));
        \\</script>
        }},
    } } });
    errdefer w.close(); // Before `titles` goes.
    if (!waitFor(&titles, Titles.heard)) return error.PageNeverAnswered;
    const said = titles.said[0..titles.len.?];
    if (!std.mem.eql(u8, said, "Titles.set: RuntimeStateEmptyTitle")) {
        std.debug.print("the page heard: {s}\n", .{said});
        return error.PageHeardAnotherError;
    }
    w.close();
    runFor(0.05);
}

const Export = struct {
    path: []const u8,
    status: ?nano.PageDownloadStatus = null,

    fn decide(ctx: ?*anyopaque, _: nano.PageDownloadRequest, dest: *nano.PageDownloadDestination) void {
        const self: *Export = @ptrCast(@alignCast(ctx.?));
        dest.choose(self.path);
    }

    fn done(ctx: ?*anyopaque, result: nano.PageDownloadResult) void {
        const self: *Export = @ptrCast(@alignCast(ctx.?));
        self.status = result.status;
    }

    fn settled(self: *Export) bool {
        return self.status != null;
    }
};

/// The runtime stages a page's download in a folder of its own beside the
/// destination, and deletes that folder when it is done.
fn downloads(app: *nano.App, dir: std.Io.Dir, path: []const u8) !void {
    const file = try std.fs.path.join(app.gpa, &.{ path, "export.txt" });
    defer app.gpa.free(file);
    var saved: Export = .{ .path = file };
    const w = try app.newWindow(.{ .title = "download", .visible = false, .content = .{ .page = .{
        .url = "/index.html",
        .private = true,
        .download = .{ .ctx = &saved, .decide_destination = Export.decide, .on_complete = Export.done },
        .assets = &.{.{ .path = "/index.html", .data =
        \\<!doctype html><body><script>
        \\const a = document.createElement("a");
        \\a.href = URL.createObjectURL(new Blob(["exported"], { type: "application/octet-stream" }));
        \\a.download = "export.txt";
        \\document.body.append(a);
        \\addEventListener("load", () => a.click());
        \\</script>
        }},
    } } });
    errdefer w.close(); // Before `saved` goes.
    if (!waitFor(&saved, Export.settled)) return error.DownloadNeverEnded;
    if (saved.status.? != .finished) return error.DownloadFailed;
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(app.io)) |entry| : (count += 1) {
        if (std.mem.eql(u8, entry.name, "export.txt")) continue;
        std.debug.print("the download left {s}\n", .{entry.name});
        return error.DownloadLeftItsFolder;
    }
    if (count != 1) return error.DownloadNotSaved;
    w.close();
    runFor(0.05);
}

fn sleep(io: std.Io) anyerror!void {
    try io.sleep(.fromSeconds(30), .awake);
}

/// `App.io` is the app's to use, so its errors are the app's.
fn files(io: std.Io, dir: std.Io.Dir) !void {
    if (dir.access(io, "missing", .{})) |_| return error.MissingFileFound else |err| {
        if (@as(anyerror, err) != error.FileNotFound) return error.MissingFileIsAnotherError;
    }
    // Learns that `tree/inner` is a folder from the error deleting it gives.
    try dir.createDirPath(io, "tree/inner");
    try dir.deleteTree(io, "tree");
    if (dir.access(io, "tree", .{})) |_| return error.TreeNotDeleted else |_| {}
    var task = try io.concurrent(sleep, .{io});
    if (task.cancel(io)) |_| return error.SleepNotCanceled else |err| {
        if (err != error.Canceled) return error.CanceledIsAnotherError;
    }
}

/// `nano.Init`, so that `App.create` makes `App.io`: an app with a whole
/// `std.process.Init` brings one it was compiled with.
pub fn main(init: nano.Init) !void {
    const app = try nano.App.create(init, .{ .name = "Runtime state", .activation = .accessory, .quit_on_last_window_closed = false });
    defer app.destroy();
    try redraws(app);
    try timers(app);
    try fonts(app.gpa);
    var random: [8]u8 = undefined;
    app.io.random(&random);
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/nanoui-runtime-state-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const tmp = std.Io.Dir.cwd();
    try tmp.createDirPath(app.io, path);
    defer tmp.deleteTree(app.io, path) catch {};
    var dir = try tmp.openDir(app.io, path, .{ .iterate = true });
    defer dir.close(app.io);
    try files(app.io, dir);
    try callErrors(app);
    try downloads(app, dir, path);
}
