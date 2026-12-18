//! What a frame changed, in pixels: the CPU renderer draws only that
//! (`canvas.zig`), the instances that differ and what the clock moved.
const std = @import("std");
const gpu = @import("gpu.zig");
const raster = @import("raster.zig");
const spin_pulse = @import("spin_pulse.zig");

/// The pixels (x0, y0, x1, y1) in which a frame of `new` instances differs
/// from one of `old`, both drawn `width` × `height` with the same atlases;
/// null when none do. The instances both frames start and end with are
/// the same; between them, those that changed cover what changed. Glass
/// reads what's behind it from beyond its bounds: with glass, all of it.
pub fn damage(width: usize, height: usize, old: []const gpu.Instance, new: []const gpu.Instance, scale: f32) ?[4]usize {
    return damageAt(width, height, old, new, scale, raster.time, raster.time);
}

/// `damage`, the old frame drawn at `old_time` and the new at `new_time`:
/// a spinning or pulsing instance the same in both moved by the clock, so
/// where it was and where it is are drawn again.
pub fn damageAt(width: usize, height: usize, old: []const gpu.Instance, new: []const gpu.Instance, scale: f32, old_time: f32, new_time: f32) ?[4]usize {
    const out: gpu.Pixels = .{ .bytes = &.{}, .width = width, .height = height };
    for (new) |*i| if (i.kind == gpu.Kind.glass) return .{ 0, 0, width, height };
    var region = changed(out, old, new, scale);
    if (old_time == new_time) return region;
    const was = raster.time;
    defer raster.time = was;
    raster.time = old_time;
    for (old) |*i| if (spin_pulse.moves(i)) cover(&region, raster.bounds(out, i, scale));
    raster.time = new_time;
    for (new) |*i| if (spin_pulse.moves(i)) cover(&region, raster.bounds(out, i, scale));
    return region;
}

/// The pixels the instances that differ between `old` and `new` cover.
fn changed(out: gpu.Pixels, old: []const gpu.Instance, new: []const gpu.Instance, scale: f32) ?[4]usize {
    var start: usize = 0;
    while (start < old.len and start < new.len and same(&old[start], &new[start])) start += 1;
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > start and new_end > start and same(&old[old_end - 1], &new[new_end - 1])) {
        old_end -= 1;
        new_end -= 1;
    }
    const before = old[start..old_end];
    const after = new[start..new_end];
    var region: ?[4]usize = null;
    if (before.len == after.len) {
        // The same number in between: only the pairs that differ.
        for (before, after) |*a, *b| if (!same(a, b)) {
            cover(&region, raster.bounds(out, a, scale));
            cover(&region, raster.bounds(out, b, scale));
        };
    } else {
        for (before) |*a| cover(&region, raster.bounds(out, a, scale));
        for (after) |*b| cover(&region, raster.bounds(out, b, scale));
    }
    return region;
}
fn same(a: *const gpu.Instance, b: *const gpu.Instance) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

fn cover(region: *?[4]usize, b: ?[4]usize) void {
    const add = b orelse return;
    region.* = if (region.*) |r| .{ @min(r[0], add[0]), @min(r[1], add[1]), @max(r[2], add[2]), @max(r[3], add[3]) } else add;
}
