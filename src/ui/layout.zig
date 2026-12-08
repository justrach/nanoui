//! Flexbox layout in two passes: `measure` sizes boxes from their content,
//! bottom up; `arrange` places them, top down, sharing the free room among
//! the boxes that grow.
const std = @import("std");
const types = @import("types.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const none = ctx_mod.none;
const text = @import("text.zig");
const wrap = @import("layout_wrap.zig");
const rich = text.rich;

fn main(d: types.Direction, s: types.Size) f32 {
    return if (d == .row) s.w else s.h;
}

fn cross(d: types.Direction, s: types.Size) f32 {
    return if (d == .row) s.h else s.w;
}

fn mainLen(d: types.Direction, st: *const types.Style) types.Length {
    return if (d == .row) st.width else st.height;
}

fn crossLen(d: types.Direction, st: *const types.Style) types.Length {
    return if (d == .row) st.height else st.width;
}

const Spacing = struct { offset: f32 = 0, gap: f32 };

pub fn justify(j: types.Justify, free: f32, gap: f32, count: f32) Spacing {
    const room = @max(0, free);
    return switch (j) {
        .start => .{ .gap = gap },
        .center => .{ .offset = room / 2, .gap = gap },
        .end => .{ .offset = room, .gap = gap },
        .space_between => .{ .gap = if (count > 1) gap + room / (count - 1) else gap },
    };
}

pub fn crossOffset(alignment: types.Align, free: f32) f32 {
    return switch (alignment) {
        .start, .stretch => 0,
        .center => free / 2,
        .end => free,
    };
}

/// Sizes box `index` and its children, given `avail_w` points of width.
pub fn measure(c: *Context, index: u32, avail_w: f32) types.Size {
    return measureAt(c, index, avail_w, false);
}

pub fn refitsWidth(n: *const ctx_mod.Node) bool {
    return n.flexible or (n.style.grow > 0 and wrap.gap(&n.style) != null);
}

pub fn widthForHeight(n: *const ctx_mod.Node) f32 {
    return if (n.fit_w >= 0) n.fit_w else n.measured.w;
}

pub fn needsRefit(n: *const ctx_mod.Node, width: f32) bool {
    if (!refitsWidth(n)) return false;
    const cur = widthForHeight(n);
    return std.math.isFinite(cur) != std.math.isFinite(width) or @abs(width - cur) > 0.5;
}

pub fn refitWidth(c: *Context, index: u32, width: f32) types.Size {
    const n = c.node(index);
    const basis = n.measured.w;
    const size = measureAt(c, index, width, true);
    // Keep the basis for the next layout pass and line breaking.
    n.measured.w = basis;
    return size;
}

/// Measures box `index` again at the `width` it is given. A wrapping row, or
/// a box that grows from a fixed width, keeps its basis.
fn remeasure(c: *Context, index: u32, width: f32) types.Size {
    const st = &c.node(index).style;
    return if (st.width == .px or wrap.gap(st) != null) refitWidth(c, index, width) else measure(c, index, width);
}

fn measureAt(c: *Context, index: u32, avail_w: f32, assigned: bool) types.Size {
    if (index == 0) c.building = false;
    const n = c.node(index);
    const st = &n.style;
    var box_w = if (assigned) avail_w else switch (st.width) {
        .px => |v| v,
        else => avail_w,
    };
    box_w = if (wrap.gap(st) != null)
        std.math.clamp(box_w, st.min_width, @max(st.min_width, st.max_width))
    else
        @min(box_w, st.max_width);
    const inner_w = @max(0, box_w - st.padding.horizontal());

    var content: types.Size = .{};
    var flexible = false;
    var fit_w: f32 = if (assigned) box_w else -1;
    var escape = st.layer > 0 or st.absolute or st.fixed or st.transform != null or st.offset.x != 0 or st.offset.y != 0 or st.scale != 1 or st.rotation != 0 or st.turn != 0 or st.shadow != null or st.shadows.len > 0 or st.layout_motion != 0 or st.settle_y != null or st.spin != 0 or st.pulse != null or st.scroll or st.scroll_x or st.wheel or st.occlude or st.group or st.selectable or st.gap < 0 or st.padding.top < 0 or st.padding.right < 0 or st.padding.bottom < 0 or st.padding.left < 0;
    switch (n.content) {
        .text => |*t| {
            if (!c.text_warmed) {
                text.warmCaches(c.text);
                c.text_warmed = true;
            }
            const lh = c.text.lineHeight(t.style);
            if (t.style.wrap) {
                flexible = true;
                t.lines = c.text.wrapAttributed(t.str, t.style, t.spans, inner_w);
                // At most `max_lines`; `arrange` ends the last in "…" (`truncate.zig`).
                if (t.style.max_lines > 0 and t.lines.len > t.style.max_lines) t.lines = t.lines[0..t.style.max_lines];
                for (t.lines) |l| content.w = @max(content.w, l.width);
                content.h = lh * @as(f32, @floatFromInt(t.lines.len));
                if (c.pixel_snap and c.pixel_snap_text) content = .{ .w = ceilDevice(content.w, c.scale), .h = ceilDevice(content.h, c.scale) };
            } else {
                const w = if (rich.styled(t.spans)) rich.layout(c.text, t.str, t.style, t.spans, 0).width else c.text.width(t.str, t.style);
                content.w = if (c.pixel_snap and c.pixel_snap_text) ceilDevice(w, c.scale) else @ceil(w);
                content.h = if (c.pixel_snap and c.pixel_snap_text) ceilDevice(lh, c.scale) else lh;
                // Cut or fade to fit (`truncate.zig`): a row may shrink it.
                flexible = t.style.truncate != .none;
                if (t.style.truncate != .none) content.w = @min(content.w, inner_w);
            }
        },
        .icon => |ic| {
            if (c.text.atlas.symbol(ic.name, ic.size, @backingInt(ic.weight))) |sp| {
                content = .{ .w = sp.w + 2 * sp.x, .h = sp.h + 2 * sp.y };
            } else content = .{ .w = ic.size, .h = ic.size };
        },
        // Sized by its style (the widget gives the size).
        .image, .texture, .hole => {},
        .canvas => escape = true,
        .none => {
            var child = n.first_child;
            var count: f32 = 0;
            while (child != none) : (child = c.node(child).next) {
                // A box that scrolls sideways lays its children out at their own widths.
                const s = measure(c, child, if (st.scroll_x) std.math.inf(f32) else inner_w);
                const ch = c.node(child);
                escape = escape or ch.paint_escape;
                if (ch.style.absolute) continue;
                if (!st.scroll_x) {
                    const ch_refits = refitsWidth(ch);
                    flexible = flexible or ch_refits;
                    if (ch_refits and ch.fit_w >= 0) fit_w = box_w;
                }
                const dir = st.direction;
                const m = main(dir, s);
                const x = cross(dir, s);
                if (dir == .row) {
                    content.w += m;
                    content.h = @max(content.h, x);
                } else {
                    content.h += m;
                    content.w = @max(content.w, x);
                }
                count += 1;
            }
            if (count > 1) {
                if (st.direction == .row) content.w += st.gap * (count - 1) else content.h += st.gap * (count - 1);
            }
            if (wrap.gap(st)) |row_gap| {
                content = wrap.measure(c, n.first_child, inner_w, st.gap, row_gap);
                flexible = true;
                fit_w = box_w;
            } else if (st.direction == .row and flexible) {
                const row_fit = fitRow(c, n.first_child, st.gap, inner_w);
                content.h = row_fit.h;
                if (row_fit.refit) fit_w = box_w;
            }
        },
    }

    // A scrolling box takes the room it is given, not its content's height
    // (CSS's `min-height: 0`): its content scrolls instead.
    if (st.scroll and st.max_height == std.math.inf(f32)) content.h = 0;
    if (st.scroll_x and st.max_width == std.math.inf(f32)) content.w = 0;
    var size: types.Size = .{
        .w = content.w + st.padding.horizontal(),
        .h = content.h + st.padding.vertical(),
    };
    if (st.width == .px) size.w = st.width.px;
    if (st.height == .px) size.h = st.height.px;
    // Truncating text is no wider than the room it is given.
    if (n.content == .text and n.content.text.style.cuts()) size.w = @min(size.w, box_w);
    size.w = std.math.clamp(size.w, st.min_width, @max(st.min_width, st.max_width));
    size.h = std.math.clamp(size.h, st.min_height, @max(st.min_height, st.max_height));
    if (flexible or (!st.clip and (content.w + st.padding.horizontal() > size.w + 0.01 or content.h + st.padding.vertical() > size.h + 0.01))) escape = true;
    n.measured = size;
    n.fit_w = fit_w;
    // A fixed width holds its content's lines, unless the box grows from it.
    n.flexible = flexible and (st.width != .px or st.grow > 0);
    n.paint_escape = escape;
    return size;
}

/// Points rounded up to a device pixel, tolerating floating-point noise.
fn ceilDevice(v: f32, scale: f32) f32 {
    return @ceil(@max(v, 0) * scale - 0.001) / scale;
}

/// Snap absolute edges, not widths: adjacent boxes keep a common edge.
pub fn snapToPixels(c: *Context) void {
    const s = c.scale;
    for (c.nodes.items) |*n| {
        const x0 = roundHalfTowardZero(n.rect.x * s) / s;
        const y0 = roundHalfTowardZero(n.rect.y * s) / s;
        const x1 = roundHalfTowardZero((n.rect.x + n.rect.w) * s) / s;
        const y1 = roundHalfTowardZero((n.rect.y + n.rect.h) * s) / s;
        n.rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
}

fn roundHalfTowardZero(v: f32) f32 {
    return if (v >= 0) @ceil(v - 0.5) else @floor(v + 0.5);
}

/// Places box `index` in `rect` and its children inside it.
pub fn arrange(c: *Context, index: u32, rect_in: types.Rect) void {
    const n = c.node(index);
    const st = &n.style;
    var rect = rect_in;
    // Where its parent puts it, its ancestors' moves aside: moved since the
    // last layout, a `settle_y` box springs there from where it was shown.
    const carried = c.motion.carried;
    defer c.motion.carried = carried;
    var dy = st.offset.y;
    if (st.settle_y) |s| dy += @import("motion.zig").settleY(c, n.id, rect_in.y - carried, s);
    c.motion.carried = carried + dy;
    rect.x += st.offset.x;
    rect.y += dy;
    n.rect = rect;
    if (n.content == .text and n.content.text.style.cuts()) text.fit(c, index, rect.w);
    if (n.content == .text and n.content.text.style.max_lines > 0) text.fitLines(c, index, rect.w);
    if (n.first_child == none) return;

    const dir = st.direction;
    const inner = rect.inset(st.padding);
    if (wrap.gap(st)) |row_gap| return wrap.arrange(c, n, inner, row_gap);
    const inner_main = if (dir == .row) inner.w else inner.h;
    const inner_cross = if (dir == .row) inner.h else inner.w;

    // Base sizes along the main axis, and the total share of growth.
    var used: f32 = 0;
    var grow_total: f32 = 0;
    var shrink_total: f32 = 0;
    var count: f32 = 0;
    var child = n.first_child;
    while (child != none) : (child = c.node(child).next) {
        const ch = c.node(child);
        if (ch.style.absolute) continue;
        const len = mainLen(dir, &ch.style);
        used += if (len == .fill) 0 else main(dir, ch.measured);
        grow_total += growOf(dir, &ch.style);
        if (dir == .row and ch.flexible) shrink_total += main(dir, ch.measured);
        count += 1;
    }
    used += st.gap * @max(0, count - 1);
    const free = inner_main - used;

    const spacing = justify(st.justify, if (grow_total == 0) free else 0, st.gap, count);
    var pos = spacing.offset;

    const scroll_y: f32 = if (st.scroll) @import("scroll.zig").arrangeScrollY(c, n, inner_main, used) else 0;

    var scroll_x: f32 = 0;
    if (st.scroll_x) {
        var content_w = used;
        if (dir == .column) {
            content_w = 0;
            child = n.first_child;
            while (child != none) : (child = c.node(child).next) {
                if (!c.node(child).style.absolute) content_w = @max(content_w, c.node(child).measured.w);
            }
        }
        // Moved by the wheel's x before the view was built (`scroll_x.zig`).
        if (c.scroll_x.getPtr(n.id)) |s| {
            s.* = std.math.clamp(s.*, 0, @max(0, content_w - inner.w));
            scroll_x = s.*;
        }
    }

    // Scrolling moves the children without moving their places.
    c.motion.carried -= scroll_y;
    child = n.first_child;
    while (child != none) : (child = c.node(child).next) {
        const ch = c.node(child);
        if (ch.style.absolute) {
            arrangeAbsolute(c, child, inner, scroll_x, scroll_y);
            continue;
        }
        const len = mainLen(dir, &ch.style);
        const grows = growOf(dir, &ch.style) > 0;
        var m = if (len == .fill) 0 else main(dir, ch.measured);
        if (free > 0 and grow_total > 0) m += free * growOf(dir, &ch.style) / grow_total;
        // Too little room in a row: boxes of wrapping text give it back.
        if (free < 0 and shrink_total > 0 and dir == .row and ch.flexible and !st.scroll_x)
            m = @max(ch.style.min_width, m + free * m / shrink_total);

        const clen = crossLen(dir, &ch.style);
        const stretch = clen == .fill or (st.align_items == .stretch and clen == .auto);
        var x = if (stretch) inner_cross else cross(dir, ch.measured);
        if (dir == .row) m = @min(m, ch.style.max_width) else x = @min(x, ch.style.max_width);

        // A box whose final width differs from the width it was measured
        // at (a growing child of a row, a stretched child of a column) is
        // measured again: wrapped text needs more or fewer lines.
        const final_w = if (dir == .row) m else x;
        if (needsRefit(ch, final_w)) {
            const s = remeasure(c, child, final_w);
            if (dir == .row and !stretch) x = s.h;
            if (dir == .column and len != .fill and !grows) m = s.h;
        }
        if (dir == .column) m = @min(m, ch.style.max_height) else x = @min(x, ch.style.max_height);

        const cpos = crossOffset(st.align_items, inner_cross - x);
        const r: types.Rect = if (dir == .row)
            .{ .x = inner.x + pos - scroll_x, .y = inner.y + cpos, .w = m, .h = x }
        else
            .{ .x = inner.x + cpos - scroll_x, .y = inner.y + pos - scroll_y, .w = x, .h = m };
        arrange(c, child, r);
        pos += m + spacing.gap;
    }
}

pub fn arrangeAbsolute(c: *Context, child: u32, inner: types.Rect, scroll_x: f32, scroll_y: f32) void {
    const ch = c.node(child);
    if (ch.style.fixed) {
        // From the window's corner, whatever scrolls.
        const w = if (ch.style.width == .fill) c.size.w else ch.measured.w;
        const h = if (ch.style.height == .fill) c.size.h else ch.measured.h;
        arrange(c, child, .{ .x = 0, .y = 0, .w = w, .h = h });
        return;
    }
    const w = if (ch.style.width == .fill) inner.w else ch.measured.w;
    const h = if (ch.style.height == .fill) inner.h else ch.measured.h;
    arrange(c, child, .{ .x = inner.x - scroll_x, .y = inner.y - scroll_y, .w = w, .h = h });
}

/// A row's height once its wrapping text has the widths `arrange` will
/// give it: measured at the row's whole width, text beside a fixed box (a
/// list's marker) fits on fewer lines than it gets, and the row would be
/// too short for it. The same shares of free room as `arrange`'s.
const FitRow = struct { h: f32, refit: bool };

fn fitRow(c: *Context, first: u32, gap: f32, inner_w: f32) FitRow {
    var used: f32 = 0;
    var grow_total: f32 = 0;
    var shrink_total: f32 = 0;
    var count: f32 = 0;
    var child = first;
    while (child != none) : (child = c.node(child).next) {
        const ch = c.node(child);
        if (ch.style.absolute) continue;
        used += if (ch.style.width == .fill) 0 else ch.measured.w;
        grow_total += growOf(.row, &ch.style);
        if (ch.flexible) shrink_total += ch.measured.w;
        count += 1;
    }
    used += gap * @max(0, count - 1);
    const free = inner_w - used;
    var h: f32 = 0;
    var refit = false;
    child = first;
    while (child != none) : (child = c.node(child).next) {
        const ch = c.node(child);
        if (ch.style.absolute) continue;
        var ch_h = ch.measured.h;
        if (refitsWidth(ch)) {
            var m = if (ch.style.width == .fill) 0 else ch.measured.w;
            if (free > 0 and grow_total > 0) m += free * growOf(.row, &ch.style) / grow_total;
            if (free < 0 and shrink_total > 0 and ch.flexible) m = @max(ch.style.min_width, m + free * m / shrink_total);
            m = @min(m, ch.style.max_width);
            if (needsRefit(ch, m)) {
                ch_h = remeasure(c, child, m).h;
                refit = true;
            }
        }
        h = @max(h, ch_h);
    }
    return .{ .h = h, .refit = refit };
}

fn growOf(dir: types.Direction, st: *const types.Style) f32 {
    if (st.grow > 0) return st.grow;
    return if (mainLen(dir, st) == .fill) 1 else 0;
}

test "row with a growing child" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 300, .h = 100 };
    c.begin();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .fill, .gap = 10, .padding = .all(10) }, null);
    const a = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 20 } }, .none, null);
    const b = c.leaf(.{ .grow = 1, .height = .{ .px = 20 } }, .none, null);
    const d = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    _ = measure(&c, 0, 300);
    arrange(&c, 0, .{ .w = 300, .h = 100 });
    try std.testing.expectEqual(@as(f32, 10), c.node(a).rect.x);
    try std.testing.expectEqual(@as(f32, 70), c.node(b).rect.x);
    try std.testing.expectEqual(@as(f32, 180), c.node(b).rect.w);
    try std.testing.expectEqual(@as(f32, 260), c.node(d).rect.x);
}

test "centered column" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 200, .h = 200 };
    c.begin();
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 10 }, null);
    const a = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 40 } }, .none, null);
    const b = c.leaf(.{ .width = .{ .px = 80 }, .height = .{ .px = 40 } }, .none, null);
    c.end();
    _ = measure(&c, 0, 200);
    arrange(&c, 0, .{ .w = 200, .h = 200 });
    try std.testing.expectEqual(@as(f32, 80), c.node(a).rect.x);
    try std.testing.expectEqual(@as(f32, 55), c.node(a).rect.y);
    try std.testing.expectEqual(@as(f32, 60), c.node(b).rect.x);
    try std.testing.expectEqual(@as(f32, 105), c.node(b).rect.y);
}

test "truncate and max_lines share string and width without cache collision" {
    const ui = @import("ui.zig");
    const View = struct {
        label_idx: u32 = 0,
        wrap_idx: u32 = 0,
        fn build(s: *@This(), c: *Context) void {
            ui.column(c, .{ .width = .{ .px = 120 } });
            defer ui.end(c);
            s.label_idx = @intCast(c.nodes.items.len);
            ui.text(c, "First line", .{ .size = 13, .truncate = .ellipsis });
            s.wrap_idx = @intCast(c.nodes.items.len);
            ui.text(c, "First line\nSecond line dropped", .{ .size = 13, .wrap = true, .max_lines = 1 });
        }
    };
    var v: View = .{};
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&v, View.build), .{});
    defer t.deinit();
    t.frame();
    try std.testing.expectEqualStrings("First line", t.ctx.node(v.label_idx).content.text.str);
    try std.testing.expect(std.mem.endsWith(u8, t.ctx.node(v.wrap_idx).content.text.str, "…"));
}

test "wrapping row arranges each line on the first frame and after resize" {
    const ui = @import("ui.zig");
    const Fixture = struct {
        fn view(_: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().gap(8).wrapRows(12);
            for ([_][]const u8{ "One", "Two", "Three" }) |label| {
                const child = ui.div(c).w(55).h(24);
                ui.text(c, label, .{});
                child.end();
            }
            row.end();
            ui.text(c, "After", .{});
        }
    };
    var scene: Fixture = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Fixture.view), .{
        .width = 130,
        .height = 160,
        .scale = 1,
    });
    defer tester.deinit();
    const first = tester.findText("One").?;
    const second = tester.findText("Two").?;
    const third = tester.findText("Three").?;
    const after = tester.findText("After").?;
    try std.testing.expectEqual(first.y, second.y);
    try std.testing.expectEqual(first.y + 36, third.y);
    try std.testing.expectEqual(first.x, third.x);
    try std.testing.expectEqual(first.y + 60, after.y);

    tester.resize(220, 160);
    try std.testing.expectEqual(first.y, tester.findText("Three").?.y);
    try std.testing.expectEqual(first.y + 24, tester.findText("After").?.y);
}

test "wrapping row isolates fill and oversized children without changing tab order" {
    const ui = @import("ui.zig");
    const Fixture = struct {
        focused: ?usize = null,
        fn view(s: *@This(), c: *ui.Context) void {
            const row = ui.div(c).row().wFull().gap(8).wrapRows(5);
            defer row.end();
            const sizes: []const types.Length = &.{ .{ .px = 30 }, .fill, .{ .px = 160 }, .{ .px = 30 } };
            for (sizes, [_][]const u8{ "Top", "Fill", "Wide", "Last" }, 0..) |size, label, i| {
                ui.key(c, label);
                const item = c.open(.{ .width = size, .height = .{ .px = 20 } }, null);
                if (c.interact(item, .{ .focusable = true }).focused) s.focused = i;
                ui.text(c, label, .{});
                c.end();
            }
        }
    };
    var scene: Fixture = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Fixture.view), .{
        .width = 130,
        .height = 160,
        .scale = 1,
    });
    defer tester.deinit();
    const top = tester.findText("Top").?;
    const labels = [_][]const u8{ "Top", "Fill", "Wide", "Last" };
    for (labels, 0..) |label, i| {
        const rect = tester.findText(label).?;
        try std.testing.expectEqual(top.x, rect.x);
        try std.testing.expectEqual(top.y + 25 * @as(f32, @floatFromInt(i)), rect.y);
        tester.key(.tab);
        try std.testing.expectEqual(@as(?usize, i), scene.focused);
    }
}

test "wrapping row inside a horizontal scroller keeps finite geometry" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 300, .h = 100 };
    c.begin();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 80 }, .scroll_x = true }, null);
    _ = c.open(.{ .direction = .row, .wrap_rows = 5 }, null);
    const fill = c.leaf(.{ .width = .fill, .height = .{ .px = 10 } }, .none, null);
    _ = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    c.end();
    _ = measure(&c, 0, 300);
    arrange(&c, 0, .{ .w = 300, .h = 100 });
    try std.testing.expect(std.math.isFinite(c.node(fill).rect.w));
    try std.testing.expect(std.math.isFinite(c.node(after).rect.x));
}

test "wrapping row measures height at its clamped fixed width" {
    var ts: @import("text.zig").TextSystem = undefined;
    var c = Context.init(std.testing.allocator, &ts);
    defer c.deinit();
    c.size = .{ .w = 130, .h = 100 };
    c.begin();
    const row = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .min_width = 100, .wrap_rows = 5 }, null);
    const first = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    const second = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
    c.end();
    const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
    _ = measure(&c, 0, 130);
    arrange(&c, 0, .{ .w = 130, .h = 100 });
    try std.testing.expectEqual(@as(f32, 100), c.node(row).rect.w);
    try std.testing.expectEqual(c.node(first).rect.y, c.node(second).rect.y);
    try std.testing.expectEqual(@as(f32, 20), c.node(after).rect.y);
}

test "wrapping row paints a scrollbar for the tallest item on its last line" {
    const ui = @import("ui.zig");
    const Scene = struct {
        id: u64 = 0,
        fn view(s: *@This(), c: *ui.Context) void {
            const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 50 }, .scroll = true, .scroll_bar = true, .clip = true, .wrap_rows = 5 }, "wrapping");
            s.id = c.node(row).id;
            _ = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 90 } }, .none, null);
            _ = c.leaf(.{ .width = .{ .px = 30 }, .height = .{ .px = 20 } }, .none, null);
            c.end();
        }
    };
    var scene: Scene = .{};
    var tester: ui.Tester = undefined;
    try tester.init(std.testing.allocator, .init(&scene, Scene.view), .{ .width = 130, .height = 100, .scale = 1 });
    defer tester.deinit();
    try std.testing.expectEqual(@as(?f32, 40), tester.ctx.scroll_max.get(scene.id));
    try std.testing.expect(tester.ctx.scrollbars.contains(scene.id));
    tester.drag(126, 6, 126, 60);
    try std.testing.expectEqual(@as(?f32, 40), tester.ctx.scroll.get(scene.id));
}

test "wrapping row recomputes its height when a fixed basis grows" {
    for ([_]?f32{ null, 5 }) |wrap_rows| {
        var ts: @import("text.zig").TextSystem = undefined;
        var c = Context.init(std.testing.allocator, &ts);
        defer c.deinit();
        c.size = .{ .w = 130, .h = 100 };
        c.begin();
        _ = c.open(.{ .direction = .row, .width = .fill, .wrap_rows = wrap_rows }, null);
        const row = c.open(.{ .direction = .row, .width = .{ .px = 50 }, .grow = 1, .wrap_rows = 5 }, null);
        _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
        _ = c.leaf(.{ .width = .{ .px = 40 }, .height = .{ .px = 20 } }, .none, null);
        c.end();
        c.end();
        const after = c.leaf(.{ .width = .{ .px = 50 }, .height = .{ .px = 10 } }, .none, null);
        _ = measure(&c, 0, 130);
        arrange(&c, 0, .{ .w = 130, .h = 100 });
        try std.testing.expectEqual(@as(f32, 130), c.node(row).rect.w);
        try std.testing.expectEqual(@as(f32, 20), c.node(after).rect.y);
    }
}
