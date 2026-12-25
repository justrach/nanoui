//! One private collection per registered font file. An application alias
//! can refer to a different family name inside the file. Use the existing
//! stack to resolve the alias, its weight and ranges before setting a run.
const std = @import("std");
const dw = @import("dwrite.zig");
const System = @import("text_system.zig").TextSystem;
const Com = dw.Com;

pub const Collections = struct {
    items: std.AutoHashMapUnmanaged(u32, *Com) = .empty,

    pub fn deinit(c: *Collections, gpa: std.mem.Allocator) void {
        var it = c.items.valueIterator();
        while (it.next()) |entry| entry.*.release();
        c.items.deinit(gpa);
    }

    pub fn get(c: *Collections, ts: *System, id: u16) !?*Com {
        const tt = &ts.backend.truetype;
        const face = tt.run_faces.items[id];
        const data = tt.db.faces.items[face].memory orelse return null;
        if (c.items.get(face)) |collection| return collection;
        const f = ts.atlas.native.factory.?;
        const loader = ts.atlas.native.loader.?;
        var file: ?*Com = null;
        // Null owner asks the loader to copy. This deliberately decouples
        // the font collection from unregistering a family's source bytes.
        if (loader.method(4, *const fn (*Com, *Com, [*]const u8, u32, ?*Com, *?*Com) callconv(.winapi) i32)(loader, f, data.ptr, @intCast(data.len), null, &file) < 0) return error.FontFile;
        defer file.?.release();
        var builder: ?*Com = null;
        if (f.method(43, *const fn (*Com, *?*Com) callconv(.winapi) i32)(f, &builder) < 0) return error.FontSet;
        const b = builder.?;
        defer b.release();
        if (b.method(7, *const fn (*Com, *Com) callconv(.winapi) i32)(b, file.?) < 0) return error.FontFile;
        var set: ?*Com = null;
        if (b.method(6, *const fn (*Com, *?*Com) callconv(.winapi) i32)(b, &set) < 0) return error.FontSet;
        defer set.?.release();
        var coll: ?*Com = null;
        if (f.method(37, *const fn (*Com, *Com, *?*Com) callconv(.winapi) i32)(f, set.?, &coll) < 0) return error.FontCollection;
        errdefer coll.?.release();
        try c.items.put(ts.gpa, face, coll.?);
        return coll;
    }
};
