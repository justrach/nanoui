//! Per-document 16-entry HTML fragment cache (8 sets × 2 ways) for
//! `parseFragmentWith`. Prototypes live untouched in `doc.arena`: both storing
//! and looking up deep-clone the fragment so caller mutations stay isolated.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const tables = @import("fast_fragment_tables.zig");

const num_sets = 8;
const num_ways = 2;
const num_seen = 64;
const min_source_len = 16;
const max_source_len = 16384;
const max_cached_nodes = 512;

const Entry = struct {
    hash: u64 = 0,
    source: []const u8 = "",
    ctx_tag: []const u8 = "",
    ctx_is_elem: bool = false,
    proto: ?*dom.Node = null,
};

const Cache = struct {
    sets: [num_sets][num_ways]Entry = @splat(@splat(.{})),
    rr: [num_sets]u8 = @splat(0),
    seen: [num_seen]u64 = @splat(0),
};

fn canCacheContext(context: *const dom.Node, source: []const u8, scripting: bool) bool {
    if (!scripting) return false;
    if (source.len < min_source_len or source.len > max_source_len) return false;
    if (context.is_shadow) return false;
    if (context.kind != .fragment and (context.kind != .element or context.ns != .html)) return false;
    if (tables.hasFormAncestor(context) or tables.hasSelectAncestor(context)) return false;
    return true;
}

fn keyHash(source: []const u8, ctx_is_elem: bool, ctx_tag: []const u8) u64 {
    var h = std.hash.Wyhash.init(0xf4a6c);
    h.update(std.mem.asBytes(&ctx_is_elem));
    h.update(ctx_tag);
    h.update("\x00");
    h.update(source);
    return h.final();
}

fn cacheOf(doc: *dom.Document) ?*Cache {
    if (doc.frag_cache) |p| return @ptrCast(@alignCast(p));
    return null;
}

/// Returns a fresh clone of a cached parsed fragment, or null on miss.
pub fn lookup(doc: *dom.Document, context: *const dom.Node, source: []const u8, scripting: bool) Allocator.Error!?*dom.Node {
    if (!canCacheContext(context, source, scripting)) return null;
    const c = cacheOf(doc) orelse return null;
    const ctx_is_elem = context.kind == .element;
    const ctx_tag = if (ctx_is_elem) context.tag else "";
    const h = keyHash(source, ctx_is_elem, ctx_tag);
    const set_idx = @as(usize, @truncate(h)) & (num_sets - 1);
    for (&c.sets[set_idx]) |*e| {
        if (e.proto) |proto| {
            if (e.hash == h and e.ctx_is_elem == ctx_is_elem and
                std.mem.eql(u8, e.ctx_tag, ctx_tag) and std.mem.eql(u8, e.source, source))
            {
                return try cloneFragment(doc, proto);
            }
        }
    }
    return null;
}

/// Stores an untouched clone of `fragment` as a cached prototype when eligible.
pub fn store(doc: *dom.Document, context: *const dom.Node, source: []const u8, fragment: *dom.Node, scripting: bool) Allocator.Error!void {
    if (!canCacheContext(context, source, scripting)) return;

    const c = cacheOf(doc) orelse blk: {
        const made = try doc.arena.create(Cache);
        made.* = .{};
        doc.frag_cache = made;
        break :blk made;
    };

    const ctx_is_elem = context.kind == .element;
    const ctx_tag = if (ctx_is_elem) context.tag else "";
    const h = keyHash(source, ctx_is_elem, ctx_tag);
    const tag_h = if (h == 0) @as(u64, 1) else h;
    const seen_idx = @as(usize, @truncate(tag_h >> 3)) & (num_seen - 1);
    if (c.seen[seen_idx] != tag_h) {
        c.seen[seen_idx] = tag_h;
        return;
    }

    const set_idx = @as(usize, @truncate(h)) & (num_sets - 1);
    for (&c.sets[set_idx]) |*e| {
        if (e.proto != null and e.hash == h and e.ctx_is_elem == ctx_is_elem and
            std.mem.eql(u8, e.ctx_tag, ctx_tag) and std.mem.eql(u8, e.source, source))
        {
            return;
        }
    }

    var rem: usize = max_cached_nodes;
    if (!canStoreNode(fragment, &rem)) return;

    const proto = try cloneFragment(doc, fragment);
    const duped_source = try doc.arena.dupe(u8, source);
    const duped_tag = if (ctx_tag.len > 0) try doc.arena.dupe(u8, ctx_tag) else "";

    for (&c.sets[set_idx]) |*e| {
        if (e.proto == null) {
            e.* = .{ .hash = h, .source = duped_source, .ctx_tag = duped_tag, .ctx_is_elem = ctx_is_elem, .proto = proto };
            return;
        }
    }
    const way = c.rr[set_idx] & (num_ways - 1);
    c.rr[set_idx] +%= 1;
    c.sets[set_idx][way] = .{ .hash = h, .source = duped_source, .ctx_tag = duped_tag, .ctx_is_elem = ctx_is_elem, .proto = proto };
}

fn canStoreNode(root: *const dom.Node, rem: *usize) bool {
    var stack: [64]*const dom.Node = undefined;
    var sp: usize = 0;
    var at: ?*const dom.Node = root;
    while (at) |n| {
        if (rem.* == 0) return false;
        rem.* -= 1;
        if (n.is_shadow or n.shadow_root != null) return false;
        if (n.template_content) |tc| {
            if (!canStoreNode(tc, rem)) return false;
        }
        if (n.first_child) |fc| {
            if (n.next) |nx| {
                if (sp >= stack.len) return false;
                stack[sp] = nx;
                sp += 1;
            }
            at = fc;
        } else if (n.next) |nx| {
            at = nx;
        } else if (sp > 0) {
            sp -= 1;
            at = stack[sp];
        } else {
            at = null;
        }
    }
    return true;
}

inline fn appendChildFast(parent: *dom.Node, child: *dom.Node) void {
    child.parent = parent;
    child.prev = parent.last_child;
    if (parent.last_child) |last| last.next = child else parent.first_child = child;
    parent.last_child = child;
    parent.children_gen +%= 1;
}

fn cloneNodeShallow(arena: Allocator, doc: *dom.Document, src: *const dom.Node) Allocator.Error!*dom.Node {
    const copy = try arena.create(dom.Node);
    copy.* = .{
        .kind = src.kind,
        .doc = doc,
        .tag = src.tag,
        .ns = src.ns,
        .html_tag = src.html_tag,
        .data = src.data,
        .id_attr = src.id_attr,
        .class_attr = src.class_attr,
        .class_filter = src.class_filter,
        .attr_filter = src.attr_filter,
        .subtree_class_bloom = src.subtree_class_bloom,
        .subtree_attr_bloom = src.subtree_attr_bloom,
        .subtree_tag_bloom = src.subtree_tag_bloom,
        .class_src = src.class_src,
        .class_src_len = src.class_src_len,
        .class_single = src.class_single,
        .subtree_has_inline_inherit = src.subtree_has_inline_inherit,
        .has_resource = src.has_resource,
        .has_id = src.has_id,
        .has_insertion_work = src.has_insertion_work,
        .has_on_attr = src.has_on_attr,
        .value = src.value,
        .checked = src.checked,
        .selected = src.selected,
    };
    if (src.attrs.items.len > 0) {
        const copied = try arena.alloc(dom.Attr, src.attrs.items.len);
        @memcpy(copied, src.attrs.items);
        copy.attrs = .fromOwnedSlice(copied);
    }
    return copy;
}

fn cloneFragment(doc: *dom.Document, orig_root: *const dom.Node) Allocator.Error!*dom.Node {
    const arena = doc.arena;
    const root_copy = try cloneNodeShallow(arena, doc, orig_root);
    var from_cur: *const dom.Node = orig_root;
    var to_cur: *dom.Node = root_copy;
    var child_opt = orig_root.first_child;
    while (true) {
        if (child_opt) |src_child| {
            const c_copy = try cloneNodeShallow(arena, doc, src_child);
            if (src_child.template_content) |tc| {
                c_copy.template_content = try cloneFragment(doc, tc);
            }
            appendChildFast(to_cur, c_copy);
            if (src_child.first_child) |grandchild| {
                from_cur = src_child;
                to_cur = c_copy;
                child_opt = grandchild;
            } else {
                child_opt = src_child.next;
            }
        } else {
            if (from_cur == orig_root) break;
            child_opt = from_cur.next;
            from_cur = from_cur.parent.?;
            to_cur = to_cur.parent.?;
        }
    }
    return root_copy;
}
