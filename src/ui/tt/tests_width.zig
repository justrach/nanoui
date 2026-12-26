//! Families with condensed faces beside those of normal width.
const std = @import("std");
const fontdb = @import("fontdb.zig");
const testfont = @import("testfont.zig");

test "a family's normal width is taken before a nearer weight, scanned or from the index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "fonts", .default_dir);
    for ([_]testfont.Options{
        .{ .family = "Wide", .weight = 500, .width = 3 },
        .{ .family = "Wide", .weight = 400 },
        .{ .family = "Narrow", .weight = 400, .width = 4 },
        .{ .family = "Narrow", .weight = 700, .width = 3 },
    }, [_][]const u8{ "fonts/a.ttf", "fonts/b.ttf", "fonts/c.ttf", "fonts/d.ttf" }) |options, path| {
        const data = try testfont.build(gpa, options);
        defer gpa.free(data);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const fonts_dir = try std.fs.path.join(gpa, &.{ root, "fonts" });
    defer gpa.free(fonts_dir);
    const cache_dir = try std.fs.path.join(gpa, &.{ root, "cache" });
    defer gpa.free(cache_dir);

    for ([_]@import("fontindex.zig").State{ .written, .hit }) |state| {
        var db = fontdb.Db.init(gpa, io);
        defer db.deinit();
        db.fonts_dir = fonts_dir;
        db.enableCache(cache_dir);
        const normal = db.faces.items[db.family("Wide", 500, false).?].style;
        try std.testing.expectEqual(state, db.cache.state);
        try std.testing.expectEqual(5, normal.width);
        const condensed = db.faces.items[db.familyStretch("Wide", 400, false, 75).?].style;
        try std.testing.expectEqual(3, condensed.width);
        // With no face of normal width, the weight decides.
        try std.testing.expectEqual(700, db.faces.items[db.family("Narrow", 700, false).?].style.weight);
    }
}
