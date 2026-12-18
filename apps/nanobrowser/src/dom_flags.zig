//! Upward-propagated DOM subtree flags and Bloom filters (`subtree_class_bloom`,
//! `subtree_attr_bloom`, `subtree_layout_dirty`, `has_resource`, `has_id`,
//! `has_insertion_work`) for selector subtree pruning and incremental layout.
const std = @import("std");
const dom = @import("dom.zig");
const SubjectMask = @import("css/subject_mask.zig").SubjectMask;

pub const RuleMeta = struct {
    first_subj: SubjectMask = .{ .universal = true },
    last_subj: SubjectMask = .{ .universal = true },
    empty_subj: SubjectMask = .{ .universal = true },
    next_subj: SubjectMask = .{ .universal = true },
    later_subj: SubjectMask = .{ .universal = true },
    later_left_bloom: u64 = std.math.maxInt(u64),
    later_left_any: bool = true,
    later_left_uses_state: bool = true,
    anc_class_bloom: u64 = std.math.maxInt(u64),
    anc_id_bloom: u64 = std.math.maxInt(u64),
    anc_attr_bloom: u64 = std.math.maxInt(u64),
    anc_mentions_id_attr: bool = true,
    anc_uses_state: bool = true,
    uses_non_inherited_inherit: bool = true,
    scopes_indexed: bool = false,
};

const bloom = @import("dom_bloom.zig");
pub const markSubtreeLayoutDirty = bloom.markSubtreeLayoutDirty;
pub const clearSubtreeLayoutDirty = bloom.clearSubtreeLayoutDirty;
pub const propagateSelfAttrs = bloom.propagateSelfAttrs;
pub const tagBloom = bloom.tagBloom;
pub const nextDeep = bloom.nextDeep;
pub const nextDeepSkipping = bloom.nextDeepSkipping;
pub const collectText = bloom.collectText;
pub const bumpSvgRoot = bloom.bumpSvgRoot;
pub const bumpSvgStyle = bloom.bumpSvgStyle;
pub const markInlineInherit = bloom.markInlineInherit;
pub const inlineStyleMayInherit = bloom.inlineStyleMayInherit;
pub const propagateInsert = bloom.propagateInsert;

pub fn insertBefore(n: *dom.Node, child: *dom.Node, ref: ?*dom.Node) void {
    if (child.kind == .fragment) {
        const first = child.first_child orelse return;
        const last = child.last_child.?;
        child.first_child = null;
        child.last_child = null;
        child.children_gen +%= 1;
        n.children_gen +%= 1;
        if (child.doc != n.doc) {
            child.doc.tree_generation +%= 1;
            child.doc.class_generation +%= 1;
        }
        var has_res = n.isTag("style");
        var has_id = false;
        var has_work = false;
        var has_inh = false;
        var sub_cls: u64 = 0;
        var sub_att: u64 = 0;
        var sub_tag: u64 = 0;
        var k: ?*dom.Node = first;
        while (k) |x| : (k = x.next) {
            x.parent = n;
            if (x.has_resource) has_res = true;
            if (x.has_id) has_id = true;
            if (x.has_insertion_work) has_work = true;
            if (x.subtree_has_inline_inherit) has_inh = true;
            sub_cls |= x.subtree_class_bloom;
            sub_att |= x.subtree_attr_bloom;
            sub_tag |= x.subtree_tag_bloom;
        }
        const prev = if (ref) |r| r.prev else n.last_child;
        first.prev = prev;
        last.next = ref;
        if (prev) |p| p.next = first else n.first_child = first;
        if (ref) |r| r.prev = last else n.last_child = last;
        propagateInsert(n, has_res, has_id, has_work, has_inh, sub_cls, sub_att, sub_tag);
        touchTreeInsert(n.doc, n, first, last, has_id);
        return;
    }
    child.remove();
    child.parent = n;
    child.next = ref;
    child.prev = if (ref) |r| r.prev else n.last_child;
    if (child.prev) |p| p.next = child else n.first_child = child;
    if (ref) |r| r.prev = child else n.last_child = child;
    n.children_gen +%= 1;
    propagateInsert(n, child.has_resource or n.isTag("style"), child.has_id, child.has_insertion_work, child.subtree_has_inline_inherit, child.subtree_class_bloom, child.subtree_attr_bloom, child.subtree_tag_bloom);
    touchTreeInsert(n.doc, n, child, child, child.has_id);
}

pub fn removeNode(n: *dom.Node) void {
    const p = n.parent orelse return;
    const prev_el = if (n.kind == .element) n.prevElement() else null;
    const next_el = if (n.kind == .element) n.nextElement() else null;
    if (n.prev) |a| a.next = n.next else p.first_child = n.next;
    if (n.next) |b| b.prev = n.prev else p.last_child = n.prev;
    n.parent = null;
    n.prev = null;
    n.next = null;
    n.subtree_layout_dirty = true;
    p.children_gen +%= 1;
    markSubtreeLayoutDirty(p);
    if (n.has_resource or p.isTag("style")) n.doc.scan_dirty = true;
    touchTreeRemove(n.doc, p, n.kind == .element, prev_el, next_el, n.has_id);
}

pub fn removeChildren(n: *dom.Node) void {
    var c = n.first_child orelse return;
    n.first_child = null;
    n.last_child = null;
    n.children_gen +%= 1;
    markSubtreeLayoutDirty(n);
    var scan = n.isTag("style");
    var had_id = false;
    while (true) {
        const next = c.next;
        if (c.has_resource) scan = true;
        if (c.has_id) had_id = true;
        c.parent = null;
        c.prev = null;
        c.next = null;
        c.subtree_layout_dirty = true;
        c = next orelse break;
    }
    if (scan) n.doc.scan_dirty = true;
    touchTreeClear(n.doc, n, had_id);
}

fn canScopeChildStyle(d: *const dom.Document, p: *const dom.Node) bool {
    if (d.dirty_all or d.scan_dirty or p.kind != .element or p.ns != .html or p.computed == null) return false;
    if (p.shadow_root != null) return false;
    if (p.is_shadow and !d.rule_meta.scopes_indexed) return false;
    if (p.tree_scope != null and (!d.rule_meta.scopes_indexed or (!p.is_shadow and p.isTag("slot")))) return false;
    if ((d.rule_flags & (1 | 4 | 8)) != 0) return false;
    if (p.html_tag == .details or p.isTag("style") or p.isTag("select") or p.isTag("optgroup")) return false;
    return true;
}

fn hasNonEmptyChild(p: *const dom.Node) bool {
    var ch = p.first_child;
    while (ch) |k| : (ch = k.next) {
        if (k.kind == .element or (k.kind == .text and k.data.len > 0)) return true;
    }
    return false;
}

fn hasNonEmptyOutside(first: *const dom.Node, last: *const dom.Node) bool {
    var b = first.prev;
    while (b) |k| : (b = k.prev) if (k.kind == .element or (k.kind == .text and k.data.len > 0)) return true;
    var f = last.next;
    while (f) |k| : (f = k.next) if (k.kind == .element or (k.kind == .text and k.data.len > 0)) return true;
    return false;
}

fn markTreeCommon(d: *dom.Document, p: *dom.Node, id_changed: bool) bool {
    const perf = @import("perf_rules.zig");
    d.generation +%= 1;
    d.non_style_gen +%= 1;
    d.tree_generation +%= 1;
    d.class_generation +%= 1;
    if (p.ns == .svg) bumpSvgRoot(p);
    if (!d.inDocument(p)) return false;
    if (id_changed) d.id_generation +%= 1;
    const disp_contents = p.computed != null and p.computed.?.display == .contents;
    if (!perf.isSvgInterior(p.ns == .svg, false, disp_contents)) {
        d.svg_roots_generation +%= 1;
        @import("layout/layout.zig").recordInteriorOofOrDirty(d, p);
    }
    return true;
}

pub fn touchTreeInsert(d: *dom.Document, p: *dom.Node, first: *dom.Node, last: *dom.Node, id_changed: bool) void {
    if (!markTreeCommon(d, p, id_changed)) return;
    if (!canScopeChildStyle(d, p)) {
        d.touchUnder(p);
        return;
    }
    if ((d.rule_flags & 64) != 0 and !hasNonEmptyOutside(first, last) and d.rule_meta.empty_subj.mayMatch(p)) {
        d.touchUnder(p);
        return;
    }
    var cur: ?*dom.Node = first;
    var has_el = false;
    while (cur) |x| {
        if (x.kind == .element) {
            has_el = true;
            d.touchUnder(x);
        } else if (x.kind == .text) {
            d.touchUnder(x);
        }
        if (x == last) break;
        cur = x.next;
    }
    if (has_el) {
        var prev_el: ?*dom.Node = first.prev;
        while (prev_el) |k| : (prev_el = k.prev) if (k.kind == .element) break;
        var next_el: ?*dom.Node = last.next;
        while (next_el) |k| : (next_el = k.next) if (k.kind == .element) break;
        if (prev_el == null and (d.rule_flags & 16) != 0) if (next_el) |ne| if (d.rule_meta.first_subj.mayMatchSubtree(ne)) d.touchUnder(ne);
        if (next_el == null and (d.rule_flags & 32) != 0) if (prev_el) |pe| if (d.rule_meta.last_subj.mayMatchSubtree(pe)) d.touchUnder(pe);
        if ((d.rule_flags & 2) != 0) if (next_el) |ne| if (d.rule_meta.next_subj.mayMatchSubtree(ne)) d.touchUnder(ne);
    }
}

pub fn touchTreeRemove(d: *dom.Document, p: *dom.Node, removed_is_el: bool, prev_el: ?*dom.Node, next_el: ?*dom.Node, id_changed: bool) void {
    if (!markTreeCommon(d, p, id_changed)) return;
    if (!canScopeChildStyle(d, p)) {
        d.touchUnder(p);
        return;
    }
    if ((d.rule_flags & 64) != 0 and !hasNonEmptyChild(p) and d.rule_meta.empty_subj.mayMatch(p)) {
        d.touchUnder(p);
        return;
    }
    if (removed_is_el) {
        if (prev_el == null and (d.rule_flags & 16) != 0) if (next_el) |ne| if (d.rule_meta.first_subj.mayMatchSubtree(ne)) d.touchUnder(ne);
        if (next_el == null and (d.rule_flags & 32) != 0) if (prev_el) |pe| if (d.rule_meta.last_subj.mayMatchSubtree(pe)) d.touchUnder(pe);
        if ((d.rule_flags & 2) != 0) if (next_el) |ne| if (d.rule_meta.next_subj.mayMatchSubtree(ne)) d.touchUnder(ne);
    }
}

pub fn touchTreeClear(d: *dom.Document, p: *dom.Node, id_changed: bool) void {
    if (!markTreeCommon(d, p, id_changed)) return;
    if (!canScopeChildStyle(d, p) or ((d.rule_flags & 64) != 0 and d.rule_meta.empty_subj.mayMatch(p))) {
        d.touchUnder(p);
    }
}

pub fn touchTextEmptyFlip(d: *dom.Document, n: *dom.Node) void {
    d.non_style_gen +%= 1;
    d.tree_generation +%= 1;
    const p = n.parent orelse return;
    if (p.kind != .element or hasNonEmptyOutside(n, n) or !d.inDocument(p)) return;
    if (!canScopeChildStyle(d, p)) {
        d.touchUnder(p.parent orelse p);
        return;
    }
    if (d.rule_meta.empty_subj.mayMatch(p)) {
        d.touchUnder(p);
        if ((d.rule_flags & 2) != 0) {
            if (p.nextElement()) |nx| if (d.rule_meta.next_subj.mayMatchSubtree(nx)) d.touchUnder(nx);
        }
    }
}

pub fn touchSelfOnly(d: *dom.Document, n: *dom.Node) void {
    const perf = @import("perf_rules.zig");
    d.style_dirty = true;
    if (d.dirty_all) return;
    if (perf.hasQueuedAncestor(n)) return;
    if (n.style_queued) return;
    if (d.dirty_nodes.items.len >= 16384) {
        d.dirty_all = true;
        return;
    }
    n.style_queued = true;
    n.style_self_only = true;
    n.style_was_cutoff = false;
    d.dirty_nodes.append(d.arena, n) catch {
        n.style_queued = false;
        n.style_self_only = false;
        d.dirty_all = true;
    };
}

fn isPureMetaAttr(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "data-") or std.mem.startsWith(u8, name, "aria-") or
        std.mem.eql(u8, name, "role") or std.mem.eql(u8, name, "tabindex") or
        std.mem.eql(u8, name, "for") or std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "alt");
}

pub fn touchAttrScoped(d: *dom.Document, n: *dom.Node, name: []const u8, old_cls: u64, old_att: u64, old_id: ?[]const u8) void {
    const perf = @import("perf_rules.zig");
    d.generation +%= 1;
    if (std.ascii.eqlIgnoreCase(name, "class")) d.class_generation +%= 1;
    if (n.ns == .svg) bumpSvgRoot(n);
    const is_id = std.mem.eql(u8, name, "id");
    if (perf.isResourceTag(n.tag)) d.scan_dirty = true;
    if (is_id or std.mem.eql(u8, name, "name")) d.id_generation +%= 1;
    if (!d.inDocument(n)) {
        markSubtreeLayoutDirty(n);
        return;
    }
    if (!std.mem.eql(u8, name, "style") or (d.rule_attr_filter & perf.attrBit("style")) != 0) d.non_style_gen +%= 1;
    if (std.mem.eql(u8, name, "style")) {
        if (n.computed == null) markSubtreeLayoutDirty(n);
        perf.touchUnder(d, n);
        return;
    }
    const is_class = std.mem.eql(u8, name, "class");
    const name_b = perf.attrBit(name);
    const in_filter = (d.rule_attr_filter & name_b) != 0;
    if (n.ns == .svg and !n.isTag("svg")) {
        if (!is_class and !is_id and !in_filter and !perf.svg_pres_attrs.has(name) and !std.mem.eql(u8, name, "lang")) {
            if (!isPureMetaAttr(name)) markSubtreeLayoutDirty(n);
            return;
        }
    } else if (n.ns == .html) {
        if (!is_class and !is_id and !in_filter and !perf.html_style_attrs.has(name) and !std.mem.eql(u8, name, "slot") and !std.mem.eql(u8, name, "part")) {
            if (!isPureMetaAttr(name)) markSubtreeLayoutDirty(n);
            return;
        }
    }
    if (!is_class and !is_id) markSubtreeLayoutDirty(n);
    if (n.parent != null and n.parent.?.shadow_root != null and (std.mem.eql(u8, name, "slot") or !d.rule_meta.scopes_indexed)) {
        perf.touchUnder(d, n.parent.?);
        return;
    }
    if ((d.rule_flags & 1) != 0 or (n.tree_scope != null and !d.rule_meta.scopes_indexed)) {
        perf.touchUnder(d, n.parent orelse n);
        return;
    }
    const old_id_b: u64 = if (old_id) |oid| perf.attrBit(oid) else 0;
    const new_id_b: u64 = if (n.id_attr) |nid| perf.attrBit(nid) else 0;
    const anc_html_attrs: u64 = perf.attrBit("dir") | perf.attrBit("lang") | perf.attrBit("inert") | perf.attrBit("disabled") | perf.attrBit("open") | perf.attrBit("hidden") | perf.attrBit("cellpadding") | perf.attrBit("border");
    const state_html_attrs: u64 = perf.attrBit("disabled") | perf.attrBit("checked") | perf.attrBit("selected") | perf.attrBit("readonly") | perf.attrBit("required") | perf.attrBit("placeholder") | perf.attrBit("open") | perf.attrBit("value") | perf.attrBit("type") | perf.attrBit("href");
    var self_only_ok = (n.shadow_root == null or (d.rule_meta.scopes_indexed and !n.shadow_root.?.has_host_rules)) and (name_b & anc_html_attrs) == 0;
    if (self_only_ok) {
        if (is_class) {
            if (((old_cls | n.class_filter) & d.rule_meta.anc_class_bloom) != 0 or (name_b & d.rule_meta.anc_attr_bloom) != 0) self_only_ok = false;
        } else if (is_id) {
            if (((old_id_b | new_id_b) & d.rule_meta.anc_id_bloom) != 0 or d.rule_meta.anc_mentions_id_attr) self_only_ok = false;
            if (d.rule_meta.anc_uses_state and std.mem.indexOfScalar(u8, d.url, '#') != null) self_only_ok = false;
        } else {
            if ((name_b & d.rule_meta.anc_attr_bloom) != 0) self_only_ok = false;
            if ((name_b & state_html_attrs) != 0 and d.rule_meta.anc_uses_state) self_only_ok = false;
        }
    }
    if (self_only_ok) touchSelfOnly(d, n) else perf.touchUnder(d, n);
    if ((d.rule_flags & 2) != 0) {
        if (n.nextElement()) |nx| if (d.rule_meta.next_subj.mayMatchSubtree(nx)) perf.touchUnder(d, nx);
    }
    if ((d.rule_flags & 4) != 0) {
        var tag_buf: [64]u8 = undefined;
        const tag_b = if (n.ns == .html or n.tag.len > tag_buf.len) perf.attrBit(n.tag) else perf.attrBit(std.ascii.lowerString(&tag_buf, n.tag));
        const comb_b = old_cls | n.class_filter | old_att | n.attr_filter | name_b | tag_b | old_id_b | new_id_b;
        const state_hit = (name_b & state_html_attrs) != 0 and d.rule_meta.later_left_uses_state;
        if (d.rule_meta.later_left_any or state_hit or (comb_b & d.rule_meta.later_left_bloom) != 0) {
            var sib = n.nextElement();
            while (sib) |s| : (sib = s.nextElement()) {
                if (d.rule_meta.later_subj.mayMatchSubtree(s)) perf.touchUnder(d, s);
            }
        }
    }
}

pub fn touchStateScoped(d: *dom.Document, n: *dom.Node) void {
    const perf = @import("perf_rules.zig");
    d.non_style_gen +%= 1;
    if (!d.inDocument(n)) return;
    if ((d.rule_flags & 1) != 0 or (n.tree_scope != null and !d.rule_meta.scopes_indexed) or (n.parent != null and n.parent.?.shadow_root != null and !d.rule_meta.scopes_indexed)) {
        perf.touchUnder(d, n.parent orelse n);
        return;
    }
    if (n.shadow_root == null and !d.rule_meta.anc_uses_state) touchSelfOnly(d, n) else perf.touchUnder(d, n);
    if ((d.rule_flags & 2) != 0) {
        if (n.nextElement()) |nx| if (d.rule_meta.next_subj.mayMatchSubtree(nx)) perf.touchUnder(d, nx);
    }
    if ((d.rule_flags & 4) != 0) {
        if (d.rule_meta.later_left_any or d.rule_meta.later_left_uses_state) {
            var sib = n.nextElement();
            while (sib) |s| : (sib = s.nextElement()) {
                if (d.rule_meta.later_subj.mayMatchSubtree(s)) perf.touchUnder(d, s);
            }
        }
    }
}

test "tree edits keep their links and propagate subtree blooms" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const d = try dom.Document.create(a.allocator());
    const p = try d.createElement("DIV");
    try std.testing.expectEqualStrings("div", p.tag);
    d.node.appendChild(p);
    const x = try d.createText("x");
    const y = try d.createText("y");
    p.appendChild(y);
    p.insertBefore(x, y);
    try std.testing.expectEqualStrings("xy", try p.textContent(a.allocator()));
    x.remove();
    try std.testing.expect(p.first_child == y and y.prev == null);
    const f = try d.createFragment();
    const leaf = try d.createElement("span");
    try leaf.setAttr("class", "badge active");
    try leaf.setAttr("data-id", "42");
    f.appendChild(x);
    f.appendChild(leaf);
    p.appendChild(f);
    try std.testing.expect(p.last_child == leaf and f.first_child == null);
    try p.setAttr("id", "me");
    try std.testing.expect(d.getElementById("me") == p);
    try std.testing.expectEqual(leaf.class_filter, d.node.subtree_class_bloom & leaf.class_filter);
    try std.testing.expectEqual(leaf.attr_filter, d.node.subtree_attr_bloom & leaf.attr_filter);
}

test "per-svg sub_ver isolation and fast fragment bottom-up blooms" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const d = try dom.Document.create(a.allocator());
    const root = try d.createElement("div");
    d.node.appendChild(root);

    const svg_a = try d.createElementNs("svg", .svg);
    const svg_b = try d.createElementNs("svg", .svg);
    const path_a = try d.createElementNs("path", .svg);
    svg_a.appendChild(path_a);
    root.appendChild(svg_a);
    root.appendChild(svg_b);

    const ver_b_before = svg_b.svg_sub_ver;
    try path_a.setAttr("d", "M0 0 L10 10");
    try std.testing.expect(svg_a.svg_sub_ver > ver_b_before);
    try std.testing.expectEqual(ver_b_before, svg_b.svg_sub_ver);
    bumpSvgStyle(path_a);
    try std.testing.expectEqual(ver_b_before, svg_b.svg_sub_ver);

    const ff = @import("html/fast_fragment.zig");
    const frag = (try ff.tryParseFragment(d, root, "<ul><li class=\"todo-item\" data-key=\"7\"><span id=\"inner7\">x</span><img src=\"a.png\"></li></ul>")).?;
    try std.testing.expect(frag.has_id);
    try std.testing.expect(frag.has_resource);
    try std.testing.expect(d.scan_dirty);
    try std.testing.expect(frag.subtree_class_bloom != 0);
    try std.testing.expect(frag.subtree_attr_bloom != 0);
}
