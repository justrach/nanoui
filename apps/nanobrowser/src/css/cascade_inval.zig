//! Incremental stylesheet append, rule-metadata synchronization, and inherited-style
//! subtree cutoff (`NanoUI.Speedometer3Apex` / Wave 11B).
const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const dom_flags = @import("../dom_flags.zig");
const sheet_mod = @import("sheet.zig");
const rule_index = @import("rule_index.zig");
const style = @import("style.zig");
const vars = @import("vars.zig");
const parser = @import("parser.zig");
const ua = @import("ua.zig");
const cascade_mod = @import("cascade.zig");
const scopes = @import("cascade_scopes.zig");
const Engine = cascade_mod.Engine;
const Sheet = sheet_mod.Sheet;

var ua_state: std.atomic.Value(u8) = .init(0);
var ua_sheet_singleton: *const Sheet = undefined;
var ua_quirks_singleton: *const Sheet = undefined;

fn uaSheets() Allocator.Error!struct { sheet: *const Sheet, quirks: *const Sheet } {
    while (true) {
        const st = ua_state.load(.acquire);
        if (st == 2) return .{ .sheet = ua_sheet_singleton, .quirks = ua_quirks_singleton };
        if (st == 0 and ua_state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) {
            errdefer ua_state.store(0, .release);
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            errdefer arena.deinit();
            const a = arena.allocator();
            const s = try parser.parseSheet(a, ua.sheet, "");
            const q = try parser.parseSheet(a, ua.quirks, "");
            ua_sheet_singleton = s;
            ua_quirks_singleton = q;
            ua_state.store(2, .release);
            return .{ .sheet = s, .quirks = q };
        }
        std.atomic.spinLoopHint();
    }
}

fn ensureUaIndex(e: *Engine) Allocator.Error!void {
    if (e.ua_index != null and e.ua_index.?.quirks == e.doc.quirks) return;
    const uas = try uaSheets();
    if (e.ua_index) |*old| old.deinit();
    e.ua_index = rule_index.Index.init(e.gpa);
    const ix = &e.ua_index.?;
    ix.quirks = e.doc.quirks;
    const ranks: rule_index.LayerRanks = .{};
    var order: u32 = 0;
    try ix.addSheet(uas.sheet, e.viewport, true, &ranks, &order);
    if (e.doc.quirks) try ix.addSheet(uas.quirks, e.viewport, true, &ranks, &order);
}

pub fn ensureIndex(e: *Engine, drop_scopes: bool) Allocator.Error!void {
    if (!e.index_dirty and e.index != null) return;
    try ensureUaIndex(e);
    const uas = try uaSheets();
    const quirks_changed = if (e.index) |*old| old.quirks != e.doc.quirks else false;
    const keep_scopes = !drop_scopes and !quirks_changed and e.doc.rule_meta.scopes_indexed;
    if (!keep_scopes) e.dropScopeIndexes();
    if (e.index) |*old| old.deinit();
    e.index = null;
    e.index = rule_index.Index.init(e.gpa);
    const ix = &e.index.?;
    ix.quirks = e.doc.quirks;
    const a = ix.arena.allocator();
    const ranks = try rule_index.LayerRanks.build(a, e.sheets, e.viewport);
    var ua_order: u32 = 0;
    try ix.addSheet(uas.sheet, e.viewport, true, &ranks, &ua_order);
    if (e.doc.quirks) try ix.addSheet(uas.quirks, e.viewport, true, &ranks, &ua_order);
    var next_base: u32 = @max(ua_order +| 1, 65_536);
    for (e.sheets) |s| {
        if (next_base < (1 << 26)) {
            const stride = @max(@as(u32, 65_536), @as(u32, @intCast(s.rules.len)) + 16_384);
            if (next_base +| stride < (1 << 27)) {
                var span: rule_index.SheetSpan = .{ .cur = next_base, .limit = next_base + stride };
                try ix.addSheet(s, e.viewport, false, &ranks, &span.cur);
                try ix.sheet_spans.append(a, span);
                next_base = span.limit;
                continue;
            }
        }
        var cur = next_base;
        try ix.addSheet(s, e.viewport, false, &ranks, &cur);
        next_base = cur;
    }
    ix.ranks = ranks;
    ix.next_order = if (next_base >= (1 << 26)) (1 << 26) else next_base;
    try scopes.rebuildKeyframesAndProps(e, a);
    e.media_signature = e.signature();
    e.doc.rule_flags = ix.ruleFlags();
    e.doc.rule_attr_filter = ix.attr_filter;
    e.doc.rule_id_bloom = ix.referenced_ids_bloom;
    e.index_dirty = false;
    if (!keep_scopes or !e.doc.rule_meta.scopes_indexed) {
        var sc_it = e.scoped.keyIterator();
        while (sc_it.next()) |r| _ = try scopes.indexOfScope(e, r.*);
    }
    scopes.syncDocRuleMeta(e);
}

pub fn finishSharedHit(
    e: *Engine,
    n: *dom.Node,
    root: *dom.Node,
    was_self_only: bool,
    old: ?*const style.Style,
    old_scope: ?*const anyopaque,
    change: ?*cascade_mod.Change,
) ?*dom.Node {
    if (n.computed.?.display == .none) {
        var k = n.first_child;
        while (k) |x| : (k = x.next) e.clearSubtree(x, change, false);
        if (n.shadow_root) |x| e.clearSubtree(x, change, false);
        return n.nextDeepSkipping(root);
    }
    const new_scope: ?*const @import("vars.zig").Scope = if (n.css_vars) |raw| @ptrCast(@alignCast(raw)) else null;
    if (tryCutoffSubtree(e, n, root, was_self_only, old, n.computed.?, old_scope, new_scope)) {
        return n.nextDeepSkipping(root);
    }
    return n.nextDeep(root);
}

pub fn tryCutoffSubtree(
    e: *Engine,
    n: *dom.Node,
    root: *dom.Node,
    was_self_only: bool,
    old: ?*const style.Style,
    stored: *const style.Style,
    old_scope: ?*const anyopaque,
    new_scope: ?*const @import("vars.zig").Scope,
) bool {
    if (!was_self_only or n != root) return false;
    const o = old orelse return false;
    if (o.display == .none or stored.display == .none) return false;
    if ((o.display == .contents) != (stored.display == .contents)) return false;
    if (o.isFlex() != stored.isFlex() or o.isGrid() != stored.isGrid()) return false;
    if (o.container_type != .normal or stored.container_type != .normal) return false;
    if (n == e.doc.documentElement() or n.is_shadow) return false;
    if (n.shadow_root) |sr| if (!e.doc.rule_meta.scopes_indexed or sr.has_host_rules) return false;
    if (old_scope != @as(?*const anyopaque, new_scope)) return false;
    if (e.doc.rule_meta.uses_non_inherited_inherit or n.subtree_has_inline_inherit) return false;
    if (!@import("properties_wide.zig").inheritedSame(o, stored)) return false;
    var k = n.first_child;
    while (k) |x| : (k = x.next) {
        if (x.kind == .text) {
            x.computed = stored;
            x.style_generation = e.generation;
        }
    }
    n.style_was_cutoff = true;
    return true;
}

pub fn syncDocRuleMeta(e: *Engine) void {
    const ix = if (e.index) |*x| x else {
        e.doc.rule_meta = .{};
        return;
    };
    ix.meta.writeToRuleMeta(&e.doc.rule_meta, false);
    var all_scopes_ready = true;
    var it = e.scoped.iterator();
    while (it.next()) |kv| {
        const key = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(kv.value_ptr.*));
        if (e.scope_index.get(key)) |six| {
            six.meta.writeToRuleMeta(&e.doc.rule_meta, true);
            e.doc.rule_flags |= six.ruleFlags();
            e.doc.rule_attr_filter |= six.attr_filter;
            e.doc.rule_id_bloom |= six.referenced_ids_bloom;
        } else {
            all_scopes_ready = false;
        }
    }
    e.doc.rule_meta.scopes_indexed = all_scopes_ready;
}

fn endsCleanTopLevel(s: []const u8) bool {
    var quote: u8 = 0;
    var depth: u32 = 0;
    var last_non_ws: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\') i += 1 else if (c == quote) quote = 0;
            continue;
        }
        if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
            const end = std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return false;
            i = end + 1;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '{' => {
                depth += 1;
                last_non_ws = c;
            },
            '}' => {
                if (depth == 0) return false;
                depth -= 1;
                last_non_ws = c;
            },
            ' ', '\t', '\r', '\n', '\x0c' => {},
            else => last_non_ws = c,
        }
    }
    return quote == 0 and depth == 0 and (last_non_ws == 0 or last_non_ws == '}');
}

pub fn clearSubtree(e: *Engine, top: *dom.Node, change: ?*cascade_mod.Change, had_style: bool) void {
    if (had_style) dom_flags.markSubtreeLayoutDirty(top);
    if (change) |c| if (had_style) {
        const ch: cascade_mod.Change = if (top.ns == .svg and !top.isTag("svg")) .paint else .layout;
        c.* = c.max(ch);
        if (ch == .layout) scopes.noteLayoutChange(e, top, top.computed, null);
    };
    var at: ?*dom.Node = top;
    while (at) |n| : (at = n.nextDeep(top)) {
        n.computed = null;
        n.before = null;
        n.after = null;
        n.marker = null;
        n.css_vars = null;
        n.style_generation = e.generation;
    }
}

pub fn refreshKeyframes(e: *Engine, sheets: []const *const Sheet) Allocator.Error!void {
    e.keyframes.clearRetainingCapacity();
    for (sheets) |s| {
        if (!s.active(e.viewport)) continue;
        for (s.keyframes) |*k| {
            if (k.cond) |c| if (!c.matches(e.viewport)) continue;
            try e.keyframes.put(e.gpa, k.name, k);
        }
    }
}

pub fn rebuildKeyframesAndProps(e: *Engine, a: Allocator) Allocator.Error!void {
    e.registered.clearRetainingCapacity();
    var starts: std.ArrayList(vars.Entry) = .empty;
    for (e.sheets) |s| for (s.properties) |r| {
        if (e.registered.contains(r.name)) continue;
        try e.registered.put(e.gpa, r.name, r);
        try starts.append(a, .{ .hash = std.hash.Fnv1a_32.hash(r.name), .name = r.name, .value = r.initial });
    };
    e.registered_scope = null;
    if (starts.items.len > 0) {
        var bloom: u64 = 0;
        for (starts.items) |*it| bloom |= vars.bloomBits(it.hash);
        const root_scope = try a.create(vars.Scope);
        root_scope.* = .{ .entries = starts.items, .own_bloom = bloom, .chain_bloom = bloom };
        e.registered_scope = root_scope;
    }
    try refreshKeyframes(e, e.sheets);
}

pub fn tryAppendSheets(e: *Engine, prev: []const *const Sheet, next: []const *const Sheet, sig: u64) bool {
    if (e.generation == 0 or e.index_dirty or e.index == null or e.doc.dirty_all) return false;
    if (next.len < prev.len) return false;
    const ix = &e.index.?;
    if (ix.next_order >= (1 << 26)) return false;

    var mod_idx: ?usize = null;
    var mod_start_rule: usize = 0;
    for (0..prev.len) |j| {
        if (prev[j] == next[j]) continue;
        if (mod_idx != null) return false;
        mod_idx = j;
        const old_s = prev[j];
        const new_s = next[j];
        if (old_s.layers.len != 0 or new_s.layers.len != 0 or old_s.properties.len != 0 or new_s.properties.len != 0 or old_s.imports.len != new_s.imports.len) return false;
        if (old_s.keyframes.len != new_s.keyframes.len and (e.any_animations_seen or e.anim.busy())) return false;
        if (old_s.rules.len == 0) {
            mod_start_rule = 0;
        } else {
            if (old_s.media != null or new_s.media != null or new_s.rules.len < old_s.rules.len) return false;
            if (!std.mem.startsWith(u8, new_s.source, old_s.source) or !endsCleanTopLevel(old_s.source)) return false;
            mod_start_rule = old_s.rules.len;
        }
        if (j >= ix.sheet_spans.items.len) return false;
        const sp = ix.sheet_spans.items[j];
        if (@as(u64, sp.cur) + (new_s.rules.len - mod_start_rule) >= sp.limit) return false;
    }
    if (mod_idx == null and next.len == prev.len) return false;

    var tail_rules: u64 = 0;
    var need_kf_refresh = false;
    if (mod_idx) |mj| {
        if (next[mj].keyframes.len != prev[mj].keyframes.len) need_kf_refresh = true;
    }
    for (next[prev.len..]) |s| {
        if (s.layers.len != 0 or s.properties.len != 0) return false;
        if (s.keyframes.len != 0) {
            if (e.any_animations_seen or e.anim.busy()) return false;
            need_kf_refresh = true;
        }
        tail_rules += @max(@as(u64, 65_536), s.rules.len + 16_384);
    }
    if (@as(u64, ix.next_order) + tail_rules >= (1 << 27)) return false;

    var added_mask: rule_index.SubjectMask = .{};
    if (mod_idx) |mj| {
        const sp = &ix.sheet_spans.items[mj];
        ix.addSheetFrom(next[mj], mod_start_rule, e.viewport, false, &ix.ranks, &sp.cur, &added_mask) catch return false;
    }
    const ix_a = ix.arena.allocator();
    for (next[prev.len..]) |s| {
        const stride = @max(@as(u32, 65_536), @as(u32, @intCast(s.rules.len)) + 16_384);
        var span: rule_index.SheetSpan = .{ .cur = ix.next_order, .limit = ix.next_order + stride };
        ix.addSheetFrom(s, 0, e.viewport, false, &ix.ranks, &span.cur, &added_mask) catch return false;
        ix.sheet_spans.append(ix_a, span) catch return false;
        ix.next_order = span.limit;
    }
    if (need_kf_refresh) refreshKeyframes(e, next) catch return false;
    e.media_signature = sig;
    e.doc.rule_flags = ix.ruleFlags();
    e.doc.rule_attr_filter = ix.attr_filter;
    e.doc.rule_id_bloom = ix.referenced_ids_bloom;
    syncDocRuleMeta(e);
    scopes.bumpShareGen(e);
    invalidateByMask(e, ix.uses_has, &added_mask);
    return true;
}

fn invalidateByMask(e: *Engine, uses_has: bool, mask: *const rule_index.SubjectMask) void {
    if (uses_has or mask.universal) {
        if (e.doc.documentElement()) |de| e.doc.touchUnder(de);
        return;
    }
    if (!mask.has_unconstrained_subj and mask.len == 0 and (mask.ov_id | mask.ov_class | mask.ov_tag | mask.ov_attr | mask.ov_anc) == 0) {
        return;
    }
    var at: ?*dom.Node = e.doc.documentElement();
    const doc_node = e.doc.node;
    while (at) |n| {
        if (n.kind != .element or !mask.mayMatchSubtree(n)) {
            at = n.nextDeepSkipping(doc_node);
            continue;
        }
        if (mask.mayMatchSubjectOwn(n)) {
            e.doc.touchUnder(n);
            at = n.nextDeepSkipping(doc_node);
            continue;
        }
        at = n.nextDeep(doc_node);
    }
}

fn layersSeqEqual(v: @import("media.zig").Viewport, prev: []const *const Sheet, next: []const *const Sheet) bool {
    var pi: usize = 0;
    var pl: usize = 0;
    var ni: usize = 0;
    var nl: usize = 0;
    while (true) {
        while (pi < prev.len and (!prev[pi].active(v) or pl >= prev[pi].layers.len)) {
            pi += 1;
            pl = 0;
        }
        while (ni < next.len and (!next[ni].active(v) or nl >= next[ni].layers.len)) {
            ni += 1;
            nl = 0;
        }
        if (pi == prev.len or ni == next.len) return pi == prev.len and ni == next.len;
        if (!std.mem.eql(u8, prev[pi].layers[pl], next[ni].layers[nl])) return false;
        pl += 1;
        nl += 1;
    }
}

fn keyframesEqual(e: *const Engine, prev: []const *const Sheet, next: []const *const Sheet) bool {
    if (!e.any_animations_seen and !e.anim.busy()) return true;
    const v = e.viewport;
    var pi: usize = 0;
    var pk: usize = 0;
    var ni: usize = 0;
    var nk: usize = 0;
    while (true) {
        while (pi < prev.len and !prev[pi].active(v)) : (pi += 1) {}
        while (pi < prev.len and pk < prev[pi].keyframes.len and prev[pi].keyframes[pk].cond != null and !prev[pi].keyframes[pk].cond.?.matches(v)) : (pk += 1) {}
        if (pi < prev.len and pk >= prev[pi].keyframes.len) {
            pi += 1;
            pk = 0;
            continue;
        }
        while (ni < next.len and !next[ni].active(v)) : (ni += 1) {}
        while (ni < next.len and nk < next[ni].keyframes.len and next[ni].keyframes[nk].cond != null and !next[ni].keyframes[nk].cond.?.matches(v)) : (nk += 1) {}
        if (ni < next.len and nk >= next[ni].keyframes.len) {
            ni += 1;
            nk = 0;
            continue;
        }
        if (pi == prev.len or ni == next.len) return pi == prev.len and ni == next.len;
        const a = &prev[pi].keyframes[pk];
        const b = &next[ni].keyframes[nk];
        if (!std.mem.eql(u8, a.name, b.name) or a.frames.len != b.frames.len) return false;
        for (a.frames, b.frames) |fa, fb| {
            if (fa.at != fb.at or fa.decls != fb.decls) return false;
        }
        pk += 1;
        nk += 1;
    }
}

fn propsSeqEqual(prev: []const *const Sheet, next: []const *const Sheet) bool {
    var pi: usize = 0;
    var pp: usize = 0;
    var ni: usize = 0;
    var np: usize = 0;
    while (true) {
        while (pi < prev.len and pp >= prev[pi].properties.len) {
            pi += 1;
            pp = 0;
        }
        while (ni < next.len and np >= next[ni].properties.len) {
            ni += 1;
            np = 0;
        }
        if (pi == prev.len or ni == next.len) return pi == prev.len and ni == next.len;
        const a = prev[pi].properties[pp];
        const b = next[ni].properties[np];
        if (a.inherits != b.inherits or !std.mem.eql(u8, a.name, b.name)) return false;
        if ((a.initial == null) != (b.initial == null)) return false;
        if (a.initial) |ai| if (!std.mem.eql(u8, std.mem.sliceAsBytes(ai), std.mem.sliceAsBytes(b.initial.?))) return false;
        pp += 1;
        np += 1;
    }
}

fn recordSheetIntoMask(e: *const Engine, s: *const Sheet, mask: *rule_index.SubjectMask) void {
    if (!s.active(e.viewport)) return;
    const pos = @import("rule_index_pos.zig");
    for (s.rules) |*r| {
        if (r.cond) |c| if (!c.matches(e.viewport)) continue;
        for (r.selectors) |*selector| {
            if (selector.pseudo == .other) continue;
            if (selector.pseudo == .slotted or selector.pseudo == .part or rule_index.isHostRule(selector) or selector.compounds.len == 0) {
                mask.universal = true;
                return;
            }
            const anc = if (e.doc.quirks) 0 else pos.selectorAncestorBloom(selector);
            mask.record(selector.compounds[selector.compounds.len - 1].simples, anc);
        }
    }
}

/// Incrementally updates styles after sheet removal, replacement, or reordering
/// without `doc.touchStyle()` / `restyleAll()`. Rebuilds `e.index` immediately so
/// subsequent incremental flushes remain valid.
pub fn tryDiffSheets(e: *Engine, prev: []const *const Sheet, next: []const *const Sheet) bool {
    if (e.generation == 0 or e.index_dirty or e.index == null or e.doc.dirty_all) return false;
    if (!layersSeqEqual(e.viewport, prev, next) or !keyframesEqual(e, prev, next) or !propsSeqEqual(prev, next)) return false;

    var diff_mask: rule_index.SubjectMask = .{};
    var i: usize = 0;
    var j: usize = 0;
    while (i < prev.len and j < next.len) {
        if (prev[i] == next[j]) {
            i += 1;
            j += 1;
            continue;
        }
        var advance_prev: ?usize = null;
        for (i + 1..prev.len) |pi| {
            if (prev[pi] == next[j]) {
                advance_prev = pi;
                break;
            }
        }
        var advance_next: ?usize = null;
        for (j + 1..next.len) |nj| {
            if (next[nj] == prev[i]) {
                advance_next = nj;
                break;
            }
        }
        const skip_prev_dist = if (advance_prev) |pi| pi - i else std.math.maxInt(usize);
        const skip_next_dist = if (advance_next) |nj| nj - j else std.math.maxInt(usize);
        if (skip_prev_dist < skip_next_dist) {
            while (i < advance_prev.?) : (i += 1) recordSheetIntoMask(e, prev[i], &diff_mask);
        } else if (skip_next_dist < std.math.maxInt(usize)) {
            while (j < advance_next.?) : (j += 1) recordSheetIntoMask(e, next[j], &diff_mask);
        } else {
            recordSheetIntoMask(e, prev[i], &diff_mask);
            recordSheetIntoMask(e, next[j], &diff_mask);
            i += 1;
            j += 1;
        }
    }
    while (i < prev.len) : (i += 1) recordSheetIntoMask(e, prev[i], &diff_mask);
    while (j < next.len) : (j += 1) recordSheetIntoMask(e, next[j], &diff_mask);

    const prev_uses_has = e.index.?.uses_has;
    e.index_dirty = true;
    ensureIndex(e, false) catch return false;
    scopes.bumpShareGen(e);
    const new_uses_has = if (e.index) |*ix| ix.uses_has else false;
    invalidateByMask(e, prev_uses_has or new_uses_has, &diff_mask);
    return true;
}
