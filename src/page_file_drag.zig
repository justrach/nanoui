//! Shared prepared-file copy-drag contract: path checks, gesture ids, and
//! `text/uri-list` encoding. Each host owns its native session separately.
const std = @import("std");
const builtin = @import("builtin");
const drag = @import("window_types.zig").PageFileDrag;

pub const max_files = 64;

var last_gesture: u64 = 0;

pub fn nextGesture() drag.Gesture {
    last_gesture += 1;
    return @fromBackingInt(@intCast(last_gesture));
}

/// 1 to 64 absolute UTF-8 paths to existing regular files. Symlinks, directories,
/// relative names, NULs, and oversize paths are refused before a native session.
pub fn validatePaths(io: std.Io, paths: []const []const u8) !void {
    if (paths.len == 0 or paths.len > max_files) return error.FileDragCount;
    for (paths) |path| {
        if (!isAbsoluteUtf8Path(path)) return error.InvalidFileDragPath;
        const metadata = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (metadata.kind != .file) return error.InvalidFileDragPath;
    }
}

pub fn isAbsoluteUtf8Path(path: []const u8) bool {
    if (path.len == 0 or path.len >= std.Io.Dir.max_path_bytes) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    if (builtin.os.tag == .windows) return windowsAbsolute(path);
    return path.len >= 2 and path[0] == '/';
}

/// A drive's, a share's or a device's path. Rooted (`\dir`) and
/// drive-relative (`C:dir`) paths depend on the current drive and
/// directory, and Windows' file lists (CF_HDROP) take neither.
pub fn windowsAbsolute(path: []const u8) bool {
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute, .local_device => true,
        else => false,
    };
}

/// RFC 2483 `text/uri-list` of `file://` URLs. Caller owns the returned bytes.
pub fn uriList(gpa: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |path| {
        try appendFileUri(&out, gpa, path);
        try out.appendSlice(gpa, "\r\n");
    }
    return out.toOwnedSlice(gpa);
}

pub fn fileUri(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendFileUri(&out, gpa, path);
    return out.toOwnedSlice(gpa);
}

/// GNOME file managers' own list of copied files
/// (`x-special/gnome-copied-files`): "copy", then a `file://` URL a line.
/// Caller owns the returned bytes.
pub fn gnomeCopiedFiles(gpa: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "copy");
    for (paths) |path| {
        try out.append(gpa, '\n');
        try appendFileUri(&out, gpa, path);
    }
    return out.toOwnedSlice(gpa);
}

fn appendFileUri(out: *std.ArrayList(u8), gpa: std.mem.Allocator, path: []const u8) !void {
    try out.appendSlice(gpa, "file://");
    if (builtin.os.tag == .windows) {
        try out.append(gpa, '/');
        for (path) |ch| {
            if (ch == '\\') {
                try out.append(gpa, '/');
            } else {
                try appendUriByte(out, gpa, ch);
            }
        }
        return;
    }
    for (path) |ch| try appendUriByte(out, gpa, ch);
}

fn appendUriByte(out: *std.ArrayList(u8), gpa: std.mem.Allocator, ch: u8) !void {
    if (isPathChar(ch)) {
        try out.append(gpa, ch);
        return;
    }
    const hex = "0123456789ABCDEF";
    try out.appendSlice(gpa, &.{ '%', hex[ch >> 4], hex[ch & 0xF] });
}

/// RFC 3986 pchar; colon keeps a Windows drive letter intact.
fn isPathChar(ch: u8) bool {
    return switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '/', ':', '@' => true,
        else => false,
    };
}

test "prepared file drag rejects an empty or oversized batch" {
    try std.testing.expectError(error.FileDragCount, validatePaths(std.testing.io, &.{}));
    const oversized: [max_files + 1][]const u8 = @splat(if (builtin.os.tag == .windows) "C:\\tmp\\prepared.epub" else "/tmp/prepared.epub");
    try std.testing.expectError(error.FileDragCount, validatePaths(std.testing.io, &oversized));
}

test "prepared file drag rejects relative, NUL, and non-file paths" {
    const io = std.testing.io;
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(io, &.{"relative"}));
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(io, &.{if (builtin.os.tag == .windows) "C:\\tmp\\a\x00b" else "/tmp/a\x00b"}));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "book.epub", .data = "fixture" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const gpa = std.testing.allocator;
    const file = try std.fs.path.join(gpa, &.{ base, "book.epub" });
    defer gpa.free(file);
    const missing = try std.fs.path.join(gpa, &.{ base, "absent.epub" });
    defer gpa.free(missing);
    try validatePaths(io, &.{file});
    try std.testing.expectError(error.FileNotFound, validatePaths(io, &.{ file, missing }));
    try std.testing.expectError(error.InvalidFileDragPath, validatePaths(io, &.{base}));
}

test "text/uri-list encodes spaces and non-ASCII file names" {
    const gpa = std.testing.allocator;
    if (builtin.os.tag == .windows) {
        const list = try uriList(gpa, &.{ "C:\\tmp\\first export.txt", "D:\\dir\\第二 export.txt" });
        defer gpa.free(list);
        try std.testing.expectEqualStrings(
            "file:///C:/tmp/first%20export.txt\r\nfile:///D:/dir/%E7%AC%AC%E4%BA%8C%20export.txt\r\n",
            list,
        );
        return;
    }
    const list = try uriList(gpa, &.{ "/tmp/first export.txt", "/tmp/第二 export.txt" });
    defer gpa.free(list);
    try std.testing.expectEqualStrings(
        "file:///tmp/first%20export.txt\r\nfile:///tmp/%E7%AC%AC%E4%BA%8C%20export.txt\r\n",
        list,
    );
}

test "GNOME's copied-files list says copy, then a URL a line" {
    const gpa = std.testing.allocator;
    const paths: []const []const u8 = if (builtin.os.tag == .windows) &.{ "C:\\a b.txt", "D:\\c.png" } else &.{ "/tmp/a b.txt", "/tmp/c.png" };
    const list = try gnomeCopiedFiles(gpa, paths);
    defer gpa.free(list);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows)
        "copy\nfile:///C:/a%20b.txt\nfile:///D:/c.png"
    else
        "copy\nfile:///tmp/a%20b.txt\nfile:///tmp/c.png", list);
}

test "Windows paths are absolute only with a drive or a share" {
    try std.testing.expect(windowsAbsolute("C:\\tmp\\a.txt"));
    try std.testing.expect(windowsAbsolute("\\\\server\\share\\a.txt"));
    try std.testing.expect(windowsAbsolute("\\\\?\\C:\\tmp\\a.txt"));
    try std.testing.expect(!windowsAbsolute("\\tmp\\a.txt"));
    try std.testing.expect(!windowsAbsolute("/tmp/a.txt"));
    try std.testing.expect(!windowsAbsolute("C:tmp\\a.txt"));
}

test "gesture ids are unique for successive presses" {
    const a = nextGesture();
    const b = nextGesture();
    try std.testing.expect(a != b);
}
