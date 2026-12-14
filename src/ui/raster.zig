//! The renderer on the CPU: the instances `shader.metal` draws, drawn to
//! the same pixels in memory (BGRA, premultiplied, sRGB-encoded values
//! blended as the GPU blends them). Windows present them where nanoui has
//! no GPU renderer, and the Tester renders with it there. A test proves it
//! matches the Metal renderer.
const std = @import("std");
pub const shapes = @import("raster_shapes.zig");
const pictures_mod = @import("raster_picture.zig");
const picture = pictures_mod.picture;
const Source = pictures_mod.Source;
const types = @import("types.zig");
const gpu = @import("gpu.zig");
const glass = @import("glass.zig");
const pic = @import("raster_picture.zig");
const group = @import("raster_group.zig");
const spin_pulse = @import("spin_pulse.zig");
pub const freeLayers = group.freeLayers;

/// The shaders' `time` uniform. Spin and pulse read it; set it before `draw`.
pub var time: f32 = 0;

/// The glyph atlas, as the shader samples it: one byte per texel.
pub const Mask = struct {
    pixels: []const u8,
    size: u32,
    native_pixels: []const u8 = &.{},
    text_params: @import("text_blend.zig").Params = .{},
    /// For glyphs tagged Classic (254, 127): DirectWrite blends GDI Classic
    /// analyses with their own gamma and contrast, not the system default's.
    classic_text_params: @import("text_blend.zig").Params = .{},
    classic_gray_params: @import("text_blend.zig").Params = .{},
};

/// The image atlas: BGRA premultiplied, `size` × `size` (empty: none).
pub const Pictures = struct {
    pixels: []const u8 = &.{},
    size: u32 = 0,
    /// The frame's textures (`ui.texture`): their `bgra` is drawn, or
    /// their pixel buffer's planes made display sRGB (`texture_cpu.zig`).
    textures: []const gpu.Texture = &.{},
    /// The frame's gradients of many stops (`Context.gradients`).
    gradients: []const [4]f32 = &.{},
};

/// Draws `instances` over `clear` into `out` (sized `out.width` ×
/// `out.height` pixels, `scale` pixels a point).
pub fn draw(out: gpu.Pixels, instances: []const gpu.Instance, mask: Mask, pictures: Pictures, scale: f32, clear: types.Color) void {
    drawRegion(out, instances, mask, pictures, scale, clear, .{ 0, 0, out.width, out.height });
}

/// `draw`, only within `region` (pixels: x0, y0, x1, y1); the rest of
/// `out` is kept. Over the pixels of an earlier frame, with the `damage`
/// between the two, it makes the same pixels as drawing it all.
pub fn drawRegion(out: gpu.Pixels, instances: []const gpu.Instance, mask: Mask, pictures: Pictures, scale: f32, clear: types.Color, region: [4]usize) void {
    drawRegionDepth(out, instances, mask, pictures, scale, clear, region, 0);
}

/// `drawRegion`, keeping nested group layers at `depth` and deeper so a
/// masked group does not reuse its own or an ancestor's layer buffer.
pub fn drawRegionDepth(out: gpu.Pixels, instances: []const gpu.Instance, mask: Mask, pictures: Pictures, scale: f32, clear: types.Color, region: [4]usize, depth: u16) void {
    // Opaque, but on the Mac and for a transparent window (a clear of nothing).
    const alpha = if (mask.native_pixels.len > 0 or clear.a == 0) clear.a else 1;
    const px: [4]u8 = .{ unit(clear.b * alpha), unit(clear.g * alpha), unit(clear.r * alpha), unit(alpha) };
    var job: Band = .{ .out = out, .instances = instances, .mask = mask, .pictures = pictures, .scale = scale, .clear = @bitCast(px), .region = region };
    // Glass reads what's drawn beyond its band, and a group is drawn whole
    // before it is composited: the bands meet before each, which one thread
    // draws.
    var start: usize = 0;
    while (true) {
        var end = start;
        while (end < instances.len and !barrier(instances[end].kind)) end += 1;
        job.instances = instances[start..end];
        if (job.instances.len > 0 or job.clear != null) job.share();
        job.clear = null;
        if (end == instances.len) break;
        if (instances[end].kind == gpu.Kind.glass) {
            drawOne(out, &instances[end], mask, pictures, scale, region);
            start = end + 1;
            continue;
        }
        const end_at = gpu.groupEnd(instances, end) orelse instances.len;
        if (end_at > end + 1 and end_at < instances.len) {
            const span = instances[end + 1 .. end_at];
            group.draw(out, span, &instances[end], &instances[end_at], mask, pictures, scale, region, depth);
        }
        start = if (end_at < instances.len) end_at + 1 else instances.len;
    }
}

fn barrier(kind: f32) bool {
    return kind == gpu.Kind.glass or kind == gpu.Kind.layer_begin;
}

/// The most threads a region is drawn on; 1 draws it on the caller's
/// alone (tests compare the two).
pub var threads: usize = Band.thread_limit;

/// Instances drawn into some of a region's rows. A pixel's color depends
/// only on the instances over it, so bands of rows drawn on threads of
/// their own make the pixels one thread would.
const Band = struct {
    out: gpu.Pixels,
    instances: []const gpu.Instance,
    mask: Mask,
    pictures: Pictures,
    scale: f32,
    /// The pixel the rows are cleared to first, if they are.
    clear: ?u32,
    region: [4]usize,

    const thread_limit = 16;
    /// Fewer pixels than this a thread: not worth starting one.
    const min_pixels = 1 << 17;

    fn rows(job: Band, y0: usize, y1: usize) void {
        const r: [4]usize = .{ job.region[0], y0, job.region[2], y1 };
        if (job.clear) |px| {
            const words: []u32 = @alignCast(std.mem.bytesAsSlice(u32, job.out.bytes[0 .. job.out.width * job.out.height * 4]));
            for (y0..y1) |y| @memset(words[y * job.out.width + r[0] .. y * job.out.width + r[2]], px);
        }
        for (job.instances) |*i| drawOne(job.out, i, job.mask, job.pictures, job.scale, r);
    }

    /// About how many pixels the band's instances cover in its region (all
    /// of it when the rows are cleared): a few small instances between
    /// groups or glass are not worth a thread.
    fn work(job: Band) usize {
        const r = job.region;
        const whole = (r[2] - r[0]) * (r[3] - r[1]);
        if (job.clear != null) return whole;
        var sum: usize = 0;
        for (job.instances) |*i| {
            const b = bounds(job.out, i, job.scale) orelse continue;
            const w = @min(b[2], r[2]) -| @max(b[0], r[0]);
            const h = @min(b[3], r[3]) -| @max(b[1], r[1]);
            sum += w * h;
            if (sum >= whole) return whole;
        }
        return sum;
    }

    /// Draws the region's rows, shared among threads when there are many.
    fn share(job: Band) void {
        if (@import("builtin").single_threaded) return job.rows(job.region[1], job.region[3]);
        const height = job.region[3] - job.region[1];
        const cpus = std.Thread.getCpuCount() catch 1;
        const n = @max(1, @min(threads, thread_limit, cpus, job.work() / min_pixels));
        var started: [thread_limit]?std.Thread = @splat(null);
        for (1..n) |k| {
            const y0 = job.region[1] + height * k / n;
            const y1 = job.region[1] + height * (k + 1) / n;
            started[k] = std.Thread.spawn(.{}, Band.rows, .{ job, y0, y1 }) catch blk: {
                job.rows(y0, y1);
                break :blk null;
            };
        }
        job.rows(job.region[1], job.region[1] + height / n);
        for (started[1..n]) |t| if (t) |th| th.join();
    }
};

/// The pixels (x0, y0, x1, y1) in which a frame of `new` instances differs
/// from one of `old`, both drawn `width` × `height` with the same atlases;
/// null when none do. The instances both frames start and end with are
/// the same; between them, those that changed cover what changed. Glass
/// reads what's behind it from beyond its bounds: with glass, all of it.
pub fn damage(width: usize, height: usize, old: []const gpu.Instance, new: []const gpu.Instance, scale: f32) ?[4]usize {
    const out: gpu.Pixels = .{ .bytes = &.{}, .width = width, .height = height };
    for (new) |*i| if (i.kind == gpu.Kind.glass or i.xf[1] != 0 or i.pulse[0] > 0) return .{ 0, 0, width, height };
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
            cover(&region, bounds(out, a, scale));
            cover(&region, bounds(out, b, scale));
        };
    } else {
        for (before) |*a| cover(&region, bounds(out, a, scale));
        for (after) |*b| cover(&region, bounds(out, b, scale));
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
pub fn unit(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}
/// Where a pixel is before the instance's plane transform (`Instance.m`).
pub inline fn unmatrix(i: *const gpu.Instance, wx: f32, wy: f32) [2]f32 {
    if (!gpu.hasMatrix(i)) return .{ wx, wy };
    const det = i.m[0] * i.m[3] - i.m[1] * i.m[2];
    if (@abs(det) < 1e-9) return .{ -1e9, -1e9 };
    const dx = wx - i.mt[0];
    const dy = wy - i.mt[1];
    return .{ (i.m[3] * dx - i.m[2] * dy) / det, (i.m[0] * dy - i.m[1] * dx) / det };
}

/// A pixel's size where a shape is worked out: what a `fwidth` of it finds.
pub inline fn pixelAt(i: *const gpu.Instance, inv: f32) f32 {
    if (!gpu.hasMatrix(i)) return inv;
    return inv / @max(@sqrt(@abs(i.m[0] * i.m[3] - i.m[1] * i.m[2])), 1e-3);
}

pub inline fn unrotate(i: *const gpu.Instance, wx_in: f32, wy_in: f32) [2]f32 {
    const p = unmatrix(i, wx_in, wy_in);
    const k = spin_pulse.pulse(i, time).scale;
    if (i.kind == gpu.Kind.texture) if (gpu.affine(i)) |m| {
        // The map's inverse, about the pivot: back into the box's own
        // coordinates. A map that flattens the box to a line shows nothing.
        const det = m[0] * m[3] - m[1] * m[2];
        if (@abs(det) < 1e-9 or @abs(k) < 1e-9) return .{ -1e9, -1e9 };
        const dx = p[0] - i.xf[2];
        const dy = p[1] - i.xf[3];
        return .{ i.xf[2] + (m[3] * dx - m[1] * dy) / (det * k), i.xf[3] + (-m[2] * dx + m[0] * dy) / (det * k) };
    };
    const a = spin_pulse.angle(i, time);
    if (a == 0 and k == 1) return p;
    if (@abs(k) < 1e-9) return .{ -1e9, -1e9 };
    const dx = p[0] - i.xf[2];
    const dy = p[1] - i.xf[3];
    const ca = @cos(a);
    const sa = @sin(a);
    return .{ i.xf[2] + (ca * dx + sa * dy) / k, i.xf[3] + (-sa * dx + ca * dy) / k };
}

/// The pixels an instance covers: its quad (grown for a shadow's blur),
/// within its clip and the frame.
pub fn bounds(out: gpu.Pixels, i: *const gpu.Instance, scale: f32) ?[4]usize {
    const grow: f32 = if (i.kind == gpu.Kind.shadow or i.kind == gpu.Kind.shadow_out) i.border_width * 3 else 0;
    var rx0 = i.rect[0] - grow;
    var ry0 = i.rect[1] - grow;
    var rx1 = i.rect[0] + i.rect[2] + grow;
    var ry1 = i.rect[1] + i.rect[3] + grow;
    const map = gpu.affine(i);
    if (i.xf[0] != 0 or i.xf[1] != 0 or i.pulse[0] > 0 or map != null) {
        const a = spin_pulse.angle(i, time);
        const k = spin_pulse.pulse(i, time).scale;
        const ca = @cos(a);
        const sa = @sin(a);
        const m = map orelse [4]f32{ ca, -sa, sa, ca };
        const px = i.xf[2];
        const py = i.xf[3];
        const xs = [4]f32{ rx0, rx1, rx0, rx1 };
        const ys = [4]f32{ ry0, ry0, ry1, ry1 };
        rx0 = 1e9;
        ry0 = 1e9;
        rx1 = -1e9;
        ry1 = -1e9;
        for (0..4) |n| {
            const dx = (xs[n] - px) * k;
            const dy = (ys[n] - py) * k;
            const tx = px + m[0] * dx + m[1] * dy;
            const ty = py + m[2] * dx + m[3] * dy;
            rx0 = @min(rx0, tx);
            ry0 = @min(ry0, ty);
            rx1 = @max(rx1, tx);
            ry1 = @max(ry1, ty);
        }
    }
    if (gpu.hasMatrix(i)) {
        const xs = [4]f32{ rx0, rx1, rx0, rx1 };
        const ys = [4]f32{ ry0, ry0, ry1, ry1 };
        rx0 = 1e9;
        ry0 = 1e9;
        rx1 = -1e9;
        ry1 = -1e9;
        for (xs, ys) |x, y| {
            const tx = i.m[0] * x + i.m[2] * y + i.mt[0];
            const ty = i.m[1] * x + i.m[3] * y + i.mt[1];
            rx0 = @min(rx0, tx);
            ry0 = @min(ry0, ty);
            rx1 = @max(rx1, tx);
            ry1 = @max(ry1, ty);
        }
    }
    const x0 = @max(rx0, i.clip[0]);
    const y0 = @max(ry0, i.clip[1]);
    const x1 = @min(rx1, i.clip[2]);
    const y1 = @min(ry1, i.clip[3]);
    if (x1 <= x0 or y1 <= y0) return null;
    const w: f32 = @floatFromInt(out.width);
    const h: f32 = @floatFromInt(out.height);
    // A pixel is drawn when its center is inside, as the GPU rasterizes.
    const px0 = std.math.clamp(@round(x0 * scale), 0, w);
    const py0 = std.math.clamp(@round(y0 * scale), 0, h);
    const px1 = std.math.clamp(@round(x1 * scale), 0, w);
    const py1 = std.math.clamp(@round(y1 * scale), 0, h);
    if (px1 <= px0 or py1 <= py0) return null;
    return .{ @intFromFloat(px0), @intFromFloat(py0), @intFromFloat(px1), @intFromFloat(py1) };
}

pub fn drawOne(out: gpu.Pixels, i: *const gpu.Instance, mask: Mask, pictures: Pictures, scale: f32, region: [4]usize) void {
    if (i.kind == gpu.Kind.layer_begin or i.kind == gpu.Kind.layer_end or i.kind == gpu.Kind.layer_composite) return;
    const all = bounds(out, i, scale) orelse return;
    const b: [4]usize = .{ @max(all[0], region[0]), @max(all[1], region[1]), @min(all[2], region[2]), @min(all[3], region[3]) };
    if (b[2] <= b[0] or b[3] <= b[1]) return;
    if (i.kind == gpu.Kind.text) return @import("raster_glyph.zig").glyph(out, i, mask, scale, b);
    if (i.kind == gpu.Kind.image or i.kind == gpu.Kind.color_text) return pic.picture(out, i, .atlas(pictures), scale, b);
    if (i.kind == gpu.Kind.texture) {
        const slot: usize = @intFromFloat(i.border_width);
        if (slot < pictures.textures.len) pic.texture(out, i, pictures.textures[slot], scale, b);
        return;
    }
    if (i.kind == gpu.Kind.shadow or i.kind == gpu.Kind.shadow_out) return shadow(out, i, scale, b);
    if (i.kind == gpu.Kind.glass) return pane(out, i, scale, b);
    if (i.kind == gpu.Kind.segment or i.kind == gpu.Kind.triangle or i.kind == gpu.Kind.hole) return shapes.draw(out, i, scale, b);
    quad(out, i, pictures.gradients, scale, b);
}

/// Blends a premultiplied color over the pixel at byte `at`.
pub inline fn blend(bytes: []u8, at: usize, r: f32, g: f32, bl: f32, a: f32) void {
    if (a <= 0) return;
    const inv = 1 - a;
    const d = bytes[at..][0..4];
    d[0] = @intFromFloat(@min(255, bl * 255 + @as(f32, @floatFromInt(d[0])) * inv + 0.5));
    d[1] = @intFromFloat(@min(255, g * 255 + @as(f32, @floatFromInt(d[1])) * inv + 0.5));
    d[2] = @intFromFloat(@min(255, r * 255 + @as(f32, @floatFromInt(d[2])) * inv + 0.5));
    d[3] = @intFromFloat(@min(255, a * 255 + @as(f32, @floatFromInt(d[3])) * inv + 0.5));
}

pub fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t = std.math.clamp((x - e0) / (e1 - e0), 0, 1);
    return t * t * (3 - 2 * t);
}

/// The signed distance to a rounded box centered at 0, and the sum of the
/// absolute values of its gradient (what `fwidth` measures per pixel).
pub fn roundedBox(px: f32, py: f32, hw: f32, hh: f32, r: f32) [2]f32 {
    const qx = @abs(px) - hw + r;
    const qy = @abs(py) - hh + r;
    const mx = @max(qx, 0);
    const my = @max(qy, 0);
    const len = @sqrt(mx * mx + my * my);
    const d = len + @min(@max(qx, qy), 0) - r;
    const grad: f32 = if (len > 0) (mx + my) / len else 1;
    return .{ d, grad };
}

pub fn cornerSdf(px: f32, py: f32, hw: f32, hh: f32, r_in: f32) [2]f32 {
    const r = @min(@abs(r_in), @min(hw, hh));
    if (r <= 0 or r_in < 0) return roundedBox(px, py, hw, hh, r);
    const dx = hw - @abs(px);
    const dy = hh - @abs(py);
    const a = @min(dx, dy);
    const b_val = @max(dx, dy);
    const half_long = if (dy >= dx) hh else hw;
    const ext = @min(1.52866495 * r, half_long);
    if (b_val >= ext) return .{ -a, 1 };
    if (b_val >= 0.63149399 * r and a > -0.25 * r) {
        const span = @max(ext - 0.63149399 * r, 1e-5);
        const u = std.math.clamp((ext - b_val) / span, 0, 1);
        const uu = u * u;
        const uuu = uu * u;
        const c3: f32 = 0.00759166;
        const c4: f32 = 0.06728002;
        const c5: f32 = 0.00003973;
        const indent = r * (c3 * uuu + c4 * uuu * u + c5 * uuu * uu);
        const slope = r * (3 * c3 * uu + 4 * c4 * uuu + 5 * c5 * uu * uu) / span;
        const inv_norm = 1 / @sqrt(1 + slope * slope);
        return .{ (indent - a) * inv_norm, (1 + slope) * inv_norm };
    }
    const cx = 0.950248 * r;
    const cr = 0.931599 * r;
    const qx = cx - dx;
    const qy = cx - dy;
    const mx = @max(qx, 0);
    const my = @max(qy, 0);
    const len = @sqrt(mx * mx + my * my);
    const d = len + @min(@max(qx, qy), 0) - cr;
    const grad: f32 = if (len > 0) (mx + my) / len else 1;
    return .{ d, grad };
}

/// How much of the pixel at `wx`, `wy` the instance's clip lets through:
/// all of it, but in the clip's rounded corners (as the shader's
/// `clip_cover`). Pulse alpha is not this: the shader multiplies
/// `v_pulse_alpha` separately, as `clipAndPulse` does here.
pub inline fn clipCover(i: *const gpu.Instance, wx: f32, wy: f32, inv: f32) f32 {
    if (i.clip_round == 0) return 1;
    const round = gpu.clipCorners(i.clip_round);
    const c = i.clip;
    const hw = (c[2] - c[0]) * 0.5;
    const hh = (c[3] - c[1]) * 0.5;
    const r = @min(@abs(round.radius), @min(hw, hh));
    const reach = @min(1.52866495 * r, @max(hw, hh));
    // Between the corners, nothing is cut.
    if ((wx > c[0] + reach and wx < c[2] - reach) or (wy > c[1] + reach and wy < c[3] - reach)) return 1;
    const qx = wx - c[0] - hw;
    const qy = wy - c[1] - hh;
    const bit: u4 = if (qy < 0) (if (qx < 0) 1 else 2) else (if (qx < 0) 8 else 4);
    if (round.corners & bit == 0) return 1;
    const sd = cornerSdf(qx, qy, hw, hh, if (round.radius < 0) -r else r);
    const aa = @max(sd[1] * inv, 0.0001) * 0.5;
    return 1 - smoothstep(-aa, aa, sd[0]);
}

/// Clip coverage times the pulse's alpha, as the shaders' `clip_cover * v_pulse_alpha`.
pub inline fn clipAndPulse(i: *const gpu.Instance, wx: f32, wy: f32, inv: f32) f32 {
    return clipCover(i, wx, wy, inv) * spin_pulse.pulse(i, time).alpha;
}
fn mixColor(a: [4]f32, b: [4]f32, t_in: f32) [4]f32 {
    const t = std.math.clamp(t_in, 0, 1);
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t };
}

fn quad(out: gpu.Pixels, i: *const gpu.Instance, gradients: []const [4]f32, scale: f32, b: [4]usize) void {
    const hw = i.rect[2] * 0.5;
    const hh = i.rect[3] * 0.5;
    const cx = i.rect[0] + hw;
    const cy = i.rect[1] + hh;
    const r_abs = @min(@abs(i.radius), @min(hw, hh));
    const r: f32 = if (i.radius < 0) -r_abs else r_abs;
    const bw = i.border_width;
    const has_border = bw > 0 and i.border_color[3] > 0;
    // A gradient of many stops (uv's y 2), or of two (1).
    const stops = i.uv[1] > 1.5;
    const grad = i.uv[1] > 0.5 and !stops;
    const bottom = if (grad) gpu.gradientBottom(i.uv) else i.color;
    var c = i.color;
    const bc = i.border_color;
    // Inside this, a pixel is wholly the fill: no edge, corner or border.
    const corner_ext: f32 = if (r > 0) 1.52866495 * r else r_abs;
    const solid = @max(corner_ext, if (has_border) bw else 0) + 2 / scale;
    const inv = 1 / scale;
    const local_px = pixelAt(i, inv);
    const rot = i.xf[0] != 0 or i.xf[1] != 0 or i.pulse[0] > 0 or gpu.hasMatrix(i);
    for (b[1]..b[3]) |y| {
        const wy = (@as(f32, @floatFromInt(y)) + 0.5) * inv;
        const row = y * out.width * 4;
        const inner_y = !rot and @abs(wy - cy) < hh - solid;
        if (grad and !rot) c = mixColor(i.color, bottom, (wy - i.rect[1]) / @max(i.rect[3], 1e-4));
        if (stops and !rot) c = gpu.gradientAt(gradients, i.uv, wy - i.rect[1]);
        for (b[0]..b[2]) |x| {
            const wx = (@as(f32, @floatFromInt(x)) + 0.5) * inv;
            const u = unrotate(i, wx, wy);
            if (rot and (u[0] < i.rect[0] or u[1] < i.rect[1] or u[0] > i.rect[0] + i.rect[2] or u[1] > i.rect[1] + i.rect[3])) continue;
            if (grad and rot) c = mixColor(i.color, bottom, (u[1] - i.rect[1]) / @max(i.rect[3], 1e-4));
            if (stops and rot) c = gpu.gradientAt(gradients, i.uv, u[1] - i.rect[1]);
            const pxl = u[0] - cx;
            const py = u[1] - cy;
            const cut = clipAndPulse(i, wx, wy, inv);
            if (inner_y and @abs(pxl) < hw - solid) {
                const a = c[3] * cut;
                blend(out.bytes, row + x * 4, c[0] * a, c[1] * a, c[2] * a, a);
                continue;
            }
            const sd = cornerSdf(pxl, py, hw, hh, r);
            const aa = @max(sd[1] * local_px, 0.0001) * 0.5;
            const coverage = 1 - smoothstep(-aa, aa, sd[0]);
            if (coverage <= 0) continue;
            // Premultiplied: the border is laid over the fill (shader.metal).
            var col: [4]f32 = .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
            if (has_border) {
                const t = smoothstep(-bw - aa, -bw + aa, sd[0]);
                var edge: [4]f32 = .{ bc[0] * bc[3], bc[1] * bc[3], bc[2] * bc[3], bc[3] };
                if (i.uv[0] > 0.5) {
                    const dc = shapes.dashCover(pxl, py, hw, hh, r, bw, inv);
                    for (&edge) |*e| e.* *= dc;
                }
                for (0..4) |k| col[k] += (edge[k] + col[k] * (1 - edge[3]) - col[k]) * t;
            }
            const m = coverage * cut;
            blend(out.bytes, row + x * 4, col[0] * m, col[1] * m, col[2] * m, col[3] * m);
        }
    }
}

/// A pane of glass over what was drawn before it, as `glass.metal` draws
/// it: its backdrop read from the pixels so far, then its color at each
/// pixel, by its rounded edge's coverage.
fn pane(out: gpu.Pixels, i: *const gpu.Instance, scale: f32, b: [4]usize) void {
    const plan = glass.backdropFor(i.*, scale, out.width, out.height) orelse return;
    const im = glass.readBackdrop(std.heap.page_allocator, out, plan) catch return;
    defer std.heap.page_allocator.free(im.pix);
    const inv = 1 / scale;
    const hw = i.rect[2] * 0.5;
    const hh = i.rect[3] * 0.5;
    const r = @min(@abs(i.radius), @min(hw, hh));
    for (b[1]..b[3]) |y| {
        const wy = (@as(f32, @floatFromInt(y)) + 0.5) * inv;
        const row = y * out.width * 4;
        for (b[0]..b[2]) |x| {
            const wx = (@as(f32, @floatFromInt(x)) + 0.5) * inv;
            const sd = roundedBox(wx - i.rect[0] - hw, wy - i.rect[1] - hh, hw, hh, r);
            const aa = @max(sd[1] * inv, 0.0001) * 0.5;
            const k = (1 - smoothstep(-aa, aa, sd[0])) * clipAndPulse(i, wx, wy, inv) * i.uv[2];
            if (k <= 0) continue;
            const c = glass.color(i, im, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, scale);
            blend(out.bytes, row + x * 4, c[0] * k, c[1] * k, c[2] * k, k);
        }
    }
}
fn shadow(out: gpu.Pixels, i: *const gpu.Instance, scale: f32, b: [4]usize) void {
    const hw = i.rect[2] * 0.5;
    const hh = i.rect[3] * 0.5;
    const cx = i.rect[0] + hw;
    const cy = i.rect[1] + hh;
    const r_abs = @min(@abs(i.radius), @min(hw, hh));
    const r: f32 = if (i.radius < 0) -r_abs else r_abs;
    const sigma = @max(i.border_width, 0.25);
    const c = i.color;
    const inv = 1 / scale;
    const knockout = i.kind == gpu.Kind.shadow_out;
    if (gpu.hasMatrix(i) or i.xf[0] != 0 or i.xf[1] != 0 or i.pulse[0] > 0) {
        for (b[1]..b[3]) |y| {
            const wy = (@as(f32, @floatFromInt(y)) + 0.5) * inv;
            const row = y * out.width * 4;
            for (b[0]..b[2]) |x| {
                const wx = (@as(f32, @floatFromInt(x)) + 0.5) * inv;
                const up = unrotate(i, wx, wy);
                const pxl = up[0] - cx;
                const py = up[1] - cy;
                var a = shapes.shadowAlpha(pxl, py, hw, hh, r, sigma) * c[3] * clipAndPulse(i, wx, wy, inv);
                // Knocked out: nothing inside the box (`uv` its offset from the shadow's rect).
                if (knockout) {
                    const s = i.uv[2];
                    const rb: f32 = if (r < 0) -@max(-r - s, 0) else @max(r - s, 0);
                    a *= std.math.clamp(cornerSdf(pxl - i.uv[0], py - i.uv[1], @max(hw - s, 0), @max(hh - s, 0), rb)[0] + 0.5, 0, 1);
                }
                if (a > 0) a = std.math.clamp(a + shapes.shadowDither(x, y), 0, 1);
                blend(out.bytes, row + x * 4, c[0] * a, c[1] * a, c[2] * a, a);
            }
        }
        return;
    }
    const has_round_clip = i.clip_round != 0;
    const step4: shapes.F4 = .{ 0, inv, inv * 2, inv * 3 };
    const pulse = spin_pulse.pulse(i, time).alpha;
    const c3: shapes.F4 = @splat(c[3] * pulse);
    for (b[1]..b[3]) |y| {
        const wy = (@as(f32, @floatFromInt(y)) + 0.5) * inv;
        const py = wy - cy;
        const srow = shapes.ShadowRow.init(py, hw, hh, r, sigma) orelse continue;
        const row = y * out.width * 4;
        var x = b[0];
        if (!has_round_clip and !knockout) {
            while (x + 4 <= b[2]) : (x += 4) {
                const wx0 = (@as(f32, @floatFromInt(x)) + 0.5) * inv;
                const a4 = srow.eval4(@as(shapes.F4, @splat(wx0 - cx)) + step4) * c3;
                inline for (0..4) |lane| {
                    var a = a4[lane];
                    if (a > 0) {
                        a = std.math.clamp(a + shapes.shadowDither(x + lane, y), 0, 1);
                        blend(out.bytes, row + (x + lane) * 4, c[0] * a, c[1] * a, c[2] * a, a);
                    }
                }
            }
        }
        while (x < b[2]) : (x += 1) {
            const wx = (@as(f32, @floatFromInt(x)) + 0.5) * inv;
            const pxl = wx - cx;
            var a = srow.evalScalar(pxl) * c[3] * (if (has_round_clip) clipAndPulse(i, wx, wy, inv) else pulse);
            if (knockout) {
                const s = i.uv[2];
                const rb: f32 = if (r < 0) -@max(-r - s, 0) else @max(r - s, 0);
                a *= std.math.clamp(cornerSdf(pxl - i.uv[0], py - i.uv[1], @max(hw - s, 0), @max(hh - s, 0), rb)[0] + 0.5, 0, 1);
            }
            if (a > 0) {
                a = std.math.clamp(a + shapes.shadowDither(x, y), 0, 1);
                blend(out.bytes, row + x * 4, c[0] * a, c[1] * a, c[2] * a, a);
            }
        }
    }
}
