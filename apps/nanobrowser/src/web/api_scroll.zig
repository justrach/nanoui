//! Element and Window scroll geometry APIs (`scrollTop`, `scrollTo`, `scrollIntoView`, ...).
const std = @import("std");
const js = @import("../js/js.zig");
const dom = @import("../dom.zig");
const bind = @import("bind.zig");
const layout = @import("../layout/layout.zig");
const classes = @import("classes.zig");
const geom = @import("api_geometry.zig");
const Node = dom.Node;
const Value = js.Value;
const Vm = js.Vm;
const Error = js.Error;
const World = bind.World;

fn scrollSize(vm: *Vm, this: Value, height: bool) Error!Value {
    const n = try geom.thisElement(vm, this);
    const w = bind.world(vm);
    if (!geom.isRootElement(n) and geom.nodeDefinitelyHasNoBox(w, n)) return Value.fromInt(0);
    if (!geom.flushLayout(w)) return Value.fromInt(0);
    const p = w.page;
    if (geom.isRootElement(n)) {
        const tree = p.tree orelse return Value.fromInt(0);
        return bind.num(@max(if (height) tree.doc_h else tree.doc_w, if (height) p.viewport_h else p.viewport_w));
    }
    const b = layout.boxOfNode(n) orelse return Value.fromInt(0);
    const inner = b.paddingRect();
    return bind.num(@max(if (height) inner.h else inner.w, if (height) b.content_h else b.content_w));
}

fn scrollWidth(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return scrollSize(vm, this, false);
}

fn scrollHeight(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return scrollSize(vm, this, true);
}

fn scrollGet(vm: *Vm, this: Value, axis: usize) Error!Value {
    const n = try geom.thisElement(vm, this);
    const w = bind.world(vm);
    const p = w.page;
    if (geom.isRootElement(n)) return bind.num(geom.docScroll(p)[axis]);
    const s = p.scrolls.get(n) orelse return Value.fromInt(0);
    return bind.num(s[axis]);
}

/// Moves a scroller to `x`, `y` (null: where it is), asking for the frame.
fn scrollTo(w: *World, n: *Node, x: ?f32, y: ?f32) void {
    const p = w.page;
    if ((x orelse 0) <= 0 and (y orelse 0) <= 0) {
        const root = geom.isRootElement(n);
        if (p.tree != null or root) {
            const cur = if (root) geom.docScroll(p) else if (p.scrolls.count() == 0) [2]f32{ 0, 0 } else (p.scrolls.get(n) orelse [2]f32{ 0, 0 });
            if (cur[0] == 0 and cur[1] == 0) {
                p.glide = null;
                p.restore_scroll = 0;
                return;
            }
        }
    }
    if (!geom.flushLayout(w)) return;
    var key: *Node = undefined;
    var max_x: f32 = 0;
    var max_y: f32 = 0;
    var was: [2]f32 = .{ 0, 0 };
    if (geom.isRootElement(n)) {
        const tree = p.tree orelse return;
        key = p.doc.node;
        max_x = @max(0, tree.doc_w - p.viewport_w);
        max_y = @max(0, tree.doc_h - p.viewport_h);
        was = geom.docScroll(p);
    } else {
        const b = layout.boxOfNode(n) orelse return;
        if (!b.style.clips() or b.kind == .inline_box) return;
        const pad = b.paddingRect();
        key = n;
        max_x = @max(0, b.content_w - pad.w);
        max_y = @max(0, b.content_h - pad.h);
        was = if (p.scrolls.count() == 0) .{ 0, 0 } else (p.scrolls.get(n) orelse .{ 0, 0 });
    }
    const nx = std.math.clamp(x orelse was[0], 0, max_x);
    const ny = std.math.clamp(y orelse was[1], 0, max_y);
    p.glide = null;
    p.restore_scroll = 0;
    if (nx == was[0] and ny == was[1]) return;
    p.hover_held_until = p.engine.now + 0.12;
    if (!p.list_dirty) if (geom.clipOf(p, n)) |i| {
        const l = &p.list.?;
        const c = &l.clips[i];
        if (c.scroll_x != nx or c.scroll_y != ny) {
            c.scroll_x = nx;
            c.scroll_y = ny;
            l.scroll_rev +%= 1;
        }
    };
    if (nx == 0 and ny == 0) {
        _ = p.scrolls.remove(key);
    } else {
        p.scrolls.put(p.gpa, key, .{ nx, ny }) catch {};
    }
    @import("web.zig").scrolled(p, key);
    w.changed();
}

fn numArg(vm: *Vm, v: Value) Error!?f32 {
    if (v.isUndefined()) return null;
    const d = try vm.toNumber(v);
    if (d != d) return 0;
    const f: f32 = @floatCast(d);
    return f;
}

fn scrollTopGet(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return scrollGet(vm, this, 1);
}

fn scrollLeftGet(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return scrollGet(vm, this, 0);
}

fn scrollTopSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    scrollTo(bind.world(vm), try geom.thisElement(vm, this), null, try numArg(vm, bind.arg(args, 0)));
    return Value.undefined;
}

fn scrollLeftSet(vm: *Vm, this: Value, args: []const Value) Error!Value {
    scrollTo(bind.world(vm), try geom.thisElement(vm, this), try numArg(vm, bind.arg(args, 0)), null);
    return Value.undefined;
}

/// `el.scrollTo(x, y)` and `el.scrollTo({left, top})`, `by` adding to where it is.
fn scrollArgs(vm: *Vm, n: *Node, args: []const Value, by: bool) Error!void {
    const w = bind.world(vm);
    var x: ?f32 = null;
    var y: ?f32 = null;
    if (bind.arg(args, 0).isObject()) {
        const o = args[0].asObject();
        x = try numArg(vm, try o.get(vm, "left"));
        y = try numArg(vm, try o.get(vm, "top"));
    } else {
        x = try numArg(vm, bind.arg(args, 0));
        y = try numArg(vm, bind.arg(args, 1));
    }
    if (by) {
        if (!geom.flushLayout(w)) return;
        const cur = if (geom.isRootElement(n)) geom.docScroll(w.page) else (w.page.scrolls.get(n) orelse [2]f32{ 0, 0 });
        if (x) |v| x = v + cur[0];
        if (y) |v| y = v + cur[1];
    }
    scrollTo(w, n, x, y);
}

fn elScrollTo(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try scrollArgs(vm, try geom.thisElement(vm, this), args, false);
    return Value.undefined;
}

fn elScrollBy(vm: *Vm, this: Value, args: []const Value) Error!Value {
    try scrollArgs(vm, try geom.thisElement(vm, this), args, true);
    return Value.undefined;
}

fn scrollIntoView(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const n = try geom.thisElement(vm, this);
    const w = bind.world(vm);
    if (!geom.flushLayout(w)) return Value.undefined;
    const b = layout.boxOfNode(n) orelse return Value.undefined;
    var block: []const u8 = "start";
    if (bind.arg(args, 0).isObject()) {
        const v = try args[0].asObject().get(vm, "block");
        if (v.isString()) block = try vm.toStringSlice(v);
    } else if (bind.arg(args, 0).isBool() and !args[0].asBool()) block = "end";
    const p = w.page;
    const place = struct {
        fn f(how: []const u8, top: f32, h: f32, view_top: f32, view_h: f32) ?f32 {
            if (std.mem.eql(u8, how, "center")) return top - (view_h - h) / 2;
            if (std.mem.eql(u8, how, "end")) return top + h - view_h;
            if (std.mem.eql(u8, how, "nearest")) {
                if (top >= view_top and top + h <= view_top + view_h) return null;
                return if (top < view_top) top else top + h - view_h;
            }
            return top;
        }
    }.f;
    var at = n.parent;
    while (at) |a| : (at = a.parent) {
        if (a.kind != .element or geom.isRootElement(a)) break;
        const ab = layout.boxOfNode(a) orelse continue;
        if (!ab.style.clips() or ab.kind == .inline_box) continue;
        const pad = ab.paddingRect();
        const sy = (p.scrolls.get(a) orelse [2]f32{ 0, 0 })[1];
        if (place(block, b.y - pad.y, b.h, sy, pad.h)) |to| scrollTo(w, a, null, to);
    }
    const root = n.doc.documentElement() orelse return Value.undefined;
    if (place(block, b.y, b.h, geom.docScroll(p)[1], p.viewport_h)) |to| scrollTo(w, root, null, to);
    return Value.undefined;
}

fn scrollX(vm: *Vm, _: Value, _: []const Value) Error!Value {
    return bind.num(geom.docScroll(bind.world(vm).page)[0]);
}

fn scrollY(vm: *Vm, _: Value, _: []const Value) Error!Value {
    return bind.num(geom.docScroll(bind.world(vm).page)[1]);
}

fn winScrollTo(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const w = bind.world(vm);
    if (w.page.doc.documentElement()) |root| try scrollArgs(vm, root, args, false);
    return Value.undefined;
}

fn winScrollBy(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const w = bind.world(vm);
    if (w.page.doc.documentElement()) |root| try scrollArgs(vm, root, args, true);
    return Value.undefined;
}

pub fn install(w: *World) Error!void {
    const vm = w.vm;
    const element = classes.proto(w, "Element");
    try bind.accessors(vm, element, &.{
        .{ .name = "scrollWidth", .get = scrollWidth },
        .{ .name = "scrollHeight", .get = scrollHeight },
        .{ .name = "scrollTop", .get = scrollTopGet, .set = scrollTopSet },
        .{ .name = "scrollLeft", .get = scrollLeftGet, .set = scrollLeftSet },
    });
    try bind.methods(vm, element, &.{
        .{ .name = "scrollTo", .arity = 0, .f = elScrollTo },
        .{ .name = "scroll", .arity = 0, .f = elScrollTo },
        .{ .name = "scrollBy", .arity = 0, .f = elScrollBy },
        .{ .name = "scrollIntoView", .arity = 0, .f = scrollIntoView },
    });
    const g = vm.global();
    try bind.accessors(vm, g, &.{
        .{ .name = "scrollX", .get = scrollX },
        .{ .name = "scrollY", .get = scrollY },
        .{ .name = "pageXOffset", .get = scrollX },
        .{ .name = "pageYOffset", .get = scrollY },
    });
    try bind.methods(vm, g, &.{
        .{ .name = "scrollTo", .arity = 0, .f = winScrollTo },
        .{ .name = "scroll", .arity = 0, .f = winScrollTo },
        .{ .name = "scrollBy", .arity = 0, .f = winScrollBy },
    });
}
