//! Upward-propagated DOM subtree Bloom filters (`subtree_class_bloom`,
//! `subtree_attr_bloom`, `subtree_tag_bloom`), layout-dirty tracking, tree
//! traversal helpers, SVG dirty bumps, and inline `inherit` propagation.
const std = @import("std");
const dom = @import("dom.zig");

/// Marks `n` and all of its ancestors as having a layout-dirty subtree.
/// Stops in O(1) as soon as an already-dirty ancestor is reached.
pub inline fn markSubtreeLayoutDirty(n: *dom.Node) void {
    var at: ?*dom.Node = n;
    while (at) |x| : (at = x.parent) {
        if (x.subtree_layout_dirty) break;
        x.subtree_layout_dirty = true;
    }
}

/// Clears `subtree_layout_dirty` on all dirty nodes reachable under `root`,
/// skipping already-clean subtrees in O(1) per clean sibling via `nextDeepSkipping`.
pub fn clearSubtreeLayoutDirty(root: *dom.Node) void {
    if (!root.subtree_layout_dirty) return;
    var at: ?*dom.Node = root;
    while (at) |n| {
        if (!n.subtree_layout_dirty) {
            at = n.nextDeepSkipping(root);
            continue;
        }
        n.subtree_layout_dirty = false;
        at = n.nextDeep(root);
    }
}

/// Propagates `n`'s own `class_filter` and `attr_filter` bits upward into
/// `subtree_class_bloom` and `subtree_attr_bloom` on `n` and its ancestors.
pub inline fn propagateSelfAttrs(n: *dom.Node) void {
    const add_cls = n.class_filter & ~n.subtree_class_bloom;
    const add_att = n.attr_filter & ~n.subtree_attr_bloom;
    if ((add_cls | add_att) == 0) return;
    var at: ?*dom.Node = n;
    while (at) |x| : (at = x.parent) {
        if ((x.subtree_class_bloom & add_cls) == add_cls and (x.subtree_attr_bloom & add_att) == add_att) break;
        x.subtree_class_bloom |= add_cls;
        x.subtree_attr_bloom |= add_att;
    }
}

pub fn tagBloom(name: []const u8) u64 {
    return @import("perf_rules.zig").attrBit(name);
}

pub fn nextDeep(n: *dom.Node, root: *const dom.Node) ?*dom.Node {
    if (n.shadow_root) |r| return r;
    if (n.first_child) |c| return c;
    return nextDeepSkipping(n, root);
}

pub fn nextDeepSkipping(n: *dom.Node, root: *const dom.Node) ?*dom.Node {
    var at: *dom.Node = n;
    while (at != root) {
        if (at.is_shadow) {
            // A shadow tree is over: its host's own children are next.
            const host = at.parent orelse return null;
            if (host.first_child) |c| return c;
            at = host;
            continue;
        }
        if (at.next) |s| return s;
        at = at.parent orelse return null;
    }
    return null;
}

pub fn collectText(n: *dom.Node, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    if (n.kind == .text) return out.appendSlice(gpa, n.data);
    if (n.kind == .comment or n.kind == .doctype) return;
    var at = n.first_child;
    while (at) |k| {
        if (k.kind == .text) try out.appendSlice(gpa, k.data);
        at = k.nextInTree(n);
    }
}

pub fn bumpSvgRoot(n: *dom.Node) void {
    var hit = false;
    var at: ?*dom.Node = n;
    while (at) |x| : (at = x.parent) {
        if (x.ns == .svg) {
            hit = true;
            if (x.kind == .element and x.isTag("svg")) x.svg_sub_ver +%= 1;
        }
    }
    if (hit) {
        n.doc.svg_version +%= 1;
        n.doc.svg_dirty = true;
    }
}

pub fn bumpSvgStyle(n: *dom.Node) void {
    var hit = false;
    var at: ?*dom.Node = n;
    while (at) |x| : (at = x.parent) {
        if (x.ns == .svg) {
            hit = true;
            if (x.kind == .element and x.isTag("svg")) x.svg_sub_ver +%= 1;
        }
    }
    if (hit) n.doc.svg_style_version +%= 1;
}

pub fn markInlineInherit(n: *dom.Node) void {
    var at: ?*dom.Node = n;
    while (at) |x| : (at = x.parent) {
        if (x.subtree_has_inline_inherit) break;
        x.subtree_has_inline_inherit = true;
    }
}

pub fn inlineStyleMayInherit(val: []const u8) bool {
    var i: usize = 0;
    while (i + 3 <= val.len) : (i += 1) {
        const c0 = val[i] | 32;
        if (c0 == 'i' and i + 7 <= val.len and std.ascii.eqlIgnoreCase(val[i .. i + 7], "inherit")) return true;
        if (c0 == 'a' and (val[i + 1] | 32) == 'l' and (val[i + 2] | 32) == 'l') {
            const prev_ok = i == 0 or (!std.ascii.isAlphabetic(val[i - 1]) and val[i - 1] != '-');
            const next_ok = i + 3 == val.len or (!std.ascii.isAlphabetic(val[i + 3]) and val[i + 3] != '-');
            if (prev_ok and next_ok) return true;
        }
    }
    return false;
}

/// Propagates child summary flags and Bloom bits upward when inserting into `n`,
/// and marks `n`'s ancestor spine layout-dirty.
pub fn propagateInsert(
    n: *dom.Node,
    has_res: bool,
    has_id: bool,
    has_work: bool,
    has_inh: bool,
    sub_cls: u64,
    sub_att: u64,
    sub_tag: u64,
) void {
    markSubtreeLayoutDirty(n);
    if (has_res) {
        var at: ?*dom.Node = n;
        while (at) |x| : (at = x.parent) x.has_resource = true;
        n.doc.scan_dirty = true;
    }
    if (has_id and !n.has_id) {
        var at: ?*dom.Node = n;
        while (at) |x| : (at = x.parent) {
            if (x.has_id) break;
            x.has_id = true;
        }
    }
    if (has_work and !n.has_insertion_work) {
        var at: ?*dom.Node = n;
        while (at) |x| : (at = x.parent) {
            if (x.has_insertion_work) break;
            x.has_insertion_work = true;
        }
    }
    if (has_inh and !n.subtree_has_inline_inherit) markInlineInherit(n);
    const add_cls = sub_cls & ~n.subtree_class_bloom;
    const add_att = sub_att & ~n.subtree_attr_bloom;
    const add_tag = sub_tag & ~n.subtree_tag_bloom;
    if ((add_cls | add_att | add_tag) != 0) {
        var at: ?*dom.Node = n;
        while (at) |x| : (at = x.parent) {
            if ((x.subtree_class_bloom & add_cls) == add_cls and (x.subtree_attr_bloom & add_att) == add_att and (x.subtree_tag_bloom & add_tag) == add_tag) break;
            x.subtree_class_bloom |= add_cls;
            x.subtree_attr_bloom |= add_att;
            x.subtree_tag_bloom |= add_tag;
        }
    }
}
