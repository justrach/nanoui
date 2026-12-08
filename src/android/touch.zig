//! Touches as the pointer, as on iOS (`ios/touch.zig`): one finger presses,
//! drags and releases, as a mouse button would, and leaves no hover
//! behind. A finger that moves mostly up or down over something that
//! scrolls scrolls it instead, and the press it began is let go; let go
//! moving, it keeps going and slows (a fling), until a touch stops it or
//! it meets an end. On a text page (a box taking text that scrolls itself
//! by the wheel) the press waits: a vertical move scrolls the page by
//! wheel deltas, a tap presses and releases, a hold presses then selects,
//! and a sideways move sets `input.swipe`. A finger pressed on a drag
//! handle drags it, and one held on the focused text's selection carries
//! it. A second finger makes a pinch: the press is let go,
//! and the fingers' spread and movement come as `input.zoom` and
//! `input.pan`. A mouse (a Chromebook's, a tablet's) is a desktop's: it
//! hovers, clicks and scrolls with its wheel.
const std = @import("std");
const ndk = @import("ndk.zig");
const types = @import("../ui/types.zig");
const Surface = @import("surface.zig").Surface;
const keys = @import("keys.zig");
const handles = @import("../ui/handles.zig");
const edit_menu = @import("edit_menu.zig");
const tap_menu = @import("../ui/tap_menu.zig");
const clock = @import("../ui/clock.zig");
const Motion = @import("event.zig").Motion;
const haptics = @import("../basics/haptics.zig");
const scroll_x = @import("../ui/scroll_x.zig");

/// How far a finger moves before it scrolls rather than presses, points
/// (Android's touch slop).
const slop: f32 = 8;
const hold_seconds: f64 = 0.45;
const hold_slop: f32 = 10;
/// The fling's deceleration, as iOS's scroll views: speed kept per millisecond.
const deceleration: f64 = 0.998;
/// Slower than this, points per second, a fling ends.
const min_speed: f32 = 20;
/// A tap this soon after the last, this near it, counts on: double, triple.
const multi_tap_s: f64 = 0.3;
const multi_tap_pt: f32 = 24;
/// Points a finger travels sideways over a text page to swipe.
const swipe_min: f32 = 40;

const away: types.Point = .{ .x = -1e6, .y = -1e6 };

pub const State = struct {
    /// The finger followed (the first down), by pointer id.
    finger: ?i32 = null,
    /// The second finger down, pinching with the first; a third is ignored.
    second: ?i32 = null,
    spread: f32 = 0,
    middle: types.Point = .{},
    start: types.Point = .{},
    last: types.Point = .{},
    last_time: f64 = 0,
    /// How far the finger went from where it landed, a handle's drag included.
    travel: tap_menu.Travel = .{},
    scrolling: bool = false,
    /// Scrolling a text page (a box that scrolls itself by the wheel) by
    /// wheel deltas, as iOS's host does.
    wheel: bool = false,
    /// On a text page the press waits: a scroll presses nothing, a tap
    /// presses then releases, a hold presses then selects.
    deferred: bool = false,
    /// The fling runs a text page by wheel deltas.
    fling_wheel: bool = false,
    /// The finger's vertical speed, points per second, smoothed.
    velocity: f32 = 0,
    /// The touch stopped a fling, or was a pinch's: it presses nothing.
    stopper: bool = false,
    hold_until: ?f64 = null,
    held: bool = false,
    handle_drag: ?handles.Drag = null,
    /// Held still on the focused text's selection, the finger carries it: a
    /// press there the text takes as the start of a drag (an editor's drag
    /// move), followed to the release.
    carry: bool = false,
    fling: f32 = 0,
    fling_at: types.Point = .{},
    fling_time: f64 = 0,
    fling_offset: ?f32 = null,
    /// The last tap: where, when, and how many in a row.
    tap_at: types.Point = away,
    tap_time: f64 = 0,
    taps: u32 = 0,

    pub fn flinging(st: State) bool {
        return st.fling != 0;
    }

    pub fn stop(st: *State) void {
        st.fling = 0;
        st.fling_offset = null;
    }
};

fn at(s: *Surface, m: *const Motion, index: usize) types.Point {
    return .{ .x = m.xs[index] / s.scale, .y = m.ys[index] / s.scale };
}

/// A motion event for the surface.
pub fn handle(s: *Surface, m: *const Motion) void {
    _ = s.enter();
    defer s.leave();
    keys.setModifiers(s, m.meta);
    if (m.tool == ndk.MOTION_EVENT_TOOL_TYPE_MOUSE) {
        if (s.touch.finger != null) return;
        if (m.action == ndk.MOTION_EVENT_ACTION_DOWN) s.ctx.selection.touch = false;
        return mouse(s, m);
    }
    if (m.action == ndk.MOTION_EVENT_ACTION_DOWN) s.ctx.selection.touch = true;
    if (m.count == 0) return;
    switch (m.action) {
        ndk.MOTION_EVENT_ACTION_DOWN => began(s, m, m.index),
        ndk.MOTION_EVENT_ACTION_POINTER_DOWN => {
            const st = &s.touch;
            if (st.finger) |first| if (st.second == null) if (m.indexOf(first)) |fi| pinchStart(s, m, fi, m.index);
        },
        ndk.MOTION_EVENT_ACTION_MOVE => moved(s, m),
        ndk.MOTION_EVENT_ACTION_UP, ndk.MOTION_EVENT_ACTION_POINTER_UP => ended(s, m, m.index),
        ndk.MOTION_EVENT_ACTION_CANCEL => cancelled(s),
        else => {},
    }
}

/// The scrolling box under `p`, from the last frame, if any.
fn scrollerAt(s: *Surface, p: types.Point) ?u64 {
    const hits = s.ctx.hits.items;
    var i = hits.len;
    while (i > 0) {
        i -= 1;
        if (hits[i].scroll and hits[i].rect.contains(p)) return if (hits[i].wheel) null else hits[i].id;
    }
    return null;
}

/// Scrolls the box under `p` by `dy` points, the finger's way.
fn scrollBy(s: *Surface, p: types.Point, dy: f32) void {
    s.ctx.input.mouse = p;
    _ = s.ctx.applyScroll(dy);
    s.ctx.input.mouse = away;
}

/// Scrolls the text page under `p` by `delta` points, as its wheel would.
fn wheelBy(s: *Surface, p: types.Point, delta: f32) void {
    s.ctx.input.mouse = p;
    s.ctx.updateHot();
    s.ctx.input.scroll.y += delta;
}

/// The press held back on a text page, now: a tap or a hold.
fn pressDeferred(s: *Surface) void {
    const st = &s.touch;
    if (!st.deferred) return;
    st.deferred = false;
    s.ctx.input.mouse = st.start;
    s.ctx.updateHot();
    s.ctx.input.click_count = st.taps;
    s.ctx.pointerDown();
    s.frame();
}

/// The finger is up: no hover stays where it was.
fn lift(s: *Surface) void {
    s.ctx.input.mouse = away;
    s.ctx.updateHot();
    s.frame();
}

fn began(s: *Surface, m: *const Motion, index: usize) void {
    const st = &s.touch;
    const p = at(s, m, index);
    const now = m.time;
    const was_flinging = st.flinging();
    const near = @abs(p.x - st.tap_at.x) < multi_tap_pt and @abs(p.y - st.tap_at.y) < multi_tap_pt;
    const taps: u32 = if (near and now - st.tap_time < multi_tap_s) st.taps + 1 else 1;
    st.* = .{
        .finger = m.ids[index],
        .start = p,
        .last = p,
        .last_time = now,
        .travel = .begin(p),
        .stopper = was_flinging,
        .tap_at = st.tap_at,
        .tap_time = st.tap_time,
        .taps = taps,
    };
    // A touch on a fling stops it, and presses nothing.
    if (st.stopper) return;
    // On the selection a finger presses nothing, so the selection stays: its
    // tap shows or hides the edit menu.
    const keep = edit_menu.landed(s, p);
    if (takeHandle(s, p)) return;
    // Held still, it selects; on the selection, it carries it (`hold`).
    st.hold_until = clock.now() + hold_seconds;
    if (keep) {
        s.app.wantFrameIn(@floatCast(hold_seconds));
        return;
    }
    s.ctx.input.mouse = p;
    s.ctx.updateHot();
    s.ctx.input.click_count = taps;
    // A text page: wait to see whether the finger scrolls, taps or holds.
    if (scroll_x.wheelOnTop(&s.ctx, p)) {
        st.deferred = true;
        s.app.wantFrameIn(@floatCast(hold_seconds));
        return;
    }
    s.ctx.pointerDown();
    s.frame();
}

/// On a frame at or after the one-shot hold deadline, select under the finger.
pub fn hold(s: *Surface, now: f64) void {
    const st = &s.touch;
    const until = st.hold_until orelse return;
    if (until > now) {
        s.app.wantFrameIn(@floatCast(until - now));
        return;
    }
    st.hold_until = null;
    if (s.edit_menu.tap.on_selection) return carry(s);
    const c = &s.ctx;
    pressDeferred(s);
    if (s.dead) return;
    c.input.mouse = st.last;
    c.updateHot();
    if (!c.input.down or !handles.overText(c)) return;
    st.held = true;
    st.taps = 0;
    handles.holdPress(c);
    c.selection.moved = true;
}

/// A finger held still on the focused text's selection: one press there,
/// followed until the finger lets go, so the text can move what it selects.
fn carry(s: *Surface) void {
    const st = &s.touch;
    const c = &s.ctx;
    const f = c.focused_text orelse return;
    if (f.ends == null) return;
    c.input.mouse = st.last;
    c.updateHot();
    if (!handles.overText(c)) return;
    edit_menu.cancelled(s);
    st.carry = true;
    c.input.click_count = 1;
    c.pointerDown();
    s.frame();
    if (!s.dead) haptics.selection();
}

/// A finger landed (`edit_menu.landed` has put the pointer there): takes it
/// if it's on a handle, and not on a button within the handle's reach.
fn takeHandle(s: *Surface, p: types.Point) bool {
    const c = &s.ctx;
    if (!handles.takeable(c)) return false;
    const e = handles.ends(c) orelse return false;
    const drag = handles.Drag.begin(e, p) orelse return false;
    const grip = drag.position(p);
    s.touch.handle_drag = drag;
    c.selection.moved = true;
    if (c.focused_text) |f| if (f.ends != null) {
        const ops = [_]@import("../ui/input.zig").TextOp{drag.range(f)};
        c.input.ops = &ops;
        s.frame();
        if (s.dead) return true;
        c.input.ops = &.{};
        if (c.focused_text == null or c.focused_text.?.id != f.id) {
            s.touch.handle_drag = null;
            s.touch.stopper = true;
            return true;
        }
        c.input.mouse = grip;
        c.updateHot();
        const shift = c.input.shift;
        c.input.shift = true;
        c.input.click_count = 1;
        c.pointerDown();
        s.frame();
        if (!s.dead) c.input.shift = shift;
        return true;
    };
    const sel = &c.selection;
    const ordered = sel.ordered() orelse return true;
    sel.anchor = if (drag.which == .start) ordered[1] else ordered[0];
    sel.focus = if (drag.which == .start) ordered[0] else ordered[1];
    sel.dragging = true;
    c.input.down = true;
    c.input.mouse = grip;
    s.frame();
    return true;
}

fn spreadOf(a: types.Point, b: types.Point) f32 {
    return @sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));
}

/// A second finger came: what the first pressed or scrolled is let go.
fn pinchStart(s: *Surface, m: *const Motion, first: usize, second: usize) void {
    const st = &s.touch;
    const a = at(s, m, first);
    const b = at(s, m, second);
    st.hold_until = null;
    st.handle_drag = null;
    st.held = false;
    st.carry = false;
    if (st.deferred) {
        st.deferred = false;
    } else if (!st.scrolling and !st.stopper) {
        s.ctx.input.mouse = away;
        s.ctx.updateHot();
        s.ctx.pointerUp();
        s.frame();
        if (s.dead) return;
    }
    st.second = m.ids[second];
    st.scrolling = false;
    st.stopper = true;
    st.spread = spreadOf(a, b);
    st.middle = .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

/// The fingers moved: by how much they spread, about their middle.
fn pinchMove(s: *Surface, m: *const Motion, first: usize, second: usize) void {
    const st = &s.touch;
    const a = at(s, m, first);
    const b = at(s, m, second);
    const d = spreadOf(a, b);
    const mid: types.Point = .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
    const in = &s.ctx.input;
    in.mouse = mid;
    in.zoom = if (st.spread > 1 and d > 1) d / st.spread else 1;
    in.pan = .{ .x = mid.x - st.middle.x, .y = mid.y - st.middle.y };
    st.spread = d;
    st.middle = mid;
    s.frame();
    if (!s.dead) s.ctx.input.mouse = away;
}

fn moved(s: *Surface, m: *const Motion) void {
    const st = &s.touch;
    const id = st.finger orelse return;
    const fi = m.indexOf(id) orelse return;
    if (st.second) |second| {
        const si = m.indexOf(second) orelse return;
        return pinchMove(s, m, fi, si);
    }
    const p = at(s, m, fi);
    st.travel.to(p);
    if (st.handle_drag) |drag| {
        s.ctx.input.mouse = drag.position(p);
        s.ctx.updateHot();
        s.frame();
        return;
    }
    if (st.carry) {
        s.ctx.input.mouse = p;
        s.ctx.updateHot();
        s.frame();
        return;
    }
    if (@abs(p.x - st.start.x) > hold_slop or @abs(p.y - st.start.y) > hold_slop) st.hold_until = null;
    const now = m.time;
    const dt: f32 = @floatCast(now - st.last_time);
    if (dt > 0) st.velocity = 0.8 * ((p.y - st.last.y) / dt) + 0.2 * st.velocity;
    var dy = p.y - st.last.y;
    st.last = p;
    st.last_time = now;
    // A press on a drag handle drags it, whatever scrolls around it.
    const on_handle = s.ctx.payload_drag.source != 0 and s.ctx.payload_drag.handle;
    // Over a text page a finger scrolls it; a press on a drag source in it
    // (a list item's circle) drags instead.
    const over_wheel = !st.scrolling and !st.stopper and s.ctx.payload_drag.source == 0 and
        scroll_x.wheelerAt(&s.ctx, st.start) != null;
    // Held on text, the finger drags the selection, not the page.
    if (!st.scrolling and !st.held and !on_handle) {
        const ty = p.y - st.start.y;
        const tx = p.x - st.start.x;
        const box = scrollerAt(s, st.start) != null;
        if (@abs(ty) > slop and @abs(ty) > @abs(tx) and (box or over_wheel)) {
            st.scrolling = true;
            st.wheel = !box;
            st.hold_until = null;
            // The press becomes a scroll: let go away from what it pressed.
            if (st.deferred) {
                st.deferred = false;
            } else if (!st.stopper) {
                s.ctx.input.mouse = away;
                s.ctx.updateHot();
                s.ctx.pointerUp();
            }
            dy = if (ty > 0) ty - slop else ty + slop;
        }
    }
    if (st.scrolling) {
        if (st.wheel) wheelBy(s, st.start, dy) else scrollBy(s, st.start, dy);
        s.frame();
    } else if (st.deferred or (over_wheel and @max(@abs(p.x - st.start.x), @abs(p.y - st.start.y)) <= slop)) {
        // Still deciding between a scroll and a tap: no drag yet. Sideways
        // over a text page, nothing: selecting takes a hold.
    } else if (!st.stopper) {
        // A drag: a slider's thumb, a selection.
        s.ctx.input.mouse = p;
        s.ctx.updateHot();
        s.frame();
    }
}

fn ended(s: *Surface, m: *const Motion, index: usize) void {
    const st = &s.touch;
    const up = m.ids[index];
    if (st.second) |second| {
        const first = st.finger.?;
        // One of the pinch's fingers went: the other presses nothing.
        const left = if (up == first) second else if (up == second) first else return;
        const li = m.indexOf(left) orelse return;
        const p = at(s, m, li);
        st.finger = left;
        st.second = null;
        st.start = p;
        st.last = p;
        st.last_time = m.time;
        return;
    }
    if (st.finger != up) return;
    st.finger = null;
    st.hold_until = null;
    if (st.scrolling) {
        st.scrolling = false;
        // Let go moving: a fling. Held still first: none.
        const recent = m.time - st.last_time < 0.08;
        if (recent and @abs(st.velocity) > 3 * min_speed) {
            st.fling = st.velocity;
            st.fling_wheel = st.wheel;
            st.fling_at = st.start;
            st.fling_time = @import("../ui/clock.zig").now();
            st.fling_offset = null;
            s.requestFrame();
        }
        // A text page was scrolled from under the finger: no hover stays.
        if (st.wheel and st.fling == 0) lift(s);
        return;
    }
    if (st.stopper) return;
    const p = at(s, m, index);
    st.travel.to(p);
    const went = st.travel.far;
    // A touch on a text page: its press, held back, then its release.
    if (st.deferred) {
        if (went > slop) {
            st.deferred = false;
            // Sideways and far enough: a swipe for the app, pressing nothing.
            const dx = p.x - st.start.x;
            const dy = p.y - st.start.y;
            if (@abs(dx) >= swipe_min and @abs(dx) > 2 * @abs(dy)) {
                s.ctx.input.mouse = st.start;
                s.ctx.updateHot();
                s.ctx.input.swipe = .{ .at = st.start, .dx = dx };
                s.frame();
                if (s.dead) return;
            }
            lift(s);
            // It pressed and held nothing: no menu, as after a scroll.
            if (!s.dead) edit_menu.cancelled(s);
            return;
        }
        pressDeferred(s);
        if (s.dead) return;
    }
    if (st.handle_drag != null or st.held or st.carry) {
        const dragged = st.handle_drag != null or st.carry;
        st.handle_drag = null;
        st.held = false;
        st.carry = false;
        s.ctx.selection.moved = true;
        s.ctx.pointerUp();
        lift(s);
        if (s.dead) return;
        if (dragged) edit_menu.handleSettled(s, went) else edit_menu.settled(s, true, went);
        return;
    }
    if (s.edit_menu.tap.on_selection) {
        // It pressed nothing: nothing to let go but the hover.
        lift(s);
        if (!s.dead) edit_menu.settled(s, false, went);
        return;
    }
    st.tap_at = p;
    st.tap_time = m.time;
    s.ctx.input.mouse = p;
    s.ctx.updateHot();
    s.ctx.pointerUp();
    s.frame();
    // The tap may have closed the window.
    if (s.dead) return;
    if (st.taps == 1 and s.ctx.selection.anchor != null) s.ctx.selection.clear();
    lift(s);
    if (s.dead) return;
    keys.tapped(s);
    edit_menu.settled(s, false, went);
}

fn cancelled(s: *Surface) void {
    const st = &s.touch;
    if (st.finger == null) return;
    const pressing = !st.scrolling and !st.stopper and !st.deferred;
    st.* = .{};
    edit_menu.cancelled(s);
    // The system took the touch (a gesture): nothing is clicked.
    s.ctx.input.mouse = away;
    s.ctx.updateHot();
    if (pressing) s.ctx.pointerUp();
    s.frame();
}

/// One step of a fling, before the refresh's frame.
pub fn fling(s: *Surface) void {
    const st = &s.touch;
    if (st.fling == 0) return;
    const now = @import("../ui/clock.zig").now();
    const dt = @min(now - st.fling_time, 0.05);
    st.fling_time = now;
    if (st.fling_wheel) {
        // The page keeps its own offset in bounds; the fling just runs down.
        wheelBy(s, st.fling_at, st.fling * @as(f32, @floatCast(dt)));
        st.fling *= @floatCast(std.math.pow(f64, deceleration, dt * 1000));
        if (@abs(st.fling) < min_speed) st.stop();
        return;
    }
    // At an end, layout kept the offset where the last step left it.
    const id = scrollerAt(s, st.fling_at) orelse return st.stop();
    const offset = s.ctx.scroll.get(id) orelse 0;
    if (st.fling_offset) |prev| if (prev == offset) return st.stop();
    st.fling_offset = offset;
    scrollBy(s, st.fling_at, st.fling * @as(f32, @floatCast(dt)));
    st.fling *= @floatCast(std.math.pow(f64, deceleration, dt * 1000));
    if (@abs(st.fling) < min_speed) st.stop();
}

/// A mouse: hover, the primary button, the wheel.
fn mouse(s: *Surface, m: *const Motion) void {
    const c = &s.ctx;
    const action = m.action;
    const p = at(s, m, 0);
    switch (action) {
        ndk.MOTION_EVENT_ACTION_HOVER_MOVE, ndk.MOTION_EVENT_ACTION_MOVE => {
            c.input.mouse = p;
            const before = c.hot;
            c.updateHot();
            if (c.input.down or c.hot != before or c.wants_moves) s.frame();
        },
        ndk.MOTION_EVENT_ACTION_DOWN => {
            // The primary button (or none named, as some mice and adb send).
            if (m.buttons != 0 and m.buttons & ndk.MOTION_EVENT_BUTTON_PRIMARY == 0) return;
            const st = &s.touch;
            const now = m.time;
            const near = @abs(p.x - st.tap_at.x) < 4 and @abs(p.y - st.tap_at.y) < 4;
            st.taps = if (near and now - st.tap_time < multi_tap_s) st.taps + 1 else 1;
            st.tap_at = p;
            st.tap_time = now;
            c.input.mouse = p;
            c.updateHot();
            c.input.click_count = st.taps;
            c.pointerDown();
            s.frame();
        },
        ndk.MOTION_EVENT_ACTION_UP => {
            if (!c.input.down) return;
            c.input.mouse = p;
            c.updateHot();
            c.pointerUp();
            s.frame();
        },
        ndk.MOTION_EVENT_ACTION_HOVER_EXIT => {
            c.input.mouse = away;
            if (c.hot != 0) {
                c.updateHot();
                s.frame();
            }
        },
        ndk.MOTION_EVENT_ACTION_SCROLL => {
            c.input.mouse = p;
            // A notch is one; up is positive, as nanoui's deltas.
            const delta = m.vscroll * 48;
            if (c.applyScroll(delta)) {
                s.frame();
                if (!s.dead) c.updateHot();
            } else if (c.wants_wheel) {
                c.input.scroll = .{ .y = delta };
                s.frame();
            }
        },
        else => {},
    }
}
