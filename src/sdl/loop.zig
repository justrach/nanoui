//! A surface's loop: SDL's events, frames when they are due, and nothing
//! in between. Where SDL waits for events without polling (from 2.0.18)
//! the loop waits in SDL; before that `SDL_WaitEventTimeout` wakes every
//! millisecond (on X11, 2.0.16's sleeps through a SIGTERM instead), so
//! there the loop waits in `poll` on the window system's socket and an
//! eventfd that `wake` writes, and lets SDL read what came. A window with
//! no such socket (KMS/DRM, offscreen) waits as SDL does, which polls in
//! every SDL 2.
const std = @import("std");
const c = @import("c.zig");
const events = @import("events.zig");
const Native = @import("window.zig").Native;
const clock = @import("../ui/clock.zig");
const Surface = @import("surface.zig").Surface;

extern "c" fn eventfd(initval: c_uint, flags: c_int) c_int;
const EFD = std.os.linux.EFD;

/// Frames this far apart while something moves and no swap waits for the
/// display: the CPU renderer, or OpenGL ES without a swap interval.
pub const beat: f64 = 1.0 / 60.0;

/// SDL before 2.0.18 repeats a held key on Wayland itself, as it reads
/// events: the loop looks in this often while a key is down.
const repeat_ms: c_int = 20;

/// SDL tells of an event another thread pushes before it queues it, and
/// of nothing after: the loop looks for it this many times, `repeat_ms`
/// apart (a pushing thread kept off the CPU for longer than half a
/// second leaves its event to the next one).
const push_looks: u8 = 25;

/// When the loop shows the last frame again to learn the size its window
/// got (`Waker.swap_resizes`), in seconds from the first present.
const look_times = [_]f64{ 0.1, 0.4, 1.2 };

/// Wakes the surface's loop from any thread: SDL's own event, or the
/// eventfd the loop waits on beside the window system's socket.
pub const Waker = struct {
    /// SDL's event registered for wakes (0 when SDL had none left).
    kind: u32 = 0,
    /// The window in its window system: the socket the loop waits on in
    /// `poll`, and the Wayland surface a transparent window keeps clear.
    native: Native = .{},
    /// Written by `wake` when the loop waits in `poll`; -1: SDL's event.
    fd: c_int = -1,
    /// Another thread is pushing an event: SDL tells the watch before it
    /// queues the event, so the loop looks again shortly after.
    pushing: std.atomic.Value(bool) = .init(false),
    /// Short waits left to look for that event in (the loop's thread).
    looks: u8 = 0,
    /// The loop's thread: events it pushes itself are not wakes.
    owner: std.Thread.Id = 0,
    /// SDL repeats keys while its events are read (Wayland, before 2.0.18).
    client_repeat: bool = false,
    /// SDL tells of a new size only as it swaps (Wayland, before 2.0.16).
    /// The display gives a window its size as it maps, after the first swap,
    /// and an idle app makes no second one: the loop shows the first frame
    /// again a few times (`look_times`), and no more than that.
    swap_resizes: bool = false,
    /// When the first frame reached the window, with `swap_resizes`.
    first_present: f64 = 0,
    /// How many of `look_times` are past.
    shown_again: u8 = 0,
    /// A wake is on its way: more of them before it lands are one.
    queued: std.atomic.Value(bool) = .init(false),

    /// SDL's wake event, and where SDL's own wait polls, the window's
    /// socket to wait on instead.
    pub fn init(w: *Waker, window: *c.Window) void {
        const registered = c.api.SDL_RegisterEvents(1);
        w.kind = if (registered == std.math.maxInt(u32)) 0 else registered;
        var v: c.Version = undefined;
        c.api.SDL_GetVersion(&v);
        w.native = .of(window);
        const polls = "nanoui: SDL {d}.{d}.{d} without a socket to wait on: it polls while idle";
        // By the driver's name: the window's handles may not be had (a
        // libwayland-client that is SDL's own, not the system's).
        const wayland = isDriver("wayland");
        if (sdlWaits(v)) {
            if (w.kind == 0) std.log.warn("nanoui: SDL has no event left for wakes: frames come from input only", .{});
            // Any SDL 2's wait polls where the window system has no socket.
            if (!wayland and !isDriver("x11")) std.log.info(polls, .{ v.major, v.minor, v.patch });
            return;
        }
        if (!w.watch(window)) std.log.info(polls, .{ v.major, v.minor, v.patch });
        w.client_repeat = wayland;
        w.swap_resizes = wayland and v.patch < 16;
    }

    /// Waits on the window system's socket and an eventfd for wakes from
    /// now on, not in SDL; false where the window has no socket (KMS/DRM,
    /// offscreen). Before the loop runs and before any other thread wakes.
    pub fn watch(w: *Waker, window: *c.Window) bool {
        if (w.fd >= 0) return true;
        if (w.native.kind == .none) w.native = .of(window);
        if (w.native.socket < 0) return false;
        return w.listen();
    }

    /// The eventfd `wake` writes. SDL's own queue wakes nothing that
    /// waits in `poll`, so an event another thread pushes (an app's, or
    /// an SDL's that reports from threads of its own) is a wake too. On
    /// the thread that runs the loop.
    pub fn listen(w: *Waker) bool {
        if (w.fd >= 0) return true;
        const fd = eventfd(0, EFD.CLOEXEC | EFD.NONBLOCK);
        if (fd < 0) return false;
        w.fd = fd;
        w.owner = std.Thread.getCurrentId();
        c.api.SDL_AddEventWatch(pushed, w);
        return true;
    }

    /// SDL calls this on the thread that pushes an event. It ends the
    /// loop's wait and no more: an event is not a frame.
    fn pushed(ptr: ?*anyopaque, _: *c.Event) callconv(.c) c_int {
        const w: *Waker = @ptrCast(@alignCast(ptr.?));
        if (std.Thread.getCurrentId() != w.owner) {
            w.pushing.store(true, .release);
            w.ring();
        }
        return 0;
    }

    fn ring(w: *Waker) void {
        const one: u64 = 1;
        _ = std.c.write(w.fd, std.mem.asBytes(&one), 8);
    }

    pub fn deinit(w: *Waker) void {
        if (w.fd < 0) return;
        c.api.SDL_DelEventWatch(pushed, w);
        _ = std.c.close(w.fd);
        w.fd = -1;
    }

    pub fn wake(w: *Waker) void {
        if (w.queued.swap(true, .acq_rel)) return;
        if (w.fd >= 0) return w.ring();
        var e = std.mem.zeroes(c.Event);
        e.kind = w.kind;
        if (w.kind == 0 or c.api.SDL_PushEvent(&e) != 1) w.queued.store(false, .release);
    }

    /// Whether a wake came since the last call. The eventfd is emptied
    /// first and `queued` cleared after: a wake that lands between the
    /// two is seen now and at worst turns the loop once more for nothing.
    /// The other order would empty the eventfd under a `queued` left set,
    /// and no later wake would write.
    pub fn take(w: *Waker) bool {
        if (w.fd >= 0) {
            var n: u64 = 0;
            _ = std.c.read(w.fd, std.mem.asBytes(&n), 8);
        }
        return w.queued.swap(false, .acq_rel);
    }
};

fn isDriver(name: []const u8) bool {
    return std.mem.eql(u8, std.mem.span(c.api.SDL_GetCurrentVideoDriver() orelse return false), name);
}

/// Whether this SDL waits for events without waking every millisecond,
/// and wakes for a signal.
pub fn sdlWaits(v: c.Version) bool {
    return v.major > 2 or v.minor > 0 or v.patch >= 18;
}

/// Runs until the window closes or `quitLoop`.
pub fn run(s: *Surface) void {
    while (pump(s)) wait(s);
}

/// The events waiting, then a frame if one is due, then what was built
/// goes to the window: once, however many events built a frame (a swap
/// may wait for the display, and input must not queue behind it). False
/// once the loop should stop.
pub fn pump(s: *Surface) bool {
    var e: c.Event = undefined;
    // The pointer's moves in a row are one move, to where it is now.
    var motion: ?c.Event = null;
    // A wake's event that something else took out of SDL's queue (an app
    // that flushes it) must not hold back the wakes after it.
    if (s.waker.fd < 0) s.waker.queued.store(false, .release);
    while (c.api.SDL_PollEvent(&e) != 0) {
        if (e.kind == c.MOUSEMOTION) {
            motion = e;
            continue;
        }
        if (motion) |*m| events.handle(s, m);
        motion = null;
        events.handle(s, &e);
        if (s.quit.load(.acquire)) return false;
    }
    if (motion) |*m| events.handle(s, m);
    if (s.waker.fd >= 0 and s.waker.take()) s.pending = true;
    if (s.pending or due(s, clock.now())) _ = s.frame();
    if (lookAt(s)) |at| if (s.canDraw() and clock.now() >= at) {
        s.waker.shown_again += 1;
        s.unshown = true;
    };
    s.show();
    if (s.waker.swap_resizes and s.waker.first_present == 0) s.waker.first_present = s.last_present;
    return !s.quit.load(.acquire);
}

/// When to show the last frame again next (`Waker.swap_resizes`), if at all.
fn lookAt(s: *const Surface) ?f64 {
    const w = &s.waker;
    if (!w.swap_resizes or w.first_present == 0 or w.shown_again == look_times.len) return null;
    return w.first_present + look_times[w.shown_again];
}

/// A frame's time came: the next beat, or the later one a view asked for.
fn due(s: *Surface, now: f64) bool {
    if (!s.canDraw()) return false;
    return switch (s.next) {
        .beat => s.vsync or now >= s.beat_at,
        .later => now >= s.next_at,
        .none => false,
    };
}

/// Waits for an event, a wake or the next frame's time, whichever is
/// first; `run` is `pump` and this in turn. An app with its own loop that
/// has nothing else to wait for calls it between pumps.
pub fn wait(s: *Surface) void {
    var ms = timeout(s);
    if (ms == 0) return;
    var e: c.Event = undefined;
    if (s.waker.fd >= 0) {
        // The frame's swap may have read the socket: what it left in the
        // window system's queue is handled now, not after the next event.
        if (c.api.SDL_PollEvent(&e) != 0) return events.handle(s, &e);
        if (s.waker.client_repeat and (ms < 0 or ms > repeat_ms) and keyHeld()) ms = repeat_ms;
        if (s.waker.pushing.swap(false, .acq_rel)) s.waker.looks = push_looks;
        if (s.waker.looks > 0) {
            s.waker.looks -= 1;
            if (ms < 0 or ms > repeat_ms) ms = repeat_ms;
        }
        if (!s.waker.native.beginWait()) return;
        defer s.waker.native.endWait();
        // Replies SDL queued while it read (a pong, a configure's ack).
        s.waker.native.flush();
        if (s.waker.native.readAhead()) return;
        var fds = [_]std.c.pollfd{
            .{ .fd = s.waker.native.socket, .events = std.c.POLL.IN, .revents = 0 },
            .{ .fd = s.waker.fd, .events = std.c.POLL.IN, .revents = 0 },
        };
        _ = std.c.poll(&fds, fds.len, ms);
        return;
    }
    if (c.api.SDL_WaitEventTimeout(&e, ms) != 0) events.handle(s, &e);
}

/// Whether SDL has a key down (any key: one that doesn't repeat too): its
/// own state, which it also clears when the keyboard goes to another
/// window.
fn keyHeld() bool {
    var count: c_int = 0;
    const state = c.api.SDL_GetKeyboardState(&count);
    return std.mem.indexOfScalar(u8, state[0..@intCast(@max(count, 0))], 1) != null;
}

/// Milliseconds until the next frame: 0 now, -1 none (only an event). A
/// window that can't be seen waits for the event that shows it.
pub fn timeout(s: *Surface) c_int {
    if (!s.canDraw()) return -1;
    if (s.pending or s.unshown) return 0;
    const now = clock.now();
    const never = std.math.inf(f64);
    const next: f64 = switch (s.next) {
        .beat => if (s.vsync) return 0 else s.beat_at,
        .later => s.next_at,
        .none => never,
    };
    const at = @min(next, lookAt(s) orelse never);
    if (at == never) return -1;
    const left = at - now;
    if (left <= 0) return 0;
    return @intFromFloat(@ceil(@min(left, 3600) * 1000));
}

test "which SDL waits without polling" {
    try std.testing.expect(!sdlWaits(.{ .major = 2, .minor = 0, .patch = 14 }));
    try std.testing.expect(!sdlWaits(.{ .major = 2, .minor = 0, .patch = 16 }));
    try std.testing.expect(sdlWaits(.{ .major = 2, .minor = 0, .patch = 18 }));
    try std.testing.expect(sdlWaits(.{ .major = 2, .minor = 32, .patch = 4 }));
}
