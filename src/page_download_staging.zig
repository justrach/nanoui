//! Where an intercepted page download is written before it is installed:
//! a fresh, private directory beside the chosen destination. The engine is
//! given an unused path inside it, so an existing destination survives until
//! the transfer finishes and one rename replaces it. Shared by WKWebView
//! (`page_webkit_download.zig`) WebKitGTK (`linux/page_download.zig`), and WebView2.
const std = @import("std");
const is_windows = @import("builtin").os.tag == .windows;

pub const Staging = struct {
    pub const prefix = ".nanoui-download-";
    pub const payload = "payload";
    parent: std.Io.Dir,
    dir: std.Io.Dir,
    name: [prefix.len + 32]u8,
    /// Absolute path of the unused payload file, for the engine.
    path: [:0]u8,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, final: []const u8) !Staging {
        if (final.len == 0 or !std.unicode.utf8ValidateSlice(final) or std.mem.indexOfScalar(u8, final, 0) != null or std.fs.path.isSep(final[final.len - 1]))
            return error.InvalidPath;
        const parent = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(final) orelse ".", .{});
        errdefer parent.close(io);
        var parent_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const absolute = parent_path[0..try parent.realPath(io, &parent_path)];
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        var name: [prefix.len + 32]u8 = undefined;
        _ = std.fmt.bufPrint(&name, prefix ++ "{s}", .{std.fmt.bytesToHex(random, .lower)}) catch unreachable;
        const path = try std.fs.path.joinZ(gpa, &.{ absolute, &name, payload });
        errdefer gpa.free(path);
        // The engine needs an unused pathname. Retain the directories so commit
        // and cleanup stay anchored even if a destination symlink changes.
        try parent.createDir(io, &name, if (is_windows) .default_dir else .fromMode(0o700));
        errdefer parent.deleteDir(io, &name) catch {};
        const dir = try parent.openDir(io, &name, .{ .follow_symlinks = false });
        return .{ .parent = parent, .dir = dir, .name = name, .path = path };
    }

    /// Removes the staging directory and whatever the engine left in it
    /// (a partial payload, an intermediate file). Returns false if removal failed.
    pub fn deinitCheck(stage: Staging, gpa: std.mem.Allocator, io: std.Io) bool {
        stage.dir.close(io);
        var removed = true;
        stage.parent.deleteTree(io, &stage.name) catch |err| {
            if (err != error.FileNotFound) {
                removed = false;
                std.log.warn("could not remove download staging directory: {s}", .{@errorName(err)});
            }
        };
        stage.parent.close(io);
        gpa.free(stage.path);
        return removed;
    }

    pub fn deinit(stage: Staging, gpa: std.mem.Allocator, io: std.Io) void {
        _ = stage.deinitCheck(gpa, io);
    }

    pub fn size(stage: Staging, io: std.Io) !u64 {
        return (try stage.dir.statFile(io, payload, .{})).size;
    }

    pub fn install(stage: Staging, io: std.Io, final: []const u8) !void {
        try stage.dir.rename(payload, stage.parent, std.fs.path.basename(final), io);
    }
};

test "download staging stays with the original destination when its parent link changes" {
    // Creating directory symlinks on Windows depends on the runner's privileges.
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "first", .default_dir);
    try tmp.dir.createDir(io, "second", .default_dir);
    try tmp.dir.symLink(io, "first", "selected", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const final = try std.fs.path.join(gpa, &.{ base, "selected", "export" });
    defer gpa.free(final);
    const stage = try Staging.create(gpa, io, final);
    defer stage.deinit(gpa, io);
    try stage.dir.writeFile(io, .{ .sub_path = Staging.payload, .data = "downloaded bytes" });
    try tmp.dir.deleteFile(io, "selected");
    try tmp.dir.symLink(io, "second", "selected", .{ .is_directory = true });
    try stage.install(io, final);
    const installed = try tmp.dir.readFileAlloc(io, "first/export", gpa, .limited(128));
    defer gpa.free(installed);
    try std.testing.expectEqualStrings("downloaded bytes", installed);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "second/export", .{}));
}

test "download staging leaves nothing behind, partial files included" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const final = try std.fs.path.join(gpa, &.{ base, "export" });
    defer gpa.free(final);
    const stage = try Staging.create(gpa, io, final);
    try std.testing.expect(std.fs.path.isAbsolute(stage.path));
    try stage.dir.writeFile(io, .{ .sub_path = "payload.wkdownload", .data = "partial" });
    stage.deinit(gpa, io);
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    try std.testing.expectEqual(null, try entries.next(io));
    try std.testing.expectError(error.InvalidPath, Staging.create(gpa, io, ""));
}

test "download staging keeps the old file until the staged payload is installed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const final = try std.fs.path.join(gpa, &.{ base, "export ü" });
    defer gpa.free(final);
    try tmp.dir.writeFile(io, .{ .sub_path = "export ü", .data = "previous" });
    const stage = try Staging.create(gpa, io, final);
    defer stage.deinit(gpa, io);
    try stage.dir.writeFile(io, .{ .sub_path = Staging.payload, .data = "download" });
    const original = try tmp.dir.readFileAlloc(io, "export ü", gpa, .limited(128));
    defer gpa.free(original);
    try std.testing.expectEqualStrings("previous", original);
    try stage.install(io, final);
    const installed = try tmp.dir.readFileAlloc(io, "export ü", gpa, .limited(128));
    defer gpa.free(installed);
    try std.testing.expectEqualStrings("download", installed);
}
