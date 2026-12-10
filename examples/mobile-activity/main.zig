//! Exercise app foreground notifications with the native mobile host.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

const Probe = struct {
    window: ?*nano.Window = null,
    events: [8]nano.MobileActivity = undefined,
    len: usize = 0,

    fn changed(ctx: ?*anyopaque, state: nano.MobileActivity) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        if (self.len == self.events.len) {
            std.mem.copyForwards(nano.MobileActivity, self.events[0 .. self.len - 1], self.events[1..self.len]);
            self.len -= 1;
        }
        self.events[self.len] = state;
        self.len += 1;
        std.log.info("Mobile activity: {s}", .{@tagName(state)});
        if (self.window) |window| window.redraw();
    }

    fn view(self: *Probe, c: *ui.Context) void {
        const column = ui.div(c).column().p(24).gap(8);
        defer column.end();
        var out: std.Io.Writer.Allocating = .init(c.alloc());
        for (self.events[0..self.len], 0..) |state, i|
            out.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", @tagName(state) }) catch return;
        const history = ui.div(c).column();
        ui.label(c, out.written());
        history.end();
        ui.access.describe(c, history.index, .{ .role = .static_text, .label = "Activity history", .value = out.written() });
    }
};

pub fn main(init: std.process.Init) !void {
    var probe: Probe = .{};
    const app = try nano.App.create(init, .{
        .name = "Mobile Activity",
        .on_activity = .{ .ctx = &probe, .func = Probe.changed },
    });
    defer app.destroy();
    probe.window = try app.newWindow(.{ .title = "Mobile Activity", .content = .{ .view = .init(&probe, Probe.view) } });
    try app.run();
}
