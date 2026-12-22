//! Cached SVG rendering and key-based eviction helpers for `Images`.
const std = @import("std");
const svg = @import("svg.zig");
const images = @import("images.zig");

pub const SvgSpec = struct {
    width: u32,
    height: u32,
    /// `currentColor`, straight RGBA.
    current: [4]f32,
    base_hash: u64 = 0,
};

/// The SVG document `bytes` drawn at `spec`'s size and color, as
/// picture `k`: decoded once, then packed when drawn like any other.
pub fn infoSvg(im: *images.Images, k: u64, bytes: []const u8, spec: SvgSpec) ?images.Decoded {
    // A document is drawn at the size asked, not one fitted to the side a
    // box wants: its key alone finds it.
    const longest = @max(spec.width, spec.height);
    var at = spec;
    const limit = im.pictureLimit();
    if (longest > limit) {
        at.width = @max(1, @as(u32, @intCast(@as(u64, spec.width) * limit / longest)));
        at.height = @max(1, @as(u32, @intCast(@as(u64, spec.height) * limit / longest)));
    }
    im.svgs.put(im.gpa, k, at) catch return null;
    if (at.base_hash != 0) {
        const gop = im.svg_by_base.getOrPut(im.gpa, at.base_hash) catch return null;
        if (!gop.found_existing) {
            gop.value_ptr.* = k;
        } else if (gop.value_ptr.* != k) {
            gop.value_ptr.* = 0;
        }
    }
    return im.getDecoded(.{ .key = k, .side = 0 }, .{ .encoded = bytes });
}

/// Drops the decoded bitmap and atlas entry for SVG variant `k`: with no
/// entry left on it, its room is free for others (`images_room.zig`).
pub fn dropDecodedSvg(im: *images.Images, k: u64) void {
    const sk: images.SizedKey = .{ .key = k, .side = 0 };
    _ = im.entries.remove(sk);
    if (im.decoded.fetchOrderedRemove(sk)) |kv| {
        if (kv.value) |x| {
            im.kept_bytes -= x.bgra.len;
            im.gpa.free(x.bgra);
        }
    }
}

/// Evicts cached SVG specs and decoded bitmaps for `key_bytes` when replaced.
pub fn evictSvgKey(im: *images.Images, key_bytes: []const u8) void {
    if (key_bytes.len == 0) return;
    const base = std.hash.Wyhash.hash(0x5c6, key_bytes);
    const kv = im.svg_by_base.fetchRemove(base) orelse return;
    if (kv.value != 0) {
        _ = im.svgs.remove(kv.value);
        dropDecodedSvg(im, kv.value);
        return;
    }
    var it = im.svgs.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.base_hash == base) {
            const k = entry.key_ptr.*;
            im.svgs.removeByPtr(entry.key_ptr);
            dropDecodedSvg(im, k);
        }
    }
}

pub fn drawSvg(gpa: std.mem.Allocator, scratch: ?*svg.Scratch, bytes: []const u8, spec: SvgSpec) !images.Decoded {
    const px = try svg.renderWithScratch(gpa, scratch, bytes, .{
        .width = spec.width,
        .height = spec.height,
        .current = spec.current,
    });
    return .{ .width = spec.width, .height = spec.height, .w = spec.width, .h = spec.height, .bgra = px };
}
