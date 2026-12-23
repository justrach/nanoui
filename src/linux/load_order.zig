//! What the dynamic linker did with two libraries of which one replaces
//! functions of the other's: gtk4-layer-shell hooks libwayland's calls, and
//! GTK 4 calls it only if it was there when GTK looked the functions up.
const std = @import("std");

/// `<link.h>`'s `struct link_map`, as far as it is public: the libraries in
/// the order they were loaded, each after what it was loaded for.
const LinkMap = extern struct {
    addr: usize,
    name: ?[*:0]const u8,
    dynamic: [*]const Dyn,
    next: ?*const LinkMap,
    prev: ?*const LinkMap,
};
const Dyn = extern struct { tag: isize, value: usize };

const rtld_di_linkmap = 2;
extern "c" fn dlinfo(lib: *anyopaque, request: c_int, info: *anyopaque) c_int;

fn mapOf(lib: *anyopaque) ?*const LinkMap {
    var map: ?*const LinkMap = null;
    return if (dlinfo(lib, rtld_di_linkmap, @ptrCast(&map)) == 0) map else null;
}

/// `lib`, if the process has it already. Closed again: it stays, as it was.
fn loadedMap(name: [*:0]const u8) ?*const LinkMap {
    const lib = std.c.dlopen(name, .{ .LAZY = true, .NOLOAD = true }) orelse return null;
    defer _ = std.c.dlclose(lib);
    return mapOf(lib);
}

/// Something in the process has loaded the library already.
pub fn isLoaded(name: [*:0]const u8) bool {
    return loadedMap(name) != null;
}

/// Whether a function looked up for `user` can still be found in `shim`,
/// loaded now or already here: `user` isn't loaded yet, or came after it, or
/// looks its functions up only as it calls them. Distributions build theirs
/// to look them up at once (`-z now`).
pub fn inTime(shim: [*:0]const u8, user: [*:0]const u8) bool {
    const late = loadedMap(user) orelse return true;
    if (!bindsNow(late)) return true;
    const first = loadedMap(shim) orelse return false;
    var at: ?*const LinkMap = first.next;
    while (at) |map| : (at = map.next) if (map == late) return true;
    return false;
}

fn bindsNow(map: *const LinkMap) bool {
    // The user's own word, for every library.
    if (std.c.getenv("LD_BIND_NOW")) |value| if (value[0] != 0) return true;
    var i: usize = 0;
    while (map.dynamic[i].tag != std.elf.DT_NULL) : (i += 1) {
        const value = map.dynamic[i].value;
        switch (map.dynamic[i].tag) {
            std.elf.DT_BIND_NOW => return true,
            std.elf.DT_FLAGS => if (value & std.elf.DF_BIND_NOW != 0) return true,
            std.elf.DT_FLAGS_1 => if (value & std.elf.DF_1_NOW != 0) return true,
            else => {},
        }
    }
    return false;
}

test "a library is in time for one that isn't loaded, or that came after it" {
    const gtk = @import("gtk.zig");
    const none = "libnanoui-has-no-such-library.so.7";
    try std.testing.expect(inTime(none, none));
    if (!gtk.load()) return error.SkipZigTest;
    const user = if (gtk.v4) "libgtk-4.so.1" else "libgtk-3.so.0";
    try std.testing.expect(inTime("libc.so.6", user));
    if (!bindsNow(loadedMap(user).?)) return error.SkipZigTest;
    try std.testing.expect(!inTime(none, user));
    // What GTK itself links comes after it.
    try std.testing.expect(!inTime("libcairo-gobject.so.2", user));
}
