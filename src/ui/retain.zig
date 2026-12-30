//! A scroll that only moved its offset draws the last scene shifted, instead
//! of building, measuring and painting the window again. This is the cheap
//! form of a scroll layer: one tile, the last frame, translated.
//!
//! It does not apply when the tree omitted rows (`ui.list`, or a spacer
//! standing in for them), or when a scrolling box contains nested clips.
//! Those have to be built at the new offset. A frame that is animating or
//! changed state is built again too.
const std = @import("std");
const gpu = @import("gpu.zig");
const types = @import("types.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const none = ctx_mod.none;

const Theme = @import("theme.zig").Theme;

pub const skirt: f32 = 384;

pub const ScrollOffset = struct {
    id: u64,
    y: f32,
    base: f32,
    view: types.Rect,
};

pub const State = struct {
    /// `applyScroll` moved an offset. A quiet next frame may shift the scene.
    scroll_delta: bool = false,
    /// `ui.list` built this frame: its rows are not all in the tree.
    virtual_list: bool = false,
    /// Last painted scene, for a scroll that only moved.
    scroll_scene: std.ArrayList(gpu.Instance) = .empty,
    scroll_offsets: std.ArrayList(ScrollOffset) = .empty,
    scroll_scene_ok: bool = false,
    host_theme: Theme = .light,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.scroll_scene.deinit(gpa);
        s.scroll_offsets.deinit(gpa);
    }
};

pub fn store(c: *Context, instances: *std.ArrayList(gpu.Instance), theme: Theme) void {
    const rs = &c.retain;
    rs.scroll_scene_ok = false;
    rs.scroll_offsets.clearRetainingCapacity();
    // A loader's later tick (`frame_in`) is not a scene change. Treating it
    // as one rebuilds the window on every wheel event.
    // A picture left out (no room in the atlas) would show missing when shifted in.
    if (rs.virtual_list or c.animating or c.changed or c.text.images.skipped) return;
    // Every node hangs from the root (`addNode`), so one pass over the nodes
    // finds every scroll box; one that cannot be shifted keeps the whole
    // scene from being stored. A window without one has nothing a later
    // scroll could shift: it stores nothing, rather than copying every
    // instance on every idle frame.
    var i: u32 = 0;
    while (i < c.nodes.items.len) : (i += 1) {
        const n = c.node(i);
        if (!n.style.scroll) continue;
        if (scrollCannotRetain(c, i)) {
            rs.scroll_offsets.clearRetainingCapacity();
            return;
        }
        const y = c.scroll.get(n.id) orelse 0;
        rs.scroll_offsets.append(c.gpa, .{
            .id = n.id,
            .y = y,
            .base = y,
            .view = n.rect,
        }) catch return;
    }
    if (rs.scroll_offsets.items.len == 0) return;
    rs.scroll_scene.clearRetainingCapacity();
    rs.scroll_scene.appendSlice(c.gpa, instances.items) catch return;
    c.work.scenes_stored += 1;
    rs.host_theme = theme;
    rs.scroll_scene_ok = true;
}

/// Shifts the stored scene when this event only scrolled. False means the
/// caller builds the frame as usual.
pub fn shift(c: *Context, instances: *std.ArrayList(gpu.Instance), size: types.Size, scale: f32, theme: Theme) bool {
    const rs = &c.retain;
    defer rs.scroll_delta = false;
    if (!rs.scroll_delta or !rs.scroll_scene_ok or rs.scroll_scene.items.len == 0) return false;
    if (!std.meta.eql(rs.host_theme, theme)) return false;
    if (c.size.w != size.w or c.size.h != size.h or c.scale != scale) return false;
    const quiet = c.input.pressed or c.input.released or c.input.pointer_cancelled or c.input.secondary or c.input.key != null or c.input.chars.len != 0 or c.input.ops.len != 0 or c.input.shortcut != null or c.input.zoom != 1 or c.input.pan.x != 0 or c.input.pan.y != 0 or c.input.rotation != 0;
    if (quiet or c.input.a11y_press != 0 or c.input.a11y_step != null or c.input.key_up != null or c.input.keys_released or c.input.pendingKeys() or c.input.mods_changed) return false;
    // A reader's request is the view's to answer, and a published document's
    // rectangles are the view's too: shifting the scene would leave them behind.
    if (c.input.a11y_select != null or c.input.a11y_reveal != null or c.access.documents.len > 0) return false;
    // The pen's points and gestures are the view's too, once: kept, a stroke
    // drawn since would join the next.
    if (c.input.pendingPen()) return false;
    // A drop from another app is the view's to take (`Context.dropAt`).
    if (c.input.drop != null) return false;
    const moved = changedOffset(c) orelse return false;
    // Past the end, or past the pre-shaped skirt, build a fresh frame.
    if (@abs(moved.next - moved.base) > skirt) return false;
    if (moved.next > maxOffset(c, moved.id, moved.view) + 0.5 or moved.next < -0.5) return false;
    const dy = moved.next - moved.prev;
    if (dy == 0) return false;
    const index = scrollIndex(c, moved.id) orelse return false;
    instances.clearRetainingCapacity();
    instances.appendSlice(c.gpa, rs.scroll_scene.items) catch return false;
    const view = moved.view;
    for (instances.items) |*it| {
        if (!clipInView(it.clip, view)) continue;
        it.rect[1] -= dy;
        if (it.kind == gpu.Kind.segment or it.kind == gpu.Kind.triangle) {
            it.uv[1] -= dy;
            it.uv[3] -= dy;
        }
        if (it.kind == gpu.Kind.triangle) {
            it.border_color[1] -= dy;
        }
    }
    shiftTree(c, index, dy);
    for (c.hits.items) |*h| {
        if (h.id == moved.id and h.scroll) continue;
        if (!inSubtree(c, index, h.index)) continue;
        h.rect = c.node(h.index).rect.intersect(view);
    }
    if (c.rects.getPtr(moved.id)) |r| r.* = view;
    // The thumb tracks the offset; placeThumb restores its exact y and height.
    placeThumb(c, instances, index, view, moved.next);
    if (rs.scroll_offsets.items.len > moved.slot) rs.scroll_offsets.items[moved.slot].y = moved.next;
    rs.scroll_scene.clearRetainingCapacity();
    rs.scroll_scene.appendSlice(c.gpa, instances.items) catch {
        rs.scroll_scene_ok = false;
        return true;
    };
    c.stats.nodes = c.nodes.items.len;
    c.stats.instances = instances.items.len;
    c.stats.passes = 0;
    c.work.retained += 1;
    return true;
}

const Moved = struct { id: u64, slot: usize, prev: f32, next: f32, base: f32, view: types.Rect };

fn changedOffset(c: *Context) ?Moved {
    var found: ?Moved = null;
    for (c.retain.scroll_offsets.items, 0..) |saved, slot| {
        const next = c.scroll.get(saved.id) orelse saved.y;
        if (next == saved.y) continue;
        if (found != null) return null;
        found = .{ .id = saved.id, .slot = slot, .prev = saved.y, .next = next, .base = saved.base, .view = saved.view };
    }
    return found;
}

fn scrollIndex(c: *Context, id: u64) ?u32 {
    for (c.nodes.items, 0..) |n, i| if (n.id == id and n.style.scroll) return @intCast(i);
    return null;
}

fn inSubtree(c: *const Context, root: u32, node_idx: u32) bool {
    if (node_idx <= root or node_idx >= c.nodes.items.len) return false;
    var at = c.nodes.items[node_idx].parent;
    while (at != none) : (at = c.nodes.items[at].parent) {
        if (at == root) return true;
    }
    return false;
}

fn shiftTree(c: *Context, index: u32, dy: f32) void {
    var child = c.node(index).first_child;
    while (child != none) : (child = c.node(child).next) {
        c.node(child).rect.y -= dy;
        if (c.rects.getPtr(c.node(child).id)) |r| r.y -= dy;
        shiftTree(c, child, dy);
    }
}

fn placeThumb(c: *Context, instances: *std.ArrayList(gpu.Instance), index: u32, view: types.Rect, offset: f32) void {
    const n = c.node(index);
    if (n.first_child == none) return;
    const first = c.node(n.first_child).rect;
    const last = c.node(n.last_child).rect;
    const content_h = last.y + last.h - first.y + n.style.padding.vertical();
    if (content_h <= view.h + 0.5) return;
    const t = std.math.clamp(offset / (content_h - view.h), 0, 1);
    const bar_h = @max(@as(f32, 24), view.h * view.h / content_h);
    const y = view.y + (view.h - bar_h) * t;
    const right = view.x + view.w - 3;
    var k = instances.items.len;
    while (k > 0) {
        k -= 1;
        const it = &instances.items[k];
        if (!clipMatches(it.clip, view)) continue;
        if (@abs((it.rect[0] + it.rect[2]) - right) > 0.6 or it.rect[2] < 3.5 or it.rect[2] > 7.5) continue;
        it.rect[1] = y + 2;
        it.rect[3] = bar_h - 4;
        if (c.scrollbars.getPtr(n.id)) |g| {
            g.thumb_y = y;
            g.thumb_h = bar_h;
        }
        return;
    }
}

fn clipMatches(clip: [4]f32, view: types.Rect) bool {
    return @abs(clip[0] - view.x) < 0.6 and @abs(clip[1] - view.y) < 0.6 and @abs(clip[2] - (view.x + view.w)) < 0.6 and @abs(clip[3] - (view.y + view.h)) < 0.6;
}

fn clipInView(clip: [4]f32, view: types.Rect) bool {
    return @abs(clip[0] - view.x) < 0.6 and @abs(clip[1] - view.y) < 0.6 and clip[2] > view.x and clip[2] <= view.x + view.w + 0.6 and @abs(clip[3] - (view.y + view.h)) < 0.6;
}

/// A scroll box whose scene cannot be shifted: it fades its edges, hides an
/// idle bar, stands a spacer in for rows, or clips again inside.
fn scrollCannotRetain(c: *Context, index: u32) bool {
    const n = c.node(index);
    return n.rect.h > 0 and (n.style.scroll_edge_fade > 0 or n.style.scroll_bar_idle > 0 or spacer(c, index, n.rect.h) or nestedClip(c, index));
}

fn nestedClip(c: *Context, root: u32) bool {
    var child = c.node(root).first_child;
    while (child != none) : (child = c.node(child).next) {
        if (hasClipOrScroll(c, child)) return true;
    }
    return false;
}

fn hasClipOrScroll(c: *Context, index: u32) bool {
    const st = c.node(index).style;
    if (st.clip or st.scroll or st.scroll_x or st.layer > 0) return true;
    var child = c.node(index).first_child;
    while (child != none) : (child = c.node(child).next) {
        if (hasClipOrScroll(c, child)) return true;
    }
    return false;
}

fn spacer(c: *Context, index: u32, view_h: f32) bool {
    const n = c.node(index);
    if (n.content == .none and n.first_child == none and n.rect.h > @max(view_h, 40)) return true;
    var child = n.first_child;
    while (child != none) : (child = c.node(child).next) {
        if (spacer(c, child, view_h)) return true;
    }
    return false;
}

fn maxOffset(c: *Context, id: u64, view: types.Rect) f32 {
    const index = scrollIndex(c, id) orelse return 0;
    const n = c.node(index);
    if (n.first_child == none) return 0;
    const content_h = @import("scroll.zig").verticalContentHeight(c, n.*);
    return @max(0, content_h - view.h);
}

test "retained scroll shifts instances and right-aligned hits without rebuilding" {
    const testing = std.testing;
    const ui = @import("ui.zig");
    const Page = struct {
        clicked: ?usize = null,
        fn view(p: *@This(), c: *ui.Context) void {
            ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 4 });
            defer ui.end(c);
            for (0..30) |i| {
                ui.keyInt(c, i);
                ui.row(c, .{ .width = .fill, .height = .{ .px = 24 }, .justify = .space_between });
                defer ui.end(c);
                ui.textf(c, .{}, "Item {d}", .{i});
                if (ui.button(c, "Go", .{}).clicked) p.clicked = i;
            }
        }
    };
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    const y0 = t.findText("Item 3").?.y;
    t.scroll(100, 80, -28);
    try testing.expect(t.ctx.stats.retained);
    try testing.expectEqual(y0 - 28, t.findText("Item 3").?.y);
    // Item 6 started below the 160pt viewport (at y = 168, in the 128pt skirt);
    // scrolling another 28pt brings it to y = 112 without rebuilding, with both
    // its instances and its hit box intact.
    t.scroll(100, 80, -28);
    try testing.expect(t.ctx.stats.retained);
    const row6_y = t.findText("Item 6").?.y;
    t.click(235, row6_y + 4);
    try testing.expectEqual(@as(?usize, 6), p.clicked);
}

test "accessibility action during scroll rebuilds instead of retaining" {
    const testing = std.testing;
    const ui = @import("ui.zig");
    const Page = struct {
        target_id: u64 = 0,
        clicked: bool = false,
        fn view(p: *@This(), c: *ui.Context) void {
            ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 4 });
            defer ui.end(c);
            for (0..30) |i| {
                ui.keyInt(c, i);
                const btn = ui.button(c, "Go", .{});
                if (i == 0) p.target_id = btn.id;
                if (btn.clicked and i == 0) p.clicked = true;
            }
        }
    };
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    t.ctx.input.mouse = .{ .x = 100, .y = 80 };
    try testing.expect(t.ctx.applyScroll(-28));
    t.ctx.a11yPress(p.target_id);
    t.frame();
    try testing.expect(!t.ctx.stats.retained);
    try testing.expect(p.clicked);
}

test "a drop just after a scroll rebuilds instead of retaining" {
    const testing = std.testing;
    const ui = @import("ui.zig");
    const Page = struct {
        dropped: usize = 0,
        fn view(p: *@This(), c: *ui.Context) void {
            ui.scroll(c, .{ .width = .fill, .height = .fill, .gap = 4 });
            defer ui.end(c);
            for (0..30) |i| {
                ui.keyInt(c, i);
                const row = ui.div(c).w(200).h(24);
                defer row.end();
                c.acceptDrop(row.index);
                if (c.dropAt(row.index) != null) p.dropped += 1;
            }
        }
    };
    var p: Page = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&p, Page.view), .{ .width = 240, .height = 160 });
    defer t.deinit();
    t.ctx.input.mouse = .{ .x = 100, .y = 80 };
    try testing.expect(t.ctx.applyScroll(-28));
    // Row 2 spans y 56 to 80 in the last frame, which dropAt reads.
    t.ctx.input.drop = .{ .point = .{ .x = 100, .y = 66 }, .urls = &.{"file:///tmp/a"} };
    t.frame();
    try testing.expect(!t.ctx.stats.retained);
    try testing.expectEqual(1, p.dropped);
}
