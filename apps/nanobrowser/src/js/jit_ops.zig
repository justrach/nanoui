//! Arithmetic, comparison, object allocation, truthy/typeof, TDZ, and interrupt
//! C-ABI helpers split from `jit.zig` to keep every file well under 600 lines.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = @import("value.zig").Value;
const bc = @import("bytecode.zig");
const Op = bc.Op;
const Frame = @import("frame.zig").Frame;
const objmod = @import("object.zig");
const ops = @import("ops.zig");
const calls = @import("interp_call.zig");
const slow = @import("interp_slow.zig");
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const errRes = jit.errRes;

pub fn jitNewObject(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    const o = objmod.newPlain(vm) catch |e| return errRes(vm, sp, e);
    return .{ .bits = o.value().bits, .err = 0 };
}

pub fn jitBinaryOp(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, op_raw: u32) callconv(.c) JitResult {
    const a = (sp - 2)[0];
    const b = (sp - 1)[0];
    const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(op_raw))));
    if (a.isNumber() and b.isNumber()) {
        switch (op) {
            .add => return .{ .bits = Value.fromNumber(a.asNumber() + b.asNumber()).bits, .err = 0 },
            .sub => return .{ .bits = Value.fromNumber(a.asNumber() - b.asNumber()).bits, .err = 0 },
            .mul => return .{ .bits = Value.fromNumber(a.asNumber() * b.asNumber()).bits, .err = 0 },
            .div => return .{ .bits = Value.fromNumber(a.asNumber() / b.asNumber()).bits, .err = 0 },
            else => {},
        }
    }
    f.pc = pc;
    vm.sp = sp;
    const r = (switch (op) {
        .add => ops.add(vm, a, b),
        .sub => ops.arith(vm, .sub, a, b),
        .mul => ops.arith(vm, .mul, a, b),
        .div => ops.arith(vm, .div, a, b),
        .mod => ops.arith(vm, .mod, a, b),
        else => ops.bitop(vm, op, a, b),
    }) catch |e| return errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

pub fn jitCompareOp(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, op_raw: u32) callconv(.c) JitResult {
    const a = (sp - 2)[0];
    const b = (sp - 1)[0];
    const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(op_raw))));
    if (a.isNumber() and b.isNumber()) {
        const x = a.asNumber();
        const y = b.asNumber();
        const r = switch (op) {
            .lt => x < y,
            .le => x <= y,
            .gt => x > y,
            .ge => x >= y,
            .seq, .eq => x == y,
            else => x != y,
        };
        return .{ .bits = Value.fromBool(r).bits, .err = 0 };
    }
    if (op == .seq or op == .sne) {
        if (a.bits == b.bits) return .{ .bits = Value.fromBool(op == .seq).bits, .err = 0 };
        if (a.isString() and b.isString()) {
            const s1 = a.asString();
            const s2 = b.asString();
            if (s1.byte_len != s2.byte_len or s1.len16 != s2.len16 or (s1.is_atom and s2.is_atom)) {
                return .{ .bits = Value.fromBool(op == .sne).bits, .err = 0 };
            }
            if (!s1.is_rope and !s2.is_rope) {
                const eq = std.mem.eql(u8, s1.ptr[0..s1.byte_len], s2.ptr[0..s2.byte_len]);
                return .{ .bits = Value.fromBool(eq == (op == .seq)).bits, .err = 0 };
            }
        } else if (!a.isBigInt() or !b.isBigInt()) {
            return .{ .bits = Value.fromBool(op == .sne).bits, .err = 0 };
        }
    }
    if (op == .eq or op == .ne) {
        if (a.bits == b.bits and !a.isDouble()) return .{ .bits = Value.fromBool(op == .eq).bits, .err = 0 };
        if (a.isNullish() or b.isNullish()) return .{ .bits = Value.fromBool((ops.nullishOrDda(a) and ops.nullishOrDda(b)) == (op == .eq)).bits, .err = 0 };
        if (a.isString() and b.isString()) {
            const s1 = a.asString();
            const s2 = b.asString();
            if (s1.byte_len != s2.byte_len or s1.len16 != s2.len16) return .{ .bits = Value.fromBool(op == .ne).bits, .err = 0 };
            if (s1.key.bits != 0 and s2.key.bits != 0) return .{ .bits = Value.fromBool((s1.key.bits == s2.key.bits) == (op == .eq)).bits, .err = 0 };
            if (!s1.is_rope and !s2.is_rope) {
                const eq = std.mem.eql(u8, s1.ptr[0..s1.byte_len], s2.ptr[0..s2.byte_len]);
                return .{ .bits = Value.fromBool(eq == (op == .eq)).bits, .err = 0 };
            }
        }
    }
    f.pc = pc;
    vm.sp = sp;
    const r = (switch (op) {
        .seq => ops.strictEquals(vm, a, b),
        .sne => if (ops.strictEquals(vm, a, b)) |eq| !eq else |e| e,
        .eq => ops.looseEquals(vm, a, b),
        .ne => if (ops.looseEquals(vm, a, b)) |eq| !eq else |e| e,
        else => ops.compare(vm, op, a, b),
    }) catch |e| return errRes(vm, sp, e);
    return .{ .bits = Value.fromBool(r).bits, .err = 0 };
}

pub fn jitUnaryOp(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, op_raw: u32) callconv(.c) JitResult {
    const a = (sp - 1)[0];
    const op: Op = @fromBackingInt(@intCast(@as(u8, @intCast(op_raw))));
    f.pc = pc;
    vm.sp = sp;
    const r = (if (op == .plus)
        if (@import("conv.zig").toNumber(vm, a)) |n| Value.fromNumber(n) else |e| e
    else
        ops.incDec(vm, a, op == .inc)) catch |e| return errRes(vm, sp, e);
    return .{ .bits = r.bits, .err = 0 };
}

pub fn jitTruthy(bits: u64) callconv(.c) u64 {
    return @intFromBool(ops.truthy(.{ .bits = bits }));
}
pub fn jitTypeOf(vm: *Vm, bits: u64) callconv(.c) u64 {
    return ops.typeOf(vm, .{ .bits = bits }).bits;
}
pub fn jitThrowTdz(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, name_idx: u32) callconv(.c) JitResult {
    f.pc = pc;
    return errRes(vm, sp, slow.throwTdz(vm, f, name_idx));
}
pub fn jitInterrupt(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    f.pc = pc;
    vm.sp = sp;
    calls.interrupt(vm) catch |e| return errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}
