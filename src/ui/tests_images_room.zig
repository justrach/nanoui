//! The picture atlas making room (`images_room.zig`): pictures in view move
//! together only when nothing else frees room, and are drawn right after; a
//! picture only in the retained-scroll skirt never grows the atlas or takes
//! room from one in view; a picture in view left out gets another frame;
//! pictures that never fit don't keep frames coming; room made in place
//! waits for the GPU first.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const gpu = @import("gpu.zig");
const images = @import("images.zig");
const Images = images.Images;

/// Picture `k`'s color, BGRA, opaque.
fn color(k: usize) [4]u8 {
    return .{ @intCast((15 + k * 37) % 256), @intCast(240 - k * 13), @intCast((k * 71 + 40) % 256), 255 };
}

/// Pictures by number, each a `w` × `h` block of its own color.
const Set = struct {
    gpa: std.mem.Allocator,
    px: [16][]u8 = undefined,
    n: usize = 0,
    w: u32,
    h: u32,

    fn init(gpa: std.mem.Allocator, n: usize, w: u32, h: u32) !Set {
        var s: Set = .{ .gpa = gpa, .w = w, .h = h };
        errdefer s.deinit();
        while (s.n < n) : (s.n += 1) {
            s.px[s.n] = try gpa.alloc(u8, @as(usize, w) * h * 4);
            for (0..@as(usize, w) * h) |i| s.px[s.n][i * 4 ..][0..4].* = color(s.n);
        }
        return s;
    }

    fn deinit(s: *Set) void {
        for (s.px[0..s.n]) |px| s.gpa.free(px);
    }

    fn key(k: usize) u64 {
        return @as(u64, 0x51c7) << 32 | k;
    }

    fn source(s: *const Set, k: usize) images.Source {
        return .{ .pixels = .{ .bgra = s.px[k], .width = s.w, .height = s.h } };
    }
};

/// One picture a paint draws: which, and whether in view or only in the skirt.
const Pic = struct { k: usize, shown: bool = true };

/// What a frame drew: per instance, its picture; and the instances.
const Frame = struct {
    out: std.ArrayList(gpu.Instance) = .empty,
    owner: std.ArrayList(usize) = .empty,

    fn deinit(f: *Frame, gpa: std.mem.Allocator) void {
        f.out.deinit(gpa);
        f.owner.deinit(gpa);
    }

    /// Whether picture `k` was drawn, from the right pixels.
    fn drew(f: *const Frame, im: *const Images, k: usize) bool {
        for (f.out.items, f.owner.items) |inst, o| {
            if (o != k or inst.rect[2] == 0) continue;
            const x: usize = @intFromFloat((inst.uv[0] + inst.uv[2]) / 2 * @as(f32, @floatFromInt(im.side)));
            const y: usize = @intFromFloat((inst.uv[1] + inst.uv[3]) / 2 * @as(f32, @floatFromInt(im.side)));
            return std.mem.eql(u8, im.pixels[(y * im.side + x) * 4 ..][0..4], &color(k));
        }
        return false;
    }
};

/// A frame as `frame.zig` runs one: a paint, and a second if it moved the
/// pictures drawn. `moved`: as if an earlier paint of this frame had.
fn paint(im: *Images, set: *const Set, pics: []const Pic, f: *Frame, moved: bool) !void {
    const gpa = testing.allocator;
    im.reset_during_frame = moved;
    for (0..2) |pass| {
        im.beginPaint();
        f.out.clearRetainingCapacity();
        f.owner.clearRetainingCapacity();
        for (pics) |p| {
            const e = im.use(Set.key(p.k), set.source(p.k), @max(set.w, set.h), p.shown, f.out.items.len, .{ 0, 0, 1, 1 }) orelse continue;
            try f.out.append(gpa, .{ .rect = .{ 0, 0, 10, 10 }, .color = .{ 1, 1, 1, 1 }, .uv = e.uv, .kind = gpu.Kind.image });
            try f.owner.append(gpa, p.k);
        }
        im.endPaint(f.out.items);
        if (!im.reset_during_frame or moved or pass == 1) break;
    }
}

fn entry(im: *const Images, k: usize) ?images.Entry {
    var it = im.entries.iterator();
    while (it.next()) |kv| if (kv.key_ptr.key == Set.key(k)) return kv.value_ptr.entry;
    return null;
}

/// Six 1000×600 pictures fill the 2048 atlas: two a shelf, three shelves.
const six = [_]Pic{ .{ .k = 0 }, .{ .k = 1 }, .{ .k = 2 }, .{ .k = 3 }, .{ .k = 4 }, .{ .k = 5 } };

test "a picture in view with no room moves those in view together, drawn right after" {
    const gpa = testing.allocator;
    var set = try Set.init(gpa, 7, 1000, 600);
    defer set.deinit();
    for ([_]usize{ (images.Limits{}).decoded_bytes, 5 * 1024 * 1024 }) |budget| {
        // With a small budget, moving them drops those whose pixels weren't
        // kept: the frame's second paint puts them back.
        var im: Images = .{ .gpa = gpa, .limits = .{ .decoded_bytes = budget } };
        defer im.deinit();
        var f: Frame = .{};
        defer f.deinit(gpa);
        try paint(&im, &set, &six, &f, false);
        for (0..6) |k| try testing.expect(f.drew(&im, k));
        // Every shelf keeps a picture in view: nothing frees a whole one.
        const resets = im.resets;
        const now = [_]Pic{ .{ .k = 0 }, .{ .k = 2 }, .{ .k = 4 }, .{ .k = 6 } };
        try paint(&im, &set, &now, &f, false);
        try testing.expect(im.resets > resets);
        for ([_]usize{ 0, 2, 4, 6 }) |k| try testing.expect(f.drew(&im, k));
        try testing.expect(!im.wants_frame);
        try testing.expectEqual(images.size, im.side);
    }
}

test "a skirt's picture never grows the atlas or takes room from one in view" {
    const gpa = testing.allocator;
    var set = try Set.init(gpa, 8, 1000, 600);
    defer set.deinit();
    var im: Images = .{ .gpa = gpa, .limits = .{ .atlas_side = 4096 } };
    defer im.deinit();
    var f: Frame = .{};
    defer f.deinit(gpa);
    try paint(&im, &set, six[0..5], &f, false);
    var before: [5][4]f32 = undefined;
    for (0..5) |k| before[k] = entry(&im, k).?.uv;
    // One place left: the skirt's picture comes first in the paint, the one
    // in view gets it.
    const now = [_]Pic{ .{ .k = 7, .shown = false }, .{ .k = 0 }, .{ .k = 1 }, .{ .k = 2 }, .{ .k = 3 }, .{ .k = 4 }, .{ .k = 6 } };
    try paint(&im, &set, &now, &f, false);
    try testing.expect(f.drew(&im, 6));
    try testing.expect(!f.drew(&im, 7));
    try testing.expect(im.skipped);
    try testing.expectEqual(images.size, im.side);
    for (0..5) |k| try testing.expectEqual(before[k], entry(&im, k).?.uv);
    // Nor is it decoded while there is no room for it.
    const decoded = im.decoded.count();
    try paint(&im, &set, &now, &f, false);
    try testing.expectEqual(decoded, im.decoded.count());
    try testing.expectEqual(images.size, im.side);
}

test "a picture in view left out because the frame moved its pictures gets another frame" {
    const gpa = testing.allocator;
    var set = try Set.init(gpa, 7, 1000, 600);
    defer set.deinit();
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    var f: Frame = .{};
    defer f.deinit(gpa);
    try paint(&im, &set, &six, &f, false);
    const now = [_]Pic{ .{ .k = 0 }, .{ .k = 2 }, .{ .k = 4 }, .{ .k = 6 } };
    // This frame moved its pictures already: they may not move again.
    try paint(&im, &set, &now, &f, true);
    try testing.expect(!f.drew(&im, 6));
    try testing.expect(im.wants_frame);
    // The next frame may: it shows.
    try paint(&im, &set, &now, &f, false);
    for ([_]usize{ 0, 2, 4, 6 }) |k| try testing.expect(f.drew(&im, k));
    try testing.expect(!im.wants_frame);
}

test "pictures that never fit don't keep frames coming" {
    const gpa = testing.allocator;
    // In view: twelve 1000×1000 pictures, four of which fit.
    {
        var set = try Set.init(gpa, 12, 1000, 1000);
        defer set.deinit();
        var im: Images = .{ .gpa = gpa };
        defer im.deinit();
        var f: Frame = .{};
        defer f.deinit(gpa);
        var pics: [12]Pic = undefined;
        for (&pics, 0..) |*p, k| p.* = .{ .k = k };
        var frames: usize = 0;
        while (frames < 20) : (frames += 1) {
            try paint(&im, &set, &pics, &f, false);
            if (!im.wants_frame) break;
        }
        try testing.expect(frames < 6);
        for (0..5) |_| {
            try paint(&im, &set, &pics, &f, false);
            try testing.expect(!im.wants_frame);
        }
    }
    // In the skirt: ten more pictures that find no room are not decoded, and
    // ask for no frame.
    {
        var set = try Set.init(gpa, 16, 1000, 600);
        defer set.deinit();
        var im: Images = .{ .gpa = gpa, .limits = .{ .decoded_bytes = 3 * 1024 * 1024 } };
        defer im.deinit();
        var f: Frame = .{};
        defer f.deinit(gpa);
        var pics: [16]Pic = undefined;
        for (&pics, 0..) |*p, k| p.* = .{ .k = k, .shown = k < 6 };
        try paint(&im, &set, &pics, &f, false);
        const decoded = im.decoded.count();
        for (0..5) |_| {
            try paint(&im, &set, &pics, &f, false);
            try testing.expect(!im.wants_frame);
            try testing.expectEqual(decoded, im.decoded.count());
        }
        for (0..6) |k| try testing.expect(f.drew(&im, k));
    }
}

const Events = struct {
    log: [16]u8 = undefined,
    n: usize = 0,

    fn upload(ctx: *anyopaque, x: u32, y: u32, w: u32, h: u32, bgra: []const u8, side: u32) void {
        _ = .{ x, y, w, h, bgra, side };
        const e: *Events = @ptrCast(@alignCast(ctx));
        e.log[e.n] = 'u';
        e.n += 1;
    }

    fn reuse(ctx: *anyopaque) void {
        const e: *Events = @ptrCast(@alignCast(ctx));
        e.log[e.n] = 'r';
        e.n += 1;
    }
};

test "room made in place waits for the GPU before the new picture goes there" {
    const gpa = testing.allocator;
    // 1100 wide: a shelf each, three shelves.
    var set = try Set.init(gpa, 4, 1100, 600);
    defer set.deinit();
    var ev: Events = .{};
    var im: Images = .{ .gpa = gpa, .sink = .{ .ctx = &ev, .upload = Events.upload, .reuse = Events.reuse } };
    defer im.deinit();
    var f: Frame = .{};
    defer f.deinit(gpa);
    try paint(&im, &set, six[0..3], &f, false);
    try testing.expectEqualStrings("uuu", ev.log[0..ev.n]);
    // Picture 2 left: the new one takes its shelf, after the wait.
    try paint(&im, &set, &.{ .{ .k = 0 }, .{ .k = 1 }, .{ .k = 3 } }, &f, false);
    try testing.expectEqualStrings("uuuru", ev.log[0..ev.n]);
}

/// Eight 1200×750 pictures under paragraphs, as in `tests_images_scroll.zig`.
const Shots = struct {
    set: Set,
    fn view(s: *Shots, c: *ui.Context) void {
        _ = c.open(.{ .direction = .column, .width = .fill, .height = .fill, .scroll = true, .padding = .all(20), .gap = 12 }, null);
        defer c.end();
        for (0..8) |k| {
            ui.text(c, "A paragraph of the answer, with some words to wrap.", .{});
            _ = ui.image(c, .{ .key = c.print("left out {d}", .{k}), .source = s.set.source(k), .max_width = 560, .max_height = 420, .radius = 0 });
        }
    }
};

test "a scene with a picture left out isn't shifted, and scrolling shows the picture" {
    const gpa = testing.allocator;
    var s: Shots = .{ .set = try Set.init(gpa, 8, 1200, 750) };
    defer s.set.deinit();
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, Shots.view), .{ .width = 760, .height = 700 });
    defer t.deinit();
    t.settle(1);
    var missing: ?usize = null;
    for (0..30) |_| {
        t.scroll(300, 300, -60);
        if (!t.text.images.skipped) continue;
        try testing.expect(!t.ctx.retain.scroll_scene_ok);
        // A picture the paint reached for but drew from nowhere.
        for (t.ctx.nodes.items) |n| if (n.content == .image) {
            const k = for (0..8) |k| {
                var name: [16]u8 = undefined;
                if (n.content.image.key == Images.key(std.fmt.bufPrint(&name, "left out {d}", .{k}) catch unreachable)) break k;
            } else unreachable;
            var it = t.text.images.entries.iterator();
            const placed = while (it.next()) |kv| {
                if (kv.key_ptr.key == n.content.image.key and kv.value_ptr.entry != null) break true;
            } else false;
            // In the skirt below the view (384 points), so the paint reached for it.
            if (!placed and n.rect.y > 700 and n.rect.y < 700 + 384) missing = k;
        };
        if (missing != null) break;
    }
    const k = missing orelse return error.NothingLeftOut;
    // Scrolled into view, it is drawn.
    for (0..30) |_| {
        t.scroll(300, 300, -60);
        var name: [16]u8 = undefined;
        const key = Images.key(std.fmt.bufPrint(&name, "left out {d}", .{k}) catch unreachable);
        const rect = for (t.ctx.nodes.items) |n| {
            if (n.content == .image and n.content.image.key == key) break n.rect;
        } else unreachable;
        const cy = rect.y + rect.h / 2;
        if (cy < 50 or cy > 650) continue;
        const px = try t.render(gpa);
        defer px.deinit(gpa);
        const cx = rect.x + rect.w / 2;
        const p = px.bytes[(@as(usize, @intFromFloat(cy * 2)) * px.width + @as(usize, @intFromFloat(cx * 2))) * 4 ..][0..4];
        for (0..4) |ch| try testing.expect(@abs(@as(i16, p[ch]) - color(k)[ch]) <= 2);
        return;
    }
    return error.NeverInView;
}
