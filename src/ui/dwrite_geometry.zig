//! A DirectWrite paragraph is shared by all its wrapped rows. Native
//! positions count UTF-16 units, callers use bytes relative to one row.
const std = @import("std");
const Com = @import("dwrite.zig").Com;
const text = @import("text_system.zig");
const Allocator = std.mem.Allocator;

pub const Paragraph = struct {
    native: *Com,
    bytes: []u32,
    refs: usize = 1,

    pub fn release(p: *Paragraph, gpa: Allocator) void {
        p.refs -= 1;
        if (p.refs == 0) {
            p.native.release();
            gpa.free(p.bytes);
            gpa.destroy(p);
        }
    }

    // Both halves of a surrogate pair point at the same byte. Always
    // choose the first one, including when applying a style range.
    pub fn unit(p: *const Paragraph, byte: usize) u32 {
        var lo: usize = 0;
        var hi = p.bytes.len - 1;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (p.bytes[mid] < byte) lo = mid + 1 else hi = mid;
        }
        return @intCast(lo);
    }
};

const Hit = extern struct {
    position: u32,
    length: u32,
    left: f32,
    top: f32,
    width: f32,
    height: f32,
    level: u32,
    is_text: i32,
    trimmed: i32,
};

pub const Geometry = struct {
    layout: text.Layout,
    paragraph: *Paragraph,
    start: u32,
    end: u32,
    y: f32,
    gpa: Allocator,

    pub fn release(n: *const Geometry, gpa: Allocator) void {
        n.paragraph.release(gpa);
        gpa.destroy(n);
    }

    fn unit(n: *const Geometry, at: usize) u32 {
        const p = n.paragraph;
        return @min(n.end, p.unit(p.bytes[n.start] +| at));
    }

    pub fn position(n: *const Geometry, at: u32, trailing: bool) ?struct { x: f32, box: Hit } {
        const l = n.paragraph.native;
        var x: f32 = 0;
        var y: f32 = 0;
        var h: Hit = undefined;
        if (l.method(65, *const fn (*Com, u32, i32, *f32, *f32, *Hit) callconv(.winapi) i32)(l, at, @intFromBool(trailing), &x, &y, &h) < 0) return null;
        return .{ .x = x, .box = h };
    }

    pub fn caret(n: *const Geometry, at: usize) f32 {
        if (n.end == n.start) return 0;
        const u = n.unit(at);
        // At a soft wrap the next code unit belongs to a different row.
        const pos = if (u == n.end) n.position(u - 1, true) else n.position(u, false);
        return if (pos) |p| p.x else 0;
    }

    pub fn hit(n: *const Geometry, x: f32) usize {
        if (n.start == n.end) return 0;
        const p = n.paragraph;
        const l = p.native;
        var trailing: i32 = 0;
        var inside: i32 = 0;
        var h: Hit = undefined;
        if (l.method(64, *const fn (*Com, f32, f32, *i32, *i32, *Hit) callconv(.winapi) i32)(l, x, n.y, &trailing, &inside, &h) < 0) return 0;
        const u = std.math.clamp(h.position + if (trailing != 0) h.length else 0, n.start, n.end);
        return p.bytes[u] - p.bytes[n.start];
    }

    pub const Ranges = struct {
        gpa: Allocator,
        boxes: []Hit = &.{},
        count: usize = 0,

        pub fn get(r: Ranges, i: usize) [2]f32 {
            const h = r.boxes[i];
            return .{ h.left, h.left + h.width };
        }
        pub fn deinit(r: Ranges) void {
            r.gpa.free(r.boxes);
        }
    };

    pub fn ranges(n: *const Geometry, lo: usize, hi: usize) Ranges {
        const empty: Ranges = .{ .gpa = n.gpa };
        const first = n.unit(lo);
        const last = n.unit(hi);
        if (last <= first) return empty;
        const l = n.paragraph.native;
        const query = l.method(66, *const fn (*Com, u32, u32, f32, f32, ?[*]Hit, u32, *u32) callconv(.winapi) i32);
        var count: u32 = 0;
        _ = query(l, first, last - first, 0, 0, null, 0, &count);
        if (count == 0) return empty;
        const boxes = n.gpa.alloc(Hit, count) catch return empty;
        if (query(l, first, last - first, 0, 0, boxes.ptr, count, &count) < 0) {
            n.gpa.free(boxes);
            return empty;
        }
        std.mem.sort(Hit, boxes[0..count], {}, struct {
            fn less(_: void, a: Hit, b: Hit) bool {
                return a.left < b.left;
            }
        }.less);
        return .{ .boxes = boxes, .count = count, .gpa = n.gpa };
    }
};
