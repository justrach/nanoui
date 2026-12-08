//! AppKit's launch finished before `App.run` (a dialog's `ensureLaunched`),
//! hidden: nothing is activated or shown. The alert itself, key and
//! answered from the keyboard, would activate the app, which the developer's
//! screen forbids and CI's (Finder stays in front) refuses: not tested here.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const launch = @import("app_launch.zig");

fn sharedApp() objc.Object {
    return objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
}

/// An app's state, for `decide`, which touches nothing of AppKit's.
fn plain(options: app_mod.Options, hidden: bool, quiet: bool) App {
    return .{ .gpa = testing.allocator, .io = testing.io, .options = options, .nsapp = sharedApp(), .delegate = sharedApp(), .flags = .{ .hidden = hidden }, .quiet = quiet };
}

test "a launch's work is done once: a second notice brings nothing forward" {
    var regular = plain(.{}, false, false);
    try testing.expectEqual(launch.Step.activate, launch.decide(&regular));
    try testing.expectEqual(launch.Step.again, launch.decide(&regular));
    try testing.expect(regular.launch.finished and regular.launch.handled);
    // Hidden runs and menu bar apps take no focus, at the first notice or a later one.
    var hidden = plain(.{}, true, false);
    try testing.expectEqual(launch.Step.stay, launch.decide(&hidden));
    try testing.expectEqual(launch.Step.again, launch.decide(&hidden));
    var accessory = plain(.{ .activation = .accessory }, false, false);
    try testing.expectEqual(launch.Step.stay, launch.decide(&accessory));
    try testing.expectEqual(launch.Step.again, launch.decide(&accessory));
    // A quiet restart's launch takes none either; nor does AppKit's notice
    // in `run` after a dialog finished launching, once `quiet` is cleared.
    var quiet = plain(.{}, false, true);
    try testing.expectEqual(launch.Step.stay, launch.decide(&quiet));
    try testing.expect(!quiet.quiet);
    try testing.expectEqual(launch.Step.again, launch.decide(&quiet));
}

/// The run loop's turns, until AppKit's launch notice has come; then it quits.
const Loop = struct {
    var app: ?*App = null;
    var turns: u32 = 0;

    fn turn(_: ?*anyopaque) callconv(.c) void {
        const a = app orelse return;
        turns += 1;
        // Should the notice not have come yet, `run` would bring it with
        // its first event; wait for that (a few seconds at most), then stop.
        if (a.launch.notices == 0 and turns < 500) return objc.dispatchAfter(10 * std.time.ns_per_ms, null, turn);
        a.quit();
    }
};

test "a dialog before App.run finishes launching once; run still runs, and AppKit's notice repeats nothing" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const nsapp = sharedApp();
    // What a hidden `App.create` asks for: never active, never in the Dock.
    _ = objc.msg(objc.BOOL, nsapp, "setActivationPolicy:", .{app_mod.activationPolicy(true, .regular)});
    const app = try testing.allocator.create(App);
    defer testing.allocator.destroy(app);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = nsapp,
        .delegate = objc.msg(objc.Object, app_mod.delegateClass(), "new", .{}),
        .flags = .{ .hidden = true },
    };
    objc.setZig(app.delegate, app);
    defer {
        objc.setZig(app.delegate, null);
        objc.release(app.delegate);
    }
    // Not this app's delegate: a dialog launches nothing.
    launch.ensureLaunched();
    try testing.expect(!app.launch.finished);

    objc.msg(void, nsapp, "setDelegate:", .{app.delegate});
    defer objc.msg(void, nsapp, "setDelegate:", .{@as(?objc.Object, null)});
    launch.ensureLaunched();
    // The launch's work is done. AppKit has told the delegate (macOS 27),
    // or will with `run`'s first event (macOS 15).
    try testing.expect(app.launch.finished and app.launch.handled);
    const early = app.launch.notices;
    try testing.expect(early <= 1);
    // A second dialog sends nothing again.
    launch.ensureLaunched();
    try testing.expectEqual(early, app.launch.notices);

    Loop.app = app;
    Loop.turns = 0;
    defer Loop.app = null;
    objc.dispatchMain(null, Loop.turn);
    try app.run();
    // The loop ran, and `run`'s own `finishLaunching` brought no second notice.
    try testing.expect(Loop.turns >= 1);
    try testing.expectEqual(@as(u32, 1), app.launch.notices);
    try testing.expectEqual(launch.Step.again, launch.decide(app));
}
