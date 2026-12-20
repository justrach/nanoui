//! Blink-style `HTMLFastPathParser` for well-formed HTML fragments (`innerHTML`,
//! `insertAdjacentHTML`, `outerHTML`). Falls back (`null`) to the full WHATWG
//! tree builder (`html.parseFragmentWith`) on any non-HTML context, void/block
//! implicit-close ambiguity, unclosed/misnested tag, script/style/table/form/svg
//!/custom element, CR/NUL normalization, or uncommon character reference.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const dom_flags = @import("../dom_flags.zig");
const perf = @import("../perf_rules.zig");

const tables = @import("fast_fragment_tables.zig");
const svg = @import("fast_fragment_svg.zig");
const TagKind = tables.TagKind;
const TagSpec = tables.TagSpec;
const tag_map = tables.tag_map;
const attr_name_map = tables.attr_name_map;
const attr_val_map = tables.attr_val_map;
const staticWsSlice = tables.staticWsSlice;
const isCustomTagName = tables.isCustomTagName;
const allowedContext = tables.allowedContext;
const isHtmlWs = tables.isHtmlWs;
const closesOpenP = tables.closesOpenP;
const canOpenOnStack = tables.canOpenOnStack;

const InternSlot = struct { hash: u64 = 0, slice: []const u8 = "" };

inline fn fastAppend(parent: *dom.Node, child: *dom.Node) void {
    child.parent = parent;
    child.prev = parent.last_child;
    if (parent.last_child) |last| last.next = child else parent.first_child = child;
    parent.last_child = child;
    parent.children_gen +%= 1;
}

inline fn foldChildFlags(parent: *dom.Node, child: *const dom.Node) void {
    if (child.has_resource) parent.has_resource = true;
    if (child.has_id) parent.has_id = true;
    if (child.has_insertion_work) parent.has_insertion_work = true;
    if (child.subtree_has_inline_inherit) parent.subtree_has_inline_inherit = true;
    parent.subtree_class_bloom |= child.subtree_class_bloom;
    parent.subtree_attr_bloom |= child.subtree_attr_bloom;
    parent.subtree_tag_bloom |= child.subtree_tag_bloom;
}

fn initClassFilter(a_val: []const u8, class_filter: *u64, class_single: *bool, class_src: *[*]const u8, class_src_len: *usize) void {
    const trimmed = std.mem.trim(u8, a_val, " \t\r\n\x0c");
    if (trimmed.len == 0) {
        class_filter.* = 0;
        class_single.* = false;
        class_src.* = "".ptr;
        class_src_len.* = 0;
        return;
    }
    const single_token = if (trimmed.len <= 16) blk: {
        for (trimmed) |c| {
            if (c <= ' ' and (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c)) break :blk false;
        }
        break :blk true;
    } else (std.mem.indexOfAny(u8, trimmed, " \t\r\n\x0c") == null);
    if (single_token) {
        class_filter.* = perf.classBit(trimmed);
        class_single.* = true;
        class_src.* = trimmed.ptr;
        class_src_len.* = trimmed.len;
        return;
    }
    var bits: u64 = 0;
    var count: u32 = 0;
    var first: []const u8 = "";
    var words = std.mem.tokenizeAny(u8, trimmed, " \t\r\n\x0c");
    while (words.next()) |w| {
        bits |= perf.classBit(w);
        if (count == 0) first = w;
        count += 1;
    }
    class_filter.* = bits;
    class_single.* = (count == 1);
    class_src.* = first.ptr;
    class_src_len.* = first.len;
}

const DecodeResult = union(enum) {
    ok: []const u8,
    bail,
    oom,
};

fn decodeClean(arena: Allocator, raw: []const u8, is_attr: bool, intern: ?*[32]InternSlot, ws_intern: ?*[16][]const u8) DecodeResult {
    if (raw.len == 0) return .{ .ok = "" };
    if (!is_attr) {
        if (staticWsSlice(raw)) |ws| return .{ .ok = ws };
        if (ws_intern) |ws_tab| if (raw.len <= 64) {
            const is_ws = for (raw) |c| {
                if (c > ' ') break false;
            } else true;
            if (is_ws) {
                const slot = &ws_tab[(@as(usize, raw.len) *% 7 +% raw[0] +% raw[raw.len - 1]) & 15];
                if (slot.*.len == raw.len and std.mem.eql(u8, slot.*, raw)) return .{ .ok = slot.* };
                const duped = arena.dupe(u8, raw) catch return .oom;
                slot.* = duped;
                return .{ .ok = duped };
            }
        };
        return .{ .ok = arena.dupe(u8, raw) catch return .oom };
    }
    if (intern) |in_tab| if (raw.len <= 24) {
        const h = std.hash.Wyhash.hash(0x51c3, raw);
        const slot = &in_tab[@as(usize, @truncate(h)) & 31];
        if (slot.hash == h and slot.slice.len == raw.len and std.mem.eql(u8, slot.slice, raw)) {
            return .{ .ok = slot.slice };
        }
        const duped = arena.dupe(u8, raw) catch return .oom;
        slot.* = .{ .hash = h, .slice = duped };
        return .{ .ok = duped };
    };
    return .{ .ok = arena.dupe(u8, raw) catch return .oom };
}

fn decodeEntities(arena: Allocator, raw: []const u8) DecodeResult {
    var out: std.ArrayList(u8) = .empty;
    out.ensureTotalCapacity(arena, raw.len) catch return .oom;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
            continue;
        }
        const rem = raw[i + 1 ..];
        const semi = std.mem.indexOfScalar(u8, rem[0..@min(rem.len, 12)], ';') orelse return .bail;
        if (semi == 0) return .bail;
        const ent = rem[0..semi];
        if (std.mem.eql(u8, ent, "amp")) {
            out.append(arena, '&') catch return .oom;
        } else if (std.mem.eql(u8, ent, "lt")) {
            out.append(arena, '<') catch return .oom;
        } else if (std.mem.eql(u8, ent, "gt")) {
            out.append(arena, '>') catch return .oom;
        } else if (std.mem.eql(u8, ent, "quot")) {
            out.append(arena, '"') catch return .oom;
        } else if (std.mem.eql(u8, ent, "apos")) {
            out.append(arena, '\'') catch return .oom;
        } else if (std.mem.eql(u8, ent, "nbsp")) {
            out.appendSlice(arena, "\xc2\xa0") catch return .oom;
        } else if (ent[0] == '#' and ent.len >= 2) {
            const cp: u32 = if (ent[1] == 'x' or ent[1] == 'X')
                (if (ent.len >= 3) (std.fmt.parseInt(u32, ent[2..], 16) catch return .bail) else return .bail)
            else
                (std.fmt.parseInt(u32, ent[1..], 10) catch return .bail);
            if (cp == 0 or cp == '\r' or (cp >= 0x80 and cp <= 0x9f) or (cp >= 0xd800 and cp <= 0xdfff) or cp > 0x10ffff) return .bail;
            var u8buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(cp), &u8buf) catch return .bail;
            out.appendSlice(arena, u8buf[0..len]) catch return .oom;
        } else return .bail;
        i += 1 + semi + 1;
    }
    return .{ .ok = out.items };
}

fn decodeUnquotedAttr(arena: Allocator, raw: []const u8, intern: ?*[32]InternSlot, ws_intern: ?*[16][]const u8) DecodeResult {
    const scan = tables.scanUntilStop(raw, 0, '<', false);
    if (scan.bail) return .bail;
    if (!scan.has_amp) {
        if (raw.len <= 16) if (attr_val_map.get(raw)) |vs| return .{ .ok = vs.val };
        return decodeClean(arena, raw, true, intern, ws_intern);
    }
    return decodeEntities(arena, raw);
}

fn lowerAsciiBuf(raw: []const u8, buf: []u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > buf.len) return null;
    var has_upper = false;
    for (raw) |c| {
        if (c >= 'A' and c <= 'Z') has_upper = true;
    }
    if (!has_upper) return raw;
    for (raw, 0..) |c, idx| buf[idx] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    return buf[0..raw.len];
}

pub fn tryParseFragment(doc: *dom.Document, context: *dom.Node, source: []const u8) Allocator.Error!?*dom.Node {
    if (!allowedContext(context)) return null;
    if (source.len > 512 * 1024) return null;

    const ctx_table_kind = tables.contextTableKind(context);
    if (tables.hasSelectAncestor(context) and ctx_table_kind != .select_tag and ctx_table_kind != .optgroup_tag and ctx_table_kind != .option_tag) return null;
    const in_form_ctx = tables.hasFormAncestor(context);
    const arena = doc.arena;
    const fragment = try doc.createFragment();
    var node_stack: [32]*dom.Node = undefined;
    var spec_stack: [32]TagSpec = undefined;
    var depth: usize = 0;
    var svg_depth: usize = 0;
    var cur_parent: *dom.Node = fragment;
    var intern_buf: [32]InternSlot = undefined;
    var attr_name_intern_buf: [32]InternSlot = undefined;
    var ws_intern_buf: [16][]const u8 = undefined;
    const use_intern = source.len >= 128;
    const intern: ?*[32]InternSlot = if (use_intern) blk: {
        intern_buf = @splat(.{});
        break :blk &intern_buf;
    } else null;
    const attr_name_intern: ?*[32]InternSlot = if (use_intern) blk: {
        attr_name_intern_buf = @splat(.{});
        break :blk &attr_name_intern_buf;
    } else null;
    const ws_intern: ?*[16][]const u8 = if (use_intern) blk: {
        ws_intern_buf = @splat("");
        break :blk &ws_intern_buf;
    } else null;

    var i: usize = 0;
    while (i < source.len) {
        const tscan = tables.scanUntilStop(source, i, '<', false);
        if (tscan.bail) return null;
        const text_end = tscan.end;
        const has_lt = text_end < source.len;
        if (text_end > i) {
            const raw_txt = source[i..text_end];
            const decoded = switch (if (tscan.has_amp) decodeEntities(arena, raw_txt) else decodeClean(arena, raw_txt, false, intern, ws_intern)) {
                .ok => |s| s,
                .bail => return null,
                .oom => return error.OutOfMemory,
            };
            const pk: ?TagKind = if (depth > 0) spec_stack[depth - 1].kind else ctx_table_kind;
            if (pk == .table_tag or pk == .table_sec_tag or pk == .tr_tag) {
                for (decoded) |c| if (!isHtmlWs(c)) return null;
            }
            const tn = try arena.create(dom.Node);
            tn.* = .{ .kind = .text, .doc = doc, .data = decoded };
            fastAppend(cur_parent, tn);
        }
        if (!has_lt) break;
        i = text_end + 1;
        if (i >= source.len) return null;

        if (source[i] == '?') {
            const end_gt = std.mem.indexOfScalarPos(u8, source, i, '>') orelse return null;
            for (source[i..end_gt]) |c| if (c == 0 or c == '\r') return null;
            const cn = try doc.createComment(source[i..end_gt]);
            fastAppend(cur_parent, cn);
            i = end_gt + 1;
            continue;
        }

        if (source[i] == '!') {
            if (i + 3 > source.len or source[i + 1] != '-' or source[i + 2] != '-') return null;
            i += 3;
            if (i < source.len and source[i] == '>') {
                const cn = try doc.createComment("");
                fastAppend(cur_parent, cn);
                i += 1;
                continue;
            }
            if (i + 1 < source.len and source[i] == '-' and source[i + 1] == '>') {
                const cn = try doc.createComment("");
                fastAppend(cur_parent, cn);
                i += 2;
                continue;
            }
            const end_rel = std.mem.indexOfPos(u8, source, i, "-->") orelse return null;
            const body = source[i..end_rel];
            for (body, 0..) |c, bi| {
                if (c == 0 or c == '\r') return null;
                if (c == '-' and bi + 2 < body.len and body[bi + 1] == '-' and body[bi + 2] == '!') return null;
            }
            const cn = try doc.createComment(body);
            fastAppend(cur_parent, cn);
            i = end_rel + 3;
            continue;
        }

        if (source[i] == '/') {
            i += 1;
            if (i >= source.len or !std.ascii.isAlphabetic(source[i])) return null;
            const name_start = i;
            var t_upper = false;
            while (i < source.len) : (i += 1) {
                const c = source[i];
                if (c >= 'A' and c <= 'Z') {
                    t_upper = true;
                } else if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) break;
            }
            const raw_tname = source[name_start..i];
            var tbuf: [48]u8 = undefined;
            const tname = if (!t_upper and raw_tname.len > 0 and raw_tname.len <= tbuf.len)
                raw_tname
            else
                lowerAsciiBuf(raw_tname, &tbuf) orelse return null;
            while (i < source.len and isHtmlWs(source[i])) : (i += 1) {}
            if (i >= source.len or source[i] != '>') return null;
            i += 1;
            const match_name = if (svg_depth > 0) svg.resolveCloseTag(tname) else tname;
            if (depth == 0 or !std.mem.eql(u8, spec_stack[depth - 1].name, match_name)) return null;
            depth -= 1;
            const closed_kind = spec_stack[depth].kind;
            if (closed_kind == .svg_root_tag or closed_kind == .svg_child_tag) svg_depth -= 1;
            const closed = node_stack[depth];
            cur_parent = if (depth == 0) fragment else node_stack[depth - 1];
            foldChildFlags(cur_parent, closed);
            continue;
        }

        if (!std.ascii.isAlphabetic(source[i])) return null;
        const name_start = i;
        var t_upper = false;
        while (i < source.len) : (i += 1) {
            const c = source[i];
            if (c >= 'A' and c <= 'Z') {
                t_upper = true;
            } else if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) break;
        }
        const raw_tname = source[name_start..i];
        var tbuf: [48]u8 = undefined;
        const tname = if (!t_upper and raw_tname.len > 0 and raw_tname.len <= tbuf.len)
            raw_tname
        else
            lowerAsciiBuf(raw_tname, &tbuf) orelse return null;
        const spec: TagSpec = if (svg_depth > 0) blk: {
            const svg_name = (try svg.resolveChildTag(arena, tname)) orelse return null;
            break :blk .{ .name = svg_name, .kind = .svg_child_tag };
        } else tag_map.get(tname) orelse blk: {
            if (!isCustomTagName(tname)) return null;
            break :blk .{ .name = try arena.dupe(u8, tname), .kind = .custom_tag, .has_insertion_work = true };
        };
        if (svg_depth == 0 and !canOpenOnStack(ctx_table_kind, in_form_ctx, spec_stack[0..depth], spec)) return null;
        if (i >= source.len) return null;
        if (source[i] != '>' and source[i] != '/' and !isHtmlWs(source[i])) return null;

        var attr_buf: [16]dom.Attr = undefined;
        var attr_len: usize = 0;
        var attr_extra: std.ArrayList(dom.Attr) = .empty;
        var self_close = false;
        var ab: u64 = 0;
        var has_on = false;
        var has_id = false;
        var has_inline_inherit = false;
        var id_attr: []const u8 = "";
        var class_attr: []const u8 = "";
        var class_filter: u64 = 0;
        var class_single = false;
        var class_src: [*]const u8 = "".ptr;
        var class_src_len: usize = 0;

        while (true) {
            while (i < source.len and isHtmlWs(source[i])) : (i += 1) {}
            if (i >= source.len) return null;
            if (source[i] == '>') {
                i += 1;
                break;
            }
            if (source[i] == '/') {
                if (i + 1 >= source.len or source[i + 1] != '>') return null;
                self_close = true;
                i += 2;
                break;
            }
            const a_start = i;
            var a_upper = false;
            while (i < source.len) : (i += 1) {
                const c = source[i];
                if (isHtmlWs(c) or c == '=' or c == '>' or c == '/') break;
                if (c <= 0x1f or c == '"' or c == '\'' or c == '<') return null;
                if (c >= 'A' and c <= 'Z') a_upper = true;
            }
            if (i == a_start) return null;
            const in_svg = (svg_depth > 0 or spec.kind == .svg_root_tag);
            const raw_aname = source[a_start..i];
            var abuf: [48]u8 = undefined;
            const low_aname: []const u8 = if (!a_upper)
                raw_aname
            else if (lowerAsciiBuf(raw_aname, &abuf)) |s|
                s
            else blk: {
                const d = try arena.dupe(u8, raw_aname);
                _ = std.ascii.lowerString(d, d);
                break :blk d;
            };
            const svg_mapped = if (in_svg) svg.svg_attrs.get(low_aname) else null;
            if (in_svg and svg_mapped == null and std.mem.indexOfScalar(u8, low_aname, ':') != null) return null;
            const attr_spec: ?tables.AttrNameSpec = if (svg_mapped == null) attr_name_map.get(low_aname) else null;
            const aname: []const u8 = svg_mapped orelse if (attr_spec) |asp| asp.name else blk: {
                if (attr_name_intern) |an_tab| if (low_aname.len <= 32) {
                    const h = std.hash.Wyhash.hash(0x9a3e, low_aname);
                    const slot = &an_tab[@as(usize, @truncate(h)) & 31];
                    if (slot.hash == h and slot.slice.len == low_aname.len and std.mem.eql(u8, slot.slice, low_aname)) {
                        break :blk slot.slice;
                    }
                    const duped = if (low_aname.ptr != raw_aname.ptr and low_aname.ptr != &abuf)
                        low_aname
                    else
                        try arena.dupe(u8, low_aname);
                    slot.* = .{ .hash = h, .slice = duped };
                    break :blk duped;
                };
                break :blk if (low_aname.ptr != raw_aname.ptr and low_aname.ptr != &abuf)
                    low_aname
                else
                    try arena.dupe(u8, low_aname);
            };
            if (aname.len == 2 and aname[0] == 'i' and aname[1] == 's') return null;

            while (i < source.len and isHtmlWs(source[i])) : (i += 1) {}
            var aval: []const u8 = "";
            var val_spec: ?tables.AttrValSpec = null;
            if (i < source.len and source[i] == '=') {
                i += 1;
                while (i < source.len and isHtmlWs(source[i])) : (i += 1) {}
                if (i >= source.len) return null;
                const q = source[i];
                if (q == '"' or q == '\'') {
                    i += 1;
                    const vscan = tables.scanUntilStop(source, i, q, true);
                    if (vscan.bail) return null;
                    const raw_val = source[i..vscan.end];
                    i = vscan.end + 1;
                    if (!vscan.has_amp and raw_val.len <= 16) {
                        if (attr_val_map.get(raw_val)) |vs| {
                            aval = vs.val;
                            val_spec = vs;
                        }
                    }
                    if (val_spec == null) {
                        aval = switch (if (vscan.has_amp) decodeEntities(arena, raw_val) else decodeClean(arena, raw_val, true, intern, ws_intern)) {
                            .ok => |s| s,
                            .bail => return null,
                            .oom => return error.OutOfMemory,
                        };
                    }
                } else {
                    const v_start = i;
                    while (i < source.len) : (i += 1) {
                        const c = source[i];
                        if (isHtmlWs(c) or c == '>') break;
                        if (c <= 0x1f or c == '"' or c == '\'' or c == '=' or c == '<' or c == '`' or c == '/') return null;
                    }
                    if (i == v_start) return null;
                    aval = switch (decodeUnquotedAttr(arena, source[v_start..i], intern, ws_intern)) {
                        .ok => |s| s,
                        .bail => return null,
                        .oom => return error.OutOfMemory,
                    };
                }
            } else {
                val_spec = .{ .val = "" };
            }

            var dup = false;
            const existing = if (attr_extra.items.len > 0) attr_extra.items else attr_buf[0..attr_len];
            for (existing) |ea| if (std.mem.eql(u8, ea.name, aname)) {
                dup = true;
                break;
            };
            if (!dup) {
                ab |= if (attr_spec) |asp| asp.bit else perf.attrBit(aname);
                if (aname.len > 2 and aname[0] == 'o' and aname[1] == 'n') has_on = true;
                const akind: tables.AttrKind = if (attr_spec) |asp|
                    asp.kind
                else if (aname.len == 2 and aname[0] == 'i' and aname[1] == 'd')
                    .id
                else if (aname.len == 5 and aname[0] == 'c' and std.mem.eql(u8, aname, "class"))
                    .class
                else if (aname.len == 5 and aname[0] == 's' and std.mem.eql(u8, aname, "style"))
                    .style
                else
                    .other;
                switch (akind) {
                    .id => {
                        id_attr = aval;
                        if (aval.len != 0) has_id = true;
                    },
                    .class => {
                        class_attr = aval;
                        if (val_spec) |vs| {
                            class_filter = vs.class_bloom;
                            class_single = vs.class_single;
                            class_src = if (aval.len == 0) "".ptr else aval.ptr;
                            class_src_len = aval.len;
                        } else {
                            initClassFilter(aval, &class_filter, &class_single, &class_src, &class_src_len);
                        }
                    },
                    .style => {
                        if (dom_flags.inlineStyleMayInherit(aval)) has_inline_inherit = true;
                    },
                    .other => {},
                }
                if (attr_extra.items.len > 0) {
                    try attr_extra.append(arena, .{ .name = aname, .value = aval });
                } else if (attr_len < attr_buf.len) {
                    attr_buf[attr_len] = .{ .name = aname, .value = aval };
                    attr_len += 1;
                } else {
                    try attr_extra.appendSlice(arena, &attr_buf);
                    try attr_extra.append(arena, .{ .name = aname, .value = aval });
                }
            }
        }

        const in_svg = (svg_depth > 0 or spec.kind == .svg_root_tag);
        if (self_close and spec.kind != .void_tag and !in_svg) return null;

        const el = try arena.create(dom.Node);
        el.* = .{
            .kind = .element,
            .doc = doc,
            .tag = spec.name,
            .ns = if (in_svg) .svg else .html,
            .html_tag = if (in_svg) .other else spec.html_tag,
            .has_resource = if (in_svg) false else spec.has_resource,
            .has_id = has_id,
            .has_insertion_work = if (in_svg) false else spec.has_insertion_work,
            .subtree_has_inline_inherit = has_inline_inherit,
            .has_on_attr = has_on,
            .attr_filter = ab,
            .id_attr = id_attr,
            .class_attr = class_attr,
            .class_filter = class_filter,
            .class_single = class_single,
            .class_src = class_src,
            .class_src_len = class_src_len,
            .subtree_class_bloom = class_filter,
            .subtree_attr_bloom = ab,
            .subtree_tag_bloom = if (!in_svg and spec.tag_bit != 0) spec.tag_bit else perf.attrBit(spec.name),
        };
        if (attr_extra.items.len > 0) {
            el.attrs = .fromOwnedSlice(attr_extra.items);
        } else if (attr_len > 0) {
            el.attrs = .fromOwnedSlice(try arena.dupe(dom.Attr, attr_buf[0..attr_len]));
        }
        fastAppend(cur_parent, el);

        if (spec.kind != .void_tag and !self_close) {
            if (depth >= node_stack.len) return null;
            node_stack[depth] = el;
            spec_stack[depth] = spec;
            depth += 1;
            if (in_svg) svg_depth += 1;
            cur_parent = el;
            if (spec.kind == .pre_tag and i < source.len) {
                if (source[i] == '\n') {
                    i += 1;
                } else if (source[i] == '\r' or source[i] == '&' or
                    (source[i] == '<' and i + 1 < source.len and (source[i + 1] == '!' or source[i + 1] == '?')))
                {
                    return null;
                }
            }
        } else {
            foldChildFlags(cur_parent, el);
        }
    }

    if (depth != 0) return null;
    if (fragment.has_resource) doc.scan_dirty = true;
    return fragment;
}
