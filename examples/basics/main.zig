//! The app basics: haptic taps (and a slider whose stops click as the
//! knob snaps to them, on a Force Touch trackpad too), the device's
//! location, and a value kept between launches. In the iOS Simulator, set a location with
//! `xcrun simctl location <device> set 1.3145,103.9100`.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const Basics = struct {
    gpa: std.mem.Allocator,
    window: ?*nanoui.Window = null,
    where: ?*nanoui.location.Location = null,
    unsupported: bool = false,
    launches: u32 = 0,
    taps: u32 = 0,
    /// The snapping slider: its value, and which stop it rests on.
    snap: f32 = 0.5,
    landing: nanoui.haptics.Detents = .{},
    sliding: bool = false,

    fn view(s: *Basics, c: *ui.Context) void {
        const sa = c.safe_area;
        const col = ui.div(c).column().sizeFull().gap(12).bg(.hex(0xF2F2F4))
            .pt(sa.top + 12).pb(sa.bottom + 20).pl(sa.left + 20).pr(sa.right + 20);
        defer col.end();
        ui.text(c, "Basics", .{ .size = 28, .weight = .semibold });
        s.card(c, "Location", s.whereText(c));
        s.card(c, "Kept between launches", c.print("Launched {d}x", .{s.launches}));
        s.card(c, "Haptics", c.print("{d} taps", .{s.taps}));
        const row = ui.div(c).row().wrapRows(8).gap(10);
        defer row.end();
        const Effect = union(enum) {
            impact: nanoui.haptics.Impact,
            notice: nanoui.haptics.Notice,
            selection,
        };
        const controls = [_]struct { label: []const u8, effect: Effect }{
            .{ .label = "Light", .effect = .{ .impact = .light } },
            .{ .label = "Medium", .effect = .{ .impact = .medium } },
            .{ .label = "Heavy", .effect = .{ .impact = .heavy } },
            .{ .label = "Select", .effect = .selection },
            .{ .label = "Done", .effect = .{ .notice = .success } },
            .{ .label = "Warning", .effect = .{ .notice = .warning } },
            .{ .label = "Error", .effect = .{ .notice = .failure } },
        };
        for (controls) |control| {
            const b = ui.div(c).px(14).py(10).rounded(14).bg(.hex(0x111111));
            ui.text(c, control.label, .{ .size = 15, .color = .white });
            if (b.clicked()) {
                s.taps += 1;
                switch (control.effect) {
                    .impact => |weight| nanoui.haptics.impact(weight),
                    .notice => |notice| nanoui.haptics.notify(notice),
                    .selection => nanoui.haptics.selection(),
                }
            }
            b.end();
        }
        s.snapSlider(c);
    }

    const stops = [_]f32{ 0, 1.0 / 3.0, 0.5, 2.0 / 3.0, 1 };

    /// A slider with stops at its ends, thirds and half: dragged near one,
    /// the knob snaps onto it and the haptic plays, once, as it does.
    fn snapSlider(s: *Basics, c: *ui.Context) void {
        const run: f32 = 260;
        const knob: f32 = 22;
        const slider = ui.div(c).w(run + knob).h(32).control();
        defer slider.end();
        const it = slider.interaction();
        if (it.pressed) if (it.rect) |rect| {
            if (!s.sliding) {
                s.landing.reset();
                nanoui.haptics.prepare();
            }
            s.sliding = true;
            s.snap = std.math.clamp((c.input.mouse.x - rect.x - knob / 2) / run, 0, 1);
            if (s.landing.update(s.snap, &stops, .{ .radius = 0.03, .hysteresis = 0.01 }, .drag) != null)
                nanoui.haptics.perform(.alignment, .{});
            c.changed = true;
        };
        if (!it.pressed and s.sliding) {
            s.sliding = false;
            if (s.landing.at) |i| s.snap = stops[i];
        }
        // On a stop, the knob sits on it: the click and the snap together.
        const shown = if (s.landing.at) |i| stops[i] else s.snap;
        ui.div(c).absolute().offset(knob / 2, 14).w(run).h(4).roundedFull().bg(.hex(0xD1D1D6)).end();
        for (stops) |t| ui.div(c).absolute().offset(knob / 2 + t * run - 1, 9).w(2).h(14).bg(.hex(0xAEAEB2)).end();
        ui.div(c).absolute().offset(shown * run, 5).size(knob, knob).roundedFull().bg(.hex(0x111111)).end();
    }

    fn card(_: *Basics, c: *ui.Context, title: []const u8, body: []const u8) void {
        const b = ui.div(c).column().wFull().p(16).gap(4).bg(.white).rounded(22);
        defer b.end();
        ui.text(c, title, .{ .size = 13, .color = .hex(0x6e6e73) });
        ui.text(c, body, .{ .size = 17, .tabular = true });
    }

    fn whereText(s: *Basics, c: *ui.Context) []const u8 {
        if (s.unsupported) return "Not on this platform";
        const l = s.where orelse return "Starting";
        if (l.fix) |f| return c.print("{d:.5}, {d:.5} (within {d:.0} m)", .{ f.lat, f.lng, f.accuracy });
        return switch (l.permission) {
            .undecided => "Asking",
            .denied => "Not allowed",
            .allowed => if (l.failed) |e| c.print("No fix yet (error {d})", .{e}) else "Waiting for a fix",
        };
    }

    fn moved(s: *Basics, _: *nanoui.location.Location) void {
        if (s.window) |w| w.redraw();
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const app = try nanoui.App.create(init, .{ .name = "Basics" });
    defer app.destroy();
    var state: Basics = .{ .gpa = gpa };
    const kv = nanoui.kv.standard();
    if (try kv.get(gpa, "launches")) |v| {
        defer gpa.free(v);
        state.launches = std.fmt.parseInt(u32, v, 10) catch 0;
    }
    state.launches += 1;
    try kv.set("launches", try std.fmt.allocPrint(init.arena.allocator(), "{d}", .{state.launches}));
    state.where = nanoui.location.start(gpa, &state, Basics.moved) catch |e| switch (e) {
        error.Unsupported => blk: {
            state.unsupported = true;
            break :blk null;
        },
        else => return e,
    };
    defer if (state.where) |l| l.stop();
    state.window = try app.newWindow(.{ .title = "Basics", .width = 420, .height = 640, .full_bleed = true, .content = .{ .view = .init(&state, Basics.view) } });
    try app.run();
}
