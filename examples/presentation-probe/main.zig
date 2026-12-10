//! One window for comparing input and presentation on a physical display.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;

const Session = struct {
    text: ui.TextBuffer = .{},
    animated: bool = false,

    fn view(s: *Session, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill, .height = .fill, .padding = .all(16), .gap = 12 });
        defer ui.end(c);
        _ = ui.textField(c, &s.text, .{ .placeholder = "Type here", .width = .fill });
        if (ui.button(c, if (s.animated) "Stop animation" else "Start animation", .{}).clicked) s.animated = !s.animated;
        const width: f32 = if (s.animated) 120 + 70 * @sin(@as(f32, @floatCast(c.time)) * 4) else 120;
        ui.div(c).w(width).h(8).bg(c.theme.accent).end();
        if (s.animated) c.animationFrame();
        ui.scroll(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        for (0..100) |row| ui.textf(c, .{}, "Row {d}", .{row + 1});
    }
};

pub fn main(init: std.process.Init) !void {
    var session: Session = .{};
    defer session.text.deinit();
    const app = try nano.App.create(init, .{ .name = "Presentation Probe" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "Presentation Probe",
        .width = 680,
        .height = 500,
        .content = .{ .view = .init(&session, Session.view) },
    });
    try app.run();
}
