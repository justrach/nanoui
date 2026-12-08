//! The Mac window's render scale, never shown: a drawable with fewer pixels
//! than the view's backing has, set when the window is made and changed
//! later; the limits it is kept within; a resize that keeps it; and a
//! frame drawn at it.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;
const geometry = @import("ui/surface_geometry.zig");

const Counter = struct {
    frames: u32 = 0,

    fn view(k: *Counter, c: *ui.Context) void {
        k.frames += 1;
        ui.text(c, "scaled", .{});
    }
};

fn makeApp(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    return app;
}

fn freeApp(app: *App) void {
    app.running = false;
    while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn drawable(w: *Window) objc.CGSize {
    return objc.msg(objc.CGSize, w.surface.?.renderer.layer, "drawableSize", .{});
}

fn backing(w: *Window) f64 {
    return objc.msg(f64, w.nswindow, "backingScaleFactor", .{});
}

test "render scale is kept between a quarter and all of the pixels" {
    try testing.expectEqual(@as(f32, 0.5), geometry.clamp(0.5));
    try testing.expectEqual(@as(f32, 1), geometry.clamp(3));
    try testing.expectEqual(@as(f32, 0.25), geometry.clamp(0));
    try testing.expectEqual(@as(f32, 0.25), geometry.clamp(-2));
    try testing.expectEqual(@as(f32, 1), geometry.clamp(std.math.nan(f32)));
    try testing.expectEqual(@as(f32, 1), geometry.clamp(std.math.inf(f32)));
}

test "a window draws every backing pixel unless asked for fewer" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Counter = .{};
    const w = try app.newWindow(.{ .visible = false, .width = 400, .height = 300, .content = .{ .view = .init(&k, Counter.view) } });
    const s = w.surface.?;
    try testing.expectEqual(@as(f32, 1), w.renderScale());
    const b = backing(w);
    try testing.expectEqual(@round(s.size.w * b), drawable(w).width);
    try testing.expectEqual(@round(s.size.h * b), drawable(w).height);
}

test "Options.render_scale makes the drawable smaller than the view's backing" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Counter = .{};
    const w = try app.newWindow(.{ .visible = false, .width = 400, .height = 300, .render_scale = 0.5, .content = .{ .view = .init(&k, Counter.view) } });
    const s = w.surface.?;
    const b = backing(w);
    try testing.expectEqual(@as(f32, 0.5), w.renderScale());
    try testing.expectEqual(@as(f32, @floatCast(b * 0.5)), s.scale);
    try testing.expectEqual(@round(s.size.w * b * 0.5), drawable(w).width);
    try testing.expectEqual(@round(s.size.h * b * 0.5), drawable(w).height);
    // The view is as large as ever in points: only its pixels are fewer.
    try testing.expectEqual(@as(f64, 400), w.contentSize()[0]);
}

test "setRenderScale resizes the drawable, and a resize keeps the scale" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var k: Counter = .{};
    const w = try app.newWindow(.{ .visible = false, .width = 400, .height = 300, .content = .{ .view = .init(&k, Counter.view) } });
    const s = w.surface.?;
    const b = backing(w);
    const full = drawable(w);

    w.setRenderScale(0.5);
    try testing.expectEqual(@round(s.size.w * b * 0.5), drawable(w).width);
    try testing.expect(drawable(w).width < full.width);

    // Out of range: kept within the limits.
    w.setRenderScale(0.01);
    try testing.expectEqual(geometry.min_render_scale, w.renderScale());
    try testing.expectEqual(@round(s.size.w * b * 0.25), drawable(w).width);

    w.setRenderScale(0.5);
    w.setSize(600, 400);
    s.updateGeometry();
    try testing.expectEqual(@as(f32, 0.5), w.renderScale());
    try testing.expectEqual(@round(s.size.w * b * 0.5), drawable(w).width);
    try testing.expectEqual(@round(s.size.h * b * 0.5), drawable(w).height);

    // A frame is drawn at it.
    const before = k.frames;
    s.frame();
    try testing.expect(k.frames > before);

    w.setRenderScale(1);
    try testing.expectEqual(@round(s.size.w * b), drawable(w).width);
}
