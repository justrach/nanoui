//! VoiceOver on the Mac: a scroll box (`style.scroll`, `style.scroll_x`) is
//! an `AXScrollArea` holding the elements inside it (`Element.scroller`),
//! inside the area of the box around it or else the view. It has an
//! `AXScrollBar` for each way it scrolls: the bar's value is how far along
//! it is, 0 to 1, and setting it moves there; incrementing and decrementing
//! it move a page (`access_scroll.pageBy`), and VoiceOver hears the page it
//! shows ("Page 2 of 5"). Elements scrolled out of view stay unpublished,
//! so paging is how VoiceOver reaches them.
const std = @import("std");
const objc = @import("../objc.zig");
const types = @import("types.zig");
const access_scroll = @import("access_scroll.zig");
const scroll_x = @import("scroll_x.zig");
const Surface = @import("surface.zig").Surface;

/// NSAccessibilityOrientation.
const vertical: objc.NSInteger = 1;
const horizontal: objc.NSInteger = 2;
/// How wide a bar's frame is, along the box's edge.
const bar_width: f32 = 8;

const Area = struct {
    surface: *Surface,
    /// The scroll box's id.
    id: u64,
    /// The box around it that is published as an area too, or 0.
    outer: u64 = 0,
    /// This build's children (retained).
    kids: ?objc.Object = null,
    bars: [2]?objc.Object = .{ null, null },
    /// The build that last listed it: older ones are let go.
    seen: u64 = 0,
};

const Bar = struct {
    surface: *Surface,
    box: u64,
    axis: scroll_x.Axis,
};

/// The array the elements inside box `id` are added to in this build,
/// placing the box's area in its own parent first. `top` is the view's.
pub fn kidsOf(s: *Surface, id: u64, top: objc.Object) objc.Object {
    const st = &s.a11y_cache;
    const gop = st.areas.getOrPut(s.gpa, id) catch return top;
    if (!gop.found_existing) {
        const a = s.gpa.create(Area) catch {
            _ = st.areas.remove(id);
            return top;
        };
        a.* = .{ .surface = s, .id = id };
        const el = objc.msg(objc.Object, areaClass(), "new", .{});
        objc.setZig(el, a);
        gop.value_ptr.* = el;
    }
    const el = gop.value_ptr.*;
    const a = objc.getZig(Area, el) orelse return top;
    if (a.seen == st.builds) if (a.kids) |k| return k;
    a.seen = st.builds;
    if (a.kids) |k| objc.release(k);
    a.kids = objc.retain(objc.msg(objc.Object, objc.class("NSMutableArray"), "array", .{}));
    a.outer = outerBox(s, id);
    const parent = if (a.outer != 0) kidsOf(s, a.outer, top) else top;
    objc.msg(void, parent, "addObject:", .{el});
    return a.kids.?;
}

/// Box `id`'s area listed in the current build, for its elements' parent.
pub fn listed(s: *Surface, id: u64) ?objc.Object {
    const st = &s.a11y_cache;
    const el = st.areas.get(id) orelse return null;
    const a = objc.getZig(Area, el) orelse return null;
    return if (a.seen == st.builds) el else null;
}

/// The nearest scroll box around box `id`, 0 when none.
fn outerBox(s: *Surface, id: u64) u64 {
    const c = &s.ctx;
    const nodes = c.nodes.items;
    var i = c.nodeIndex(id) orelse return 0;
    while (nodes[i].parent != @import("context.zig").none) {
        i = nodes[i].parent;
        if (nodes[i].style.scroll or nodes[i].style.scroll_x) return nodes[i].id;
    }
    return 0;
}

/// Lets go of the areas whose boxes were not listed in this build.
pub fn prune(s: *Surface) void {
    const st = &s.a11y_cache;
    var stale: [32]u64 = undefined;
    var n: usize = 0;
    var it = st.areas.iterator();
    while (it.next()) |kv| {
        const a = objc.getZig(Area, kv.value_ptr.*) orelse continue;
        if (a.seen == st.builds) continue;
        stale[n] = kv.key_ptr.*;
        n += 1;
        if (n == stale.len) break;
    }
    for (stale[0..n]) |k| if (st.areas.fetchRemove(k)) |kv| forget(s.gpa, kv.value);
}

pub fn clear(s: *Surface) void {
    const st = &s.a11y_cache;
    var it = st.areas.valueIterator();
    while (it.next()) |el| forget(s.gpa, el.*);
    st.areas.deinit(s.gpa);
}

fn forget(gpa: std.mem.Allocator, el: objc.Object) void {
    if (objc.getZig(Area, el)) |a| {
        objc.setZig(el, null);
        if (a.kids) |k| objc.release(k);
        for (a.bars) |maybe| if (maybe) |bar| {
            if (objc.getZig(Bar, bar)) |b| gpa.destroy(b);
            objc.setZig(bar, null);
            objc.release(bar);
        };
        gpa.destroy(a);
    }
    objc.release(el);
}

fn areaClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUIA11yScrollArea",
        .superclass = "NSAccessibilityElement",
        .methods = &.{
            .{ .name = "isAccessibilityElement", .imp = &yes, .types = "c@:" },
            .{ .name = "accessibilityRole", .imp = &areaRole, .types = "@@:" },
            .{ .name = "accessibilityParent", .imp = &areaParent, .types = "@@:" },
            .{ .name = "accessibilityChildren", .imp = &areaChildren, .types = "@@:" },
            .{ .name = "accessibilityContents", .imp = &areaChildren, .types = "@@:" },
            .{ .name = "accessibilityFrame", .imp = &areaFrame, .types = "{CGRect={CGPoint=dd}{CGSize=dd}}@:" },
            .{ .name = "accessibilityVerticalScrollBar", .imp = &verticalBar, .types = "@@:" },
            .{ .name = "accessibilityHorizontalScrollBar", .imp = &horizontalBar, .types = "@@:" },
        },
    });
}

fn barClass() objc.Class {
    return objc.defineClass(.{
        .name = "NanoUIA11yScrollBar",
        .superclass = "NSAccessibilityElement",
        .methods = &.{
            .{ .name = "isAccessibilityElement", .imp = &yes, .types = "c@:" },
            .{ .name = "accessibilityRole", .imp = &barRole, .types = "@@:" },
            .{ .name = "accessibilityParent", .imp = &barParent, .types = "@@:" },
            .{ .name = "accessibilityOrientation", .imp = &barOrientation, .types = "q@:" },
            .{ .name = "accessibilityValue", .imp = &barValue, .types = "@@:" },
            .{ .name = "setAccessibilityValue:", .imp = &barSetValue, .types = "v@:@" },
            .{ .name = "accessibilityFrame", .imp = &barFrame, .types = "{CGRect={CGPoint=dd}{CGSize=dd}}@:" },
            .{ .name = "accessibilityPerformIncrement", .imp = &barIncrement, .types = "c@:" },
            .{ .name = "accessibilityPerformDecrement", .imp = &barDecrement, .types = "c@:" },
        },
    });
}

fn yes(_: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return objc.YES;
}

fn areaRole(_: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return objc.nsString("AXScrollArea");
}

fn areaParent(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const a = objc.getZig(Area, obj) orelse return null;
    if (a.outer != 0) if (listed(a.surface, a.outer)) |outer| return outer;
    return a.surface.nsview;
}

fn areaChildren(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const a = objc.getZig(Area, obj) orelse return null;
    return a.kids;
}

/// Box `id`'s rectangle in the view, clipped to the view.
fn boxRect(s: *Surface, id: u64) types.Rect {
    const i = s.ctx.nodeIndex(id) orelse return .{};
    const r = s.ctx.nodes.items[i].rect;
    const x0 = @max(r.x, 0);
    const y0 = @max(r.y, 0);
    const x1 = @min(r.x + r.w, s.ctx.size.w);
    const y1 = @min(r.y + r.h, s.ctx.size.h);
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

fn screenRect(s: *Surface, r: types.Rect) objc.CGRect {
    const local: objc.CGRect = .{ .origin = .{ .x = r.x, .y = r.y }, .size = .{ .width = r.w, .height = r.h } };
    const in_win = objc.msg(objc.CGRect, s.nsview, "convertRect:toView:", .{ local, @as(?objc.Object, null) });
    return objc.msg(objc.CGRect, s.window.nswindow, "convertRectToScreen:", .{in_win});
}

fn areaFrame(obj: objc.Object, _: objc.SEL) callconv(.c) objc.CGRect {
    const a = objc.getZig(Area, obj) orelse return .{};
    if (a.surface.dead) return .{};
    return screenRect(a.surface, boxRect(a.surface, a.id));
}

fn verticalBar(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    return barOf(obj, .y);
}

fn horizontalBar(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    return barOf(obj, .x);
}

/// The area's bar along `axis`, made when first asked; none when the box
/// does not scroll that way.
fn barOf(obj: objc.Object, axis: scroll_x.Axis) ?objc.Object {
    const a = objc.getZig(Area, obj) orelse return null;
    const s = a.surface;
    if (s.dead) return null;
    const i = s.ctx.nodeIndex(a.id) orelse return null;
    const st = s.ctx.nodes.items[i].style;
    if (if (axis == .y) !st.scroll else !st.scroll_x) return null;
    const slot = &a.bars[@intFromBool(axis == .x)];
    if (slot.* == null) {
        const b = s.gpa.create(Bar) catch return null;
        b.* = .{ .surface = s, .box = a.id, .axis = axis };
        const bar = objc.msg(objc.Object, barClass(), "new", .{});
        objc.setZig(bar, b);
        slot.* = bar;
    }
    return slot.*;
}

fn barRole(_: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return objc.nsString("AXScrollBar");
}

fn barParent(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const b = objc.getZig(Bar, obj) orelse return null;
    return listed(b.surface, b.box);
}

fn barOrientation(obj: objc.Object, _: objc.SEL) callconv(.c) objc.NSInteger {
    const b = objc.getZig(Bar, obj) orelse return 0;
    return if (b.axis == .y) vertical else horizontal;
}

/// How far along the box is, 0 at its start and 1 at its end.
fn along(b: *const Bar) f64 {
    const c = &b.surface.ctx;
    const max = scroll_x.maxAlong(c, b.box, b.axis);
    if (max <= 0) return 0;
    return std.math.clamp(scroll_x.scrollOffset(c, b.box, b.axis) / max, 0, 1);
}

fn barValue(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const b = objc.getZig(Bar, obj) orelse return null;
    if (b.surface.dead) return null;
    return objc.msg(objc.Object, objc.class("NSNumber"), "numberWithDouble:", .{along(b)});
}

fn barSetValue(obj: objc.Object, _: objc.SEL, value: ?objc.Object) callconv(.c) void {
    const b = objc.getZig(Bar, obj) orelse return;
    const s = b.surface;
    if (s.dead) return;
    const v = value orelse return;
    if (objc.msg(objc.BOOL, v, "respondsToSelector:", .{objc.sel("doubleValue")}) == objc.NO) return;
    const to: f32 = @floatCast(std.math.clamp(objc.msg(f64, v, "doubleValue", .{}), 0, 1));
    scroll_x.setScroll(&s.ctx, b.box, b.axis, to * scroll_x.maxAlong(&s.ctx, b.box, b.axis));
    s.frame();
}

fn barFrame(obj: objc.Object, _: objc.SEL) callconv(.c) objc.CGRect {
    const b = objc.getZig(Bar, obj) orelse return .{};
    if (b.surface.dead) return .{};
    var r = boxRect(b.surface, b.box);
    if (b.axis == .y) {
        r.x += @max(0, r.w - bar_width);
        r.w = @min(r.w, bar_width);
    } else {
        r.y += @max(0, r.h - bar_width);
        r.h = @min(r.h, bar_width);
    }
    return screenRect(b.surface, r);
}

fn barIncrement(obj: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return page(obj, true);
}

fn barDecrement(obj: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return page(obj, false);
}

fn page(obj: objc.Object, on: bool) objc.BOOL {
    const b = objc.getZig(Bar, obj) orelse return objc.NO;
    const s = b.surface;
    if (s.dead) return objc.NO;
    const want: access_scroll.Want = if (b.axis == .y) (if (on) .down else .up) else (if (on) .right else .left);
    const at = access_scroll.pageBy(&s.ctx, b.box, want) orelse return objc.NO;
    s.frame();
    var buf: [48]u8 = undefined;
    const said = std.fmt.bufPrint(&buf, "Page {d} of {d}", .{ at.page, at.pages }) catch "";
    @import("a11y.zig").announce(obj, said);
    return objc.YES;
}
