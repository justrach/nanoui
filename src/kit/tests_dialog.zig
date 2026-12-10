//! Constrained dialog footer geometry tests across desktop/portable renders.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");

const DialogScene = struct {
    open: bool = true,
    ok_variant: kit.Variant = .primary,
    panel_idx: u32 = 0,

    fn view(s: *@This(), c: *ui.Context) void {
        if (kit.dialog(c, "confirm", &s.open, .{
            .title = "Remove item?",
            .description = "Constrained footer layout check.",
            .ok = "Remove",
            .cancel = "Cancel",
            .ok_variant = s.ok_variant,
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

test "kit.dialog keeps Cancel and Remove equal-height and unstretched across constrained widths" {
    const widths = [_]f32{ 360, 210, 180 };
    var wide_cancel: ui.Rect = .{};
    var wide_ok: ui.Rect = .{};

    for (widths, 0..) |w, i| {
        var scene: DialogScene = .{ .ok_variant = if (i == 1) .danger else .primary };
        var t: ui.Tester = undefined;
        try t.init(testing.allocator, .init(&scene, DialogScene.view), .{ .width = w, .height = 260, .scale = 1 });
        defer t.deinit();
        t.ctx.reduced_motion = true;
        t.frame();
        t.frame();

        const panel = t.ctx.node(scene.panel_idx).rect;
        const cancel = buttonBox(&t.ctx, "Cancel");
        const ok = buttonBox(&t.ctx, "Remove");

        try testing.expectApproxEqAbs(@as(f32, 34), cancel.h, 0.01);
        try testing.expectApproxEqAbs(cancel.h, ok.h, 0.01);
        try testing.expect(cancel.x >= panel.x + 21.9);
        try testing.expect(ok.x >= panel.x + 21.9);
        try testing.expect(cancel.x + cancel.w <= panel.x + panel.w - 21.9);
        try testing.expect(ok.x + ok.w <= panel.x + panel.w - 21.9);

        if (i == 0) {
            wide_cancel = cancel;
            wide_ok = ok;
            try testing.expectApproxEqAbs(cancel.y, ok.y, 0.01);
            try testing.expect(ok.x > cancel.x + cancel.w);
        } else {
            try testing.expectApproxEqAbs(wide_cancel.w, cancel.w, 0.01);
            try testing.expectApproxEqAbs(wide_ok.w, ok.w, 0.01);
            if (w == 180) {
                // Constrained inner width (104 < cancel.w + 8 + ok.w): wraps onto two trailing-aligned rows.
                try testing.expect(ok.y > cancel.y);
                try testing.expectApproxEqAbs(cancel.x + cancel.w, ok.x + ok.w, 0.5);
            }
        }
    }
}

test "kit.dialog centers link ok variant vertically with default cancel button" {
    var scene: DialogScene = .{ .ok_variant = .link };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&scene, DialogScene.view), .{ .width = 360, .height = 240, .scale = 1 });
    defer t.deinit();
    t.ctx.reduced_motion = true;
    t.frame();
    t.frame();

    const cancel = buttonBox(&t.ctx, "Cancel");
    const ok = buttonBox(&t.ctx, "Remove");
    const cancel_cy = cancel.y + cancel.h / 2;
    const ok_cy = ok.y + ok.h / 2;
    try testing.expectApproxEqAbs(cancel_cy, ok_cy, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 34), cancel.h, 0.01);
}
