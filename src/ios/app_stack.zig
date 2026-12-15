//! Window stacking on iOS: which screens the UIWindow shows, and the
//! present / dismiss that get them there. `App` in `app.zig` owns the
//! lifecycle; this file is the stack so `app.zig` stays under 600 lines
//! and `zig build new-feature` can still stub methods onto it.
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
pub fn scheduleArrange(self: *App) void {
    if (self.arrange_scheduled) return;
    self.arrange_scheduled = true;
    var block = objc.Block(App, &.{}).init(self, arrangeLater);
    const loop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, @ptrCast(&block));
    CFRunLoopWakeUp(loop);
}

fn arrangeLater(self: *App) void {
    self.arrange_scheduled = false;
    arrange(self);
}

/// Makes the screen show the windows wanted, in the order they were
/// shown: the first is the UIWindow's root, each later one presented
/// full screen over the one before. One present or dismiss runs at a
/// time, never during another transition (UIKit queues or refuses
/// those); each one's end arranges again. A dialog presented over the
/// windows stays: what's under it changes once it is answered.
pub fn arrange(self: *App) void {
    // Called again by a frame UIKit ran inside: once more after this.
    if (self.arranging) {
        self.arrange_again = true;
        return;
    }
    self.arranging = true;
    defer self.arranging = false;
    var passes: u32 = 0;
    while (passes < 8) : (passes += 1) {
        self.arrange_again = false;
        if (!arrangeStep(self) and !self.arrange_again) break;
    }
    if (self.arrange_again) scheduleArrange(self);
    markShown(self);
    if (!self.transitioning) self.refocus();
}

/// One change toward the windows wanted; true if the next can follow
/// at once (the root changed).
fn arrangeStep(self: *App) bool {
    if (self.transitioning or self.awaiting) return false;
    const win = self.uiwindow orelse return false;
    const root = objc.msg(?objc.Object, win, "rootViewController", .{}) orelse return false;
    if (awaitTransition(self, root)) return false;
    const want_root = if (nth(self, 0)) |w| w.controller.? else self.placeholder.?;
    if (root != want_root) {
        // What the old root presents goes first, all at once; then the
        // root is swapped (a window it presented can become it).
        if (objc.msg(?objc.Object, root, "presentedViewController", .{})) |above| {
            if (!owned(above)) return false;
            dismiss(self, root, false);
            return false;
        }
        objc.msg(void, win, "setRootViewController:", .{want_root});
        self.tries = 0;
        return true;
    }
    var vc = root;
    var i: usize = 1;
    while (objc.msg(?objc.Object, vc, "presentedViewController", .{})) |next| : (i += 1) {
        const want = nth(self, i);
        if (want != null and want.?.controller.? == next) {
            vc = next;
            continue;
        }
        // A window that must go (and every one over it), unless a
        // dialog is up there: then once it is answered.
        if (owned(next)) dismiss(self, vc, true);
        return false;
    }
    if (nth(self, i)) |w| present(self, w.controller.?, vc) else self.tries = 0;
    return false;
}

/// The `i`th window from the bottom of those wanted on screen.
pub fn nth(self: *App, i: usize) ?*Window {
    var last: ?*Window = null;
    for (0..i + 1) |_| {
        var best: ?*Window = null;
        for (self.windows.items) |w| {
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
fn awaitTransition(self: *App, root: objc.Object) bool {
    var it: ?objc.Object = root;
    while (it) |v| : (it = objc.msg(?objc.Object, v, "presentedViewController", .{})) {
        if (!moving(v)) continue;
        if (objc.msg(?objc.Object, v, "transitionCoordinator", .{})) |c| {
            self.awaiting = true;
            var done = objc.Block(App, &.{?objc.Object}).init(self, transitionEnded);
            _ = objc.msg(objc.BOOL, c, "animateAlongsideTransition:completion:", .{ @as(?*anyopaque, null), @as(*anyopaque, @ptrCast(&done)) });
        } else tryLater(self, 50); // a transition ending, its coordinator gone
        return true;
    }
    return false;
}

// Each end arranges on the next turn, not inside UIKit's own ending
// of the transition (where a present would be queued again).
fn transitionEnded(self: *App, _: ?objc.Object) void {
    self.awaiting = false;
    scheduleArrange(self);
}

fn transitionDone(self: *App) void {
    self.transitioning = false;
    scheduleArrange(self);
}

fn triedAgain(ptr: ?*anyopaque) callconv(.c) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.awaiting = false;
    scheduleArrange(self);
}

/// Arranges again in `ms`, a few times in a row at most: then waits
/// for the next change (a window shown or closed, a dialog answered).
fn tryLater(self: *App, ms: u64) void {
    if (self.tries == 20) {
        std.log.warn("nanoui: UIKit won't change the windows on screen; waiting for the next change", .{});
        self.tries = 0;
        return;
    }
    self.tries += 1;
    self.awaiting = true;
    objc.dispatchAfter(ms * std.time.ns_per_ms, self, triedAgain);
}

/// Presents `vc` over `from`; its end arranges again.
fn present(self: *App, vc: objc.Object, from: objc.Object) void {
    self.transitioning = true;
    var done = objc.Block(App, &.{}).init(self, transitionDone);
    objc.msg(void, from, "presentViewController:animated:completion:", .{ vc, objc.YES, @as(*anyopaque, @ptrCast(&done)) });
    if (objc.msg(?objc.Object, from, "presentedViewController", .{}) == vc) {
        self.tries = 0;
    } else notTaken(self, from);
}

/// Dismisses what `from` presents, and everything over it.
fn dismiss(self: *App, from: objc.Object, animated: bool) void {
    self.transitioning = true;
    var done = objc.Block(App, &.{}).init(self, transitionDone);
    objc.msg(void, from, "dismissViewControllerAnimated:completion:", .{ animated, @as(*anyopaque, @ptrCast(&done)) });
    const above = objc.msg(?objc.Object, from, "presentedViewController", .{});
    if (above == null or objc.msg(objc.BOOL, above.?, "isBeingDismissed", .{})) {
        self.tries = 0;
    } else notTaken(self, from);
}

/// A present or dismiss UIKit didn't start: queued behind a transition
/// (its completion still comes), or refused (UIKit logged why).
fn notTaken(self: *App, from: objc.Object) void {
    if (moving(from)) return;
    self.transitioning = false;
    tryLater(self, 250);
}

/// Which windows the screen shows now: the root and those presented
/// over it, not on their way out.
pub fn markShown(self: *App) void {
    for (self.windows.items) |w| {
        if (!w.own_scene) w.shown = false;
    }
    const win = self.uiwindow orelse return;
    var it = objc.msg(?objc.Object, win, "rootViewController", .{});
    while (it) |v| : (it = objc.msg(?objc.Object, v, "presentedViewController", .{})) {
        if (objc.msg(objc.BOOL, v, "isBeingDismissed", .{})) break;
        for (self.windows.items) |w| if (w.controller == v) {
            w.shown = true;
        };
    }
}
