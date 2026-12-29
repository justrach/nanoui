//! `clipboard.write` on macOS, against a private pasteboard: no test
//! touches the user's clipboard.
const std = @import("std");
const objc = @import("objc.zig");
const write = @import("clipboard_mac.zig").write;
const png = @import("ui/png.zig");

/// A 2x1 picture as PNG, from premultiplied BGRA. Caller frees it.
fn samplePng() ![]u8 {
    var pixels = [_]u8{ 0, 0, 255, 255, 128, 0, 0, 128 };
    return png.encode(std.testing.allocator, .{ .bytes = &pixels, .width = 2, .height = 1 });
}

const Board = struct {
    pb: objc.Object,

    fn init() Board {
        return .{ .pb = objc.msg(objc.Object, objc.class("NSPasteboard"), "pasteboardWithUniqueName", .{}) };
    }

    fn deinit(self: Board) void {
        objc.msg(void, self.pb, "releaseGlobally", .{});
    }

    fn items(self: Board) objc.NSUInteger {
        const list = objc.msg(?objc.Object, self.pb, "pasteboardItems", .{}) orelse return 0;
        return objc.msg(objc.NSUInteger, list, "count", .{});
    }

    fn string(self: Board, kind: []const u8) ?[]const u8 {
        const s = objc.msg(?objc.Object, self.pb, "stringForType:", .{objc.nsString(kind)}) orelse return null;
        return objc.fromNSString(s);
    }

    fn data(self: Board, kind: []const u8) ?[]const u8 {
        const d = objc.msg(?objc.Object, self.pb, "dataForType:", .{objc.nsString(kind)}) orelse return null;
        const len = objc.msg(objc.NSUInteger, d, "length", .{});
        return objc.msg([*]const u8, d, "bytes", .{})[0..len];
    }

    /// The file URLs on the board, as a paste reads them.
    fn urls(self: Board) ?objc.Object {
        const classes = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{objc.class("NSURL")});
        return objc.msg(?objc.Object, self.pb, "readObjectsForClasses:options:", .{ classes, @as(?objc.Object, null) });
    }

    fn fileUrls(self: Board) objc.NSUInteger {
        return objc.msg(objc.NSUInteger, self.urls() orelse return 0, "count", .{});
    }

    fn path(self: Board, i: objc.NSUInteger) []const u8 {
        const url = objc.msg(objc.Object, self.urls().?, "objectAtIndex:", .{i});
        return objc.fromNSString(objc.msg(?objc.Object, url, "path", .{}));
    }
};

test "macOS clipboard writes an image, its text and its file as one item" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const b = Board.init();
    defer b.deinit();
    const sample = try samplePng();
    defer std.testing.allocator.free(sample);
    try write(b.pb, .{
        .text = "Harbor at midnight",
        .png = sample,
        .files = &.{"/tmp/Harbor 中.png"},
    });
    try std.testing.expectEqual(1, b.items());
    try std.testing.expectEqualSlices(u8, sample, b.data("public.png").?);
    try std.testing.expectEqualStrings("Harbor at midnight", b.string("public.utf8-plain-text").?);
    try std.testing.expectEqual(1, b.fileUrls());
    try std.testing.expectEqualStrings("/tmp/Harbor 中.png", b.path(0));
}

test "macOS clipboard writes several files as Finder does, one item each" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const b = Board.init();
    defer b.deinit();
    try write(b.pb, .{ .files = &.{ "/tmp/one.txt", "/tmp/two three/" } });
    try std.testing.expectEqual(2, b.items());
    try std.testing.expectEqual(2, b.fileUrls());
    try std.testing.expectEqualStrings("/tmp/one.txt", b.path(0));
    try std.testing.expectEqualStrings("/tmp/two three", b.path(1));
    try std.testing.expect(b.data("public.png") == null);
}

test "macOS clipboard writes an image alone" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const b = Board.init();
    defer b.deinit();
    const sample = try samplePng();
    defer std.testing.allocator.free(sample);
    try write(b.pb, .{ .png = sample });
    try std.testing.expectEqual(1, b.items());
    try std.testing.expectEqualSlices(u8, sample, b.data("public.png").?);
    try std.testing.expectEqual(0, b.fileUrls());
}

test "macOS clipboard keeps what it had when content is refused" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const b = Board.init();
    defer b.deinit();
    try write(b.pb, .{ .text = "kept" });
    try std.testing.expectError(error.InvalidContent, write(b.pb, .{ .png = "not a png" }));
    try std.testing.expectError(error.InvalidContent, write(b.pb, .{ .files = &.{"relative.txt"} }));
    try std.testing.expectError(error.InvalidContent, write(b.pb, .{}));
    try std.testing.expectEqualStrings("kept", b.string("public.utf8-plain-text").?);
}
