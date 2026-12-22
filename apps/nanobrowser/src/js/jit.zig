//! Baseline JIT runtime: executable `MAP_JIT` slab allocator on `aarch64-macos`,
//! hot-function compilation dispatch, and C-ABI property/arithmetic helpers invoked by
//! emitted native machine code. Call/slow helpers live in `jit_calls.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const value = @import("value.zig");
const Value = value.Value;
const PropKey = value.PropKey;
const bc = @import("bytecode.zig");
const fr = @import("frame.zig");
const Frame = fr.Frame;
const objmod = @import("object.zig");
const Object = objmod.Object;
const str = @import("string.zig");
const icache = @import("interp_ic.zig");
const exotic_ic = @import("ic_exotic.zig");
const typed = @import("b_typed.zig");
const arm64 = @import("jit_arm64.zig");
const arm64_stub = @import("jit_arm64_stub.zig");
const arm64_new = @import("jit_arm64_new.zig");
const arm64_resume = @import("jit_arm64_resume.zig");
const arm64_ic_stub = @import("jit_arm64_ic_stub.zig");
const arm64_elem_stub = @import("jit_arm64_elem_stub.zig");
const arm64_array_cb = @import("jit_arm64_array_cb.zig");
const jit_calls = @import("jit_calls.zig");
const jit_elem = @import("jit_elem_helpers.zig");
const jit_ops = @import("jit_ops.zig");

pub const enabled = builtin.cpu.arch == .aarch64 and builtin.os.tag == .macos;
pub const getFastCallStub = arm64_stub.getOrBuildStub;
pub const getFastNewStub = arm64_new.getFastNewStub;
pub const getFastNewObjStub = arm64_new.getFastNewObjStub;
pub const getFastGetterStub = arm64_resume.getFastGetterStub;
pub const getFastSetterStub = @import("jit_arm64_setter.zig").getFastSetterStub;
pub const getFastArgsApplyStub = arm64_resume.getFastArgsApplyStub;
pub const getFastGetFieldStub = arm64_ic_stub.getFastGetFieldStub;
pub const getFastGetFieldRegStub = arm64_ic_stub.getFastGetFieldRegStub;
pub const getFastPutFieldStub = arm64_ic_stub.getFastPutFieldStub;
pub const getFastGetElemStub = arm64_elem_stub.getFastGetElemStub;
pub const getFastPutElemStub = arm64_elem_stub.getFastPutElemStub;
pub const ArrayCbStubFn = arm64_array_cb.ArrayCbStubFn;
pub const getFastForEachStub = arm64_array_cb.getFastForEachStub;
pub const getFastMapStub = arm64_array_cb.getFastMapStub;
pub const getFastFilterStub = arm64_array_cb.getFastFilterStub;

pub const JitResult = extern struct { bits: u64, err: u64 };
pub const JitFn = *const fn (vm: *Vm, f: *Frame, bp: [*]Value, sp: [*]Value) callconv(.c) JitResult;

pub const runEntry = jit_calls.runEntry;
pub const jitCallGetter = jit_calls.jitCallGetter;
pub const jitCallSetter = jit_calls.jitCallSetter;
pub const jitCall = jit_calls.jitCall;
pub const jitNew = jit_calls.jitNew;
pub const jitApply = jit_calls.jitApply;
pub const jitClosure = jit_calls.jitClosure;
pub const jitPushEnv = jit_calls.jitPushEnv;
pub const jitArrayFrom = jit_calls.jitArrayFrom;
pub const jitArguments = jit_calls.jitArguments;
pub const jitArgsGet = jit_calls.jitArgsGet;
pub const jitArgsLen = jit_calls.jitArgsLen;
pub const jitArgsElem = jit_calls.jitArgsElem;
pub const jitArgsApply = jit_calls.jitArgsApply;
pub const jitRest = jit_calls.jitRest;
pub const jitNewRegExp = jit_calls.jitNewRegExp;
pub const jitIn = jit_calls.jitIn;
pub const jitInstanceOf = jit_calls.jitInstanceOf;
pub const jitSuperCall = jit_calls.jitSuperCall;
pub const jitSuperGet = jit_calls.jitSuperGet;
pub const jitDefineMethod = jit_calls.jitDefineMethod;
pub const jitSlowOp = jit_calls.jitSlowOp;
pub const jitBranchSlowOp = jit_calls.jitBranchSlowOp;

const slab_size: usize = 4 * 1024 * 1024;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const PROT_EXEC: c_int = 4;
const MAP_PRIVATE: c_int = 0x0002;
const MAP_ANON: c_int = 0x1000;
const MAP_JIT: c_int = 0x0800;

const darwin = struct {
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) ?*anyopaque;
    extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
    extern "c" fn pthread_jit_write_protect_np(protect: c_int) void;
    extern "c" fn sys_icache_invalidate(start: *const anyopaque, len: usize) void;
};

pub const JitPool = struct {
    const Slab = struct { ptr: [*]align(16384) u8, len: usize };
    slabs: std.ArrayList(Slab) = .empty,
    cur_ptr: ?[*]align(16384) u8 = null,
    used: usize = slab_size,
    in_batch: bool = false,
    batch_slab: ?[*]align(16384) u8 = null,
    batch_start: usize = 0,
    batch_end: usize = 0,
    threadlocal var cached_slab: ?[*]align(16384) u8 = null;

    pub fn beginBatch(pool: *JitPool) void {
        if (comptime !enabled) return;
        pool.flushBatchIcache();
        if (!pool.in_batch) {
            darwin.pthread_jit_write_protect_np(0);
            pool.in_batch = true;
        }
    }

    pub fn endBatch(pool: *JitPool) void {
        if (comptime !enabled) return;
        if (pool.in_batch) {
            darwin.pthread_jit_write_protect_np(1);
            pool.flushBatchIcache();
            pool.in_batch = false;
        }
    }

    fn flushBatchIcache(pool: *JitPool) void {
        if (pool.batch_slab) |slab| {
            if (pool.batch_end > pool.batch_start) {
                darwin.sys_icache_invalidate(slab + pool.batch_start, pool.batch_end - pool.batch_start);
            }
        }
        pool.batch_slab = null;
        pool.batch_start = 0;
        pool.batch_end = 0;
    }

    pub fn allocCode(pool: *JitPool, gpa: Allocator, words: []const u32) ?JitFn {
        if (comptime !enabled) return null;
        const bytes_len = words.len * @sizeOf(u32);
        const aligned_len = (bytes_len + 15) & ~@as(usize, 15);
        var dst: [*]align(16) u32 = undefined;
        var off_in_slab: usize = 0;
        if (aligned_len > slab_size) {
            const map_len = std.mem.alignForward(usize, aligned_len, 16384);
            const raw = darwin.mmap(null, map_len, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0) orelse return null;
            if (@intFromPtr(raw) == std.math.maxInt(usize)) return null;
            const p: [*]align(16384) u8 = @ptrCast(@alignCast(raw));
            pool.slabs.append(gpa, .{ .ptr = p, .len = map_len }) catch {
                _ = darwin.munmap(p, map_len);
                return null;
            };
            dst = @ptrCast(p);
            if (!pool.in_batch) darwin.pthread_jit_write_protect_np(0);
            @memcpy(dst[0..words.len], words);
            darwin.pthread_jit_write_protect_np(1);
            darwin.sys_icache_invalidate(dst, bytes_len);
            if (pool.in_batch) darwin.pthread_jit_write_protect_np(0);
            return @ptrCast(dst);
        } else {
            if (pool.cur_ptr == null or pool.used + aligned_len > slab_size) {
                const p: [*]align(16384) u8 = if (cached_slab) |s| blk: {
                    cached_slab = null;
                    break :blk s;
                } else blk: {
                    const raw = darwin.mmap(null, slab_size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0) orelse return null;
                    if (@intFromPtr(raw) == std.math.maxInt(usize)) return null;
                    break :blk @ptrCast(@alignCast(raw));
                };
                pool.slabs.append(gpa, .{ .ptr = p, .len = slab_size }) catch {
                    _ = darwin.munmap(p, slab_size);
                    return null;
                };
                pool.cur_ptr = p;
                pool.used = 0;
            }
            off_in_slab = pool.used;
            dst = @ptrCast(@alignCast(pool.cur_ptr.? + off_in_slab));
            pool.used += aligned_len;
        }
        if (!pool.in_batch) darwin.pthread_jit_write_protect_np(0);
        @memcpy(dst[0..words.len], words);
        if (pool.in_batch) {
            if (pool.batch_slab == pool.cur_ptr and pool.batch_end == off_in_slab) {
                pool.batch_end = pool.used;
            } else {
                pool.flushBatchIcache();
                pool.batch_slab = pool.cur_ptr;
                pool.batch_start = off_in_slab;
                pool.batch_end = pool.used;
            }
        } else {
            darwin.pthread_jit_write_protect_np(1);
            darwin.sys_icache_invalidate(dst, bytes_len);
        }
        return @ptrCast(dst);
    }

    pub fn deinit(pool: *JitPool, gpa: Allocator) void {
        if (comptime enabled) {
            if (pool.in_batch) pool.endBatch();
            for (pool.slabs.items) |s| if (s.len == slab_size and cached_slab == null) {
                cached_slab = s.ptr;
            } else {
                _ = darwin.munmap(s.ptr, s.len);
            };
        }
        pool.slabs.deinit(gpa);
    }
};

pub inline fn encodeErr(e: Error) u64 {
    return switch (e) {
        error.Thrown => 1,
        error.Terminated => 2,
        error.OutOfMemory => 3,
    };
}

pub inline fn decodeErr(code: u64) Error {
    return switch (code) {
        2 => error.Terminated,
        3 => error.OutOfMemory,
        else => error.Thrown,
    };
}

pub inline fn errRes(vm: *Vm, sp: [*]Value, e: Error) JitResult {
    vm.sp = sp;
    return .{ .bits = 0, .err = encodeErr(e) };
}

pub var global_jit_pool: JitPool = .{};

noinline fn compileSlow(vm: *Vm, fp: *bc.FuncProto) ?JitFn {
    if (arm64.compile(vm, fp)) |jfn| {
        fp.setJitFn(@ptrCast(jfn));
        if (fp.jit_cache_slot) |slot| {
            slot.catch_map = fp.catch_map;
            slot.resume_map = fp.resume_map;
            slot.jit_fn = @ptrCast(jfn);
        }
        return jfn;
    }
    const pr = @import("../perf_rules.zig");
    pr.prof_jit_disabled += 1;
    if (!fp.is_async and !fp.is_generator) pr.prof_jit_dis_sync += 1;
    fp.jit_disabled = true;
    if (fp.jit_cache_slot) |slot| slot.jit_disabled = true;
    return null;
}

/// Immediately JIT-compiles `fp` when eligible (e.g., multi-element array callbacks),
/// bypassing the cold call-count threshold while respecting `jit_disabled` and cache slots.
pub inline fn compileNow(vm: *Vm, fp: *bc.FuncProto) ?JitFn {
    if (comptime !enabled) return null;
    if (fp.jit_fn) |p| return @ptrCast(@alignCast(p));
    if (fp.jit_disabled) return null;
    if (fp.jit_cache_slot) |slot| {
        if (slot.jit_fn) |p| {
            fp.catch_map = slot.catch_map;
            fp.resume_map = slot.resume_map;
            fp.setJitFn(p);
            return @ptrCast(@alignCast(p));
        }
        if (slot.jit_disabled) {
            fp.jit_disabled = true;
            return null;
        }
    }
    return compileSlow(vm, fp);
}

/// Theorem 58 (`NanoUI.Speedometer3Climb.loop_aware_jit_threshold_and_stack_pool_equiv`):
/// Compiles loop-containing and reusable functions on call 1, deferring one-shot
/// non-looping scripts/initializers (`is_once`) until call 2, and persists
/// `hot_count` / `jit_disabled` across iframe reloads on `JitCacheSlot`.
pub inline fn getOrCompile(vm: *Vm, fp: *bc.FuncProto) ?JitFn {
    if (comptime !enabled) return null;
    if (fp.jit_fn) |p| return @ptrCast(@alignCast(p));
    if (fp.jit_disabled) return null;
    if (fp.jit_cache_slot) |slot| {
        if (slot.jit_fn) |p| {
            fp.catch_map = slot.catch_map;
            fp.resume_map = slot.resume_map;
            fp.setJitFn(p);
            return @ptrCast(@alignCast(p));
        }
        if (slot.jit_disabled) {
            fp.jit_disabled = true;
            return null;
        }
        slot.hot_count +|= 1;
        fp.hot_count = slot.hot_count;
    } else {
        fp.hot_count +|= 1;
    }
    const threshold: u16 = if (fp.code.len > 1_048_576 or (!fp.has_loop and fp.is_once)) 2 else 1;
    return if (fp.hot_count < threshold) null else compileSlow(vm, fp);
}

pub inline fn execFrame(vm: *Vm, f: *Frame, jfn: JitFn, sp_out: *[*]Value) Error!Value {
    try vm.checkNativeStack();
    vm.sp = sp_out.*;
    const res = jfn(vm, f, f.bp, sp_out.*);
    if (res.err != 0) {
        if (res.err == @import("jit_arm64_coro.zig").suspend_err_code) {
            sp_out.* = f.ret_sp;
            vm.frame_top -= 1;
            return .{ .bits = res.bits };
        }
        sp_out.* = vm.sp;
        return decodeErr(res.err);
    }
    var r = Value{ .bits = res.bits };
    if (f.is_construct and !r.isObject()) r = f.this;
    if (f.co) |co| {
        r = @import("coroutine.zig").onReturn(vm, co, r) catch |e| {
            sp_out.* = vm.sp;
            return e;
        };
    }
    sp_out.* = f.ret_sp;
    vm.frame_top -= 1;
    return r;
}

pub fn jitGetField(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const pr = @import("../perf_rules.zig");
    pr.prof_ic_helpers += 1;
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    const v = (sp - 1)[0];
    if (!v.isObject()) pr.prof_ic_prim += 1 else {
        const o = v.asObject();
        if (o.flags.exotic) pr.prof_ic_exotic += 1 else if (ic.is_accessor) pr.prof_ic_acc += 1 else if (ic.slot == bc.IC.missing_slot) pr.prof_ic_miss_slot += 1;
    }
    f.pc = pc;
    vm.sp = sp;
    if (v.isObject() and v.asObject().flags.exotic) {
        if (exotic_ic.tryFastGet(vm, ic, v, v.asObject()) catch |e| return errRes(vm, sp, e)) |rv| return .{ .bits = rv.bits, .err = 0 };
    }
    return .{ .bits = (icache.getField(vm, ic, v) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
}

pub fn jitPutField(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    const t = (sp - 2)[0];
    const val = (sp - 1)[0];
    f.pc = pc;
    vm.sp = sp;
    if (t.isObject() and t.asObject().flags.exotic) {
        if (exotic_ic.tryFastPut(vm, ic, t.asObject(), t, val, f.fp.strict) catch |e| return errRes(vm, sp, e)) return .{ .bits = 0, .err = 0 };
    }
    icache.putField(vm, ic, t, val, f.fp.strict) catch |e| return errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitDefineField(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    f.pc = pc;
    vm.sp = sp;
    icache.defineField(vm, ic, (sp - 2)[0].asObject(), (sp - 1)[0]) catch |e| return errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitGetGlobal(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    if (ic.shape == vm.global_lex.shape and ic.holder_shape == vm.global_obj.shape and ic.holder != null and ic.epoch == vm.proto_epoch) {
        const v = ic.holder.?.slots[ic.slot];
        if (!v.isHole()) return .{ .bits = v.bits, .err = 0 };
    }
    f.pc = pc;
    vm.sp = sp;
    return .{ .bits = (icache.getGlobal(vm, ic) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
}

pub fn jitPutGlobal(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    const v = (sp - 1)[0];
    if (ic.fast_own_data and ic.shape == vm.global_lex.shape and ic.holder_shape == vm.global_obj.shape and ic.holder != null and ic.epoch == vm.proto_epoch and !ic.holder.?.slots[ic.slot].isHole()) {
        ic.holder.?.slots[ic.slot] = v;
        return .{ .bits = 0, .err = 0 };
    }
    f.pc = pc;
    vm.sp = sp;
    icache.putGlobal(vm, ic, v, f.fp.strict) catch |e| return errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}

pub fn jitGetLength(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const v = (sp - 1)[0];
    if (v.isObject()) {
        const o = v.asObject();
        if (o.class == .array) return .{ .bits = Value.fromUsize(o.arr_len).bits, .err = 0 };
        if (o.class == .typedarray) return .{ .bits = Value.fromUsize(typed.length(o)).bits, .err = 0 };
        if (o.class == .arguments and (o.shape == vm.args_strict_shape or o.shape == vm.args_sloppy_shape)) return .{ .bits = o.slots[0].bits, .err = 0 };
        if (o.class == .host_exotic and o.shape.count == 0 and (o.payload.hooks.get_named == null or o.payload.hooks.length_shadows_named)) if (o.payload.hooks.length_index) |lf| {
            f.pc = pc;
            vm.sp = sp;
            return .{ .bits = Value.fromUsize(lf(vm, o) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
        };
    } else if (v.isString()) return .{ .bits = Value.fromUsize(v.asString().len16).bits, .err = 0 };
    f.pc = pc;
    vm.sp = sp;
    const ic = &f.fp.ics[std.mem.readInt(u32, (pc + 1)[0..4], .little)];
    return .{ .bits = (icache.getField(vm, ic, v) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
}

pub const jitGetElem = jit_elem.jitGetElem;
pub const jitPutElem = jit_elem.jitPutElem;

pub const jitNewObject = jit_ops.jitNewObject;
pub const jitBinaryOp = jit_ops.jitBinaryOp;
pub const jitCompareOp = jit_ops.jitCompareOp;
pub const jitUnaryOp = jit_ops.jitUnaryOp;
pub const jitTruthy = jit_ops.jitTruthy;
pub const jitTypeOf = jit_ops.jitTypeOf;
pub const jitThrowTdz = jit_ops.jitThrowTdz;
pub const jitInterrupt = jit_ops.jitInterrupt;
