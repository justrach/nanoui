//! Stacking-context layer builders, sticky clips, opacity grouping, and
//! zero-copy display-list flattening (`Builder.atomic` / `Builder.unit`).
const std = @import("std");
const builtin = @import("builtin");
const css = @import("../css/style.zig");
const box = @import("../layout/box.zig");
const filters = @import("filters.zig");
const display = @import("display.zig");
const Allocator = std.mem.Allocator;
const Box = box.Box;
const Builder = display.Builder;
const At = display.At;
const Item = display.Item;

pub const Entry = struct { z: i32, items: []const Item = &.{} };
pub const Entries = std.ArrayList(Entry);

/// What paints as one unit, in tree order within each list. `stacked` is its
/// stacking context's: a box that only paints as if it had one (positioned with
/// no z-index, a float, an inline-block) leaves what is positioned in it to the
/// real one around it, as CSS's Appendix E says.
pub const Layer = struct {
    /// How many of `blocks` are the context's own background.
    own: usize = 0,
    blocks: std.ArrayList(Item) = .empty,
    floats: std.ArrayList(Item) = .empty,
    inlines: std.ArrayList(Item) = .empty,
    stacked: *Entries,
};

/// At most this many opacity groups a list: each costs a pass of the renderer.
const max_groups = 12;
const groups_supported = builtin.os.tag == .macos or builtin.os.tag == .ios;

pub fn flatten(b: *Builder, layer: *Layer, entries: []Entry) Allocator.Error![]const Item {
    if (entries.len > 1) {
        var sorted = true;
        for (1..entries.len) |i| {
            if (entries[i - 1].z > entries[i].z) {
                sorted = false;
                break;
            }
        }
        if (!sorted) {
            std.mem.sort(Entry, entries, {}, struct {
                fn less(_: void, p: Entry, q: Entry) bool {
                    return p.z < q.z;
                }
            }.less);
        }
    }
    var n = layer.blocks.items.len + layer.floats.items.len + layer.inlines.items.len;
    for (entries) |e| n += e.items.len;
    if (n == 0) return &.{};
    if (entries.len == 0) {
        if (layer.floats.items.len == 0 and layer.inlines.items.len == 0) return layer.blocks.items;
        if (layer.blocks.items.len == 0 and layer.floats.items.len == 0) return layer.inlines.items;
        if (layer.blocks.items.len == 0 and layer.inlines.items.len == 0) return layer.floats.items;
        if (layer.blocks.capacity >= n) {
            layer.blocks.appendSliceAssumeCapacity(layer.floats.items);
            layer.blocks.appendSliceAssumeCapacity(layer.inlines.items);
            return layer.blocks.items;
        }
    } else if (entries.len == 1 and layer.blocks.items.len == 0 and layer.floats.items.len == 0 and layer.inlines.items.len == 0) {
        return entries[0].items;
    }
    const out = try b.arena.alloc(Item, n);
    var at: usize = 0;
    const put = struct {
        fn f(dst: []Item, i: *usize, src: []const Item) void {
            @memcpy(dst[i.*..][0..src.len], src);
            i.* += src.len;
        }
    }.f;
    // Negative z-indexes go above the context's own background: the
    // first of `blocks`, which is that background when it has one.
    const own = @min(layer.blocks.items.len, layer.own);
    put(out, &at, layer.blocks.items[0..own]);
    for (entries) |e| if (e.z < 0) put(out, &at, e.items);
    put(out, &at, layer.blocks.items[own..]);
    put(out, &at, layer.floats.items);
    put(out, &at, layer.inlines.items);
    for (entries) |e| if (e.z >= 0) put(out, &at, e.items);
    return out;
}

/// A stacking context's list: its filters and its opacity done to it whole.
pub fn stacked(b: *Builder, x: *const Box, at: At) Allocator.Error![]const Item {
    const st = x.style;
    var items = try b.atomic(x, at);
    if (st.filters.len > 0) items = try filters.apply(b, x, at, items);
    if (st.opacity >= 1) return items;
    // Over something opaque of its own, its parts mustn't show through
    // each other: the whole is drawn, then faded.
    if (groups_supported and b.groups < max_groups and needsGroup(items)) {
        b.groups += 1;
        const out = try b.arena.alloc(Item, items.len + 2);
        out[0] = .{ .kind = .{ .group_begin = st.opacity }, .rect = .{}, .clip = at.clip };
        @memcpy(out[1 .. items.len + 1], items);
        out[items.len + 1] = .{ .kind = .group_end, .rect = .{}, .clip = at.clip };
        return out;
    }
    const out = try b.arena.dupe(Item, items);
    for (out) |*it| switch (it.kind) {
        .group_begin => |o| it.kind = .{ .group_begin = o * st.opacity },
        else => it.opacity *= st.opacity,
    };
    return out;
}

pub fn needsGroup(items: []const Item) bool {
    var backed = false;
    for (items) |it| switch (it.kind) {
        .hit, .group_begin, .group_end, .frost => {},
        .fill => |f| {
            if (f.color.a > 0) {
                if (backed) return true;
                backed = true;
            }
        },
        else => if (backed) return true else {
            backed = it.kind != .text;
        },
    };
    return false;
}

/// Keeps a sticky box's whole unit in a clip entry that moves it.
pub fn stickyClip(b: *Builder, x: *const Box, at: *At) !void {
    const st = x.style;
    const within = x.parent orelse return;
    const cb = within.contentRect();
    const y = x.y + at.ty;
    const top: ?f32 = if (st.top.kind == .length) st.top.resolve(cb.h, 0) else null;
    const bottom: ?f32 = if (st.bottom.kind == .length) st.bottom.resolve(cb.h, 0) else null;
    if (top == null and bottom == null) return;
    try b.clips.append(b.arena, .{ .parent = at.clip, .node = x.node, .xform = at.xform, .sticky = .{
        .y = y,
        .h = x.h,
        .top = top,
        .bottom = bottom,
        .limit_top = cb.y + at.ty,
        .limit_bottom = cb.y + cb.h + at.ty,
    } });
    at.clip = @intCast(b.clips.items.len - 1);
}
