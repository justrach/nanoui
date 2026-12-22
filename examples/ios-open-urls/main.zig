//! Exercises `on_open_urls` in a disposable Simulator.
//!
//! With `--self-test` the app opens a link in its own scheme and expects it
//! back, once, on the main thread, as the system wrote it. Without it the
//! window shows the last link it was opened with, for a cold launch:
//! `xcrun simctl openurl booted nanoui-open-urls-fixture://cold`.
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

/// Percent-encoded on purpose: the callback gets the URL undecoded.
const link = "nanoui-open-urls-fixture://warm?q=a%20b";

const Probe = struct {
    window: ?*nano.Window = null,
    calls: usize = 0,
    matched: bool = false,
    on_main: bool = true,
    last: [256]u8 = undefined,
    last_len: usize = 0,

    fn opened(ctx: ?*anyopaque, urls: []const []const u8) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.on_main = self.on_main and objc.isMainThread();
        for (urls) |url| {
            std.debug.print("Opened URL: {s}\n", .{url});
            if (std.mem.eql(u8, url, link)) self.matched = true;
            // The callback borrows `urls` for the call: keep a copy.
            self.last_len = @min(url.len, self.last.len);
            @memcpy(self.last[0..self.last_len], url[0..self.last_len]);
        }
        if (self.window) |window| window.redraw();
    }

    fn start(ctx: ?*anyopaque) callconv(.c) void {
        nano.shell.openUrlResult(link, ctx, sent);
        nano.App.after(5000, ctx, report);
    }

    fn sent(_: ?*anyopaque, opened_link: bool) void {
        if (opened_link) return;
        std.debug.print("Open URLs fixture: FAIL (the system did not open {s})\n", .{link});
        std.process.exit(1);
    }

    fn report(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const pass = self.calls == 1 and self.matched and self.on_main;
        std.debug.print("Open URLs fixture: {s} (calls={d}, matched={}, main={})\n", .{
            if (pass) "PASS" else "FAIL", self.calls, self.matched, self.on_main,
        });
        std.process.exit(if (pass) 0 else 1);
    }

    fn view(self: *Probe, c: *ui.Context) void {
        const column = ui.div(c).column().p(24).gap(8);
        defer column.end();
        const text = if (self.last_len == 0) "No URL yet" else self.last[0..self.last_len];
        const row = ui.div(c).column();
        ui.label(c, text);
        row.end();
        ui.access.describe(c, row.index, .{ .role = .static_text, .label = "Last opened URL", .value = text });
    }
};

pub fn main(init: std.process.Init) !void {
    var probe: Probe = .{};
    const app = try nano.App.create(init, .{
        .name = "Open URLs Fixture",
        .ctx = &probe,
        .on_open_urls = Probe.opened,
    });
    defer app.destroy();
    probe.window = try app.newWindow(.{ .title = "Open URLs", .content = .{ .view = .init(&probe, Probe.view) } });
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--self-test")) nano.App.soon(&probe, Probe.start);
    }
    try app.run();
}
