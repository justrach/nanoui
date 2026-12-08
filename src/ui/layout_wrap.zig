//! Line breaks for opt-in wrapping rows. Both layout passes use the same
//! scan and preserve the original child order.
const std = @import("std");
const ctx = @import("context.zig");
const types = @import("types.zig");
const layout = @import("layout.zig");

const none = ctx.none;
const Context = ctx.Context;

pub fn gap(style: *const types.Style) ?f32 {
    if (style.direction != .row or style.scroll_x) return null;
    return if (style.wrap_rows) |v| @max(0, v) else null;
}

const Line = struct {
    first: u32,
    after: u32,
    used: f32,
    grow: f32,
    count: usize,

    fn from(c: *Context, start: u32, available: f32, space: f32) ?Line {
        var child = start;
        while (child != none and c.node(child).style.absolute) child = c.node(child).next;
        if (child == none) return null;
        var line: Line = .{ .first = child, .after = none, .used = 0, .grow = 0, .count = 0 };
        while (child != none) : (child = c.node(child).next) {
            const n = c.node(child);
            if (n.style.absolute) continue;
            const width = baseWidth(n, available);
            const fill = n.style.width == .fill;
            if (line.count != 0 and (fill or line.used + space + width > available)) {
                line.after = child;
                break;
            }
            if (line.count != 0) line.used += space;
            line.used += width;
            line.grow += @max(n.style.grow, 0);
            line.count += 1;
            if (fill) {
                line.after = n.next;
                break;
            }
        }
        return line;
    }

    fn itemWidth(l: Line, n: *const ctx.Node, available: f32) f32 {
        const base = baseWidth(n, available);
        if (!std.math.isFinite(available) or l.grow <= 0 or n.style.grow <= 0 or n.style.width == .fill) return base;
        const extra = @max(0, available - l.used) * n.style.grow / l.grow;
        return @min(base + extra, @max(n.style.min_width, n.style.max_width));
    }

    fn height(l: Line, c: *Context, available: f32) f32 {
        var child = l.first;
        var h: f32 = 0;
        while (child != l.after) : (child = c.node(child).next) {
            const n = c.node(child);
            if (n.style.absolute) continue;
            const w = l.itemWidth(n, available);
            if (layout.needsRefit(n, w)) _ = layout.refitWidth(c, child, w);
            h = @max(h, n.measured.h);
        }
        return h;
    }
};

fn baseWidth(n: *const ctx.Node, available: f32) f32 {
    const st = &n.style;
    if (st.width == .fill and std.math.isFinite(available))
        return std.math.clamp(available, st.min_width, @max(st.min_width, st.max_width));
    if (n.flexible) return @max(st.min_width, @min(available, n.measured.w));
    return n.measured.w;
}

pub fn measure(c: *Context, first: u32, width: f32, item_gap: f32, row_gap: f32) types.Size {
    var size: types.Size = .{};
    var at = first;
    while (Line.from(c, at, width, item_gap)) |line| {
        if (at != first) size.h += row_gap;
        size.w = @max(size.w, line.used);
        size.h += line.height(c, width);
        at = line.after;
    }
    return size;
}

pub fn arrange(c: *Context, n: *const ctx.Node, inner: types.Rect, row_gap: f32) void {
    const st = &n.style;
    const scroll_y = if (st.scroll)
        @import("scroll.zig").arrangeScrollY(c, n, inner.h, measure(c, n.first_child, inner.w, st.gap, row_gap).h)
    else
        0;
    c.motion.carried -= scroll_y;
    // Keep absolute children out of the flow, with the same basis as plain rows.
    var child = n.first_child;
    while (child != none) : (child = c.node(child).next) {
        if (c.node(child).style.absolute) layout.arrangeAbsolute(c, child, inner, 0, scroll_y);
    }

    var y = inner.y - scroll_y;
    var at = n.first_child;
    while (Line.from(c, at, inner.w, st.gap)) |line| {
        const height = line.height(c, inner.w);
        const free = if (line.grow > 0) 0 else inner.w - line.used;
        const spacing = layout.justify(st.justify, free, st.gap, @floatFromInt(line.count));
        var x = inner.x + spacing.offset;
        child = line.first;
        while (child != line.after) : (child = c.node(child).next) {
            const item = c.node(child);
            if (item.style.absolute) continue;
            const width = line.itemWidth(item, inner.w);
            const stretch = item.style.height == .fill or (item.style.height == .auto and st.align_items == .stretch);
            const h = @min(if (stretch) height else item.measured.h, item.style.max_height);
            const dy = layout.crossOffset(st.align_items, height - h);
            layout.arrange(c, child, .{ .x = x, .y = y + dy, .w = width, .h = h });
            x += width + spacing.gap;
        }
        y += height + row_gap;
        at = line.after;
    }
}

test "wrapping row restores height when final width matches its fixed basis" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 130, .h = 120 };
    c.begin();
    _ = c.open(.{ .direction = .column, .width = .{ .px = 130 }, .align_items = .start }, null);
    const row = c.open(.{ .direction = .row }, null);
    const child = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .grow = 1, .wrap_rows = 5 }, null);
    const first = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    const second = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    _ = layout.measure(&c, 0, 130);
    layout.arrange(&c, 0, .{ .w = 130, .h = 120 });
    try std.testing.expectEqual(@as(f32, 50), c.node(child).rect.w);
    try std.testing.expectEqual(@as(f32, 45), c.node(child).rect.h);
    try std.testing.expectEqual(@as(f32, 45), c.node(row).rect.h);
    try std.testing.expectEqual(@as(f32, 25), c.node(second).rect.y - c.node(first).rect.y);
    try std.testing.expectEqual(@as(f32, 45), c.node(after).rect.y);
}

test "fill wrapping parent refits when narrowed to its child's fixed basis" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 130, .h = 120 };
    c.begin();
    const outer = c.open(.{ .direction = .row, .width = .fill }, null);
    const parent = c.open(.{ .direction = .row, .width = .fill, .wrap_rows = 5 }, null);
    const child = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .grow = 1, .wrap_rows = 5 }, null);
    _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    c.end();
    _ = c.leaf(.{ .width = .{ .px = 80 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    _ = layout.measure(&c, 0, 130);
    layout.arrange(&c, 0, .{ .w = 130, .h = 120 });
    try std.testing.expectEqual(@as(f32, 50), c.node(parent).rect.w);
    try std.testing.expectEqual(@as(f32, 50), c.node(child).rect.w);
    try std.testing.expectEqual(@as(f32, 45), c.node(child).rect.h);
    try std.testing.expectEqual(@as(f32, 45), c.node(outer).rect.h);
    try std.testing.expectEqual(@as(f32, 45), c.node(after).rect.y);
}
