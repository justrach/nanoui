//! Literal ASCII substring prefilter extractor for compiled RegExp ASTs.

const std = @import("std");
const rp = @import("regexp_parse.zig");

pub const ReqLit = struct {
    ascii: []const u8 = &.{},
    max_prefix: ?u32 = null,
};

fn maxLen(n: *const rp.Node, unicode_mode: bool) ?u32 {
    return switch (n.*) {
        .empty, .line_start, .line_end, .word_boundary, .look => 0,
        .char => |cp| if (cp <= 0xFFFF) 1 else 2,
        .any, .class => if (unicode_mode) 2 else 1,
        .group => |g| maxLen(g.body, unicode_mode),
        .seq => |items| blk: {
            var sum: u32 = 0;
            for (items) |it| {
                const m = maxLen(it, unicode_mode) orelse return null;
                sum = std.math.add(u32, sum, m) catch return null;
            }
            break :blk sum;
        },
        .alt => |branches| blk: {
            var best: u32 = 0;
            for (branches) |br| {
                const m = maxLen(br, unicode_mode) orelse return null;
                if (m > best) best = m;
            }
            break :blk best;
        },
        .repeat => |r| blk: {
            if (r.max == std.math.maxInt(u32)) return null;
            if (r.max == 0) return 0;
            const b = maxLen(r.body, unicode_mode) orelse return null;
            break :blk std.math.mul(u32, b, r.max) catch null;
        },
        .backref, .named_backref => null,
    };
}

fn addOpt(a: ?u32, b: ?u32) ?u32 {
    const av = a orelse return null;
    const bv = b orelse return null;
    return std.math.add(u32, av, bv) catch null;
}

const State = struct {
    a: std.mem.Allocator,
    unicode_mode: bool,
    cur: std.ArrayList(u8) = .empty,
    cur_prefix: ?u32 = 0,
    prefix: ?u32 = 0,
    best: std.ArrayList(u8) = .empty,
    best_prefix: ?u32 = null,

    fn isBetter(cand_len: usize, cand_bounded: bool, best_len: usize, best_bounded: bool) bool {
        if (cand_len < 2) return false;
        if (best_len < 2) return true;
        if (cand_bounded != best_bounded) {
            if (cand_len == best_len) return cand_bounded;
            if (cand_len >= 3 and best_len >= 3) return cand_bounded;
        }
        return cand_len > best_len;
    }

    fn flush(s: *State) std.mem.Allocator.Error!void {
        if (isBetter(s.cur.items.len, s.cur_prefix != null, s.best.items.len, s.best_prefix != null)) {
            s.best.clearRetainingCapacity();
            try s.best.appendSlice(s.a, s.cur.items);
            s.best_prefix = s.cur_prefix;
        }
        s.cur.clearRetainingCapacity();
    }

    fn addNonLit(s: *State, width: ?u32) std.mem.Allocator.Error!void {
        try s.flush();
        s.prefix = addOpt(s.prefix, width);
    }

    fn pushAscii(s: *State, ch: u8) std.mem.Allocator.Error!void {
        if (s.cur.items.len == 0) s.cur_prefix = s.prefix;
        try s.cur.append(s.a, ch);
        s.prefix = addOpt(s.prefix, 1);
    }

    fn walk(s: *State, n: *const rp.Node) std.mem.Allocator.Error!void {
        switch (n.*) {
            .empty => {},
            .char => |cp| {
                if (cp < 0x80) {
                    try s.pushAscii(@intCast(cp));
                } else {
                    try s.addNonLit(if (cp <= 0xFFFF) 1 else 2);
                }
            },
            .seq => |items| {
                for (items) |it| try s.walk(it);
            },
            .group => |g| try s.walk(g.body),
            .repeat => |r| {
                if (r.min == 1 and r.max == 1) {
                    try s.walk(r.body);
                } else if (r.min >= 1 and r.body.* == .char and r.body.char < 0x80) {
                    const copies: u32 = @min(r.min, 16);
                    var i: u32 = 0;
                    while (i < copies) : (i += 1) {
                        try s.pushAscii(@intCast(r.body.char));
                    }
                    if (r.max > copies) {
                        const rem: ?u32 = if (r.max == std.math.maxInt(u32)) null else (r.max - copies);
                        try s.addNonLit(rem);
                    }
                } else {
                    try s.addNonLit(maxLen(n, s.unicode_mode));
                }
            },
            else => try s.addNonLit(maxLen(n, s.unicode_mode)),
        }
    }
};

/// Extracts the longest/best required ASCII substring literal (length >= 2) along
/// with its optional maximum prefix code-unit count, for SIMD prefiltering.
pub fn extract(a: std.mem.Allocator, root: *const rp.Node, flags: rp.Flags, unicode_mode: bool) std.mem.Allocator.Error!ReqLit {
    if (flags.ignore_case) return .{};
    var st = State{ .a = a, .unicode_mode = unicode_mode };
    try st.walk(root);
    try st.flush();
    if (st.best.items.len < 2) return .{};
    return .{ .ascii = try a.dupe(u8, st.best.items), .max_prefix = st.best_prefix };
}
