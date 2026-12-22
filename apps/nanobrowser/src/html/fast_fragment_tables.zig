//! Compile-time HTML tag/attribute lookup tables and context predicates for
//! `HTMLFastPathParser` (`fast_fragment.zig`).

const std = @import("std");
const dom = @import("../dom.zig");
const perf = @import("../perf_rules.zig");

pub const TagKind = enum(u8) {
    void_tag,
    inline_fmt,
    a_tag,
    button_tag,
    p_tag,
    pre_tag,
    form_tag,
    li_tag,
    list_tag,
    dl_tag,
    dt_dd_tag,
    heading_tag,
    block_tag,
    table_tag,
    table_sec_tag,
    tr_tag,
    cell_tag,
    select_tag,
    optgroup_tag,
    option_tag,
    caption_tag,
    svg_root_tag,
    svg_child_tag,
    custom_tag,
};

pub const TagSpec = struct {
    name: []const u8,
    kind: TagKind,
    html_tag: perf.HtmlTag = .other,
    has_resource: bool = false,
    has_insertion_work: bool = false,
    tag_bit: u64 = 0,
};

pub const tag_map = blk: {
    @setEvalBranchQuota(20000);
    const raw = .{
        .{ "div", TagSpec{ .name = "div", .kind = .block_tag } },
        .{ "span", TagSpec{ .name = "span", .kind = .inline_fmt } },
        .{ "li", TagSpec{ .name = "li", .kind = .li_tag } },
        .{ "ul", TagSpec{ .name = "ul", .kind = .list_tag, .html_tag = .list } },
        .{ "ol", TagSpec{ .name = "ol", .kind = .list_tag, .html_tag = .list } },
        .{ "input", TagSpec{ .name = "input", .kind = .void_tag, .html_tag = .input } },
        .{ "label", TagSpec{ .name = "label", .kind = .inline_fmt } },
        .{ "button", TagSpec{ .name = "button", .kind = .button_tag, .html_tag = .button } },
        .{ "a", TagSpec{ .name = "a", .kind = .a_tag } },
        .{ "p", TagSpec{ .name = "p", .kind = .p_tag } },
        .{ "pre", TagSpec{ .name = "pre", .kind = .pre_tag } },
        .{ "form", TagSpec{ .name = "form", .kind = .form_tag } },
        .{ "legend", TagSpec{ .name = "legend", .kind = .inline_fmt } },
        .{ "br", TagSpec{ .name = "br", .kind = .void_tag, .html_tag = .br } },
        .{ "wbr", TagSpec{ .name = "wbr", .kind = .void_tag, .html_tag = .wbr } },
        .{ "hr", TagSpec{ .name = "hr", .kind = .void_tag } },
        .{ "img", TagSpec{ .name = "img", .kind = .void_tag, .html_tag = .img, .has_resource = true } },
        .{ "h1", TagSpec{ .name = "h1", .kind = .heading_tag } },
        .{ "h2", TagSpec{ .name = "h2", .kind = .heading_tag } },
        .{ "h3", TagSpec{ .name = "h3", .kind = .heading_tag } },
        .{ "h4", TagSpec{ .name = "h4", .kind = .heading_tag } },
        .{ "h5", TagSpec{ .name = "h5", .kind = .heading_tag } },
        .{ "h6", TagSpec{ .name = "h6", .kind = .heading_tag } },
        .{ "section", TagSpec{ .name = "section", .kind = .block_tag } },
        .{ "article", TagSpec{ .name = "article", .kind = .block_tag } },
        .{ "header", TagSpec{ .name = "header", .kind = .block_tag } },
        .{ "footer", TagSpec{ .name = "footer", .kind = .block_tag } },
        .{ "main", TagSpec{ .name = "main", .kind = .block_tag } },
        .{ "nav", TagSpec{ .name = "nav", .kind = .block_tag } },
        .{ "aside", TagSpec{ .name = "aside", .kind = .block_tag } },
        .{ "address", TagSpec{ .name = "address", .kind = .block_tag } },
        .{ "hgroup", TagSpec{ .name = "hgroup", .kind = .block_tag } },
        .{ "search", TagSpec{ .name = "search", .kind = .block_tag } },
        .{ "details", TagSpec{ .name = "details", .kind = .block_tag, .html_tag = .details } },
        .{ "summary", TagSpec{ .name = "summary", .kind = .block_tag } },
        .{ "center", TagSpec{ .name = "center", .kind = .block_tag, .html_tag = .center } },
        .{ "dialog", TagSpec{ .name = "dialog", .kind = .block_tag } },
        .{ "fieldset", TagSpec{ .name = "fieldset", .kind = .block_tag } },
        .{ "strong", TagSpec{ .name = "strong", .kind = .inline_fmt } },
        .{ "em", TagSpec{ .name = "em", .kind = .inline_fmt } },
        .{ "b", TagSpec{ .name = "b", .kind = .inline_fmt } },
        .{ "i", TagSpec{ .name = "i", .kind = .inline_fmt } },
        .{ "u", TagSpec{ .name = "u", .kind = .inline_fmt } },
        .{ "s", TagSpec{ .name = "s", .kind = .inline_fmt } },
        .{ "small", TagSpec{ .name = "small", .kind = .inline_fmt } },
        .{ "code", TagSpec{ .name = "code", .kind = .inline_fmt } },
        .{ "abbr", TagSpec{ .name = "abbr", .kind = .inline_fmt } },
        .{ "bdi", TagSpec{ .name = "bdi", .kind = .inline_fmt } },
        .{ "bdo", TagSpec{ .name = "bdo", .kind = .inline_fmt } },
        .{ "cite", TagSpec{ .name = "cite", .kind = .inline_fmt } },
        .{ "data", TagSpec{ .name = "data", .kind = .inline_fmt } },
        .{ "del", TagSpec{ .name = "del", .kind = .inline_fmt } },
        .{ "dfn", TagSpec{ .name = "dfn", .kind = .inline_fmt } },
        .{ "ins", TagSpec{ .name = "ins", .kind = .inline_fmt } },
        .{ "kbd", TagSpec{ .name = "kbd", .kind = .inline_fmt } },
        .{ "output", TagSpec{ .name = "output", .kind = .inline_fmt } },
        .{ "q", TagSpec{ .name = "q", .kind = .inline_fmt } },
        .{ "samp", TagSpec{ .name = "samp", .kind = .inline_fmt } },
        .{ "var", TagSpec{ .name = "var", .kind = .inline_fmt } },
        .{ "progress", TagSpec{ .name = "progress", .kind = .inline_fmt, .html_tag = .control } },
        .{ "meter", TagSpec{ .name = "meter", .kind = .inline_fmt, .html_tag = .control } },
        .{ "canvas", TagSpec{ .name = "canvas", .kind = .inline_fmt, .html_tag = .replaced } },
        .{ "blockquote", TagSpec{ .name = "blockquote", .kind = .block_tag } },
        .{ "dl", TagSpec{ .name = "dl", .kind = .dl_tag } },
        .{ "dt", TagSpec{ .name = "dt", .kind = .dt_dd_tag } },
        .{ "dd", TagSpec{ .name = "dd", .kind = .dt_dd_tag } },
        .{ "figure", TagSpec{ .name = "figure", .kind = .block_tag } },
        .{ "figcaption", TagSpec{ .name = "figcaption", .kind = .block_tag } },
        .{ "time", TagSpec{ .name = "time", .kind = .inline_fmt } },
        .{ "mark", TagSpec{ .name = "mark", .kind = .inline_fmt } },
        .{ "sub", TagSpec{ .name = "sub", .kind = .inline_fmt } },
        .{ "sup", TagSpec{ .name = "sup", .kind = .inline_fmt } },
        .{ "slot", TagSpec{ .name = "slot", .kind = .inline_fmt, .html_tag = .slot } },
        .{ "table", TagSpec{ .name = "table", .kind = .table_tag, .html_tag = .table } },
        .{ "thead", TagSpec{ .name = "thead", .kind = .table_sec_tag } },
        .{ "tbody", TagSpec{ .name = "tbody", .kind = .table_sec_tag } },
        .{ "tfoot", TagSpec{ .name = "tfoot", .kind = .table_sec_tag } },
        .{ "tr", TagSpec{ .name = "tr", .kind = .tr_tag, .html_tag = .tr } },
        .{ "td", TagSpec{ .name = "td", .kind = .cell_tag, .html_tag = .cell } },
        .{ "th", TagSpec{ .name = "th", .kind = .cell_tag, .html_tag = .cell } },
        .{ "select", TagSpec{ .name = "select", .kind = .select_tag, .html_tag = .control } },
        .{ "optgroup", TagSpec{ .name = "optgroup", .kind = .optgroup_tag } },
        .{ "option", TagSpec{ .name = "option", .kind = .option_tag } },
        .{ "caption", TagSpec{ .name = "caption", .kind = .caption_tag } },
        .{ "svg", TagSpec{ .name = "svg", .kind = .svg_root_tag } },
    };
    var entries: [raw.len]struct { []const u8, TagSpec } = undefined;
    for (raw, 0..) |item, idx| {
        var sp = item[1];
        sp.tag_bit = perf.attrBit(sp.name);
        entries[idx] = .{ item[0], sp };
    }
    break :blk std.StaticStringMap(TagSpec).initComptime(entries);
};

const reserved_hyphen_tags = std.StaticStringMap(void).initComptime(.{
    .{"annotation-xml"}, .{"color-profile"}, .{"font-face"},
    .{"font-face-src"},  .{"font-face-uri"}, .{"font-face-format"},
    .{"font-face-name"}, .{"missing-glyph"},
});

pub const AttrKind = enum(u8) { other, class, id, style };
pub const AttrNameSpec = struct { name: []const u8, bit: u64, kind: AttrKind = .other };

const known_attr_names = [_][]const u8{
    "class",         "id",          "type",        "value",       "data-id",       "href",
    "src",           "alt",         "title",       "name",        "for",           "placeholder",
    "role",          "style",       "checked",     "disabled",    "selected",      "readonly",
    "required",      "hidden",      "tabindex",    "target",      "rel",           "width",
    "height",        "loading",     "aria-label",  "aria-hidden", "aria-expanded", "aria-selected",
    "aria-controls", "data-testid", "data-action", "data-index",  "data-key",      "data-type",
};

pub const attr_name_map = blk: {
    @setEvalBranchQuota(20000);
    var entries: [known_attr_names.len]struct { []const u8, AttrNameSpec } = undefined;
    for (known_attr_names, 0..) |name, idx| {
        const k: AttrKind = if (std.mem.eql(u8, name, "class"))
            .class
        else if (std.mem.eql(u8, name, "id"))
            .id
        else if (std.mem.eql(u8, name, "style"))
            .style
        else
            .other;
        entries[idx] = .{ name, .{ .name = name, .bit = perf.attrBit(name), .kind = k } };
    }
    break :blk std.StaticStringMap(AttrNameSpec).initComptime(entries);
};

pub const AttrValSpec = struct { val: []const u8, class_bloom: u64 = 0, class_single: bool = false };

const known_attr_vals = [_][]const u8{
    "",         "checkbox",  "text",       "button",          "submit",    "toggle",
    "destroy",  "edit",      "view",       "completed",       "selected",  "active",
    "new-todo", "todo-list", "todo-count", "clear-completed", "true",      "false",
    "#",        "0",         "1",          "filters",         "header",    "footer",
    "main",     "info",      "label",      "editing",         "todo-item", "input-container",
};

fn comptimeValSpec(comptime val: []const u8) AttrValSpec {
    var bloom: u64 = 0;
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, val, " \t\r\n\x0c");
    while (words.next()) |w| {
        bloom |= perf.classBit(w);
        count += 1;
    }
    return .{ .val = val, .class_bloom = bloom, .class_single = (count == 1) };
}

pub const attr_val_map = blk: {
    @setEvalBranchQuota(20000);
    var entries: [known_attr_vals.len]struct { []const u8, AttrValSpec } = undefined;
    for (known_attr_vals, 0..) |val, idx| {
        entries[idx] = .{ val, comptimeValSpec(val) };
    }
    break :blk std.StaticStringMap(AttrValSpec).initComptime(entries);
};

const sp16 = "                ";
const tab8 = "\t\t\t\t\t\t\t\t";
const nl_spaces = "\n" ++ sp16 ++ sp16 ++ sp16 ++ sp16;
const nl_tabs = "\n" ++ tab8 ++ tab8 ++ tab8;
comptime {
    if (nl_spaces.len != 65 or nl_tabs.len != 25) @compileError("ws literal length mismatch");
}

pub fn staticWsSlice(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return "";
    if (raw[0] == '\n') {
        if (raw.len <= nl_spaces.len and std.mem.allEqual(u8, raw[1..], ' ')) return nl_spaces[0..raw.len];
        if (raw.len <= nl_tabs.len and std.mem.allEqual(u8, raw[1..], '\t')) return nl_tabs[0..raw.len];
    } else if (raw[0] == ' ' and raw.len <= nl_spaces.len - 1 and std.mem.allEqual(u8, raw, ' ')) {
        return nl_spaces[1 .. 1 + raw.len];
    }
    return null;
}

pub const ScanRes = struct {
    end: usize,
    has_amp: bool,
    bail: bool,
};

inline fn hasZeroByte(x: u64) u64 {
    return (x -% 0x0101_0101_0101_0101) & ~x & 0x8080_8080_8080_8080;
}

/// Scans `src[start..]` for `stop` in 8-byte chunks while detecting `0x00`, `'\r'`, and `'&'`.
pub fn scanUntilStop(src: []const u8, start: usize, stop: u8, require_stop: bool) ScanRes {
    var idx = start;
    var has_amp = false;
    const c_stop: u64 = @as(u64, stop) *% 0x0101_0101_0101_0101;
    const c0d: u64 = 0x0d0d_0d0d_0d0d_0d0d;
    const c26: u64 = 0x2626_2626_2626_2626;
    while (idx + 8 <= src.len) : (idx += 8) {
        const w = std.mem.readInt(u64, src[idx..][0..8], .little);
        const m_stop = hasZeroByte(w ^ c_stop);
        const m_bad = hasZeroByte(w) | hasZeroByte(w ^ c0d);
        const m_amp = hasZeroByte(w ^ c26);
        const early = m_stop | m_bad;
        if (early != 0) {
            const first_off = @ctz(early) >> 3;
            if (m_amp != 0 and (@ctz(m_amp) >> 3) < first_off) has_amp = true;
            const hit = idx + first_off;
            return .{ .end = hit, .has_amp = has_amp, .bail = (src[hit] != stop) };
        }
        if (m_amp != 0) has_amp = true;
    }
    while (idx < src.len) : (idx += 1) {
        const c = src[idx];
        if (c == stop) return .{ .end = idx, .has_amp = has_amp, .bail = false };
        if (c == 0 or c == '\r') return .{ .end = idx, .has_amp = has_amp, .bail = true };
        if (c == '&') has_amp = true;
    }
    return .{ .end = src.len, .has_amp = has_amp, .bail = require_stop };
}

pub fn isCustomTagName(tname: []const u8) bool {
    if (tname.len < 2 or tname.len > 48) return false;
    if (tname[0] < 'a' or tname[0] > 'z') return false;
    var has_dash = false;
    for (tname) |c| {
        if (c == '-') {
            has_dash = true;
        } else if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '.')) {
            return false;
        }
    }
    if (!has_dash) return false;
    return !reserved_hyphen_tags.has(tname);
}

pub fn allowedContext(ctx: *const dom.Node) bool {
    if (ctx.kind == .fragment) return true;
    if (ctx.kind != .element or ctx.ns != .html) return false;
    if (ctx.is_shadow or std.mem.eql(u8, ctx.tag, "body") or std.mem.eql(u8, ctx.tag, "template")) return true;
    if (tag_map.get(ctx.tag)) |spec| {
        return switch (spec.kind) {
            .void_tag, .svg_root_tag => false,
            else => true,
        };
    }
    return isCustomTagName(ctx.tag);
}

pub fn contextTableKind(ctx: *const dom.Node) ?TagKind {
    if (ctx.kind != .element or ctx.ns != .html) return null;
    if (tag_map.get(ctx.tag)) |spec| {
        return switch (spec.kind) {
            .table_tag, .table_sec_tag, .tr_tag, .select_tag, .optgroup_tag, .option_tag, .caption_tag => spec.kind,
            else => null,
        };
    }
    return null;
}

pub fn hasFormAncestor(ctx: *const dom.Node) bool {
    var f: ?*const dom.Node = ctx;
    while (f) |n| : (f = n.parent) {
        if (n.isTag("form")) return true;
    }
    return false;
}

pub fn hasSelectAncestor(ctx: *const dom.Node) bool {
    var at: ?*const dom.Node = ctx.parent;
    while (at) |n| : (at = n.parent) {
        if (n.isTag("template")) break;
        if (n.isTag("select")) return true;
    }
    return false;
}

pub fn canOpenOnStack(ctx_table_kind: ?TagKind, in_form_ctx: bool, stack: []const TagSpec, spec: TagSpec) bool {
    const parent_kind: ?TagKind = if (stack.len > 0) stack[stack.len - 1].kind else ctx_table_kind;
    if (parent_kind) |pk| switch (pk) {
        .table_tag => if (spec.kind != .table_sec_tag and spec.kind != .caption_tag) return false,
        .table_sec_tag => if (spec.kind != .tr_tag) return false,
        .tr_tag => if (spec.kind != .cell_tag) return false,
        .select_tag => if (spec.kind != .option_tag and spec.kind != .optgroup_tag) return false,
        .optgroup_tag => if (spec.kind != .option_tag) return false,
        .option_tag => return false,
        else => {},
    };
    switch (spec.kind) {
        .table_sec_tag, .caption_tag => if (parent_kind != .table_tag) return false,
        .tr_tag => if (parent_kind != .table_sec_tag) return false,
        .cell_tag => if (parent_kind != .tr_tag) return false,
        .optgroup_tag => if (parent_kind != .select_tag) return false,
        .option_tag => if (parent_kind != .select_tag and parent_kind != .optgroup_tag) return false,
        .form_tag => if (in_form_ctx) return false,
        else => {},
    }
    var idx = stack.len;
    var in_cell_scope = true;
    while (idx > 0) {
        idx -= 1;
        const open = stack[idx];
        if (spec.kind == .a_tag and open.kind == .a_tag) return false;
        if (spec.kind == .button_tag and open.kind == .button_tag) return false;
        if (spec.kind == .form_tag and open.kind == .form_tag) return false;
        if (spec.kind == .select_tag and (open.kind == .select_tag or open.kind == .optgroup_tag or open.kind == .option_tag)) return false;
        if (in_cell_scope) {
            if (open.kind == .p_tag and (closesOpenP(spec.kind) or std.mem.eql(u8, spec.name, "hr"))) return false;
            if (spec.kind == .heading_tag and open.kind == .heading_tag) return false;
            if (open.kind == .cell_tag or open.kind == .caption_tag or open.kind == .table_tag) in_cell_scope = false;
        }
    }
    if (spec.kind == .li_tag) {
        var i = stack.len;
        while (i > 0) {
            i -= 1;
            const k = stack[i].kind;
            if (k == .list_tag or k == .cell_tag or k == .caption_tag or k == .table_tag) break;
            if (k == .li_tag) return false;
        }
    } else if (spec.kind == .dt_dd_tag) {
        var i = stack.len;
        while (i > 0) {
            i -= 1;
            const k = stack[i].kind;
            if (k == .dl_tag or k == .cell_tag or k == .caption_tag or k == .table_tag) break;
            if (k == .dt_dd_tag) return false;
        }
    }
    return true;
}

pub inline fn isHtmlWs(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == 0x0c;
}

pub fn closesOpenP(kind: TagKind) bool {
    return switch (kind) {
        .block_tag, .list_tag, .li_tag, .p_tag, .pre_tag, .form_tag, .heading_tag, .dl_tag, .dt_dd_tag, .table_tag => true,
        else => false,
    };
}
