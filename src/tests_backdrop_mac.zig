//! What a material changes besides the window's content view (which
//! `tests_window.zig` has): the Metal layer's opacity and a popover's corners.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const Color = @import("ui/types.zig").Color;
const Surface = @import("ui/surface.zig").Surface;
const clearColor = @import("ui/surface_theme.zig").clearColor;
const shared = @import("tests_window.zig");

fn layerOpaque(s: *Surface) bool {
    return objc.msg(objc.BOOL, s.renderer.layer, "isOpaque", .{}) == objc.YES;
}

test "a view without a root background leaves an ordinary window's layer opaque" {
    const Bare = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            c.transparent_root = true;
            ui.text(c, "bare", .{});
        }
    };
    const app = try shared.makeApp(testing.allocator);
    defer shared.freeApp(app);
    var bare: Bare = .{};
    const w = try app.newWindow(.{ .visible = false, .content = .{ .view = .init(&bare, Bare.view) } });
    const s = w.surface.?;
    // Twice: what the view set is still there when the next frame starts.
    for (0..2) |_| {
        s.frame();
        try testing.expect(s.ctx.transparent_root);
        try testing.expect(layerOpaque(s));
        try testing.expectEqual(s.ctx.theme.background, clearColor(s));
    }
    s.setTransparent(true);
    try testing.expect(!layerOpaque(s));
    try testing.expectEqual(Color.transparent, clearColor(s));
    s.frame();
    s.setTransparent(false);
    try testing.expect(layerOpaque(s));

    // A material shows through the layer, unless transparency is reduced.
    w.setBackdrop(.blur, .{});
    s.frame();
    try testing.expectEqual(s.ctx.access.reduce_transparency, layerOpaque(s));
    w.setBackdrop(.none, .{});
    s.frame();
    try testing.expect(layerOpaque(s));
    try testing.expectEqual(s.ctx.theme.background, clearColor(s));
}

test "Backdrop: a popover's material has the corners of its content" {
    const app = try shared.makeApp(testing.allocator);
    defer shared.freeApp(app);
    var p: shared.Page = .{};
    for ([_]@import("window.zig").TitleBar{ .popover, .default }) |title_bar| {
        const w = try app.newWindow(.{
            .visible = false,
            .title_bar = title_bar,
            .backdrop = .blur,
            .content = .{ .view = .init(&p, shared.Page.view) },
        });
        defer w.close();
        const rounded = title_bar == .popover;
        const effect = objc.msg(objc.Object, w.nswindow, "contentView", .{});
        const mask = objc.msg(?objc.Object, effect, "maskImage", .{});
        try testing.expectEqual(rounded, mask != null);
        if (mask) |image| {
            const size = objc.msg(objc.CGSize, image, "size", .{});
            const whole: objc.CGRect = .{ .size = size };
            // The corner's own point is outside the curve, the middle inside.
            try testing.expect(!covers(image, whole, .{ .size = .{ .width = 1, .height = 1 } }));
            try testing.expect(covers(image, whole, .{ .origin = .{ .x = size.width / 2, .y = size.height / 2 }, .size = .{ .width = 1, .height = 1 } }));
        }
        if (objc.classOpt("NSGlassEffectView") != null) {
            w.setBackdrop(.liquid_glass, .{});
            const glass = objc.msg(objc.Object, w.nswindow, "contentView", .{});
            try testing.expectEqual(@as(objc.CGFloat, if (rounded) 12 else 0), objc.msg(objc.CGFloat, glass, "cornerRadius", .{}));
        }
    }
}

/// Whether anything of `image`, drawn in `whole`, lands in `at`.
fn covers(image: objc.Object, whole: objc.CGRect, at: objc.CGRect) bool {
    return objc.msg(objc.BOOL, image, "hitTestRect:withImageDestinationRect:context:hints:flipped:", .{
        at, whole, @as(?objc.Object, null), @as(?objc.Object, null), objc.NO,
    }) == objc.YES;
}
