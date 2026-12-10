//! Developer-only call sites for frame requests. Each UI context owns a
//! bounded set. Nothing logs or schedules additional frames while idle.
const std = @import("std");
const enabled = @import("builtin").os.tag == .macos;

const Kind = enum { animation, timer };

pub const Trace = struct {
    const capacity = 64;
    const Site = struct { address: usize, kind: Kind };

    sites: [capacity]Site = undefined,
    len: usize = 0,

    pub fn fromEnvironment(gpa: std.mem.Allocator) ?*Trace {
        if (comptime !enabled) return null;
        const value = std.c.getenv("NANOUI_DEBUG_WAKES") orelse return null;
        if (!std.mem.eql(u8, std.mem.span(value), "1")) return null;
        const trace = gpa.create(Trace) catch return null;
        trace.* = .{};
        return trace;
    }

    fn remember(trace: *Trace, address: usize, kind: Kind) bool {
        if (trace.len == trace.sites.len) return false;
        for (trace.sites[0..trace.len]) |site| {
            if (site.address == address and site.kind == kind) return false;
        }
        trace.sites[trace.len] = .{ .address = address, .kind = kind };
        trace.len += 1;
        return true;
    }

    pub fn note(trace: *Trace, address: usize, kind: Kind, seconds: f32) void {
        if (comptime !enabled) return;
        if (!trace.remember(address, kind)) return;
        // Apps using the precompiled runtime can omit Zig's debug I/O.
        var buffer: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "nanoui wake {s} at 0x{x} in {d}s\n", .{ @tagName(kind), address, seconds }) catch return;
        _ = std.c.write(std.c.STDERR_FILENO, line.ptr, line.len);
    }
};

test "wake trace reports distinct request sources and stops at capacity" {
    var trace: Trace = .{};
    try std.testing.expect(trace.remember(1, .animation));
    try std.testing.expect(!trace.remember(1, .animation));
    try std.testing.expect(trace.remember(1, .timer));
    for (2..Trace.capacity) |address| try std.testing.expect(trace.remember(address, .animation));
    try std.testing.expect(!trace.remember(Trace.capacity, .timer));
    try std.testing.expectEqual(Trace.capacity, trace.len);
}
