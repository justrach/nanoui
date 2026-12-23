//! The environment for the programs an app opens (`xdg-open`): this process's
//! own, without the defaults nanoui set for its own GTK (`renderer.zig`),
//! which could keep a browser or a file manager from the GPU.
const std = @import("std");
const testing = std.testing;

extern "c" var environ: Environ;

pub const Environ = [*:null]const ?[*:0]const u8;

/// The defaults nanoui has set, as the environment lists them: `NAME=value`.
var own: [2]?[:0]const u8 = .{ null, null };

/// `entry` is this process's alone.
pub fn keep(entry: [:0]const u8) void {
    for (&own) |*slot| if (slot.* == null) {
        slot.* = entry;
        return;
    };
}

/// What to hand to `posix_spawnp`.
pub const Child = struct {
    list: Environ,
    owned: ?[:null]?[*:0]const u8 = null,

    pub fn init(gpa: std.mem.Allocator) Child {
        if (own[0] == null) return .{ .list = environ };
        return without(gpa, environ, &own) catch .{ .list = environ };
    }

    pub fn deinit(self: Child, gpa: std.mem.Allocator) void {
        if (self.owned) |list| gpa.free(list);
    }
};

fn without(gpa: std.mem.Allocator, env: Environ, entries: []const ?[:0]const u8) !Child {
    var kept: std.ArrayList(?[*:0]const u8) = .empty;
    errdefer kept.deinit(gpa);
    next: for (std.mem.span(env)) |entry| {
        // Compared with its value: one the app has changed since is the app's.
        for (entries) |e| if (e) |mine| if (std.mem.eql(u8, mine, std.mem.span(entry.?))) continue :next;
        try kept.append(gpa, entry);
    }
    const list = try kept.toOwnedSliceSentinel(gpa, null);
    return .{ .list = list.ptr, .owned = list };
}

test "only nanoui's own defaults leave the environment" {
    const gpa = testing.allocator;
    const env = [_:null]?[*:0]const u8{ "HOME=/home/u", "GSK_RENDERER=gl", "GDK_DISABLE=vulkan", "GSK_RENDERER_X=1", "PATH=/bin" };
    const both = try without(gpa, &env, &.{ "GSK_RENDERER=gl", "GDK_DISABLE=vulkan" });
    defer both.deinit(gpa);
    const left = std.mem.span(both.list);
    try testing.expectEqual(@as(usize, 3), left.len);
    for ([_][]const u8{ "HOME=/home/u", "GSK_RENDERER_X=1", "PATH=/bin" }, left) |want, got| try testing.expectEqualStrings(want, std.mem.span(got.?));
    // The user's own GDK_DISABLE, and a renderer the app chose since, go on.
    const all = try without(gpa, &env, &.{ "GSK_RENDERER=ngl", null });
    defer all.deinit(gpa);
    try testing.expectEqual(env.len, std.mem.span(all.list).len);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a program the app opens gets neither of nanoui's GTK defaults" {
    const io = testing.io;
    const gpa = testing.allocator;
    // An `xdg-open` of the test's own, which writes down its environment.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "xdg-open",
        .data = "#!/bin/sh\n/usr/bin/env > \"$1.part\" && /bin/mv \"$1.part\" \"$1\"\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try gpa.dupeSentinel(u8, std.mem.span(std.c.getenv("PATH") orelse return error.SkipZigTest), 0);
    defer gpa.free(path);
    _ = setenv("PATH", dir, 1);
    defer _ = setenv("PATH", path, 1);

    const saved = own;
    defer own = saved;
    own = .{ null, null };
    const names = [_][:0]const u8{ "NANOUI_TEST_OWN_RENDERER", "NANOUI_TEST_OWN_DISABLE" };
    inline for (names) |name| {
        _ = setenv(name, "1", 1);
        keep(name ++ "=1");
    }
    defer for (names) |name| {
        _ = unsetenv(name);
    };
    _ = setenv("NANOUI_TEST_USERS", "2", 1);
    defer _ = unsetenv("NANOUI_TEST_USERS");

    const out = try std.fmt.allocPrint(gpa, "{s}/environment", .{dir});
    defer gpa.free(out);
    try testing.expect(@import("desktop.zig").shell.openPath(out));
    const text = for (0..500) |_| {
        break tmp.dir.readFileAlloc(io, "environment", gpa, .limited(1 << 20)) catch {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            continue;
        };
    } else return error.NothingOpened;
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "NANOUI_TEST_USERS=2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "NANOUI_TEST_OWN_") == null);
}
