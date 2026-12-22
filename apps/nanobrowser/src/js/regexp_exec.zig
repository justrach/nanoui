//! The backtracking matcher. It has no native recursion except one level per nested
//! lookaround, keeps its stack on the heap, undoes captures from a log as it backtracks,
//! and counts steps so a pathological pattern fails rather than hangs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rc = @import("regexp_compile.zig");
const Program = rc.Program;
const Inst = rc.Inst;
const unicode = @import("regexp_unicode.zig");

pub const Failure = error{ OutOfMemory, TooComplex, Interrupted };

/// Called every so often; false stops the match (the deadline passed).
pub const Tick = struct {
    ctx: ?*anyopaque = null,
    f: ?*const fn (?*anyopaque) bool = null,
};

/// Debug builds step far slower, so the limit that means "this won't finish" is lower.
const step_limit: u64 = if (@import("builtin").mode == .debug) 20_000_000 else 1_000_000_000;
const stack_limit: usize = 32 * 1024 * 1024;

const Entry = union(enum) {
    /// Resume at pc, pos.
    branch: struct { pc: u32, pos: u32 },
    /// Undo a register write.
    reg: struct { i: u32, old: i32 },
    /// A single_loop's remaining choices: positions in [low, cur) are still to try.
    range: struct { pc: u32, fpc: u32, low: u32, cur: u32 },
    /// A lazy single_loop can still consume one more.
    lazy: struct { pc: u32, pos: u32, count: u32, max: u32 },
};

const chars = @import("regexp_char.zig");
const isWordUnit = chars.isWordUnit;
const isLineTerm = chars.isLineTerm;
pub const classHas = chars.classHas;

pub fn Matcher(comptime Unit: type) type {
    return struct {
        const Self = @This();
        prog: *const Program,
        text: []const Unit,
        regs: []i32,
        buf: []Entry,
        sp: usize = 0,
        heap: bool = false,
        gpa: Allocator,
        steps: u64 = 0,
        unicode_mode: bool,
        tick: Tick,

        inline fn setReg(m: *Self, i: u32, v: i32) Failure!void {
            try m.push(.{ .reg = .{ .i = i, .old = m.regs[i] } });
            m.regs[i] = v;
        }

        fn grow(m: *Self) Failure!void {
            if (m.buf.len >= stack_limit) return error.TooComplex;
            const next_cap = @min(m.buf.len * 2, stack_limit);
            if (m.heap) {
                m.buf = m.gpa.realloc(m.buf, next_cap) catch return error.OutOfMemory;
            } else {
                const nb = m.gpa.alloc(Entry, next_cap) catch return error.OutOfMemory;
                @memcpy(nb[0..m.sp], m.buf[0..m.sp]);
                m.buf = nb;
                m.heap = true;
            }
        }

        inline fn push(m: *Self, e: Entry) Failure!void {
            if (m.sp >= m.buf.len) try m.grow();
            m.buf[m.sp] = e;
            m.sp += 1;
        }

        /// The code point (or unit) at pos reading forward; advance is its width.
        inline fn read(m: *const Self, pos: usize) struct { cp: u32, width: u32 } {
            const c: u32 = m.text[pos];
            if (Unit == u16 and m.unicode_mode and c >= 0xD800 and c < 0xDC00 and pos + 1 < m.text.len) {
                const d: u32 = m.text[pos + 1];
                if (d >= 0xDC00 and d < 0xE000) return .{ .cp = 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00), .width = 2 };
            }
            return .{ .cp = c, .width = 1 };
        }

        inline fn readBack(m: *const Self, pos: usize) struct { cp: u32, width: u32 } {
            const c: u32 = m.text[pos - 1];
            if (Unit == u16 and m.unicode_mode and c >= 0xDC00 and c < 0xE000 and pos >= 2) {
                const d: u32 = m.text[pos - 2];
                if (d >= 0xD800 and d < 0xDC00) return .{ .cp = 0x10000 + ((d - 0xD800) << 10) + (c - 0xDC00), .width = 2 };
            }
            return .{ .cp = c, .width = 1 };
        }

        /// Whether a one-width instruction accepts this character.
        inline fn single(m: *const Self, inst: Inst, cp: u32) bool {
            return switch (inst) {
                .char => |c| c == cp,
                .char2 => |c| c.a == cp or c.b == cp,
                .any => !isLineTerm(cp),
                .any_nl => true,
                .class => |i| classHas(&m.prog.classes[i], cp),
                else => unreachable,
            };
        }

        fn wordAt(m: *const Self, pos: isize) bool {
            if (pos < 0 or pos >= m.text.len) return false;
            const c: u32 = m.text[@intCast(pos)];
            if (isWordUnit(c)) return true;
            // With both i and u, U+017F and U+212A count as word characters.
            return m.prog.flags.ignore_case and m.unicode_mode and (c == 0x17F or c == 0x212A);
        }

        fn sameChar(m: *const Self, a: u32, b: u32) bool {
            if (a == b) return true;
            if (!m.prog.flags.ignore_case) return false;
            return unicode.toLower(a) == unicode.toLower(b) or unicode.toUpper(a) == unicode.toUpper(b);
        }

        /// Runs from pc at pos. True on match or look_end; `end_pos` holds where it ended.
        fn run(m: *Self, start_pc: u32, start_pos: u32, backward: bool, end_pos: *u32) Failure!bool {
            const insts = m.prog.insts;
            const base = m.sp;
            var pc = start_pc;
            var pos: u32 = start_pos;
            const len: u32 = @intCast(m.text.len);
            while (true) {
                m.steps += 1;
                if (m.steps & 0xFFFF == 0) {
                    if (m.steps > step_limit) return error.TooComplex;
                    if (m.tick.f) |f| {
                        if (!f(m.tick.ctx)) return error.Interrupted;
                    }
                }
                ok: {
                    switch (insts[pc]) {
                        .char, .char2, .any, .any_nl, .class => {
                            const inst = insts[pc];
                            if (backward) {
                                if (pos == 0) break :ok;
                                const r = m.readBack(pos);
                                if (!m.single(inst, r.cp)) break :ok;
                                pos -= r.width;
                            } else {
                                if (pos >= len) break :ok;
                                const r = m.read(pos);
                                if (!m.single(inst, r.cp)) break :ok;
                                pos += r.width;
                            }
                            pc += 1;
                            continue;
                        },
                        .split => |s| {
                            try m.push(.{ .branch = .{ .pc = s.second, .pos = pos } });
                            pc = s.first;
                            continue;
                        },
                        .jmp => |t| {
                            pc = t;
                            continue;
                        },
                        .save => |i| {
                            try m.setReg(i, @intCast(pos));
                            pc += 1;
                            continue;
                        },
                        .reset_caps => |r| {
                            var i = r.first * 2;
                            while (i < r.last * 2) : (i += 1) {
                                if (m.regs[i] != -1) try m.setReg(i, -1);
                            }
                            pc += 1;
                            continue;
                        },
                        .line_start => {
                            if (pos == 0 or (m.prog.flags.multiline and isLineTerm(m.text[pos - 1]))) {
                                pc += 1;
                                continue;
                            }
                        },
                        .line_end => {
                            if (pos == len or (m.prog.flags.multiline and isLineTerm(m.text[pos]))) {
                                pc += 1;
                                continue;
                            }
                        },
                        .word_boundary => |neg| {
                            const a = m.wordAt(@as(isize, pos) - 1);
                            const b = m.wordAt(pos);
                            if ((a != b) != neg) {
                                pc += 1;
                                continue;
                            }
                        },
                        .look => |l| {
                            const mark = m.sp;
                            var p2: u32 = 0;
                            const hit = try m.run(pc + 1, pos, l.behind, &p2);
                            if (hit != l.negate) {
                                if (l.negate) {
                                    try m.undoTo(mark);
                                } else {
                                    // Success keeps its captures but gives up its choices.
                                    m.dropBranches(mark);
                                }
                                pc = l.end;
                                continue;
                            }
                            try m.undoTo(mark);
                        },
                        .look_end => {
                            end_pos.* = pos;
                            return true;
                        },
                        .backref => |n| {
                            const s = m.regs[n * 2];
                            const e = m.regs[n * 2 + 1];
                            if (s < 0 or e < 0) {
                                pc += 1;
                                continue;
                            }
                            const a: u32 = @intCast(s);
                            const b: u32 = @intCast(e);
                            const w = b - a;
                            if (backward) {
                                if (pos < w) break :ok;
                                var k: u32 = 0;
                                while (k < w) : (k += 1) {
                                    if (!m.sameChar(m.text[a + k], m.text[pos - w + k])) break :ok;
                                }
                                pos -= w;
                            } else {
                                if (pos + w > len) break :ok;
                                var k: u32 = 0;
                                while (k < w) : (k += 1) {
                                    if (!m.sameChar(m.text[a + k], m.text[pos + k])) break :ok;
                                }
                                pos += w;
                            }
                            pc += 1;
                            continue;
                        },
                        .empty_mark => |r| {
                            try m.setReg(m.prog.ncaps * 2 + r, @intCast(pos));
                            pc += 1;
                            continue;
                        },
                        .empty_check => |r| {
                            // An iteration that consumed nothing must not repeat.
                            if (m.regs[m.prog.ncaps * 2 + r] != @as(i32, @intCast(pos))) {
                                pc += 1;
                                continue;
                            }
                        },
                        .counter_init => |r| {
                            try m.setReg(m.prog.ncaps * 2 + r, 0);
                            pc += 1;
                            continue;
                        },
                        .counter_loop => |c| {
                            const i = m.prog.ncaps * 2 + c.reg;
                            const n: u32 = @intCast(m.regs[i] + 1);
                            try m.setReg(i, @intCast(n));
                            if (n < c.min) {
                                pc = c.body;
                            } else if (n >= c.max) {
                                pc += 1;
                            } else if (c.greedy) {
                                try m.push(.{ .branch = .{ .pc = pc + 1, .pos = pos } });
                                pc = c.body;
                            } else {
                                try m.push(.{ .branch = .{ .pc = c.body, .pos = pos } });
                                pc += 1;
                            }
                            continue;
                        },
                        .single_loop => |l| {
                            const inst = insts[pc + 1];
                            var count: u32 = 0;
                            if (l.greedy) {
                                const max_rem = len - pos;
                                const lim = pos + @min(l.max, max_rem);
                                const new_pos = chars.scanGreedy(Unit, m.prog, m.text, inst, pos, lim);
                                count = new_pos - pos;
                                pos = new_pos;
                                m.steps += count;
                                if (count < l.min) break :ok;
                                if (count > l.min) {
                                    const fpc = chars.followPc(insts, pc + 2);
                                    const low = pos - (count - l.min);
                                    if (chars.prevRangePos(Unit, m.prog, m.text, fpc, low, pos)) |cand| {
                                        try m.push(.{ .range = .{ .pc = pc + 2, .fpc = fpc, .low = low, .cur = cand + 1 } });
                                    }
                                }
                            } else {
                                while (count < l.min) : (count += 1) {
                                    if (pos >= len or !m.single(inst, m.text[pos])) break :ok;
                                    pos += 1;
                                }
                                if (count < l.max) {
                                    try m.push(.{ .lazy = .{ .pc = pc, .pos = pos, .count = count, .max = l.max } });
                                }
                            }
                            pc += 2;
                            continue;
                        },
                        .match => {
                            end_pos.* = pos;
                            return true;
                        },
                    }
                }
                // Failed: back up to the most recent choice since this run began.
                while (true) {
                    if (m.sp == base) return false;
                    const top = &m.buf[m.sp - 1];
                    switch (top.*) {
                        .reg => |r| {
                            m.regs[r.i] = r.old;
                            m.sp -= 1;
                        },
                        .branch => |b| {
                            pc = b.pc;
                            pos = b.pos;
                            m.sp -= 1;
                            break;
                        },
                        .range => |*r| {
                            const cand = chars.prevRangePos(Unit, m.prog, m.text, r.fpc, r.low, r.cur) orelse {
                                m.sp -= 1;
                                continue;
                            };
                            pc = r.pc;
                            pos = cand;
                            if (cand == r.low) m.sp -= 1 else r.cur = cand;
                            break;
                        },
                        .lazy => |l| {
                            m.sp -= 1;
                            const inst = insts[l.pc + 1];
                            if (l.pos < len and m.single(inst, m.text[l.pos])) {
                                const next_count = l.count + 1;
                                if (next_count < l.max) {
                                    try m.push(.{ .lazy = .{ .pc = l.pc, .pos = l.pos + 1, .count = next_count, .max = l.max } });
                                }
                                pc = l.pc + 2;
                                pos = l.pos + 1;
                                break;
                            }
                        },
                    }
                }
            }
        }

        fn undoTo(m: *Self, mark: usize) Failure!void {
            while (m.sp > mark) {
                m.sp -= 1;
                const e = m.buf[m.sp];
                if (e == .reg) m.regs[e.reg.i] = e.reg.old;
            }
        }

        /// Removes choice points above mark, keeping the undo log.
        fn dropBranches(m: *Self, mark: usize) void {
            var w = mark;
            for (m.buf[mark..m.sp]) |e| {
                if (e == .reg) {
                    m.buf[w] = e;
                    w += 1;
                }
            }
            m.sp = w;
        }
    };
}

inline fn leadMatches(prog: *const Program, la: [2]u64, c: u32) bool {
    return if (c < 128) ((la[c >> 6] >> @intCast(c & 63)) & 1 != 0) else prog.lead_non_ascii;
}

/// Finds a match at or after `start` (exactly at it when sticky). regs receives capture
/// pairs and is reset for each attempt. Returns whether it matched.
pub fn exec(comptime Unit: type, gpa: Allocator, prog: *const Program, text: []const Unit, start: usize, sticky: bool, regs: []i32, tick: Tick) Failure!bool {
    var pos = start;
    if (!sticky and prog.insts.len == 3 and prog.insts[0] == .single_loop and prog.insts[2] == .match and
        (Unit == u8 or !(prog.flags.unicode or prog.flags.unicode_sets)))
    {
        if (start > text.len) return false;
        const l = prog.insts[0].single_loop;
        const body = prog.insts[1];
        if (l.min == 0) {
            if (!l.greedy) {
                if (regs.len > 2) @memset(regs[2..], -1);
                regs[0] = @intCast(start);
                regs[1] = @intCast(start);
                return true;
            }
            const lim: u32 = @intCast(start + @min(text.len - start, l.max));
            const end = chars.scanGreedy(Unit, prog, text, body, @intCast(start), lim);
            if (regs.len > 2) @memset(regs[2..], -1);
            regs[0] = @intCast(start);
            regs[1] = @intCast(end);
            return true;
        }
        var p: u32 = @intCast(start);
        while (@as(usize, p) + l.min <= text.len) {
            p = chars.skipNonSingle(Unit, prog, text, body, p) orelse return false;
            if (@as(usize, p) + l.min > text.len) return false;
            const span_max: usize = if (l.greedy) l.max else l.min;
            const lim: u32 = @intCast(@as(usize, p) + @min(text.len - p, span_max));
            const end = chars.scanGreedy(Unit, prog, text, body, p, lim);
            if (end - p >= l.min) {
                if (regs.len > 2) @memset(regs[2..], -1);
                regs[0] = @intCast(p);
                regs[1] = @intCast(end);
                return true;
            }
            if (end >= text.len) return false;
            p = end + 1;
        }
        return false;
    }
    if (sticky) {
        if (prog.anchored and !prog.flags.multiline and pos > 0) return false;
        if (prog.must_consume and pos >= text.len) return false;
        if (pos < text.len) {
            if (prog.first_unit) |u| {
                if ((Unit == u8 and u >= 0x80) or text[pos] != u) return false;
            } else if (prog.first_pair) |pair| {
                if (text[pos] != pair[0] and text[pos] != pair[1]) return false;
            } else if (prog.first_class) |ci| {
                if (!classHas(&prog.classes[ci], text[pos])) return false;
            } else if (prog.lead_ascii) |la| {
                if (!leadMatches(prog, la, text[pos])) return false;
            }
        }
    }
    var inline_buf: [64]Entry = undefined;
    var m = Matcher(Unit){
        .prog = prog,
        .text = text,
        .regs = regs,
        .buf = &inline_buf,
        .gpa = gpa,
        .unicode_mode = prog.flags.unicode or prog.flags.unicode_sets,
        .tick = tick,
    };
    defer if (m.heap) gpa.free(m.buf);
    var regs_ready = false;
    var next_lit: ?usize = null;
    while (pos <= text.len) {
        if (!sticky) {
            if (prog.anchored and !prog.flags.multiline and pos > 0) return false;
            if (Unit == u8 and prog.req_ascii.len >= 2) {
                if (next_lit == null or pos > next_lit.?) {
                    next_lit = std.mem.indexOfPos(u8, text, pos, prog.req_ascii) orelse return false;
                }
                if (prog.req_max_prefix) |mp| {
                    const earliest = next_lit.? -| mp;
                    if (pos < earliest) pos = earliest;
                }
            }
            if (prog.first_unit) |u| {
                if (Unit == u8) {
                    if (u >= 0x80) return false;
                    const rel = std.mem.indexOfScalar(u8, text[pos..], @intCast(u)) orelse return false;
                    pos += rel;
                } else {
                    const rel = std.mem.indexOfScalar(Unit, text[pos..], @intCast(u)) orelse return false;
                    pos += rel;
                }
            } else if (prog.first_pair) |pair| {
                if (Unit == u8) {
                    const p8 = [2]u8{ @intCast(pair[0]), @intCast(pair[1]) };
                    const rel = std.mem.indexOfAny(u8, text[pos..], &p8) orelse return false;
                    pos += rel;
                } else {
                    const rel = std.mem.indexOfAny(u16, text[pos..], &pair) orelse return false;
                    pos += rel;
                }
            } else if (prog.first_class) |ci| {
                const cl = &prog.classes[ci];
                while (pos < text.len and !classHas(cl, text[pos])) pos += 1;
                if (pos >= text.len) return false;
            } else if (prog.lead_ascii) |la| {
                if (Unit == u8 and la[0] == 0 and la[1] == 0 and !prog.lead_non_ascii) return false;
                while (pos < text.len and !leadMatches(prog, la, text[pos])) pos += 1;
                if (pos >= text.len) return false;
            } else if (prog.must_consume and pos >= text.len) {
                return false;
            }
        }
        if (!regs_ready) {
            if (regs.len > 2) @memset(regs[2..], -1);
            regs_ready = true;
        }
        m.sp = 0;
        var end: u32 = 0;
        if (try m.run(0, @intCast(pos), false, &end)) {
            regs[0] = @intCast(pos);
            regs[1] = @intCast(end);
            return true;
        }
        if (sticky) return false;
        if (prog.anchored and !prog.flags.multiline) return false;
        pos += 1;
        if (prog.anchored and prog.flags.multiline) {
            while (pos <= text.len and !isLineTerm(text[pos - 1])) pos += 1;
        } else if (Unit == u16 and m.unicode_mode and pos < text.len and text[pos] >= 0xDC00 and text[pos] < 0xE000 and text[pos - 1] >= 0xD800 and text[pos - 1] < 0xDC00) {
            // Unicode mode doesn't start a match inside a surrogate pair.
            pos += 1;
        }
    }
    return false;
}
