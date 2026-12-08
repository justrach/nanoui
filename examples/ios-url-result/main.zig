//! Exercises UIKit's URL-open completion in a disposable Simulator.
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;

pub const std_options: std.Options = nano.std_options;

const Probe = struct {
    calls: usize = 0,
    on_main: bool = false,
    opened: bool = false,
    returned: bool = false,
    asynchronous: bool = false,

    fn start(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        nano.shell.openUrlResult("nanoui-unregistered-fixture-scheme://test", self, done);
        self.returned = true;
        nano.App.after(5000, self, report);
    }

    fn done(ctx: ?*anyopaque, opened: bool) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.opened = opened;
        self.asynchronous = self.returned;
        self.on_main = objc.isMainThread();
    }

    fn report(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const pass = self.calls == 1 and self.on_main and self.asynchronous and !self.opened;
        std.debug.print("URL result fixture: {s} (calls={d}, opened={}, main={}, asynchronous={})\n", .{
            if (pass) "PASS" else "FAIL", self.calls, self.opened, self.on_main, self.asynchronous,
        });
        std.process.exit(if (pass) 0 else 1);
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nano.App.create(init, .{ .name = "URL Result Fixture" });
    defer app.destroy();
    var probe: Probe = .{};
    nano.App.soon(&probe, Probe.start);
    try app.run();
}
