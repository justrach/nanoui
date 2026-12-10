//! AppKit NSWindowDelegate callbacks and borderless window subclass helpers.
const objc = @import("objc.zig");
const Lights = @import("window_lights.zig").Lights;

extern "c" fn CACurrentMediaTime() f64;

pub fn yes(_: objc.Object, _: objc.SEL) callconv(.c) bool {
    return true;
}

/// A borderless NSWindow can't become key or main unless its class says
/// so, and then it would take no keys.
pub const borderless_methods = [_]objc.Method{
    .{ .name = "canBecomeKeyWindow", .imp = &yes, .types = "B@:" },
    .{ .name = "canBecomeMainWindow", .imp = &yes, .types = "B@:" },
};

pub fn defineClass(comptime Window: type) objc.Class {
    const H = struct {
        fn occlusionChanged(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.surface) |s| s.occlusionChanged();
            if (objc.msg(objc.NSUInteger, w.nswindow, "occlusionState", .{}) & 2 == 0) w.app.wentAway();
        }

        fn screenChanged(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.surface) |s| s.screenChanged();
        }

        fn didResize(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.lights) |*l| l.place(w.nswindow);
            if (w.on_resize) |cb| cb.func(cb.ctx, w);
        }

        fn didMove(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.on_move) |cb| cb.func(cb.ctx, w);
        }

        fn willFullScreen(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.surface) |s| {
                s.updateGeometry();
                s.frame();
            }
        }

        fn fullScreenChanged(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.on_fullscreen) |cb| cb.func(cb.ctx, w);
            const w2 = objc.getZig(Window, self_obj) orelse return;
            if (w2.lights) |*l| l.place(w2.nswindow);
            if (w2.surface) |s| {
                s.updateGeometry();
                s.frame();
            }
        }

        fn keyChanged(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            if (w.lights) |*l| l.place(w.nswindow);
            if (w.title_bar == .popover and !w.isFocused()) {
                w.hide();
                w.resigned_at = CACurrentMediaTime();
            }
            if (w.on_key) |cb| cb.func(cb.ctx, w);
            const w2 = objc.getZig(Window, self_obj) orelse return;
            const s = w2.surface orelse return;
            const tok = s.token();
            @import("ui/surface_keys.zig").keyWindowChanged(s, w2.isFocused());
            if (!@import("ui/surface.zig").Surface.alive(tok)) return;
            if (s.visible()) s.requestFrame() else s.frame();
        }

        fn shouldClose(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) objc.BOOL {
            const w = objc.getZig(Window, self_obj) orelse return objc.YES;
            const ask = w.should_close orelse return objc.YES;
            return if (ask.func(ask.ctx, w)) objc.YES else objc.NO;
        }

        fn windowWillClose(self_obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const w = objc.getZig(Window, self_obj) orelse return;
            w.teardown();
        }
    };
    return objc.defineClass(.{
        .name = "NanoUIWindowDelegate",
        .protocols = &.{"NSWindowDelegate"},
        .methods = &.{
            .{ .name = "windowWillClose:", .imp = &H.windowWillClose, .types = "v@:@" },
            .{ .name = "windowDidChangeOcclusionState:", .imp = &H.occlusionChanged, .types = "v@:@" },
            .{ .name = "windowDidChangeScreen:", .imp = &H.screenChanged, .types = "v@:@" },
            .{ .name = "windowDidResize:", .imp = &H.didResize, .types = "v@:@" },
            .{ .name = "windowDidMove:", .imp = &H.didMove, .types = "v@:@" },
            .{ .name = "windowWillEnterFullScreen:", .imp = &H.willFullScreen, .types = "v@:@" },
            .{ .name = "windowDidEnterFullScreen:", .imp = &H.fullScreenChanged, .types = "v@:@" },
            .{ .name = "windowWillExitFullScreen:", .imp = &H.willFullScreen, .types = "v@:@" },
            .{ .name = "windowDidExitFullScreen:", .imp = &H.fullScreenChanged, .types = "v@:@" },
            .{ .name = "windowDidBecomeKey:", .imp = &H.keyChanged, .types = "v@:@" },
            .{ .name = "windowDidResignKey:", .imp = &H.keyChanged, .types = "v@:@" },
            .{ .name = "windowShouldClose:", .imp = &H.shouldClose, .types = "c@:@" },
            .{ .name = "lightsMoved:", .imp = &Lights.moved, .types = "v@:@" },
        },
    });
}
