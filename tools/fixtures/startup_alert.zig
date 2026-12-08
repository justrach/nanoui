//! Interactive fixture for an isolated macOS desktop. No synthesized input.
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;

pub const std_options: std.Options = nano.std_options;

const Key = struct {
    code: u16,
    received: bool = false,

    fn observe(self: *Key, event: objc.Object) objc.Object {
        const app = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
        const modal = objc.msg(?objc.Object, app, "modalWindow", .{}) orelse return event;
        if (objc.msg(?objc.Object, event, "window", .{}) == modal and
            objc.msg(objc.BOOL, modal, "isKeyWindow", .{}) and
            objc.msg(objc.BOOL, app, "isActive", .{}) and
            objc.msg(u16, event, "keyCode", .{}) == self.code)
        {
            self.received = true;
        }
        return event;
    }
};

fn ask(title: []const u8, key_code: u16, expected: usize) !void {
    var key: Key = .{ .code = key_code };
    var block = objc.BlockRet(Key, &.{objc.Object}, objc.Object).init(&key, Key.observe);
    const event_class = objc.class("NSEvent");
    const monitor = objc.msg(?objc.Object, event_class, "addLocalMonitorForEventsMatchingMask:handler:", .{
        @as(objc.NSUInteger, 1 << 10), // NSEventMaskKeyDown
        &block,
    }) orelse return error.EventMonitorUnavailable;
    defer objc.msg(void, event_class, "removeMonitor:", .{monitor});
    const result = nano.dialog.message(.{ .title = title, .detail = "Use only the requested key.", .buttons = &.{ "Retry", "Cancel" } });
    if (!key.received) return error.KeyDidNotReachActiveAlert;
    if (result.button != expected) return error.WrongAlertButton;
}

const Loop = struct {
    app: *nano.App,
    ran: bool = false,

    fn turn(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Loop = @ptrCast(@alignCast(ctx.?));
        self.ran = true;
        self.app.quit();
    }
};

pub fn main(init: std.process.Init) !void {
    const opt_in = init.environ_map.get("NANOUI_TEST_NATIVE_ALERT") orelse return error.RequiresIsolatedDesktop;
    if (!std.mem.eql(u8, opt_in, "1")) return error.RequiresIsolatedDesktop;
    const app = try nano.App.create(init, .{ .name = "Startup Alert Fixture", .quit_on_last_window_closed = false });
    defer app.destroy();

    try ask("Press Return", 36, 0);
    try ask("Press Escape", 53, 1);
    if (!app.launch.handled) return error.LaunchNotHandled;

    var loop: Loop = .{ .app = app };
    nano.App.soon(&loop, Loop.turn);
    try app.run();
    if (!loop.ran or app.launch.notices != 1) return error.UnexpectedAppLaunch;
    std.debug.print("startup alert: Return and Escape reached the key alert, then App.run ran with one launch notice\n", .{});
}
