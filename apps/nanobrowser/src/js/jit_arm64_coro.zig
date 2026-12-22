//! Baseline ARM64 JIT support for `async` and generator (`function*`) coroutines.
//! Handles emission of `.async_start`, suspension (`.initial_yield`, `.yield_`,
//! `.yield_raw`, `.await_`), resume control flow (`.resume_next`, `.resume_throw`),
//! resume-point mapping, and native re-entry from `coroutine.resumeRun`.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = @import("value.zig").Value;
const bc = @import("bytecode.zig");
const Op = bc.Op;
const fr = @import("frame.zig");
const Frame = fr.Frame;
const interp = @import("interp.zig");
const slow = @import("interp_slow.zig");
const iter = @import("iter.zig");
const api = @import("vm_api.zig");
const coroutine = @import("coroutine.zig");
const Coroutine = coroutine.Coroutine;
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const Emitter = @import("jit_arm64_enc.zig").Emitter;
const arm64_resume = @import("jit_arm64_resume.zig");

/// Non-zero `JitResult.err` sentinel indicating the frame suspended cleanly via
/// `suspendFrame` and left its saved activation on `co`.
pub const suspend_err_code: u64 = 4;

pub fn jitAsyncStart(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    coroutine.asyncStart(vm, f) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitSuspend(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, op_raw: u32) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(op_raw))));
    const r = slow.suspendFrame(vm, f, op, sp) catch |e| return jit.errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = suspend_err_code };
}

pub fn jitResumeThrow(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    f.pc = pc;
    vm.exception = (sp - 1)[0];
    vm.sp = sp - 1;
    // `jit.errRes(vm, sp - 1, error.Thrown)` spelled out: an error known at
    // comptime through `encodeErr`'s inline switch crashes Zig 0.17.0's
    // Debug codegen (SIGSEGV).
    return .{ .bits = 0, .err = 1 };
}

pub fn emitCoroOp(e: *Emitter, op: Op, pc_addr: usize, target_word: u32, epilogue_idx: u32, pass: u1) void {
    switch (op) {
        .async_start => e.callHelper4(@intFromPtr(&jitAsyncStart), pc_addr, epilogue_idx, pass),
        .initial_yield, .yield_, .yield_raw, .await_ => {
            e.callHelper5(@intFromPtr(&jitSuspend), pc_addr, @backingInt(op), epilogue_idx, pass);
        },
        .resume_throw => {
            e.ldur64(0, 22, -8);
            e.subImm64(22, 22, 8);
            e.subReg64(2, 0, 25);
            e.cmpImm64(2, 1);
            const b_not_throw = e.len;
            e.bCond(.ne, 0);
            e.callHelper4(@intFromPtr(&jitResumeThrow), pc_addr, epilogue_idx, pass);
            e.buf[b_not_throw] |= (@as(u32, @intCast(e.len - b_not_throw)) & 0x7FFFF) << 5;
        },
        .resume_next => {
            e.ldur64(0, 22, -8);
            e.subImm64(22, 22, 8);
            e.subReg64(2, 0, 25);
            e.emitCbzTo(2, target_word, pass);
            e.cmpImm64(2, 1);
            const b_not_throw = e.len;
            e.bCond(.ne, 0);
            e.callHelper4(@intFromPtr(&jitResumeThrow), pc_addr, epilogue_idx, pass);
            e.buf[b_not_throw] |= (@as(u32, @intCast(e.len - b_not_throw)) & 0x7FFFF) << 5;
        },
        else => unreachable,
    }
}

pub fn buildResumeMap(vm: *Vm, fp: *bc.FuncProto, pc_map: []const u32, instrLen: *const fn (Op) ?usize) void {
    if (fp.resume_map.len > 0 or (!fp.is_generator and !fp.is_async)) return;
    const code = fp.code;
    var count: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const op: Op = @fromBackingInt(@intCast(code[pc]));
        const step = instrLen(op) orelse return;
        switch (op) {
            .initial_yield, .yield_, .yield_raw, .await_ => count += 1,
            else => {},
        }
        pc += step;
    }
    if (count == 0) return;
    const alloc = if (fp.borrowed_code) @import("script_cache.zig").permanentAlloc() else vm.gpa;
    const entries = alloc.alloc(bc.CatchEntry, count) catch return;
    var idx: usize = 0;
    pc = 0;
    while (pc < code.len) {
        const op: Op = @fromBackingInt(@intCast(code[pc]));
        const step = instrLen(op).?;
        switch (op) {
            .initial_yield, .yield_, .yield_raw, .await_ => {
                const next_pc = pc + step;
                entries[idx] = .{ .bc_pc = @intCast(next_pc), .word_off = pc_map[next_pc] };
                idx += 1;
            },
            else => {},
        }
        pc += step;
    }
    fp.resume_map = entries;
}

/// Handles coroutine completion or uncaught throw when returning from JIT child frame.
pub fn handleChildFinish(vm: *Vm, caller_sp: [*]Value, child_f: *Frame, err: Error) JitResult {
    if (child_f.co) |co| {
        if (err == error.Thrown and co.kind == .async_fn) {
            const r = coroutine.rejectAsync(vm, co) catch |e| {
                vm.frame_top -= 1;
                return jit.errRes(vm, caller_sp, e);
            };
            const ret_sp = child_f.ret_sp;
            vm.frame_top -= 1;
            ret_sp[0] = r;
            return .{ .bits = @intFromPtr(ret_sp + 1), .err = 0 };
        }
        co.state = .done;
    }
    vm.frame_top -= 1;
    return jit.errRes(vm, caller_sp, err);
}

/// Resumes a JIT-compiled suspended coroutine frame at `co.pc_offset`.
/// Returns `null` if the function is not JITted or lacks a matching resume site.
pub fn tryResumeJit(vm: *Vm, f: *Frame, co: *Coroutine, base: [*]Value, sp: [*]Value) Error!?Value {
    if (comptime !jit.enabled) return null;
    const fp = co.fp;
    const jfn = (if (fp.jit_fn) |p| @as(jit.JitFn, @ptrCast(@alignCast(p))) else jit.getOrCompile(vm, fp)) orelse return null;
    const word_off = fp.findResumeWord(co.pc_offset) orelse return null;
    const rstub = arm64_resume.getResumeStub() orelse return null;
    const target: *const anyopaque = @ptrFromInt(@intFromPtr(jfn) + @as(usize, word_off) * @sizeOf(u32));
    var res = rstub(vm, f, base, sp, target);
    resume_loop: while (true) {
        if (res.err == 0) {
            const r = coroutine.onReturn(vm, co, .{ .bits = res.bits }) catch |e| {
                vm.frame_top -= 1;
                vm.sp = base;
                return e;
            };
            vm.frame_top -= 1;
            vm.sp = base;
            return r;
        }
        if (res.err == suspend_err_code) {
            vm.frame_top -= 1;
            vm.sp = base;
            return .{ .bits = res.bits };
        }
        var err = jit.decodeErr(res.err);
        if (err == error.OutOfMemory) {
            api.throwOutOfMemory(vm);
            err = error.Thrown;
        }
        if (err == error.Thrown) {
            const marker_base = base + fp.nlocals;
            var s = vm.sp;
            while (@intFromPtr(s) > @intFromPtr(marker_base)) {
                s -= 1;
                const v = s[0];
                if (!v.isInternal()) continue;
                if (fr.isCatchMarker(v)) {
                    const saved = (s - 1)[0];
                    const catch_pc = fr.catchOffset(v);
                    f.env = if (saved.isUndefined()) null else @fieldParentPtr("cell", saved.asCell());
                    f.pc = fp.code.ptr + catch_pc;
                    (s - 1)[0] = vm.exception;
                    vm.exception = Value.undefined;
                    vm.sp = s;
                    if (fp.findCatchWord(catch_pc)) |c_word| {
                        vm.checkNativeStack() catch |e| {
                            co.state = .done;
                            vm.frame_top -= 1;
                            vm.sp = base;
                            return e;
                        };
                        const c_target: *const anyopaque = @ptrFromInt(@intFromPtr(jfn) + @as(usize, c_word) * @sizeOf(u32));
                        res = rstub(vm, f, base, s, c_target);
                        continue :resume_loop;
                    }
                    return null;
                }
                if (v.same(fr.iter_marker) or v.same(fr.async_iter_marker)) {
                    vm.sp = s + 1;
                    iter.closeQuiet(vm, (s - 2)[0]) catch |e| {
                        if (e == error.Terminated) err = e;
                    };
                    if (err != error.Thrown) break;
                }
            }
        }
        if (err == error.Thrown and co.kind == .async_fn) {
            const r = coroutine.rejectAsync(vm, co) catch |e| {
                vm.frame_top -= 1;
                vm.sp = base;
                return e;
            };
            vm.frame_top -= 1;
            vm.sp = base;
            return r;
        }
        co.state = .done;
        vm.frame_top -= 1;
        vm.sp = base;
        return err;
    }
}
