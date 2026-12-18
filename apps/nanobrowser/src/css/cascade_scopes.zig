//! The rules of shadow trees and `@container`: what `Engine` adds to a document's
//! own rules for an element inside or around a shadow tree.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const sheet_mod = @import("sheet.zig");
const rule_index = @import("rule_index.zig");
const match = @import("selector_match.zig");
const style = @import("style.zig");
const dom_flags = @import("../dom_flags.zig");
const cascade_mod = @import("cascade.zig");
const Engine = cascade_mod.Engine;
const Sheet = sheet_mod.Sheet;
pub const ensureIndex = @import("cascade_inval.zig").ensureIndex;

fn isOofOrNone(s: ?*const style.Style) bool {
    const st = s orelse return true;
    return st.display == .none or (st.isOutOfFlow() and st.display != .contents);
}

fn hasOofBox(s: ?*const style.Style) bool {
    const st = s orelse return false;
    return st.display != .none and st.display != .contents and st.isOutOfFlow();
}

pub fn noteLayoutChange(e: *Engine, n: *dom.Node, old: ?*const style.Style, fresh: ?*const style.Style) void {
    const layout = @import("../layout/layout.zig");
    dom_flags.markSubtreeLayoutDirty(n);
    if (e.layout_change_many) return;
    if (e.layout_change_node) |cur| {
        if (layout.isShadowInclusiveAncestor(cur, n)) return;
    }
    var cand: ?*dom.Node = null;
    if (n.kind == .element and !n.is_shadow and !n.in_top_layer and isOofOrNone(old) and isOofOrNone(fresh) and (hasOofBox(old) or hasOofBox(fresh))) {
        cand = n;
    } else {
        var at = n.parent;
        while (at) |anc| : (at = anc.parent) {
            if (anc == e.doc.node) break;
            if (layout.canBeOofBoundary(anc)) {
                cand = anc;
                break;
            }
        }
    }
    const c_node = cand orelse {
        e.layout_change_many = true;
        e.layout_change_node = null;
        return;
    };
    if (e.layout_change_node) |cur| {
        if (cur == c_node or layout.isShadowInclusiveAncestor(cur, c_node)) return;
        if (layout.isShadowInclusiveAncestor(c_node, cur)) {
            e.layout_change_node = c_node;
            return;
        }
        e.layout_change_many = true;
        e.layout_change_node = null;
        return;
    }
    e.layout_change_node = c_node;
}

fn allocShareGen(e: *Engine) u32 {
    e.next_share_gen +%= 1;
    if (e.next_share_gen == 0) e.next_share_gen = 1;
    return e.next_share_gen;
}

pub fn bumpPosShareGen(e: *Engine) void {
    e.pos_share_gen = allocShareGen(e);
    e.style_share.cur_pos_gen = e.pos_share_gen;
}

pub fn bumpShareGen(e: *Engine) void {
    e.share_gen = allocShareGen(e);
    e.pos_share_gen = allocShareGen(e);
    e.style_share.cur_share_gen = e.share_gen;
    e.style_share.cur_pos_gen = e.pos_share_gen;
}

pub fn resetShareForAll(e: *Engine) void {
    const frag = if (std.mem.indexOfScalar(u8, e.doc.url, '#')) |idx| e.doc.url[idx + 1 ..] else "";
    e.last_url_hash = std.hash.Wyhash.hash(0x100, frag);
    bumpShareGen(e);
}

pub fn maybeInvalidateShare(e: *Engine) void {
    const focus_changed = e.doc.focus != e.style_share.last_focus_node;
    if (focus_changed) e.style_share.last_focus_node = e.doc.focus;
    const frag = if (std.mem.indexOfScalar(u8, e.doc.url, '#')) |idx| e.doc.url[idx + 1 ..] else "";
    const uh = std.hash.Wyhash.hash(0x100, frag);
    if (e.share_gen == 0 or uh != e.last_url_hash) {
        e.last_url_hash = uh;
        if (e.share_gen == 0 or (e.index != null and e.index.?.uses_target) or (e.scope_unpersist_flags & 32) != 0) {
            bumpShareGen(e);
            return;
        }
    }
    const tree_moved = e.doc.tree_generation != e.last_pos_tree_gen;
    if (tree_moved) e.last_pos_tree_gen = e.doc.tree_generation;
    const non_style_moved = e.doc.non_style_gen != e.last_pos_non_style_gen;
    if (non_style_moved) e.last_pos_non_style_gen = e.doc.non_style_gen;
    const containers_dirty = e.containers_dirty;
    e.containers_dirty = false;
    const anc_pos = ((e.index != null and e.index.?.uses_ancestor_positional) or (e.scope_unpersist_flags & 1) != 0) and tree_moved;
    const anc_sib = ((e.index != null and e.index.?.uses_ancestor_sib) or (e.scope_unpersist_flags & 8) != 0) and (non_style_moved or tree_moved);
    const cont = ((e.index != null and e.index.?.uses_container) or (e.scope_unpersist_flags & 2) != 0) and containers_dirty;
    const foc = ((e.index != null and e.index.?.uses_focus_within) or (e.scope_unpersist_flags & 4) != 0) and focus_changed;
    if (foc) {
        bumpShareGen(e);
        return;
    }
    if (anc_pos or anc_sib or cont) bumpPosShareGen(e);
}

const share = @import("cascade_share.zig");
pub const rebindPaintStyle = share.rebindPaintStyle;
pub const storeComputedStyle = share.storeComputedStyle;
pub const beginNodeShare = share.beginNodeShare;
pub const beginFocusAnc = share.beginFocusAnc;
pub const endFocusAnc = share.endFocusAnc;
pub const shareGenFor = share.shareGenFor;
pub const tryShareStyle = share.tryShareStyle;
pub const applySharedHit = share.applySharedHit;

const inval = @import("cascade_inval.zig");
pub const finishSharedHit = inval.finishSharedHit;
pub const tryCutoffSubtree = inval.tryCutoffSubtree;
pub const syncDocRuleMeta = inval.syncDocRuleMeta;
pub const tryAppendSheets = inval.tryAppendSheets;
pub const tryDiffSheets = inval.tryDiffSheets;
pub const clearSubtree = inval.clearSubtree;
pub const rebuildKeyframesAndProps = inval.rebuildKeyframesAndProps;

/// The nearest ancestor that is a container, with this name if one is given.
fn nearestContainer(n: *const dom.Node, name: []const u8) ?*const dom.Node {
    var at = n.parent;
    while (at) |a| : (at = a.parent) {
        const st = a.computed orelse continue;
        if (a.kind != .element or st.container_type == .normal) continue;
        if (name.len == 0) return a;
        for (st.container_names) |x| if (std.mem.eql(u8, x, name)) return a;
    }
    return null;
}

/// Every shadow tree's sheets, replacing what was set; `list`'s slices are
/// copied. A root with none has no entry.
pub fn setScopedSheets(e: *Engine, roots: []const *dom.Node, lists: []const []const *const Sheet) void {
    var next: std.AutoHashMapUnmanaged(*dom.Node, []const *const Sheet) = .empty;
    var existing_changed = false;
    for (roots, lists) |r, l| {
        if (e.scoped.fetchRemove(r)) |kv| {
            if (std.mem.eql(*const Sheet, kv.value, l)) {
                next.put(e.gpa, r, kv.value) catch e.gpa.free(kv.value);
                continue;
            }
            existing_changed = true;
            e.gpa.free(kv.value);
        }
        const copy = e.gpa.dupe(*const Sheet, l) catch continue;
        next.put(e.gpa, r, copy) catch {
            e.gpa.free(copy);
            continue;
        };
        e.doc.markStyle(r.parent orelse r);
    }
    var rem = e.scoped.iterator();
    while (rem.next()) |kv| {
        kv.key_ptr.*.has_host_rules = false;
        e.doc.markStyle(kv.key_ptr.*.parent orelse kv.key_ptr.*);
        e.gpa.free(kv.value_ptr.*);
    }
    e.scoped.deinit(e.gpa);
    e.scoped = next;
    e.last_scope_root = null;
    e.last_scope_ix = null;
    if (existing_changed) bumpShareGen(e);
    if (e.index != null and !e.index_dirty) {
        for (roots) |r| _ = indexOfScope(e, r) catch {};
        syncDocRuleMeta(e);
    } else {
        e.doc.rule_meta.scopes_indexed = false;
    }
}

fn anyScopeHasSlotted(e: *const Engine) bool {
    if (e.scoped.count() == 0) return false;
    if (e.doc.rule_meta.scopes_indexed) return (e.scope_unpersist_flags & 16) != 0;
    return true;
}

pub fn dropScopeIndexes(e: *Engine) void {
    e.last_scope_root = null;
    e.last_scope_ix = null;
    e.scope_unpersist_flags = 0;
    e.doc.rule_meta.scopes_indexed = false;
    bumpShareGen(e);
    var it = e.scope_index.valueIterator();
    while (it.next()) |x| {
        x.*.deinit();
        e.gpa.destroy(x.*);
    }
    e.scope_index.clearRetainingCapacity();
}

/// The rules of a shadow tree, or none. Lists that are the same share an index.
pub fn indexOfScope(e: *Engine, root: *dom.Node) Allocator.Error!?*rule_index.Index {
    if (e.last_scope_root == root) return e.last_scope_ix;
    const list = e.scoped.get(root) orelse {
        root.has_host_rules = false;
        e.last_scope_root = root;
        e.last_scope_ix = null;
        return null;
    };
    const key = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(list));
    if (e.scope_index.get(key)) |x| {
        root.has_host_rules = x.host.items.len > 0 or x.uses_host_in_subtree;
        e.last_scope_root = root;
        e.last_scope_ix = x;
        return x;
    }
    const ix = try e.gpa.create(rule_index.Index);
    errdefer e.gpa.destroy(ix);
    ix.* = rule_index.Index.init(e.gpa);
    ix.quirks = e.doc.quirks;
    const a = ix.arena.allocator();
    const ranks = try rule_index.LayerRanks.build(a, list, e.viewport);
    var order: u32 = 0;
    for (list) |s| try ix.addSheet(s, e.viewport, false, &ranks, &order);
    if (ix.uses_ancestor_positional) e.scope_unpersist_flags |= 1;
    if (ix.uses_container) e.scope_unpersist_flags |= 2;
    if (ix.uses_focus_within) e.scope_unpersist_flags |= 4;
    if (ix.uses_ancestor_sib) e.scope_unpersist_flags |= 8;
    if (ix.slotted.items.len > 0) e.scope_unpersist_flags |= 16;
    if (ix.uses_target) e.scope_unpersist_flags |= 32;
    root.has_host_rules = ix.host.items.len > 0 or ix.uses_host_in_subtree;
    e.doc.rule_flags |= ix.ruleFlags();
    e.doc.rule_attr_filter |= ix.attr_filter;
    e.doc.rule_id_bloom |= ix.referenced_ids_bloom;
    ix.meta.writeToRuleMeta(&e.doc.rule_meta, true);
    try e.scope_index.put(e.gpa, key, ix);
    e.last_scope_root = root;
    e.last_scope_ix = ix;
    return ix;
}

/// The rules that can match `n`, from its tree, the tree inside it and the
/// tree around it, into `collected`.
pub fn collectFor(e: *Engine, n: *dom.Node) Allocator.Error!void {
    const gpa = e.gpa;
    const list = &e.collected;
    if (n.tree_scope) |root| {
        try e.ua_index.?.collect(gpa, n, &e.match_ctx, list);
        if (try indexOfScope(e, root)) |ix| try ix.collect(gpa, n, &e.match_ctx, list);
    } else try e.index.?.collect(gpa, n, &e.match_ctx, list);
    if (e.scoped.count() == 0 and n.tree_scope == null) return;
    if (n.shadow_root) |root| if (try indexOfScope(e, root)) |ix| {
        try rule_index.collectFrom(gpa, ix.host.items, n, &e.match_ctx, list);
    };
    // Each shadow tree `n` is slotted through: a `<slot>` that is itself a host's
    // child forwards what it takes to that host's slots.
    if (!anyScopeHasSlotted(e)) return;
    var through: *dom.Node = n;
    var hops: u32 = 0;
    while (through.parent) |p| : (hops += 1) {
        const root = p.shadow_root orelse break;
        const ix = try indexOfScope(e, root);
        if (ix) |s_ix| {
            for (s_ix.slotted.items) |entry| if (match.matchesAny(entry.sel.slotted, n, &e.match_ctx)) try list.append(gpa, entry);
        }
        if (hops >= 16) break;
        through = slotFor(root, through) orelse break;
    }
    if (n.tree_scope) |root| if ((n.attr_filter & @import("../perf_rules.zig").attrBit("part")) != 0) if (n.attr("part")) |names| {
        const host = root.parent orelse return;
        const outer = if (host.tree_scope) |r2| try indexOfScope(e, r2) else &e.index.?;
        const ix = outer orelse return;
        for (ix.parts.items) |entry| {
            var it = std.mem.tokenizeAny(u8, names, " \t\r\n\x0c");
            while (it.next()) |w| if (std.mem.eql(u8, w, entry.sel.part)) {
                if (match.matches(entry.sel, host, &e.match_ctx)) try list.append(gpa, entry);
                break;
            };
        }
    };
}

/// The `<slot>` in a shadow tree that a child of its host goes to.
fn slotFor(root: *dom.Node, child: *const dom.Node) ?*dom.Node {
    const wants = if (child.kind == .element) child.attr("slot") orelse "" else "";
    var at = root.first_child;
    while (at) |x| : (at = x.nextInTree(root)) {
        if (x.kind == .element and x.isTag("slot") and std.mem.eql(u8, x.attr("name") orelse "", wants)) return x;
    }
    return null;
}

/// Whether the `@container` a rule sits under holds for `n`: each level asks
/// the nearest container with its name, and an unlaid one answers no.
pub fn containerHolds(e: *const Engine, cond: *const sheet_mod.ContainerCond, n: *const dom.Node) bool {
    _ = e;
    var at: ?*const sheet_mod.ContainerCond = cond;
    while (at) |c| : (at = c.parent) {
        const box = nearestContainer(n, c.name) orelse return false;
        if (c.query) |q| {
            if (box.container_w < 0) return false;
            const st = box.computed.?;
            const high = if (st.container_type == .size) box.container_h else -1;
            if (!q.matches(.{ .width = box.container_w, .height = high })) return false;
        }
    }
    return true;
}

pub fn readMetaScheme(e: *Engine) void {
    e.meta_dark = false;
    const head = e.doc.head() orelse return;
    var c = head.first_child;
    while (c) |k| : (c = k.next) {
        if (!k.isTag("meta")) continue;
        const name = k.attr("name") orelse continue;
        if (!std.ascii.eqlIgnoreCase(name, "color-scheme")) continue;
        const content = k.attr("content") orelse continue;
        var light = false;
        var dark = false;
        var it = std.mem.tokenizeAny(u8, content, " \t\r\n\x0c,");
        while (it.next()) |w| {
            if (std.ascii.eqlIgnoreCase(w, "light")) light = true;
            if (std.ascii.eqlIgnoreCase(w, "dark")) dark = true;
        }
        e.meta_dark = dark and (!light or e.viewport.dark);
    }
}

pub fn styleAnyway(e: *Engine, n: *dom.Node, memo: *cascade_mod.DetachedMemo, a: Allocator) Allocator.Error!?*const style.Style {
    const d = try detached(e, n, memo, a) orelse return null;
    return d.style;
}

fn detached(e: *Engine, n: *dom.Node, memo: *cascade_mod.DetachedMemo, a: Allocator) Allocator.Error!?cascade_mod.Detached {
    if (n.kind != .element) return null;
    const vars = @import("vars.zig");
    const compute = @import("compute.zig");
    if (e.current(n)) |s| {
        const scope: ?*const vars.Scope = if (n.css_vars) |raw| @ptrCast(@alignCast(raw)) else null;
        return .{ .style = s, .scope = scope };
    }
    if (memo.get(n)) |d| return d;
    try e.ensureIndex();
    var up: cascade_mod.Detached = .{ .style = &e.root_parent, .scope = null };
    if (n.parent) |p| if (p.kind == .element) {
        up = try detached(e, p, memo, a) orelse return null;
    };
    @import("../perf_rules.zig").updateAncestorBloom(n, n);
    var fresh: style.Style = undefined;
    const r = try compute.element(e, n, up.style, up.scope, null, &fresh);
    const s = try e.genArena().create(style.Style);
    s.* = fresh;
    const out: cascade_mod.Detached = .{ .style = s, .scope = r.scope };
    try memo.put(a, n, out);
    return out;
}
