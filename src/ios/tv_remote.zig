//! The Siri Remote on tvOS. nanoui draws one view, so tvOS's focus engine
//! has nothing to move between: the view is the one focused item, and the
//! remote's presses and swipes move nanoui's own focus between the boxes
//! that take it (`ui.focus_move`), as the engine moves it between views.
//!
//! - The arrows (the clickpad's edges, a swipe's steps) are offered to the
//!   view as shortcuts first (a player scrubbing); otherwise they move the
//!   focus to the box beside it, scrolling it into view.
//! - Select is Return: the focused box clicks. On a text field it asks for
//!   the text in an alert, as tvOS's own fields bring up its keyboard.
//! - Menu (Back) is Escape. Not taken (nothing to close), it is the
//!   system's: the app goes to the Home screen, as tvOS's apps do.
//! - Play/Pause is `ui.Shortcut.play_pause`, Page Up and Down theirs.
//!
//! Something is always focused on a TV: the first box that takes the focus
//! is, until the person moves it, and its ring is always drawn.
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("../objc.zig");
const types = @import("../ui/types.zig");
const ui = @import("../ui/ui.zig");
const focus_move = @import("../ui/focus_move.zig");
const Surface = @import("surface.zig").Surface;

/// Built for an Apple TV: the remote replaces touches and the keyboard's focus.
pub const enabled = builtin.os.tag == .tvos;

/// How far a swipe on the remote's touch surface goes, in points of its
/// indirect touches, for one step of the focus.
pub const swipe_step: f32 = 140;

/// UIPressType.
const Press = enum(objc.NSInteger) {
    up = 0,
    down = 1,
    left = 2,
    right = 3,
    select = 4,
    menu = 5,
    play_pause = 6,
    page_up = 30,
    page_down = 31,
    _,
};

pub const State = struct {
    /// The presses nanoui took, by UIPressType: their ends are kept from
    /// the system too (a Menu taken must not also leave the app).
    taken: u64 = 0,
    /// The touch on the remote's surface followed, and how far it went
    /// since its last step.
    finger: ?objc.Object = null,
    last: types.Point = .{},
    travel: types.Point = .{},
};

/// The surface's view on tvOS: the item tvOS focuses, and the remote's
/// touch surface (swipes, as indirect touches).
pub const view_methods = [_]objc.Method{
    .{ .name = "canBecomeFocused", .imp = &yes, .types = "B@:" },
    .{ .name = "touchesBegan:withEvent:", .imp = &began, .types = "v@:@@" },
    .{ .name = "touchesMoved:withEvent:", .imp = &moved, .types = "v@:@@" },
    .{ .name = "touchesEnded:withEvent:", .imp = &ended, .types = "v@:@@" },
    .{ .name = "touchesCancelled:withEvent:", .imp = &ended, .types = "v@:@@" },
};

fn yes(_: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return objc.YES;
}

/// A remote's press going down (one with no keyboard key); true if nanoui
/// took it, and the system then sees neither its beginning nor its end.
pub fn pressBegan(s: *Surface, press: objc.Object) bool {
    const kind: Press = @fromBackingInt(@intCast(objc.msg(objc.NSInteger, press, "type", .{})));
    const taken = switch (kind) {
        .up => arrow(s, ui.Shortcut.up, .up),
        .down => arrow(s, ui.Shortcut.down, .down),
        .left => arrow(s, ui.Shortcut.left, .left),
        .right => arrow(s, ui.Shortcut.right, .right),
        .select => select(s),
        .menu => offer(s, ui.Shortcut.escape),
        .play_pause => offer(s, ui.Shortcut.play_pause),
        .page_up => offer(s, ui.Shortcut.page_up),
        .page_down => offer(s, ui.Shortcut.page_down),
        _ => false,
    };
    const bit = bitOf(kind);
    if (taken) s.tv.taken |= bit else s.tv.taken &= ~bit;
    return taken;
}

/// A press let go: whether its beginning was nanoui's (and so its end is).
pub fn pressEnded(s: *Surface, press: objc.Object) bool {
    const bit = bitOf(@fromBackingInt(@intCast(objc.msg(objc.NSInteger, press, "type", .{}))));
    const was = s.tv.taken & bit != 0;
    s.tv.taken &= ~bit;
    return was;
}

fn bitOf(kind: Press) u64 {
    const n: objc.NSInteger = @backingInt(kind);
    return if (n >= 0 and n < 64) @as(u64, 1) << @intCast(n) else 0;
}

/// Offers `key` to the view as a shortcut, as a keyboard's would be: true
/// if the view (or a menu's accelerator) took it.
fn offer(s: *Surface, key: u21) bool {
    const sc: ui.Shortcut = .{ .key = key };
    @import("scenes.zig").noteActive(s.window);
    if (s.window.app.acceleratorFor(s.window, sc)) return true;
    const in = &s.ctx.input;
    s.ctx.shortcut_taken = false;
    in.shortcut = sc;
    s.frame();
    if (s.dead) return true;
    in.shortcut = null;
    return s.ctx.shortcut_taken;
}

/// An arrow: the view's if it takes it, else the focus moves that way.
/// Kept from the system either way: there is nothing else to focus.
fn arrow(s: *Surface, key: u21, dir: focus_move.Direction) bool {
    if (offer(s, key)) return true;
    step(s, dir);
    return true;
}

/// Moves the focus one box `dir`, and draws it there.
pub fn step(s: *Surface, dir: focus_move.Direction) void {
    if (s.dead) return;
    if (focus_move.move(&s.ctx, dir)) s.frame();
}

/// Select: a text field focused asks for its text; anything else clicks.
fn select(s: *Surface) bool {
    if (s.ctx.focused_text) |f| {
        if (f.id == s.ctx.focus) {
            askText(s);
            return true;
        }
    }
    const in = &s.ctx.input;
    in.key = .enter;
    s.frame();
    if (!s.dead) in.key = null;
    return true;
}

/// After a frame: a TV always has something focused, its ring shown.
pub fn afterFrame(s: *Surface) void {
    const c = &s.ctx;
    if (c.focus_ring == null) c.focus_ring = .{ .color = c.theme.accent, .width = 4 };
    if (c.focus != 0 and !c.focus_indicated) {
        c.focus_indicated = true;
        s.requestFrame();
    }
    if (c.focus == 0 and c.last_focusable_ids.items.len > 0 and focus_move.move(c, .down)) s.requestFrame();
}

fn location(s: *Surface, t: objc.Object) types.Point {
    const p = objc.msg(objc.CGPoint, t, "locationInView:", .{s.uiview});
    return .{ .x = @floatCast(p.x), .y = @floatCast(p.y) };
}

fn began(obj: objc.Object, _: objc.SEL, touches: objc.Object, _: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    if (s.tv.finger != null) return;
    const t = objc.msg(?objc.Object, touches, "anyObject", .{}) orelse return;
    s.tv.finger = objc.retain(t);
    s.tv.last = location(s, t);
    s.tv.travel = .{};
}

/// A swipe: every `swipe_step` along its main axis moves the focus once.
fn moved(obj: objc.Object, _: objc.SEL, touches: objc.Object, _: ?objc.Object) callconv(.c) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    const f = s.tv.finger orelse return;
    if (!objc.msg(objc.BOOL, touches, "containsObject:", .{f})) return;
    const p = location(s, f);
    s.tv.travel.x += p.x - s.tv.last.x;
    s.tv.travel.y += p.y - s.tv.last.y;
    s.tv.last = p;
    while (!s.dead) {
        const tr = s.tv.travel;
        const horizontal = @abs(tr.x) >= @abs(tr.y);
        const along = if (horizontal) tr.x else tr.y;
        if (@abs(along) < swipe_step) break;
        const dir: focus_move.Direction = if (horizontal) (if (along > 0) .right else .left) else (if (along > 0) .down else .up);
        if (horizontal) {
            s.tv.travel.x -= std.math.copysign(swipe_step, along);
            s.tv.travel.y = 0;
        } else {
            s.tv.travel.y -= std.math.copysign(swipe_step, along);
            s.tv.travel.x = 0;
        }
        _ = arrow(s, switch (dir) {
            .up => ui.Shortcut.up,
            .down => ui.Shortcut.down,
            .left => ui.Shortcut.left,
            .right => ui.Shortcut.right,
        }, dir);
    }
}

fn ended(obj: objc.Object, _: objc.SEL, touches: objc.Object, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const f = s.tv.finger orelse return;
    if (!objc.msg(objc.BOOL, touches, "containsObject:", .{f})) return;
    release(s);
}

/// Forgets the swipe followed (it ended, or the surface goes).
pub fn release(s: *Surface) void {
    if (s.tv.finger) |f| objc.release(f);
    s.tv.finger = null;
    s.tv.travel = .{};
}

/// The focused field's text, asked for in an alert after this event (a
/// dialog waits in the run loop, which a press handler must not).
fn askText(s: *Surface) void {
    s.depth += 1;
    @import("app.zig").App.soon(s, asked);
}

fn asked(ptr: ?*anyopaque) callconv(.c) void {
    const s: *Surface = @ptrCast(@alignCast(ptr));
    defer s.leave();
    if (s.dead) return;
    const f = s.ctx.focused_text orelse return;
    const id = f.id;
    const gpa = s.gpa;
    const answer = @import("dialog.zig").editText(gpa, f.text, s.ctx.focused_password) catch return;
    const text = answer orelse return;
    defer gpa.free(text);
    if (s.dead) return;
    // Frames ran while the alert was up: the answer is for the field that
    // asked, so it is dropped if another field holds the focus now.
    const now = s.ctx.focused_text orelse return;
    if (now.id != id or s.ctx.focus != id) return;
    // One edit: the field's text replaced by what was typed.
    const ops = [_]ui.TextOp{ .{ .command = .select_all }, if (text.len > 0) .{ .insert = text } else .{ .command = .delete_backward } };
    @import("textinput.zig").apply(s, &ops);
}
