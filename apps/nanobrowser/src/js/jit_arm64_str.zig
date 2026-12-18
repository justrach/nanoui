//! Inline ARM64 string equality (`<= 64` flat bytes) and `typeof` emitters
//! for the Baseline JIT.

const std = @import("std");
const Value = @import("value.zig").Value;
const PropKey = @import("value.zig").PropKey;
const objmod = @import("object.zig");
const Object = objmod.Object;
const JSString = @import("string.zig").JSString;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Names = vm_mod.Names;
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;
const Cond = enc.Cond;
const ops = @import("jit_arm64_ops.zig");

comptime {
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFA) << 48) | 0 }).isUndefined());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFA) << 48) | 1 }).isNull());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFA) << 48) | 2 }).isBool());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFA) << 48) | 3 }).isBool());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFF9) << 48) }).isInt());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFC) << 48) }).isString());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFD) << 48) }).isSymbol());
    std.debug.assert((Value{ .bits = (@as(u64, 0xFFFE) << 48) }).isBigInt());
    std.debug.assert(@bitOffsetOf(objmod.Flags, "callable") < 16);
    std.debug.assert(@bitOffsetOf(objmod.Flags, "html_dda") < 16);
    std.debug.assert(@offsetOf(Object, "flags") % 2 == 0);
    std.debug.assert(@offsetOf(JSString, "ptr") % 8 == 0);
    std.debug.assert(@offsetOf(JSString, "key") % 8 == 0);
    std.debug.assert(@offsetOf(JSString, "byte_len") % 4 == 0);
    std.debug.assert(@sizeOf(PropKey) == 8);
}

pub const TypeOfKind = enum {
    undefined,
    object,
    boolean,
    number,
    string,
    symbol,
    bigint,
    function,
};

/// Maps a constant string literal to its `typeof` category, if it is one of
/// the 8 standard ECMAScript `typeof` result strings.
pub fn classifyTypeOfLiteral(v: Value) ?TypeOfKind {
    if (!v.isString()) return null;
    const s = v.asString();
    if (s.is_rope or s.byte_len < 6 or s.byte_len > 9) return null;
    const bytes = s.ptr[0..s.byte_len];
    inline for (.{
        .{ "undefined", TypeOfKind.undefined },
        .{ "object", TypeOfKind.object },
        .{ "boolean", TypeOfKind.boolean },
        .{ "number", TypeOfKind.number },
        .{ "string", TypeOfKind.string },
        .{ "symbol", TypeOfKind.symbol },
        .{ "bigint", TypeOfKind.bigint },
        .{ "function", TypeOfKind.function },
    }) |pair| {
        if (std.mem.eql(u8, bytes, pair[0])) return pair[1];
    }
    return null;
}

inline fn patch14(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x3FFF) << 5;
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

inline fn invertCond(c: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(c) ^ 1));
}

inline fn kWordOffset(comptime field: []const u8) u12 {
    const off = @offsetOf(Vm, "k") + @offsetOf(Names, field);
    comptime std.debug.assert(off % 8 == 0 and off / 8 <= 4095);
    return @intCast(off / 8);
}

/// Emits inline `typeof` on `reg` (or `[x22, #-8]` when `on_stack`), returning a
/// `T_STRING` `Value` in `x0` and updating `[x22, #-8]` if `on_stack`.
pub fn emitTypeOfReg(e: *Emitter, reg: u5, on_stack: bool) void {
    if (on_stack) {
        e.ldur64(0, 22, -8);
    } else if (reg != 0) {
        e.mov64(0, reg);
    }

    // All IEEE754 doubles (< 0xFFF9<<48) and T_INT (0xFFF9) map to "number".
    e.cmpReg64(0, 25);
    const b_num_f64 = e.len;
    e.bCond(.lo, 0);
    e.lsrImm64(2, 0, 48);
    e.movz(3, 0xFFFA, 0);
    e.subsReg32(2, 2, 3);
    const b_num_i32 = e.len;
    e.bCond(.mi, 0);

    const b_spec = e.len;
    e.cbz32(2, 0);
    e.cmpImm64(2, 1);
    const b_not_obj = e.len;
    e.bCond(.ne, 0);

    // T_OBJECT: IsHTMLDDA -> "undefined"; callable -> "function"; else "object".
    e.eorReg64(3, 0, 27);
    e.ldrhImm(4, 3, @intCast(@offsetOf(Object, "flags") / 2));
    const b_obj_dda = e.len;
    e.tbnz32(4, @bitOffsetOf(objmod.Flags, "html_dda"), 0);
    const b_obj_fn = e.len;
    e.tbnz32(4, @bitOffsetOf(objmod.Flags, "callable"), 0);
    const b_obj_plain = e.len;
    e.bImm(0);

    patch19(e, b_not_obj, e.len);
    e.cmpImm64(2, 2);
    const b_str = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(2, 3);
    const b_sym = e.len;
    e.bCond(.eq, 0);

    // T_BIGINT (`w2 == 4`)
    e.ldrImm64(0, 19, kWordOffset("bigint"));
    const b_done_bigint = e.len;
    e.bImm(0);

    // T_SPECIAL: bit 1 -> boolean; bit 0 -> null ("object"); else undefined.
    patch19(e, b_spec, e.len);
    const b_spec_bool = e.len;
    e.tbnz32(0, 1, 0);
    const b_spec_null = e.len;
    e.tbnz32(0, 0, 0);

    const undef_idx = e.len;
    patch14(e, b_obj_dda, undef_idx);
    e.ldrImm64(0, 19, kWordOffset("undefined"));
    const b_done_undef = e.len;
    e.bImm(0);

    const num_idx = e.len;
    patch19(e, b_num_f64, num_idx);
    patch19(e, b_num_i32, num_idx);
    e.ldrImm64(0, 19, kWordOffset("number"));
    const b_done_num = e.len;
    e.bImm(0);

    const obj_idx = e.len;
    patch26(e, b_obj_plain, obj_idx);
    patch14(e, b_spec_null, obj_idx);
    e.ldrImm64(0, 19, kWordOffset("object"));
    const b_done_obj = e.len;
    e.bImm(0);

    patch14(e, b_spec_bool, e.len);
    e.ldrImm64(0, 19, kWordOffset("boolean"));
    const b_done_bool = e.len;
    e.bImm(0);

    patch14(e, b_obj_fn, e.len);
    e.ldrImm64(0, 19, kWordOffset("function"));
    const b_done_fn = e.len;
    e.bImm(0);

    patch19(e, b_str, e.len);
    e.ldrImm64(0, 19, kWordOffset("string"));
    const b_done_str = e.len;
    e.bImm(0);

    patch19(e, b_sym, e.len);
    e.ldrImm64(0, 19, kWordOffset("symbol"));

    const done_idx = e.len;
    inline for (.{
        b_done_bigint, b_done_undef, b_done_num, b_done_obj, b_done_bool, b_done_fn, b_done_str,
    }) |bi| patch26(e, bi, done_idx);

    e.movz(9, 0xFFFC, 3);
    e.orrReg64(0, 0, 9);
    if (on_stack) e.stur64(0, 22, -8);
}

fn finishTypeOfCond(e: *Emitter, cond_match: Cond, negate: bool, bt: ?ops.BranchTarget, on_stack: bool) void {
    if (bt) |t| {
        const cond: Cond = if (t.on_true != negate) cond_match else invertCond(cond_match);
        ops.branchToTarget(e, cond, t);
        return;
    }
    const true_cond: Cond = if (negate) invertCond(cond_match) else cond_match;
    e.addImm64(1, 26, 1);
    e.csel64(0, 1, 26, true_cond);
    if (on_stack) e.stur64(0, 22, -8);
}

/// Emits fused `typeof <val> === <kind>` (or `!==` when `negate`).
/// When `bt` is set, branches directly to `bt` (popping `[x22, #-8]` if `on_stack`).
/// Otherwise stores the boxed boolean in `x0` and `[x22, #-8]` (when `on_stack`).
pub fn emitTypeOfIs(
    e: *Emitter,
    reg: u5,
    on_stack: bool,
    kind: TypeOfKind,
    negate: bool,
    bt: ?ops.BranchTarget,
) void {
    if (on_stack) {
        e.ldur64(0, 22, -8);
        if (bt != null) e.subImm64(22, 22, 8);
    } else if (reg != 0) {
        e.mov64(0, reg);
    }

    switch (kind) {
        .boolean => {
            e.eorReg64(2, 0, 26);
            e.cmpImm64(2, 1);
            finishTypeOfCond(e, .ls, negate, bt, on_stack);
            return;
        },
        .number => {
            e.lsrImm64(2, 0, 48);
            e.movz(3, 0xFFF9, 0);
            e.cmpReg32(2, 3);
            finishTypeOfCond(e, .ls, negate, bt, on_stack);
            return;
        },
        .string, .symbol, .bigint => {
            const diff: u12 = switch (kind) {
                .string => 7,
                .symbol => 6,
                .bigint => 5,
                else => unreachable,
            };
            e.eorReg64(2, 0, 27);
            e.lsrImm64(2, 2, 48);
            e.cmpImm64(2, diff);
            finishTypeOfCond(e, .eq, negate, bt, on_stack);
            return;
        },
        else => {},
    }

    var b_match: ?u32 = null;
    var b_miss_tag: u32 = 0;
    var b_miss_dda: ?u32 = null;
    var b_miss_call: u32 = 0;

    switch (kind) {
        .undefined => {
            e.subImm64(2, 26, 2);
            e.cmpReg64(0, 2);
            b_match = e.len;
            e.bCond(.eq, 0);
            e.eorReg64(2, 0, 27);
            e.lsrImm64(3, 2, 48);
            b_miss_tag = e.len;
            e.cbnz64(3, 0);
            e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
            b_miss_call = e.len;
            e.tbz32(3, @bitOffsetOf(objmod.Flags, "html_dda"), 0);
        },
        .object => {
            e.subImm64(2, 26, 1);
            e.cmpReg64(0, 2);
            b_match = e.len;
            e.bCond(.eq, 0);
            e.eorReg64(2, 0, 27);
            e.lsrImm64(3, 2, 48);
            b_miss_tag = e.len;
            e.cbnz64(3, 0);
            e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
            b_miss_dda = e.len;
            e.tbnz32(3, @bitOffsetOf(objmod.Flags, "html_dda"), 0);
            b_miss_call = e.len;
            e.tbnz32(3, @bitOffsetOf(objmod.Flags, "callable"), 0);
        },
        .function => {
            e.eorReg64(2, 0, 27);
            e.lsrImm64(3, 2, 48);
            b_miss_tag = e.len;
            e.cbnz64(3, 0);
            e.ldrhImm(3, 2, @intCast(@offsetOf(Object, "flags") / 2));
            b_miss_dda = e.len;
            e.tbnz32(3, @bitOffsetOf(objmod.Flags, "html_dda"), 0);
            b_miss_call = e.len;
            e.tbz32(3, @bitOffsetOf(objmod.Flags, "callable"), 0);
        },
        else => unreachable,
    }

    // Fallthrough is `match`.
    if (bt) |t| {
        if (t.on_true != negate) {
            if (b_match) |bm| patch19(e, bm, e.len);
            ops.jumpToTarget(e, t);
            const miss_idx = e.len;
            patch19(e, b_miss_tag, miss_idx);
            if (b_miss_dda) |bd| patch14(e, bd, miss_idx);
            patch14(e, b_miss_call, miss_idx);
        } else {
            if (b_match) |bm| patch19(e, bm, e.len);
            const b_skip = e.len;
            e.bImm(0);
            const miss_idx = e.len;
            patch19(e, b_miss_tag, miss_idx);
            if (b_miss_dda) |bd| patch14(e, bd, miss_idx);
            patch14(e, b_miss_call, miss_idx);
            ops.jumpToTarget(e, t);
            patch26(e, b_skip, e.len);
        }
        return;
    }

    if (b_match) |bm| patch19(e, bm, e.len);
    if (negate) e.mov64(0, 26) else e.addImm64(0, 26, 1);
    const b_done = e.len;
    e.bImm(0);
    const miss_idx = e.len;
    patch19(e, b_miss_tag, miss_idx);
    if (b_miss_dda) |bd| patch14(e, bd, miss_idx);
    patch14(e, b_miss_call, miss_idx);
    if (negate) e.addImm64(0, 26, 1) else e.mov64(0, 26);
    patch26(e, b_done, e.len);
    if (on_stack) e.stur64(0, 22, -8);
}

pub const StrEqExits = struct {
    b_ne3: u32,
    b_slow: u32,
    b_eq2: u32,
    b_ne4: u32,
};

/// Inline equality check for two unequal `T_STRING` values (`x0`, `x1`), covering
/// both interned atoms of any length and non-rope non-surrogate flat strings up
/// to 64 WTF-8 bytes without calling C helpers.
pub fn emitFlatStrEq(e: *Emitter) StrEqExits {
    e.ubfm64(2, 0, 0, 47);
    e.ubfm64(3, 1, 0, 47);

    // Bail to slow helper on ropes or strings with lone surrogates.
    e.ldrbImm(4, 2, @intCast(@offsetOf(JSString, "is_rope")));
    e.ldrbImm(5, 3, @intCast(@offsetOf(JSString, "is_rope")));
    e.orrReg32(4, 4, 5);
    e.ldrbImm(5, 2, @intCast(@offsetOf(JSString, "has_lone")));
    e.orrReg32(4, 4, 5);
    e.ldrbImm(5, 3, @intCast(@offsetOf(JSString, "has_lone")));
    e.orrReg32(4, 4, 5);
    const b_slow_flag = e.len;
    e.cbnz32(4, 0);

    e.ldrImm32(4, 2, @intCast(@offsetOf(JSString, "byte_len") / 4));
    e.ldrImm32(5, 3, @intCast(@offsetOf(JSString, "byte_len") / 4));
    e.cmpReg32(4, 5);
    const b_ne3 = e.len;
    e.bCond(.ne, 0);

    e.ldrImm64(6, 2, @intCast(@offsetOf(JSString, "key") / 8));
    const b_non_atom1 = e.len;
    e.cbz64(6, 0);
    e.ldrImm64(7, 3, @intCast(@offsetOf(JSString, "key") / 8));
    const b_non_atom2 = e.len;
    e.cbz64(7, 0);
    e.cmpReg64(6, 7);
    const b_eq_atom = e.len;
    e.bCond(.eq, 0);
    const b_ne_atom = e.len;
    e.bImm(0);

    const non_atom_idx = e.len;
    patch19(e, b_non_atom1, non_atom_idx);
    patch19(e, b_non_atom2, non_atom_idx);
    const b_eq_empty = e.len;
    e.cbz32(4, 0);
    e.cmpImm64(4, 64);
    const b_slow_len = e.len;
    e.bCond(.hi, 0);

    e.ldrImm64(6, 2, @intCast(@offsetOf(JSString, "ptr") / 8));
    e.ldrImm64(7, 3, @intCast(@offsetOf(JSString, "ptr") / 8));
    e.cmpImm64(4, 8);
    const b_lt8 = e.len;
    e.bCond(.lo, 0);

    const loop8_idx = e.len;
    e.ldrImm64(9, 6, 0);
    e.ldrImm64(10, 7, 0);
    e.cmpReg64(9, 10);
    const b_ne_loop8 = e.len;
    e.bCond(.ne, 0);
    e.cmpImm64(4, 16);
    const b_tail8 = e.len;
    e.bCond(.ls, 0);
    e.addImm64(6, 6, 8);
    e.addImm64(7, 7, 8);
    e.subImm64(4, 4, 8);
    e.bImm(@as(i32, @intCast(loop8_idx)) - @as(i32, @intCast(e.len)));

    patch19(e, b_tail8, e.len);
    e.cmpImm64(4, 8);
    const b_eq_exact8 = e.len;
    e.bCond(.eq, 0);
    e.subImm64(11, 4, 8);
    e.ldrReg64(9, 6, 11);
    e.ldrReg64(10, 7, 11);
    e.cmpReg64(9, 10);
    const b_ne_tail8 = e.len;
    e.bCond(.ne, 0);
    const b_eq_tail8 = e.len;
    e.bImm(0);

    patch19(e, b_lt8, e.len);
    const b_lt4 = e.len;
    e.tbz32(4, 2, 0);
    e.ldrImm32(9, 6, 0);
    e.ldrImm32(10, 7, 0);
    e.cmpReg32(9, 10);
    const b_ne_lt4hi = e.len;
    e.bCond(.ne, 0);
    e.subImm64(11, 4, 4);
    e.ldrReg32(9, 6, 11);
    e.ldrReg32(10, 7, 11);
    e.cmpReg32(9, 10);
    const b_ne_lt4tail = e.len;
    e.bCond(.ne, 0);
    const b_eq_lt8 = e.len;
    e.bImm(0);

    patch14(e, b_lt4, e.len);
    const b_eq1 = e.len;
    e.tbz32(4, 1, 0);
    e.ldrhImm(9, 6, 0);
    e.ldrhImm(10, 7, 0);
    e.cmpReg32(9, 10);
    const b_ne_2 = e.len;
    e.bCond(.ne, 0);
    const b_eq_2 = e.len;
    e.tbz32(4, 0, 0);
    e.ldrbImm(9, 6, 2);
    e.ldrbImm(10, 7, 2);
    e.cmpReg32(9, 10);
    const b_ne_3 = e.len;
    e.bCond(.ne, 0);
    const b_eq_3 = e.len;
    e.bImm(0);

    patch14(e, b_eq1, e.len);
    e.ldrbImm(9, 6, 0);
    e.ldrbImm(10, 7, 0);
    e.cmpReg32(9, 10);
    const b_eq_1 = e.len;
    e.bCond(.eq, 0);

    const ne_idx = e.len;
    patch26(e, b_ne_atom, ne_idx);
    inline for (.{ b_ne_loop8, b_ne_tail8, b_ne_lt4hi, b_ne_lt4tail, b_ne_2, b_ne_3 }) |bi| {
        patch19(e, bi, ne_idx);
    }
    const b_ne4 = e.len;
    e.bImm(0);

    const slow_idx = e.len;
    patch19(e, b_slow_flag, slow_idx);
    patch19(e, b_slow_len, slow_idx);
    const b_slow = e.len;
    e.cbz64(31, 0);

    const eq_idx = e.len;
    inline for (.{ b_eq_atom, b_eq_empty, b_eq_exact8, b_eq_1 }) |bi| patch19(e, bi, eq_idx);
    inline for (.{ b_eq_tail8, b_eq_lt8, b_eq_3 }) |bi| patch26(e, bi, eq_idx);
    patch14(e, b_eq_2, eq_idx);
    const b_eq2 = e.len;
    e.cbz64(31, 0);

    return .{ .b_ne3 = b_ne3, .b_slow = b_slow, .b_eq2 = b_eq2, .b_ne4 = b_ne4 };
}
