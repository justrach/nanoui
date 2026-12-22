//! Conjunctive subject filter (`SubjectMask` / `RuleReq`) for positional and
//! sibling-dependent CSS selector tracking (`NanoUI.Speedometer3Model` Theorem 79).
const std = @import("std");
const dom = @import("../dom.zig");
const sel = @import("selectors.zig");
const perf = @import("../perf_rules.zig");

pub const RuleReq = struct {
    id_bit: u64 = 0,
    class_mask: u64 = 0,
    tag_bit: u64 = 0,
    attr_mask: u64 = 0,
    anc_mask: u64 = 0,
};

pub const SubjectMask = struct {
    pub const max_reqs = 24;
    reqs: [max_reqs]RuleReq = @splat(.{}),
    len: u8 = 0,
    any_id: u64 = 0,
    any_class: u64 = 0,
    any_tag: u64 = 0,
    any_attr: u64 = 0,
    any_anc: u64 = 0,
    ov_id: u64 = 0,
    ov_class: u64 = 0,
    ov_tag: u64 = 0,
    ov_attr: u64 = 0,
    ov_anc: u64 = 0,
    has_unconstrained_subj: bool = false,
    universal: bool = false,

    pub fn record(self: *SubjectMask, subject: []const sel.Simple, ancestor_bloom: u64) void {
        var r: RuleReq = .{ .anc_mask = ancestor_bloom };
        for (subject) |s| switch (s) {
            .id => |id| r.id_bit |= perf.attrBit(id),
            .class => |c| r.class_mask |= perf.classBit(c),
            .tag => |t| r.tag_bit |= perf.attrBit(t),
            .attr => |a| r.attr_mask |= perf.attrBit(a.lower),
            else => {},
        };
        if ((r.id_bit | r.class_mask | r.tag_bit | r.attr_mask) == 0) {
            self.has_unconstrained_subj = true;
            if (r.anc_mask == 0) {
                self.universal = true;
                return;
            }
        }
        for (self.reqs[0..self.len]) |ex| {
            if (std.meta.eql(ex, r)) return;
        }
        if (self.len < max_reqs) {
            self.reqs[self.len] = r;
            self.len += 1;
            self.any_id |= r.id_bit;
            self.any_class |= r.class_mask;
            self.any_tag |= r.tag_bit;
            self.any_attr |= r.attr_mask;
            self.any_anc |= r.anc_mask;
            return;
        }
        if (r.id_bit != 0) self.ov_id |= r.id_bit else if (r.class_mask != 0) self.ov_class |= r.class_mask else if (r.tag_bit != 0) self.ov_tag |= r.tag_bit else if (r.attr_mask != 0) self.ov_attr |= r.attr_mask else self.ov_anc |= r.anc_mask;
    }

    pub fn mergeFrom(self: *SubjectMask, other: *const SubjectMask) void {
        if (other.universal) {
            self.universal = true;
            return;
        }
        if (other.has_unconstrained_subj) self.has_unconstrained_subj = true;
        self.ov_id |= other.ov_id;
        self.ov_class |= other.ov_class;
        self.ov_tag |= other.ov_tag;
        self.ov_attr |= other.ov_attr;
        self.ov_anc |= other.ov_anc;
        for (other.reqs[0..other.len]) |r| {
            var exists = false;
            for (self.reqs[0..self.len]) |ex| {
                if (std.meta.eql(ex, r)) {
                    exists = true;
                    break;
                }
            }
            if (exists) continue;
            if (self.len < max_reqs) {
                self.reqs[self.len] = r;
                self.len += 1;
                self.any_id |= r.id_bit;
                self.any_class |= r.class_mask;
                self.any_tag |= r.tag_bit;
                self.any_attr |= r.attr_mask;
                self.any_anc |= r.anc_mask;
            } else {
                if (r.id_bit != 0) self.ov_id |= r.id_bit else if (r.class_mask != 0) self.ov_class |= r.class_mask else if (r.tag_bit != 0) self.ov_tag |= r.tag_bit else if (r.attr_mask != 0) self.ov_attr |= r.attr_mask else self.ov_anc |= r.anc_mask;
            }
        }
    }

    pub inline fn mayMatchSubtree(self: *const SubjectMask, n: *const dom.Node) bool {
        if (self.universal or self.has_unconstrained_subj or self.ov_anc != 0) return true;
        if ((self.ov_id | self.ov_class | self.ov_tag | self.ov_attr) != 0) {
            if (self.ov_id != 0 and n.has_id) return true;
            if ((self.ov_class & n.subtree_class_bloom) != 0 or (self.ov_tag & n.subtree_tag_bloom) != 0 or (self.ov_attr & n.subtree_attr_bloom) != 0) return true;
        }
        if (self.len == 0) return false;
        const id_ok = self.any_id != 0 and n.has_id;
        if (!id_ok and ((n.subtree_class_bloom & self.any_class) | (n.subtree_tag_bloom & self.any_tag) | (n.subtree_attr_bloom & self.any_attr)) == 0) return false;
        for (self.reqs[0..self.len]) |r| {
            if (r.id_bit != 0 and !n.has_id) continue;
            if ((n.subtree_tag_bloom & r.tag_bit) != r.tag_bit) continue;
            if ((n.subtree_class_bloom & r.class_mask) != r.class_mask) continue;
            if ((n.subtree_attr_bloom & r.attr_mask) != r.attr_mask) continue;
            return true;
        }
        return false;
    }

    pub inline fn mayMatch(self: *const SubjectMask, n: *const dom.Node) bool {
        if (self.universal) return true;
        var low_buf: [64]u8 = undefined;
        const need_tag = (self.any_tag | self.ov_tag) != 0;
        const tag_b: u64 = if (!need_tag) 0 else if (n.ns == .html or n.tag.len > low_buf.len) perf.attrBit(n.tag) else perf.attrBit(std.ascii.lowerString(&low_buf, n.tag));
        if ((self.ov_id | self.ov_class | self.ov_tag | self.ov_attr | self.ov_anc) != 0) {
            if (self.ov_id != 0) if (n.id_attr) |id| if ((self.ov_id & perf.attrBit(id)) != 0) return true;
            if ((self.ov_class & n.class_filter) != 0 or (self.ov_tag & tag_b) != 0 or (self.ov_attr & n.attr_filter) != 0 or (self.ov_anc & n.ancestor_bloom) != 0) return true;
        }
        if (self.len == 0) return false;
        const id_b: u64 = if (self.any_id != 0 and n.id_attr != null) perf.attrBit(n.id_attr.?) else 0;
        if (((id_b & self.any_id) | (n.class_filter & self.any_class) | (tag_b & self.any_tag) | (n.attr_filter & self.any_attr) | (n.ancestor_bloom & self.any_anc)) == 0) return false;
        for (self.reqs[0..self.len]) |r| {
            if ((n.ancestor_bloom & r.anc_mask) != r.anc_mask) continue;
            if ((tag_b & r.tag_bit) != r.tag_bit) continue;
            if ((n.class_filter & r.class_mask) != r.class_mask) continue;
            if ((n.attr_filter & r.attr_mask) != r.attr_mask) continue;
            if ((id_b & r.id_bit) != r.id_bit) continue;
            return true;
        }
        return false;
    }

    /// Tests `n`'s own subject features (`id`, `class`, `tag`, `attr`) without reading `n.ancestor_bloom`.
    pub inline fn mayMatchSubjectOwn(self: *const SubjectMask, n: *const dom.Node) bool {
        if (self.universal or self.has_unconstrained_subj or self.ov_anc != 0) return true;
        const tag_b: u64 = if ((self.any_tag | self.ov_tag) != 0) perf.attrBit(n.tag) else 0;
        if ((self.ov_id | self.ov_class | self.ov_tag | self.ov_attr) != 0) {
            if (self.ov_id != 0) if (n.id_attr) |id| if ((self.ov_id & perf.attrBit(id)) != 0) return true;
            if ((self.ov_class & n.class_filter) != 0 or (self.ov_tag & tag_b) != 0 or (self.ov_attr & n.attr_filter) != 0) return true;
        }
        if (self.len == 0) return false;
        const id_b: u64 = if (self.any_id != 0 and n.id_attr != null) perf.attrBit(n.id_attr.?) else 0;
        if (((id_b & self.any_id) | (n.class_filter & self.any_class) | (tag_b & self.any_tag) | (n.attr_filter & self.any_attr)) == 0) return false;
        for (self.reqs[0..self.len]) |r| {
            if ((tag_b & r.tag_bit) != r.tag_bit) continue;
            if ((n.class_filter & r.class_mask) != r.class_mask) continue;
            if ((n.attr_filter & r.attr_mask) != r.attr_mask) continue;
            if ((id_b & r.id_bit) != r.id_bit) continue;
            return true;
        }
        return false;
    }
};

fn isStatePseudo(p: sel.PseudoClass) bool {
    return switch (p) {
        .hover, .active, .focus, .focus_visible, .focus_within, .checked, .disabled, .enabled, .required, .optional, .placeholder_shown, .read_only, .read_write, .target, .default, .valid, .indeterminate, .modal, .popover_open, .open, .link, .any_link, .visited => true,
        else => false,
    };
}

pub const IndexMeta = struct {
    tree_first_subj: SubjectMask = .{},
    tree_last_subj: SubjectMask = .{},
    tree_empty_subj: SubjectMask = .{},
    tree_next_subj: SubjectMask = .{},
    later_subj: SubjectMask = .{},
    later_left_bloom: u64 = 0,
    later_left_any: bool = false,
    later_left_uses_state: bool = false,
    anc_class_bloom: u64 = 0,
    anc_id_bloom: u64 = 0,
    anc_attr_bloom: u64 = 0,
    anc_mentions_id_attr: bool = false,
    anc_uses_state: bool = false,
    uses_non_inherited_inherit: bool = false,
    has_var_non_inherited: bool = false,
    has_custom_inherit_ident: bool = false,

    fn recordAncCompound(m: *IndexMeta, c: *const sel.Compound) void {
        for (c.simples) |x| switch (x) {
            .class => |cl| m.anc_class_bloom |= perf.classBit(cl),
            .id => |id| m.anc_id_bloom |= perf.attrBit(id),
            .attr => |at| {
                m.anc_attr_bloom |= perf.attrBit(at.lower);
                if (std.mem.eql(u8, at.lower, "id")) m.anc_mentions_id_attr = true;
            },
            .lang => m.anc_attr_bloom |= perf.attrBit("lang"),
            .pseudo => |p| if (isStatePseudo(p)) {
                m.anc_uses_state = true;
            },
            .not, .is, .has, .host, .host_context => |l| for (l) |*sub| m.recordAncAllCompounds(sub),
            .nth => |n| for (n.of) |*sub| m.recordAncAllCompounds(sub),
            else => {},
        };
    }

    fn recordAncAllCompounds(m: *IndexMeta, s: *const sel.Selector) void {
        for (s.compounds) |*c| m.recordAncCompound(c);
    }

    fn recordLaterLeft(m: *IndexMeta, c: *const sel.Compound) void {
        var b: u64 = 0;
        var has_state = false;
        for (c.simples) |x| switch (x) {
            .id => |id| b |= perf.attrBit(id),
            .class => |cl| b |= perf.classBit(cl),
            .tag => |t| b |= perf.attrBit(t),
            .attr => |at| b |= perf.attrBit(at.lower),
            .pseudo => |p| if (isStatePseudo(p)) {
                has_state = true;
            },
            .not, .is, .has, .host, .host_context => {
                m.later_left_any = true;
                return;
            },
            .nth => |n| if (n.of.len > 0) {
                m.later_left_any = true;
                return;
            },
            else => {},
        };
        if (has_state) m.later_left_uses_state = true;
        if (b == 0 and !has_state) m.later_left_any = true else m.later_left_bloom |= b;
    }

    fn scanSubForTree(m: *IndexMeta, sub: *const sel.Selector) void {
        for (sub.compounds, 0..) |*c, idx| {
            if (idx > 0) switch (c.combinator) {
                .next => m.tree_next_subj.universal = true,
                .later => {
                    m.later_subj.universal = true;
                    m.later_left_any = true;
                },
                else => {},
            };
            for (c.simples) |x| switch (x) {
                .pseudo => |p| switch (p) {
                    .first_child => m.tree_first_subj.universal = true,
                    .last_child => m.tree_last_subj.universal = true,
                    .only_child => {
                        m.tree_first_subj.universal = true;
                        m.tree_last_subj.universal = true;
                    },
                    .empty => m.tree_empty_subj.universal = true,
                    else => {},
                },
                .nth => |n| {
                    if (n.of.len > 0) {
                        m.later_subj.universal = true;
                        m.later_left_any = true;
                    } else if (n.a == 0 and n.b == 1 and !n.of_type) {
                        if (n.from_end) m.tree_last_subj.universal = true else m.tree_first_subj.universal = true;
                    }
                },
                .not, .is, .has, .host, .host_context => |l| for (l) |*s2| m.scanSubForTree(s2),
                else => {},
            };
        }
    }

    pub fn scanSelector(m: *IndexMeta, selector: *const sel.Selector, ua: bool, anc_bloom: u64) void {
        if (ua or selector.compounds.len == 0) return;
        const subj_idx = selector.compounds.len - 1;
        const subj_simples = selector.compounds[subj_idx].simples;
        for (selector.compounds[0..subj_idx]) |*c| m.recordAncCompound(c);
        for (subj_simples) |x| switch (x) {
            .host, .host_context => |l| for (l) |*sub| m.recordAncAllCompounds(sub),
            .not, .is => |l| for (l) |*sub| {
                if (sub.compounds.len > 1) {
                    for (sub.compounds[0 .. sub.compounds.len - 1]) |*ac| m.recordAncCompound(ac);
                }
            },
            else => {},
        };
        for (selector.compounds, 0..) |*c, idx| {
            if (idx > 0) switch (c.combinator) {
                .next => m.tree_next_subj.record(subj_simples, anc_bloom),
                .later => {
                    m.later_subj.record(subj_simples, anc_bloom);
                    m.recordLaterLeft(&selector.compounds[idx - 1]);
                },
                else => {},
            };
            for (c.simples) |x| switch (x) {
                .pseudo => |p| switch (p) {
                    .first_child => m.tree_first_subj.record(subj_simples, anc_bloom),
                    .last_child => m.tree_last_subj.record(subj_simples, anc_bloom),
                    .only_child => {
                        m.tree_first_subj.record(subj_simples, anc_bloom);
                        m.tree_last_subj.record(subj_simples, anc_bloom);
                    },
                    .empty => m.tree_empty_subj.record(c.simples, 0),
                    else => {},
                },
                .nth => |n| {
                    if (n.of.len > 0) {
                        m.later_subj.universal = true;
                        m.later_left_any = true;
                    } else if (n.a == 0 and n.b == 1 and !n.of_type) {
                        if (n.from_end) m.tree_last_subj.record(subj_simples, anc_bloom) else m.tree_first_subj.record(subj_simples, anc_bloom);
                    }
                },
                .not, .is, .has, .host, .host_context => |l| for (l) |*sub| m.scanSubForTree(sub),
                else => {},
            };
        }
    }

    pub fn scanDecls(m: *IndexMeta, decls: *const @import("sheet.zig").Declarations, ua: bool) void {
        if (ua) return;
        const prop_mod = @import("prop.zig");
        for (decls.items) |d| {
            if (d.prop == .all) {
                if (d.wide == .inherit or d.has_var) m.uses_non_inherited_inherit = true;
            } else if (d.prop == .custom) {
                if (!m.has_custom_inherit_ident) {
                    for (d.value) |tk| if (tk.isIdent("inherit")) {
                        m.has_custom_inherit_ident = true;
                        break;
                    };
                }
            } else if (!prop_mod.isInherited(d.prop)) {
                if (d.wide == .inherit) m.uses_non_inherited_inherit = true else if (d.has_var) m.has_var_non_inherited = true;
            }
        }
    }

    pub fn writeToRuleMeta(m: *const IndexMeta, dst: *@import("../dom_flags.zig").RuleMeta, merge: bool) void {
        const non_inh = m.uses_non_inherited_inherit or (m.has_var_non_inherited and m.has_custom_inherit_ident);
        if (!merge) {
            dst.* = .{
                .first_subj = m.tree_first_subj,
                .last_subj = m.tree_last_subj,
                .empty_subj = m.tree_empty_subj,
                .next_subj = m.tree_next_subj,
                .later_subj = m.later_subj,
                .later_left_bloom = m.later_left_bloom,
                .later_left_any = m.later_left_any,
                .later_left_uses_state = m.later_left_uses_state,
                .anc_class_bloom = m.anc_class_bloom,
                .anc_id_bloom = m.anc_id_bloom,
                .anc_attr_bloom = m.anc_attr_bloom,
                .anc_mentions_id_attr = m.anc_mentions_id_attr,
                .anc_uses_state = m.anc_uses_state,
                .uses_non_inherited_inherit = non_inh,
                .scopes_indexed = false,
            };
            return;
        }
        dst.first_subj.mergeFrom(&m.tree_first_subj);
        dst.last_subj.mergeFrom(&m.tree_last_subj);
        dst.empty_subj.mergeFrom(&m.tree_empty_subj);
        dst.next_subj.mergeFrom(&m.tree_next_subj);
        dst.later_subj.mergeFrom(&m.later_subj);
        dst.later_left_bloom |= m.later_left_bloom;
        dst.later_left_any = dst.later_left_any or m.later_left_any;
        dst.later_left_uses_state = dst.later_left_uses_state or m.later_left_uses_state;
        dst.anc_class_bloom |= m.anc_class_bloom;
        dst.anc_id_bloom |= m.anc_id_bloom;
        dst.anc_attr_bloom |= m.anc_attr_bloom;
        dst.anc_mentions_id_attr = dst.anc_mentions_id_attr or m.anc_mentions_id_attr;
        dst.anc_uses_state = dst.anc_uses_state or m.anc_uses_state;
        dst.uses_non_inherited_inherit = dst.uses_non_inherited_inherit or non_inh;
    }
};
