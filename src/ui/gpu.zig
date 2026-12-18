//! What the renderers draw, whichever draws it: instanced quads that are
//! rounded rectangles with borders, glyphs and icons from the atlas,
//! shadows, pictures from the image atlas, or panes of glass, each clipped. Metal draws them on macOS (`metal.zig`, with
//! `shader.metal`); `raster.zig` draws the same pixels on the CPU.
const types = @import("types.zig");
const std = @import("std");

/// One quad, as the shader reads it.
pub const Instance = extern struct {
    rect: [4]f32,
    color: [4]f32,
    border_color: [4]f32 = .{ 0, 0, 0, 0 },
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    clip: [4]f32 = .{ -1e6, -1e6, 1e6, 1e6 },
    radius: f32 = 0,
    border_width: f32 = 0,
    kind: f32 = 0,
    /// The clip's rounded corners (`clipRound`): 0 for a plain rectangle.
    clip_round: f32 = 0,
    xf: [4]f32 = .{ 0, 0, 0, 0 },
    pulse: [4]f32 = .{ 0, 0, 1, 0 },
    /// Motion blur's vector (x, y), and the face it is on (`Style.face`:
    /// 0 both, 1 front, 2 back) with the x a back face mirrors about.
    vel: [4]f32 = .{ 0, 0, 0, 0 },
    /// A turn about the vertical axis (`Style.turn`): the angle (radians),
    /// the eye's distance (points, 0 flat), and the pivot's x, y.
    turn: [4]f32 = .{ 0, 0, 0, 0 },
    /// A plane transform of where everything else puts it (`Style.transform`):
    /// x' = m0 x + m2 y + mt0, y' = m1 x + m3 y + mt1. Its clip is where it
    /// lands; shapes are worked out before it, so a rounded corner stays one.
    m: [4]f32 = .{ 1, 0, 0, 1 },
    mt: [4]f32 = .{ 0, 0, 0, 0 },
};
comptime {
    std.debug.assert(@sizeOf(Instance) == 192);
}

/// Whether `i` carries a transform other than none.
pub fn hasMatrix(i: *const Instance) bool {
    return i.m[0] != 1 or i.m[1] != 0 or i.m[2] != 0 or i.m[3] != 1 or i.mt[0] != 0 or i.mt[1] != 0;
}

/// The clip rectangle's corners rounded by `radius`: those in `corners`
/// (1 top left, 2 top right, 4 bottom right, 8 bottom left), packed in one
/// float as the shader reads it. Negative radius keeps circular corners,
/// positive radius keeps the continuous corner shape.
pub fn clipRound(radius: f32, corners: u4) f32 {
    if (corners == 0 or radius == 0) return 0;
    const packed_radius = @as(f32, @floatFromInt(corners)) * 4096 + @min(@abs(radius), 4095);
    return if (radius < 0) -packed_radius else packed_radius;
}

/// `clipRound` unpacked: the radius and the corners.
pub fn clipCorners(v: f32) struct { radius: f32, corners: u4 } {
    if (v == 0) return .{ .radius = 0, .corners = 0 };
    const magnitude = @abs(v);
    const m = @floor(magnitude / 4096);
    const radius = magnitude - m * 4096;
    return .{ .radius = if (v < 0) -radius else radius, .corners = @intFromFloat(m) };
}

pub const Kind = struct {
    pub const quad: f32 = 0;
    pub const text: f32 = 1;
    pub const shadow: f32 = 2;
    /// A picture from the image atlas (`images.zig`), its corners rounded.
    pub const image: f32 = 3;
    /// A pane of Liquid Glass over what was drawn before it (`glass.zig`):
    /// `color` its tint, `uv` its bezel, refraction, opacity and rim width,
    /// `border_color` its tone (low, high, curve, saturation), and
    /// `border_width` the blur of what shows through, all in points.
    /// Sidebar: uv.x = -1, uv.y = edge fade, uv.w = reflection strength.
    pub const glass: f32 = 4;
    /// A shadow drawn outside its box only (`Shadow.knockout`): what is
    /// under the box shows through it. `uv`'s x, y: where the box is from
    /// the shadow's rect, in points.
    pub const shadow_out: f32 = 5;
    /// A line (`ui.Canvas`): from `uv`'s first point to its second, in
    /// points, `border_width` wide, its ends round; dashed when
    /// `border_color` holds a dash's length, the gap's and where the line
    /// starts in them. `rect` bounds it.
    pub const segment: f32 = 6;
    /// A filled triangle (`ui.Canvas`): its corners `uv`'s two points and
    /// `border_color`'s first; `border_color`'s third says which edges are
    /// smoothed (1 the first to the second, 2 the second to the third, 4
    /// the third to the first), the others shared with triangles beside it,
    /// cut sharp so the two meet without a seam. `rect` bounds it.
    pub const triangle: f32 = 7;
    /// A texture the app gave this frame (`ui.texture`, a video frame):
    /// `uv` the part of it shown, `border_width` its slot in the frame's
    /// textures, its corners rounded as a picture's.
    pub const texture: f32 = 8;
    pub const layer_begin: f32 = 9;
    pub const layer_end: f32 = 10;
    pub const layer_composite: f32 = 11;
    /// A rounded box cut out of the frame (`ui.hole`), drawn as a quad's
    /// fill: what's under the frame (a map) shows there.
    pub const hole: f32 = 12;
    /// A premultiplied color glyph from the BGRA image atlas on Apple hosts.
    pub const color_text: f32 = 13;
};

/// The matching end of a grouped subtree, including nested masks. A
/// malformed stream cannot accidentally consume the remainder of a frame.
pub fn groupEnd(instances: []const Instance, begin: usize) ?usize {
    if (begin >= instances.len or instances[begin].kind != Kind.layer_begin) return null;
    var depth: usize = 1;
    var at = begin + 1;
    while (at < instances.len) : (at += 1) {
        if (instances[at].kind == Kind.layer_begin) depth += 1;
        if (instances[at].kind == Kind.layer_end) {
            depth -= 1;
            if (depth == 0) return at;
        }
    }
    return null;
}

test "scroll fade groups match nested ends without changing the instance ABI" {
    const begin: Instance = .{ .rect = .{ 0, 0, 10, 10 }, .color = .{ 1, 1, 1, 1 }, .kind = Kind.layer_begin };
    var end = begin;
    end.kind = Kind.layer_end;
    const nested = [_]Instance{ begin, begin, end, end };
    try std.testing.expectEqual(@as(?usize, 3), groupEnd(&nested, 0));
    try std.testing.expectEqual(@as(?usize, 2), groupEnd(&nested, 1));
    try std.testing.expectEqual(@as(?usize, null), groupEnd(nested[0..3], 0));
    try std.testing.expectEqual(@as(?usize, null), groupEnd(&nested, 2));
}

/// A texture's linear map (`Kind.texture` with `border_color` set, from
/// `ui.textureAffine`): its 2×2 matrix (row major) after its turn by
/// `xf[0]`, folded into one, applied about the pivot `xf[2..4]`. Null for
/// every other instance.
pub fn affine(i: *const Instance) ?[4]f32 {
    return affineAt(i, i.xf[0]);
}

/// The same with the turn at `angle`: a spinning texture's, at a moment.
pub fn affineAt(i: *const Instance, angle: f32) ?[4]f32 {
    if (i.kind != Kind.texture) return null;
    const m = i.border_color;
    if (m[0] == 0 and m[1] == 0 and m[2] == 0 and m[3] == 0) return null;
    const ca = @cos(angle);
    const sa = @sin(angle);
    // M · R, where R turns by the angle: [ca, -sa; sa, ca].
    return .{ m[0] * ca + m[1] * sa, -m[0] * sa + m[1] * ca, m[2] * ca + m[3] * sa, -m[2] * sa + m[3] * ca };
}

test "a texture's linear map folds its turn in, and is nothing on other instances" {
    var i: Instance = .{ .rect = .{ 0, 0, 10, 10 }, .color = .{ 1, 1, 1, 1 }, .kind = Kind.texture, .border_color = .{ 1, 0.5, 0, 1 } };
    try std.testing.expectEqual([4]f32{ 1, 0.5, 0, 1 }, affine(&i).?);
    i.xf = .{ std.math.pi / 2.0, 0, 5, 5 };
    const m = affine(&i).?;
    // A shear after a quarter turn: x' = 0.5·x - y, y' = x.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), m[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -1), m[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), m[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), m[3], 1e-6);
    i.kind = Kind.image;
    try std.testing.expect(affine(&i) == null);
}

/// Pixels the app gives a frame to show (`ui.texture`), changing as often
/// as it likes: a video's frames. On macOS a CVPixelBuffer (Metal
/// compatible) is wrapped as a texture without a copy, a plane at a time;
/// an app's own MTLTexture (`mtl_texture`) is drawn as it is; on Windows an
/// ID3D11Texture2D (`d3d11_texture`: a Media Foundation decoder's NV12 or
/// P010 output, or BGRA) is copied and converted on the GPU; else, or for
/// the CPU renderer, `bgra` (premultiplied, `stride` bytes a row, 0 for
/// `width * 4`) is drawn. A frame that isn't BGRA, or that has a LUT, is
/// first made display sRGB at its own size by the colour stage
/// (`texture_post.metal`, mirrored on the CPU by `color.zig`).
pub const Texture = struct {
    width: u32,
    height: u32,
    bgra: []const u8 = &.{},
    stride: usize = 0,
    /// A CVPixelBufferRef, kept alive by the app until the frame is drawn.
    /// `pixel_buffer.texture` fills in its format, range, matrix and
    /// transfer from the buffer itself.
    pixel_buffer: ?*anyopaque = null,
    /// An app's MTLTexture (made on `ui.metalDevice()`, filled in its own
    /// passes: `Surface.before_encode`), kept alive by the app until the
    /// frame is drawn. A float or sRGB one holds linear light and is
    /// encoded for the display; any other is shown as its values are. One
    /// with mipmaps, shown smaller than it is, is sampled from them (not
    /// once the colour stage has run: its output has one level).
    mtl_texture: ?*anyopaque = null,
    /// Borrowed handles on the shared browser GPUDevice.
    web_texture: u32 = 0,
    web_external: u32 = 0,
    /// An app's ID3D11Texture2D, made on `ui.d3d11Device()` (a decoder
    /// bound to it with `IMFDXGIDeviceManager::ResetDevice`), and the
    /// subresource shown: a decoder's surfaces are one texture array, a
    /// frame its slice. Its DXGI format says what its pixels are (NV12
    /// `ycbcr420_8`, P010 `ycbcr420_10`, BGRA `bgra8`, RGBA half floats
    /// `rgba16f`) whatever `format` says; `range`, `matrix`, `transfer` and
    /// the LUTs apply as to any texture. The app keeps it alive until the
    /// frame is drawn, and nanoui holds a reference of its own until the
    /// window's next frame is prepared (it was presented by then). A
    /// window that stops drawing (idle, minimized, paused) keeps its last
    /// frame's textures held until it draws again or closes, so a decoder
    /// with a fixed surface pool must expect one surface per texture that
    /// frame drew to stay pinned meanwhile. One made on another device is
    /// read back by the CPU.
    d3d11_texture: ?*anyopaque = null,
    subresource: u32 = 0,
    format: Format = .bgra8,
    range: Range = .video,
    matrix: Matrix = .bt709,
    transfer: Transfer = .rec709,
    /// HDR (PQ, HLG) and linear half-float frames: highlights compressed
    /// into SDR (`hdr_to_sdr`), else clipped at 100 nits.
    tone_map: bool = true,
    /// A look applied first (a camera's log to Rec. 709), then the output
    /// LUT (`ui.lut`), both on display-encoded colour.
    source_lut: ?Lut = null,
    lut: ?Lut = null,
    /// What an RGB texture's values already are (`Encoding`). `.auto`, the
    /// default, draws it as every field above says, as before.
    encoding: Encoding = .auto,

    /// Whether the colour stage must run before the frame is drawn on a
    /// surface showing `colour`: a `.surface_linear` texture is drawn as
    /// it is on an extended one.
    pub fn needsPostOn(t: Texture, colour: SurfaceColour) bool {
        if (colour == .extended_linear and t.effectiveEncoding() == .surface_linear) return false;
        return t.needsPost();
    }

    /// Whether the colour stage must run before the frame is drawn on an
    /// SDR surface.
    pub fn needsPost(t: Texture) bool {
        return switch (t.effectiveEncoding()) {
            .auto => t.format != .bgra8 or t.lut != null or t.source_lut != null,
            .display_sdr => false,
            .surface_linear => true,
        };
    }

    /// `encoding`, or `.auto` for a Y'CbCr format: its range, matrix and
    /// transfer say what its codes are, whatever `encoding` says.
    pub fn effectiveEncoding(t: Texture) Encoding {
        return switch (t.format) {
            .bgra8, .rgba16f => t.encoding,
            .ycbcr420_8, .ycbcr420_10, .ycbcr422_10, .ycbcr444_10 => .auto,
        };
    }
};

/// What an app's RGB texture holds, for an app that does its own colour
/// management (`Texture.encoding`). Anything but `.auto` passes the frame
/// through: `transfer`, `tone_map` and both LUTs are ignored.
pub const Encoding = enum {
    /// As `format`, `transfer`, `tone_map` and the LUTs say.
    auto,
    /// Already encoded for this surface (display sRGB on an SDR one),
    /// premultiplied: sampled as stored, alpha included, whatever its pixel
    /// format (BGRA8, RGBA16F, RGB10A2, or an sRGB one, whose decoded
    /// samples are encoded again).
    display_sdr,
    /// Linear light in Rec. 709 primaries, SDR white at 1.0, values above
    /// it kept: never tone mapped. An SDR surface shows it clamped to
    /// [0, 1] and sRGB encoded (the colour stage's source mode 4), its
    /// alpha kept.
    surface_linear,
};

/// What a window's surface shows its pixels as (`Surface.setColour`):
/// display sRGB in 8 bits (every surface, by default), or extended-range
/// linear light in half floats (SDR white at `DisplayInfo.sdr_white_scale`,
/// brighter values kept, on a display with headroom). An extended surface
/// still draws the UI in 8-bit sRGB and composites it, decoded, with the
/// `.surface_linear` textures it shows: nothing else changes for the app.
pub const SurfaceColour = enum { sdr_srgb, extended_linear };

/// What the display under a surface can show, as the surface last read it.
/// The defaults describe an SDR display, which is what a surface that can't
/// tell (offscreen, OpenGL, the CPU renderer) reports.
pub const DisplayInfo = struct {
    /// How far above SDR white the display can go now, and at most: 1 on
    /// an SDR display. On macOS `headroom_now` stays 1 until a surface asks
    /// for extended range (EDR), and moves with the brightness.
    headroom_now: f32 = 1,
    headroom_potential: f32 = 1,
    /// SDR white and the display's peak, in nits (Windows reports both; on
    /// macOS SDR white is taken as 100 and the peak as 100 × the potential
    /// headroom).
    sdr_white_nits: f32 = 100,
    max_nits: f32 = 100,
    /// The output is HDR (macOS: the display has headroom; Windows: the
    /// output's colour space is HDR10), and the display's gamut is wider
    /// than sRGB (Display P3 or more).
    hdr_output: bool = false,
    wide_gamut: bool = false,
    /// The value an extended surface draws SDR white at, which the UI is
    /// scaled by and a `.surface_linear` texture's SDR white should be
    /// written at: 1 on macOS (EDR's 1.0 is SDR white), SDR white over 80
    /// nits on Windows (scRGB's 1.0 is 80 nits).
    sdr_white_scale: f32 = 1,

    /// Whether an extended surface can show anything brighter than SDR
    /// white here.
    pub fn hasHeadroom(d: DisplayInfo) bool {
        return d.hdr_output and d.headroom_potential > 1.0;
    }
};

/// What a texture's pixels are: BGRA (display sRGB, premultiplied), two-
/// plane Y'CbCr (luma, then interleaved chroma: NV12, P010 and the 10-bit
/// 4:2:2 and 4:4:4 the ProRes decoders make), or linear half floats.
pub const Format = enum { bgra8, ycbcr420_8, ycbcr420_10, ycbcr422_10, ycbcr444_10, rgba16f };
/// Video (16-235) or full (0-255) code values, as the post shader's `rangeMode`.
pub const Range = enum(u32) { video = 0, full = 1 };
/// The Y'CbCr matrix, as the post shader's `matrixMode`.
pub const Matrix = enum(u32) { bt709 = 0, bt601 = 1, bt2020 = 2 };
/// How the frame's values encode light, as the post shader's `transferMode`.
pub const Transfer = enum(u32) { rec709 = 0, srgb = 1, linear = 2, pq = 3, hlg = 4 };

/// A 3D LUT (`ui.lut`): `size`³ RGBA half floats, red fastest (a .cube's
/// order), over `domain_min` to `domain_max`. Its data is kept by the app;
/// the GPU's copy is made once per key.
pub const Lut = struct {
    key: u64,
    size: u16,
    data: []const f16,
    domain_min: [3]f32 = .{ 0, 0, 0 },
    domain_max: [3]f32 = .{ 1, 1, 1 },

    pub const max_size = 65;

    pub fn valid(l: Lut) bool {
        const n: usize = l.size;
        return l.size >= 2 and l.size <= max_size and l.data.len >= n * n * n * 4;
    }
};

/// Called with the frame's MTLCommandBuffer before nanoui encodes into it
/// (`Surface.before_encode`): an app's own compute or render passes, whose
/// textures the frame then shows (`Texture.mtl_texture`).
pub const BeforeEncode = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, cmd_buffer: *anyopaque) void,
};

/// The last instance that is a plain, opaque quad covering all of `size`
/// (a window's background): everything before it is hidden, so it can be
/// the frame's clear color instead of shaded pixels. Null if there is
/// none, or if a group, pane of glass, hole or texture comes before it
/// (their passes must still run in order).
pub fn lastCover(instances: []const Instance, size: types.Size) ?usize {
    var found: ?usize = null;
    for (instances, 0..) |inst, k| {
        const kind = inst.kind;
        if (kind == Kind.glass or kind == Kind.layer_begin or kind == Kind.layer_end or kind == Kind.hole or kind == Kind.texture) return found;
        if (kind != Kind.quad or inst.color[3] < 1) continue;
        if (inst.radius != 0 or (inst.border_width > 0 and inst.border_color[3] > 0) or inst.uv[1] != 0 or hasMatrix(&inst)) continue;
        if (inst.clip_round != 0 or inst.xf[0] != 0 or inst.xf[1] != 0 or inst.pulse[0] > 0) continue;
        if (inst.vel[0] != 0 or inst.vel[1] != 0 or inst.vel[2] != 0 or inst.turn[0] != 0) continue;
        const r = inst.rect;
        if (r[0] > 0 or r[1] > 0 or r[0] + r[2] < size.w or r[1] + r[3] < size.h) continue;
        const c = inst.clip;
        if (c[0] > 0 or c[1] > 0 or c[2] < size.w or c[3] < size.h) continue;
        found = k;
    }
    return found;
}

test "lastCover: a full opaque quad hides what came before it" {
    const full: Instance = .{ .rect = .{ 0, 0, 100, 50 }, .color = .{ 0.1, 0.2, 0.3, 1 } };
    const small: Instance = .{ .rect = .{ 10, 10, 5, 5 }, .color = .{ 1, 1, 1, 1 } };
    const sz: types.Size = .{ .w = 100, .h = 50 };
    try std.testing.expectEqual(@as(?usize, 2), lastCover(&.{ small, full, full, small }, sz));
    var clear = full;
    clear.color[3] = 0.5;
    try std.testing.expectEqual(@as(?usize, 0), lastCover(&.{ full, clear, small }, sz));
    var round = full;
    round.radius = 4;
    try std.testing.expectEqual(@as(?usize, null), lastCover(&.{ round, small }, sz));
    var glass = small;
    glass.kind = Kind.glass;
    try std.testing.expectEqual(@as(?usize, null), lastCover(&.{ glass, full }, sz));
    var clipped = full;
    clipped.clip = .{ 0, 0, 50, 50 };
    try std.testing.expectEqual(@as(?usize, null), lastCover(&.{clipped}, sz));
}

/// A quad's gradient (`Style.gradient`) in its free `uv`: y marks it, z and
/// w hold the bottom color's 8-bit r·256+g and b·256+a (exact in a float).
pub fn gradientUv(dashed: bool, bottom: ?types.Color) [4]f32 {
    const d: f32 = if (dashed) 1 else 0;
    const c = bottom orelse return .{ d, 0, 0, 0 };
    const q = struct {
        fn b(v: f32) f32 {
            return @round(std.math.clamp(v, 0, 1) * 255);
        }
    };
    return .{ d, 1, q.b(c.r) * 256 + q.b(c.g), q.b(c.b) * 256 + q.b(c.a) };
}

/// A quad's gradient of many stops (`Style.gradient_stops`): uv's y 2, z
/// where its data starts in the frame's gradients, w how many stops.
/// The data (`gradientData`) is a header (the anchor's y from the quad's
/// top and its height, in points, and the count), then each stop's `at`
/// and its color (straight alpha).
pub fn gradientStopsUv(dashed: bool, at: usize, count: usize) [4]f32 {
    return .{ if (dashed) 1 else 0, 2, @floatFromInt(at), @floatFromInt(count) };
}

/// Appends a gradient's data to `out` (`gradientStopsUv`).
pub fn gradientData(gpa: std.mem.Allocator, out: *std.ArrayList([4]f32), stops: []const types.GradientStop, anchor_y: f32, anchor_h: f32, opacity: f32) !usize {
    const at = out.items.len;
    try out.append(gpa, .{ anchor_y, anchor_h, @floatFromInt(stops.len), 0 });
    for (stops) |st| {
        try out.append(gpa, .{ st.at, 0, 0, 0 });
        try out.append(gpa, color4(st.color.alpha(opacity)));
    }
    return at;
}

/// The color of a gradient of many stops `y` points below its quad's top,
/// straight alpha: what `shader.metal`'s `gradient_stops` computes.
pub fn gradientAt(data: []const [4]f32, uv: [4]f32, y: f32) [4]f32 {
    const at: usize = @intFromFloat(uv[2]);
    if (at >= data.len) return .{ 0, 0, 0, 0 };
    const h = data[at];
    const n: usize = @min(@as(usize, @intFromFloat(h[2])), (data.len - at - 1) / 2);
    if (n == 0) return .{ 0, 0, 0, 0 };
    const t = (y - h[0]) / @max(h[1], 1e-4);
    if (t <= data[at + 1][0]) return data[at + 2];
    for (1..n) |k| {
        const p0 = data[at + 1 + 2 * (k - 1)][0];
        const p1 = data[at + 1 + 2 * k][0];
        if (t <= p1) {
            const c0 = data[at + 2 + 2 * (k - 1)];
            const c1 = data[at + 2 + 2 * k];
            const f = (t - p0) / @max(p1 - p0, 1e-6);
            return .{ c0[0] + (c1[0] - c0[0]) * f, c0[1] + (c1[1] - c0[1]) * f, c0[2] + (c1[2] - c0[2]) * f, c0[3] + (c1[3] - c0[3]) * f };
        }
    }
    return data[at + 2 * n];
}

/// `gradientUv`'s bottom color, unpacked (straight alpha).
pub fn gradientBottom(uv: [4]f32) [4]f32 {
    const r = @floor(uv[2] / 256);
    const b = @floor(uv[3] / 256);
    return .{ r / 255, (uv[2] - r * 256) / 255, b / 255, (uv[3] - b * 256) / 255 };
}

pub fn color4(c: types.Color) [4]f32 {
    return .{ c.r, c.g, c.b, c.a };
}

pub fn clip4(r: types.Rect) [4]f32 {
    return .{ r.x, r.y, r.x + r.w, r.y + r.h };
}

/// A rendered frame: BGRA, premultiplied, `width * 4` bytes per row.
pub const Pixels = struct {
    bytes: []u8,
    width: usize,
    height: usize,

    pub fn deinit(p: Pixels, gpa: std.mem.Allocator) void {
        gpa.free(p.bytes);
    }
};
