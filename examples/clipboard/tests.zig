//! In-memory clipboard for the example's offscreen tests. Rich content
//! can have a text alternative, just like a file copied in a file manager.
const std = @import("std");
const testing = std.testing;
const ui = @import("nanoui").ui;
const Demo = @import("main.zig").Demo;

pub const clipboard = struct {
    var data: [128]u8 = undefined;
    var text: ?[]const u8 = null;
    var image = false;
    var files = false;
    var count: isize = 0;

    fn reset() void {
        text = null;
        image = false;
        files = false;
        count = 0;
        written = .none;
    }

    pub fn writeText(bytes: []const u8) void {
        @memcpy(data[0..bytes.len], bytes);
        text = data[0..bytes.len];
        image = false;
        files = false;
        count += 1;
    }

    pub const Content = @import("nanoui").clipboard.Content;
    pub const WriteError = @import("nanoui").clipboard.WriteError;
    var written: enum { none, text, image, files } = .none;

    pub fn write(_: std.mem.Allocator, content: Content) WriteError!void {
        if (!content.valid()) return error.InvalidContent;
        written = if (content.png != null) .image else if (content.files.len != 0) .files else .text;
        count += 1;
    }

    pub fn readText(a: std.mem.Allocator) !?[]u8 {
        return try a.dupe(u8, text orelse return null);
    }

    pub fn readFiles(a: std.mem.Allocator) !?[][]u8 {
        if (!files) return null;
        const paths = try a.alloc([]u8, 2);
        errdefer a.free(paths);
        paths[0] = try a.dupe(u8, "/tmp/one.txt");
        errdefer a.free(paths[0]);
        paths[1] = try a.dupe(u8, "/tmp/中文 #2.txt");
        return paths;
    }

    pub fn readImage(a: std.mem.Allocator) !?[]u8 {
        if (!image) return null;
        var bgra: [40 * 300 * 4]u8 = @splat(255);
        return try ui.png.encode(a, .{ .bytes = &bgra, .width = 40, .height = 300 });
    }

    pub fn changeCount() isize {
        return count;
    }
};

test "clipboard example works at desktop and minimum size without polling" {
    clipboard.reset();
    var state = Demo.init(testing.allocator);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&state, Demo.view), .{ .width = 680, .height = 560 });
    defer t.deinit();
    for ([_]f32{ 680, 360 }) |width| {
        t.resize(width, if (width == 360) 460 else 560);
        t.settle(2);
        try testing.expect(!t.ctx.animating and t.ctx.frame_in == null);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var tree: std.ArrayList(ui.access.Element) = .empty;
        try ui.access.tree(&t.ctx, arena.allocator(), &tree);
        for ([_][]const u8{ "Check changes", "Copy text", "Text", "Image", "Files", "Copy back" }) |label| {
            const r = t.findText(label) orelse return error.MissingControl;
            try testing.expect(r.x >= 0 and r.x + r.w <= width and r.y + r.h <= t.ctx.size.h);
            for (tree.items) |el| {
                if (el.role == .button and std.mem.eql(u8, el.label, label)) break;
            } else return error.MissingLabel;
        }
    }
    try t.clickText("Copy text");
    try testing.expectEqualStrings(state.draft.text(), clipboard.text.?);
    try testing.expect(t.hasText("Copy requested"));
    try testing.expect(state.preview == .empty);
    try t.clickText("Check changes");
    try testing.expect(t.hasText("Unchanged"));
    clipboard.writeText("second");
    try t.clickText("Check changes");
    try testing.expect(t.hasText("Clipboard changed"));
    try t.clickText("Text");
    try testing.expect(t.hasText("second"));
}

test "clipboard preview handles mixed formats and lets the editor paste ordinary text" {
    clipboard.reset();
    var state = Demo.init(testing.allocator);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&state, Demo.view), .{ .width = 680, .height = 560, .dark = true });
    defer t.deinit();
    t.settle(1);
    try t.clickText("Image");
    try testing.expect(t.hasText("No image on the clipboard"));
    try t.clickText("Files");
    try testing.expect(t.hasText("No files on the clipboard"));
    try t.clickText("Text");
    try testing.expect(t.hasText("No text on the clipboard"));
    const paste: ui.Shortcut = .{ .key = 'v', .cmd = true };
    clipboard.writeText("plain");
    try testing.expect(t.shortcut(paste));
    try testing.expect(t.hasText("plain"));
    state.draft.focus();
    t.settle(1);
    try testing.expect(!t.shortcut(paste));
    clipboard.image = true;
    try testing.expect(t.shortcut(paste));
    try testing.expect(t.hasText("PNG image"));
    clipboard.files = true;
    try testing.expect(t.shortcut(paste));
    try testing.expect(t.hasText("/tmp/中文 #2.txt"));
    try t.clickText("Image");
    try testing.expect(t.hasText("PNG image"));
    try t.clickText("Copy back");
    try testing.expectEqual(.image, clipboard.written);
    try testing.expect(t.hasText("Copied back"));
    try t.clickText("Text");
    try testing.expect(t.hasText("plain"));
}

test "the clipboard image fits the preview after resizing" {
    clipboard.reset();
    clipboard.image = true;
    var state = Demo.init(testing.allocator);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&state, Demo.view), .{ .width = 680, .height = 560 });
    defer t.deinit();
    t.settle(1);
    try t.clickText("Image");
    for ([_]f32{ 560, 460, 700 }) |height| {
        t.resize(400, height);
        t.settle(1);
        try testing.expect(!t.ctx.animating);
        for (t.ctx.nodes.items) |node| {
            if (node.content != .image) continue;
            const box = t.ctx.node(node.parent).rect;
            try testing.expect(node.rect.h > 0 and node.rect.y >= box.y);
            try testing.expect(node.rect.y + node.rect.h + 20 <= box.y + box.h);
            break;
        } else return error.NoImage;
    }
}
