//! A sketch pad for a pen: strokes as wide as the pen presses, drawn
//! through every sample between frames (`Input.pen_samples`) with the system's
//! predicted points ahead of them, a ring where an Apple Pencil hovers, and
//! its double-tap or squeeze doing what the user chose in Settings (here,
//! switching to the eraser and back). Fingers draw too, unless the user
//! chose "Only Draw with Apple Pencil". On the Mac and Windows a tablet's pen
//! draws the same way, a sample per event; elsewhere it draws as a mouse does.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const Dot = struct { at: ui.Point, width: f32 };

const Pad = struct {
    dots: [16384]Dot = undefined,
    len: usize = 0,
    /// Where each stroke starts in `dots`.
    starts: [1024]usize = undefined,
    strokes: usize = 0,
    drawing: bool = false,
    eraser: bool = false,

    fn width(p: ?ui.Pen) f32 {
        const pen = p orelse return 3;
        return 1 + 9 * pen.pressure;
    }

    fn add(s: *Pad, at: ui.Point, w: f32) void {
        if (s.len == s.dots.len) return;
        s.dots[s.len] = .{ .at = at, .width = w };
        s.len += 1;
    }

    fn begin(s: *Pad) void {
        if (s.strokes == s.starts.len) return;
        s.starts[s.strokes] = s.len;
        s.strokes += 1;
        s.drawing = true;
    }

    /// Takes away every stroke that passes within `r` of `at`.
    fn erase(s: *Pad, at: ui.Point, r: f32) void {
        var i: usize = s.strokes;
        while (i > 0) {
            i -= 1;
            const from = s.starts[i];
            const to = if (i + 1 < s.strokes) s.starts[i + 1] else s.len;
            for (s.dots[from..to]) |d| {
                if (std.math.hypot(d.at.x - at.x, d.at.y - at.y) > r + d.width) continue;
                const n = to - from;
                std.mem.copyForwards(Dot, s.dots[from .. s.len - n], s.dots[to..s.len]);
                s.len -= n;
                for (s.starts[i + 1 .. s.strokes]) |*st| st.* -= n;
                std.mem.copyForwards(usize, s.starts[i .. s.strokes - 1], s.starts[i + 1 .. s.strokes]);
                s.strokes -= 1;
                break;
            }
        }
    }

    fn view(s: *Pad, c: *ui.Context) void {
        const in = &c.input;
        if (in.pen_gesture) |g| if (g.preferred == .switch_eraser or g.preferred == .switch_previous) {
            s.eraser = !s.eraser;
        };
        const sa = c.safe_area;
        const page = ui.div(c).column().sizeFull().bg(.hex(0xFBFAF7)).pt(sa.top).pb(sa.bottom).pl(sa.left).pr(sa.right);
        defer page.end();
        {
            const bar = ui.div(c).row().wFull().p(12).gap(12).itemsCenter();
            defer bar.end();
            ui.text(c, if (s.eraser) "Eraser" else "Pen", .{ .size = 17, .weight = .semibold });
            const info = if (in.pen) |p| c.print("pressure {d:.2}  tilt {d:.0},{d:.0}  twist {d:.0}  height {d:.2}", .{ p.pressure, p.tilt_x, p.tilt_y, p.twist, p.distance }) else "";
            ui.text(c, info, .{ .size = 13, .color = .hex(0x6e6e73) });
        }
        const area = ui.div(c).grow().wFull().clip();
        defer area.end();
        const it = area.interaction();
        ui.penDraws(c, area.index);
        const origin: ui.Point = if (it.rect) |r| .{ .x = r.x, .y = r.y } else .{};
        const pen_ok = in.pen != null or !in.pen_only_drawing;
        // The release frame still carries the stroke's last samples.
        if ((it.pressed or s.drawing) and pen_ok) {
            if (it.pressed and !s.drawing and !s.eraser) s.begin();
            // Only a held finger adds its point: a cancelled one is parked off-screen.
            if (in.pen == null and it.pressed) {
                const at: ui.Point = .{ .x = in.mouse.x - origin.x, .y = in.mouse.y - origin.y };
                if (s.eraser) s.erase(at, 12) else s.add(at, width(null));
            }
            for (in.pen_samples.items()) |p| {
                const at: ui.Point = .{ .x = p.at.x - origin.x, .y = p.at.y - origin.y };
                if (s.eraser) s.erase(at, 12) else if (p.pen.contact) s.add(at, width(p.pen));
            }
        }
        if (!it.pressed) s.drawing = false;

        const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
        const ink = ui.Color.hex(0x1d1d1f);
        for (0..s.strokes) |i| {
            const from = s.starts[i];
            const to = if (i + 1 < s.strokes) s.starts[i + 1] else s.len;
            const dots = s.dots[from..to];
            for (dots, 0..) |d, k| {
                cv.circle(d.at, d.width / 2, ink);
                if (k > 0) cv.line(dots[k - 1].at, d.at, .{ .width = d.width, .color = ink });
            }
        }
        // Where the pen is expected next, in a lighter ink: gone next frame.
        if (s.drawing and s.len > 0) {
            var last = s.dots[s.len - 1];
            for (in.pen_predicted.items()) |p| {
                const at: ui.Point = .{ .x = p.at.x - origin.x, .y = p.at.y - origin.y };
                cv.line(last.at, at, .{ .width = last.width, .color = .hex(0x8e8e93) });
                last.at = at;
            }
        }
        // A hovering Pencil: a ring that closes in as it comes down.
        if (in.pen) |p| if (!p.contact) {
            const at: ui.Point = .{ .x = in.mouse.x - origin.x, .y = in.mouse.y - origin.y };
            cv.ring(at, if (s.eraser) 12 else 4 + 20 * p.distance, 1.5, .hex(0x0a84ff));
            c.wants_moves = true;
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Pencil" });
    defer app.destroy();
    const pad = try init.gpa.create(Pad);
    defer init.gpa.destroy(pad);
    pad.* = .{};
    _ = try app.newWindow(.{ .title = "Pencil", .width = 900, .height = 700, .full_bleed = true, .content = .{ .view = .init(pad, Pad.view) } });
    try app.run();
}
