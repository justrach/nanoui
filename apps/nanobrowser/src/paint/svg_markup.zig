//! An inline `<svg>` as markup nanoui's rasterizer draws on its own: every
//! element's cascaded paint written out as attributes, `<defs>` and the targets
//! of `use`, `fill`, `clip-path` and `mask` from elsewhere in the document
//! brought along, and what the rasterizer has no use for left behind. Made
//! again when what it's made of changes; a change that comes out the same keeps
//! the same key, so its pixels are kept too.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const dom = @import("../dom.zig");
const css = @import("../css/style.zig");
const cascade = @import("../css/cascade.zig");
const layout = @import("../layout/layout.zig");
const perf = @import("../perf_rules.zig");
const Page = @import("../page.zig").Page;
const Node = dom.Node;
const Style = css.Style;
const Allocator = std.mem.Allocator;

const max_depth = 96;

var empty_ext_ids: [0][]u8 = .{};

const Entry = struct {
    bytes: []u8,
    key: []u8,
    ext_ids: [][]u8 = &empty_ext_ids,
    sig: u64 = 0,
    sub_ver: u32 = 0,
    w: f32 = -1,
    h: f32 = -1,
    sig_valid: bool = false,
};

fn freeExtIds(gpa: Allocator, ids: [][]u8) void {
    if (ids.len == 0) return;
    for (ids) |id| gpa.free(id);
    gpa.free(ids);
}

/// What each drawn `<svg>` was last made into. A node's `image` and `image_key`
/// point here.
pub const Cache = struct {
    map: std.AutoHashMapUnmanaged(*Node, Entry) = .empty,
    /// The outermost `<svg>`s of the document, as of `roots_of`.
    roots: std.ArrayList(*Node) = .empty,
    scratch: ?std.heap.ArenaAllocator = null,
    roots_of: u32 = 0,
    roots_known: bool = false,

    pub fn deinit(c: *Cache, gpa: Allocator) void {
        var it = c.map.valueIterator();
        while (it.next()) |e| {
            gpa.free(e.bytes);
            gpa.free(e.key);
            freeExtIds(gpa, e.ext_ids);
        }
        c.map.deinit(gpa);
        c.roots.deinit(gpa);
        if (c.scratch) |*s| s.deinit();
    }
};

/// Brings every `<svg>` that has a box up to date. Style and layout are.
/// Returns true if any `<svg>` transitioned between empty and non-empty image.
pub fn refresh(p: *Page, c_ui: ?*ui.Context) bool {
    p.doc.svg_dirty = false;
    // Every rebuild of the list comes here: walk the document only when it changed.
    const c = &p.svgs;
    if (!c.roots_known or c.roots_of != p.doc.svg_roots_generation) {
        c.roots.clearRetainingCapacity();
        const svg_bit = perf.attrBit("svg");
        var at = p.doc.node.first_child;
        while (at) |n| {
            if (n.kind == .element and n.ns == .svg and n.isTag("svg")) {
                c.roots.append(p.gpa, n) catch {};
                at = n.nextSkippingChildren(p.doc.node);
            } else if (n.kind == .element and (n.subtree_tag_bloom & svg_bit) == 0) {
                at = n.nextSkippingChildren(p.doc.node);
            } else at = n.nextInTree(p.doc.node);
        }
        c.roots_of = p.doc.svg_roots_generation;
        c.roots_known = true;
    }
    var empty_flip = false;
    for (c.roots.items) |n| if (one(p, c_ui, n)) {
        empty_flip = true;
    };
    return empty_flip;
}

fn one(p: *Page, c_ui: ?*ui.Context, root: *Node) bool {
    const st = root.computed orelse return false;
    if (st.display == .none) return false;
    const b = layout.boxOfNode(root) orelse return false;
    const rect = b.contentRect();
    if (rect.w <= 0 or rect.h <= 0) return false;
    const was_empty = root.image.len == 0;
    const existing = p.svgs.map.getPtr(root);
    if (existing) |e| {
        if (e.ext_ids.len == 0 and e.sub_ver == root.svg_sub_ver and e.w == rect.w and e.h == rect.h and root.image.ptr == e.bytes.ptr) return false;
        if (e.sig_valid and e.ext_ids.len > 0 and e.sub_ver == root.svg_sub_ver and e.w == rect.w and e.h == rect.h and root.image.ptr == e.bytes.ptr) {
            const pre_sig = styleSignature(p, root, rect.w, rect.h, e.ext_ids);
            if (pre_sig == e.sig) return false;
        }
    }
    const a = blk: {
        if (p.svgs.scratch) |*s| break :blk s;
        p.svgs.scratch = std.heap.ArenaAllocator.init(p.gpa);
        break :blk &p.svgs.scratch.?;
    };
    defer _ = a.reset(.retain_capacity);
    var w: Writer = .{ .a = a.allocator(), .engine = &p.engine, .doc = p.doc, .page = p };
    w.out.ensureTotalCapacity(w.a, if (existing) |e| e.bytes.len + 64 else 512) catch {};
    const text = w.document(root, rect.w, rect.h) catch return false;
    var ext_valid = true;
    const ext_ids = collectExtIds(p.gpa, &w) catch blk: {
        ext_valid = false;
        break :blk &empty_ext_ids;
    };
    const need_sig = ext_valid and ext_ids.len > 0;
    const final_sig = if (need_sig) styleSignature(p, root, rect.w, rect.h, ext_ids) else 0;
    store(p, c_ui, root, text, final_sig, need_sig, rect.w, rect.h, ext_ids);
    return was_empty != (root.image.len == 0);
}

fn collectExtIds(gpa: Allocator, w: *const Writer) Allocator.Error![][]u8 {
    if (w.ext_wanted.items.len == 0) return &empty_ext_ids;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var uniq: std.ArrayList([]const u8) = .empty;
    for (w.ext_wanted.items) |id| {
        if (seen.contains(id)) continue;
        try seen.put(w.a, id, {});
        try uniq.append(w.a, id);
    }
    if (uniq.items.len == 0) return &empty_ext_ids;
    const out = try gpa.alloc([]u8, uniq.items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (uniq.items, 0..) |id, idx| {
        out[idx] = try gpa.dupe(u8, id);
        built = idx + 1;
    }
    return out;
}

fn store(p: *Page, c_ui: ?*ui.Context, root: *Node, text: []const u8, sig: u64, sig_valid: bool, bw: f32, bh: f32, ext_ids: [][]u8) void {
    const gop = p.svgs.map.getOrPut(p.gpa, root) catch {
        freeExtIds(p.gpa, ext_ids);
        return;
    };
    if (gop.found_existing and std.mem.eql(u8, gop.value_ptr.bytes, text)) {
        freeExtIds(p.gpa, gop.value_ptr.ext_ids);
        gop.value_ptr.ext_ids = ext_ids;
        gop.value_ptr.sig = sig;
        gop.value_ptr.sig_valid = sig_valid;
        gop.value_ptr.sub_ver = root.svg_sub_ver;
        gop.value_ptr.w = bw;
        gop.value_ptr.h = bh;
        root.image = gop.value_ptr.bytes;
        root.image_key = gop.value_ptr.key;
        return;
    }
    const bytes = p.gpa.dupe(u8, text) catch {
        freeExtIds(p.gpa, ext_ids);
        if (!gop.found_existing) _ = p.svgs.map.remove(root);
        return;
    };
    const key = std.fmt.allocPrint(p.gpa, "svg:{x}", .{std.hash.Wyhash.hash(0, text)}) catch {
        p.gpa.free(bytes);
        freeExtIds(p.gpa, ext_ids);
        if (!gop.found_existing) _ = p.svgs.map.remove(root);
        return;
    };
    if (gop.found_existing) {
        if (c_ui) |ctx| if (!std.mem.eql(u8, gop.value_ptr.key, key)) ctx.text.images.evictSvgKey(gop.value_ptr.key);
        p.gpa.free(gop.value_ptr.bytes);
        p.gpa.free(gop.value_ptr.key);
        freeExtIds(p.gpa, gop.value_ptr.ext_ids);
    }
    gop.value_ptr.* = .{
        .bytes = bytes,
        .key = key,
        .ext_ids = ext_ids,
        .sig = sig,
        .sub_ver = root.svg_sub_ver,
        .w = bw,
        .h = bh,
        .sig_valid = sig_valid,
    };
    root.image = bytes;
    root.image_key = key;
}

fn hashStyleTree(hash: *std.hash.Wyhash, root: *Node) void {
    var at: ?*Node = root;
    while (at) |n| : (at = n.nextInTree(root)) {
        if (n.kind != .element) continue;
        const c: usize = if (n.computed) |s| @intFromPtr(s) else 0;
        hash.update(std.mem.asBytes(&c));
        // A paint-only restyle writes over the style where it is, so its address
        // says nothing of what it now holds.
        if (n.computed) |s| {
            hash.update(std.mem.asBytes(&s.display));
            hash.update(std.mem.asBytes(&s.visibility));
            hash.update(std.mem.asBytes(&s.opacity));
            hash.update(std.mem.asBytes(&s.color));
            hash.update(std.mem.asBytes(&s.svg));
        }
    }
}

/// What the markup depends on when external `<use>`/`url(#id)` targets exist:
/// computed styles and those target subtrees (`svg_sub_ver` already matched).
fn styleSignature(p: *Page, root: *Node, w: f32, h: f32, ext_ids: []const []u8) u64 {
    var hash = std.hash.Wyhash.init(0x5f6);
    hash.update(std.mem.asBytes(&[2]f32{ w, h }));
    hashStyleTree(&hash, root);
    if (ext_ids.len > 0) {
        hash.update(std.mem.asBytes(&p.engine.generation));
        for (ext_ids) |id| {
            const target = p.doc.getElementById(id);
            const t_ptr: usize = if (target) |t| @intFromPtr(t) else 0;
            hash.update(std.mem.asBytes(&t_ptr));
            if (target) |t| {
                var anc: ?*Node = t;
                var enc_ver: u32 = 0;
                while (anc) |x| : (anc = x.parent) {
                    if (x.kind == .element and x.ns == .svg and x.isTag("svg")) {
                        enc_ver = x.svg_sub_ver;
                        break;
                    }
                }
                hash.update(std.mem.asBytes(&enc_ver));
                hashStyleTree(&hash, t);
            }
        }
    }
    return hash.final();
}

const Writer = struct {
    a: Allocator,
    engine: *cascade.Engine,
    doc: *dom.Document,
    page: *Page,
    out: std.ArrayList(u8) = .empty,
    /// Elements already written, and ids asked for that may not be.
    written: std.StringHashMapUnmanaged(void) = .empty,
    wanted: std.ArrayList([]const u8) = .empty,
    ext_wanted: std.ArrayList([]const u8) = .empty,
    memo: cascade.DetachedMemo = .empty,
    budget: u32 = 200_000,
    used_external_refs: bool = false,

    fn put(w: *Writer, s: []const u8) !void {
        try w.out.appendSlice(w.a, s);
    }

    fn print(w: *Writer, comptime f: []const u8, args: anytype) !void {
        try w.out.print(w.a, f, args);
    }

    fn document(w: *Writer, root: *Node, bw: f32, bh: f32) ![]const u8 {
        const st = root.computed.?;
        try w.put("<svg");
        if (root.attr("viewBox")) |v| {
            try w.attr("viewBox", v);
        } else {
            // No viewBox: a user unit is a CSS pixel, whatever the box's size.
            try w.print(" viewBox=\"0 0 {d} {d}\"", .{ bw, bh });
        }
        if (root.attr("preserveAspectRatio")) |v| try w.attr("preserveAspectRatio", v);
        try w.put(" color=\"");
        try w.appendHex(st.color);
        try w.put("\"");
        try w.paints(&st.svg, null, st.color);
        if (st.svg.clip_path.len > 0) try w.reference(" clip-path", st.svg.clip_path);
        if (st.svg.mask.len > 0) try w.reference(" mask", st.svg.mask);
        try w.put(">");
        if (root.attr("id")) |id| try w.written.put(w.a, id, {});
        try w.kids(root, st, 0);
        // What was asked for that isn't in here, or wasn't drawn where it is.
        var i: usize = 0;
        var opened = false;
        while (i < w.wanted.items.len) : (i += 1) {
            const id = w.wanted.items[i];
            if (w.written.contains(id)) continue;
            try w.ext_wanted.append(w.a, id);
            w.used_external_refs = true;
            const target = w.doc.getElementById(id) orelse continue;
            if (!isSvgThing(target)) continue;
            if (!opened) try w.put("<defs>");
            opened = true;
            const parent = target.parent;
            const up = if (parent != null and parent.?.kind == .element) w.styleOf(parent.?) else null;
            try w.element(target, up, 0, true);
        }
        if (opened) try w.put("</defs>");
        try w.put("</svg>");
        return w.out.items;
    }

    fn isSvgThing(n: *const Node) bool {
        return n.kind == .element and n.ns == .svg;
    }

    fn styleOf(w: *Writer, n: *Node) ?*const Style {
        return w.engine.styleAnyway(n, &w.memo, w.a) catch null;
    }

    fn kids(w: *Writer, n: *Node, st: *const Style, depth: u32) anyerror!void {
        var k = n.first_child;
        while (k) |x| : (k = x.next) if (x.kind == .element) try w.element(x, st, depth + 1, false);
    }

    /// One element and what's in it. `inherits`: what its parent gives it, which
    /// it needn't say again. `wanted`: named from elsewhere, drawn though hidden.
    fn element(w: *Writer, n: *Node, inherits: ?*const Style, depth: u32, wanted: bool) anyerror!void {
        if (depth > max_depth or w.budget == 0) return;
        if (n.ns != .svg or !isDrawnTag(n.tag)) return;
        w.budget -= 1;
        const st = w.styleOf(n) orelse return;
        const holds_defs = isDefinition(n.tag);
        if (st.display == .none and !holds_defs and !wanted) return;
        if (n.attr("id")) |id| try w.written.put(w.a, id, {});
        try w.out.ensureUnusedCapacity(w.a, n.tag.len + 2);
        w.out.appendAssumeCapacity('<');
        w.out.appendSliceAssumeCapacity(n.tag);
        for (n.attrs.items) |a| if (isGeometry(a.name)) {
            if (std.mem.eql(u8, a.name, "transform") and st.svg.transform.len > 0) continue;
            try w.attr(a.name, a.value);
            if (isHref(a.name) and a.value.len > 1 and a.value[0] == '#') try w.wanted.append(w.a, a.value[1..]);
        };
        if (st.svg.transform.len > 0) try w.attr("transform", st.svg.transform);
        try w.own(n, st, inherits);
        if (n.first_child == null) return w.put("/>");
        try w.put(">");
        try w.kids(n, st, depth);
        try w.out.ensureUnusedCapacity(w.a, n.tag.len + 3);
        w.out.appendSliceAssumeCapacity("</");
        w.out.appendSliceAssumeCapacity(n.tag);
        w.out.appendAssumeCapacity('>');
    }

    /// What differs from what it inherits, and what never inherits.
    fn own(w: *Writer, n: *Node, st: *const Style, up: ?*const Style) !void {
        if (up == null or !sameColor(up.?.color, st.color)) {
            try w.put(" color=\"");
            try w.appendHex(st.color);
            try w.put("\"");
        }
        if (st.opacity < 1) try w.print(" opacity=\"{d}\"", .{st.opacity});
        if (up != null and up.?.visibility != st.visibility) {
            try w.put(" visibility=\"");
            try w.put(@tagName(st.visibility));
            try w.put("\"");
        }
        if (st.svg.clip_path.len > 0) try w.reference(" clip-path", st.svg.clip_path);
        if (st.svg.mask.len > 0) try w.reference(" mask", st.svg.mask);
        try w.paints(&st.svg, if (up) |u| &u.svg else null, st.color);
        if (std.mem.eql(u8, n.tag, "stop")) {
            const c = if (st.svg.stop_color.kind == .current) st.color else st.svg.stop_color.color;
            try w.put(" stop-color=\"");
            try w.appendHex(c);
            try w.put("\"");
            if (st.svg.stop_opacity < 1) try w.print(" stop-opacity=\"{d}\"", .{st.svg.stop_opacity});
        }
        if (std.mem.eql(u8, n.tag, "mask")) if (n.attr("style")) |css_text| {
            if (std.mem.indexOf(u8, css_text, "mask-type:alpha") != null or std.mem.indexOf(u8, css_text, "mask-type: alpha") != null) try w.put(" mask-type=\"alpha\"");
        };
    }

    fn reference(w: *Writer, name: []const u8, id: []const u8) !void {
        try w.put(name);
        try w.put("=\"url(#");
        try w.put(id);
        try w.put(")\"");
        try w.wanted.append(w.a, id);
    }

    /// `up`: the parent's, whose values need no saying; null: SVG's initial ones.
    fn paints(w: *Writer, s: *const css.Svg, up: ?*const css.Svg, color: css.Color) !void {
        _ = color;
        const init: css.Svg = .{};
        const base = up orelse &init;
        if (!samePaint(s.fill, base.fill)) try w.paint("fill", s.fill);
        if (!samePaint(s.stroke, base.stroke)) try w.paint("stroke", s.stroke);
        if (s.stroke_width != base.stroke_width) try w.print(" stroke-width=\"{d}\"", .{s.stroke_width});
        if (s.fill_opacity != base.fill_opacity) try w.print(" fill-opacity=\"{d}\"", .{s.fill_opacity});
        if (s.stroke_opacity != base.stroke_opacity) try w.print(" stroke-opacity=\"{d}\"", .{s.stroke_opacity});
        if (s.fill_evenodd != base.fill_evenodd) try w.put(if (s.fill_evenodd) " fill-rule=\"evenodd\"" else " fill-rule=\"nonzero\"");
        if (s.clip_evenodd != base.clip_evenodd) try w.put(if (s.clip_evenodd) " clip-rule=\"evenodd\"" else " clip-rule=\"nonzero\"");
        if (s.cap != base.cap) {
            try w.put(" stroke-linecap=\"");
            try w.put(@tagName(s.cap));
            try w.put("\"");
        }
        if (s.join != base.join) {
            try w.put(" stroke-linejoin=\"");
            try w.put(@tagName(s.join));
            try w.put("\"");
        }
        if (s.miter_limit != base.miter_limit) try w.print(" stroke-miterlimit=\"{d}\"", .{s.miter_limit});
        if (s.dash_offset != base.dash_offset) try w.print(" stroke-dashoffset=\"{d}\"", .{s.dash_offset});
        if (!std.mem.eql(f32, s.dash, base.dash)) {
            try w.put(" stroke-dasharray=\"");
            if (s.dash.len == 0) try w.put("none");
            for (s.dash, 0..) |d, i| try w.print("{s}{d}", .{ if (i > 0) " " else "", d });
            try w.put("\"");
        }
        if (s.stroke_first != base.stroke_first) try w.put(if (s.stroke_first) " paint-order=\"stroke\"" else " paint-order=\"normal\"");
        if (s.non_scaling_stroke) try w.put(" vector-effect=\"non-scaling-stroke\"");
    }

    fn paint(w: *Writer, name: []const u8, p: css.SvgPaint) !void {
        try w.put(" ");
        try w.put(name);
        try w.put("=\"");
        switch (p.kind) {
            .none => try w.put("none\""),
            .current => try w.put("currentColor\""),
            .color => {
                try w.appendHex(p.color);
                try w.put("\"");
            },
            .url => {
                try w.wanted.append(w.a, p.url);
                try w.put("url(#");
                try w.put(p.url);
                try w.put(")");
                if (p.url_fallback) |c| {
                    try w.put(" ");
                    try w.appendHex(c);
                }
                try w.put("\"");
            },
        }
    }

    fn appendHex(w: *Writer, c: css.Color) !void {
        const hex = "0123456789abcdef";
        const b = struct {
            fn f(v: f32) u8 {
                return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
            }
        }.f;
        const ch = [4]u8{ b(c.r), b(c.g), b(c.b), b(c.a) };
        var buf: [9]u8 = undefined;
        buf[0] = '#';
        for (ch, 0..) |v, i| {
            buf[1 + i * 2] = hex[v >> 4];
            buf[2 + i * 2] = hex[v & 15];
        }
        try w.put(&buf);
    }

    fn attr(w: *Writer, name: []const u8, value: []const u8) !void {
        try w.out.ensureUnusedCapacity(w.a, name.len + value.len + 4);
        w.out.appendAssumeCapacity(' ');
        w.out.appendSliceAssumeCapacity(name);
        w.out.appendSliceAssumeCapacity("=\"");
        var pos: usize = 0;
        while (std.mem.indexOfAnyPos(u8, value, pos, "\"<")) |hit| {
            try w.out.appendSlice(w.a, value[pos..hit]);
            try w.out.appendSlice(w.a, if (value[hit] == '"') "&quot;" else "&lt;");
            pos = hit + 1;
        }
        try w.out.appendSlice(w.a, value[pos..]);
        try w.out.append(w.a, '"');
    }
};

fn sameColor(a: css.Color, b: css.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn samePaint(a: css.SvgPaint, b: css.SvgPaint) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .none, .current => true,
        .color => sameColor(a.color, b.color),
        .url => std.mem.eql(u8, a.url, b.url),
    };
}

const drawn_tags = std.StaticStringMap(void).initComptime(.{
    .{ "svg", {} },      .{ "g", {} },        .{ "a", {} },              .{ "switch", {} },
    .{ "defs", {} },     .{ "symbol", {} },   .{ "use", {} },            .{ "path", {} },
    .{ "rect", {} },     .{ "circle", {} },   .{ "ellipse", {} },        .{ "line", {} },
    .{ "polyline", {} }, .{ "polygon", {} },  .{ "linearGradient", {} }, .{ "radialGradient", {} },
    .{ "stop", {} },     .{ "clipPath", {} }, .{ "mask", {} },
});

const def_tags = std.StaticStringMap(void).initComptime(.{
    .{ "defs", {} }, .{ "symbol", {} },   .{ "linearGradient", {} }, .{ "radialGradient", {} },
    .{ "stop", {} }, .{ "clipPath", {} }, .{ "mask", {} },
});

const geometry_attrs = std.StaticStringMap(void).initComptime(.{
    .{ "id", {} },                  .{ "d", {} },                .{ "x", {} },                 .{ "y", {} },
    .{ "x1", {} },                  .{ "y1", {} },               .{ "x2", {} },                .{ "y2", {} },
    .{ "cx", {} },                  .{ "cy", {} },               .{ "r", {} },                 .{ "rx", {} },
    .{ "ry", {} },                  .{ "fx", {} },               .{ "fy", {} },                .{ "fr", {} },
    .{ "width", {} },               .{ "height", {} },           .{ "points", {} },            .{ "viewBox", {} },
    .{ "preserveAspectRatio", {} }, .{ "transform", {} },        .{ "href", {} },              .{ "xlink:href", {} },
    .{ "offset", {} },              .{ "gradientUnits", {} },    .{ "gradientTransform", {} }, .{ "spreadMethod", {} },
    .{ "clipPathUnits", {} },       .{ "maskUnits", {} },        .{ "maskContentUnits", {} },  .{ "overflow", {} },
    .{ "systemLanguage", {} },      .{ "requiredFeatures", {} },
});

fn isDrawnTag(tag: []const u8) bool {
    return drawn_tags.has(tag);
}

/// Drawn where they're named, whatever `display` says of them.
fn isDefinition(tag: []const u8) bool {
    return def_tags.has(tag);
}

fn isHref(name: []const u8) bool {
    return std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "xlink:href");
}

fn isGeometry(name: []const u8) bool {
    return geometry_attrs.has(name);
}
