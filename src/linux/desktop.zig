//! The desktop around the app on Linux: the clipboard (GTK's), opening
//! URLs and files with `xdg-open`, the XDG directories, and the theme.
const std = @import("std");
const appearance = @import("appearance.zig");
const open_url = @import("../open_url.zig");
const child_environ = @import("child_environ.zig");

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn posix_spawnp(pid: *c_int, file: [*:0]const u8, actions: ?*const anyopaque, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;

fn env(name: [*:0]const u8) ?[]const u8 {
    return if (getenv(name)) |v| std.mem.span(v) else null;
}

pub const clipboard = @import("clipboard.zig");

/// Runs `xdg-open` on `target`, not waiting for it.
fn xdgOpen(target: []const u8) bool {
    var buf: [4096]u8 = undefined;
    if (target.len >= buf.len) return false;
    @memcpy(buf[0..target.len], target);
    buf[target.len] = 0;
    const argv = [_:null]?[*:0]const u8{ "xdg-open", @ptrCast(&buf) };
    const environ = child_environ.Child.init(std.heap.c_allocator);
    defer environ.deinit(std.heap.c_allocator);
    var pid: c_int = 0;
    return posix_spawnp(&pid, "xdg-open", null, null, &argv, environ.list) == 0;
}

pub const shell = struct {
    pub fn openUrl(url: []const u8) bool {
        return xdgOpen(url);
    }

    /// Opens `url` as `openUrl` does and calls `done(ctx, opened)` with its
    /// result before returning: the same call as on iOS, where the answer
    /// comes later.
    pub fn openUrlResult(url: []const u8, ctx: ?*anyopaque, done: open_url.Done) void {
        done(ctx, openUrl(url));
    }

    pub fn openPath(file: []const u8) bool {
        return xdgOpen(file);
    }

    pub fn showInFolder(file: []const u8) void {
        _ = xdgOpen(std.fs.path.dirname(file) orelse file);
    }

    pub fn trash(file: []const u8) bool {
        _ = file;
        return false;
    }

    pub fn beep() void {}
};

pub const Directory = enum { data, cache, home, documents, downloads, desktop, temp };

/// The path of a standard directory, by the XDG conventions; for `data`
/// and `cache`, the app's own, created if missing. Caller frees it.
pub fn path(gpa: std.mem.Allocator, dir: Directory, app_name: []const u8) ![]u8 {
    const home = env("HOME") orelse "/tmp";
    const io = std.Io.Threaded.global_single_threaded.io();
    const full = switch (dir) {
        .temp => return gpa.dupe(u8, env("TMPDIR") orelse "/tmp"),
        .home => return gpa.dupe(u8, home),
        .documents => return std.fs.path.join(gpa, &.{ home, "Documents" }),
        .downloads => return std.fs.path.join(gpa, &.{ home, "Downloads" }),
        .desktop => return std.fs.path.join(gpa, &.{ home, "Desktop" }),
        .data => if (env("XDG_DATA_HOME")) |d| try std.fs.path.join(gpa, &.{ d, app_name }) else try std.fs.path.join(gpa, &.{ home, ".local", "share", app_name }),
        .cache => if (env("XDG_CACHE_HOME")) |d| try std.fs.path.join(gpa, &.{ d, app_name }) else try std.fs.path.join(gpa, &.{ home, ".cache", app_name }),
    };
    std.Io.Dir.cwd().createDirPath(io, full) catch {};
    return full;
}

/// Whether the desktop asks for dark colors: `GTK_THEME`, where it is set (as
/// GTK itself reads it), else the portal's scheme, else GtkSettings — see
/// `appearance.zig`.
pub fn isDark() bool {
    return appearance.dark(env("GTK_THEME"));
}

pub fn accentColor() [3]f32 {
    return .{ 0.21, 0.52, 0.89 };
}
