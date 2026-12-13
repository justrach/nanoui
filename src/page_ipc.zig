//! Who in a page may call the app's services (`PageOptions.ipc_policy`):
//! decided before a call is dispatched, the same on every platform.
const std = @import("std");
const page_request = @import("page_request.zig");

/// Which documents in a page may call bound services. A call it refuses
/// gets the error reply and never reaches the service.
pub const PageIpcPolicy = struct {
    /// The origins that may call (`nanoui://localhost`,
    /// `https://app.example.com:8443`), compared as `page_request.sameOrigin`
    /// compares them: scheme, host without regard to case, and port, a
    /// default one implied. Empty: any origin.
    origins: []const []const u8 = &.{},
    /// Refuse calls from subframes (iframes), whatever their origin.
    main_frame_only: bool = false,

    /// Whether a call from a document on `origin` (`Call.origin`) may be
    /// dispatched. An unknown origin ("") is none of `origins`.
    pub fn allows(self: PageIpcPolicy, origin: []const u8, is_main_frame: bool) bool {
        if (self.main_frame_only and !is_main_frame) return false;
        if (self.origins.len == 0) return true;
        // `sameOrigin` would read "" as a path on nanoui's own origin.
        if (origin.len == 0) return false;
        for (self.origins) |entry| if (page_request.sameOrigin(entry, origin)) return true;
        return false;
    }
};

const testing = std.testing;

test "an IPC policy without origins allows any caller" {
    const p: PageIpcPolicy = .{};
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://evil.example", false));
    try testing.expect(p.allows("", true));
}

test "an IPC policy lets only a listed origin call, matched whole" {
    const p: PageIpcPolicy = .{ .origins = &.{ "nanoui://localhost", "https://app.example.com" } };
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(!p.allows("https://evil.example", true));
    // No prefixes either way: a longer host, a shorter one, another scheme.
    try testing.expect(!p.allows("https://app.example.com.evil.example", true));
    try testing.expect(!p.allows("https://app.example.co", true));
    try testing.expect(!p.allows("http://app.example.com", true));
    try testing.expect(!p.allows("", true));
}

test "an IPC policy's origins compare ports as sameOrigin does" {
    const p: PageIpcPolicy = .{ .origins = &.{ "http://localhost:5173", "https://app.example.com" } };
    try testing.expect(p.allows("http://localhost:5173", true));
    try testing.expect(!p.allows("http://localhost", true));
    try testing.expect(!p.allows("http://localhost:51730", true));
    try testing.expect(p.allows("https://app.example.com:443", true));
    try testing.expect(!p.allows("https://app.example.com:8443", true));
}

test "an IPC policy's origins ignore case and a trailing slash" {
    const p: PageIpcPolicy = .{ .origins = &.{"https://App.Example.com/"} };
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(p.allows("HTTPS://APP.EXAMPLE.COM", true));
    // An unknown origin is none of them, even nanoui's own.
    const own: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(!own.allows("", true));
}

test "an IPC policy refuses subframes only when main_frame_only" {
    const any: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(any.allows("nanoui://localhost", false));
    const main: PageIpcPolicy = .{ .origins = &.{"nanoui://localhost"}, .main_frame_only = true };
    try testing.expect(main.allows("nanoui://localhost", true));
    try testing.expect(!main.allows("nanoui://localhost", false));
    // Without a list of origins it still holds.
    const frames: PageIpcPolicy = .{ .main_frame_only = true };
    try testing.expect(frames.allows("https://evil.example", true));
    try testing.expect(!frames.allows("nanoui://localhost", false));
}
