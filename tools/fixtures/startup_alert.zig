//! A startup alert, shown before `App.run`, is key in the active app:
//! Return answers its default button and Escape its Cancel button. Then the
//! loop runs, and AppKit's launch notice does the launch's work no second
//! time. It activates the app and shows alerts, so it runs only where
//! `NANOUI_TEST_NATIVE_ALERT` is set: macOS CI (`zig build test-startup-alert`).
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;

pub const std_options: std.Options = nano.std_options;

const cf = struct {
    const Context = extern struct { version: isize = 0, info: ?*anyopaque, retain: ?*const anyopaque = null, release: ?*const anyopaque = null, copyDescription: ?*const anyopaque = null };
    extern "c" fn CFRunLoopTimerCreate(a: ?*anyopaque, fire: f64, interval: f64, flags: usize, order: isize, callout: *const fn (*anyopaque, ?*anyopaque) callconv(.c) void, ctx: *Context) *anyopaque;
    extern "c" fn CFRunLoopAddTimer(rl: *anyopaque, t: *anyopaque, mode: *anyopaque) void;
    extern "c" fn CFRunLoopTimerInvalidate(t: *anyopaque) void;
    extern "c" fn CFRelease(p: *anyopaque) void;
    extern "c" fn CFRunLoopGetMain() *anyopaque;
    extern "c" fn CFAbsoluteTimeGetCurrent() f64;
    extern "c" const kCFRunLoopCommonModes: *anyopaque;
};

/// Seconds an alert may take to become key before it is given up.
const limit = 10.0;

fn sharedApp() objc.Object {
    return objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
}

/// One key pressed in the alert as soon as it is key in the active app,
/// from a timer that also runs in the alert's modal loop.
const Press = struct {
    code: u16,
    chars: []const u8,
    start: f64 = 0,
    pressed: bool = false,
    timed_out: bool = false,
    ticks: u32 = 0,

    fn tick(timer: *anyopaque, info: ?*anyopaque) callconv(.c) void {
        const p: *Press = @ptrCast(@alignCast(info));
        const nsapp = sharedApp();
        if (p.pressed) return;
        p.ticks += 1;
        if (p.ticks % 20 == 0) report(nsapp, "alert");
        if (objc.msg(?objc.Object, nsapp, "modalWindow", .{})) |w| {
            if (objc.msg(objc.BOOL, nsapp, "isActive", .{}) and objc.msg(objc.BOOL, w, "isKeyWindow", .{})) {
                p.pressed = true;
                const n = objc.msg(objc.NSInteger, w, "windowNumber", .{});
                // NSEventTypeKeyDown, then NSEventTypeKeyUp, into the app's own queue.
                for ([_]objc.NSUInteger{ 10, 11 }) |kind| {
                    const ev = objc.msg(objc.Object, objc.class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
                        kind, objc.CGPoint{}, @as(objc.NSUInteger, 0), @as(f64, 0), n, @as(?objc.Object, null), objc.nsString(p.chars), objc.nsString(p.chars), objc.NO, p.code,
                    });
                    objc.msg(void, nsapp, "postEvent:atStart:", .{ ev, objc.NO });
                }
                return;
            }
        }
        if (cf.CFAbsoluteTimeGetCurrent() - p.start > limit) {
            p.timed_out = true;
            cf.CFRunLoopTimerInvalidate(timer);
            objc.msg(void, nsapp, "abortModal", .{});
        }
    }
};

/// Why an alert never became key: the app's state and the one in front.
fn report(nsapp: objc.Object, phase: []const u8) void {
    const modal = objc.msg(?objc.Object, nsapp, "modalWindow", .{});
    const ws = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const front = objc.msg(?objc.Object, ws, "frontmostApplication", .{});
    const front_name = if (front) |f| objc.fromNSString(objc.msg(?objc.Object, f, "localizedName", .{})) else "none";
    const cur = objc.msg(objc.Object, objc.class("NSRunningApplication"), "currentApplication", .{});
    std.debug.print("startup alert {s}: notices {d}, launched {}, active {}, policy {d}, modal {}, visible {}, key {}, key window {}, front {s}\n", .{
        phase,
        if (Loop.app) |a| a.launch.notices else 0,
        objc.msg(objc.BOOL, cur, "isFinishedLaunching", .{}),
        objc.msg(objc.BOOL, nsapp, "isActive", .{}),
        objc.msg(objc.NSInteger, nsapp, "activationPolicy", .{}),
        modal != null,
        if (modal) |w| objc.msg(objc.BOOL, w, "isVisible", .{}) else false,
        if (modal) |w| objc.msg(objc.BOOL, w, "isKeyWindow", .{}) else false,
        objc.msg(?objc.Object, nsapp, "keyWindow", .{}) != null,
        front_name,
    });
}

/// Shows a Retry/Cancel alert, presses `p`'s key in it, and returns the button.
fn ask(p: *Press) !usize {
    p.start = cf.CFAbsoluteTimeGetCurrent();
    var ctx: cf.Context = .{ .info = p };
    const t = cf.CFRunLoopTimerCreate(null, p.start + 0.05, 0.05, 0, 0, Press.tick, &ctx);
    cf.CFRunLoopAddTimer(cf.CFRunLoopGetMain(), t, cf.kCFRunLoopCommonModes);
    defer {
        cf.CFRunLoopTimerInvalidate(t);
        cf.CFRelease(t);
    }
    const r = nano.dialog.message(.{ .title = "Service unavailable", .detail = "Retry?", .buttons = &.{ "Retry", "Cancel" } });
    if (p.timed_out) return error.AlertNeverKey;
    return r.button;
}

/// The loop's turns, until AppKit's launch notice has come; then it quits.
const Loop = struct {
    var app: ?*nano.App = null;
    var turns: u32 = 0;

    fn turn(_: ?*anyopaque) callconv(.c) void {
        const a = app orelse return;
        turns += 1;
        if (a.launch.notices == 0 and turns < 500) return objc.dispatchAfter(10 * std.time.ns_per_ms, null, turn);
        if (turns % 50 == 0) report(sharedApp(), "run");
        if (turns < 300) return objc.dispatchAfter(10 * std.time.ns_per_ms, null, turn);
        a.quit();
    }
};

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("NANOUI_TEST_NATIVE_ALERT") == null) {
        std.debug.print("startup alert: skipped (it activates the app; set NANOUI_TEST_NATIVE_ALERT=1)\n", .{});
        return;
    }
    const app = try nano.App.create(init, .{ .name = "Startup alert", .quit_on_last_window_closed = false });
    defer app.destroy();

    Loop.app = app;
    var failed: ?anyerror = null;
    var enter: Press = .{ .code = 36, .chars = "\r" };
    if (ask(&enter)) |b| {
        if (b != 0) failed = error.ReturnMissedDefault;
    } else |e| failed = e;
    if (failed == null) {
        var escape: Press = .{ .code = 53, .chars = "\x1b" };
        if (try ask(&escape) != 1) return error.EscapeMissedCancel;
    }
    if (!app.launch.handled) return error.LaunchNotDone;

    defer Loop.app = null;
    objc.dispatchMain(null, Loop.turn);
    try app.run();
    std.debug.print("startup alert: key, answered; launch notices {d}, loop turns {d}\n", .{ app.launch.notices, Loop.turns });
    if (failed) |e| return e;
    if (Loop.turns == 0) return error.LoopNeverRan;
    if (app.launch.notices != 1) return error.LaunchNoticeCount;
}
