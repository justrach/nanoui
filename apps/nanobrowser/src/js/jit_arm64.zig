//! Baseline JIT compiler for `aarch64` (Theorem 17, `NanoUI.JitPerf.jit_template_dispatch_equiv`).
//! Translates `FuncProto` bytecode into native ARM64 machine code in two passes over stack buffers.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const value = @import("value.zig");
const Value = value.Value;
const bc = @import("bytecode.zig");
const Op = bc.Op;
const fr = @import("frame.zig");
const Frame = fr.Frame;
const objmod = @import("object.zig");
const Object = objmod.Object;
const heap = @import("heap.zig");
const jit = @import("jit.zig");
const JitFn = jit.JitFn;
const enc = @import("jit_arm64_enc.zig");
const arm64_iter = @import("jit_arm64_iter.zig");
const arm64_coro = @import("jit_arm64_coro.zig");
const arm64_fuse = @import("jit_arm64_fuse.zig");
const Cond = enc.Cond;
const Emitter = enc.Emitter;

inline fn u16At(p: [*]const u8) u32 {
    return std.mem.readInt(u16, p[0..2], .little);
}
inline fn u32At(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}
inline fn relAt(p: [*]const u8) isize {
    return std.mem.readInt(i32, p[0..4], .little);
}
inline fn targetPc(pc: usize, op_len: usize, rel: isize) usize {
    const base = pc + op_len;
    return if (rel >= 0) base + @as(usize, @intCast(rel)) else base - @as(usize, @intCast(-rel));
}
inline fn pushReg(e: *Emitter, r: u5) void {
    e.strImm64(r, 22, 0);
    e.addImm64(22, 22, 8);
}

const instrLen = enc.instrLen;

fn emitFunction(e: *Emitter, fp: *bc.FuncProto, targets: []const bool, pc_map: []u32, epilogue_idx: u32, pass: u1) bool {
    const code = fp.code;
    // Standard C-ABI entry (`fp.jit_fn`, words 0..23): saves callee-saved regs and calls `fp.jit_fast_fn` (word 24).
    e.stpPre64(29, 30, 31, -12);
    e.addImm64(29, 31, 0);
    e.stpOffset64(19, 20, 31, 2);
    e.stpOffset64(21, 22, 31, 4);
    e.stpOffset64(23, 24, 31, 6);
    e.stpOffset64(25, 26, 31, 8);
    e.strImm64(27, 31, 10);
    e.mov64(19, 0);
    e.mov64(20, 1);
    e.mov64(21, 2);
    e.mov64(22, 3);
    e.ldrImm64(8, 20, @intCast(@offsetOf(Frame, "fp") / 8));
    e.movz(25, 0xFFF9, 3);
    e.movz(26, 2, 0);
    e.movk(26, 0xFFFA, 3);
    e.movz(27, 0xFFFB, 3);
    e.blImm(8);
    e.ldrImm64(27, 31, 10);
    e.ldpOffset64(25, 26, 31, 8);
    e.ldpOffset64(23, 24, 31, 6);
    e.ldpOffset64(21, 22, 31, 4);
    e.ldpOffset64(19, 20, 31, 2);
    e.ldpPost64(29, 30, 31, 12);
    e.ret();
    std.debug.assert(e.len == bc.FuncProto.fast_entry_words);

    // Direct JIT-to-JIT entry (`fp.jit_fast_fn`, word 24): expects `x8 = fp`, `x19..x22` & `x25..x27` live.
    e.stpPre64(29, 30, 31, -4);
    e.addImm64(29, 31, 0);
    e.stpOffset64(23, 24, 31, 2);
    e.ldrImm64(23, 8, @intCast(@offsetOf(bc.FuncProto, "constants") / 8));
    e.ldrImm64(24, 8, @intCast(@offsetOf(bc.FuncProto, "ics") / 8));

    var pc: usize = 0;
    while (pc < code.len) {
        if (pass == 0) {
            pc_map[pc] = e.len;
        } else if (pc_map[pc] != e.len) {
            return false;
        }
        if (arm64_fuse.tryEmitFused(e, fp, code, pc, targets, pc_map, epilogue_idx, pass)) |fused_step| {
            if (e.overflow) return false;
            pc += fused_step;
            continue;
        }
        const op: Op = @fromBackingInt(@intCast(code[pc]));
        const step = instrLen(op) orelse return false;
        if (pc + step > code.len) return false;
        const pc_addr = @intFromPtr(code.ptr + pc);

        switch (op) {
            .undef => {
                e.subImm64(0, 26, 2);
                pushReg(e, 0);
            },
            .null_ => {
                e.subImm64(0, 26, 1);
                pushReg(e, 0);
            },
            .false_ => pushReg(e, 26),
            .true_ => {
                e.addImm64(0, 26, 1);
                pushReg(e, 0);
            },
            .hole => {
                e.addImm64(0, 26, 2);
                pushReg(e, 0);
            },
            .int8 => {
                const i: i8 = @bitCast(code[pc + 1]);
                if (i >= 0) e.addImm64(0, 25, @intCast(i)) else e.movImm64(0, Value.fromInt(i).bits);
                pushReg(e, 0);
            },
            .int32 => {
                const i: i32 = @bitCast(u32At(code.ptr + pc + 1));
                if (i >= 0 and i < 4096) e.addImm64(0, 25, @intCast(i)) else e.movImm64(0, Value.fromInt(i).bits);
                pushReg(e, 0);
            },
            .constant => {
                const k = u32At(code.ptr + pc + 1);
                if (k < 4096) {
                    e.ldrImm64(0, 23, @intCast(k));
                } else {
                    e.movImm64(2, k);
                    e.ldrRegScaled64(0, 23, 2);
                }
                pushReg(e, 0);
            },
            .this => {
                e.ldrImm64(0, 20, @intCast(@offsetOf(Frame, "this") / 8));
                pushReg(e, 0);
            },
            .callee => {
                e.ldrImm64(0, 20, @intCast(@offsetOf(Frame, "func") / 8));
                e.orrReg64(0, 0, 27);
                pushReg(e, 0);
            },
            .new_target => {
                e.ldrImm64(0, 20, @intCast(@offsetOf(Frame, "new_target") / 8));
                pushReg(e, 0);
            },
            .home, .check_super_once, .run_fields => arm64_iter.emitClassMisc(e, op, pc_addr, epilogue_idx, pass),
            .check_coercible => {
                e.ldur64(0, 22, -8);
                e.eorReg64(2, 0, 26);
                e.lsrImm64(2, 2, 1);
                e.cmpImm64(2, 1);
                const b_ok = e.len;
                e.bCond(.ne, 0);
                e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
                e.buf[b_ok] |= (@as(u32, @intCast(e.len - b_ok)) & 0x7FFFF) << 5;
            },
            .pop => e.subImm64(22, 22, 8),
            .dup => {
                e.ldur64(0, 22, -8);
                pushReg(e, 0);
            },
            .dup2 => {
                e.ldur64(0, 22, -16);
                e.ldur64(1, 22, -8);
                e.strImm64(0, 22, 0);
                e.strImm64(1, 22, 1);
                e.addImm64(22, 22, 16);
            },
            .swap => {
                e.ldur64(0, 22, -16);
                e.ldur64(1, 22, -8);
                e.stur64(1, 22, -16);
                e.stur64(0, 22, -8);
            },
            .nip => {
                e.ldur64(0, 22, -8);
                e.stur64(0, 22, -16);
                e.subImm64(22, 22, 8);
            },
            .insert2 => {
                e.ldur64(0, 22, -16);
                e.ldur64(1, 22, -8);
                e.stur64(1, 22, -16);
                e.stur64(0, 22, -8);
                pushReg(e, 1);
            },
            .insert3, .rot3r => {
                e.ldur64(0, 22, -24);
                e.ldur64(1, 22, -16);
                e.ldur64(2, 22, -8);
                e.stur64(2, 22, -24);
                e.stur64(0, 22, -16);
                e.stur64(1, 22, -8);
                if (op == .insert3) pushReg(e, 2);
            },
            .rot3l => {
                e.ldur64(0, 22, -24);
                e.ldur64(1, 22, -16);
                e.ldur64(2, 22, -8);
                e.stur64(1, 22, -24);
                e.stur64(2, 22, -16);
                e.stur64(0, 22, -8);
            },
            .pop_env => {
                e.ldrImm64(2, 20, @intCast(@offsetOf(Frame, "env") / 8));
                e.ldrImm64(2, 2, @intCast(@offsetOf(heap.Env, "parent") / 8));
                e.strImm64(2, 20, @intCast(@offsetOf(Frame, "env") / 8));
            },
            .get_loc => {
                const slot = u16At(code.ptr + pc + 1);
                if (slot < 4096) e.ldrImm64(0, 21, @intCast(slot)) else {
                    e.movz(2, @intCast(slot), 0);
                    e.ldrRegScaled64(0, 21, 2);
                }
                pushReg(e, 0);
            },
            .put_loc => {
                const slot = u16At(code.ptr + pc + 1);
                e.ldur64(0, 22, -8);
                e.subImm64(22, 22, 8);
                if (slot < 4096) e.strImm64(0, 21, @intCast(slot)) else {
                    e.movz(2, @intCast(slot), 0);
                    e.strRegScaled64(0, 21, 2);
                }
            },
            .set_loc => {
                const slot = u16At(code.ptr + pc + 1);
                e.ldur64(0, 22, -8);
                if (slot < 4096) e.strImm64(0, 21, @intCast(slot)) else {
                    e.movz(2, @intCast(slot), 0);
                    e.strRegScaled64(0, 21, 2);
                }
            },
            .set_hole => {
                const slot = u16At(code.ptr + pc + 1);
                e.addImm64(0, 26, 2);
                if (slot < 4096) e.strImm64(0, 21, @intCast(slot)) else {
                    e.movz(2, @intCast(slot), 0);
                    e.strRegScaled64(0, 21, 2);
                }
            },
            .get_loc_check, .put_loc_check => @import("jit_arm64_resume.zig").emitLocCheck(e, op, code.ptr, pc, pc_addr, epilogue_idx, pass),
            .get_env, .put_env, .get_env_check, .put_env_check => @import("jit_arm64_resume.zig").emitEnvOp(e, op, code.ptr, pc, pc_addr, epilogue_idx, pass),
            .get_field, .get_field2 => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                e.emitGetField(op, ic_off, pc_addr, epilogue_idx, pass);
            },
            .put_field => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                e.emitPutField(ic_off, pc_addr, epilogue_idx, pass);
            },
            .define_field => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                e.emitDefineField(ic_off, pc_addr, epilogue_idx, pass);
            },
            .get_global => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                e.emitGetGlobal(ic_off, pc_addr, epilogue_idx, pass);
            },
            .get_global_typeof => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                @import("jit_arm64_priv.zig").emitGetGlobalTypeof(e, ic_off, pc_addr, epilogue_idx, pass);
            },
            .put_global => {
                const ic_off = u32At(code.ptr + pc + 1) * @sizeOf(bc.IC);
                e.emitPutGlobal(ic_off, pc_addr, epilogue_idx, pass);
            },
            .get_length => e.emitGetLength(pc_addr, epilogue_idx, pass),
            .get_elem, .get_elem2 => e.emitGetElem(op, pc_addr, epilogue_idx, pass),
            .put_elem => e.emitPutElem(pc_addr, epilogue_idx, pass),
            .new_object => {
                e.movImm64(3, pc_addr);
                e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_new_obj_stub") / 8));
                e.blr(9);
                e.emitCbnzTo(1, epilogue_idx, pass);
                pushReg(e, 0);
            },
            .closure => {
                const proto_idx = u32At(code.ptr + pc + 1);
                e.callHelper5(@intFromPtr(&jit.jitClosure), pc_addr, proto_idx, epilogue_idx, pass);
                pushReg(e, 0);
            },
            .push_env => {
                const n = u16At(code.ptr + pc + 1);
                e.callHelper5(@intFromPtr(&jit.jitPushEnv), pc_addr, n, epilogue_idx, pass);
            },
            .array_from => {
                const n = u32At(code.ptr + pc + 1);
                e.callHelper5(@intFromPtr(&jit.jitArrayFrom), pc_addr, n, epilogue_idx, pass);
                e.mov64(22, 0);
            },
            .arguments => {
                e.callHelper4(@intFromPtr(&jit.jitArguments), pc_addr, epilogue_idx, pass);
                pushReg(e, 0);
            },
            .args_get => arm64_iter.emitArgsGet(e, u16At(code.ptr + pc + 1), pc_addr, epilogue_idx, pass),
            .args_len => arm64_iter.emitArgsLen(e, u16At(code.ptr + pc + 1), pc_addr, epilogue_idx, pass),
            .args_elem => arm64_iter.emitArgsElem(e, u16At(code.ptr + pc + 1), pc_addr, epilogue_idx, pass),
            .args_apply => {
                e.movImm64(3, @intFromPtr(code.ptr + pc + 3));
                e.movz(4, @truncate(u16At(code.ptr + pc + 1)), 0);
                e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_args_apply_stub") / 8));
                e.blr(9);
                e.emitCbnzTo(1, epilogue_idx, pass);
                e.mov64(22, 0);
            },
            .rest => {
                e.callHelper5(@intFromPtr(&jit.jitRest), pc_addr, u16At(code.ptr + pc + 1), epilogue_idx, pass);
                pushReg(e, 0);
            },
            .new_regexp => {
                e.callHelper4(@intFromPtr(&jit.jitNewRegExp), pc_addr, epilogue_idx, pass);
                pushReg(e, 0);
            },
            .in_, .instanceof_ => {
                e.callHelper4(if (op == .in_) @intFromPtr(&jit.jitIn) else @intFromPtr(&jit.jitInstanceOf), pc_addr, epilogue_idx, pass);
                e.stur64(0, 22, -16);
                e.subImm64(22, 22, 8);
            },
            .bit_not, .neg, .to_propkey, .inc, .dec => e.emitUnaryFast(op, pc_addr, epilogue_idx, pass),
            .add, .sub, .mul, .div, .bit_and, .bit_or, .bit_xor, .shl, .sar, .shr => e.emitBinaryOp(op, pc_addr, epilogue_idx, pass),
            .mod => arm64_iter.emitMod(e, pc_addr, epilogue_idx, pass),
            .lt, .le, .gt, .ge, .seq, .sne, .eq, .ne => e.emitCompareOp(op, pc_addr, epilogue_idx, pass),
            .not => {
                e.ldur64(0, 22, -8);
                e.emitTruthyTest();
                e.cmpImm64(2, 0);
                e.cset64(0, .eq);
                e.orrReg64(0, 0, 26);
                e.stur64(0, 22, -8);
            },
            .typeof_ => @import("jit_arm64_str.zig").emitTypeOfReg(e, 0, true),
            .to_str => @import("jit_arm64_priv.zig").emitToStr(e, pc_addr, epilogue_idx, pass),
            .to_numeric, .plus => {
                e.ldur64(0, 22, -8);
                e.cmpReg64(0, 25);
                const b_num1 = e.len;
                e.bCond(.lo, 0);
                e.eorReg64(2, 0, 25);
                e.lsrImm64(2, 2, 48);
                const b_num2 = e.len;
                e.cbz64(2, 0);
                if (op == .plus) {
                    e.callHelper5(@intFromPtr(&jit.jitUnaryOp), pc_addr, @backingInt(op), epilogue_idx, pass);
                    e.stur64(0, 22, -8);
                } else {
                    e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
                    e.mov64(22, 0);
                }
                e.buf[b_num1] |= (@as(u32, @intCast(e.len - b_num1)) & 0x7FFFF) << 5;
                e.buf[b_num2] |= (@as(u32, @intCast(e.len - b_num2)) & 0x7FFFF) << 5;
            },
            .jump => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                const rel: i32 = if (pass == 1) @as(i32, @intCast(pc_map[dst])) - @as(i32, @intCast(e.len)) else 0;
                e.bImm(rel);
            },
            .loop => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                e.ldrImm32(0, 19, @intCast(@offsetOf(Vm, "budget") / 4));
                e.subsImm32(0, 0, 1);
                e.strImm32(0, 19, @intCast(@offsetOf(Vm, "budget") / 4));
                e.emitBCondTo(.gt, if (pass == 1) pc_map[dst] else 0, pass);
                e.callHelper4(@intFromPtr(&jit.jitInterrupt), @intFromPtr(code.ptr + dst), epilogue_idx, pass);
                const rel2: i32 = if (pass == 1) @as(i32, @intCast(pc_map[dst])) - @as(i32, @intCast(e.len)) else 0;
                e.bImm(rel2);
            },
            .jump_false, .jump_true => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                e.ldur64(0, 22, -8);
                e.subImm64(22, 22, 8);
                e.emitTruthyTest();
                const target_w = if (pass == 1) pc_map[dst] else 0;
                if (op == .jump_false) e.emitCbzTo(2, target_w, pass) else e.emitCbnzTo(2, target_w, pass);
            },
            .jump_false_keep, .jump_true_keep => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                e.ldur64(0, 22, -8);
                e.emitTruthyTest();
                const target_w = if (pass == 1) pc_map[dst] else 0;
                if (op == .jump_false_keep) e.emitCbzTo(2, target_w, pass) else e.emitCbnzTo(2, target_w, pass);
                e.subImm64(22, 22, 8);
            },
            .jump_notnull_keep => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                e.ldur64(0, 22, -8);
                e.eorReg64(2, 0, 26);
                e.lsrImm64(2, 2, 1);
                e.cmpImm64(2, 1);
                e.emitBCondTo(.ne, if (pass == 1) pc_map[dst] else 0, pass);
                e.subImm64(22, 22, 8);
            },
            .jump_not_undef => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                e.ldur64(0, 22, -8);
                e.subImm64(2, 26, 2);
                e.cmpReg64(0, 2);
                e.emitBCondTo(.ne, if (pass == 1) pc_map[dst] else 0, pass);
                e.subImm64(22, 22, 8);
            },
            .call => {
                const argc = u16At(code.ptr + pc + 1);
                e.movImm64(3, @intFromPtr(code.ptr + pc + 3));
                e.movz(4, @truncate(argc), 0);
                e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_call_stub") / 8));
                e.blr(9);
                e.emitCbnzTo(1, epilogue_idx, pass);
                e.mov64(22, 0);
            },
            .new_ => {
                const argc = u16At(code.ptr + pc + 1);
                e.movImm64(3, @intFromPtr(code.ptr + pc + 3));
                e.movz(4, @truncate(argc), 0);
                e.movz(5, 0, 0);
                e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_new_stub") / 8));
                e.blr(9);
                e.emitCbnzTo(1, epilogue_idx, pass);
                e.mov64(22, 0);
            },
            .apply, .apply_new => {
                e.callHelper5(@intFromPtr(&jit.jitApply), @intFromPtr(code.ptr + pc + 1), @intFromBool(op == .apply_new), epilogue_idx, pass);
                e.mov64(22, 0);
            },
            .ret => {
                e.ldur64(0, 22, -8);
                e.subImm64(22, 22, 8);
                e.movz(1, 0, 0);
                const rel: i32 = if (pass == 1) @as(i32, @intCast(epilogue_idx)) - @as(i32, @intCast(e.len)) else 0;
                e.bImm(rel);
            },
            .ret_undef => {
                e.subImm64(0, 26, 2);
                e.movz(1, 0, 0);
                const rel: i32 = if (pass == 1) @as(i32, @intCast(epilogue_idx)) - @as(i32, @intCast(e.len)) else 0;
                e.bImm(rel);
            },
            .push_try => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                arm64_iter.emitPushTry(e, @intCast(dst));
            },
            .pop_try => e.subImm64(22, 22, 16),
            .gosub => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                const ret_bc = pc + 5;
                if (ret_bc < 65536) e.movz(0, @intCast(ret_bc), 0) else e.movImm64(0, ret_bc);
                e.orrReg64(0, 0, 25);
                e.strImm64(0, 22, 0);
                e.addImm64(22, 22, 8);
                const rel: i32 = if (pass == 1) @as(i32, @intCast(pc_map[dst])) - @as(i32, @intCast(e.len)) else 0;
                e.bImm(rel);
            },
            .ret_sub => {
                e.ldur64(0, 22, -8);
                e.subImm64(22, 22, 8);
                var g_pc: usize = 0;
                var gosub_count: u32 = 0;
                while (g_pc < code.len) {
                    const g_op: Op = @fromBackingInt(@intCast(code[g_pc]));
                    const g_step = instrLen(g_op) orelse return false;
                    if (g_op == .gosub) {
                        gosub_count += 1;
                        if (gosub_count > 4096) return false;
                        const ret_bc = g_pc + 5;
                        if (ret_bc < 65536) e.movz(2, @intCast(ret_bc), 0) else e.movImm64(2, ret_bc);
                        e.cmpReg32(0, 2);
                        e.emitBCondTo(.eq, if (pass == 1) pc_map[ret_bc] else 0, pass);
                    }
                    g_pc += g_step;
                }
            },
            .opt_chain => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                arm64_iter.emitOptChain(e, if (pass == 1) pc_map[dst] else 0, @as(u12, code[pc + 5]) * 8, pass);
            },
            .iter_drop => e.subImm64(22, 22, 24),
            .iter_close => arm64_iter.emitIterClose(e, pc_addr, epilogue_idx, pass),
            .iter_init => arm64_iter.emitIterInit(e, pc_addr, epilogue_idx, pass),
            .iter_step => arm64_iter.emitIterStep(e, pc_addr, epilogue_idx, pass),
            .for_in_start => arm64_iter.emitForInStart(e, pc_addr, epilogue_idx, pass),
            .ctor_ret_check => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                arm64_iter.emitCtorRetCheck(e, if (pass == 1) pc_map[dst] else 0, pc_addr, epilogue_idx, pass);
            },
            .iter_next => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                arm64_iter.emitIterNext(e, if (pass == 1) pc_map[dst] else 0, pc_addr, @intFromPtr(code.ptr + pc + 5), epilogue_idx, pass);
            },
            .for_in_next => {
                const dst = targetPc(pc, 9, relAt(code.ptr + pc + 5));
                if (dst > code.len) return false;
                arm64_iter.emitForInNext(e, code.ptr + pc, if (pass == 1) pc_map[dst] else 0, pc_addr, @intFromPtr(code.ptr + pc + 9), epilogue_idx, pass);
            },
            .iter_result, .with_get, .with_get_call, .with_put, .with_delete => {
                const is_9 = op != .iter_result;
                const rel_off: usize = if (is_9) 5 else 1;
                const base_off: usize = if (is_9) 9 else 5;
                const dst = targetPc(pc, base_off, relAt(code.ptr + pc + rel_off));
                if (dst > code.len) return false;
                arm64_iter.emitBranchSlow(e, op, if (pass == 1) pc_map[dst] else 0, pc_addr, @intFromPtr(code.ptr + pc + step), epilogue_idx, pass);
            },
            .get_private => @import("jit_arm64_priv.zig").emitGetPrivate(e, pc_addr, epilogue_idx, pass),
            .put_private => @import("jit_arm64_priv.zig").emitPutPrivate(e, pc_addr, epilogue_idx, pass),
            .define_private => @import("jit_arm64_priv.zig").emitDefinePrivate(e, pc_addr, epilogue_idx, pass),
            .pow => @import("jit_arm64_priv.zig").emitPow(e, pc_addr, epilogue_idx, pass),
            .delete_elem => @import("jit_arm64_priv.zig").emitDeleteElem(e, pc_addr, epilogue_idx, pass),
            .object_spread => @import("jit_arm64_priv.zig").emitObjectSpread(e, pc_addr, epilogue_idx, pass),
            .array_spread => @import("jit_arm64_priv.zig").emitArraySpread(e, pc_addr, epilogue_idx, pass),
            .get_import => @import("jit_arm64_priv.zig").emitGetImport(e, pc_addr, epilogue_idx, pass),
            .define_elem => {
                e.callHelper4(@intFromPtr(&@import("jit_calls_slow.zig").jitDefineElem), pc_addr, epilogue_idx, pass);
                e.subImm64(22, 22, 16);
            },
            .array_append => e.emitArrayAppend(pc_addr, epilogue_idx, pass),
            .async_start, .initial_yield, .yield_, .yield_raw, .await_, .resume_throw => arm64_coro.emitCoroOp(e, op, pc_addr, 0, epilogue_idx, pass),
            .resume_next => {
                const dst = targetPc(pc, 5, relAt(code.ptr + pc + 1));
                if (dst > code.len) return false;
                arm64_coro.emitCoroOp(e, op, pc_addr, if (pass == 1) pc_map[dst] else 0, epilogue_idx, pass);
            },
            else => @import("jit_arm64_resume.zig").emitMiscOp(e, op, code.ptr + pc, pc_addr, epilogue_idx, pass),
        }
        if (e.overflow) return false;
        pc += step;
    }

    if (pass == 0) {
        pc_map[code.len] = e.len;
    } else if (pc_map[code.len] != e.len) {
        return false;
    }

    e.ldpOffset64(23, 24, 31, 2);
    e.ldpPost64(29, 30, 31, 4);
    e.ret();
    return !e.overflow;
}

threadlocal var targets_buf: [enc.max_bc_len + 1]bool = undefined;
threadlocal var pc_map_buf: [enc.max_bc_len + 1]u32 = undefined;
threadlocal var inst_words_buf: [enc.max_inst_words]u32 = undefined;

pub fn compile(vm: *Vm, fp: *bc.FuncProto) ?JitFn {
    if (comptime !jit.enabled) return null;
    if (fp.code.len == 0 or fp.code.len > enc.max_bc_len) return null;
    const targets = targets_buf[0 .. fp.code.len + 1];
    if (!arm64_fuse.computeJumpTargets(fp.code, targets, &instrLen)) return null;
    var e = Emitter{ .buf = &inst_words_buf, .long_branches = fp.code.len > 15_000 };
    if (!emitFunction(&e, fp, targets, pc_map_buf[0 .. fp.code.len + 1], 0, 0) or (!e.long_branches and e.len > 250_000)) {
        if (e.long_branches) return null;
        e = .{ .buf = &inst_words_buf, .long_branches = true };
        if (!emitFunction(&e, fp, targets, pc_map_buf[0 .. fp.code.len + 1], 0, 0)) return null;
    }
    const epilogue_idx = pc_map_buf[fp.code.len];
    e.len = 0;
    e.overflow = false;
    if (!emitFunction(&e, fp, targets, pc_map_buf[0 .. fp.code.len + 1], epilogue_idx, 1)) return null;
    const jfn = (if (fp.borrowed_code) jit.global_jit_pool.allocCode(std.heap.page_allocator, inst_words_buf[0..e.len]) else vm.jit_pool.allocCode(vm.raw_gpa, inst_words_buf[0..e.len])) orelse return null;
    arm64_fuse.buildCatchMap(vm, fp, pc_map_buf[0 .. fp.code.len + 1], &instrLen);
    arm64_coro.buildResumeMap(vm, fp, pc_map_buf[0 .. fp.code.len + 1], &instrLen);
    return jfn;
}
