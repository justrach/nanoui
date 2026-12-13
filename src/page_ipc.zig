//! Who in a page may call the app's services (`PageOptions.ipc`): decided
//! before a call is dispatched, the same on every platform.
const std = @import("std");

/// Which documents in a page may call bound services. The default lets
/// every one, as before; a call it refuses gets the error reply and never
/// reaches the service.
pub const PageIpc = struct {
    /// The origins that may call (`nanoui://localhost`,
    /// `https://app.example.com:8443`): a scheme, `://`, a host and a port
    /// if any, matched whole and without regard to case. A trailing `/` is
    /// ignored; no default port is implied (`https://a.com:443` is not
    /// `https://a.com`). Empty: any origin.
    origins: []const []const u8 = &.{},
    /// Refuse calls from subframes (iframes), whatever their origin.
    main_frame_only: bool = false,

    /// Whether a call from a document on `origin` (`Call.origin`) may be
    /// dispatched. An unknown origin ("") matches no entry.
    pub fn allows(self: PageIpc, origin: []const u8, is_main_frame: bool) bool {
        if (self.main_frame_only and !is_main_frame) return false;
        if (self.origins.len == 0) return true;
        for (self.origins) |entry| {
            const want = std.mem.trimEnd(u8, entry, "/");
            if (want.len > 0 and std.ascii.eqlIgnoreCase(want, origin)) return true;
        }
        return false;
    }
};

const testing = std.testing;

test "the default IPC policy allows every caller" {
    const p: PageIpc = .{};
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://evil.example", false));
    try testing.expect(p.allows("", true));
}

test "an IPC policy lets only a listed origin call, matched whole" {
    const p: PageIpc = .{ .origins = &.{ "nanoui://localhost", "https://app.example.com" } };
    try testing.expect(p.allows("nanoui://localhost", true));
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(!p.allows("https://evil.example", true));
    // No prefixes either way: a longer host, a shorter one, another scheme.
    try testing.expect(!p.allows("https://app.example.com.evil.example", true));
    try testing.expect(!p.allows("https://app.example.co", true));
    try testing.expect(!p.allows("http://app.example.com", true));
    try testing.expect(!p.allows("", true));
}

test "an IPC policy's origins match by port exactly" {
    const p: PageIpc = .{ .origins = &.{ "http://localhost:5173", "https://app.example.com" } };
    try testing.expect(p.allows("http://localhost:5173", true));
    try testing.expect(!p.allows("http://localhost", true));
    try testing.expect(!p.allows("http://localhost:51730", true));
    try testing.expect(!p.allows("https://app.example.com:443", true));
    try testing.expect(!p.allows("https://app.example.com:8443", true));
}

test "an IPC policy's origins ignore case and a trailing slash" {
    const p: PageIpc = .{ .origins = &.{"https://App.Example.com/"} };
    try testing.expect(p.allows("https://app.example.com", true));
    try testing.expect(p.allows("HTTPS://APP.EXAMPLE.COM", true));
    try testing.expect(!p.allows("https://app.example.com/x", true));
    // An empty entry is no origin at all.
    const empty: PageIpc = .{ .origins = &.{ "", "/" } };
    try testing.expect(!empty.allows("", true));
}

test "an IPC policy refuses subframes only when main_frame_only" {
    const any: PageIpc = .{ .origins = &.{"nanoui://localhost"} };
    try testing.expect(any.allows("nanoui://localhost", false));
    const main: PageIpc = .{ .origins = &.{"nanoui://localhost"}, .main_frame_only = true };
    try testing.expect(main.allows("nanoui://localhost", true));
    try testing.expect(!main.allows("nanoui://localhost", false));
    // Without a list of origins it still holds.
    const frames: PageIpc = .{ .main_frame_only = true };
    try testing.expect(frames.allows("https://evil.example", true));
    try testing.expect(!frames.allows("nanoui://localhost", false));
}
