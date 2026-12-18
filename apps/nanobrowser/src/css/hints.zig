//! Presentational hints: the old HTML attributes that act as style
//! (`<td bgcolor>`, `<table width>`, `<font color>`). They sit between the UA
//! sheet and author rules. Old pages, Hacker News among them, are built on these.
const std = @import("std");
const dom = @import("../dom.zig");
const style = @import("style.zig");
const values = @import("values.zig");
const colors = @import("colors.zig");
const properties = @import("properties.zig");
const parser = @import("parser.zig");
const prop = @import("prop.zig");
const perf = @import("../perf_rules.zig");

const Node = dom.Node;

inline fn hintAttr(node: *const Node, comptime name: []const u8) ?[]const u8 {
    if ((node.attr_filter & comptime perf.attrBit(name)) == 0) return null;
    return node.attr(name);
}

inline fn hasHintAttr(node: *const Node, comptime name: []const u8) bool {
    return (node.attr_filter & comptime perf.attrBit(name)) != 0 and node.hasAttr(name);
}
const Style = style.Style;
const Len = style.Len;
const Color = style.Color;

/// A dimension attribute: `100`, `100px`, `50%`.
fn dimension(raw: []const u8) ?Len {
    const s = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (s.len == 0) return null;
    var e: usize = 0;
    while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '.')) : (e += 1) {}
    if (e == 0) return null;
    const v = std.fmt.parseFloat(f32, s[0..e]) catch return null;
    if (e < s.len and s[e] == '%') return .{ .pct = v };
    return Len.of(v);
}

/// The legacy color parser: names and `#rgb`, and bare hex digits.
fn legacyColor(ctx: *const values.Ctx, raw: []const u8) ?Color {
    const s = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "transparent")) return null;
    if (s[0] == '#') return colors.parseHex(s[1..]) orelse hexish(s[1..]);
    const tok = [_]values.Token{.{ .kind = .ident, .text = s }};
    if (colors.of(ctx, &tok)) |c| return c;
    return hexish(s);
}

/// Anything else, read digit by digit in the attribute's long-standing way.
fn hexish(s: []const u8) ?Color {
    if (s.len == 3 or s.len == 6) if (colors.parseHex(s)) |c| return c;
    var buf: [12]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (n >= buf.len) break;
        buf[n] = if (std.ascii.isHex(c)) c else '0';
        n += 1;
    }
    if (n == 0) return null;
    while (n % 3 != 0) : (n += 1) buf[n] = '0';
    const third = n / 3;
    const pick = struct {
        fn at(b: []const u8) f32 {
            const hi = std.fmt.charToDigit(b[0], 16) catch 0;
            const lo = if (b.len > 1) std.fmt.charToDigit(b[1], 16) catch 0 else 0;
            return @as(f32, @floatFromInt(hi * 16 + lo)) / 255;
        }
    };
    return .{ .r = pick.at(buf[0..third]), .g = pick.at(buf[third .. 2 * third]), .b = pick.at(buf[2 * third .. n]) };
}

fn eqCi(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn alignText(s: *Style, v: []const u8) void {
    s.center_children = false;
    if (eqCi(v, "left")) s.text_align = .left;
    if (eqCi(v, "right")) s.text_align = .right;
    if (eqCi(v, "center") or eqCi(v, "middle")) {
        s.text_align = .center;
        s.center_children = true;
    }
    if (eqCi(v, "justify")) s.text_align = .justify;
}

fn fontSizeAttr(raw: []const u8) ?f32 {
    const t = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (t.len == 0) return null;
    const sizes = [_]f32{ 10, 13, 16, 18, 24, 32, 48 };
    var rel: i32 = 0;
    var d = t;
    if (t[0] == '+') {
        rel = 1;
        d = t[1..];
    } else if (t[0] == '-') {
        rel = -1;
        d = t[1..];
    }
    const n = std.fmt.parseInt(i32, d, 10) catch return null;
    const idx = if (rel == 0) n else 3 + rel * n;
    return sizes[@intCast(std.math.clamp(idx, 1, 7) - 1)];
}

const early0_mask: u64 = perf.attrBit("dir") | perf.attrBit("size") | perf.attrBit("face");
const early1_mask: u64 = perf.attrBit("color") | perf.attrBit("text");

pub inline fn mayApplyEarly(node: *const Node, phase: u2) bool {
    if (phase == 0) {
        return node.ns == .html and node.attrs.items.len != 0 and (node.attr_filter & early0_mask) != 0;
    }
    return (node.ns == .svg and (node.attr_filter & perf.attrBit("color")) != 0) or
        (node.ns == .html and node.attrs.items.len != 0 and (node.attr_filter & early1_mask) != 0);
}

pub inline fn mayApplyLate(node: *const Node) bool {
    if (node.ns == .svg) return true;
    if (node.ns != .html) return false;
    return (node.attrs.items.len != 0 and (node.attr_filter & late_attr_mask) != 0) or node.isTag("td") or node.isTag("th");
}

/// Text style hints, applied in the cascade's early passes.
pub fn early(node: *Node, ctx: *values.Ctx, phase: u2) void {
    if (node.ns == .svg and phase == 1) if (hintAttr(node, "color")) |v| presentation(ctx, "color", v);
    if (node.ns != .html or node.attrs.items.len == 0) return;
    const s = ctx.style;
    if (phase == 0) {
        if ((node.attr_filter & early0_mask) == 0) return;
        if (hintAttr(node, "dir")) |d| {
            if (eqCi(d, "rtl")) s.rtl = true;
            if (eqCi(d, "ltr")) s.rtl = false;
        }
        if (node.isTag("font")) {
            if (hintAttr(node, "size")) |v| if (fontSizeAttr(v)) |px| {
                s.font_size = px;
                ctx.font_size_set = true;
            };
            if (hintAttr(node, "face")) |face| {
                // The attribute is a list as `font-family` is, in plain text.
                var tok: [32]values.Token = undefined;
                var n: usize = 0;
                var names = std.mem.splitScalar(u8, face, ',');
                while (names.next()) |name| {
                    if (n + 2 > tok.len) break;
                    if (n > 0) {
                        tok[n] = .{ .kind = .comma };
                        n += 1;
                    }
                    tok[n] = .{ .kind = .string, .text = std.mem.trim(u8, name, " \t\r\n") };
                    n += 1;
                }
                _ = properties.apply(ctx, .font_family, tok[0..n]);
            }
        }
    } else if (phase == 1) {
        if ((node.attr_filter & early1_mask) == 0) return;
        if (node.isTag("font")) if (hintAttr(node, "color")) |v| if (legacyColor(ctx, v)) |c| {
            s.color = c;
        };
        if (node.isTag("body")) if (hintAttr(node, "text")) |v| if (legacyColor(ctx, v)) |c| {
            s.color = c;
        };
    }
}

fn tableAncestor(node: *const Node) ?*const Node {
    var at = node.parent;
    while (at) |n| : (at = n.parent) if (n.isTag("table")) return n;
    return null;
}

const late_attr_mask: u64 = perf.attrBit("bgcolor") | perf.attrBit("background") |
    perf.attrBit("width") | perf.attrBit("height") | perf.attrBit("align") |
    perf.attrBit("valign") | perf.attrBit("nowrap") | perf.attrBit("cellspacing") |
    perf.attrBit("border") | perf.attrBit("type") | perf.attrBit("hspace") |
    perf.attrBit("vspace") | perf.attrBit("color") | perf.attrBit("noshade") |
    perf.attrBit("size") | perf.attrBit("frameborder");

/// Box hints, applied before author rules in the last pass.
pub fn late(node: *Node, ctx: *values.Ctx) void {
    if (node.ns == .svg) return svgAttributes(node, ctx);
    if (node.ns != .html) return;
    const s = ctx.style;
    const tag = node.tag;
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    const is_cell = is(tag, "td") or is(tag, "th");
    // Cell padding comes from the table, so a cell has a hint with no attribute.
    if (is_cell) if (tableAncestor(node)) |t| {
        if (hintAttr(t, "cellpadding")) |v| if (dimension(v)) |d| {
            s.padding_top = d;
            s.padding_right = d;
            s.padding_bottom = d;
            s.padding_left = d;
        };
        if (hintAttr(t, "border")) |v| if (dimension(v)) |d| if (d.px > 0) {
            const b: style.Border = .{ .width = 1, .style = .inset, .color = .{ .r = 0.5, .g = 0.5, .b = 0.5 } };
            s.border_top = b;
            s.border_right = b;
            s.border_bottom = b;
            s.border_left = b;
        };
    };
    if (node.attrs.items.len == 0 or (node.attr_filter & late_attr_mask) == 0) return;
    if (hintAttr(node, "bgcolor")) |v| if (legacyColor(ctx, v)) |c| {
        s.background = c;
    };
    if (hintAttr(node, "background")) |v| if (is(tag, "body") or is_cell or is(tag, "table")) {
        s.background_image = v;
    };
    if (hintAttr(node, "width")) |v| if (widthHolder(tag)) if (dimension(v)) |d| {
        s.width = d;
    };
    if (hintAttr(node, "height")) |v| if (heightHolder(tag)) if (dimension(v)) |d| {
        s.height = d;
    };
    if (hintAttr(node, "align")) |v| {
        if (is_cell or is(tag, "tr") or is(tag, "thead") or is(tag, "tbody") or is(tag, "tfoot") or is(tag, "div") or is(tag, "p") or is(tag, "h1") or is(tag, "h2") or is(tag, "h3") or is(tag, "h4") or is(tag, "h5") or is(tag, "h6") or is(tag, "caption")) {
            alignText(s, v);
        } else if (is(tag, "table")) {
            if (eqCi(v, "center")) {
                s.margin_left = Len.auto;
                s.margin_right = Len.auto;
            } else if (eqCi(v, "left")) {
                s.float = .left;
            } else if (eqCi(v, "right")) {
                s.float = .right;
            }
        } else if (is(tag, "img") or is(tag, "object") or is(tag, "embed") or is(tag, "iframe") or is(tag, "input")) {
            if (eqCi(v, "left")) s.float = .left;
            if (eqCi(v, "right")) s.float = .right;
            if (eqCi(v, "top")) s.vertical_align = .top;
            if (eqCi(v, "middle") or eqCi(v, "absmiddle")) s.vertical_align = .middle;
            if (eqCi(v, "bottom")) s.vertical_align = .baseline;
        }
    }
    if (hintAttr(node, "valign")) |v| {
        if (eqCi(v, "top")) s.vertical_align = .top;
        if (eqCi(v, "middle")) s.vertical_align = .middle;
        if (eqCi(v, "bottom")) s.vertical_align = .bottom;
        if (eqCi(v, "baseline")) s.vertical_align = .baseline;
    }
    if (is_cell and hasHintAttr(node, "nowrap")) s.white_space = .nowrap;
    if (is(tag, "table")) tableHints(node, s);
    if (is(tag, "ol") or is(tag, "ul") or is(tag, "li")) listHints(node, s);
    if (is(tag, "img") or is(tag, "object") or is(tag, "embed")) imageHints(node, s);
    if (is(tag, "hr")) hrHints(node, ctx);
    // Whatever doesn't read as a nonzero number turns it off (`0`, `no`).
    if (is(tag, "iframe")) if (hintAttr(node, "frameborder")) |v| {
        const on = std.fmt.parseInt(i32, std.mem.trim(u8, v, " \t\r\n"), 10) catch 0;
        if (on == 0) {
            s.border_top.width = 0;
            s.border_right.width = 0;
            s.border_bottom.width = 0;
            s.border_left.width = 0;
        }
    };
}

/// SVG's attributes that are style: read as CSS, below every author rule (Theorem 45).
fn svgAttributes(node: *Node, ctx: *values.Ctx) void {
    for (node.attrs.items) |a| {
        const p = svg_pres_map.get(a.name) orelse continue;
        if (!fastSvgPresentation(ctx, p, a.value)) presentation(ctx, a.name, a.value);
    }
}

const svg_pres_map = std.StaticStringMap(prop.Prop).initComptime(.{
    .{ "fill", .fill },                         .{ "fill-opacity", .fill_opacity },
    .{ "fill-rule", .fill_rule },               .{ "clip-rule", .clip_rule },
    .{ "clip-path", .clip_path },               .{ "mask", .mask },
    .{ "stroke", .stroke },                     .{ "stroke-width", .stroke_width },
    .{ "stroke-opacity", .stroke_opacity },     .{ "stroke-linecap", .stroke_linecap },
    .{ "stroke-linejoin", .stroke_linejoin },   .{ "stroke-miterlimit", .stroke_miterlimit },
    .{ "stroke-dasharray", .stroke_dasharray }, .{ "stroke-dashoffset", .stroke_dashoffset },
    .{ "stop-color", .stop_color },             .{ "stop-opacity", .stop_opacity },
    .{ "opacity", .opacity },                   .{ "visibility", .visibility },
    .{ "display", .display },                   .{ "paint-order", .paint_order },
    .{ "vector-effect", .vector_effect },
});

fn fastSvgPresentation(ctx: *values.Ctx, p: prop.Prop, raw: []const u8) bool {
    const v = std.mem.trim(u8, raw, " \t\r\n\x0c");
    if (v.len == 0) return false;
    const svg = &ctx.style.svg;
    switch (p) {
        .fill, .stroke => {
            const dst = if (p == .fill) &svg.fill else &svg.stroke;
            if (v[0] == '#') {
                if (colors.parseHex(v[1..])) |col| {
                    dst.* = .{ .kind = .color, .color = col };
                    return true;
                }
                return false;
            }
            if (eqCi(v, "none")) {
                dst.* = .{};
                return true;
            }
            if (eqCi(v, "currentcolor")) {
                dst.* = .{ .kind = .current };
                return true;
            }
            return false;
        },
        .stop_color => {
            if (v[0] == '#') {
                if (colors.parseHex(v[1..])) |col| {
                    svg.stop_color = .{ .kind = .color, .color = col };
                    return true;
                }
            }
            return false;
        },
        .stroke_width => {
            if (!std.ascii.isDigit(v[0]) and v[0] != '.') return false;
            const n = std.fmt.parseFloat(f32, v) catch return false;
            svg.stroke_width = n;
            return true;
        },
        .opacity, .fill_opacity, .stroke_opacity, .stop_opacity => {
            if (!std.ascii.isDigit(v[0]) and v[0] != '.') return false;
            const n = std.fmt.parseFloat(f32, v) catch return false;
            const clamped = std.math.clamp(n, 0, 1);
            switch (p) {
                .opacity => ctx.style.opacity = clamped,
                .fill_opacity => svg.fill_opacity = clamped,
                .stroke_opacity => svg.stroke_opacity = clamped,
                .stop_opacity => svg.stop_opacity = clamped,
                else => unreachable,
            }
            return true;
        },
        .fill_rule, .clip_rule => {
            const dst = if (p == .fill_rule) &svg.fill_evenodd else &svg.clip_evenodd;
            if (eqCi(v, "evenodd")) {
                dst.* = true;
                return true;
            }
            if (eqCi(v, "nonzero")) {
                dst.* = false;
                return true;
            }
            return false;
        },
        .stroke_linecap => {
            if (eqCi(v, "butt")) svg.cap = .butt else if (eqCi(v, "round")) svg.cap = .round else if (eqCi(v, "square")) svg.cap = .square else return false;
            return true;
        },
        .stroke_linejoin => {
            if (eqCi(v, "miter")) svg.join = .miter else if (eqCi(v, "round")) svg.join = .round else if (eqCi(v, "bevel")) svg.join = .bevel else return false;
            return true;
        },
        else => return false,
    }
}

fn presentation(ctx: *values.Ctx, name: []const u8, value: []const u8) void {
    const text = std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ name, value }) catch return;
    const d = parser.parseDeclarations(ctx.arena, text) catch return;
    for (d.items) |x| {
        if (x.prop == .custom or x.prop == .all) continue;
        _ = properties.apply(ctx, x.prop, x.value);
    }
}

fn widthHolder(tag: []const u8) bool {
    const l = [_][]const u8{ "table", "td", "th", "col", "colgroup", "img", "hr", "iframe", "video", "canvas", "object", "embed", "applet", "svg", "pre", "input" };
    for (l) |x| if (std.mem.eql(u8, tag, x)) return true;
    return false;
}

fn heightHolder(tag: []const u8) bool {
    const l = [_][]const u8{ "table", "td", "th", "tr", "thead", "tbody", "tfoot", "img", "iframe", "video", "canvas", "object", "embed", "applet", "svg", "input" };
    for (l) |x| if (std.mem.eql(u8, tag, x)) return true;
    return false;
}

fn tableHints(node: *Node, s: *Style) void {
    if (hintAttr(node, "cellspacing")) |v| if (dimension(v)) |d| {
        s.border_spacing = d.px;
        s.border_spacing_y = d.px;
    };
    if (hintAttr(node, "border")) |v| if (dimension(v)) |d| if (d.px > 0) {
        const b: style.Border = .{ .width = d.px, .style = .outset, .color = .{ .r = 0.5, .g = 0.5, .b = 0.5 } };
        s.border_top = b;
        s.border_right = b;
        s.border_bottom = b;
        s.border_left = b;
    };
}

fn listHints(node: *Node, s: *Style) void {
    const v = hintAttr(node, "type") orelse return;
    if (std.mem.eql(u8, v, "1")) s.list_style = .decimal;
    if (std.mem.eql(u8, v, "a")) s.list_style = .lower_alpha;
    if (std.mem.eql(u8, v, "A")) s.list_style = .upper_alpha;
    if (std.mem.eql(u8, v, "i")) s.list_style = .lower_roman;
    if (std.mem.eql(u8, v, "I")) s.list_style = .upper_roman;
    if (eqCi(v, "disc")) s.list_style = .disc;
    if (eqCi(v, "circle")) s.list_style = .circle;
    if (eqCi(v, "square")) s.list_style = .square;
}

fn imageHints(node: *Node, s: *Style) void {
    if (hintAttr(node, "hspace")) |v| if (dimension(v)) |d| {
        s.margin_left = d;
        s.margin_right = d;
    };
    if (hintAttr(node, "vspace")) |v| if (dimension(v)) |d| {
        s.margin_top = d;
        s.margin_bottom = d;
    };
    if (hintAttr(node, "border")) |v| if (dimension(v)) |d| {
        const b: style.Border = .{ .width = d.px, .style = .solid, .color = s.color };
        s.border_top = b;
        s.border_right = b;
        s.border_bottom = b;
        s.border_left = b;
    };
    // The intrinsic ratio the attributes promise, until the image arrives.
    const w = dimension(hintAttr(node, "width") orelse return) orelse return;
    const h = dimension(hintAttr(node, "height") orelse return) orelse return;
    if (w.pct == 0 and h.pct == 0 and h.px > 0) s.aspect_ratio = w.px / h.px;
}

fn hrHints(node: *Node, ctx: *values.Ctx) void {
    const s = ctx.style;
    if (hintAttr(node, "color")) |v| if (legacyColor(ctx, v)) |c| {
        s.background = c;
        s.border_top.color = c;
        s.border_right.color = c;
        s.border_bottom.color = c;
        s.border_left.color = c;
    };
    if (hasHintAttr(node, "noshade") and !hasHintAttr(node, "color")) {
        const gray: style.Color = .{ .r = 169.0 / 255.0, .g = 169.0 / 255.0, .b = 169.0 / 255.0 };
        for ([_]*style.Border{ &s.border_top, &s.border_right, &s.border_bottom, &s.border_left }) |e| {
            e.style = .solid;
            e.color = gray;
        }
        s.background = gray;
    }
    // `size` counts its borders; at 1 only the top one is left.
    if (hintAttr(node, "size")) |v| if (dimension(v)) |d| if (d.pct == 0) {
        if (d.px <= 1) {
            s.border_bottom.width = 0;
        } else {
            s.height = .{ .kind = .length, .px = d.px - 2 };
        }
    };
}
