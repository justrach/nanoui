//! Positional, sibling, and Bloom selector metadata analysis for `rule_index.zig`,
//! enabling inductive cousin style sharing (`style_pos_key` / `style_pos_epoch`).

const sel = @import("selectors.zig");
const perf = @import("../perf_rules.zig");
const rule_index = @import("rule_index.zig");
const Index = rule_index.Index;

pub fn compoundHasPositional(c: *const sel.Compound) bool {
    for (c.simples) |x| switch (x) {
        .nth, .has => return true,
        .pseudo => |p| switch (p) {
            .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type, .empty => return true,
            else => {},
        },
        .not, .is, .host, .host_context => |l| for (l) |*sub| if (selectorHasPositionalOrSibling(sub)) return true,
        else => {},
    };
    return false;
}

pub fn selectorHasPositionalOrSibling(s: *const sel.Selector) bool {
    for (s.compounds, 0..) |*c, idx| {
        if (idx > 0 and (c.combinator == .next or c.combinator == .later)) return true;
        if (compoundHasPositional(c)) return true;
    }
    return false;
}

fn compoundHasAncSib(c: *const sel.Compound) bool {
    for (c.simples) |x| switch (x) {
        .nth => |n| if (n.of.len > 0) return true,
        .has => return true,
        .not, .is, .host, .host_context => |l| for (l) |*sub| {
            for (sub.compounds, 0..) |*sc, idx| {
                if (idx > 0 and (sc.combinator == .next or sc.combinator == .later)) return true;
                if (compoundHasAncSib(sc)) return true;
            }
        },
        else => {},
    };
    return false;
}

pub fn scanAttrAndHas(ix: *Index, selector: *const sel.Selector, ua: bool, before_next_outer: bool) void {
    for (selector.compounds, 0..) |*c, idx| {
        const is_subject = idx + 1 == selector.compounds.len;
        const before_next = before_next_outer or (!is_subject and selector.compounds[idx + 1].combinator == .next);
        if (!ua and idx > 0) switch (c.combinator) {
            .next => {
                ix.uses_next_sibling = true;
                if (before_next) ix.uses_nth_or_type = true;
            },
            .later => ix.uses_later_sibling = true,
            else => {},
        };
        for (c.simples) |x| switch (x) {
            .id => |id| {
                ix.referenced_ids_bloom |= perf.attrBit(id);
                ix.referenced_ids.put(ix.arena.allocator(), id, {}) catch {};
            },
            .attr => |a| {
                ix.attr_filter |= perf.attrBit(a.lower);
                ix.referenced_attrs.put(ix.arena.allocator(), a.lower, {}) catch {};
                if (!ua and before_next) ix.uses_attr_before_next = true;
            },
            .pseudo => |p| {
                if (p == .target) ix.uses_target = true;
                if (!ua) switch (p) {
                    .focus_within => ix.uses_focus_within = true,
                    .first_child => ix.any_first = true,
                    .last_child => ix.any_last = true,
                    .only_child => {
                        ix.any_first = true;
                        ix.any_last = true;
                    },
                    .empty => ix.any_empty = true,
                    .first_of_type, .last_of_type, .only_of_type => ix.uses_nth_or_type = true,
                    else => {},
                };
            },
            .nth => |n| {
                if (!ua) {
                    if (n.a != 0 or n.b != 1 or n.of_type or n.of.len > 0) ix.uses_nth_or_type = true else if (n.from_end) ix.any_last = true else ix.any_first = true;
                }
                if (n.of.len > 0) {
                    ix.uses_later_sibling = true;
                    for (n.of) |*sub| scanAttrAndHas(ix, sub, ua, before_next);
                }
            },
            .not, .is, .host, .host_context => |l| for (l) |*sub| scanAttrAndHas(ix, sub, ua, before_next),
            .has => |l| {
                if (!ua) ix.uses_has = true;
                for (l) |*sub| scanAttrAndHas(ix, sub, ua, before_next);
            },
            else => {},
        };
    }
    for (selector.slotted) |*sub| scanAttrAndHas(ix, sub, ua, false);
}

fn recordChainPositional(
    ix: *Index,
    selector: *const sel.Selector,
    chain_start: usize,
    chain_end: usize,
    chain_anc_bloom: u64,
    unshare_mask: *rule_index.SubjectMask,
    unshare_subj: []const sel.Simple,
    unshare_bloom: u64,
) void {
    const chain_subj_idx = chain_end - 1;
    const chain_subj = selector.compounds[chain_subj_idx].simples;
    for (selector.compounds[chain_start..chain_end], chain_start..) |*c, idx| {
        const is_chain_subj = idx == chain_subj_idx;
        const before_next = !is_chain_subj and selector.compounds[idx + 1].combinator == .next;
        if (idx > chain_start) switch (c.combinator) {
            .next => {
                ix.next_subj.record(chain_subj, chain_anc_bloom);
                if (!is_chain_subj or idx > chain_start + 1) unshare_mask.record(unshare_subj, unshare_bloom);
            },
            .later => unshare_mask.record(unshare_subj, unshare_bloom),
            else => {},
        };
        for (c.simples) |x| switch (x) {
            .pseudo => |p| switch (p) {
                .first_of_type, .last_of_type, .only_of_type => unshare_mask.record(unshare_subj, unshare_bloom),
                .first_child => {
                    ix.first_subj.record(chain_subj, chain_anc_bloom);
                    if (before_next) unshare_mask.record(unshare_subj, unshare_bloom);
                },
                .last_child => {
                    ix.last_subj.record(chain_subj, chain_anc_bloom);
                    if (before_next) unshare_mask.record(unshare_subj, unshare_bloom);
                },
                .only_child => {
                    ix.first_subj.record(chain_subj, chain_anc_bloom);
                    ix.last_subj.record(chain_subj, chain_anc_bloom);
                    if (before_next) unshare_mask.record(unshare_subj, unshare_bloom);
                },
                .empty => {
                    ix.empty_subj.record(chain_subj, chain_anc_bloom);
                    if (before_next) unshare_mask.record(unshare_subj, unshare_bloom);
                },
                else => {},
            },
            .nth => |n| {
                if (n.a != 0 or n.b != 1 or n.of_type or n.of.len > 0 or before_next) {
                    unshare_mask.record(unshare_subj, unshare_bloom);
                } else if (n.from_end) {
                    ix.last_subj.record(chain_subj, chain_anc_bloom);
                } else {
                    ix.first_subj.record(chain_subj, chain_anc_bloom);
                }
            },
            .not, .is => |l| for (l) |*sub| {
                recordSubPositional(ix, sub, chain_subj, chain_anc_bloom, unshare_mask, unshare_subj, unshare_bloom, !before_next);
            },
            .host, .host_context => |l| for (l) |*sub| {
                if (selectorHasPositionalOrSibling(sub)) unshare_mask.record(unshare_subj, unshare_bloom);
            },
            else => {},
        };
    }
}

pub fn scanSelector(ix: *Index, selector: *const sel.Selector, ua: bool, anc_bloom: u64) void {
    scanAttrAndHas(ix, selector, ua, false);
    if (ua or selector.compounds.len == 0) return;
    const subj_idx = selector.compounds.len - 1;
    const subj_simples = selector.compounds[subj_idx].simples;
    var subj_chain_start: usize = subj_idx;
    while (subj_chain_start > 0) {
        const comb = selector.compounds[subj_chain_start].combinator;
        if (comb != .next and comb != .later) break;
        subj_chain_start -= 1;
    }
    var has_anc_pos = false;
    var has_anc_host_pos = false;
    var c_end: usize = subj_chain_start;
    while (c_end > 0) {
        var c_start: usize = c_end - 1;
        while (c_start > 0) {
            const comb = selector.compounds[c_start].combinator;
            if (comb != .next and comb != .later) break;
            c_start -= 1;
        }
        const chain_sib = c_end - c_start > 1;
        if (chain_sib) ix.uses_ancestor_sib = true;
        var chain_pos = chain_sib;
        for (selector.compounds[c_start..c_end]) |*ac| {
            if (compoundHasPositional(ac)) chain_pos = true;
            if (compoundHasAncSib(ac)) ix.uses_ancestor_sib = true;
            for (ac.simples) |sx| switch (sx) {
                .host, .host_context => |l| for (l) |*sub| if (selectorHasPositionalOrSibling(sub)) {
                    has_anc_host_pos = true;
                },
                else => {},
            };
        }
        if (chain_pos) {
            has_anc_pos = true;
            // Proper-ancestor unshareable positional predicates preserve sibling equality
            // (`n.parent == entry.parent`), so restrict only the subject to sibling sharing
            // rather than poisoning ancestor compounds into `ix.unshareable_subj`.
            recordChainPositional(ix, selector, c_start, c_end, selectorPrefixAncestorBloom(selector, c_end), &ix.cousin_unshare_subj, subj_simples, anc_bloom);
        }
        c_end = c_start;
    }
    if (has_anc_pos) {
        ix.uses_ancestor_positional = true;
        ix.anc_pos_subj.record(subj_simples, anc_bloom);
    }
    if (has_anc_host_pos) ix.unshareable_subj.record(subj_simples, anc_bloom);
    recordChainPositional(ix, selector, subj_chain_start, selector.compounds.len, anc_bloom, &ix.unshareable_subj, subj_simples, anc_bloom);
}

fn recordSubPositional(
    ix: *Index,
    sub: *const sel.Selector,
    subj_simples: []const sel.Simple,
    anc_bloom: u64,
    unshare_mask: *rule_index.SubjectMask,
    unshare_subj: []const sel.Simple,
    unshare_bloom: u64,
    allow_shareable: bool,
) void {
    if (!selectorHasPositionalOrSibling(sub)) return;
    if (!allow_shareable or sub.compounds.len != 1) {
        unshare_mask.record(unshare_subj, unshare_bloom);
        return;
    }
    for (sub.compounds[0].simples) |sx| switch (sx) {
        .pseudo => |p| switch (p) {
            .first_child => ix.first_subj.record(subj_simples, anc_bloom),
            .last_child => ix.last_subj.record(subj_simples, anc_bloom),
            .only_child => {
                ix.first_subj.record(subj_simples, anc_bloom);
                ix.last_subj.record(subj_simples, anc_bloom);
            },
            .empty => ix.empty_subj.record(subj_simples, anc_bloom),
            .first_of_type, .last_of_type, .only_of_type => unshare_mask.record(unshare_subj, unshare_bloom),
            else => {},
        },
        .nth => |n| {
            if (n.a != 0 or n.b != 1 or n.of_type or n.of.len > 0) {
                unshare_mask.record(unshare_subj, unshare_bloom);
            } else if (n.from_end) {
                ix.last_subj.record(subj_simples, anc_bloom);
            } else {
                ix.first_subj.record(subj_simples, anc_bloom);
            }
        },
        .has => unshare_mask.record(unshare_subj, unshare_bloom),
        .not, .is => |l2| for (l2) |*s2| recordSubPositional(ix, s2, subj_simples, anc_bloom, unshare_mask, unshare_subj, unshare_bloom, allow_shareable),
        .host, .host_context => unshare_mask.record(unshare_subj, unshare_bloom),
        else => {},
    };
}

pub fn selectorPrefixAncestorBloom(s: *const sel.Selector, chain_end: usize) u64 {
    if (chain_end <= 1 or s.pseudo == .slotted or s.pseudo == .part) return 0;
    for (s.compounds[0..chain_end]) |c| for (c.simples) |x| switch (x) {
        .host, .host_context => return 0,
        else => {},
    };
    var bloom: u64 = 0;
    var i: usize = chain_end - 1;
    while (i > 0) {
        const comb = s.compounds[i].combinator;
        switch (comb) {
            .child, .descendant => {
                i -= 1;
                for (s.compounds[i].simples) |x| switch (x) {
                    .tag => |t| bloom |= perf.attrBit(t),
                    .id => |id| bloom |= perf.attrBit(id),
                    .class => |c| bloom |= perf.classBit(c),
                    else => {},
                };
            },
            .next, .later => i -= 1,
        }
    }
    return bloom;
}

pub fn selectorAncestorBloom(s: *const sel.Selector) u64 {
    return selectorPrefixAncestorBloom(s, s.compounds.len);
}

pub fn selectorSubjectAttrBloom(s: *const sel.Selector) u64 {
    if (s.compounds.len == 0) return 0;
    var bloom: u64 = 0;
    for (s.compounds[s.compounds.len - 1].simples) |x| switch (x) {
        .attr => |a| bloom |= perf.attrBit(a.lower),
        else => {},
    };
    return bloom;
}
