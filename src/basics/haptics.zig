//! Taps of the haptic engine. Two kinds:
//!
//! - `perform`: what a drag's moment means, on every platform with one
//!   call: something lined up (`alignment`: snapped to a guide, a stop, a
//!   drop target), a discrete step (`level_change`) or neither (`generic`).
//!   On the Mac this is the Force Touch trackpad's click, AppKit's
//!   `NSHapticFeedbackManager`; on iOS UIKit's feedback generators; on
//!   Android the view's feedback. `detents.zig` says when a drag has landed,
//!   so it plays once per landing.
//! - `impact`, `selection`, `notify`: UIKit's three generators by name
//!   (iOS, Android).
//!
//! Nothing on platforms without one (Windows, Linux), with a mouse, or a
//! trackpad without Force Touch; the system's own setting ("Force Click and
//! haptic feedback" on the Mac, System Haptics on iOS) silences it too.
//! `setEnabled(false)` silences every call, for an app's preference. Calls
//! never block and never fail: a class or method the OS lacks is skipped.
const std = @import("std");
const builtin = @import("builtin");
const ios = builtin.os.tag == .ios;
const mac = builtin.os.tag == .macos;
const android = builtin.abi.isAndroid();
const feedback = if (android) @import("../android/haptics.zig") else struct {};
const effects = @import("../android/haptics_model.zig");
const objc = if (ios or mac) @import("../objc.zig") else struct {};

/// When a drag lands: `Detents`, `Steps` and `Zones`.
pub const detents = @import("detents.zig");
pub const Detents = detents.Detents;
pub const Steps = detents.Steps;
pub const Zones = detents.Zones;

pub const Impact = enum(c_long) { light = 0, medium = 1, heavy = 2, soft = 3, rigid = 4 };
pub const Notice = enum(c_long) { success = 0, warning = 1, failure = 2 };

/// What a tap means (AppKit's `NSHapticFeedbackPattern`, by value).
pub const Pattern = enum(c_long) {
    /// None of the others.
    generic = 0,
    /// Something lined up: a guide, a stop, a drop target.
    alignment = 1,
    /// A discrete step: a slot, a tick, a level.
    level_change = 2,
};

/// When the Mac plays it (`NSHapticFeedbackPerformanceTime`, by value).
/// Elsewhere taps play at once.
pub const Timing = enum(c_ulong) {
    /// AppKit's choice: at present, as `draw_completed`.
    default = 0,
    /// At once, not waiting for drawing.
    now = 1,
    /// When the next drawing pass is done, so the click and the snap on
    /// screen are felt together.
    draw_completed = 2,
};

pub const Options = struct { timing: Timing = .default };

var on: std.atomic.Value(bool) = .init(true);

/// Every call plays (the default), or none does: an app's preference.
pub fn setEnabled(enabled: bool) void {
    on.store(enabled, .monotonic);
}

pub fn isEnabled() bool {
    return on.load(.monotonic);
}

/// Where `perform` goes once enabled; tests put a recorder here.
var sink: *const fn (Pattern, Timing) void = play;

/// A tap for what a drag's moment means. From any thread: AppKit and
/// UIKit are called on the main one.
pub fn perform(pattern: Pattern, opts: Options) void {
    if (!isEnabled()) return;
    sink(pattern, opts.timing);
}

/// A drag has begun: get the engine ready, so the first tap is not late
/// (UIKit's `prepare`; nothing elsewhere, where none is needed).
pub fn prepare() void {
    if (!isEnabled() or !ios) return;
    onMain(0, prepareNow);
}

fn play(pattern: Pattern, timing: Timing) void {
    if (android) return switch (pattern) {
        .alignment => feedback.play(effects.ofImpact(.rigid)),
        .level_change => feedback.play(.tick),
        .generic => feedback.play(effects.ofImpact(.light)),
    };
    if (!(ios or mac)) return;
    onMain(hopContext(pattern, timing), playNow);
}

/// A pattern and timing as one nonzero word, for the hop to the main thread.
fn hopContext(pattern: Pattern, timing: Timing) usize {
    const p: usize = @intCast(@backingInt(pattern));
    const t: usize = @intCast(@backingInt(timing));
    return 1 + p + (t << 4);
}

/// Runs `work` with `ctx` now on the main thread, else queued to it.
fn onMain(ctx: usize, comptime work: fn (usize) void) void {
    const Hop = struct {
        fn run(p: ?*anyopaque) callconv(.c) void {
            work(@intFromPtr(p));
        }
    };
    if (objc.isMainThread()) return work(ctx);
    objc.dispatchMain(@ptrFromInt(ctx), Hop.run);
}

extern "c" fn objc_getClass(name: [*:0]const u8) ?objc.Class;

fn responds(target: anytype, selector: [:0]const u8) bool {
    return objc.msg(objc.BOOL, target, "respondsToSelector:", .{objc.sel(selector)});
}

const perform_sel = "performFeedbackPattern:performanceTime:";

/// The Mac's performer for the input device in use, asked for each time,
/// as AppKit says to (it changes with the trackpad); null without one.
fn performer() ?objc.Object {
    const cls = objc_getClass("NSHapticFeedbackManager") orelse return null;
    if (!responds(cls, "defaultPerformer")) return null;
    const p = objc.msg(?objc.Object, cls, "defaultPerformer", .{}) orelse return null;
    return if (responds(p, perform_sel)) p else null;
}

fn playNow(ctx: usize) void {
    const pattern: Pattern = @fromBackingInt(@as(c_long, @intCast((ctx - 1) & 0xf)));
    const timing: Timing = @fromBackingInt(@as(c_ulong, @intCast(ctx >> 4)));
    const pool = objc.Pool.push();
    defer pool.pop();
    if (mac) {
        const p = performer() orelse return;
        objc.msg(void, p, perform_sel, .{ @as(objc.NSInteger, @backingInt(pattern)), @as(objc.NSUInteger, @backingInt(timing)) });
        return;
    }
    const g = generator(pattern) orelse return;
    switch (pattern) {
        .level_change => objc.msg(void, g, "selectionChanged", .{}),
        .alignment, .generic => objc.msg(void, g, "impactOccurred", .{}),
    }
}

/// iOS: one generator per pattern, kept for the app's life so `prepare`
/// carries to the tap. Main thread only.
var generators: [3]?objc.Object = @splat(null);

fn generator(pattern: Pattern) ?objc.Object {
    const i: usize = @intCast(@backingInt(pattern));
    if (generators[i]) |g| return g;
    const g = switch (pattern) {
        .level_change => make("UISelectionFeedbackGenerator", null),
        // A snap to a guide: short and hard, as a latch.
        .alignment => make("UIImpactFeedbackGenerator", .rigid),
        .generic => make("UIImpactFeedbackGenerator", .light),
    } orelse return null;
    generators[i] = g;
    return g;
}

fn make(comptime name: [:0]const u8, style: ?Impact) ?objc.Object {
    const cls = objc_getClass(name) orelse return null;
    const fresh = objc.msg(?objc.Object, cls, "alloc", .{}) orelse return null;
    if (style) |s| return objc.msg(?objc.Object, fresh, "initWithStyle:", .{@as(objc.NSInteger, @backingInt(s))});
    return objc.msg(?objc.Object, fresh, "init", .{});
}

fn prepareNow(_: usize) void {
    if (!ios) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    for ([_]Pattern{ .alignment, .level_change }) |p| {
        if (generator(p)) |g| objc.msg(void, g, "prepare", .{});
    }
}

/// A physical tap of `weight`.
pub fn impact(weight: Impact) void {
    if (!isEnabled()) return;
    if (android) return feedback.play(effects.ofImpact(weight));
    if (!ios) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const g = objc.msg(objc.Object, objc.alloc("UIImpactFeedbackGenerator"), "initWithStyle:", .{@as(objc.NSInteger, @backingInt(weight))});
    defer objc.release(g);
    objc.msg(void, g, "impactOccurred", .{});
}

/// The light tick of a selection changing.
pub fn selection() void {
    if (!isEnabled()) return;
    if (android) return feedback.play(.tick);
    if (!ios) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const g = objc.new("UISelectionFeedbackGenerator");
    defer objc.release(g);
    objc.msg(void, g, "selectionChanged", .{});
}

/// A task's outcome: success, a warning, a failure.
pub fn notify(n: Notice) void {
    if (!isEnabled()) return;
    if (android) return feedback.play(effects.ofNotice(n));
    if (!ios) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const g = objc.new("UINotificationFeedbackGenerator");
    defer objc.release(g);
    objc.msg(void, g, "notificationOccurred:", .{@as(objc.NSInteger, @backingInt(n))});
}

test "no haptic engine: calls do nothing" {
    if (ios or android) return error.SkipZigTest;
    impact(.medium);
    selection();
    notify(.success);
}

const Recorder = struct {
    var taps: [8]struct { Pattern, Timing } = undefined;
    var n: usize = 0;
    fn record(p: Pattern, t: Timing) void {
        if (n < taps.len) taps[n] = .{ p, t };
        n += 1;
    }
};

test "perform: disabled, nothing reaches the platform; enabled, each tap once with its timing" {
    const saved = sink;
    defer sink = saved;
    defer setEnabled(true);
    sink = Recorder.record;
    Recorder.n = 0;
    setEnabled(false);
    try std.testing.expect(!isEnabled());
    perform(.alignment, .{});
    perform(.level_change, .{ .timing = .now });
    prepare();
    impact(.heavy);
    selection();
    notify(.failure);
    try std.testing.expectEqual(@as(usize, 0), Recorder.n);
    setEnabled(true);
    perform(.alignment, .{});
    perform(.level_change, .{ .timing = .now });
    try std.testing.expectEqual(@as(usize, 2), Recorder.n);
    try std.testing.expectEqual(Recorder.taps[0], .{ Pattern.alignment, Timing.default });
    try std.testing.expectEqual(Recorder.taps[1], .{ Pattern.level_change, Timing.now });
}

test "perform: AppKit's pattern and timing values" {
    // NSHapticFeedbackPattern and NSHapticFeedbackPerformanceTime.
    try std.testing.expectEqual(@as(c_long, 0), @backingInt(Pattern.generic));
    try std.testing.expectEqual(@as(c_long, 1), @backingInt(Pattern.alignment));
    try std.testing.expectEqual(@as(c_long, 2), @backingInt(Pattern.level_change));
    try std.testing.expectEqual(@as(c_ulong, 0), @backingInt(Timing.default));
    try std.testing.expectEqual(@as(c_ulong, 1), @backingInt(Timing.now));
    try std.testing.expectEqual(@as(c_ulong, 2), @backingInt(Timing.draw_completed));
}

test "perform: AppKit has the trackpad's performer and its method (not played)" {
    if (!mac) return error.SkipZigTest;
    const pool = objc.Pool.push();
    defer pool.pop();
    try std.testing.expect(objc_getClass("NSHapticFeedbackManager") != null);
    try std.testing.expect(performer() != null);
}

test "perform: UIKit has a generator for each pattern, and prepares them (not played)" {
    if (!ios) return error.SkipZigTest;
    const pool = objc.Pool.push();
    defer pool.pop();
    for ([_]Pattern{ .generic, .alignment, .level_change }) |p| {
        const g = generator(p) orelse return error.NoGenerator;
        try std.testing.expect(responds(g, "prepare"));
        try std.testing.expect(responds(g, if (p == .level_change) "selectionChanged" else "impactOccurred"));
        // Kept: asked again, the same generator.
        try std.testing.expectEqual(g, generator(p).?);
    }
    prepareNow(0);
}

test "perform: the main-thread hop carries every pattern and timing intact" {
    inline for (@typeInfo(Pattern).@"enum".field_names) |pn| inline for (@typeInfo(Timing).@"enum".field_names) |tn| {
        const p = @field(Pattern, pn);
        const t = @field(Timing, tn);
        const ctx = hopContext(p, t);
        try std.testing.expect(ctx != 0);
        try std.testing.expectEqual(p, @as(Pattern, @fromBackingInt(@as(c_long, @intCast((ctx - 1) & 0xf)))));
        try std.testing.expectEqual(t, @as(Timing, @fromBackingInt(@as(c_ulong, @intCast(ctx >> 4)))));
    };
}

test {
    _ = detents;
}
