//! `Style.spin` and `Style.pulse`: the frames they ask for, the CPU
//! renderer turning and breathing them as the GPU's shaders do, only what
//! the clock moved drawn again, and both still under Reduce Motion.
const std = @import("std");
const testing = std.testing;
const ui = @import("ui.zig");
const raster = @import("raster.zig");
const gpu = @import("gpu.zig");

/// A spinner and a pulse, for GPU/CPU parity at a non-zero clock.
pub const SpinPulse = struct {
    pub fn view(_: *@This(), c: *ui.Context) void {
        const root = ui.div(c).sizeFull().bg(.white);
        defer root.end();
        const spin = ui.div(c).absolute().offset(20, 20).w(24).h(10).bg(.hex(0xcc2244));
        c.node(spin.index).style.spin = std.math.pi;
        spin.end();
        const pulse = ui.div(c).absolute().offset(70, 18).w(28).h(16).rounded(6).bg(.hex(0x2266cc));
        c.node(pulse.index).style.pulse = .{ .period = 1.2, .scale_amp = 0.25, .alpha_low = 0.4 };
        pulse.end();
    }
};

test "spin asks for fast time-driven frames, pulse for slow" {
    const Spin = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
            c.node(d.index).style.spin = 8;
            d.end();
        }
    };
    var spin: Spin = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&spin, Spin.view), .{ .width = 40, .height = 40 });
    defer t.deinit();
    try testing.expect(t.ctx.time_driven == .fast);
    try testing.expect(!t.ctx.animating);
    try testing.expect(t.ctx.frame_in == null);

    const Pulse = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
            c.node(d.index).style.pulse = .{ .period = 1.6, .scale_amp = 0, .alpha_low = 0.45 };
            d.end();
        }
    };
    var pulse: Pulse = .{};
    var p: ui.Tester = undefined;
    try p.init(testing.allocator, .init(&pulse, Pulse.view), .{ .width = 40, .height = 40 });
    defer p.deinit();
    try testing.expect(p.ctx.time_driven == .slow);
}

test "the CPU renderer applies spin and pulse as time moves" {
    const gpa = testing.allocator;
    var s: SpinPulse = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, SpinPulse.view), .{ .width = 120, .height = 60, .scale = 1 });
    defer t.deinit();
    const w: usize = @intFromFloat(t.size.w * t.scale);
    const h: usize = @intFromFloat(t.size.h * t.scale);
    const bytes_a = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(bytes_a);
    const bytes_b = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(bytes_b);
    t.time = 0;
    t.frame();
    raster.time = 0;
    raster.draw(.{ .bytes = bytes_a, .width = w, .height = h }, t.instances.items, .{ .pixels = &.{}, .size = 0 }, .{}, t.scale, .white);
    t.time = 0.5;
    t.frame();
    raster.time = 0.5;
    defer raster.time = 0;
    raster.draw(.{ .bytes = bytes_b, .width = w, .height = h }, t.instances.items, .{ .pixels = &.{}, .size = 0 }, .{}, t.scale, .white);
    var differ: usize = 0;
    for (bytes_a, bytes_b) |x, y| {
        if (x != y) differ += 1;
    }
    try testing.expect(differ > 40);
}

fn whole(gpa: std.mem.Allocator, t: *ui.Tester, time: f32) !gpu.Pixels {
    const w: usize = @intFromFloat(t.size.w * t.scale);
    const h: usize = @intFromFloat(t.size.h * t.scale);
    const out: gpu.Pixels = .{ .bytes = try gpa.alloc(u8, w * h * 4), .width = w, .height = h };
    const was = raster.time;
    defer raster.time = was;
    raster.time = time;
    raster.draw(out, t.instances.items, .{ .pixels = &.{}, .size = 0 }, .{}, t.scale, .white);
    return out;
}

test "drawing only what the clock moved makes the pixels drawing it all does" {
    const gpa = testing.allocator;
    var s: SpinPulse = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, SpinPulse.view), .{ .width = 120, .height = 60, .scale = 2 });
    defer t.deinit();
    t.time = 0;
    t.frame();
    const shown = try whole(gpa, &t, 0);
    defer gpa.free(shown.bytes);
    const before = try gpa.dupe(gpu.Instance, t.instances.items);
    defer gpa.free(before);
    t.time = 0.3;
    t.frame();
    // Nothing changed but the clock: drawn at the same time, nothing to do.
    try testing.expectEqualSlices(gpu.Instance, before, t.instances.items);
    try testing.expectEqual(@as(?[4]usize, null), raster.damageAt(shown.width, shown.height, before, before, t.scale, 0, 0));
    // The spinner and the pulse, where they were and where they are: not the whole window.
    const d = raster.damageAt(shown.width, shown.height, before, t.instances.items, t.scale, 0, 0.3) orelse return error.NoDamage;
    try testing.expect((d[2] - d[0]) * (d[3] - d[1]) < shown.width * shown.height / 2);
    raster.time = 0.3;
    defer raster.time = 0;
    raster.drawRegion(shown, t.instances.items, .{ .pixels = &.{}, .size = 0 }, .{}, t.scale, .white, d);
    const now = try whole(gpa, &t, 0.3);
    defer gpa.free(now.bytes);
    try testing.expectEqualSlices(u8, now.bytes, shown.bytes);
}

test "the CPU renderer turns and breathes as Metal does" {
    // Where text is nanoui's own there is no Metal renderer to compare.
    if (@import("text.zig").portable) return error.SkipZigTest;
    const gpa = testing.allocator;
    var s: SpinPulse = .{};
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&s, SpinPulse.view), .{ .width = 120, .height = 60, .scale = 2 });
    defer t.deinit();
    t.time = 0.4;
    t.frame();
    const metal = try t.render(gpa);
    defer metal.deinit(gpa);
    const cpu = try whole(gpa, &t, 0.4);
    defer gpa.free(cpu.bytes);
    var total: u64 = 0;
    var off: usize = 0;
    for (metal.bytes, cpu.bytes) |a, b| {
        const diff = if (a > b) a - b else b - a;
        total += diff;
        if (diff > 16) off += 1;
    }
    const mean = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(cpu.bytes.len));
    try testing.expect(mean < 0.5);
    try testing.expect(off * 1000 < cpu.bytes.len);
}

test "under Reduce Motion a spinner rests at its angle and a pulse is still" {
    const Turned = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const d = ui.div(c).w(16).h(16).bg(c.theme.accent);
            c.node(d.index).style.rotation = 0.5;
            c.node(d.index).style.spin = 8;
            c.node(d.index).style.pulse = .{ .period = 1.6, .scale_amp = 0.2, .alpha_low = 0.45 };
            d.end();
        }
    };
    var v: Turned = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&v, Turned.view), .{ .width = 40, .height = 40 });
    defer t.deinit();
    try testing.expect(t.ctx.time_driven == .fast);
    t.ctx.reduce_motion = true;
    t.frame();
    try testing.expect(t.ctx.time_driven == .none);
    var turned: usize = 0;
    for (t.instances.items) |*i| {
        try testing.expect(!@import("spin_pulse.zig").moves(i));
        if (i.xf[0] == 0.5) turned += 1;
    }
    try testing.expect(turned > 0);
}

test "a canvas's lines in a pulsing box keep their alpha, as the shaders' do" {
    // Lines and triangles aren't turned or breathed by any shader.
    const line: gpu.Instance = .{
        .rect = .{ 0, 0, 20, 8 },
        .color = .{ 1, 0, 0, 1 },
        .uv = .{ 2, 4, 18, 4 },
        .border_width = 4,
        .kind = gpu.Kind.segment,
        .pulse = .{ 2, 0, 0, 0 },
    };
    var bytes: [20 * 8 * 4]u8 = undefined;
    const out: gpu.Pixels = .{ .bytes = &bytes, .width = 20, .height = 8 };
    raster.time = 0;
    raster.draw(out, &.{line}, .{ .pixels = &.{}, .size = 0 }, .{}, 1, .{});
    // The middle of the line, red at full alpha (BGRA) though the pulse is at 0.
    try testing.expectEqual(@as(u8, 255), bytes[(4 * 20 + 10) * 4 + 2]);
    try testing.expectEqual(@as(u8, 255), bytes[(4 * 20 + 10) * 4 + 3]);
}
