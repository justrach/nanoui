//! Native transport controls backed by a generated clip and a frame clock.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;
const model = @import("transport.zig");

const Player = struct {
    transport: model.Transport = .{ .duration = model.Clip.duration },
    peaks: [32]f32,

    fn view(player: *Player, c: *ui.Context) void {
        const t = &player.transport;
        t.update(c.time);
        const column = ui.div(c).column().p(20).gap(12);
        defer column.end();

        if (ui.button(c, if (t.available()) "Unload clip" else "Load clip", .{}).clicked) {
            t.* = .{ .duration = if (t.available()) 0 else model.Clip.duration, .volume = t.volume };
        }
        if (!t.available()) {
            ui.label(c, "No clip loaded");
            _ = ui.button(c, "Play", .{ .disabled = true });
            return;
        }

        ui.label(c, "Generated tone");
        {
            ui.row(c, .{ .height = .{ .px = 42 }, .gap = 3, .align_items = .center });
            defer ui.end(c);
            for (player.peaks, 0..) |peak, i| {
                const end = t.duration * @as(f32, @floatFromInt(i + 1)) / player.peaks.len;
                const color = if (end <= t.position) c.theme.accent else c.theme.muted;
                ui.div(c).w(5).h(42 * peak).bg(color).end();
            }
        }
        ui.textf(c, .{}, "Position   {d:.1} / {d:.1} s", .{ t.position, t.duration });
        var position = t.position;
        if (ui.slider(c, &position, .{ .label = "Seek", .max = t.duration })) t.seek(position, c.time);
        if (ui.button(c, if (t.started_at != null) "Pause" else "Play", .{ .variant = .primary }).clicked) t.toggle(c.time);
        {
            ui.row(c, .{ .gap = 8, .align_items = .center });
            defer ui.end(c);
            ui.label(c, "Volume");
            _ = ui.slider(c, &t.volume, .{ .label = "Volume", .width = .{ .px = 145 } });
        }
        if (t.started_at != null) c.animationFrame();
    }
};

pub fn main(init: std.process.Init) !void {
    var player: Player = .{ .peaks = model.Clip.peaks(32) };
    const app = try nano.App.create(init, .{ .name = "Media Transport" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "Media Transport",
        .width = 380,
        .height = 300,
        .content = .{ .view = .init(&player, Player.view) },
    });
    try app.run();
}
