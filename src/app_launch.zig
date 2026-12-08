//! AppKit's launch, finished once. `[NSApp run]` finishes it and the
//! delegate's `applicationDidFinishLaunching:` brings the app forward. A
//! dialog shown before `App.run` (a startup alert) would come up in an app
//! that never finished launching, so never active: the alert isn't key and
//! Return goes to the app that was in front. `ensureLaunched` finishes the
//! launch first. Its work is done once either way: `[NSApp run]` sends
//! `finishLaunching` again later, though AppKit tells the delegate once
//! (`tests_app_launch.zig`).
const std = @import("std");
const objc = @import("objc.zig");
const App = @import("app.zig").App;

extern "c" fn objc_lookUpClass(name: [*:0]const u8) ?objc.Class;

pub const State = struct {
    /// `finishLaunching` was sent: early (`ensureLaunched`), or by `[NSApp run]`.
    finished: bool = false,
    /// The launch's work (`decide`) was done.
    handled: bool = false,
    /// How many times AppKit sent `applicationDidFinishLaunching:`.
    notices: u32 = 0,
};

/// What the launch does for an app.
pub const Step = enum {
    /// Nothing more: it was done already.
    again,
    /// Nothing: a hidden run, a menu bar app, or a quiet restart.
    stay,
    /// The app comes forward.
    activate,
};

/// Decides, once per app, what its launch does; later calls answer `.again`.
pub fn decide(app: *App) Step {
    app.launch.finished = true;
    if (app.launch.handled) return .again;
    app.launch.handled = true;
    if (app.flags.hidden) return .stay;
    // A menu bar app (launched at login, say) takes no focus until it
    // shows a window with `Window.focus`.
    if (app.options.activation == .accessory) return .stay;
    // Opened quietly by an update's restart: launching takes no focus,
    // and windows made from now on come forward as usual.
    if (app.quiet) {
        app.quiet = false;
        return .stay;
    }
    return .activate;
}

fn activate(nsapp: objc.Object) void {
    objc.msg(void, nsapp, "activateIgnoringOtherApps:", .{objc.YES});
}

/// The delegate's `applicationDidFinishLaunching:`.
pub fn didFinishLaunching(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
    const app = objc.getZig(App, self_obj) orelse return activate(nsapp);
    app.launch.notices += 1;
    if (decide(app) == .activate) activate(nsapp);
}

/// Finishes AppKit's launch now if `App.run` hasn't yet: dialogs call it,
/// so one shown before `run` comes up in an active app, key, as it would
/// once running (not when hidden, a menu bar app, or a quiet restart).
/// Does nothing once launched, while the loop runs, or without an `App`.
pub fn ensureLaunched() void {
    const nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
    const delegate = objc.msg(?objc.Object, nsapp, "delegate", .{}) orelse return;
    const cls = objc_lookUpClass("NanoUIAppDelegate") orelse return;
    if (!objc.msg(objc.BOOL, delegate, "isKindOfClass:", .{cls})) return;
    const app = objc.getZig(App, delegate) orelse return;
    if (app.launch.finished or app.running) return;
    app.launch.finished = true;
    objc.msg(void, nsapp, "finishLaunching", .{});
    // AppKit completes the launch, and tells the delegate, when it next
    // looks for an event: look now, taking none, in a mode where no
    // main-queue block runs. The app then comes forward as in `run`,
    // before the dialog's window is made.
    const past = objc.msg(objc.Object, objc.class("NSDate"), "distantPast", .{});
    _ = objc.msg(?objc.Object, nsapp, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ any_event, past, objc.nsString("NSModalPanelRunLoopMode"), objc.NO });
    // Should it not have told the delegate yet, the work is done here.
    if (decide(app) == .activate) activate(nsapp);
}

/// NSEventMaskAny.
const any_event: u64 = std.math.maxInt(u64);
