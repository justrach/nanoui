//! `shell.openUrlResult`'s platform-free part: the caller's callback and
//! the request that carries it to an answer that comes later.
//!
//! On iOS the system says whether it opened a URL only in a completion
//! handler, after `openURL:options:completionHandler:` has returned. The
//! request waiting for it is on the heap, owned by the handler's block,
//! and `finish` hands the answer to the caller and frees it, once. On the
//! other platforms the answer is known when the call returns, and `done`
//! is called before `openUrlResult` returns.
const std = @import("std");

/// Called once with whether the system opened the URL, on the main thread.
pub const Done = *const fn (ctx: ?*anyopaque, opened: bool) void;

/// An open waiting for its answer.
pub const Pending = struct {
    gpa: std.mem.Allocator,
    ctx: ?*anyopaque,
    done: Done,

    pub fn create(gpa: std.mem.Allocator, ctx: ?*anyopaque, done: Done) !*Pending {
        const p = try gpa.create(Pending);
        p.* = .{ .gpa = gpa, .ctx = ctx, .done = done };
        return p;
    }

    /// Frees the request, then calls `done` with `opened`: the request is
    /// gone before the caller's code runs, so `done` may open another.
    /// Call it exactly once.
    pub fn finish(p: *Pending, opened: bool) void {
        const ctx = p.ctx;
        const done = p.done;
        p.gpa.destroy(p);
        done(ctx, opened);
    }
};

const Seen = struct {
    calls: usize = 0,
    opened: ?bool = null,

    fn done(ctx: ?*anyopaque, opened: bool) void {
        const s: *Seen = @ptrCast(@alignCast(ctx.?));
        s.calls += 1;
        s.opened = opened;
    }
};

test "a pending open answers once and frees itself" {
    // The testing allocator fails the test if `finish` leaks the request.
    for ([_]bool{ true, false }) |answer| {
        var seen: Seen = .{};
        const p = try Pending.create(std.testing.allocator, &seen, Seen.done);
        try std.testing.expectEqual(@as(usize, 0), seen.calls);
        p.finish(answer);
        try std.testing.expectEqual(@as(usize, 1), seen.calls);
        try std.testing.expectEqual(answer, seen.opened.?);
    }
}

test "a pending open that can't be made calls nothing" {
    var seen: Seen = .{};
    try std.testing.expectError(error.OutOfMemory, Pending.create(std.testing.failing_allocator, &seen, Seen.done));
    try std.testing.expectEqual(@as(usize, 0), seen.calls);
}

/// The `done` a request may call when it starts a new one: what a caller
/// retrying in its callback does.
const Again = struct {
    seen: Seen = .{},
    left: usize,

    fn done(ctx: ?*anyopaque, opened: bool) void {
        const a: *Again = @ptrCast(@alignCast(ctx.?));
        Seen.done(&a.seen, opened);
        if (a.left == 0) return;
        a.left -= 1;
        const next = Pending.create(std.testing.allocator, a, Again.done) catch return;
        next.finish(false);
    }
};

test "done may start another open" {
    var again: Again = .{ .left = 2 };
    const p = try Pending.create(std.testing.allocator, &again, Again.done);
    p.finish(true);
    try std.testing.expectEqual(@as(usize, 3), again.seen.calls);
    try std.testing.expectEqual(false, again.seen.opened.?);
}
