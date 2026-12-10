//! Hidden native macOS vs `ui.Tester` geometry comparison for constrained `kit.dialog` buttons.
const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const ui = @import("ui/ui.zig");
const kit = @import("kit/kit.zig");
const App = @import("app.zig").App;

const Confirm = struct {
    open: bool = true,
    panel_idx: u32 = 0,

    fn view(s: *@This(), c: *ui.Context) void {
        if (kit.dialog(c, "confirm", &s.open, .{
            .title = "Remove?",
            .description = "Narrow native row.",
            .ok = "Remove",
            .cancel = "Cancel",
            .ok_variant = .danger,
        })) |d| {
            s.panel_idx = d.panel.index;
            _ = d.end();
        }
    }
};

fn buttonBox(c: *ui.Context, label: []const u8) ui.Rect {
    for (c.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, label)) return c.nodes.items[n.parent].rect,
        else => {},
    };
    unreachable;
}

test "narrow borderless macOS kit.dialog buttons match Tester and wrap without stretching" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = try testing.allocator.create(App);
    app.* = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .options = .{ .quit_on_last_window_closed = false },
        .nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{}),
        .delegate = objc.msg(objc.Object, objc.class("NSObject"), "new", .{}),
        .flags = .{ .hidden = true },
    };
    defer {
        app.running = false;
        while (app.windows.items.len > 0) app.windows.items[app.windows.items.len - 1].close();
        app.windows.deinit(app.gpa);
        objc.release(app.delegate);
        app.gpa.destroy(app);
    }

    var native: Confirm = .{};
    const window = try app.newWindow(.{
        .title = "Constrained",
        .width = 180,
        .height = 240,
        .min_width = 120,
        .min_height = 120,
        .decorations = false,
        .visible = false,
        .content = .{ .view = .init(&native, Confirm.view) },
    });
    defer window.close();
    const surface = window.surface.?;
    surface.ctx.reduced_motion = true;
    surface.frame();
    surface.frame();

    var offscreen: Confirm = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&offscreen, Confirm.view), .{
        .width = surface.size.w,
        .height = surface.size.h,
        .scale = surface.scale,
    });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    t.frame();
    t.frame();

    const npanel = surface.ctx.node(native.panel_idx).rect;
    const ncancel = buttonBox(&surface.ctx, "Cancel");
    const nok = buttonBox(&surface.ctx, "Remove");
    const ocancel = buttonBox(&t.ctx, "Cancel");
    const ook = buttonBox(&t.ctx, "Remove");

    try testing.expect(surface.size.w <= 180.5);
    try testing.expectApproxEqAbs(ncancel.h, nok.h, 0.5);
    try testing.expectApproxEqAbs(ncancel.w, ocancel.w, 1.0);
    try testing.expectApproxEqAbs(nok.w, ook.w, 1.0);
    try testing.expectApproxEqAbs(ncancel.h, ocancel.h, 1.0);
    try testing.expectApproxEqAbs(nok.h, ook.h, 1.0);
    try testing.expect(nok.y > ncancel.y);
    try testing.expect(nok.x + nok.w <= npanel.x + npanel.w - 21.5);
}
