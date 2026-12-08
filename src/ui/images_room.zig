//! Where pictures go in the atlas (`images.zig`): on shelves, rows filled
//! left to right. A picture goes on a shelf near its height with room at the
//! end, or on a new one below the rest. When there is none, a run of shelves
//! holding only pictures that may leave is emptied and used in place: the
//! pictures still drawn stay where they are, so scrolling past large
//! pictures packs each once as it comes, without moving the others. Only
//! when that fails does the atlas double (while its limit allows) or, once
//! a frame, the pictures in view move together (`compact`).
const std = @import("std");
const images = @import("images.zig");
const Images = images.Images;
const SizedKey = images.SizedKey;
const KeptEntry = images.KeptEntry;

/// Between pictures, so sampling one never reaches its neighbour.
pub const pad: u32 = 1;

pub const Shelf = struct {
    y: u32,
    h: u32,
    /// Where the next picture on it goes.
    x: u32 = 0,
};

/// Who asks for room, and so what may leave for it.
pub const Need = enum {
    /// A picture only in the retained-scroll skirt, drawn by this paint if
    /// there is room for it: nothing drawn this paint leaves for it.
    optional,
    /// A picture asked for while the paint is under way (a color glyph, or a
    /// caller outside a paint): only pictures not drawn lately leave.
    sync,
    /// A picture in view, at the end of the paint: any picture this paint
    /// doesn't show in view may leave.
    visible,
};

/// Which pictures may leave.
const Evict = enum {
    /// Drawn in neither this paint nor the one before.
    stale,
    /// Not drawn by this paint.
    unused,
    /// Not drawn in view by this paint (at most in the skirt).
    hidden,
};

fn evictable(im: *const Images, ke: KeptEntry, ev: Evict) bool {
    return switch (ev) {
        .stale => ke.last_frame + 1 < im.frame,
        .unused => ke.last_frame != im.frame,
        .hidden => ke.last_shown != im.frame,
    };
}

/// Room for a `w` × `h` picture, at its top left; null if there is none.
pub fn allocate(im: *Images, w: u32, h: u32, need: Need) ?[2]u32 {
    if (place(im, w, h)) |at| return at;
    if (reclaim(im, w, h, if (need == .sync) .stale else .unused)) |at| return at;
    if (need == .visible) if (reclaim(im, w, h, .hidden)) |at| return at;
    while (grow(im, w, h)) if (place(im, w, h)) |at| return at;
    // A skirt's picture never moves others; nor does a frame move them twice.
    if (need == .optional or im.reset_during_frame) return null;
    compact(im);
    return place(im, w, h);
}

/// A shelf with room: one near the picture's height, else a new one, else
/// any tall enough.
fn place(im: *Images, w: u32, h: u32) ?[2]u32 {
    if (w > im.side or h > im.side) return null;
    const shelves = im.shelves.items;
    var good: ?usize = null;
    var any: ?usize = null;
    for (shelves, 0..) |s, i| {
        if (s.x + w > im.side) continue;
        // The last shelf may grow down to the atlas's edge.
        const last = i + 1 == shelves.len;
        if (s.h < h and !(last and s.y + h <= im.side)) continue;
        const tall = @max(s.h, h);
        if (any == null or tall < @max(shelves[any.?].h, h)) any = i;
        if (tall <= h + h / 2 and (good == null or tall < @max(shelves[good.?].h, h))) good = i;
    }
    const i = good orelse newShelf(im, h) orelse any orelse return null;
    return put(im, i, w, h);
}

fn put(im: *Images, i: usize, w: u32, h: u32) [2]u32 {
    const s = &im.shelves.items[i];
    s.h = @max(s.h, h);
    const at: [2]u32 = .{ s.x, s.y };
    s.x += w + pad;
    return at;
}

fn newShelf(im: *Images, h: u32) ?usize {
    const shelves = im.shelves.items;
    const y = if (shelves.len == 0) 0 else shelves[shelves.len - 1].y + shelves[shelves.len - 1].h + pad;
    if (y + h > im.side) return null;
    im.shelves.append(im.gpa, .{ .y = y, .h = h }) catch return null;
    return im.shelves.items.len - 1;
}

/// The shelf a picture at row `y` is on.
fn shelfOf(shelves: []const Shelf, y: u32) usize {
    var lo: usize = 0;
    var hi: usize = shelves.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (shelves[mid].y <= y) lo = mid else hi = mid;
    }
    return lo;
}

/// Empties the shortest run of shelves, tall enough, whose pictures all may
/// leave (`ev`), makes it one shelf and puts the picture there.
fn reclaim(im: *Images, w: u32, h: u32, ev: Evict) ?[2]u32 {
    const n = im.shelves.items.len;
    if (n == 0 or w > im.side or h > im.side) return null;
    const free = im.gpa.alloc(bool, n) catch return null;
    defer im.gpa.free(free);
    @memset(free, true);
    var it = im.entries.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.entry == null or evictable(im, kv.value_ptr.*, ev)) continue;
        free[shelfOf(im.shelves.items, kv.value_ptr.at[1])] = false;
    }
    const shelves = im.shelves.items;
    var best: ?[2]usize = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (0..n) |i| {
        var j = i;
        while (j < n and free[j]) : (j += 1) {
            // Below the last shelf there is nothing: the run may reach the edge.
            const end = if (j + 1 == n) im.side else shelves[j].y + shelves[j].h;
            const span = end - shelves[i].y;
            if (span < h) continue;
            if (span < best_span) {
                best = .{ i, j };
                best_span = span;
            }
            break;
        }
    }
    const run = best orelse return null;
    const top = shelves[run[0]].y;
    const bottom = shelves[run[1]].y + shelves[run[1]].h;
    var gone: std.ArrayList(SizedKey) = .empty;
    defer gone.deinit(im.gpa);
    it = im.entries.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.entry == null) continue;
        const y = kv.value_ptr.at[1];
        if (y >= top and y < bottom) gone.append(im.gpa, kv.key_ptr.*) catch return null;
    }
    for (gone.items) |sk| _ = im.entries.remove(sk);
    im.shelves.items[run[0]] = .{ .y = top, .h = bottom - top };
    for (run[0]..run[1]) |_| _ = im.shelves.orderedRemove(run[0] + 1);
    // A picture may now be where another was.
    im.resets +%= 1;
    return put(im, run[0], w, h);
}

/// Doubles the atlas while its limit allows, and packs again what the last
/// two paints drew. False at the limit.
fn grow(im: *Images, w: u32, h: u32) bool {
    const limit = im.atlasLimit();
    var next = im.side;
    while (next < limit and (next < @max(w, h) or next == im.side)) next *= 2;
    next = @min(next, limit);
    if (next <= im.side) return false;
    if (im.pixels.len > 0) im.gpa.free(im.pixels);
    im.pixels = &.{};
    im.side = next;
    repack(im, .stale);
    return true;
}

/// Packs again, together, what this paint shows in view; the rest leave.
fn compact(im: *Images) void {
    repack(im, .hidden);
    im.reset_during_frame = true;
}

/// Starts over with the pictures that may not leave (`ev`), tallest first,
/// from their decoded pixels; those drawn this paint are drawn again.
fn repack(im: *Images, ev: Evict) void {
    const Kept = struct { sk: SizedKey, ke: KeptEntry, h: u32 };
    var live: std.ArrayList(Kept) = .empty;
    defer live.deinit(im.gpa);
    var same_frame = false;
    var it = im.entries.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.entry == null or evictable(im, kv.value_ptr.*, ev)) continue;
        if (kv.value_ptr.last_frame == im.frame) same_frame = true;
        live.append(im.gpa, .{ .sk = kv.key_ptr.*, .ke = kv.value_ptr.*, .h = kv.value_ptr.at[3] }) catch {};
    }
    std.mem.sort(Kept, live.items, {}, struct {
        fn taller(_: void, a: Kept, b: Kept) bool {
            return a.h > b.h;
        }
    }.taller);
    im.empty();
    if (same_frame) im.reset_during_frame = true;
    for (live.items) |l| {
        const d = (im.decoded.get(l.sk) orelse continue) orelse continue;
        const at = place(im, d.w, d.h) orelse continue;
        var ke = l.ke;
        ke.entry = im.pack(d, at) catch continue;
        ke.at = .{ at[0], at[1], d.w, d.h };
        im.entries.put(im.gpa, l.sk, ke) catch continue;
    }
}
