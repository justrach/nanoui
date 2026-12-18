//! Shared ARM64 Baseline JIT runtime trampolines:
//! 1. `getResumeStub`: resumes a JIT-compiled function directly at a `push_try` catch PC
//!    after exception unwinding (`handleChildErr`), avoiding interpreter deoptimization.
//! 2. `getFastGetterStub`: dispatches accessor getters (`ic.is_accessor`, `mega_ic`)
//!    inline in ARM64 (`undefined`, `.native` tail-call, or `.closure` via `fast_call_stub`).
//! 3. `getFastArgsApplyStub`: executes `fn.apply(thisArg, arguments)` (`Op.args_apply`)
//!    inline in ARM64 without materializing `arguments` or entering C.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const bc = @import("bytecode.zig");
const fr = @import("frame.zig");
const Frame = fr.Frame;
const heap = @import("heap.zig");
const objmod = @import("object.zig");
const Object = objmod.Object;
const Value = @import("value.zig").Value;
const b_fn = @import("b_function.zig");
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const jit_calls = @import("jit_calls.zig");
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;

comptime {
    std.debug.assert(@offsetOf(heap.Accessor, "cell") == 0);
    std.debug.assert(@offsetOf(heap.Accessor, "get") % 8 == 0);
}

pub const ResumeStubFn = *const fn (
    vm: *Vm,
    f: *Frame,
    bp: [*]Value,
    sp: [*]Value,
    target: *const anyopaque,
) callconv(.c) JitResult;

var cached_resume_stub: ?ResumeStubFn = null;
var cached_getter_stub: ?*const anyopaque = null;
var cached_args_apply_stub: ?*const anyopaque = null;
const stub_mod = @import("jit_arm64_stub.zig");

fn allocSmallStub(words: []const u32) ?*const anyopaque {
    const jfn = jit.global_jit_pool.allocCode(std.heap.page_allocator, words) orelse return null;
    return @ptrCast(jfn);
}

pub fn getResumeStub() ?ResumeStubFn {
    if (comptime !jit.enabled) return null;
    if (cached_resume_stub) |s| return s;
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };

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
    e.mov64(9, 4);
    e.ldrImm64(8, 20, @intCast(@offsetOf(Frame, "fp") / 8));
    e.movz(25, 0xFFF9, 3);
    e.movz(26, 2, 0);
    e.movk(26, 0xFFFA, 3);
    e.movz(27, 0xFFFB, 3);
    const bl_idx = e.len;
    e.blImm(0);
    e.ldrImm64(27, 31, 10);
    e.ldpOffset64(25, 26, 31, 8);
    e.ldpOffset64(23, 24, 31, 6);
    e.ldpOffset64(21, 22, 31, 4);
    e.ldpOffset64(19, 20, 31, 2);
    e.ldpPost64(29, 30, 31, 12);
    e.ret();

    e.buf[bl_idx] |= @as(u32, @intCast(e.len - bl_idx)) & 0x03FF_FFFF;
    e.stpPre64(29, 30, 31, -4);
    e.addImm64(29, 31, 0);
    e.stpOffset64(23, 24, 31, 2);
    e.ldrImm64(23, 8, @intCast(@offsetOf(bc.FuncProto, "constants") / 8));
    e.ldrImm64(24, 8, @intCast(@offsetOf(bc.FuncProto, "ics") / 8));
    e.br(9);

    if (e.overflow) return null;
    const raw = allocSmallStub(stub_mod.stub_words_buf[0..e.len]) orelse return null;
    cached_resume_stub = @ptrCast(@alignCast(raw));
    return cached_resume_stub;
}

pub fn getFastGetterStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_getter_stub) |s| return s;
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };

    // Entry: x0 = slot_bits (T_INTERNAL | *Accessor), x3 = pc_addr, [x22, #-8] = recv.
    e.ubfm64(5, 0, 0, 47);
    e.ldrImm64(6, 5, @intCast(@offsetOf(heap.Accessor, "get") / 8));
    e.subImm64(7, 26, 2);
    e.cmpReg64(6, 7);
    const b_not_undef = e.len;
    e.bCond(.ne, 0);
    e.mov64(0, 7);
    e.movz(1, 0, 0);
    e.ret();

    e.buf[b_not_undef] |= (@as(u32, @intCast(e.len - b_not_undef)) & 0x7FFFF) << 5;
    e.eorReg64(7, 6, 27);
    e.lsrImm64(8, 7, 48);
    const b_slow = e.len;
    e.cbnz64(8, 0);
    e.ldrbImm(8, 7, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(8, @backingInt(objmod.Class.native));
    const b_not_native = e.len;
    e.bCond(.ne, 0);
    e.ldrhImm(8, 7, @intCast(@offsetOf(Object, "flags") / 2));
    const b_host_class = e.len;
    e.tbnz32(8, @bitOffsetOf(objmod.Flags, "host_class"), 0);
    @import("jit_arm64_intrinsics.zig").emitGetterIntrinsics(&e);
    e.mov64(4, 7);
    e.mov64(2, 22);
    e.mov64(1, 20);
    e.mov64(0, 19);
    e.movImm64(9, @intFromPtr(&jit_calls.jitCallNativeGetter));
    e.br(9);

    e.buf[b_not_native] |= (@as(u32, @intCast(e.len - b_not_native)) & 0x7FFFF) << 5;
    e.addImm64(9, 22, 16);
    e.ldrImm64(10, 19, @intCast(@offsetOf(Vm, "stack_end") / 8));
    e.cmpReg64(9, 10);
    const b_stack_ovf = e.len;
    e.bCond(.hi, 0);
    e.ldur64(8, 22, -8);
    e.stpOffset64(8, 6, 22, 0);
    e.stpPre64(29, 30, 31, -4);
    e.addImm64(29, 31, 0);
    e.strImm64(22, 31, 2);
    e.mov64(22, 9);
    e.addImm64(3, 3, 5);
    e.movz(4, 0, 0);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_call_stub") / 8));
    e.blr(9);
    e.ldrImm64(22, 31, 2);
    e.ldpPost64(29, 30, 31, 4);
    const b_err = e.len;
    e.cbnz64(1, 0);
    e.ldrImm64(0, 22, 0);
    e.ret();
    e.buf[b_err] |= (@as(u32, @intCast(e.len - b_err)) & 0x7FFFF) << 5;
    e.strImm64(22, 19, @intCast(@offsetOf(Vm, "sp") / 8));
    e.ret();

    const slow_idx = e.len;
    e.buf[b_slow] |= (@as(u32, @intCast(slow_idx - b_slow)) & 0x7FFFF) << 5;
    e.buf[b_host_class] |= (@as(u32, @intCast(slow_idx - b_host_class)) & 0x3FFF) << 5;
    e.buf[b_stack_ovf] |= (@as(u32, @intCast(slow_idx - b_stack_ovf)) & 0x7FFFF) << 5;
    e.mov64(4, 0);
    e.mov64(2, 22);
    e.mov64(1, 20);
    e.mov64(0, 19);
    e.movImm64(9, @intFromPtr(&jit.jitCallGetter));
    e.br(9);

    if (e.overflow) return null;
    cached_getter_stub = allocSmallStub(stub_mod.stub_words_buf[0..e.len]);
    return cached_getter_stub;
}

pub fn getFastArgsApplyStub() ?*const anyopaque {
    if (comptime !jit.enabled) return null;
    if (cached_args_apply_stub) |s| return s;
    var e = Emitter{ .buf = &stub_mod.stub_words_buf };

    // Entry: x3 = next_pc, x4 = slot, [x22 - 24..x22] = [recv, fn_val, this_arg].
    e.ldrRegScaled64(5, 21, 4);
    e.addImm64(6, 26, 2);
    e.cmpReg64(5, 6);
    const b_not_hole = e.len;
    e.bCond(.ne, 0);

    e.ldur64(6, 22, -16);
    e.eorReg64(6, 6, 27);
    e.lsrImm64(7, 6, 48);
    const b_fn_not_obj = e.len;
    e.cbnz64(7, 0);
    e.ldrbImm(7, 6, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(7, @backingInt(objmod.Class.native));
    const b_fn_not_nat = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(7, 6, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm64(7, 7, @intCast(@offsetOf(objmod.NativeData, "func") / 8));
    e.movImm64(8, @intFromPtr(&b_fn.fnApply));
    e.cmpReg64(7, 8);
    const b_not_apply = e.len;
    e.bCond(.ne, 0);

    e.ldur64(0, 22, -24);
    e.eorReg64(6, 0, 27);
    e.lsrImm64(7, 6, 48);
    const b_recv_not_obj = e.len;
    e.cbnz64(7, 0);
    e.ldrhImm(7, 6, @intCast(@offsetOf(Object, "flags") / 2));
    const b_recv_not_call = e.len;
    e.tbz32(7, @bitOffsetOf(objmod.Flags, "callable"), 0);

    e.ldrImm32(8, 20, @intCast(@offsetOf(Frame, "argc") / 4));
    e.cmpImm64(8, 32);
    const b_argc_big = e.len;
    e.bCond(.hi, 0);
    e.subImm64(9, 22, 8);
    e.addRegLsl64(10, 9, 8, 3);
    e.ldrImm64(11, 19, @intCast(@offsetOf(Vm, "stack_end") / 8));
    e.cmpReg64(10, 11);
    const b_stack_ovf = e.len;
    e.bCond(.hi, 0);

    e.ldur64(2, 22, -8);
    e.stur64(2, 22, -24);
    e.stur64(0, 22, -16);
    e.ldrImm64(6, 20, @intCast(@offsetOf(Frame, "args") / 8));
    e.movz(7, 0, 0);
    const copy_loop = e.len;
    e.cmpReg32(7, 8);
    const b_copy_done = e.len;
    e.bCond(.hs, 0);
    e.ldrRegScaled64(11, 6, 7);
    e.strRegScaled64(11, 9, 7);
    e.addImm64(7, 7, 1);
    e.bImm(@as(i32, @intCast(copy_loop)) - @as(i32, @intCast(e.len)));
    e.buf[b_copy_done] |= (@as(u32, @intCast(e.len - b_copy_done)) & 0x7FFFF) << 5;

    e.mov64(22, 10);
    e.mov64(4, 8);
    e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_call_stub") / 8));
    e.br(9);

    const slow_idx = e.len;
    e.buf[b_not_hole] |= (@as(u32, @intCast(slow_idx - b_not_hole)) & 0x7FFFF) << 5;
    e.buf[b_fn_not_obj] |= (@as(u32, @intCast(slow_idx - b_fn_not_obj)) & 0x7FFFF) << 5;
    e.buf[b_fn_not_nat] |= (@as(u32, @intCast(slow_idx - b_fn_not_nat)) & 0x7FFFF) << 5;
    e.buf[b_not_apply] |= (@as(u32, @intCast(slow_idx - b_not_apply)) & 0x7FFFF) << 5;
    e.buf[b_recv_not_obj] |= (@as(u32, @intCast(slow_idx - b_recv_not_obj)) & 0x7FFFF) << 5;
    e.buf[b_recv_not_call] |= (@as(u32, @intCast(slow_idx - b_recv_not_call)) & 0x3FFF) << 5;
    e.buf[b_argc_big] |= (@as(u32, @intCast(slow_idx - b_argc_big)) & 0x7FFFF) << 5;
    e.buf[b_stack_ovf] |= (@as(u32, @intCast(slow_idx - b_stack_ovf)) & 0x7FFFF) << 5;
    e.mov64(2, 22);
    e.mov64(1, 20);
    e.mov64(0, 19);
    e.movImm64(9, @intFromPtr(&jit.jitArgsApply));
    e.br(9);

    if (e.overflow) return null;
    cached_args_apply_stub = allocSmallStub(stub_mod.stub_words_buf[0..e.len]);
    return cached_args_apply_stub;
}

pub fn emitMiscOp(e: *Emitter, op: bc.Op, pc_ptr: [*]const u8, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    switch (op) {
        .get_super_ctor => {
            e.ldur64(0, 22, -8);
            e.eorReg64(2, 0, 27);
            e.ldrbImm(3, 2, @intCast(@offsetOf(Object, "flags")));
            const b1 = e.len;
            e.tbnz32(3, @bitOffsetOf(objmod.Flags, "exotic"), 0);
            e.ldrImm64(2, 2, @intCast(@offsetOf(Object, "shape") / 8));
            e.ldrImm64(2, 2, @intCast(@offsetOf(@import("shape.zig").Shape, "proto") / 8));
            const b2 = e.len;
            e.cbz64(2, 0);
            e.ldrbImm(3, 2, @intCast(@offsetOf(Object, "flags")));
            const b3 = e.len;
            e.tbz32(3, @bitOffsetOf(objmod.Flags, "constructor"), 0);
            e.orrReg64(0, 2, 27);
            e.stur64(0, 22, -8);
            const b_done = e.len;
            e.bImm(0);
            const slow_idx = e.len;
            e.buf[b1] |= (@as(u32, @intCast(slow_idx - b1)) & 0x3FFF) << 5;
            e.buf[b2] |= (@as(u32, @intCast(slow_idx - b2)) & 0x7FFFF) << 5;
            e.buf[b3] |= (@as(u32, @intCast(slow_idx - b3)) & 0x3FFF) << 5;
            e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.mov64(22, 0);
            e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
        },
        .super_call => {
            const argc = std.mem.readInt(u16, (pc_ptr + 1)[0..2], .little);
            e.movImm64(3, pc_addr + 3);
            e.movz(4, argc, 0);
            e.movz(5, 1, 0);
            e.ldrImm64(9, 19, @intCast(@offsetOf(Vm, "fast_new_stub") / 8));
            e.blr(9);
            e.emitCbnzTo(1, epilogue_idx, pass);
            e.mov64(22, 0);
        },
        .super_get => {
            e.callHelper4(@intFromPtr(&jit.jitSuperGet), pc_addr, epilogue_idx, pass);
            e.stur64(0, 22, -24);
            e.subImm64(22, 22, 16);
        },
        .define_method => {
            e.callHelper5(@intFromPtr(&jit.jitDefineMethod), pc_addr, pc_ptr[1], epilogue_idx, pass);
            e.subImm64(22, 22, 16);
        },
        else => {
            e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.mov64(22, 0);
        },
    }
}

pub fn emitUnaryFast(e: *Emitter, op: bc.Op, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    e.ldur64(0, 22, -8);
    switch (op) {
        .bit_not => {
            e.eorReg64(2, 0, 25);
            e.lsrImm64(2, 2, 48);
            const b_slow = e.len;
            e.cbnz64(2, 0);
            e.mvn32(0, 0);
            e.orrReg64(0, 0, 25);
            e.stur64(0, 22, -8);
            const b_done = e.len;
            e.bImm(0);
            e.buf[b_slow] |= (@as(u32, @intCast(e.len - b_slow)) & 0x7FFFF) << 5;
            e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.mov64(22, 0);
            e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
        },
        .neg => {
            e.eorReg64(2, 0, 25);
            e.lsrImm64(2, 2, 48);
            const b_not_int = e.len;
            e.cbnz64(2, 0);
            const b_zero = e.len;
            e.cbz32(0, 0);
            e.subsReg32(2, 31, 0);
            const b_ovf = e.len;
            e.bCond(.vs, 0);
            e.orrReg64(0, 2, 25);
            const b_done1 = e.len;
            e.bImm(0);

            e.buf[b_zero] |= (@as(u32, @intCast(e.len - b_zero)) & 0x7FFFF) << 5;
            e.movz(0, 0x8000, 3);
            const b_done2 = e.len;
            e.bImm(0);

            e.buf[b_ovf] |= (@as(u32, @intCast(e.len - b_ovf)) & 0x7FFFF) << 5;
            e.movz(0, 0x41E0, 3);
            const b_done3 = e.len;
            e.bImm(0);

            e.buf[b_not_int] |= (@as(u32, @intCast(e.len - b_not_int)) & 0x7FFFF) << 5;
            e.cmpReg64(0, 25);
            const b_not_f64 = e.len;
            e.bCond(.hs, 0);
            e.fmovToD(0, 0);
            e.fnegD(0, 0);
            @import("jit_arm64_ops.zig").emitBoxNumberFromD0(e);
            const b_done4 = e.len;
            e.bImm(0);

            e.buf[b_not_f64] |= (@as(u32, @intCast(e.len - b_not_f64)) & 0x7FFFF) << 5;
            e.subReg64(2, 0, 26);
            e.addImm64(2, 2, 2);
            e.cmpImm64(2, 3);
            const b_slow = e.len;
            e.bCond(.hi, 0);
            const b_undef = e.len;
            e.cbz64(2, 0);
            e.cmpImm64(2, 3);
            const b_true = e.len;
            e.bCond(.eq, 0);
            e.movz(0, 0x8000, 3);
            const b_done5 = e.len;
            e.bImm(0);

            e.buf[b_undef] |= (@as(u32, @intCast(e.len - b_undef)) & 0x7FFFF) << 5;
            e.movz(0, 0x7FF8, 3);
            const b_done6 = e.len;
            e.bImm(0);

            e.buf[b_true] |= (@as(u32, @intCast(e.len - b_true)) & 0x7FFFF) << 5;
            e.movImm64(0, @import("value.zig").Value.fromInt(-1).bits);
            const b_done7 = e.len;
            e.bImm(0);

            e.buf[b_slow] |= (@as(u32, @intCast(e.len - b_slow)) & 0x7FFFF) << 5;
            e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.mov64(22, 0);
            const b_end = e.len;
            e.bImm(0);

            const store_idx = e.len;
            e.buf[b_done1] |= @as(u32, @intCast(store_idx - b_done1)) & 0x03FF_FFFF;
            e.buf[b_done2] |= @as(u32, @intCast(store_idx - b_done2)) & 0x03FF_FFFF;
            e.buf[b_done3] |= @as(u32, @intCast(store_idx - b_done3)) & 0x03FF_FFFF;
            e.buf[b_done4] |= @as(u32, @intCast(store_idx - b_done4)) & 0x03FF_FFFF;
            e.buf[b_done5] |= @as(u32, @intCast(store_idx - b_done5)) & 0x03FF_FFFF;
            e.buf[b_done6] |= @as(u32, @intCast(store_idx - b_done6)) & 0x03FF_FFFF;
            e.buf[b_done7] |= @as(u32, @intCast(store_idx - b_done7)) & 0x03FF_FFFF;
            e.stur64(0, 22, -8);
            e.buf[b_end] |= @as(u32, @intCast(e.len - b_end)) & 0x03FF_FFFF;
        },
        .to_propkey => {
            e.subReg64(2, 0, 25);
            e.lsrImm64(2, 2, 48);
            const b_int = e.len;
            e.cbz64(2, 0);
            e.subImm64(3, 2, 3);
            e.cmpImm64(3, 1);
            const b_str_sym = e.len;
            e.bCond(.ls, 0);
            e.callHelper5(@intFromPtr(&jit.jitSlowOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.mov64(22, 0);
            e.buf[b_int] |= (@as(u32, @intCast(e.len - b_int)) & 0x7FFFF) << 5;
            e.buf[b_str_sym] |= (@as(u32, @intCast(e.len - b_str_sym)) & 0x7FFFF) << 5;
        },
        else => {
            e.eorReg64(2, 0, 25);
            e.lsrImm64(2, 2, 48);
            const b_slow1 = e.len;
            e.cbnz64(2, 0);
            if (op == .inc) e.addsImm32(0, 0, 1) else e.subsImm32(0, 0, 1);
            const b_slow2 = e.len;
            e.bCond(.vs, 0);
            e.orrReg64(0, 0, 25);
            const b_done = e.len;
            e.bImm(0);
            const slow_idx = e.len;
            e.buf[b_slow1] |= (@as(u32, @intCast(slow_idx - b_slow1)) & 0x7FFFF) << 5;
            e.buf[b_slow2] |= (@as(u32, @intCast(slow_idx - b_slow2)) & 0x7FFFF) << 5;
            e.callHelper5(@intFromPtr(&jit.jitUnaryOp), pc_addr, @backingInt(op), epilogue_idx, pass);
            e.buf[b_done] |= @as(u32, @intCast(e.len - b_done)) & 0x03FF_FFFF;
            e.stur64(0, 22, -8);
        },
    }
}

pub fn emitLocCheck(e: *Emitter, op: bc.Op, code_ptr: [*]const u8, pc: usize, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    const slot = std.mem.readInt(u16, (code_ptr + pc + 1)[0..2], .little);
    const name_idx = std.mem.readInt(u32, (code_ptr + pc + 3)[0..4], .little);
    if (slot < 4096) e.ldrImm64(0, 21, @intCast(slot)) else {
        e.movz(3, @intCast(slot), 0);
        e.ldrRegScaled64(0, 21, 3);
    }
    e.addImm64(2, 26, 2);
    e.cmpReg64(0, 2);
    const before_call = e.len;
    e.bCond(.ne, 0);
    e.callHelper5(@intFromPtr(&jit.jitThrowTdz), pc_addr, name_idx, epilogue_idx, pass);
    e.buf[before_call] |= (@as(u32, @intCast(e.len - before_call)) & 0x7FFFF) << 5;
    if (op == .get_loc_check) {
        e.strImm64(0, 22, 0);
        e.addImm64(22, 22, 8);
    } else {
        e.ldur64(0, 22, -8);
        e.subImm64(22, 22, 8);
        if (slot < 4096) e.strImm64(0, 21, @intCast(slot)) else {
            e.movz(3, @intCast(slot), 0);
            e.strRegScaled64(0, 21, 3);
        }
    }
}

pub fn emitEnvOp(e: *Emitter, op: bc.Op, code_ptr: [*]const u8, pc: usize, pc_addr: usize, epilogue_idx: u32, pass: u1) void {
    const depth = code_ptr[pc + 1];
    const slot = std.mem.readInt(u16, (code_ptr + pc + 2)[0..2], .little);
    const slot_off: u32 = @sizeOf(heap.Env) / 8 + slot;
    e.ldrImm64(2, 20, @intCast(@offsetOf(Frame, "env") / 8));
    if (depth <= 16) {
        var d: u8 = 0;
        while (d < depth) : (d += 1) {
            e.ldrImm64(2, 2, @intCast(@offsetOf(heap.Env, "parent") / 8));
        }
    } else {
        e.movz(3, depth, 0);
        const loop_idx = e.len;
        e.ldrImm64(2, 2, @intCast(@offsetOf(heap.Env, "parent") / 8));
        e.subsImm32(3, 3, 1);
        e.bCond(.ne, @as(i32, @intCast(loop_idx)) - @as(i32, @intCast(e.len)));
    }
    if (op == .get_env_check or op == .put_env_check) {
        const name_idx = std.mem.readInt(u32, (code_ptr + pc + 4)[0..4], .little);
        if (slot_off < 4096) e.ldrImm64(0, 2, @intCast(slot_off)) else {
            e.movImm64(4, slot_off);
            e.ldrRegScaled64(0, 2, 4);
        }
        e.addImm64(3, 26, 2);
        e.cmpReg64(0, 3);
        const before_call = e.len;
        e.bCond(.ne, 0);
        e.callHelper5(@intFromPtr(&jit.jitThrowTdz), pc_addr, name_idx, epilogue_idx, pass);
        e.buf[before_call] |= (@as(u32, @intCast(e.len - before_call)) & 0x7FFFF) << 5;
    }
    if (op == .get_env) {
        if (slot_off < 4096) e.ldrImm64(0, 2, @intCast(slot_off)) else {
            e.movImm64(4, slot_off);
            e.ldrRegScaled64(0, 2, 4);
        }
        e.strImm64(0, 22, 0);
        e.addImm64(22, 22, 8);
    } else if (op == .get_env_check) {
        e.strImm64(0, 22, 0);
        e.addImm64(22, 22, 8);
    } else {
        e.ldur64(0, 22, -8);
        e.subImm64(22, 22, 8);
        if (slot_off < 4096) e.strImm64(0, 2, @intCast(slot_off)) else {
            if (op == .put_env) e.movImm64(4, slot_off);
            e.strRegScaled64(0, 2, 4);
        }
    }
}
