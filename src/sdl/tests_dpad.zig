//! Where a remote's D-pad takes the focus among boxes that clip and layers
//! over the page, end to end on SDL's offscreen driver (`tests_sdl.zig` has
//! what the tests share).
const std = @import("std");
const c = @import("c.zig");
const sdl = @import("sdl.zig");
const ui = @import("../ui/ui.zig");
const shared = @import("tests_sdl.zig");
const openView = shared.openView;
const tap = shared.tap;

/// The nth Tab stop, in the tree's order.
fn stop(s: *sdl.Surface, n: usize) u64 {
    return s.ctx.last_focusable_ids.items[n];
}

fn button(ctx: *ui.Context, name: []const u8) void {
    _ = ui.button(ctx, name, .{ .focusable = true });
}

/// A list of rows that scrolls, over a bar of two buttons.
const ListOverBar = struct {
    fn view(_: *ListOverBar, ctx: *ui.Context) void {
        ui.column(ctx, .{ .width = .fill, .height = .fill });
        defer ui.end(ctx);
        {
            ui.column(ctx, .{ .width = .fill, .height = .{ .px = 150 }, .scroll = true });
            defer ui.end(ctx);
            for (0..20) |i| {
                var name: [16]u8 = undefined;
                button(ctx, std.fmt.bufPrint(&name, "Row {d}", .{i}) catch unreachable);
            }
        }
        for ([_][]const u8{ "Save", "Cancel" }) |name| button(ctx, name);
    }
};

test "rows scrolled out of a list are not below it for the D-pad" {
    var state: ListOverBar = .{};
    const s = try openView(.init(&state, ListOverBar.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    _ = s.pump();
    const stops = s.ctx.last_focusable_ids.items;
    const save = stops[stops.len - 2];
    const cancel = stops[stops.len - 1];
    s.ctx.focusId(save);
    _ = s.pump();
    tap(s, c.K_DOWN);
    try std.testing.expectEqual(cancel, s.ctx.focus);
    tap(s, c.K_UP);
    try std.testing.expectEqual(save, s.ctx.focus);
    // Up into the list: its last row in sight, and from there on through it.
    tap(s, c.K_UP);
    const row = std.mem.indexOfScalar(u64, s.ctx.last_focusable_ids.items, s.ctx.focus).?;
    try std.testing.expect(row > 0 and row < 10);
    tap(s, c.K_DOWN);
    try std.testing.expectEqual(row + 1, std.mem.indexOfScalar(u64, s.ctx.last_focusable_ids.items, s.ctx.focus).?);
}

/// Three columns: the middle one has a box of tall text with a button under
/// the text, out of sight, between two buttons.
const TextOverButton = struct {
    fn view(_: *TextOverButton, ctx: *ui.Context) void {
        ui.row(ctx, .{ .width = .fill, .height = .fill, .gap = 40 });
        defer ui.end(ctx);
        for (0..3) |col| {
            ui.keyInt(ctx, col);
            ui.column(ctx, .{ .width = .{ .px = 120 }, .gap = 8 });
            defer ui.end(ctx);
            button(ctx, "Top");
            if (col == 1) {
                ui.column(ctx, .{ .width = .fill, .height = .{ .px = 100 }, .scroll = true });
                defer ui.end(ctx);
                ui.column(ctx, .{ .width = .fill, .height = .{ .px = 400 } });
                ui.end(ctx);
                button(ctx, "More");
            }
            button(ctx, "Bottom");
        }
    }
};

test "a button scrolled out under a long text is reached through the box it is in" {
    var state: TextOverButton = .{};
    const s = try openView(.init(&state, TextOverButton.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    _ = s.pump();
    // Top Bottom | Top More Bottom | Top Bottom
    s.ctx.focusId(stop(s, 2));
    _ = s.pump();
    tap(s, c.K_DOWN);
    try std.testing.expectEqual(stop(s, 3), s.ctx.focus);
    _ = s.pump();
    tap(s, c.K_DOWN);
    try std.testing.expectEqual(stop(s, 4), s.ctx.focus);
}

/// A panel over the page, declared in a small box that scrolls.
const PanelOverPage = struct {
    fn view(_: *PanelOverPage, ctx: *ui.Context) void {
        ui.row(ctx, .{ .width = .fill, .height = .fill, .gap = 40 });
        defer ui.end(ctx);
        button(ctx, "Header");
        ui.column(ctx, .{ .width = .{ .px = 60 }, .height = .{ .px = 60 }, .scroll = true });
        defer ui.end(ctx);
        ui.column(ctx, .{ .absolute = true, .offset = .{ .x = 0, .y = 200 }, .layer = 1 });
        defer ui.end(ctx);
        button(ctx, "In the panel");
    }
};

test "a layer over the page isn't clipped by the box it was declared in" {
    var state: PanelOverPage = .{};
    const s = try openView(.init(&state, PanelOverPage.view), .{ .dpad = true, .gles = false });
    defer s.destroy();
    _ = s.pump();
    _ = s.pump();
    s.ctx.focusId(stop(s, 0));
    _ = s.pump();
    try std.testing.expect(@import("spatial.zig").move(&s.ctx, .down));
    try std.testing.expectEqual(stop(s, 1), s.ctx.focus);
}
