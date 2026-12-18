//! `Style.spin` and `Style.pulse`, as shader.metal and shader.glsl apply
//! them from the frame's clock (`time`).
const std = @import("std");
const gpu = @import("gpu.zig");

/// Whether the instance moves with the clock alone: what a frame drawn at
/// another time has to draw again though nothing else changed.
pub fn moves(i: *const gpu.Instance) bool {
    return i.xf[1] != 0 or i.pulse[0] > 0;
}

/// The box's turn at `time`: its rest angle plus spin × seconds.
pub fn angle(i: *const gpu.Instance, time: f32) f32 {
    return i.xf[0] + i.xf[1] * time;
}

/// The pulse's scale about the pivot and its alpha at `time`.
pub fn pulse(i: *const gpu.Instance, time: f32) struct { scale: f32, alpha: f32 } {
    if (i.pulse[0] <= 0) return .{ .scale = 1, .alpha = 1 };
    const s = 0.5 - 0.5 * @cos(2 * std.math.pi * time / i.pulse[0]);
    return .{ .scale = 1 + i.pulse[1] * (2 * s - 1), .alpha = i.pulse[2] + (1 - i.pulse[2]) * s };
}

test "spin is rest plus rate times the clock" {
    const i: gpu.Instance = .{ .rect = .{ 0, 0, 1, 1 }, .color = .{ 1, 1, 1, 1 }, .xf = .{ 0.25, 2, 0, 0 } };
    try std.testing.expectEqual(@as(f32, 0.25), angle(&i, 0));
    try std.testing.expectEqual(@as(f32, 2.25), angle(&i, 1));
}

test "pulse breathes scale and alpha through one period" {
    const i: gpu.Instance = .{ .rect = .{ 0, 0, 1, 1 }, .color = .{ 1, 1, 1, 1 }, .pulse = .{ 2, 0.2, 0.5, 0 } };
    const a = pulse(&i, 0);
    const b = pulse(&i, 1);
    const c = pulse(&i, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), a.scale, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), a.alpha, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), b.scale, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), b.alpha, 1e-5);
    try std.testing.expectApproxEqAbs(a.scale, c.scale, 1e-5);
    try std.testing.expectApproxEqAbs(a.alpha, c.alpha, 1e-5);
}
