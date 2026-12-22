//! Character predicates shared by the regexp VM and its candidate-position scans.
//! ASCII class membership is precomputed; other units use the compiled ranges.
const std = @import("std");
const rc = @import("regexp_compile.zig");

pub fn isWordUnit(c: u32) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

pub fn isLineTerm(c: u32) bool {
    return c == '\n' or c == '\r' or c == 0x2028 or c == 0x2029;
}

pub fn classHas(cl: *const rc.Class, cp: u32) bool {
    if (cp < 128) return (cl.ascii[cp >> 6] >> @intCast(cp & 63)) & 1 != 0;
    var lo: usize = 0;
    var hi: usize = cl.ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = cl.ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else return !cl.negate;
    }
    return cl.negate;
}

pub fn followPc(insts: []const rc.Inst, start: u32) u32 {
    var fpc = start;
    var hops: u8 = 0;
    while (fpc < insts.len and hops < 8) : (hops += 1) {
        switch (insts[fpc]) {
            .save, .reset_caps => fpc += 1,
            .jmp => |t| fpc = t,
            else => break,
        }
    }
    if (fpc < insts.len and insts[fpc] == .single_loop and insts[fpc].single_loop.min >= 1 and fpc + 1 < insts.len) {
        return fpc + 1;
    }
    return fpc;
}

/// Highest position `p` in `[low, cur)` where `insts[fpc]` can match, or `null` if none.
pub fn prevRangePos(comptime Unit: type, prog: *const rc.Program, text: []const Unit, fpc: u32, low: u32, cur: u32) ?u32 {
    if (fpc >= prog.insts.len) return cur - 1;
    return switch (prog.insts[fpc]) {
        .char => |c| {
            if (Unit == u8) {
                if (c >= 0x100) return null;
                const rel = std.mem.lastIndexOfScalar(u8, text[low..cur], @intCast(c)) orelse return null;
                return low + @as(u32, @intCast(rel));
            }
            if (c >= 0x10000) return null;
            const rel = std.mem.lastIndexOfScalar(u16, text[low..cur], @intCast(c)) orelse return null;
            return low + @as(u32, @intCast(rel));
        },
        .char2 => |c2| {
            if (Unit == u8 and c2.a < 0x100 and c2.b < 0x100) {
                const p8 = [2]u8{ @intCast(c2.a), @intCast(c2.b) };
                const rel = std.mem.lastIndexOfAny(u8, text[low..cur], &p8) orelse return null;
                return low + @as(u32, @intCast(rel));
            }
            var p = cur;
            while (p > low) {
                p -= 1;
                const u: u32 = text[p];
                if (u == c2.a or u == c2.b) return p;
            }
            return null;
        },
        .class => |ci| {
            const cl = &prog.classes[ci];
            var p = cur;
            while (p > low) {
                p -= 1;
                if (classHas(cl, text[p])) return p;
            }
            return null;
        },
        .any => {
            var p = cur;
            while (p > low) {
                p -= 1;
                if (!isLineTerm(text[p])) return p;
            }
            return null;
        },
        .line_end => {
            if (!prog.flags.multiline) return null;
            var p = cur;
            while (p > low) {
                p -= 1;
                if (isLineTerm(text[p])) return p;
            }
            return null;
        },
        .match => null,
        else => cur - 1,
    };
}

/// Scans forward from `pos` to the first code unit that can match single-unit `inst`.
pub fn skipNonSingle(comptime Unit: type, prog: *const rc.Program, text: []const Unit, inst: rc.Inst, pos: u32) ?u32 {
    if (pos >= text.len) return null;
    return switch (inst) {
        .any_nl => pos,
        .any => {
            var p: usize = pos;
            while (p < text.len) : (p += 1) {
                if (!isLineTerm(text[p])) return @intCast(p);
            }
            return null;
        },
        .char => |c| {
            if (Unit == u8) {
                if (c >= 0x80) return null;
                const rel = std.mem.indexOfScalar(u8, text[pos..], @intCast(c)) orelse return null;
                return pos + @as(u32, @intCast(rel));
            }
            if (c >= 0x10000) return null;
            const rel = std.mem.indexOfScalar(u16, text[pos..], @intCast(c)) orelse return null;
            return pos + @as(u32, @intCast(rel));
        },
        .char2 => |c2| {
            if (Unit == u8 and c2.a < 0x80 and c2.b < 0x80) {
                const p8 = [2]u8{ @intCast(c2.a), @intCast(c2.b) };
                const rel = std.mem.indexOfAny(u8, text[pos..], &p8) orelse return null;
                return pos + @as(u32, @intCast(rel));
            }
            if (Unit == u16 and c2.a < 0x10000 and c2.b < 0x10000) {
                const p16 = [2]u16{ @intCast(c2.a), @intCast(c2.b) };
                const rel = std.mem.indexOfAny(u16, text[pos..], &p16) orelse return null;
                return pos + @as(u32, @intCast(rel));
            }
            var p: usize = pos;
            while (p < text.len) : (p += 1) {
                const u: u32 = text[p];
                if (u == c2.a or u == c2.b) return @intCast(p);
            }
            return null;
        },
        .class => |ci| {
            const cl = &prog.classes[ci];
            var p: usize = pos;
            while (p < text.len) : (p += 1) {
                if (classHas(cl, text[p])) return @intCast(p);
            }
            return null;
        },
        else => pos,
    };
}

/// Scans forward from `pos` up to `lim` while single-unit `inst` matches.
pub fn scanGreedy(comptime Unit: type, prog: *const rc.Program, text: []const Unit, inst: rc.Inst, pos: u32, lim: u32) u32 {
    switch (inst) {
        .any_nl => return lim,
        .any => {
            if (Unit == u8) {
                const rel = std.mem.indexOfAny(u8, text[pos..lim], "\n\r");
                return if (rel) |r| pos + @as(u32, @intCast(r)) else lim;
            }
            var p = pos;
            while (p < lim and !isLineTerm(text[p])) p += 1;
            return p;
        },
        .char => |c| {
            var p = pos;
            while (p < lim and text[p] == c) p += 1;
            return p;
        },
        .char2 => |c2| {
            var p = pos;
            while (p < lim and (text[p] == c2.a or text[p] == c2.b)) p += 1;
            return p;
        },
        .class => |ci| {
            const cl = &prog.classes[ci];
            if (cl.excluded_ascii) |excl| {
                const rel = std.mem.indexOfScalar(Unit, text[pos..lim], @intCast(excl));
                return if (rel) |r| pos + @as(u32, @intCast(r)) else lim;
            }
            if (cl.excluded_pair) |pair| {
                if (Unit == u8) {
                    const rel = std.mem.indexOfAny(u8, text[pos..lim], &pair);
                    return if (rel) |r| pos + @as(u32, @intCast(r)) else lim;
                }
                const p16 = [2]u16{ pair[0], pair[1] };
                const rel = std.mem.indexOfAny(u16, text[pos..lim], &p16);
                return if (rel) |r| pos + @as(u32, @intCast(r)) else lim;
            }
            var p = pos;
            while (p < lim and classHas(cl, text[p])) p += 1;
            return p;
        },
        else => unreachable,
    }
}
