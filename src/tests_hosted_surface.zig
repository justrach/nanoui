//! A surface inside a view the host already shows (`Surface.createWithHost`):
//! a subview at the host's rect, moved by `setHostRect`, and unparented when
//! destroyed. Real AppKit views, never shown.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const App = @import("app.zig").App;
const Window = @import("window.zig").Window;

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "hosted", .{});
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
    @import("ui/surface_wake.zig").sweep();
    app.windows.deinit(app.gpa);
    objc.release(app.delegate);
    app.gpa.destroy(app);
}

fn makeWindow(app: *App) Window {
    const nswindow = objc.msg(objc.Object, objc.msg(objc.Object, objc.class("NSWindow"), "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{
        objc.CGRect{ .size = .{ .width = 400, .height = 300 } },
        @as(objc.NSUInteger, 0),
        @as(objc.NSUInteger, 2),
        objc.NO,
    });
    objc.msg(void, nswindow, "setReleasedWhenClosed:", .{objc.NO});
    return .{ .app = app, .nswindow = nswindow, .delegate = undefined };
}

test "a hosted surface sits at its host's rect and leaves on destroy" {
    const app = try makeApp(testing.allocator);
    defer freeApp(app);
    var window = makeWindow(app);
    defer objc.release(window.nswindow);

    const host = objc.msg(objc.Object, objc.alloc("NSView"), "initWithFrame:", .{objc.CGRect{ .size = .{ .width = 400, .height = 300 } }});
    defer objc.release(host);

    var page: Page = .{};
    const surface = try ui.Surface.createWithHost(&window, .init(&page, Page.view), null, .{
        .view = host,
        .x = 10,
        .y = 20,
        .w = 120,
        .h = 80,
    });
    window.surface = surface;

    const view = surface.nsview;
    const parent = objc.msg(?objc.Object, view, "superview", .{});
    try testing.expect(parent != null and @intFromPtr(parent.?) == @intFromPtr(host));
    const frame = objc.msg(objc.CGRect, view, "frame", .{});
    try testing.expectEqual(@as(f64, 10), frame.origin.x);
    try testing.expectEqual(@as(f64, 20), frame.origin.y);
    try testing.expectEqual(@as(f64, 120), frame.size.width);
    try testing.expectEqual(@as(f64, 80), frame.size.height);
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, objc.msg(objc.Object, host, "subviews", .{}), "count", .{}));

    surface.setHostRect(5, 6, 70, 50);
    const moved = objc.msg(objc.CGRect, view, "frame", .{});
    try testing.expectEqual(@as(f64, 5), moved.origin.x);
    try testing.expectEqual(@as(f64, 6), moved.origin.y);
    try testing.expectEqual(@as(f64, 70), moved.size.width);
    try testing.expectEqual(@as(f64, 50), moved.size.height);

    surface.destroy();
    const after = objc.msg(?objc.Object, view, "superview", .{});
    try testing.expect(after == null or @intFromPtr(after.?) == 0);
    try testing.expectEqual(@as(objc.NSUInteger, 0), objc.msg(objc.NSUInteger, objc.msg(objc.Object, host, "subviews", .{}), "count", .{}));
}
