//! What a surface asks for once a frame is built: every beat of the
//! display, one frame that much later, or nothing. Every platform's
//! surface decides with `after`, so a spin, a pulse, a caret's blink and an
//! animation are paced alike everywhere.
const std = @import("std");

/// A frame drawn with a box that moves with the clock alone (`Style.spin`:
/// `.fast`, `Style.pulse`: `.slow`), which no state change will ask for.
pub const TimeDriven = enum { none, slow, fast };

/// A pulse's pace: it breathes slowly, so 24 frames a second are plenty.
pub const slow_period: f32 = 1.0 / 24.0;

pub const Next = union(enum) {
    /// Every beat of the display.
    beat,
    /// One frame, this many seconds from now.
    later: f32,
    /// None: the next comes from input, or a window that shows again.
    none,
};

/// `more`: something wants every beat (an animation, a hover, a fling).
/// `frame_in`: the soonest a view asked for another (a caret, a tooltip).
/// `shown`: the window can be seen. A hidden or minimized one draws no
/// spin or pulse; whoever shows it again asks for a frame.
pub fn after(more: bool, frame_in: ?f32, time_driven: TimeDriven, shown: bool) Next {
    if (more) return .beat;
    const moving: TimeDriven = if (shown) time_driven else .none;
    if (moving == .fast) return .beat;
    // A pulse goes on breathing until a later frame is due, not just once.
    const pace: ?f32 = if (moving == .slow) slow_period else null;
    if (frame_in) |s| return .{ .later = if (pace) |p| @min(s, p) else s };
    if (pace) |p| return .{ .later = p };
    return .none;
}

/// Whether a window that isn't shown owes a frame for when it is: its spin
/// or pulse stood still meanwhile.
pub fn owed(time_driven: TimeDriven, shown: bool) bool {
    return !shown and time_driven != .none;
}

const testing = std.testing;

test "a spin keeps the beat, a pulse asks 1/24 s on, and neither while hidden" {
    try testing.expectEqual(Next.beat, after(false, null, .fast, true));
    try testing.expectEqual(Next{ .later = slow_period }, after(false, null, .slow, true));
    try testing.expectEqual(Next.none, after(false, null, .none, true));
    try testing.expectEqual(Next.none, after(false, null, .fast, false));
    try testing.expectEqual(Next.none, after(false, null, .slow, false));
    try testing.expect(owed(.fast, false) and owed(.slow, false));
    try testing.expect(!owed(.fast, true) and !owed(.none, false));
}

test "a later frame doesn't stop a spin or a pulse until it is due" {
    // A caret's blink half a second away: the spin still turns meanwhile.
    try testing.expectEqual(Next.beat, after(false, 0.5, .fast, true));
    try testing.expectEqual(Next{ .later = slow_period }, after(false, 0.5, .slow, true));
    // Due sooner than the pulse's next: that one.
    try testing.expectEqual(Next{ .later = 0.01 }, after(false, 0.01, .slow, true));
    // Hidden, or nothing time-driven: the later frame alone, as before.
    try testing.expectEqual(Next{ .later = 0.5 }, after(false, 0.5, .fast, false));
    try testing.expectEqual(Next{ .later = 0.5 }, after(false, 0.5, .none, true));
}

test "an animation or a hover keeps the beat whatever else is asked" {
    try testing.expectEqual(Next.beat, after(true, 0.5, .slow, true));
    try testing.expectEqual(Next.beat, after(true, null, .none, false));
}
