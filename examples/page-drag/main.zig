//! A manual acceptance fixture for the prepared-file page drag API
//! (Finder, Explorer, or a GTK file manager).
const std = @import("std");
const nanoui = @import("nanoui");

/// Where the app's own assets are: WebView2 has no scheme of nanoui's.
const own_origin = if (@import("builtin").os.tag == .windows) "https://nanoui.local" else "nanoui://localhost";

const DragFixture = struct {
    paths: []const []const u8,
    window: ?*nanoui.Window = null,
    pending: ?nanoui.PageFileDrag.Gesture = null,
    close_after_start: bool = false,
    token: u64 = 0,

    pub const nanoui_params = .{ .prepare = .{ "closeAfterStart", "waitForRelease" } };
    pub const PrepareResult = enum { scheduled, untrusted_page, page_closed, busy, no_live_press };

    pub fn prepare(self: *DragFixture, call: *nanoui.Call, close_after_start: bool, wait_for_release: bool) PrepareResult {
        const window = self.window orelse return .page_closed;
        if (call.window != window or !std.mem.eql(u8, call.origin(), own_origin)) return .untrusted_page;
        if (self.pending != null) return .busy;
        self.pending = window.pageFileDragGesture() orelse return .no_live_press;
        self.close_after_start = close_after_start;
        if (wait_for_release) {
            nanoui.App.after(1500, self, start);
        } else {
            nanoui.App.after(0, self, start);
        }
        return .scheduled;
    }

    fn start(ctx: ?*anyopaque) callconv(.c) void {
        const self: *DragFixture = @ptrCast(@alignCast(ctx));
        const gesture = self.pending orelse return;
        self.pending = null;
        const window = self.window orelse return;
        const close_after_start = self.close_after_start;
        self.token += 1;
        window.startPageFileDrag(.{
            .paths = self.paths,
            .gesture = gesture,
            .token = self.token,
            .on_end = ended,
        }) catch |err| {
            std.log.err("could not start drag: {s}", .{@errorName(err)});
            return;
        };
        std.log.info("drag {d} started with {d} files", .{ self.token, self.paths.len });
        if (close_after_start) {
            if (self.window) |live| live.close();
        }
    }

    fn ended(_: ?*anyopaque, token: u64, result: nanoui.PageFileDrag.Result) void {
        std.log.info("drag {d} ended: {s}", .{ token, @tagName(result) });
    }

    fn closed(ctx: ?*anyopaque, _: *nanoui.Window) void {
        const self: *DragFixture = @ptrCast(@alignCast(ctx));
        self.window = null;
        std.log.info("source window closed", .{});
    }
};

const html =
    \\<!doctype html><meta charset="utf-8"><title>Prepared file drag</title>
    \\<style>body{font:16px system-ui;margin:28px} button{padding:16px;cursor:grab}</style>
    \\<button draggable="true" data-close="false">Drag both files to the desktop</button>
    \\<button draggable="true" data-close="true">Drag and close source</button>
    \\<button draggable="true" data-close="false" data-stale>Test released gesture</button>
    \\<p id="status" role="status"></p>
    \\<script type="module">
    \\import { DragFixture } from '/nanoui.js';
    \\document.addEventListener('dragstart', event => {
    \\  event.preventDefault();
    \\  if (event.isTrusted && event.target.dataset.close !== undefined)
    \\    DragFixture.prepare(event.target.dataset.close === 'true', event.target.hasAttribute('data-stale')).then(result => {
    \\      if (result !== 'scheduled') document.querySelector('#status').textContent = result;
    \\    });
    \\});
    \\</script>
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or
        !std.fs.path.isAbsolute(args[1]) or !std.fs.path.isAbsolute(args[2])) return error.ExpectedTwoAbsoluteFilePaths;
    const keep_alive = for (args[3..]) |arg| {
        if (std.mem.eql(u8, arg, "--keep-alive")) break true;
    } else false;
    const paths = [_][]const u8{ args[1], args[2] };
    var fixture: DragFixture = .{ .paths = &paths };
    const app = try nanoui.App.create(init, .{
        .name = "Prepared File Drag",
        .quit_on_last_window_closed = !keep_alive,
    });
    defer app.destroy();
    try app.bind(&fixture);
    fixture.window = try app.newWindow(.{
        .title = "Prepared File Drag",
        .width = 560,
        .height = 200,
        .on_close = .{ .ctx = &fixture, .func = DragFixture.closed },
        .content = .{ .page = .{
            .url = "/",
            .assets = &.{.{ .path = "/index.html", .data = html }},
            .file_drag = true,
        } },
    });
    try app.run();
}
