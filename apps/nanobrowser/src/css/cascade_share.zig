//! Computed style storage, paint-only style rebinding, and style-sharing hit application.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const rule_index = @import("rule_index.zig");
const style = @import("style.zig");
const dom_flags = @import("../dom_flags.zig");
const cascade_mod = @import("cascade.zig");
const scopes = @import("cascade_scopes.zig");
const Engine = cascade_mod.Engine;

fn rebindBoxRuns(b: *@import("../layout/box.zig").Box, old_s: *const style.Style, new_s: *const style.Style) void {
    if (b.style == old_s) b.style = new_s;
    if (b.lay.cached_style == old_s) b.lay.cached_style = new_s;
    if (b.lay.marker_style == old_s) b.lay.marker_style = new_s;
    for (b.runs) |*r| if (r.style == old_s) {
        @constCast(r).style = new_s;
    };
    for (b.lay.pieces) |*p| if (p.style == old_s) {
        p.style = new_s;
    };
    for (b.lay.entries) |*en| if (en.style == old_s) {
        @constCast(en).style = new_s;
    };
}

pub fn rebindPaintStyle(n: *dom.Node, old_s: *const style.Style, new_s: *const style.Style) bool {
    if (n.liveBoxParts().len != 0) return false;
    const raw = n.liveBox() orelse {
        if (old_s.display == .contents) {
            if (n.doc.documentElement()) |de| if (de.liveBox() != null) return false;
        }
        return true;
    };
    const b: *@import("../layout/box.zig").Box = @ptrCast(@alignCast(raw));
    if (b.kind != .block and b.kind != .flex and b.kind != .grid and b.kind != .replaced and b.kind != .inline_box) return false;
    var ch = b.first_child;
    while (ch) |k| : (ch = k.next) {
        if (k.node == null or k.pseudo) return false;
    }
    rebindBoxRuns(b, old_s, new_s);
    if (b.kind == .inline_box or old_s.isInlineLevel() or old_s.isOutOfFlow() or old_s.float != .none) {
        var anc = b.parent;
        while (anc) |ab| : (anc = ab.parent) {
            rebindBoxRuns(ab, old_s, new_s);
            if (ab.lay.inline_root) break;
        }
    }
    return true;
}

pub fn storeComputedStyle(
    e: *Engine,
    n: *dom.Node,
    old: ?*const style.Style,
    in_svg: bool,
    fresh_ptr: *style.Style,
    compared: cascade_mod.Change,
    change: ?*cascade_mod.Change,
) Allocator.Error!*const style.Style {
    if (old) |o| {
        if (compared == .none) return o;
        const s = try e.genArena().create(style.Style);
        s.* = e.scratch_fresh;
        if (compared == .paint and !in_svg and !rebindPaintStyle(n, o, s)) {
            if (change) |c| c.* = c.max(.layout);
            scopes.noteLayoutChange(e, n, o, s);
        }
        return s;
    }
    return fresh_ptr;
}

pub inline fn beginNodeShare(n: *dom.Node) void {
    n.style_shared_gen = 0;
    n.style_pos_epoch = 0;
    n.style_canon = null;
}

pub fn beginFocusAnc(d: *dom.Document) void {
    var cur = d.focus;
    while (cur) |anc| : (cur = anc.parent) anc.is_focus_anc = true;
    d.focus_anc_ready = true;
}

pub fn endFocusAnc(d: *dom.Document) void {
    var cur = d.focus;
    while (cur) |anc| : (cur = anc.parent) anc.is_focus_anc = false;
    d.focus_anc_ready = false;
}

pub inline fn shareGenFor(e: *const Engine, sc: @import("../perf_rules.zig").ShareCand) u32 {
    return if (sc.uses_pos_gen) e.pos_share_gen else e.share_gen;
}

pub fn tryShareStyle(
    e: *Engine,
    n: *dom.Node,
    parent: ?*dom.Node,
    parent_is_element: bool,
    canon_parent: *const style.Style,
    parent_scope: ?*const @import("vars.zig").Scope,
    old: ?*const style.Style,
    old_before: ?*const style.Style,
    old_after: ?*const style.Style,
    change: ?*cascade_mod.Change,
    out_cand: *?@import("../perf_rules.zig").ShareCand,
) Allocator.Error!bool {
    const perf = @import("../perf_rules.zig");
    out_cand.* = null;
    if (n.is_shadow) {
        if (old_before != null or old_after != null or e.anim.hasNode(n)) return false;
        const sh_ix = try scopes.indexOfScope(e, n);
        if (e.style_share.lookupShadow(e.share_gen, canon_parent, parent_scope, sh_ix)) |sh| {
            perf.prof_style_shared += 1;
            const fake: perf.StyleShareEntry = .{
                .shared_group = sh.shared_group,
                .computed = sh.computed,
                .scope = parent_scope,
            };
            applySharedHit(e, n, old, old_before, old_after, &fake, change);
            return true;
        }
        return false;
    }
    const share_ix: *const rule_index.Index = if (n.tree_scope) |sr| (try scopes.indexOfScope(e, sr)) orelse &e.ua_index.? else if (e.index) |*ix| ix else return false;
    var host_ix: ?*const rule_index.Index = null;
    const host_blocks: bool = if (n.shadow_root) |sr| blk: {
        const hix = try scopes.indexOfScope(e, sr);
        host_ix = hix;
        break :blk hix != null and (hix.?.host_unshareable or hix.?.uses_has or hix.?.uses_container);
    } else false;
    const parent_blocks_slotted: bool = parent_is_element and if (parent.?.shadow_root) |psr|
        (if (try scopes.indexOfScope(e, psr)) |ps_ix| ps_ix.slotted.items.len > 0 else false)
    else
        false;
    const cand = perf.StyleShareCache.canShare(n, share_ix, canon_parent, parent_scope, parent == e.doc.node, canon_parent.display == .contents, parent_blocks_slotted, host_blocks, host_ix, e.containers.count() > 0, e.anim.hasNode(n), e.pos_share_gen) orelse return false;
    out_cand.* = cand;
    const gen = shareGenFor(e, cand);
    if (e.style_share.lookup(gen, n, canon_parent, parent_scope, cand)) |hit| {
        if (hit.computed.transitions.len != 0) {
            if (e.previous(n, .none)) |prev| {
                if (prev != hit.computed and @import("animate.zig").Animator.hasTransitionChange(prev, hit.computed)) return false;
            }
        }
        perf.prof_style_shared += 1;
        applySharedHit(e, n, old, old_before, old_after, hit, change);
        return true;
    }
    return false;
}

fn pseudoDiffers(a: ?*const style.Style, b: ?*const style.Style) bool {
    if (a == b) return false;
    if (a == null or b == null) return true;
    return @import("style_diff.zig").compare(a.?, b.?) != .none;
}

pub fn applySharedHit(
    e: *Engine,
    n: *dom.Node,
    old: ?*const style.Style,
    old_before: ?*const style.Style,
    old_after: ?*const style.Style,
    hit: *const @import("../perf_rules.zig").StyleShareEntry,
    change: ?*cascade_mod.Change,
) void {
    const diff = @import("style_diff.zig");
    const in_svg = n.ns == .svg and !n.isTag("svg");
    if (in_svg) {
        if (old) |o| {
            if (o != hit.computed and diff.compare(o, hit.computed) != .none) {
                dom_flags.markSubtreeLayoutDirty(n);
                dom_flags.bumpSvgStyle(n);
                if (change) |c| c.* = c.max(.paint);
            }
        } else {
            dom_flags.markSubtreeLayoutDirty(n);
            dom_flags.bumpSvgStyle(n);
            if (change) |c| c.* = c.max(.paint);
        }
        n.computed = hit.computed;
    } else if (old) |o| {
        const cmp = if (o == hit.computed) cascade_mod.Change.none else diff.compare(o, hit.computed);
        if (cmp == .none) {
            if (n.style_generation != e.generation) n.computed = hit.computed;
        } else if (cmp == .paint) {
            if (n.ns == .svg) dom_flags.bumpSvgStyle(n);
            if (rebindPaintStyle(n, o, hit.computed)) {
                if (change) |c| c.* = c.max(.paint);
            } else {
                dom_flags.markSubtreeLayoutDirty(n);
                if (change) |c| c.* = c.max(.layout);
                scopes.noteLayoutChange(e, n, o, hit.computed);
            }
            n.computed = hit.computed;
        } else {
            dom_flags.markSubtreeLayoutDirty(n);
            if (n.ns == .svg) dom_flags.bumpSvgStyle(n);
            if (change) |c| c.* = c.max(.layout);
            scopes.noteLayoutChange(e, n, o, hit.computed);
            n.computed = hit.computed;
        }
    } else {
        dom_flags.markSubtreeLayoutDirty(n);
        if (n.ns == .svg) dom_flags.bumpSvgStyle(n);
        if (change) |c| c.* = c.max(.layout);
        scopes.noteLayoutChange(e, n, null, hit.computed);
        n.computed = hit.computed;
    }
    if (pseudoDiffers(old_before, hit.before) or pseudoDiffers(old_after, hit.after)) {
        dom_flags.markSubtreeLayoutDirty(n);
        if (change) |c| c.* = c.max(.layout);
        scopes.noteLayoutChange(e, n, old, hit.computed);
    }
    n.style_generation = e.generation;
    n.css_vars = hit.scope;
    n.before = hit.before;
    n.after = hit.after;
    n.marker = null;
    n.backdrop = null;
    n.style_shared_gen = hit.shared_group;
    n.style_pos_key = @import("style_share.zig").StyleShareCache.mixPosKey(@import("style_share.zig").StyleShareCache.parentPosKey(n.parent, e.pos_share_gen), hit.shared_group);
    n.style_pos_epoch = e.pos_share_gen;
    n.style_canon = hit.computed;
}
