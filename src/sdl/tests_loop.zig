//! The SDL host's loop and window, end to end on SDL's offscreen driver
//! (`tests_sdl.zig` has what the tests share): wakes from other threads,
//! a hidden window, pacing, and what reaches the window.
const std = @import("std");
const c = @import("c.zig");
const sdl = @import("sdl.zig");
const shared = @import("tests_sdl.zig");
const Remote = shared.Remote;
const open = shared.open;
const openCpu = shared.openCpu;
const push = shared.push;
const tap = shared.tap;
const windowEvent = shared.windowEvent;

test "a wake from another thread draws one frame, then the loop idles" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    const before = state.frames;
    try std.testing.expect(s.next == .none);
    const t = try std.Thread.spawn(.{}, sdl.Surface.wake, .{s});
    t.join();
    _ = s.pump();
    // On a window system a late event of the window's may draw one more.
    try std.testing.expect(state.frames > before);
    if (offscreen(s)) try std.testing.expectEqual(before + 1, state.frames);
    // Nothing owed: the loop waits for an event, however long.
    _ = s.pump();
    if (offscreen(s)) try std.testing.expectEqual(before + 1, state.frames);
    try std.testing.expect(s.next == .none);
    _ = showLooks(s);
    try std.testing.expectEqual(@as(c_int, -1), @import("loop.zig").timeout(s));
}

/// Waits out the looks after the first frame, with an SDL that has them
/// (`Waker.swap_resizes`: 2.0.14 on Wayland), and what they learn. How
/// many times the window was drawn meanwhile.
fn showLooks(s: *sdl.Surface) u32 {
    var presents: u32 = 0;
    var quiet: u32 = 0;
    for (0..200) |_| {
        const last = s.last_present;
        _ = s.pump();
        if (s.last_present != last) presents += 1;
        quiet = if (@import("loop.zig").timeout(s) == -1) quiet + 1 else 0;
        if (quiet == 2) break;
        // With nothing due a wait would have no end.
        if (quiet == 0) s.wait();
    }
    return presents;
}

fn offscreen(s: *sdl.Surface) bool {
    return std.mem.eql(u8, s.videoDriver(), "offscreen");
}

test "an SDL that tells of a new size only as it swaps has the first frame shown again, and then rests" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    _ = showLooks(s);
    const frames = state.frames;
    // As the loop starts on Wayland with SDL 2.0.14.
    s.waker.swap_resizes = true;
    s.waker.shown_again = 0;
    s.waker.first_present = @import("../ui/clock.zig").now();
    _ = s.pump();
    const ms = @import("loop.zig").timeout(s);
    try std.testing.expect(ms > 0 and ms <= 100);
    const presents = showLooks(s);
    // Another frame of the app's needs none: its swap tells of the size.
    s.pending = true;
    const after = showLooks(s);
    if (!offscreen(s)) return;
    try std.testing.expectEqual(@as(u32, 3), presents);
    try std.testing.expectEqual(@as(u32, 1), after);
    // Nothing was built for them: the frame shown is the last one.
    try std.testing.expectEqual(frames + 1, state.frames);
}

test "a hidden window draws nothing and waits, whatever wakes it; shown, it draws" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    windowEvent(s, c.WINDOWEVENT_MINIMIZED);
    const before = state.frames;
    s.wake();
    for (0..5) |_| _ = s.pump();
    try std.testing.expectEqual(before, state.frames);
    // Only an event ends the wait: no spinning on the owed frame.
    try std.testing.expectEqual(@as(c_int, -1), @import("loop.zig").timeout(s));
    windowEvent(s, c.WINDOWEVENT_RESTORED);
    try std.testing.expectEqual(before + 1, state.frames);
}

test "what moves with the clock is paced when no swap waits for the display" {
    var state: Remote = .{ .spins = true };
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    const before = state.frames;
    // Far more turns of the loop than beats pass in the time they take.
    const clock = @import("../ui/clock.zig");
    const from = clock.now();
    for (0..200) |_| _ = s.pump();
    const beats: u32 = @intFromFloat((clock.now() - from) * 60);
    try std.testing.expect(state.frames - before <= beats + 2);
}

test "a wake that lands after the loop looked leaves no readable eventfd behind" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    // The loop's wait on a socket, without one: the eventfd alone.
    try std.testing.expect(s.waker.listen());
    _ = s.waker.take();
    // `wake` had set `queued` and not yet written when the loop took it.
    s.waker.queued.store(true, .release);
    try std.testing.expect(s.waker.take());
    const one: u64 = 1;
    _ = std.c.write(s.waker.fd, std.mem.asBytes(&one), 8);
    // That wake was taken: its late write is no second one, and is read.
    try std.testing.expect(!s.waker.take());
    var fds = [_]std.c.pollfd{.{ .fd = s.waker.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));
    // And a wake after that is a wake.
    const before = state.frames;
    s.wake();
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 0));
    _ = s.pump();
    try std.testing.expect(state.frames > before);
}

test "no wake is lost to a loop that takes wakes as fast as they come" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    try std.testing.expect(s.waker.listen());
    const Hammer = struct {
        stop: std.atomic.Value(bool) = .init(false),
        fn run(h: *@This(), w: *sdl.Surface) void {
            while (!h.stop.load(.acquire)) w.wake();
        }
    };
    var hammer: Hammer = .{};
    const t = try std.Thread.spawn(.{}, Hammer.run, .{ &hammer, s });
    defer t.join();
    defer hammer.stop.store(true, .release);
    // A wake between the loop's two steps once left `queued` set over an
    // empty eventfd, and every wake after it wrote nothing.
    var fds = [_]std.c.pollfd{.{ .fd = s.waker.fd, .events = std.c.POLL.IN, .revents = 0 }};
    for (0..20000) |_| {
        try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 2000));
        _ = s.waker.take();
    }
}

test "an SDL event pushed from another thread wakes a loop that waits in poll" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    try std.testing.expect(s.waker.listen());
    _ = s.waker.take();
    const Pusher = struct {
        fn run(kind: u32) void {
            var e = std.mem.zeroes(c.Event);
            e.kind = kind;
            _ = c.api.SDL_PushEvent(&e);
        }
    };
    // The loop's own events are not wakes: the eventfd stays quiet.
    Pusher.run(c.USEREVENT);
    var fds = [_]std.c.pollfd{.{ .fd = s.waker.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));
    _ = s.pump();
    const before = state.frames;
    const t = try std.Thread.spawn(.{}, Pusher.run, .{c.QUIT});
    defer t.join();
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&fds, 1, 5000));
    // SDL told the watch before it queued the event: the loop looks again
    // until it is there, and an event alone draws nothing.
    try std.testing.expect(s.waker.pushing.load(.acquire));
    var turns: u32 = 0;
    while (s.pump()) : (turns += 1) {
        try std.testing.expect(turns < 20);
        s.wait();
    }
    try std.testing.expectEqual(before, state.frames);
}

test "OpenGL ES clears a transparent window to nothing, premultiplied" {
    var state: Remote = .{};
    const s = try open(&state, .{ .transparent = true });
    defer s.destroy();
    if (s.glc == null) return shared.noGles();
    _ = s.pump();
    const pixels = try s.snapshot();
    defer pixels.deinit(std.testing.allocator);
    // The bottom right corner: no widget there.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pixels.bytes[pixels.bytes.len - 4 ..]);
}

test "many keys in one turn of the loop are one frame in the window" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{ .dpad = true });
    defer s.destroy();
    shared.settle(s, &state.frames);
    const shown = s.last_present;
    const before = state.frames;
    for (0..6) |_| push(s, c.KEYDOWN, c.K_DOWN);
    // Each key built its frames; none reached the window before the last.
    var e: c.Event = undefined;
    while (c.api.SDL_PollEvent(&e) != 0) @import("events.zig").handle(s, &e);
    try std.testing.expect(state.frames >= before + 6);
    try std.testing.expectEqual(shown, s.last_present);
    try std.testing.expect(s.unshown);
    _ = s.pump();
    try std.testing.expect(!s.unshown and s.last_present > shown);
}

test "a frame built before the window hid waits for it to show" {
    var state: Remote = .{};
    const s = try openCpu(&state, .{});
    defer s.destroy();
    shared.settle(s, &state.frames);
    const shown = s.last_present;
    push(s, c.KEYDOWN, c.K_TAB);
    windowEvent(s, c.WINDOWEVENT_HIDDEN);
    try std.testing.expectEqual(shown, s.last_present);
    try std.testing.expectEqual(@as(c_int, -1), @import("loop.zig").timeout(s));
    windowEvent(s, c.WINDOWEVENT_SHOWN);
    try std.testing.expect(s.last_present > shown);
}
