//! Wave 13+ peephole super-instruction fusions split from `jit_arm64_fuse.zig`:
//! `put_elem + pop`, `typeof x === "lit"`, and `arr.length` branch fusions.

const std = @import("std");
const bc = @import("bytecode.zig");
const Op = bc.Op;
const Emitter = @import("jit_arm64_enc.zig").Emitter;
const ic_jit = @import("jit_arm64_ic.zig");
const str_jit = @import("jit_arm64_str.zig");
const ops_jit = @import("jit_arm64_ops.zig");

const PureSrc = struct { step: usize, is_this: bool, slot: u12 };

fn matchSrc(code: []const u8, pc: usize) ?PureSrc {
    if (pc >= code.len) return null;
    const op: Op = @fromBackingInt(@intCast(code[pc]));
    if (op == .this) return .{ .step = 1, .is_this = true, .slot = 0 };
    if (op == .get_loc and pc + 3 <= code.len) {
        const s = std.mem.readInt(u16, code[pc + 1 ..][0..2], .little);
        if (s <= 4095) return .{ .step = 3, .is_this = false, .slot = @intCast(s) };
    }
    return null;
}

fn emitLoadSrc(e: *Emitter, src: PureSrc) void {
    if (src.is_this) {
        e.ldrImm64(0, 20, @intCast(@offsetOf(@import("frame.zig").Frame, "this") / 8));
    } else {
        e.ldrImm64(0, 21, src.slot);
    }
}

fn matchJump(
    code: []const u8,
    jpc: usize,
    targets: []const bool,
    pc_map: []const u32,
    pass: u1,
) ?ops_jit.BranchTarget {
    if (jpc + 5 > code.len or targets[jpc]) return null;
    const jop: Op = @fromBackingInt(@intCast(code[jpc]));
    if (jop != .jump_false and jop != .jump_true) return null;
    const rel = std.mem.readInt(i32, code[jpc + 1 ..][0..4], .little);
    const dst: usize = @intCast(@as(isize, @intCast(jpc + 5)) + @as(isize, rel));
    return .{ .word = if (pass == 1) pc_map[dst] else 0, .on_true = jop == .jump_true, .pass = pass };
}

fn finishX0(e: *Emitter, code: []const u8, pc: usize, end_pc: usize, targets: []const bool) usize {
    if (end_pc + 3 <= code.len and !targets[end_pc]) {
        const nop: Op = @fromBackingInt(@intCast(code[end_pc]));
        const s = std.mem.readInt(u16, code[end_pc + 1 ..][0..2], .little);
        if (s <= 4095) {
            if (nop == .put_loc) {
                e.strImm64(0, 21, @intCast(s));
                return (end_pc + 3) - pc;
            }
            if (nop == .set_loc and end_pc + 4 <= code.len and !targets[end_pc + 3] and @as(Op, @fromBackingInt(@intCast(code[end_pc + 3]))) == .pop) {
                e.strImm64(0, 21, @intCast(s));
                return (end_pc + 4) - pc;
            }
        }
    }
    e.strImm64(0, 22, 0);
    e.addImm64(22, 22, 8);
    return end_pc - pc;
}

fn isTypeOfCmp(op: Op) ?bool {
    return switch (op) {
        .seq, .eq => false,
        .sne, .ne => true,
        else => null,
    };
}

pub fn tryPutElemPop(
    e: *Emitter,
    code: []const u8,
    pc: usize,
    targets: []const bool,
    epilogue_idx: u32,
    pass: u1,
) ?usize {
    if (pc + 2 <= code.len and !targets[pc + 1] and @as(Op, @fromBackingInt(@intCast(code[pc + 1]))) == .pop) {
        ic_jit.emitPutElemDiscard(e, @intFromPtr(code.ptr + pc), epilogue_idx, pass);
        return 2;
    }
    return null;
}

pub fn tryTypeOfLitEq(
    e: *Emitter,
    fp: *const bc.FuncProto,
    code: []const u8,
    pc: usize,
    targets: []const bool,
    pc_map: []const u32,
    pass: u1,
) ?usize {
    if (pc + 5 < code.len and !targets[pc + 5]) {
        const k = std.mem.readInt(u32, code[pc + 1 ..][0..4], .little);
        if (str_jit.classifyTypeOfLiteral(fp.constants[k])) |kind| {
            if (matchSrc(code, pc + 5)) |src| {
                const pcT = pc + 5 + src.step;
                if (pcT + 2 <= code.len and !targets[pcT] and @as(Op, @fromBackingInt(@intCast(code[pcT]))) == .typeof_ and !targets[pcT + 1]) {
                    if (isTypeOfCmp(@fromBackingInt(@intCast(code[pcT + 1])))) |negate| {
                        emitLoadSrc(e, src);
                        const after = pcT + 2;
                        if (matchJump(code, after, targets, pc_map, pass)) |bt| {
                            str_jit.emitTypeOfIs(e, 0, false, kind, negate, bt);
                            return (after + 5) - pc;
                        }
                        str_jit.emitTypeOfIs(e, 0, false, kind, negate, null);
                        return finishX0(e, code, pc, after, targets);
                    }
                }
            }
        }
    }
    return null;
}

pub fn trySrcOps(
    e: *Emitter,
    fp: *const bc.FuncProto,
    code: []const u8,
    pc: usize,
    targets: []const bool,
    pc_map: []const u32,
    epilogue_idx: u32,
    pass: u1,
) ?usize {
    const src = matchSrc(code, pc) orelse return null;
    const pc2 = pc + src.step;
    if (pc2 >= code.len or targets[pc2]) return null;
    const op2: Op = @fromBackingInt(@intCast(code[pc2]));
    if (op2 == .typeof_) {
        const pcK = pc2 + 1;
        if (pcK + 6 <= code.len and !targets[pcK] and @as(Op, @fromBackingInt(@intCast(code[pcK]))) == .constant and !targets[pcK + 5]) {
            const k = std.mem.readInt(u32, code[pcK + 1 ..][0..4], .little);
            if (str_jit.classifyTypeOfLiteral(fp.constants[k])) |kind| {
                if (isTypeOfCmp(@fromBackingInt(@intCast(code[pcK + 5])))) |negate| {
                    emitLoadSrc(e, src);
                    const after = pcK + 6;
                    if (matchJump(code, after, targets, pc_map, pass)) |bt| {
                        str_jit.emitTypeOfIs(e, 0, false, kind, negate, bt);
                        return (after + 5) - pc;
                    }
                    str_jit.emitTypeOfIs(e, 0, false, kind, negate, null);
                    return finishX0(e, code, pc, after, targets);
                }
            }
        }
        emitLoadSrc(e, src);
        str_jit.emitTypeOfReg(e, 0, false);
        return finishX0(e, code, pc, pc2 + 1, targets);
    }
    if (op2 == .get_length and pc2 + 5 <= code.len) {
        emitLoadSrc(e, src);
        ic_jit.emitGetLengthReg(e, 0, false, @intFromPtr(code.ptr + pc2), epilogue_idx, pass);
        const after = pc2 + 5;
        if (after < code.len and !targets[after] and @as(Op, @fromBackingInt(@intCast(code[after]))) == .not) {
            if (matchJump(code, after + 1, targets, pc_map, pass)) |bt0| {
                const bt = ops_jit.BranchTarget{ .word = bt0.word, .on_true = !bt0.on_true, .pass = pass };
                e.emitTruthyTest();
                e.cmpImm64(2, 0);
                ops_jit.branchToTarget(e, if (bt.on_true) .ne else .eq, bt);
                return (after + 6) - pc;
            }
        }
        if (matchJump(code, after, targets, pc_map, pass)) |bt| {
            e.emitTruthyTest();
            e.cmpImm64(2, 0);
            ops_jit.branchToTarget(e, if (bt.on_true) .ne else .eq, bt);
            return (after + 5) - pc;
        }
        return finishX0(e, code, pc, after, targets);
    }
    return null;
}

pub fn tryStackTypeOf(
    e: *Emitter,
    fp: *const bc.FuncProto,
    code: []const u8,
    pc: usize,
    targets: []const bool,
    pc_map: []const u32,
    pass: u1,
) ?usize {
    const pcK = pc + 1;
    if (pcK + 6 <= code.len and !targets[pcK] and @as(Op, @fromBackingInt(@intCast(code[pcK]))) == .constant and !targets[pcK + 5]) {
        const k = std.mem.readInt(u32, code[pcK + 1 ..][0..4], .little);
        if (str_jit.classifyTypeOfLiteral(fp.constants[k])) |kind| {
            if (isTypeOfCmp(@fromBackingInt(@intCast(code[pcK + 5])))) |negate| {
                const after = pcK + 6;
                if (matchJump(code, after, targets, pc_map, pass)) |bt| {
                    str_jit.emitTypeOfIs(e, 0, true, kind, negate, bt);
                    return (after + 5) - pc;
                }
                str_jit.emitTypeOfIs(e, 0, true, kind, negate, null);
                return after - pc;
            }
        }
    }
    return null;
}

pub fn tryStackGetLength(
    e: *Emitter,
    code: []const u8,
    pc: usize,
    targets: []const bool,
    pc_map: []const u32,
    epilogue_idx: u32,
    pass: u1,
) ?usize {
    if (pc + 5 < code.len) {
        if (matchJump(code, pc + 5, targets, pc_map, pass)) |bt| {
            ic_jit.emitGetLengthReg(e, 0, true, @intFromPtr(code.ptr + pc), epilogue_idx, pass);
            e.subImm64(22, 22, 8);
            e.emitTruthyTest();
            e.cmpImm64(2, 0);
            ops_jit.branchToTarget(e, if (bt.on_true) .ne else .eq, bt);
            return 10;
        }
    }
    return null;
}
