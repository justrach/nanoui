//! Direct JIT/host callback runner for Array higher-order methods (`forEach`,
//! `map`, `filter`, `every`, `some`, `reduce`, `find`), unwrapping `.bound` chains
//! up to 4 prefix arguments.

const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const u = @import("b_util.zig");
const Value = u.Value;
const Object = u.Object;
const objmod = @import("object.zig");
const ops = @import("ops.zig");
const arr = @import("b_array.zig");
const props = @import("props.zig");
const conv = @import("conv.zig");
const calls = @import("interp_call.zig");
const jit = @import("jit.zig");
const jit_calls = @import("jit_calls.zig");

pub const CbRunner = struct {
    vm: *Vm,
    cb: Value,
    closure: ?*Object,
    native_fn: ?*Object = null,
    fast_jfn: ?jit.JitFn = null,
    fast_frame: ?*@import("frame.zig").Frame = null,
    fast_fp: ?*@import("bytecode.zig").FuncProto = null,
    fast_frame_idx: u32 = 0,
    coerce_prim_this: bool = false,
    can_call3_fast: bool = false,
    coerced_this: Value,
    eff_this: Value,
    o_val: Value,
    saved_sp: [*]Value,
    prefix: [4]Value = undefined,
    prefix_len: u8 = 0,

    pub inline fn init(vm: *Vm, cb_in: Value, this_arg: Value, o: *Object) Error!CbRunner {
        return initCount(vm, cb_in, this_arg, o, 1);
    }

    pub inline fn initCount(vm: *Vm, cb_in: Value, this_arg: Value, o: *Object, n: usize) Error!CbRunner {
        var cb = cb_in;
        var eff_this = this_arg;
        var prefix: [4]Value = undefined;
        var prefix_len: u8 = 0;
        if (cb.isObject()) {
            var cur_o = cb.asObject();
            var d: u32 = 0;
            while (cur_o.class == .bound and d < 8) : (d += 1) {
                const b = cur_o.payload.bound;
                if (@as(usize, prefix_len) + b.args.len > prefix.len) break;
                if (b.args.len > 0) {
                    // Inner `.bound` arguments precede outer `.bound` arguments.
                    if (prefix_len > 0) {
                        var shift: usize = prefix_len;
                        while (shift > 0) {
                            shift -= 1;
                            prefix[shift + b.args.len] = prefix[shift];
                        }
                    }
                    @memcpy(prefix[0..b.args.len], b.args);
                    prefix_len += @intCast(b.args.len);
                }
                eff_this = b.this;
                cur_o = b.target;
                cb = cur_o.value();
            }
        }
        const cl: ?*Object = if (cb.isObject() and cb.asObject().class == .closure) cb.asObject() else null;
        const nat: ?*Object = if (cb.isObject() and cb.asObject().class == .native and !cb.asObject().flags.host_class) cb.asObject() else null;
        var fast_jfn: ?jit.JitFn = null;
        var fast_frame: ?*@import("frame.zig").Frame = null;
        var fast_fp: ?*@import("bytecode.zig").FuncProto = null;
        var fast_idx: u32 = 0;
        var coerced_this = eff_this;
        var coerce_prim_this = false;
        if (cl) |callee| {
            vm.enterFromHost();
            try vm.checkNativeStack();
            const fp = callee.payload.fp;
            const limit = @intFromPtr(vm.stack.ptr) + vm.stack.len * @sizeOf(Value);
            const need_words = @as(usize, 16) + fp.nlocals + fp.max_stack + 64;
            if (@intFromPtr(vm.sp) + need_words * @sizeOf(Value) > limit or vm.frame_top >= vm_mod.max_frames) {
                return vm.throwError(.RangeError, "Maximum call stack size exceeded");
            }
            vm.depth += 1;
            if (!fp.is_class_ctor and !fp.is_async and !fp.is_generator) {
                if (fp.coerce_this and !eff_this.isObject()) {
                    if (eff_this.isNullish()) coerced_this = vm.global_obj.value() else coerce_prim_this = true;
                }
                fast_jfn = if (comptime jit.enabled) (if (fp.jit_fn) |p| @ptrCast(@alignCast(p)) else if (n >= 2 or (n >= 1 and fp.code.len <= 262_144)) jit.compileNow(vm, fp) else jit.getOrCompile(vm, fp)) else null;
                if (fast_jfn != null) {
                    fast_idx = vm.frame_top;
                    const f = &vm.frames[fast_idx];
                    f.* = .{
                        .fp = fp,
                        .pc = fp.code.ptr,
                        .bp = vm.sp + 2,
                        .ret_sp = vm.sp,
                        .env = callee.env,
                        .func = callee,
                        .this = coerced_this,
                        .new_target = Value.undefined,
                        .args = vm.sp + 2,
                        .argc = 3,
                        .is_entry = false,
                        .is_construct = false,
                        .co = null,
                    };
                    fast_frame = f;
                    fast_fp = fp;
                }
            }
        }
        return .{
            .vm = vm,
            .cb = cb,
            .closure = cl,
            .native_fn = nat,
            .fast_jfn = fast_jfn,
            .fast_frame = fast_frame,
            .fast_fp = fast_fp,
            .fast_frame_idx = fast_idx,
            .coerce_prim_this = coerce_prim_this,
            .can_call3_fast = fast_jfn != null and prefix_len == 0 and !fast_fp.?.needs_args and !coerce_prim_this,
            .coerced_this = coerced_this,
            .eff_this = eff_this,
            .o_val = o.value(),
            .saved_sp = vm.sp,
            .prefix = prefix,
            .prefix_len = prefix_len,
        };
    }

    pub inline fn deinit(r: *CbRunner) void {
        if (r.closure != null) {
            r.vm.sp = r.saved_sp;
            r.vm.depth -= 1;
        }
    }

    inline fn runArgs(r: *CbRunner, call_args: []const Value) Error!Value {
        const plen: usize = r.prefix_len;
        const total = plen + call_args.len;
        if (r.fast_jfn) |jfn| {
            const fp = r.fast_fp.?;
            const f = r.fast_frame.?;
            const base = r.saved_sp;
            const args_p = base + 2;
            const call_this = if (r.coerce_prim_this) (try conv.toObject(r.vm, r.eff_this)).value() else r.coerced_this;
            f.this = call_this;
            base[0] = call_this;
            base[1] = r.cb;
            if (plen > 0) @memcpy(args_p[0..plen], r.prefix[0..plen]);
            @memcpy(args_p[plen..total], call_args);
            const bp = if (fp.needs_args) args_p + total else args_p;
            const filled: u32 = @min(@as(u32, @intCast(total)), fp.nparams);
            if (fp.needs_args and filled > 0) @memcpy(bp[0..filled], args_p[0..filled]);
            if (filled < fp.nlocals) @memset(bp[filled..fp.nlocals], Value.undefined);
            r.vm.budget -= 1;
            if (r.vm.budget <= 0) try calls.interrupt(r.vm);
            f.pc = fp.code.ptr;
            f.bp = bp;
            f.env = r.closure.?.env;
            f.argc = @intCast(total);
            const sp_in = bp + fp.nlocals;
            r.vm.frame_top = r.fast_frame_idx + 1;
            r.vm.sp = sp_in;
            const res = jfn(r.vm, f, bp, sp_in);
            if (res.err != 0) {
                const handled = jit_calls.handleChildErr(r.vm, base, f, res.err);
                r.vm.sp = base;
                if (handled.err != 0) return jit.decodeErr(handled.err);
                return base[0];
            }
            r.vm.frame_top = r.fast_frame_idx;
            r.vm.sp = base;
            return .{ .bits = res.bits };
        }
        var combined: [8]Value = undefined;
        const passed: []const Value = if (plen == 0) call_args else blk: {
            @memcpy(combined[0..plen], r.prefix[0..plen]);
            @memcpy(combined[plen..total], call_args);
            break :blk combined[0..total];
        };
        if (r.native_fn) |nat| return calls.callNative(r.vm, nat, r.eff_this, passed);
        if (r.closure) |cl| {
            const base = r.saved_sp;
            base[0] = r.eff_this;
            base[1] = r.cb;
            @memcpy((base + 2)[0..passed.len], passed);
            r.vm.sp = base + 2 + passed.len;
            const child_f = try calls.pushClosure(r.vm, cl, base + 2, @intCast(passed.len), base, Value.undefined, r.eff_this, false);
            const res = jit_calls.invokeChildFrame(r.vm, base, child_f);
            r.vm.sp = base;
            if (res.err != 0) return jit.decodeErr(res.err);
            return base[0];
        }
        return calls.call(r.vm, r.cb, r.eff_this, passed);
    }

    pub inline fn call3(r: *CbRunner, v: Value, i: usize) Error!Value {
        if (r.can_call3_fast) {
            const fp = r.fast_fp.?;
            const f = r.fast_frame.?;
            const base = r.saved_sp;
            const args_p = base + 2;
            base[0] = r.coerced_this;
            base[1] = r.cb;
            args_p[0] = v;
            args_p[1] = Value.fromUsize(i);
            args_p[2] = r.o_val;
            const filled: u32 = @min(@as(u32, 3), fp.nparams);
            if (filled < fp.nlocals) @memset(args_p[filled..fp.nlocals], Value.undefined);
            r.vm.budget -= 1;
            if (r.vm.budget <= 0) try calls.interrupt(r.vm);
            f.pc = fp.code.ptr;
            f.bp = args_p;
            f.env = r.closure.?.env;
            f.argc = 3;
            const sp_in = args_p + fp.nlocals;
            r.vm.frame_top = r.fast_frame_idx + 1;
            r.vm.sp = sp_in;
            const res = r.fast_jfn.?(r.vm, f, args_p, sp_in);
            if (res.err != 0) {
                const handled = jit_calls.handleChildErr(r.vm, base, f, res.err);
                r.vm.sp = base;
                if (handled.err != 0) return jit.decodeErr(handled.err);
                return base[0];
            }
            r.vm.frame_top = r.fast_frame_idx;
            r.vm.sp = base;
            return .{ .bits = res.bits };
        }
        return r.runArgs(&.{ v, Value.fromUsize(i), r.o_val });
    }

    pub inline fn call4(r: *CbRunner, a: Value, v: Value, i: usize) Error!Value {
        return r.runArgs(&.{ a, v, Value.fromUsize(i), r.o_val });
    }

    /// Executes `forEach` / `map` callbacks in a tight ARM64 loop over dense elements,
    /// returning the next index to resume from in Zig if holes, mutation, or budget bail occurs.
    pub inline fn runBatch(r: *CbRunner, o: *Object, n: usize, out_arr: ?*Object) Error!usize {
        if (comptime !jit.enabled) return 0;
        if (!r.can_call3_fast or n == 0 or n > @import("std").math.maxInt(i32) or o.flags.exotic) return 0;
        const fp = r.fast_fp.?;
        if (fp.jit_fast_fn == null) return 0;
        const raw_stub = if (out_arr != null) r.vm.fast_map_stub else r.vm.fast_for_each_stub;
        const stub: jit.ArrayCbStubFn = @ptrCast(@alignCast(raw_stub orelse return 0));
        const f = r.fast_frame.?;
        const base = r.saved_sp;
        const bp = base + 2;
        base[0] = r.coerced_this;
        base[1] = r.cb;
        f.pc = fp.code.ptr;
        f.bp = bp;
        f.env = r.closure.?.env;
        f.argc = 3;
        const sp_in = bp + fp.nlocals;
        r.vm.frame_top = r.fast_frame_idx + 1;
        r.vm.sp = sp_in;
        const res = stub(r.vm, f, bp, sp_in, o, n, out_arr, r.o_val.bits);
        if (res.err != 0) {
            const handled = jit_calls.handleChildErr(r.vm, base, f, res.err);
            r.vm.sp = base;
            if (handled.err != 0) return jit.decodeErr(handled.err);
            const idx: usize = @intCast(res.bits);
            if (out_arr) |oa| {
                oa.elems[idx] = base[0];
                oa.elems_len = @intCast(idx + 1);
                oa.arr_len = oa.elems_len;
            }
            r.vm.frame_top = r.fast_frame_idx;
            return idx + 1;
        }
        r.vm.frame_top = r.fast_frame_idx;
        r.vm.sp = base;
        return @intCast(res.bits);
    }

    /// Executes `filter` callbacks in a tight ARM64 loop over dense elements,
    /// appending matching elements directly into `out_arr`.
    pub inline fn runFilterBatch(r: *CbRunner, o: *Object, n: usize, out_arr: *Object) Error!usize {
        if (comptime !jit.enabled) return 0;
        if (!r.can_call3_fast or n == 0 or n > @import("std").math.maxInt(i32) or o.flags.exotic) return 0;
        const fp = r.fast_fp.?;
        if (fp.jit_fast_fn == null) return 0;
        const raw_stub = r.vm.fast_filter_stub orelse return 0;
        const stub: jit.ArrayCbStubFn = @ptrCast(@alignCast(raw_stub));
        const f = r.fast_frame.?;
        const scratch = r.saved_sp;
        const base = scratch + 1;
        const bp = base + 2;
        base[0] = r.coerced_this;
        base[1] = r.cb;
        f.pc = fp.code.ptr;
        f.bp = bp;
        f.ret_sp = base;
        f.args = bp;
        f.env = r.closure.?.env;
        f.argc = 3;
        const sp_in = bp + fp.nlocals;
        r.vm.frame_top = r.fast_frame_idx + 1;
        r.vm.sp = sp_in;
        const res = stub(r.vm, f, bp, sp_in, o, n, out_arr, r.o_val.bits);
        f.ret_sp = r.saved_sp;
        f.args = r.saved_sp + 2;
        if (res.err != 0) {
            const handled = jit_calls.handleChildErr(r.vm, base, f, res.err);
            r.vm.sp = r.saved_sp;
            if (handled.err != 0) return jit.decodeErr(handled.err);
            const idx: usize = @intCast(res.bits);
            if (ops.truthy(base[0])) {
                const v = scratch[0];
                const at: usize = out_arr.arr_len;
                if (arr.isPlain(out_arr) and at == out_arr.elems_len) {
                    if (at >= out_arr.elems_cap) try objmod.growElems(r.vm, out_arr, at + 1);
                    out_arr.elems[at] = v;
                    out_arr.elems_len = @intCast(at + 1);
                    out_arr.arr_len = out_arr.elems_len;
                } else {
                    try props.defineData(r.vm, out_arr, try arr.key(r.vm, at), v, u.PropFlags.all);
                }
            }
            r.vm.frame_top = r.fast_frame_idx;
            return idx + 1;
        }
        r.vm.frame_top = r.fast_frame_idx;
        r.vm.sp = r.saved_sp;
        return @intCast(res.bits);
    }
};

/// Fast path to invoke a closure directly from C hooks (such as `Proxy` traps)
/// without going through `calls.call`'s entry-frame setup when a JIT body exists.
pub fn callClosureDirect(vm: *Vm, callee: *Object, this: Value, args: []const Value) Error!Value {
    if (vm.depth > 0 and vm.frame_top < vm_mod.max_frames) {
        const fp = callee.payload.fp;
        if (!fp.is_class_ctor and !fp.is_async and !fp.is_generator) {
            const jfn_opt: ?jit.JitFn = if (comptime jit.enabled) (if (fp.jit_fn) |p| @ptrCast(@alignCast(p)) else jit.getOrCompile(vm, fp)) else null;
            if (jfn_opt) |jfn| {
                const limit = @intFromPtr(vm.stack.ptr) + vm.stack.len * @sizeOf(Value);
                const need_words = args.len + 4 + fp.nlocals + fp.max_stack;
                const base = vm.sp;
                if (@intFromPtr(base) + need_words * @sizeOf(Value) <= limit) {
                    if ((vm.frame_top & 15) == 0) try vm.checkNativeStack();
                    const coerced_this = if (fp.coerce_this and !this.isObject()) (if (this.isNullish()) vm.global_obj.value() else (try conv.toObject(vm, this)).value()) else this;
                    const args_p = base + 2;
                    base[0] = coerced_this;
                    base[1] = callee.value();
                    @memcpy(args_p[0..args.len], args);
                    const bp = if (fp.needs_args and args.len > 0) args_p + args.len else args_p;
                    const filled: u32 = @min(@as(u32, @intCast(args.len)), fp.nparams);
                    if (fp.needs_args and filled > 0) @memcpy(bp[0..filled], args_p[0..filled]);
                    if (filled < fp.nlocals) @memset(bp[filled..fp.nlocals], Value.undefined);
                    vm.budget -= 1;
                    if (vm.budget <= 0) {
                        defer vm.sp = base;
                        try calls.interrupt(vm);
                    }
                    const idx = vm.frame_top;
                    const f = &vm.frames[idx];
                    f.* = .{
                        .fp = fp,
                        .pc = fp.code.ptr,
                        .bp = bp,
                        .ret_sp = base,
                        .env = callee.env,
                        .func = callee,
                        .this = coerced_this,
                        .new_target = Value.undefined,
                        .args = args_p,
                        .argc = @intCast(args.len),
                        .is_entry = false,
                        .is_construct = false,
                        .co = null,
                    };
                    const sp_in = bp + fp.nlocals;
                    vm.frame_top = idx + 1;
                    vm.sp = sp_in;
                    const res = jfn(vm, f, bp, sp_in);
                    if (res.err != 0) {
                        const handled = jit_calls.handleChildErr(vm, base, f, res.err);
                        vm.sp = base;
                        if (handled.err != 0) return jit.decodeErr(handled.err);
                        return base[0];
                    }
                    vm.frame_top = idx;
                    vm.sp = base;
                    return .{ .bits = res.bits };
                }
            }
        }
    }
    return calls.call(vm, callee.value(), this, args);
}
