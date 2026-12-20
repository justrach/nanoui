//! What Linux and Windows share for `App.Options`' hooks, platform-free and
//! tested on every host: the URLs a launch carries (`on_open_urls`), and
//! whether the app is active (`on_active`).
//!
//! The command line is anyone's to write, so a launch's arguments are
//! untrusted: only those that are plainly URLs are handed on, whole, and
//! nothing else is read from them.
const std = @import("std");

/// The arguments that are URLs (`scheme://…`, the scheme two or more
/// letters, digits, `+`, `-` or `.` from a letter: never a drive's `C:\`,
/// a relative path or a `--flag=…`), copied: what a scheme handler's
/// launch carries (`app "scheme://…"`, a desktop entry's `%u`). The
/// program's own name is not. Paths stay the app's to read.
pub fn urlArgs(gpa: std.mem.Allocator, args: []const [:0]const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |u| gpa.free(u);
        out.deinit(gpa);
    }
    for (args, 0..) |arg, i| {
        if (i == 0 or !isUrl(arg)) continue;
        try out.append(gpa, try gpa.dupe(u8, arg));
    }
    return out.toOwnedSlice(gpa);
}

/// Frees what `urlArgs` returned.
pub fn freeUrls(gpa: std.mem.Allocator, urls: [][]u8) void {
    for (urls) |u| gpa.free(u);
    if (urls.len > 0) gpa.free(urls);
}

/// A URL, as `urlArgs` takes one: a scheme, `://`, something after it;
/// valid UTF-8 with no control bytes (a newline or an escape would reach
/// the app's logs and terminals as they are).
pub fn isUrl(arg: []const u8) bool {
    const at = std.mem.indexOf(u8, arg, "://") orelse return false;
    if (at < 2 or !std.ascii.isAlphabetic(arg[0])) return false;
    for (arg[0..at]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    if (arg.len <= at + 3) return false;
    for (arg) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(arg);
}

/// Whether the app is active, from what its windows say one at a time:
/// `set` gives the new state only when it changed, so the hook hears each
/// change once however many windows report it.
pub const Active = struct {
    now: bool = false,

    pub fn set(self: *Active, active: bool) ?bool {
        if (active == self.now) return null;
        self.now = active;
        return active;
    }
};

test "a launch's URLs are its scheme:// arguments" {
    const gpa = std.testing.allocator;
    const urls = try urlArgs(gpa, &.{ "C:\\app.exe", "alchemist://open?project=1", "--nanoui-hidden", "C:\\x\\y.mov", "https://example.com/a", "x://", "1a://b", "file:///tmp/a%20b.txt" });
    defer freeUrls(gpa, urls);
    try std.testing.expectEqual(@as(usize, 3), urls.len);
    try std.testing.expectEqualStrings("alchemist://open?project=1", urls[0]);
    try std.testing.expectEqualStrings("https://example.com/a", urls[1]);
    try std.testing.expectEqualStrings("file:///tmp/a%20b.txt", urls[2]);
}

test "hostile arguments are not URLs: empty, relative paths, flags, control and invalid bytes" {
    const not = [_][]const u8{
        "",
        "://",
        "a://",
        "./relative/path",
        "../up://x",
        "dir/sub://x",
        "relative.txt",
        "~/notes://x",
        "--open=https://example.com",
        "-https://example.com",
        " https://example.com",
        "https://exa\nmple.com",
        "https://example.com/\x1b[31m",
        "https://example.com/\x7f",
        "https://example.com/\xff\xfe",
        "https://example.com/\xc3",
        "https://example.com/\xed\xa0\x80", // a lone surrogate, as WTF-8 carries one
        "ht tp://example.com",
        "h_t://example.com",
    };
    for (not, 0..) |arg, i| {
        errdefer std.debug.print("taken as a URL: case {d}\n", .{i});
        try std.testing.expect(!isUrl(arg));
    }
    try std.testing.expect(isUrl("https://example.com/caf\xc3\xa9"));
}

test "a very long URL is handed on whole, a very long non-URL is not" {
    const gpa = std.testing.allocator;
    const long = try gpa.allocSentinel(u8, 128 * 1024, 0);
    defer gpa.free(long);
    @memset(long, 'a');
    @memcpy(long[0.."https://".len], "https://");
    const path = try gpa.allocSentinel(u8, 128 * 1024, 0);
    defer gpa.free(path);
    @memset(path, '/');
    const scheme = try gpa.allocSentinel(u8, 64 * 1024, 0);
    defer gpa.free(scheme);
    @memset(scheme, 'z');
    @memcpy(scheme[scheme.len - "://x".len ..], "://x");
    const urls = try urlArgs(gpa, &.{ "app", long, path, scheme });
    defer freeUrls(gpa, urls);
    try std.testing.expectEqual(@as(usize, 2), urls.len);
    try std.testing.expectEqualSlices(u8, long, urls[0]);
    try std.testing.expectEqualSlices(u8, scheme, urls[1]);
}

test "no arguments, or only the program's name, are no URLs" {
    const gpa = std.testing.allocator;
    const none = try urlArgs(gpa, &.{});
    defer freeUrls(gpa, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    // The program's own name is never one, even when it looks like one.
    const named = try urlArgs(gpa, &.{"scheme://app"});
    defer freeUrls(gpa, named);
    try std.testing.expectEqual(@as(usize, 0), named.len);
}

test "the app's activity changes once, however many windows report it" {
    var a: Active = .{};
    try std.testing.expectEqual(@as(?bool, null), a.set(false));
    try std.testing.expectEqual(@as(?bool, true), a.set(true));
    try std.testing.expectEqual(@as(?bool, null), a.set(true));
    try std.testing.expectEqual(@as(?bool, false), a.set(false));
    try std.testing.expectEqual(@as(?bool, null), a.set(false));
}
