//! Pictures the UI shows (`ui.image`): decoded once from encoded bytes, or
//! copied once from caller-held pixels, scaled to the pixels a box needs, at
//! most `Limits.picture_side`, and packed into one BGRA atlas the renderers
//! sample (premultiplied). Made on the first picture; when full, pictures no
//! longer drawn give their room to new ones in place (`images_room.zig`).
//! A paint packs what it lacks when it ends (`use`, `endPaint`), knowing then
//! what it draws in view: a picture only in the retained-scroll skirt is
//! drawn if there is room, and never takes room from one in view.
//! An app that shows large pictures asks for more (`Limits`): the atlas then
//! doubles when what one frame shows doesn't fit, so only what's on screen costs
//! memory, on every renderer.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const gpu = @import("gpu.zig");
const decode = @import("images_decode.zig");
const room = @import("images_room.zig");
const svg_cache = @import("images_svg.zig");

const portable = build_options.portable or !(builtin.os.tag == .macos or builtin.os.tag == .ios);
const AppleGlyph = if (portable) void else @import("color_glyph_mac.zig").Raster;

/// The atlas's side when nothing asks for more.
pub const size: u32 = 2048;
/// The longest side a picture keeps when nothing asks for more.
pub const max_side: u32 = 1024;

pub const Entry = struct {
    uv: [4]f32,
    /// The picture's own size in pixels (before scaling down).
    width: u32,
    height: u32,
};

/// A picture decoded or copied and scaled down, kept so packing it again is a
/// copy (`ui.decodeImage` gives an app one). BGRA8, premultiplied, top row
/// first, `w * 4` bytes a row.
pub const Decoded = struct {
    /// Its own size in pixels, upright.
    width: u32,
    height: u32,
    /// The scaled pixels, `w` × `h`.
    w: u32,
    h: u32,
    bgra: []u8,

    /// The scaled pixels as `ui.image` takes them (`.source = .{ .pixels = ... }`).
    pub fn pixels(d: Decoded) Source.Pixels {
        return .{ .bgra = d.bgra, .width = d.w, .height = d.h };
    }

    pub fn deinit(d: Decoded, gpa: std.mem.Allocator) void {
        gpa.free(d.bgra);
    }
};

/// Where a picture comes from: encoded bytes, or pixels the app already has.
pub const Source = union(enum) {
    /// An encoded picture, kept by the caller while it is shown.
    encoded: []const u8,
    /// Caller-held pixels, kept while the picture is shown.
    pixels: Pixels,
    /// A CoreText glyph drawn while the font reference is live.
    apple_glyph: AppleGlyph,

    /// BGRA8, premultiplied, top row first; 0 stride means `width * 4`.
    pub const Pixels = struct {
        bgra: []const u8,
        width: u32,
        height: u32,
        stride: usize = 0,
    };
};

/// Paints in a row that ask for another frame for a picture in view left out.
const max_retries = 4;

/// Decoded pictures kept at most (the oldest go first).
const max_kept_bytes = 12 * 1024 * 1024;

/// Whether pictures of a MIME type can be decoded here (`<source type>`).
pub const decodes = decode.decodes;

/// What pictures may cost. The defaults suit an app's icons and thumbnails; a
/// browser shows heroes a window wide on a dense screen and sets its own.
pub const Limits = struct {
    /// The longest side a picture keeps, in pixels.
    picture_side: u32 = max_side,
    /// How far the atlas may double, when a frame's pictures don't fit.
    atlas_side: u32 = size,
    /// Decoded pixels kept, so packing a picture again is a copy, not a decode.
    decoded_bytes: usize = max_kept_bytes,
};

/// Where packed pictures go instead of `pixels`: the GPU's texture, so no
/// copy of the atlas is kept in memory (a window on Metal).
pub const Sink = struct {
    ctx: *anyopaque,
    upload: *const fn (ctx: *anyopaque, x: u32, y: u32, w: u32, h: u32, bgra: []const u8, atlas_side: u32) void,
    /// Called before a picture goes where another was (room made in place):
    /// frames that may still sample the old one must finish first.
    reuse: ?*const fn (ctx: *anyopaque) void = null,
};

pub const SizedKey = struct {
    key: u64,
    side: u32,
};

pub const Info = struct {
    width: u32,
    height: u32,
};

pub const KeptEntry = struct {
    entry: ?Entry,
    /// The last paint that drew it, and the last that drew it in view.
    last_frame: u64,
    last_shown: u64,
    /// Where it is: x, y, width, height in pixels.
    at: [4]u32 = .{ 0, 0, 0, 0 },
};

/// A picture instance this paint pushed: given its place when the paint ends.
const Drawn = struct { index: u32, sk: SizedKey, part: [4]f32, shown: bool };
/// A picture this paint draws that the atlas lacks.
const Pending = struct { sk: SizedKey, src: Source, shown: bool };

pub const SvgSpec = svg_cache.SvgSpec;

pub const Images = struct {
    gpa: std.mem.Allocator,
    limits: Limits = .{},
    /// The largest texture the device takes (a renderer lowers it).
    device_side: u32 = 16384,
    /// The atlas's side now.
    side: u32 = size,
    /// Header dimensions per picture key (null: invalid image).
    headers: std.AutoHashMapUnmanaged(u64, ?Info) = .empty,
    /// Every picture decoded, by (key, target_side) (null: it can't be).
    decoded: std.AutoArrayHashMapUnmanaged(SizedKey, ?Decoded) = .empty,
    kept_bytes: usize = 0,
    /// Rows of `pixels` changed since the GPU's copy was made.
    dirty: ?[2]u32 = null,
    sink: ?Sink = null,
    /// BGRA, `side` × `side`; empty until a picture comes.
    pixels: []u8 = &.{},
    entries: std.AutoHashMapUnmanaged(SizedKey, KeptEntry) = .empty,
    frame: u64 = 0,
    /// Pictures drawn from SVG (`ui.svg`), by key: the size and color they
    /// are drawn at, so they are drawn again the same if they're let go.
    svgs: std.AutoHashMapUnmanaged(u64, SvgSpec) = .empty,
    /// A document's key (`SvgSpec.base_hash`) to the one picture drawn
    /// from it, or 0 when several sizes or colors are.
    svg_by_base: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    svg_scratch: @import("svg.zig").Scratch = .{},
    shelves: std.ArrayList(room.Shelf) = .empty,
    drawn: std.ArrayList(Drawn) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    /// This paint left out a picture it reached for (no room, or not yet
    /// decoded): its scene can't be shifted to show more (`retain.zig`).
    skipped: bool = false,
    /// This paint couldn't make room for a picture in view because the frame
    /// had already moved its pictures once; the next frame may.
    refused: bool = false,
    /// This paint's pictures in view don't fit even moved together.
    stuck: bool = false,
    /// Paints in a row that asked for another frame for a picture in view
    /// left out: bounded, so pictures that never fit don't keep frames coming.
    retries: u8 = 0,
    /// The frame had moved its pictures when this paint began (`frame.zig`'s
    /// paint again).
    moved_before: bool = false,
    /// Changes whenever the pixels do, for the GPU's copy.
    generation: u64 = 0,
    /// Bumped when it starts over: a picture may now be where another was.
    resets: u64 = 0,
    /// Pictures this frame drew moved or left (the atlas grew or was
    /// compacted): it must be painted again.
    reset_during_frame: bool = false,
    decodes_left: u32 = 8,
    wants_frame: bool = false,

    pub fn deinit(im: *Images) void {
        if (im.pixels.len > 0) im.gpa.free(im.pixels);
        im.headers.deinit(im.gpa);
        im.entries.deinit(im.gpa);
        im.shelves.deinit(im.gpa);
        im.drawn.deinit(im.gpa);
        im.pending.deinit(im.gpa);
        im.svgs.deinit(im.gpa);
        im.svg_by_base.deinit(im.gpa);
        im.svg_scratch.deinit(im.gpa);
        im.trimDecoded();
        im.decoded.deinit(im.gpa);
    }

    pub fn trimDecoded(im: *Images) void {
        for (im.decoded.values()) |d| if (d) |x| im.gpa.free(x.bgra);
        im.decoded.clearRetainingCapacity();
        im.kept_bytes = 0;
    }

    /// Called at the start of `paint`.
    pub fn beginPaint(im: *Images) void {
        im.frame +%= 1;
        im.decodes_left = 8;
        im.wants_frame = false;
        im.skipped = false;
        im.refused = false;
        // Stuck stays so for the frame's paint again: that paint has no more room.
        if (!im.reset_during_frame) im.stuck = false;
        im.moved_before = im.reset_during_frame;
        im.drawn.clearRetainingCapacity();
        im.pending.clearRetainingCapacity();
    }

    /// The picture `k`'s native dimensions, from its source the first time.
    /// Sizing a picture needs only this: it is decoded and packed when drawn.
    pub fn info(im: *Images, k: u64, src: Source) ?Info {
        switch (src) {
            .apple_glyph => return null,
            .pixels => |p| return if (decode.pixelsOk(p)) .{ .width = p.width, .height = p.height } else null,
            .encoded => |bytes| {
                if (im.headers.get(k)) |h| return h;
                if (im.headers.count() >= 2048) im.headers.clearRetainingCapacity();
                const h = decode.probeHeader(bytes);
                im.headers.put(im.gpa, k, h) catch {};
                return h;
            },
        }
    }

    pub fn getDecoded(im: *Images, sk: SizedKey, src: Source) ?Decoded {
        if (im.decoded.get(sk)) |d| return d;
        const d: ?Decoded = switch (src) {
            .apple_glyph => |r| if (!portable) blk: {
                if (@max(r.width, r.height) > sk.side) break :blk null;
                const bgra = r.draw(im.gpa) catch break :blk null;
                break :blk .{ .width = r.width, .height = r.height, .w = r.width, .h = r.height, .bgra = bgra };
            } else null,
            .encoded => |bytes| if (im.svgs.get(sk.key)) |spec| svg_cache.drawSvg(im.gpa, &im.svg_scratch, bytes, spec) catch null else decode.load(im.gpa, bytes, sk.side) catch null,
            .pixels => |p| if (decode.pixelsOk(p)) decode.loadPixels(im.gpa, p, sk.side) catch null else null,
        };
        if (d) |x| im.kept_bytes += x.bgra.len;
        im.decoded.put(im.gpa, sk, d) catch {
            if (d) |x| im.gpa.free(x.bgra);
            return null;
        };
        // Over budget: the oldest go (not this one); they decode again if
        // they are drawn again.
        var i: usize = 0;
        while (im.kept_bytes > im.limits.decoded_bytes and i + 1 < im.decoded.count()) {
            if (im.decoded.values()[i]) |x| {
                // What's in the atlas stays there; only packing it again
                // would need it decoded again.
                im.kept_bytes -= x.bgra.len;
                im.gpa.free(x.bgra);
                im.decoded.orderedRemoveAt(i);
            } else i += 1;
        }
        return d;
    }

    /// The SVG document `bytes` drawn at `spec`'s size and color, as
    /// picture `k`: decoded once, then packed when drawn like any other.
    pub fn infoSvg(im: *Images, k: u64, bytes: []const u8, spec: SvgSpec) ?Decoded {
        return svg_cache.infoSvg(im, k, bytes, spec);
    }

    /// Lets go of the pictures drawn from the document `key_bytes` names
    /// (`ui.svg`'s key) when it is replaced: their room in the atlas is
    /// free for others, their pixels no longer kept.
    pub fn evictSvgKey(im: *Images, key_bytes: []const u8) void {
        svg_cache.evictSvgKey(im, key_bytes);
    }

    /// The atlas as the CPU renderer reads it.
    pub fn pictures(im: *const Images) @import("raster.zig").Pictures {
        return .{ .pixels = im.pixels, .size = if (im.pixels.len > 0) im.side else 0 };
    }

    pub fn invalidateAtlas(im: *Images) void {
        im.empty();
        im.generation +%= 1;
    }

    pub fn key(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0x1a9e, name);
    }

    /// Look up an already packed sprite before asking Cairo for pixels.
    pub fn lookup(im: *Images, k: u64, target_px: u32) ?Entry {
        const ke = im.entries.getPtr(.{ .key = k, .side = im.sideFor(k, target_px) }) orelse return null;
        ke.last_frame = im.frame;
        ke.last_shown = im.frame;
        return ke.entry;
    }

    /// The picture `k` in the atlas at `target_px`, packing it from its source
    /// the first time. The first source at a size is kept: new content needs a
    /// new key. Packed at once: for what a paint draws, `use`.
    pub fn get(im: *Images, k: u64, src: Source, target_px: u32) ?Entry {
        const sk: SizedKey = .{ .key = k, .side = im.sideFor(k, target_px) };
        if (im.entries.getPtr(sk)) |ke| {
            ke.last_frame = im.frame;
            ke.last_shown = im.frame;
            return ke.entry;
        }
        return im.add(sk, src, .sync);
    }

    /// The picture `k` for the paint's instance `index` (showing `part` of
    /// it), `shown` when it is in view, not only in the retained-scroll skirt.
    /// One the atlas lacks gets its place when the paint ends (`endPaint`),
    /// its uv empty until then. Null: it can't be drawn.
    pub fn use(im: *Images, k: u64, src: Source, target_px: u32, shown: bool, index: usize, part: [4]f32) ?Entry {
        const sk: SizedKey = .{ .key = k, .side = im.sideFor(k, target_px) };
        if (im.entries.getPtr(sk)) |ke| {
            const e = ke.entry orelse return null;
            ke.last_frame = im.frame;
            if (shown) ke.last_shown = im.frame;
            // Untracked, it must not move this paint.
            im.drawn.append(im.gpa, .{ .index = @intCast(index), .sk = sk, .part = part, .shown = shown }) catch {
                ke.last_shown = im.frame;
            };
            return e;
        }
        for (im.pending.items) |*p| {
            if (!std.meta.eql(p.sk, sk)) continue;
            p.shown = p.shown or shown;
            break;
        } else im.pending.append(im.gpa, .{ .sk = sk, .src = src, .shown = shown }) catch return null;
        im.drawn.append(im.gpa, .{ .index = @intCast(index), .sk = sk, .part = part, .shown = shown }) catch return null;
        return .{ .uv = .{ 0, 0, 0, 0 }, .width = 0, .height = 0 };
    }

    /// Ends a paint: packs the pictures it lacked, those in view first, then
    /// gives each picture instance in `out` its place, or hides it if its
    /// picture has none.
    pub fn endPaint(im: *Images, out: []gpu.Instance) void {
        for (im.pending.items) |p| if (p.shown) {
            _ = im.add(p.sk, p.src, .visible);
        };
        // Moved this paint, the pictures are painted again (`frame.zig`):
        // the skirt's wait for that paint, so what room is left goes first to
        // those in view it has to add again.
        if (!im.reset_during_frame or im.moved_before) for (im.pending.items) |p| if (!p.shown) {
            _ = im.add(p.sk, p.src, .optional);
        };
        var missing_in_view = false;
        for (im.drawn.items) |d| {
            if (d.index >= out.len or out[d.index].kind != gpu.Kind.image) continue;
            const inst = &out[d.index];
            if (im.entries.get(d.sk)) |ke| if (ke.entry) |e| {
                inst.uv = partOf(e.uv, d.part);
                continue;
            };
            inst.rect[2] = 0;
            inst.rect[3] = 0;
            inst.color[3] = 0;
            inst.border_color[3] = 0;
            im.skipped = true;
            if (d.shown) missing_in_view = true;
        }
        im.drawn.clearRetainingCapacity();
        im.pending.clearRetainingCapacity();
        // A picture in view left out (this frame moved its pictures already,
        // or that dropped one whose pixels weren't kept): the next frame may
        // place it.
        if (missing_in_view and !im.stuck and im.retries < max_retries) {
            im.wants_frame = true;
            im.retries += 1;
        } else if (!missing_in_view) im.retries = 0;
        if (im.stuck) im.wants_frame = false;
    }

    /// The size picture `sk` will have once decoded, if known without decoding.
    fn expected(im: *const Images, sk: SizedKey, src: Source) ?[2]u32 {
        if (im.decoded.get(sk)) |d| return if (d) |x| .{ x.w, x.h } else null;
        const own: [2]u32 = switch (src) {
            .apple_glyph => |r| if (portable) return null else return .{ r.width, r.height },
            .encoded => if (im.svgs.get(sk.key)) |spec| return .{ spec.width, spec.height } else blk: {
                const h = (im.headers.get(sk.key) orelse return null) orelse return null;
                break :blk .{ h.width, h.height };
            },
            .pixels => |p| .{ p.width, p.height },
        };
        const longest: u64 = @max(own[0], own[1]);
        if (longest <= sk.side) return own;
        return .{
            @intCast(@max(1, own[0] * @as(u64, sk.side) / longest)),
            @intCast(@max(1, own[1] * @as(u64, sk.side) / longest)),
        };
    }

    /// Decodes picture `sk` (within this paint's budget) and packs it.
    fn add(im: *Images, sk: SizedKey, src: Source, need: room.Need) ?Entry {
        if (!im.decoded.contains(sk)) {
            // A skirt's picture is decoded only if it would find room, and
            // waits for a later paint, not another frame, when this one's
            // decodes are spent: else pictures that never fit would be
            // decoded, dropped and asked for again every frame.
            if (need == .optional) if (im.expected(sk, src)) |wh| if (!room.roomFor(im, wh[0], wh[1])) return null;
            if (im.decodes_left == 0) {
                if (need != .optional) im.wants_frame = true;
                return null;
            }
            im.decodes_left -= 1;
        }
        const d = im.getDecoded(sk, src) orelse {
            im.entries.put(im.gpa, sk, .{ .entry = null, .last_frame = im.frame, .last_shown = im.frame }) catch {};
            return null;
        };
        const at = room.allocate(im, d.w, d.h, need) orelse return null;
        const e = im.pack(d, at) catch return null;
        const shown = if (need == .optional) 0 else im.frame;
        im.entries.put(im.gpa, sk, .{ .entry = e, .last_frame = im.frame, .last_shown = shown, .at = .{ at[0], at[1], d.w, d.h } }) catch return null;
        return e;
    }

    pub fn pictureLimit(im: *const Images) u32 {
        return @min(im.limits.picture_side, im.atlasLimit());
    }

    pub fn atlasLimit(im: *const Images) u32 {
        return @min(im.limits.atlas_side, im.device_side);
    }

    /// The side a picture is kept at for a box wanting `target_px`: large ones
    /// in steps, or resizing a window would decode one again each frame; its
    /// own size once that's near, since nothing is sharper.
    fn sideFor(im: *const Images, k: u64, target_px: u32) u32 {
        if (im.svgs.contains(k)) return 0;
        const limit = im.pictureLimit();
        const s = std.math.clamp(target_px, 1, limit);
        if (s <= 512) return s;
        const stepped = @min(limit, std.mem.alignForward(u32, s, 64));
        if (im.headers.get(k)) |h| if (h) |i| {
            const own = @max(i.width, i.height);
            if (stepped / 4 * 5 >= own) return @min(own, limit);
        };
        return stepped;
    }

    /// Copies `d` into the atlas at `at`.
    pub fn pack(im: *Images, d: Decoded, at: [2]u32) !Entry {
        if (im.pixels.len == 0 and im.sink == null) {
            im.pixels = try im.gpa.alloc(u8, @as(usize, im.side) * im.side * 4);
            @memset(im.pixels, 0);
        }
        const x = at[0];
        const y = at[1];
        if (im.sink) |sk| {
            sk.upload(sk.ctx, x, y, d.w, d.h, d.bgra, im.side);
        } else for (0..d.h) |row| {
            const src = d.bgra[row * d.w * 4 ..][0 .. d.w * 4];
            @memcpy(im.pixels[((y + row) * im.side + x) * 4 ..][0 .. d.w * 4], src);
        }
        im.generation +%= 1;
        im.dirty = if (im.dirty) |r| .{ @min(r[0], y), @max(r[1], y + d.h) } else .{ y, y + d.h };
        const s: f32 = @floatFromInt(im.side);
        return .{
            .uv = .{ @as(f32, @floatFromInt(x)) / s, @as(f32, @floatFromInt(y)) / s, @as(f32, @floatFromInt(x + d.w)) / s, @as(f32, @floatFromInt(y + d.h)) / s },
            .width = d.width,
            .height = d.height,
        };
    }

    pub fn empty(im: *Images) void {
        im.entries.clearRetainingCapacity();
        im.shelves.clearRetainingCapacity();
        im.resets +%= 1;
    }
};

/// The part `p` (0 to 1) of a picture at `uv` in the atlas.
pub fn partOf(uv: [4]f32, p: [4]f32) [4]f32 {
    const w = uv[2] - uv[0];
    const h = uv[3] - uv[1];
    return .{ uv[0] + w * p[0], uv[1] + h * p[1], uv[0] + w * p[2], uv[1] + h * p[3] };
}

test "pictures pack and come back by key" {
    const gpa = std.testing.allocator;
    var im: Images = .{ .gpa = gpa };
    defer im.deinit();
    // A 2×1 PNG, red then half-transparent blue.
    var px = [_]u8{ 0, 0, 255, 255, 128, 0, 0, 128 };
    const bytes = try @import("png.zig").encode(gpa, .{ .bytes = &px, .width = 2, .height = 1 });
    defer gpa.free(bytes);
    const e = im.get(Images.key("a.png"), .{ .encoded = bytes }, max_side).?;
    try std.testing.expectEqual(@as(u32, 2), e.width);
    try std.testing.expectEqualSlices(u8, &px, im.pixels[0..8]);
    const gen = im.generation;
    _ = im.get(Images.key("a.png"), .{ .encoded = bytes }, max_side);
    try std.testing.expectEqual(gen, im.generation);
    try std.testing.expect(im.get(Images.key("bad"), .{ .encoded = "not an image" }, max_side) == null);
}
