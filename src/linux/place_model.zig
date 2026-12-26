//! Where an overlay belongs on the screen, decided without GTK or a
//! display, so every host tests it: what the app asked for, until a window
//! manager holds the window and has put it there, and from then on where
//! the user puts it. `widget_place.zig` carries it out, under GTK 4 on X11.
const std = @import("std");

/// A place in points as the X server's pixels; a screen left of or above
/// the first one is below zero.
pub fn pixels(v: f64, scale: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v * scale), std.math.minInt(i16), std.math.maxInt(i16)));
}

/// A place on the screen for a window: in points as an app says it, in the
/// X server's pixels as it was read back, or the middle of its monitor.
pub const Spot = union(enum) { points: [2]f64, pixels: [2]c_int, centered };

/// Where an overlay belongs (GTK 4 on X11, `widget_place.zig`): where the
/// app last asked for it, or where it was as it was last hidden. A manager
/// places a window as it takes it on, so the window is moved there after
/// that; from then on it stays where the user puts it. All of it is asked
/// of a manager that answers later, or never.
pub const Place = struct {
    spot: ?Spot = null,
    /// A window manager holds the window.
    held: bool = false,
    /// Where the window was as it was last asked to move. Found there
    /// still, the manager hasn't moved it: `spot` is where it belongs. Null
    /// once it has been seen anywhere else.
    from: ?[2]c_int = null,
    /// Where it was last sent, until it is seen there.
    sent: ?Sent = null,
    /// The manager takes a place for the window's own corner, not its
    /// frame's: i3 does, which shows where it draws a border.
    inner: bool = false,

    /// A move on its way: where from, at what time (`clock.now`), and where
    /// one before it goes that hasn't been seen to arrive either.
    pub const Sent = struct { to: [2]c_int, from: Corners, at: f64, before: ?[2]c_int = null };

    /// How long a manager may take over a move, in seconds: a user takes
    /// longer to get hold of the window.
    const on_its_way = 0.25;

    /// Its frame's corner on the screen, and its own.
    pub const Corners = struct { outer: [2]c_int, inside: [2]c_int };

    /// The window is on the screen, there: which of the two is its place.
    pub fn seen(p: *Place, at: Corners) [2]c_int {
        const outer, const inside = .{ at.outer, at.inside };
        // Not moved yet, or only by the move before, it says nothing of how
        // the manager takes a place, though sent as far as its border is
        // wide it seems to be there.
        if (p.sent) |sent| if (!std.meta.eql(at, sent.from)) {
            const by_frame = std.meta.eql(outer, sent.to);
            const other = if (by_frame) inside else outer;
            const early = if (sent.before) |before| std.meta.eql(other, before) else false;
            if ((by_frame or std.meta.eql(inside, sent.to)) and !early) {
                p.inner = !by_frame;
                p.sent = null;
            }
        };
        const here = if (p.inner) inside else outer;
        if (p.from) |from| if (!std.meta.eql(from, here)) {
            p.from = null;
        };
        return here;
    }

    /// The window is about to be moved to `to`, from where it is.
    pub fn sending(p: *Place, to: [2]c_int, from: Corners, now: f64) void {
        // Read first: the new one is written where it is.
        const before = if (p.sent) |sent| sent.to else null;
        p.sent = .{ .to = to, .from = from, .at = now, .before = before };
    }

    /// The app asks for `spot`, with the window at `at`; null while hidden.
    pub fn ask(p: *Place, spot: Spot, at: ?[2]c_int) void {
        p.spot = spot;
        p.from = at;
    }

    /// A manager says it holds the window, now at `at`: where to move it,
    /// the first time it does.
    pub fn taken(p: *Place, at: ?[2]c_int) ?Spot {
        if (p.held) return null;
        p.held = true;
        p.from = at;
        return p.spot;
    }

    /// The manager lets go of the window, which is still to be shown: it was
    /// slow about an earlier hide, and will take it on again.
    pub fn released(p: *Place) void {
        p.held = false;
    }

    /// The window is about to be hidden, at `at`: where to show it again.
    pub fn keep(p: *Place, at: ?[2]c_int, now: f64) void {
        if (!p.held) return;
        const here = at orelse return;
        // Where it is isn't where it belongs: `spot` is.
        if (p.from != null) return;
        if (p.sent) |sent| if (now - sent.at < on_its_way) return;
        p.spot = .{ .pixels = here };
    }

    pub fn hidden(p: *Place) void {
        p.held = false;
        p.from = null;
        p.sent = null;
    }
};

/// How much of a window has to be on a monitor for the user to reach it.
const reachable = 32;

/// `at`, for a window of `size`: as it is where enough of the window is on
/// one of `monitors` (x, y, width, height), and otherwise all of it on the
/// nearest. A window comes back to where it was hidden, and its monitor may
/// be gone by then.
pub fn onScreen(monitors: []const [4]c_int, at: [2]c_int, size: [2]c_int) [2]c_int {
    var best: ?[2]c_int = null;
    var least: i64 = std.math.maxInt(i64);
    for (monitors) |m| {
        var fits = true;
        var moved: [2]c_int = undefined;
        var away: i64 = 0;
        for (0..2) |k| {
            const shown = @min(at[k] + size[k], m[k] + m[k + 2]) - @max(at[k], m[k]);
            if (shown < @min(reachable, size[k])) fits = false;
            moved[k] = std.math.clamp(at[k], m[k], @max(m[k], m[k] + m[k + 2] - size[k]));
            away += @intCast(@abs(@as(i64, moved[k]) - at[k]));
        }
        if (fits) return at;
        if (away < least) {
            least = away;
            best = moved;
        }
    }
    return best orelse at;
}

/// The top left of a window of `size` in the middle of `monitor` (x, y,
/// width, height), and of its top left where it is larger.
pub fn middle(monitor: [4]c_int, size: [2]c_int) [2]c_int {
    return .{
        monitor[0] + @max(0, @divTrunc(monitor[2] - size[0], 2)),
        monitor[1] + @max(0, @divTrunc(monitor[3] - size[1], 2)),
    };
}

const testing = std.testing;

test "a place in points is the X server's pixels, within what it can hold" {
    try testing.expectEqual(@as(i32, 40), pixels(40.4, 1));
    try testing.expectEqual(@as(i32, 81), pixels(40.4, 2));
    try testing.expectEqual(@as(i32, -1280), pixels(-1280, 1));
    try testing.expectEqual(@as(i32, 32767), pixels(1e9, 1));
    try testing.expectEqual(@as(i32, 0), pixels(std.math.nan(f64), 1));
}

test "an overlay goes where it was asked until a manager holds it, then where the user puts it" {
    const asked: Spot = .{ .points = .{ 40, 60 } };
    var p: Place = .{};
    p.ask(asked, null);
    // Placed by the manager as it takes the window on, and moved after.
    try testing.expectEqual(asked, p.taken(.{ 520, 350 }).?);
    _ = p.seen(.{ .outer = .{ 40, 60 }, .inside = .{ 40, 60 } });
    // It says so again, back from another desktop: nothing moves.
    try testing.expectEqual(null, p.taken(.{ 40, 60 }));
    // The user drags it; hidden and shown, it is there again.
    p.keep(p.seen(.{ .outer = .{ 300, 400 }, .inside = .{ 300, 400 } }), 0);
    p.hidden();
    try testing.expectEqual(Spot{ .pixels = .{ 300, 400 } }, p.taken(.{ 0, 0 }).?);
    // Dragged to the very place the manager had first put it: still a drag.
    _ = p.seen(.{ .outer = .{ 300, 400 }, .inside = .{ 300, 400 } });
    p.keep(p.seen(.{ .outer = .{ 0, 0 }, .inside = .{ 0, 0 } }), 0);
    try testing.expectEqual(Spot{ .pixels = .{ 0, 0 } }, p.spot.?);
}

test "a place is the frame's corner, or the window's own where the manager takes it for that" {
    var p: Place = .{};
    // Awesome: sent to 40, 60, the frame is there and the window inside it.
    const first: Place.Corners = .{ .outer = .{ 520, 350 }, .inside = .{ 521, 375 } };
    p.sending(.{ 40, 60 }, first, 0);
    try testing.expectEqual([2]c_int{ 520, 350 }, p.seen(first));
    try testing.expectEqual([2]c_int{ 40, 60 }, p.seen(.{ .outer = .{ 40, 60 }, .inside = .{ 41, 85 } }));
    try testing.expectEqual([2]c_int{ 90, 30 }, p.seen(.{ .outer = .{ 90, 30 }, .inside = .{ 91, 55 } }));
    // Sent by just its border, and read before it has moved.
    const still: Place.Corners = .{ .outer = .{ 300, 300 }, .inside = .{ 301, 301 } };
    p.sending(.{ 301, 301 }, still, 0);
    try testing.expectEqual([2]c_int{ 300, 300 }, p.seen(still));
    try testing.expectEqual([2]c_int{ 301, 301 }, p.seen(.{ .outer = .{ 301, 301 }, .inside = .{ 302, 302 } }));
    // i3 with a border of 3: the window is there, and its frame outside.
    p.sending(.{ 40, 60 }, first, 0);
    try testing.expectEqual([2]c_int{ 40, 60 }, p.seen(.{ .outer = .{ 37, 57 }, .inside = .{ 40, 60 } }));
    try testing.expectEqual([2]c_int{ 90, 30 }, p.seen(.{ .outer = .{ 87, 27 }, .inside = .{ 90, 30 } }));
    // Two moves at once, a border apart: there by the first of them only.
    p.sending(.{ 200, 200 }, .{ .outer = .{ 87, 27 }, .inside = .{ 90, 30 } }, 0);
    p.sending(.{ 197, 197 }, .{ .outer = .{ 87, 27 }, .inside = .{ 90, 30 } }, 0);
    try testing.expectEqual([2]c_int{ 200, 200 }, p.seen(.{ .outer = .{ 197, 197 }, .inside = .{ 200, 200 } }));
    try testing.expectEqual([2]c_int{ 197, 197 }, p.seen(.{ .outer = .{ 194, 194 }, .inside = .{ 197, 197 } }));
}

test "hidden while a move is on its way, a window belongs where it was going" {
    const at = struct {
        fn at(x: c_int, y: c_int) Place.Corners {
            return .{ .outer = .{ x, y }, .inside = .{ x, y } };
        }
    }.at;
    var p: Place = .{ .held = true };
    // Two moves, of which the manager has made the first as it is hidden.
    p.ask(.{ .points = .{ 100, 100 } }, p.seen(at(0, 0)));
    p.sending(.{ 100, 100 }, at(0, 0), 5);
    p.ask(.{ .points = .{ 200, 200 } }, p.seen(at(0, 0)));
    p.sending(.{ 200, 200 }, at(0, 0), 5);
    p.keep(p.seen(at(100, 100)), 5.01);
    try testing.expectEqual(Spot{ .points = .{ 200, 200 } }, p.spot.?);
    // Not where it was sent, long after: the manager's answer, or the user's.
    p.keep(p.seen(at(100, 100)), 6);
    try testing.expectEqual(Spot{ .pixels = .{ 100, 100 } }, p.spot.?);
}

test "an overlay hidden before the manager has moved it still goes where it was asked" {
    const asked: Spot = .{ .points = .{ 40, 60 } };
    var p: Place = .{};
    p.ask(asked, null);
    // Shown and hidden before any manager took it on.
    p.keep(.{ 0, 0 }, 0);
    p.hidden();
    try testing.expectEqual(asked, p.spot.?);
    // Taken on, asked elsewhere, and hidden before it has moved.
    _ = p.taken(.{ 520, 350 });
    p.ask(.centered, .{ 40, 60 });
    p.keep(.{ 40, 60 }, 0);
    p.hidden();
    try testing.expectEqual(Spot.centered, p.spot.?);
    // A manager slow to let go of it as it was: it takes the window on twice.
    try testing.expectEqual(Spot.centered, p.taken(.{ 0, 0 }).?);
    p.released();
    try testing.expectEqual(Spot.centered, p.taken(.{ 9, 9 }).?);
}

test "a window comes back where enough of it is on a monitor, else onto the nearest" {
    const two = [_][4]c_int{ .{ 0, 0, 1280, 800 }, .{ 1280, 0, 1280, 800 } };
    const size: [2]c_int = .{ 240, 100 };
    try testing.expectEqual([2]c_int{ 1700, 300 }, onScreen(&two, .{ 1700, 300 }, size));
    try testing.expectEqual([2]c_int{ 1040, 300 }, onScreen(two[0..1], .{ 1700, 300 }, size));
    // Half off an edge is where the user put it; a sliver isn't reachable.
    try testing.expectEqual([2]c_int{ -120, 750 }, onScreen(two[0..1], .{ -120, 750 }, size));
    try testing.expectEqual([2]c_int{ 1040, 300 }, onScreen(two[0..1], .{ 1256, 300 }, size));
    try testing.expectEqual([2]c_int{ 0, 41 }, onScreen(two[0..1], .{ -484, 41 }, size));
    // A window smaller than that has to be all there; one larger starts at the corner.
    try testing.expectEqual([2]c_int{ 1270, 5 }, onScreen(two[0..1], .{ 1270, 5 }, .{ 10, 10 }));
    try testing.expectEqual([2]c_int{ 0, 0 }, onScreen(two[0..1], .{ 5000, 5000 }, .{ 2000, 2000 }));
    try testing.expectEqual([2]c_int{ 7, 7 }, onScreen(&.{}, .{ 7, 7 }, size));
}

test "the middle of a monitor, wherever it is" {
    try testing.expectEqual([2]c_int{ 520, 350 }, middle(.{ 0, 0, 1280, 800 }, .{ 240, 100 }));
    try testing.expectEqual([2]c_int{ -1400, 150 }, middle(.{ -1920, 0, 1280, 400 }, .{ 240, 100 }));
    try testing.expectEqual([2]c_int{ 1280, 0 }, middle(.{ 1280, 0, 200, 80 }, .{ 240, 100 }));
}
