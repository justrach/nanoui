//! A view encoded into the app's own texture and command buffer
//! (`Tester.encodeInto`, `Renderer.encodeInto`): the same pixels as a
//! snapshot, frames back to back without waiting, and a command buffer the
//! app never commits costing a refused frame, not a hang.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const text = @import("text.zig");
const objc = @import("../objc.zig");

const Region = extern struct { x: usize, y: usize, z: usize, w: usize, h: usize, d: usize };

/// A test card for the texture: a horizontal ramp.
const card: [16 * 8 * 4]u8 = blk: {
    var px: [16 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..16) |x| {
        const i = (y * 16 + x) * 4;
        px[i..][0..4].* = .{ x * 16, 80, 200, 255 };
    };
    break :blk px;
};

const Scene = struct {
    n: u32 = 0,
    fn view(s: *Scene, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().p(8).gap(6);
        defer root.end();
        ui.textf(c, .{ .size = 13 }, "Frame {d}", .{s.n});
        _ = c.leaf(.{ .width = .{ .px = 60 }, .height = .{ .px = 24 }, .radius = 8, .background = .hex(0x3070e0), .shadow = .{ .blur = 6 } }, .none, null);
        {
            ui.row(c, .{ .padding = .xy(8, 4), .radius = 6, .background = .hex(0x40a040), .group = true, .opacity = 0.5 });
            defer ui.end(c);
            ui.textf(c, .{ .size = 12 }, "Faded", .{});
        }
        ui.texture(c, .{ .width = .{ .px = 48 }, .height = .{ .px = 24 } }, .{ .width = 16, .height = 8, .bgra = &card }, .{ 0, 0, 1, 1 }, 1);
    }
};

fn newTexture(format: objc.NSUInteger, w: usize, h: usize) objc.Object {
    const device: objc.Object = @ptrCast(ui.metalDevice().?);
    const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{ format, w, h, objc.NO });
    objc.msg(void, desc, "setUsage:", .{@as(objc.NSUInteger, 1 | 4)}); // shader read, render target
    objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)}); // shared: read back below
    return objc.msg(objc.Object, device, "newTextureWithDescriptor:", .{desc});
}

fn bytesOf(gpa: std.mem.Allocator, tex: objc.Object, w: usize, h: usize) ![]u8 {
    const bytes = try gpa.alloc(u8, w * h * 4);
    objc.msg(void, tex, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{
        @as(*anyopaque, bytes.ptr), w * 4, Region{ .x = 0, .y = 0, .z = 0, .w = w, .h = h, .d = 1 }, @as(objc.NSUInteger, 0),
    });
    return bytes;
}

const width = 160;
const height = 120;
const scale = 2;

test "a view encoded into the app's texture and command buffer matches its snapshot" {
    if (text.portable) return error.SkipZigTest;
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const queue = objc.msg(objc.Object, @as(objc.Object, @ptrCast(ui.metalDevice().?)), "newCommandQueue", .{});
    defer objc.release(queue);
    const target = newTexture(80, width * scale, height * scale);
    defer objc.release(target);
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = width, .height = height, .scale = scale });
    defer t.deinit();
    t.settle(0.1);
    const shown = try t.render(gpa);
    defer shown.deinit(gpa);

    const cmd = objc.msg(objc.Object, queue, "commandBuffer", .{});
    try testing.expect(t.encodeInto(@ptrCast(cmd), @ptrCast(target)));
    objc.msg(void, cmd, "commit", .{});
    objc.msg(void, cmd, "waitUntilCompleted", .{});
    const got = try bytesOf(gpa, target, shown.width, shown.height);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, shown.bytes, got);

    // Ten frames back to back, none waited for: each completes, and the
    // texture holds the last.
    var cmds: [10]objc.Object = undefined;
    for (&cmds, 0..) |*c, k| {
        s.n = @intCast(k + 1);
        t.frame();
        c.* = objc.retain(objc.msg(objc.Object, queue, "commandBuffer", .{}));
        try testing.expect(t.encodeInto(@ptrCast(c.*), @ptrCast(target)));
        objc.msg(void, c.*, "commit", .{});
    }
    objc.msg(void, cmds[9], "waitUntilCompleted", .{});
    for (cmds) |c| {
        try testing.expectEqual(@as(objc.NSUInteger, 4), objc.msg(objc.NSUInteger, c, "status", .{})); // completed
        objc.release(c);
    }
    const last = try t.render(gpa);
    defer last.deinit(gpa);
    const got_last = try bytesOf(gpa, target, last.width, last.height);
    defer gpa.free(got_last);
    try testing.expectEqualSlices(u8, last.bytes, got_last);
    try testing.expect(!std.mem.eql(u8, shown.bytes, last.bytes));
}

test "encodeInto refuses a target it can't draw and a ring the app never let go" {
    if (text.portable) return error.SkipZigTest;
    const pool = objc.Pool.push();
    defer pool.pop();
    const gpa = testing.allocator;
    const queue = objc.msg(objc.Object, @as(objc.Object, @ptrCast(ui.metalDevice().?)), "newCommandQueue", .{});
    defer objc.release(queue);
    const target = newTexture(80, width * scale, height * scale);
    defer objc.release(target);
    const half = newTexture(115, width * scale, height * scale); // RGBA16Float
    defer objc.release(half);
    var s: Scene = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Scene.view), .{ .width = width, .height = height, .scale = scale });
    defer t.deinit();
    t.settle(0.1);

    // Not BGRA8Unorm: nothing encoded, the command buffer stays empty.
    const unused = objc.msg(objc.Object, queue, "commandBuffer", .{});
    try testing.expect(!t.encodeInto(@ptrCast(unused), @ptrCast(half)));

    // Three frames encoded but not yet committed hold the whole ring: the
    // fourth is refused after a second rather than waiting forever.
    var held: [3]objc.Object = undefined;
    for (&held) |*c| {
        c.* = objc.retain(objc.msg(objc.Object, queue, "commandBuffer", .{}));
        try testing.expect(t.encodeInto(@ptrCast(c.*), @ptrCast(target)));
    }
    const refused = objc.msg(objc.Object, queue, "commandBuffer", .{});
    try testing.expect(!t.encodeInto(@ptrCast(refused), @ptrCast(target)));
    // Once they're committed and done, frames go through again.
    for (held) |c| objc.msg(void, c, "commit", .{});
    objc.msg(void, held[2], "waitUntilCompleted", .{});
    for (held) |c| objc.release(c);
    const cmd = objc.msg(objc.Object, queue, "commandBuffer", .{});
    try testing.expect(t.encodeInto(@ptrCast(cmd), @ptrCast(target)));
    objc.msg(void, cmd, "commit", .{});
    objc.msg(void, cmd, "waitUntilCompleted", .{});
    const shown = try t.render(gpa);
    defer shown.deinit(gpa);
    const got = try bytesOf(gpa, target, shown.width, shown.height);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, shown.bytes, got);
}
