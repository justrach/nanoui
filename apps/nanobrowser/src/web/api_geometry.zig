//! What scripts read of layout: anything here flushes style and layout first,
//! and answers zeros when no frame has drawn yet (fonts need a frame's context).
//! Mutations never lay out; a read after them does.
const js = @import("../js/js.zig");
const dom = @import("../dom.zig");
const bind = @import("bind.zig");
const layout = @import("../layout/layout.zig");
const box = @import("../layout/box.zig");
const view = @import("../page_view.zig");
const page_loader = @import("../loader.zig");
const classes = @import("classes.zig");
const display = @import("../paint/display.zig");
const css_transform = @import("../css/transform.zig");
const css_style = @import("../css/style.zig");
const perf = @import("../perf_rules.zig");
const Node = dom.Node;
const Value = js.Value;
const Vm = js.Vm;
const Error = js.Error;
const World = bind.World;

/// Style brought up to date, for `getComputedStyle`.
fn syncStyleViewport(p: anytype) void {
    if (p.viewport_w == 0 and p.viewport_h == 0) {
        const size = p.host.viewport(p.host.ctx);
        if (size[0] > 0 or size[1] > 0) {
            p.viewport_w = size[0];
            p.viewport_h = size[1];
            var vp = p.engine.viewport;
            vp.width = size[0];
            vp.height = size[1];
            p.engine.setViewport(vp);
        }
    }
}

pub fn flushStyle(w: *World) void {
    page_loader.sheetsNow(w.page);
    syncStyleViewport(w.page);
    view.flushStyle(w.page);
}

/// Cone-scoped style flush for `getComputedStyle(n)`.
pub fn flushStyleForNode(w: *World, n: *Node) void {
    page_loader.sheetsNow(w.page);
    syncStyleViewport(w.page);
    view.flushStyleForNode(w.page, n);
}

/// Style and box layout (`p.tree`) up to date. False when there is no context to measure with.
pub fn flushLayout(w: *World) bool {
    const p = w.page;
    if (w.painting) return p.tree != null;
    page_loader.sheetsNow(p);
    const size = p.host.viewport(p.host.ctx);
    const vw = if (p.viewport_w > 0) p.viewport_w else size[0];
    const vh = if (p.viewport_h > 0) p.viewport_h else size[1];
    if (!perf.needsLayoutFlush(p.doc.style_dirty, p.doc.layout_dirty or p.doc.oof_dirty_node != null, p.tree != null, vw == p.viewport_w, vh == p.viewport_h)) return true;
    const c = p.host.uiContext(p.host.ctx) orelse return false;
    view.flushLayoutOnly(p, c, vw, vh);
    return p.tree != null;
}

/// Style, layout and display list (`p.list`) up to date, for hit testing and scrolling.
pub fn flushDisplayList(w: *World) bool {
    const p = w.page;
    if (w.painting) return p.list != null;
    page_loader.sheetsNow(p);
    const size = p.host.viewport(p.host.ctx);
    const vw = if (p.viewport_w > 0) p.viewport_w else size[0];
    const vh = if (p.viewport_h > 0) p.viewport_h else size[1];
    if (perf.needsPrepare(p.doc.style_dirty, p.doc.layout_dirty or p.doc.oof_dirty_node != null, p.list_dirty, p.doc.svg_dirty, p.list != null) or vw != p.viewport_w or vh != p.viewport_h) {
        const c = p.host.uiContext(p.host.ctx) orelse return false;
        view.prepare(p, c, vw, vh);
    }
    if (p.list) |*l| l.resolve(p.origin[0], p.origin[1], p.viewport_w, p.viewport_h);
    return p.list != null;
}

pub fn thisElement(vm: *Vm, this: Value) Error!*Node {
    const n = try bind.thisNode(vm, this);
    if (n.kind != .element) return bind.illegal(vm);
    return n;
}

pub fn isRootElement(n: *const Node) bool {
    return n.doc.documentElement() == n;
}

/// How far `n`'s place in the document is from where the window shows it.
fn scrollOffset(p: anytype, n: *Node) [2]f32 {
    var x: f32 = 0;
    var y: f32 = 0;
    var fixed = false;
    var at: ?*Node = n;
    const any_scrolls = p.scrolls.count() != 0;
    while (at) |a| : (at = a.parent) {
        if (a.kind == .element) {
            if (a.computed) |s| if (s.position == .fixed) {
                fixed = true;
                break;
            };
        }
        if (any_scrolls and a != n) if (p.scrolls.get(a)) |s| if (a != p.doc.node) {
            x += s[0];
            y += s[1];
        };
    }
    if (!fixed) {
        const s = docScroll(p);
        x += s[0];
        y += s[1];
    }
    return .{ x, y };
}

pub fn docScroll(p: anytype) [2]f32 {
    if (!p.list_dirty) if (p.list) |l| if (l.clips.len > 1) return .{ l.clips[1].scroll_x, l.clips[1].scroll_y };
    if (p.scrolls.count() == 0) return .{ 0, 0 };
    return p.scrolls.get(p.doc.node) orelse .{ 0, 0 };
}

pub fn nodeDefinitelyHasNoBox(w: *World, n: *Node) bool {
    if (!@import("mutate.zig").isConnected(n)) return true;
    const e = &w.page.engine;
    if (e.containers.count() != 0) return false;
    flushStyleForNode(w, n);
    if (n.computed) |st| {
        if (st.display == .none or st.display == .contents) return true;
    } else return true;
    var at = n.parent;
    while (at) |p| : (at = p.parent) {
        if (p.kind == .document) break;
        if (p.kind == .element) {
            const pst = p.computed orelse return true;
            if (pst.display == .none) return true;
        }
    }
    return false;
}

fn clientRect(w: *World, n: *Node) ?box.Rect {
    if (nodeDefinitelyHasNoBox(w, n) or !flushLayout(w)) return null;
    if (layout.boxOfNode(n) == null) return null;
    return placedRect(w.page, n);
}

/// Where `n`'s box is in the window as things stand, laid out or not. It has a box.
/// Fuses ancestor transform accumulation and scroll offset in one ancestor walk.
pub fn placedRect(p: anytype, n: *Node) box.Rect {
    const b0 = layout.boxOfNode(n).?;
    var r = b0.borderRect();
    var ox: f32 = 0;
    var oy: f32 = 0;
    var fixed = false;
    const any_scrolls = p.scrolls.count() != 0;
    var at: ?*Node = n;
    while (at) |a| : (at = a.parent) {
        if (!fixed and a.kind == .element) {
            if (a.computed) |s| if (s.position == .fixed) {
                fixed = true;
            };
        }
        if (!fixed and any_scrolls and a != n) {
            if (p.scrolls.get(a)) |s| if (a != p.doc.node) {
                ox += s[0];
                oy += s[1];
            };
        }
        if (a.kind != .element) continue;
        const s = a.computed orelse continue;
        if (!s.hasTransform()) continue;
        const b = layout.boxOfNode(a) orelse continue;
        if (b.kind == .inline_box) continue;
        const m = css_transform.of(s, b.w, b.h) orelse continue;
        const whole = css_style.fx.Mat.translate(b.x, b.y).times(m).times(css_style.fx.Mat.translate(-b.x, -b.y));
        r = display.boundsOf(whole, r);
    }
    if (!fixed) {
        const ds = docScroll(p);
        ox += ds[0];
        oy += ds[1];
    }
    r.x -= ox;
    r.y -= oy;
    return r;
}

fn makeRect(vm: *Vm, r: box.Rect) Error!Value {
    const w = bind.world(vm);
    if (w.rect_shape) |rs| if (w.rect_epoch == vm.proto_epoch) {
        const o = try js.allocObjectWithShape(vm, rs, .object);
        o.slots[0] = .fromNumber(r.x);
        o.slots[1] = .fromNumber(r.y);
        o.slots[2] = .fromNumber(r.w);
        o.slots[3] = .fromNumber(r.h);
        return o.value();
    };
    const args = [_]Value{ .fromNumber(r.x), .fromNumber(r.y), .fromNumber(r.w), .fromNumber(r.h) };
    const res = try vm.call(w.h.makeRect, Value.undefined, &args);
    if (res.isObject()) {
        const ro = res.asObject();
        if (ro.class == .object and !ro.shape.is_dict and ro.shape.count == 4 and ro.slot_cap >= 4) {
            w.rect_shape = ro.shape;
            w.rect_epoch = vm.proto_epoch;
        }
    }
    return res;
}

pub fn elemBoundingRect(vm: *Vm, this: Value) Error!Value {
    return makeRect(vm, clientRect(bind.world(vm), try thisElement(vm, this)) orelse .{});
}

fn getBoundingClientRect(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return elemBoundingRect(vm, this);
}

fn getClientRects(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const w = bind.world(vm);
    const arr = try vm.newArray(&.{});
    if (nodeDefinitelyHasNoBox(w, n) or !flushLayout(w)) return arr.value();
    const b = layout.boxOfNode(n) orelse return arr.value();
    const o = scrollOffset(w.page, n);
    if (b.frags.len > 0) {
        for (b.frags, 0..) |f, i| {
            try arr.setIdx(vm, @intCast(i), try makeRect(vm, .{ .x = f.x - o[0], .y = f.y - o[1], .w = f.w, .h = f.h }));
        }
    } else {
        try arr.setIdx(vm, 0, try makeRect(vm, .{ .x = b.x - o[0], .y = b.y - o[1], .w = b.w, .h = b.h }));
    }
    return arr.value();
}

fn boxFor(w: *World, n: *Node) ?*box.Box {
    if (nodeDefinitelyHasNoBox(w, n) or !flushLayout(w)) return null;
    return layout.boxOfNode(n);
}

/// The clip of an element that has one: its scrolling place in the display list.
pub fn clipOf(p: anytype, n: *Node) ?u32 {
    const l = if (p.list) |*x| x else return null;
    if (isRootElement(n)) return if (l.clips.len > 1) 1 else null;
    for (l.clips, 0..) |c, i| {
        if (i > 1 and c.node == n) return @intCast(i);
    }
    return null;
}

fn clientWidth(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const w = bind.world(vm);
    if (isRootElement(n)) {
        if (w.page.viewport_w > 0) return bind.num(w.page.viewport_w);
        _ = flushLayout(w);
        return bind.num(w.page.viewport_w);
    }
    const b = boxFor(w, n) orelse return Value.fromInt(0);
    if (b.kind == .inline_box) return Value.fromInt(0);
    return bind.num(b.paddingRect().w);
}

fn clientHeight(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const w = bind.world(vm);
    if (isRootElement(n)) {
        if (w.page.viewport_h > 0) return bind.num(w.page.viewport_h);
        _ = flushLayout(w);
        return bind.num(w.page.viewport_h);
    }
    const b = boxFor(w, n) orelse return Value.fromInt(0);
    if (b.kind == .inline_box) return Value.fromInt(0);
    return bind.num(b.paddingRect().h);
}

fn clientLeft(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const b = boxFor(bind.world(vm), try thisElement(vm, this)) orelse return Value.fromInt(0);
    return bind.num(b.border.left);
}

fn clientTop(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const b = boxFor(bind.world(vm), try thisElement(vm, this)) orelse return Value.fromInt(0);
    return bind.num(b.border.top);
}

fn offsetWidth(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const b = boxFor(bind.world(vm), try thisElement(vm, this)) orelse return Value.fromInt(0);
    return bind.num(@round(b.w));
}

fn offsetHeight(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const b = boxFor(bind.world(vm), try thisElement(vm, this)) orelse return Value.fromInt(0);
    return bind.num(@round(b.h));
}

/// The box offsets count from: a static `<body>` counts from the page, as browsers do.
fn offsetOrigin(n: *Node) ?*box.Box {
    const o = layout.offsetParent(n) orelse return null;
    const b = layout.boxOfNode(o) orelse return null;
    if (o.isTag("body") and b.style.position == .static) return null;
    return b;
}

fn offsetLeft(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const b = boxFor(bind.world(vm), n) orelse return Value.fromInt(0);
    var x = b.x;
    if (offsetOrigin(n)) |pb| x -= pb.x + pb.border.left;
    return bind.num(@round(x));
}

fn offsetTop(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const b = boxFor(bind.world(vm), n) orelse return Value.fromInt(0);
    var y = b.y;
    if (offsetOrigin(n)) |pb| y -= pb.y + pb.border.top;
    return bind.num(@round(y));
}

fn offsetParent(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const n = try thisElement(vm, this);
    const w = bind.world(vm);
    if (nodeDefinitelyHasNoBox(w, n) or !flushLayout(w)) return Value.null;
    return bind.wrap(vm, layout.offsetParent(n));
}

fn elementFromPoint(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const w = bind.world(vm);
    if (!flushDisplayList(w)) return Value.null;
    const p = w.page;
    const x: f32 = @floatCast(try vm.toNumber(bind.arg(args, 0)));
    const y: f32 = @floatCast(try vm.toNumber(bind.arg(args, 1)));
    if (x < 0 or y < 0 or x > p.viewport_w or y > p.viewport_h) return Value.null;
    const l = if (p.list) |*a| a else return Value.null;
    var n = l.hit(x + p.origin[0], y + p.origin[1]) orelse return bind.wrap(vm, p.doc.documentElement());
    while (n.kind != .element) n = n.parent orelse return Value.null;
    return bind.wrap(vm, n);
}

// The window's own geometry.

fn innerWidth(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const p = bind.world(vm).page;
    return bind.num(if (p.viewport_w > 0) p.viewport_w else p.host.viewport(p.host.ctx)[0]);
}

fn innerHeight(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const p = bind.world(vm).page;
    return bind.num(if (p.viewport_h > 0) p.viewport_h else p.host.viewport(p.host.ctx)[1]);
}

fn devicePixelRatio(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const p = bind.world(vm).page;
    const c = p.host.uiContext(p.host.ctx) orelse return Value.fromInt(1);
    return bind.num(c.scale);
}

pub fn install(w: *World) Error!void {
    const vm = w.vm;
    const element = classes.proto(w, "Element");
    try bind.accessors(vm, element, &.{
        .{ .name = "clientWidth", .get = clientWidth },
        .{ .name = "clientHeight", .get = clientHeight },
        .{ .name = "clientLeft", .get = clientLeft },
        .{ .name = "clientTop", .get = clientTop },
    });
    try bind.methods(vm, element, &.{
        .{ .name = "getBoundingClientRect", .arity = 0, .f = getBoundingClientRect, .intr = .dom_get_bounding_client_rect },
        .{ .name = "getClientRects", .arity = 0, .f = getClientRects },
    });
    try bind.accessors(vm, w.protos.html, &.{
        .{ .name = "offsetWidth", .get = offsetWidth },
        .{ .name = "offsetHeight", .get = offsetHeight },
        .{ .name = "offsetLeft", .get = offsetLeft },
        .{ .name = "offsetTop", .get = offsetTop },
        .{ .name = "offsetParent", .get = offsetParent },
    });
    try classes.proto(w, "Document").defineMethod(vm, "elementFromPoint", 2, elementFromPoint);
    const g = vm.global();
    try bind.accessors(vm, g, &.{
        .{ .name = "innerWidth", .get = innerWidth },
        .{ .name = "innerHeight", .get = innerHeight },
        .{ .name = "outerWidth", .get = innerWidth },
        .{ .name = "outerHeight", .get = innerHeight },
        .{ .name = "devicePixelRatio", .get = devicePixelRatio },
    });
    try @import("api_scroll.zig").install(w);
}
