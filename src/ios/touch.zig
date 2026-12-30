//! Touches as the pointer: one finger presses, drags and releases, as a
//! mouse button would, and leaves no hover behind. A finger that moves
//! past `slop` over something that scrolls (vertically or horizontally)
//! scrolls it instead, and the press it began is canceled; let go moving,
//! it keeps going and slows as iOS's scroll views do (a fling), until a
//! touch stops it or it meets an end. Held past an end, it rubber-bands
//! and springs back when let go. A second finger makes a pinch: the press
//! is canceled, and the fingers' spread and movement come as `input.zoom`
//! and `input.pan`, and how far they turn as `input.rotation`. An Apple
//! Pencil is followed the same way (`pencil.zig` reads its force, tilt
//! and samples), with two differences: pressed on a box that takes the pen
//! (`ui.penDraws`) it drags there and never scrolls, even when it lands on
//! something still moving, and it rejects the palm: a finger down when it
//! lands is cancelled, and fingers that land while it is down are ignored.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("../ui/cf.zig");
const types = @import("../ui/types.zig");
const two_fingers = @import("../ui/two_fingers.zig");
const scroll_x = @import("../ui/scroll_x.zig");
const swipe = @import("../ui/swipe.zig");
const Surface = @import("surface.zig").Surface;
const keys = @import("keys.zig");
const selecting = @import("selecting.zig");
const tap_menu = @import("../ui/tap_menu.zig");
const drag_payload = @import("../ui/drag_payload.zig");
const SelectionChange = @import("textinput.zig").SelectionChange;
const pencil = @import("pencil.zig");
const pen_samples = @import("../ui/pen_samples.zig");

const Axis = scroll_x.Axis;
const min_speed = scroll_x.min_fling_speed;

/// Nowhere: the pointer between touches.
const away: types.Point = .{ .x = -1e6, .y = -1e6 };

pub const State = struct {
    /// The finger followed (the first down), or the Pencil.
    finger: ?objc.Object = null,
    /// `finger` is the Pencil.
    pencil: bool = false,
    /// The Pencil pressed a box that takes the pen: it drags, never scrolls.
    pen_drag: bool = false,
    /// The second finger down, pinching with the first; a third is ignored.
    second: ?objc.Object = null,
    /// The pinch's last spread and middle.
    spread: f32 = 0,
    /// The direction between the pinch's fingers, last seen.
    angle: f32 = 0,
    middle: types.Point = .{},
    start: types.Point = .{},
    last: types.Point = .{},
    tap_distance: f32 = 0,
    last_time: f64 = 0,
    scrolling: bool = false,
    /// Scrolling a box that scrolls itself (`scroll_x.wheelerAt`), by
    /// wheel deltas, as a text view scrolls under the finger.
    wheel: bool = false,
    wheel_owner: ?u64 = null,
    swipe_owner: ?u64 = null,
    /// Landed on a text page itself: its press waits to be a tap or a hold,
    /// so a finger that scrolls neither moves the caret nor starts editing.
    deferred: bool = false,
    axis: Axis = .y,
    /// The finger's speed along `axis`, points per second, smoothed.
    velocity: f32 = 0,
    /// The touch stopped a fling: it presses nothing.
    stopper: bool = false,
    /// A fling: its speed, axis, where it scrolls, and its last step.
    fling: f32 = 0,
    fling_axis: Axis = .y,
    fling_at: types.Point = .{},
    fling_time: f64 = 0,
    fling_offset: ?f32 = null,
    /// The fling scrolls a wheel box: it runs down with no offset to read.
    fling_wheel: bool = false,

    pub fn flinging(st: State) bool {
        return st.fling != 0;
    }

    pub fn stop(st: *State) void {
        st.fling = 0;
        st.fling_offset = null;
    }
};

pub const methods = [_]objc.Method{
    .{ .name = "touchesBegan:withEvent:", .imp = &began, .types = "v@:@@" },
    .{ .name = "touchesMoved:withEvent:", .imp = &moved, .types = "v@:@@" },
    .{ .name = "touchesEnded:withEvent:", .imp = &ended, .types = "v@:@@" },
    .{ .name = "touchesCancelled:withEvent:", .imp = &cancelled, .types = "v@:@@" },
};

/// The followed finger among `touches` (an NSSet), if it is there.
fn followed(s: *Surface, touches: objc.Object) ?objc.Object {
    const f = s.touch.finger orelse return null;
    return if (objc.msg(objc.BOOL, touches, "containsObject:", .{f})) f else null;
}

fn location(s: *Surface, t: objc.Object) types.Point {
    const p = objc.msg(objc.CGPoint, t, "locationInView:", .{s.uiview});
    return .{ .x = @floatCast(p.x), .y = @floatCast(p.y) };
}

/// Scrolls the box under `at` along `axis` by `delta` points, the finger's way.
fn scrollBy(s: *Surface, at: types.Point, axis: Axis, delta: f32) void {
    scroll_x.applyTouchDelta(&s.ctx, at, axis, delta);
    s.ctx.input.mouse = away;
}

/// Scrolls the wheel box under `at` by `delta` points, the finger's way, as
/// the wheel would: the box reads `input.scroll` in the next frame, with the
/// pointer over it and no button down.
fn wheelBy(s: *Surface, at: types.Point, delta: f32) void {
    s.ctx.input.mouse = at;
    s.ctx.updateHot();
    s.ctx.input.scroll.y += delta;
}

/// The keys held with the touch (a hardware keyboard's Shift, Command).
fn modifiers(s: *Surface, event: ?objc.Object) void {
    const e = event orelse return;
    keys.setModifiers(s, objc.msg(objc.NSInteger, e, "modifierFlags", .{}));
}

/// The finger is up: no hover stays where it was.
fn lift(s: *Surface) void {
    s.ctx.input.mouse = away;
    s.ctx.input.pen = null;
    s.ctx.updateHot();
    s.frame();
}

fn pointerSelection(s: *Surface) ?SelectionChange {
    const c = &s.ctx;
    const field = c.focused_text orelse return null;
    const dragging = if (c.edits.get(field.id)) |edit| edit.selecting else false;
    if (c.hot != field.id and !dragging) return null;
    return SelectionChange.begin(s);
}

fn began(obj: objc.Object, _: objc.SEL, touches: objc.Object, event: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    @import("scenes.zig").noteActive(s.window);
    modifiers(s, event);
    const st = &s.touch;
    const pen_touch = pencil.find(touches);
    if (st.finger) |first| {
        // Fingers while the Pencil is down are a palm; the Pencil coming
        // after a finger takes over from it.
        if (st.pencil) return;
        if (pen_touch == null) {
            if (st.second == null) pinchStart(s, first, other(touches, first) orelse return);
            return;
        }
        dropFinger(s);
        if (s.dead) return;
    }
    const all = objc.msg(objc.Object, touches, "allObjects", .{});
    const t = pen_touch orelse objc.msg(objc.Object, all, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const p = if (pen_touch != null) pencil.record(s, t, event) else location(s, t);
    if (pen_touch == null) {
        s.ctx.input.pen = null;
        // A finger reads the setting too: it may change while the app runs.
        s.ctx.input.pen_only_drawing = pencil.onlyDrawing();
    }
    // A touch on a fling stops it, as on iOS, and presses nothing; but the
    // Pencil on a canvas draws, whatever was still moving.
    const stopper = st.flinging() and !(pen_touch != null and pen_samples.lands(&s.ctx, p));
    st.* = .{ .finger = t, .pencil = pen_touch != null, .start = p, .last = p, .last_time = cf.CACurrentMediaTime(), .stopper = stopper };
    if (st.stopper) return;
    if (pen_touch == null and objc.msg(objc.NSUInteger, all, "count", .{}) > 1)
        return pinchStart(s, t, objc.msg(objc.Object, all, "objectAtIndex:", .{@as(objc.NSUInteger, 1)}));
    // On the selection a finger presses nothing, so the selection stays: its
    // tap shows the menu, and holding still selects a word as anywhere.
    st.wheel_owner = scroll_x.wheelerAt(&s.ctx, p);
    const keep = selecting.landed(s, p);
    if (selecting.takeHandle(s, p)) return;
    selecting.pressed(s);
    st.wheel_owner = scroll_x.wheelerAt(&s.ctx, p);
    if (keep) return;
    s.ctx.input.mouse = p;
    s.ctx.updateHot();
    s.ctx.input.click_count = @intCast(@max(1, objc.msg(objc.NSUInteger, t, "tapCount", .{})));
    st.pen_drag = st.pencil and pen_samples.overCanvas(&s.ctx);
    if (!st.pen_drag and scroll_x.wheelOnTop(&s.ctx, p) and objc.msg(objc.NSUInteger, all, "count", .{}) == 1) {
        st.deferred = true;
        st.swipe_owner = swipe.ownerAt(&s.ctx, p);
        return;
    }
    const change = pointerSelection(s);
    defer if (change) |f| f.end(s);
    if (s.dead) return;
    s.ctx.pointerDown();
    s.frame();
}

/// The press a finger on a text page held back (`State.deferred`), made now:
/// it is a tap or a hold after all.
pub fn pressDeferred(s: *Surface) bool {
    const st = &s.touch;
    if (!st.deferred) return true;
    st.deferred = false;
    if (!scroll_x.wheelOnTop(&s.ctx, st.start) or !scroll_x.sameWheeler(&s.ctx, st.start, st.wheel_owner)) return false;
    s.ctx.input.mouse = st.start;
    s.ctx.updateHot();
    const change = pointerSelection(s);
    defer if (change) |f| f.end(s);
    if (s.dead) return false;
    s.ctx.pointerDown();
    s.frame();
    return !s.dead;
}

/// A touch of `touches` other than `t`.
fn other(touches: objc.Object, t: objc.Object) ?objc.Object {
    const all = objc.msg(objc.Object, touches, "allObjects", .{});
    const n = objc.msg(objc.NSUInteger, all, "count", .{});
    var i: objc.NSUInteger = 0;
    while (i < n) : (i += 1) {
        const o = objc.msg(objc.Object, all, "objectAtIndex:", .{i});
        if (o != t) return o;
    }
    return null;
}

/// A second finger came: what the first pressed or scrolled is let go.
fn pinchStart(s: *Surface, first: objc.Object, second: objc.Object) void {
    const st = &s.touch;
    const a = location(s, first);
    const b = location(s, second);
    const carried = s.selecting.carry;
    selecting.cancelled(s);
    drag_payload.cancelTouchGrip(&s.ctx);
    if (st.deferred) {
        st.deferred = false;
    } else if (!st.scrolling and !st.stopper and s.ctx.input.down) {
        s.ctx.input.mouse = away;
        s.ctx.updateHot();
        if (carried) s.ctx.input.down = false else s.ctx.pointerUp();
        s.frame();
    }
    st.second = second;
    st.scrolling = false;
    s.ctx.scroll_holding = false;
    st.stopper = true;
    st.spread = two_fingers.spread(a, b);
    st.angle = two_fingers.angle(a, b);
    st.middle = .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

/// The fingers moved: by how much they spread, about their middle.
fn pinchMove(s: *Surface, first: objc.Object, second: objc.Object) void {
    const st = &s.touch;
    const a = location(s, first);
    const b = location(s, second);
    const d = two_fingers.spread(a, b);
    const g = two_fingers.angle(a, b);
    const m: types.Point = .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
    const in = &s.ctx.input;
    in.mouse = m;
    in.zoom = if (st.spread > 1 and d > 1) d / st.spread else 1;
    in.pan = .{ .x = m.x - st.middle.x, .y = m.y - st.middle.y };
    in.rotation = two_fingers.turn(st.angle, g, @min(st.spread, d));
    st.spread = d;
    st.angle = g;
    st.middle = m;
    s.frame();
    s.ctx.input.mouse = away;
}

/// One of the pinch's fingers went: the other presses nothing until it goes.
fn pinchEnd(s: *Surface, left: objc.Object) void {
    const st = &s.touch;
    const p = location(s, left);
    st.finger = left;
    st.second = null;
    st.start = p;
    st.last = p;
    st.last_time = cf.CACurrentMediaTime();
}

fn moved(obj: objc.Object, _: objc.SEL, touches: objc.Object, event: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    modifiers(s, event);
    const st = &s.touch;
    if (st.second) |second| return pinchMove(s, st.finger.?, second);
    const t = followed(s, touches) orelse return;
    const p = if (st.pencil) pencil.record(s, t, event) else location(s, t);
    const now = cf.CACurrentMediaTime();
    const dt: f32 = @floatCast(now - st.last_time);
    st.tap_distance = @max(st.tap_distance, tap_menu.distance(st.start, p));
    const step_x = p.x - st.last.x;
    const step_y = p.y - st.last.y;
    st.last = p;
    st.last_time = now;
    if (selecting.moved(s, p)) return;
    var delta: f32 = if (st.axis == .x) step_x else step_y;
    const over_wheel = !st.scrolling and !st.stopper and !st.pen_drag and
        scroll_x.sameWheeler(&s.ctx, st.start, st.wheel_owner);
    const on_handle = drag_payload.touchGripActive(&s.ctx);
    if (!st.scrolling and !s.selecting.held and !on_handle and !st.pen_drag) {
        const ty = p.y - st.start.y;
        const tx = p.x - st.start.x;
        const wheel_axis: ?Axis = if (over_wheel and @abs(ty) > scroll_x.touch_slop and @abs(ty) >= @abs(tx)) .y else null;
        const ordinary = scroll_x.pickTouchAxis(&s.ctx, st.start, tx, ty);
        if (ordinary orelse wheel_axis) |axis| {
            st.scrolling = true;
            st.wheel = ordinary == null;
            st.axis = axis;
            st.velocity = 0;
            // The press becomes a scroll: released away from what it pressed.
            if (st.deferred) {
                st.deferred = false;
            } else if (!st.stopper and s.ctx.input.down) {
                s.ctx.input.mouse = away;
                s.ctx.updateHot();
                s.ctx.pointerUp();
            }
            delta = scroll_x.scrollStartDelta(if (axis == .x) tx else ty);
        }
    }
    if (st.scrolling) {
        // What the Pencil scrolls with is no stroke.
        if (st.pencil) s.ctx.input.dropPenPath();
        if (st.wheel and !scroll_x.sameWheeler(&s.ctx, st.start, st.wheel_owner)) return;
        if (dt > 0) {
            const step = if (st.axis == .x) step_x else step_y;
            st.velocity = 0.8 * (step / dt) + 0.2 * st.velocity;
        }
        // Held: past an end a vertical box rubber-bands (and can be pulled to refresh).
        s.ctx.scroll_holding = (st.axis == .y) and !st.wheel;
        if (st.wheel) wheelBy(s, st.start, delta) else scrollBy(s, st.start, st.axis, delta);
        s.frame();
    } else if (st.deferred or (over_wheel and @max(@abs(p.x - st.start.x), @abs(p.y - st.start.y)) <= scroll_x.touch_slop)) {
        // Still deciding between a scroll and a tap: no drag yet. Sideways
        // over a text page, nothing: selecting takes a hold.
    } else if (!st.stopper) {
        // A drag: a slider's thumb, a selection.
        const change = pointerSelection(s);
        defer if (change) |f| f.end(s);
        if (s.dead) return;
        s.ctx.input.mouse = p;
        s.ctx.updateHot();
        s.frame();
    }
}

fn ended(obj: objc.Object, _: objc.SEL, touches: objc.Object, event: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    modifiers(s, event);
    const st = &s.touch;
    if (st.second) |second| {
        const first = st.finger.?;
        const first_up = objc.msg(objc.BOOL, touches, "containsObject:", .{first});
        const second_up = objc.msg(objc.BOOL, touches, "containsObject:", .{second});
        if (first_up and second_up) {
            st.* = .{};
            return lift(s);
        }
        if (first_up) return pinchEnd(s, second);
        if (second_up) return pinchEnd(s, first);
        return;
    }
    const t = followed(s, touches) orelse return;
    st.finger = null;
    const point = if (st.pencil) pencil.record(s, t, event) else location(s, t);
    const went = @max(st.tap_distance, tap_menu.distance(st.start, point));
    const carried = s.selecting.carry;
    if (carried) {
        s.ctx.input.mouse = point;
        s.ctx.updateHot();
    }
    if (selecting.released(s)) {
        s.frame();
        if (s.dead) return;
        lift(s);
        if (!s.dead and !carried) selecting.handleSettled(s, went);
        return;
    }
    if (st.scrolling) {
        st.scrolling = false;
        s.ctx.scroll_holding = false;
        if (st.pencil) {
            s.ctx.input.dropPenPath();
            s.ctx.input.pen = null;
        }
        s.requestFrame();
        // Let go moving: a fling. Held still first: none.
        const recent = cf.CACurrentMediaTime() - st.last_time < 0.08;
        if (recent and @abs(st.velocity) > 3 * min_speed) {
            st.fling = st.velocity;
            st.fling_axis = st.axis;
            st.fling_wheel = st.wheel;
            st.fling_at = st.start;
            st.fling_time = cf.CACurrentMediaTime();
            st.fling_offset = null;
            s.requestFrame();
        }
        // A wheel box was scrolled from under the finger: no hover stays.
        if (st.wheel and st.fling == 0) lift(s);
        return;
    }
    if (st.stopper) {
        // Nor does the Pencil's path to here begin the next stroke.
        if (st.pencil) {
            s.ctx.input.dropPenPath();
            lift(s);
        }
        return;
    }
    // A tap on a text page: its press, held back, then its release.
    if (st.deferred) {
        if (went > scroll_x.touch_slop) {
            st.deferred = false;
            if (swipe.release(&s.ctx, st.swipe_owner, st.start, point)) {
                s.ctx.input.mouse = st.start;
                s.ctx.updateHot();
                s.frame();
                if (s.dead) return;
            }
            lift(s);
            // It pressed and held nothing: no menu, as after a scroll.
            if (!s.dead) selecting.cancelled(s);
            return;
        }
        if (!pressDeferred(s)) {
            if (!s.dead) lift(s);
            return;
        }
    }
    if (s.selecting.tap.on_selection and !s.selecting.held) {
        // It pressed nothing: nothing to let go but the hover.
        lift(s);
        if (!s.dead) selecting.settled(s, true, went);
        return;
    }
    s.ctx.input.mouse = point;
    s.ctx.updateHot();
    {
        const change = pointerSelection(s);
        defer if (change) |f| f.end(s);
        if (s.dead) return;
        s.ctx.pointerUp();
        s.frame();
    }
    // The tap may have closed the window.
    if (s.dead) return;
    lift(s);
    if (s.dead) return;
    keys.tapped(s);
    selecting.settled(s, true, went);
}

fn cancelled(obj: objc.Object, _: objc.SEL, touches: objc.Object, _: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    const st = &s.touch;
    const second = st.second != null and objc.msg(objc.BOOL, touches, "containsObject:", .{st.second.?});
    if (followed(s, touches) == null and !second) return;
    dropFinger(s);
}

/// The followed touch is let go of with nothing clicked: the system took
/// it, or the Pencil came and the finger was a palm.
fn dropFinger(s: *Surface) void {
    const st = &s.touch;
    drag_payload.cancelTouchGrip(&s.ctx);
    const pressing = !st.scrolling and !st.stopper and !st.deferred;
    st.* = .{};
    const carried = s.selecting.carry;
    selecting.cancelled(s);
    s.ctx.scroll_holding = false;
    // The system took the touch (a gesture, a call): nothing is clicked.
    s.ctx.input.mouse = away;
    s.ctx.input.pen = null;
    s.ctx.updateHot();
    if (carried) s.ctx.input.down = false else if (pressing) s.ctx.pointerUp();
    s.frame();
}

/// One step of a fling, before the display link's frame.
pub fn fling(s: *Surface) void {
    const st = &s.touch;
    if (st.fling == 0) return;
    const now = cf.CACurrentMediaTime();
    const dt = @min(now - st.fling_time, 0.05);
    st.fling_time = now;
    if (st.fling_wheel) {
        if (!scroll_x.sameWheeler(&s.ctx, st.fling_at, st.wheel_owner)) return st.stop();
        // The box keeps its own offset in bounds; the fling just runs down.
        wheelBy(s, st.fling_at, st.fling * @as(f32, @floatCast(dt)));
        st.fling = scroll_x.stepFlingSpeed(st.fling, dt);
        if (st.fling == 0) st.stop();
        return;
    }
    // At an end, layout kept the offset where the last step left it.
    const id = scroll_x.scrollerAtAxis(&s.ctx, st.fling_at, st.fling_axis) orelse return st.stop();
    const offset = scroll_x.scrollOffset(&s.ctx, id, st.fling_axis);
    if (st.fling_offset) |prev| if (prev == offset) return st.stop();
    st.fling_offset = offset;
    scrollBy(s, st.fling_at, st.fling_axis, st.fling * @as(f32, @floatCast(dt)));
    st.fling = scroll_x.stepFlingSpeed(st.fling, dt);
    if (st.fling == 0) st.stop();
}
