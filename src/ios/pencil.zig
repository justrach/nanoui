//! An Apple Pencil on iPadOS. Its touches come with the fingers'
//! (`touch.zig` follows one as the pointer) and are read here into
//! `Input.pen` and the samples between frames: every coalesced sample
//! (240 a second), the system's predicted ones, and force or angles UIKit
//! estimated at first and sends again later (`touchesEstimatedPropertiesUpdated:`).
//! A Pencil that hovers (M2 iPad Pro and later) moves the pointer with no
//! press, through a `UIHoverGestureRecognizer`; its double-tap and squeeze
//! come from a `UIPencilInteraction`, with what the user chose for them in
//! Settings. Palm rejection is `touch.zig`'s: a finger that lands while the
//! Pencil is down is ignored, and the Pencil coming cancels the finger.
const std = @import("std");
const objc = @import("../objc.zig");
const types = @import("../ui/types.zig");
const pen = @import("../ui/pen.zig");
const pen_samples = @import("../ui/pen_samples.zig");
const Surface = @import("surface.zig").Surface;

extern "c" fn objc_getClass(name: [*:0]const u8) ?objc.Class;

/// `UITouchTypePencil`.
const touch_type_pencil: objc.NSInteger = 2;
/// `UITouchPhaseEnded`, `UITouchPhaseCancelled`.
const phase_ended: objc.NSInteger = 3;
const phase_cancelled: objc.NSInteger = 4;
/// `UIGestureRecognizerState`.
const began: objc.NSInteger = 1;
const changed: objc.NSInteger = 2;
/// `UIPencilInteractionPhase.ended`.
const squeeze_ended: objc.NSInteger = 2;

/// Nowhere: the pointer with no pen near and no finger down.
const away: types.Point = .{ .x = -1e6, .y = -1e6 };

/// What the surface's view carries for the Pencil.
pub const Attached = struct {
    hover: ?objc.Object = null,
    interaction: ?objc.Object = null,
};

pub const methods = [_]objc.Method{
    .{ .name = "touchesEstimatedPropertiesUpdated:", .imp = &estimatesUpdated, .types = "v@:@" },
    .{ .name = "nanouiPencilHover:", .imp = &hovered, .types = "v@:@" },
    // iPadOS 12.1 to 17.4; 17.5 calls the next one instead when it is there.
    .{ .name = "pencilInteractionDidTap:", .imp = &tappedOld, .types = "v@:@" },
    .{ .name = "pencilInteraction:didReceiveTap:", .imp = &tapped, .types = "v@:@@" },
    .{ .name = "pencilInteraction:didReceiveSqueeze:", .imp = &squeezed, .types = "v@:@@" },
};

pub fn isPencil(t: objc.Object) bool {
    return objc.msg(objc.NSInteger, t, "type", .{}) == touch_type_pencil;
}

/// The Pencil's touch among `touches` (an NSSet), if one is.
pub fn find(touches: objc.Object) ?objc.Object {
    const all = objc.msg(objc.Object, touches, "allObjects", .{});
    const n = objc.msg(objc.NSUInteger, all, "count", .{});
    var i: objc.NSUInteger = 0;
    while (i < n) : (i += 1) {
        const t = objc.msg(objc.Object, all, "objectAtIndex:", .{i});
        if (isPencil(t)) return t;
    }
    return null;
}

fn responds(obj: anytype, name: [:0]const u8) bool {
    return objc.msg(objc.BOOL, obj, "respondsToSelector:", .{objc.sel(name)});
}

/// The Pencil Pro's barrel roll (iPadOS 17.5), 0 elsewhere.
fn roll(obj: objc.Object) f64 {
    return if (responds(obj, "rollAngle")) objc.msg(objc.CGFloat, obj, "rollAngle", .{}) else 0;
}

fn point(p: objc.CGPoint) types.Point {
    return .{ .x = @floatCast(p.x), .y = @floatCast(p.y) };
}

/// One of the Pencil's touches (the touch itself, a coalesced or a
/// predicted one) as a sample, where the view has it.
fn sampleOf(view: objc.Object, t: objc.Object) pen_samples.Sample {
    const phase = objc.msg(objc.NSInteger, t, "phase", .{});
    const contact = phase != phase_ended and phase != phase_cancelled;
    var estimate: u32 = 0;
    if (objc.msg(objc.NSUInteger, t, "estimatedPropertiesExpectingUpdates", .{}) != 0) {
        if (objc.msg(?objc.Object, t, "estimationUpdateIndex", .{})) |n|
            estimate = objc.msg(u32, n, "unsignedIntValue", .{}) +% 1;
    }
    return .{
        .at = point(objc.msg(objc.CGPoint, t, "preciseLocationInView:", .{view})),
        .pen = pen.fromUIKit(
            objc.msg(objc.CGFloat, t, "force", .{}),
            objc.msg(objc.CGFloat, t, "maximumPossibleForce", .{}),
            objc.msg(objc.CGFloat, t, "altitudeAngle", .{}),
            objc.msg(objc.CGFloat, t, "azimuthAngleInView:", .{view}),
            roll(t),
            contact,
            0,
        ),
        .time = objc.msg(f64, t, "timestamp", .{}),
        .estimate = estimate,
    };
}

/// Reads the Pencil's touch `t` of `event` into the input: its coalesced
/// samples, its predicted ones and `Input.pen`. Returns where it is now.
pub fn record(s: *Surface, t: objc.Object, event: ?objc.Object) types.Point {
    const in = &s.ctx.input;
    const coalesced: ?objc.Object = if (event) |e| objc.msg(?objc.Object, e, "coalescedTouchesForTouch:", .{t}) else null;
    var n: objc.NSUInteger = if (coalesced) |list| objc.msg(objc.NSUInteger, list, "count", .{}) else 0;
    if (n == 0) {
        pen_samples.add(&in.pen_samples, sampleOf(s.uiview, t));
    } else {
        var i: objc.NSUInteger = 0;
        while (i < n) : (i += 1) pen_samples.add(&in.pen_samples, sampleOf(s.uiview, objc.msg(objc.Object, coalesced.?, "objectAtIndex:", .{i})));
    }
    in.pen_predicted.clear();
    if (event) |e| if (objc.msg(?objc.Object, e, "predictedTouchesForTouch:", .{t})) |list| {
        n = objc.msg(objc.NSUInteger, list, "count", .{});
        var i: objc.NSUInteger = 0;
        while (i < n) : (i += 1) in.pen_predicted.push(sampleOf(s.uiview, objc.msg(objc.Object, list, "objectAtIndex:", .{i})));
    };
    const now = sampleOf(s.uiview, t);
    in.pen = now.pen;
    in.pen_only_drawing = onlyDrawing();
    return now.at;
}

/// The user's "Only Draw with Apple Pencil" (iPadOS 14).
pub fn onlyDrawing() bool {
    const cls = objc_getClass("UIPencilInteraction") orelse return false;
    if (!responds(cls, "prefersPencilOnlyDrawing")) return false;
    return objc.msg(objc.BOOL, cls, "prefersPencilOnlyDrawing", .{});
}

/// UIKit has the real force or angles of samples it estimated.
fn estimatesUpdated(obj: objc.Object, _: objc.SEL, touches: objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    // The view had no samples of a touch that scrolls or stopped a fling.
    if (s.touch.pencil and (s.touch.scrolling or s.touch.stopper)) return;
    const all = objc.msg(objc.Object, touches, "allObjects", .{});
    const n = objc.msg(objc.NSUInteger, all, "count", .{});
    var any = false;
    var i: objc.NSUInteger = 0;
    while (i < n) : (i += 1) {
        const t = objc.msg(objc.Object, all, "objectAtIndex:", .{i});
        if (!isPencil(t)) continue;
        const index = objc.msg(?objc.Object, t, "estimationUpdateIndex", .{}) orelse continue;
        var sample = sampleOf(s.uiview, t);
        sample.estimate = objc.msg(u32, index, "unsignedIntValue", .{}) +% 1;
        s.ctx.input.pen_revised.push(sample);
        any = true;
    }
    if (any) s.requestFrame();
}

/// Adds the hover recognizer and the Pencil's interaction to the view.
pub fn attach(s: *Surface) Attached {
    var a: Attached = .{};
    s.ctx.input.pen_only_drawing = onlyDrawing();
    if (objc_getClass("UIHoverGestureRecognizer")) |cls| {
        const r = objc.msg(objc.Object, objc.msg(objc.Object, cls, "alloc", .{}), "initWithTarget:action:", .{ s.uiview, objc.sel("nanouiPencilHover:") });
        // Only the Pencil's hover: a trackpad's pointer is the touch code's.
        const kind = objc.msg(objc.Object, objc.class("NSNumber"), "numberWithInteger:", .{touch_type_pencil});
        objc.msg(void, r, "setAllowedTouchTypes:", .{objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{kind})});
        objc.msg(void, r, "setCancelsTouchesInView:", .{objc.NO});
        objc.msg(void, s.uiview, "addGestureRecognizer:", .{r});
        a.hover = r;
    }
    if (objc_getClass("UIPencilInteraction")) |cls| {
        const it = objc.msg(objc.Object, objc.msg(objc.Object, cls, "alloc", .{}), "init", .{});
        objc.msg(void, it, "setDelegate:", .{s.uiview});
        objc.msg(void, s.uiview, "addInteraction:", .{it});
        a.interaction = it;
    }
    return a;
}

pub fn detach(s: *Surface, a: *Attached) void {
    if (a.hover) |r| {
        objc.msg(void, s.uiview, "removeGestureRecognizer:", .{r});
        objc.release(r);
    }
    if (a.interaction) |it| {
        objc.msg(void, it, "setDelegate:", .{@as(?objc.Object, null)});
        objc.msg(void, s.uiview, "removeInteraction:", .{it});
        objc.release(it);
    }
    a.* = .{};
}

/// A hovering Pencil's pose, from a hover recognizer or a gesture's
/// `UIPencilHoverPose` (whose azimuth is already in the view).
fn hoverPen(obj: objc.Object, azimuth: f64) pen.Pen {
    const alt = if (responds(obj, "altitudeAngle")) objc.msg(objc.CGFloat, obj, "altitudeAngle", .{}) else std.math.pi / 2.0;
    return pen.fromUIKit(0, 0, alt, azimuth, roll(obj), false, objc.msg(objc.CGFloat, obj, "zOffset", .{}));
}

/// The Pencil came near, moved over the glass or went away.
fn hovered(obj: objc.Object, _: objc.SEL, r: objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    // Down, the touch is the pointer; and only a Pencil says how high it is.
    if (s.touch.finger != null or !responds(r, "zOffset")) return;
    const in = &s.ctx.input;
    const state = objc.msg(objc.NSInteger, r, "state", .{});
    if (state == began or state == changed) {
        const azimuth = if (responds(r, "azimuthAngleInView:")) objc.msg(objc.CGFloat, r, "azimuthAngleInView:", .{s.uiview}) else 0;
        const p = hoverPen(r, azimuth);
        const at = point(objc.msg(objc.CGPoint, r, "locationInView:", .{s.uiview}));
        in.mouse = at;
        in.pen = p;
        pen_samples.add(&in.pen_samples, .{ .at = at, .pen = p, .time = @import("../ui/cf.zig").CACurrentMediaTime() });
    } else {
        in.pen = null;
        in.mouse = away;
    }
    s.ctx.updateHot();
    s.frame();
}

fn gesture(s: *Surface, kind: @FieldType(pen_samples.Gesture, "kind"), preferred: [:0]const u8, hover_pose: ?objc.Object) void {
    const cls = objc_getClass("UIPencilInteraction") orelse return;
    const raw: objc.NSInteger = if (responds(cls, preferred)) objc.msg(objc.NSInteger, cls, preferred, .{}) else 0;
    var g: pen_samples.Gesture = .{ .kind = kind, .preferred = .fromUIKit(raw) };
    if (hover_pose) |hp| {
        g.at = point(objc.msg(objc.CGPoint, hp, "location", .{}));
        g.hover = hoverPen(hp, objc.msg(objc.CGFloat, hp, "azimuthAngle", .{}));
    }
    s.ctx.input.pen_gesture = g;
    s.frame();
}

fn pose(e: objc.Object) ?objc.Object {
    return if (responds(e, "hoverPose")) objc.msg(?objc.Object, e, "hoverPose", .{}) else null;
}

fn tappedOld(obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    gesture(s, .tap, "preferredTapAction", null);
}

fn tapped(obj: objc.Object, _: objc.SEL, _: objc.Object, tap: objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    gesture(s, .tap, "preferredTapAction", pose(tap));
}

/// A squeeze is a gesture when it is let go, as UIKit's own palettes take it.
fn squeezed(obj: objc.Object, _: objc.SEL, _: objc.Object, squeeze: objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    if (objc.msg(objc.NSInteger, squeeze, "phase", .{}) != squeeze_ended) return;
    gesture(s, .squeeze, "preferredSqueezeAction", pose(squeeze));
}
