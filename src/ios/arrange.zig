//! The windows an iOS app shows on its screen, stacked: the first is the
//! UIWindow's root, each later one presented full screen over the one before
//! (`App.arrange`), one present or dismiss at a time.
const std = @import("std");
const objc = @import("../objc.zig");
const App = @import("app.zig").App;
const window_mod = @import("window.zig");
const Window = window_mod.Window;

extern "c" fn CFRunLoopGetMain() *anyopaque;
extern "c" fn CFRunLoopPerformBlock(loop: *anyopaque, mode: *const anyopaque, block: *anyopaque) void;
extern "c" fn CFRunLoopWakeUp(loop: *anyopaque) void;
extern "c" const kCFRunLoopCommonModes: *const anyopaque;

/// `arrange` on the next turn of the run loop. Not a block on the main
/// queue: a dialog opened by a frame it runs spins the run loop, and
/// the main queue, which brings UIKit's animations to their ends,
/// runs no other block until that one returns.
pub fn scheduleArrange(app: *App) void {
    if (app.arrange_scheduled) return;
    app.arrange_scheduled = true;
    var block = objc.Block(App, &.{}).init(app, arrangeLater);
    const loop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, @ptrCast(&block));
    CFRunLoopWakeUp(loop);
}

fn arrangeLater(app: *App) void {
    app.arrange_scheduled = false;
    arrange(app);
}

/// Makes the screen show the windows wanted, in the order they were
/// shown: the first is the UIWindow's root, each later one presented
/// full screen over the one before. One present or dismiss runs at a
/// time, never during another transition (UIKit queues or refuses
/// those); each one's end arranges again. A dialog presented over the
/// windows stays: what's under it changes once it is answered.
pub fn arrange(app: *App) void {
    // Called again by a frame UIKit ran inside: once more after this.
    if (app.arranging) {
        app.arrange_again = true;
        return;
    }
    app.arranging = true;
    defer app.arranging = false;
    var passes: u32 = 0;
    while (passes < 8) : (passes += 1) {
        app.arrange_again = false;
        if (!arrangeStep(app) and !app.arrange_again) break;
    }
    if (app.arrange_again) scheduleArrange(app);
    markShown(app);
    if (!app.transitioning) app.refocus();
}

/// One change toward the windows wanted; true if the next can follow
/// at once (the root changed).
fn arrangeStep(app: *App) bool {
    if (app.transitioning or app.awaiting) return false;
    const win = app.uiwindow orelse return false;
    const root = objc.msg(?objc.Object, win, "rootViewController", .{}) orelse return false;
    if (awaitTransition(app, root)) return false;
    const want_root = if (nth(app, 0)) |w| w.controller.? else app.placeholder.?;
    if (root != want_root) {
        // What the old root presents goes first, all at once; then the
        // root is swapped (a window it presented can become it).
        if (objc.msg(?objc.Object, root, "presentedViewController", .{})) |above| {
            if (!owned(above)) return false;
            dismiss(app, root, false);
            return false;
        }
        objc.msg(void, win, "setRootViewController:", .{want_root});
        app.tries = 0;
        return true;
    }
    var vc = root;
    var i: usize = 1;
    while (objc.msg(?objc.Object, vc, "presentedViewController", .{})) |next| : (i += 1) {
        const want = nth(app, i);
        if (want != null and want.?.controller.? == next) {
            vc = next;
            continue;
        }
        // A window that must go (and every one over it), unless a
        // dialog is up there: then once it is answered.
        if (owned(next)) dismiss(app, vc, true);
        return false;
    }
    if (nth(app, i)) |w| present(app, w.controller.?, vc) else app.tries = 0;
    return false;
}

/// The `i`th window from the bottom of those wanted on screen.
pub fn nth(app: *App, i: usize) ?*Window {
    var last: ?*Window = null;
    for (0..i + 1) |_| {
        var best: ?*Window = null;
        for (app.windows.items) |w| {
            if (!w.wanted or w.closed or w.controller == null or w.own_scene) continue;
            if (last) |l| if (w.order <= l.order) continue;
            if (best == null or w.order < best.?.order) best = w;
        }
        last = best orelse return null;
    }
    return last;
}

/// Whether `vc` and every controller presented over it are windows'
/// (open or closed), none a dialog's.
fn owned(vc: objc.Object) bool {
    const cls = window_mod.controllerClass();
    var it: ?objc.Object = vc;
    while (it) |v| : (it = objc.msg(?objc.Object, v, "presentedViewController", .{})) {
        if (!objc.msg(objc.BOOL, v, "isKindOfClass:", .{cls})) return false;
    }
    return true;
}

/// A controller presented or dismissed now: UIKit queues a present or
/// dismiss asked of it (or of one under it) until that ends.
pub fn moving(vc: objc.Object) bool {
    return objc.msg(?objc.Object, vc, "transitionCoordinator", .{}) != null or
        objc.msg(objc.BOOL, vc, "isBeingPresented", .{}) or
        objc.msg(objc.BOOL, vc, "isBeingDismissed", .{});
}

/// A transition running in the chain from `root`: arranges again once
/// it ends, and true.
fn awaitTransition(app: *App, root: objc.Object) bool {
    var it: ?objc.Object = root;
    while (it) |v| : (it = objc.msg(?objc.Object, v, "presentedViewController", .{})) {
        if (!moving(v)) continue;
        if (objc.msg(?objc.Object, v, "transitionCoordinator", .{})) |c| {
            app.awaiting = true;
            var done = objc.Block(App, &.{?objc.Object}).init(app, transitionEnded);
            _ = objc.msg(objc.BOOL, c, "animateAlongsideTransition:completion:", .{ @as(?*anyopaque, null), @as(*anyopaque, @ptrCast(&done)) });
        } else tryLater(app, 50); // a transition ending, its coordinator gone
        return true;
    }
    return false;
}

// Each end arranges on the next turn, not inside UIKit's own ending
// of the transition (where a present would be queued again).
fn transitionEnded(app: *App, _: ?objc.Object) void {
    app.awaiting = false;
    scheduleArrange(app);
}

fn transitionDone(app: *App) void {
    app.transitioning = false;
    scheduleArrange(app);
}

fn triedAgain(ptr: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ptr));
    app.awaiting = false;
    scheduleArrange(app);
}

/// Arranges again in `ms`, a few times in a row at most: then waits
/// for the next change (a window shown or closed, a dialog answered).
fn tryLater(app: *App, ms: u64) void {
    if (app.tries == 20) {
        std.log.warn("nanoui: UIKit won't change the windows on screen; waiting for the next change", .{});
        app.tries = 0;
        return;
    }
    app.tries += 1;
    app.awaiting = true;
    objc.dispatchAfter(ms * std.time.ns_per_ms, app, triedAgain);
}

/// Presents `vc` over `from`; its end arranges again.
fn present(app: *App, vc: objc.Object, from: objc.Object) void {
    app.transitioning = true;
    var done = objc.Block(App, &.{}).init(app, transitionDone);
    objc.msg(void, from, "presentViewController:animated:completion:", .{ vc, objc.YES, @as(*anyopaque, @ptrCast(&done)) });
    if (objc.msg(?objc.Object, from, "presentedViewController", .{}) == vc) {
        app.tries = 0;
    } else notTaken(app, from);
}

/// Dismisses what `from` presents, and everything over it.
fn dismiss(app: *App, from: objc.Object, animated: bool) void {
    app.transitioning = true;
    var done = objc.Block(App, &.{}).init(app, transitionDone);
    objc.msg(void, from, "dismissViewControllerAnimated:completion:", .{ animated, @as(*anyopaque, @ptrCast(&done)) });
    const above = objc.msg(?objc.Object, from, "presentedViewController", .{});
    if (above == null or objc.msg(objc.BOOL, above.?, "isBeingDismissed", .{})) {
        app.tries = 0;
    } else notTaken(app, from);
}

/// A present or dismiss UIKit didn't start: queued behind a transition
/// (its completion still comes), or refused (UIKit logged why).
fn notTaken(app: *App, from: objc.Object) void {
    if (moving(from)) return;
    app.transitioning = false;
    tryLater(app, 250);
}

/// Which windows the screen shows now: the root and those presented
/// over it, not on their way out.
pub fn markShown(app: *App) void {
    for (app.windows.items) |w| {
        if (!w.own_scene) w.shown = false;
    }
    const win = app.uiwindow orelse return;
    var it = objc.msg(?objc.Object, win, "rootViewController", .{});
    while (it) |v| : (it = objc.msg(?objc.Object, v, "presentedViewController", .{})) {
        if (objc.msg(objc.BOOL, v, "isBeingDismissed", .{})) break;
        for (app.windows.items) |w| if (w.controller == v) {
            w.shown = true;
        };
    }
}
