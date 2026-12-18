//! TypedArray ARM64 emitters for Baseline JIT (`length`, indexed read, indexed write).

const objmod = @import("object.zig");
const Object = objmod.Object;
const Shape = @import("shape.zig").Shape;
const b_typed = @import("b_typed.zig");
const TypedData = b_typed.TypedData;
const BufferData = b_typed.BufferData;
const ops = @import("jit_arm64_ops.zig");
const Emitter = @import("jit_arm64_enc.zig").Emitter;

fn bufBytesPtrWordIdx() u12 {
    var dummy_byte: u8 = 0;
    const dummy_buf = BufferData{ .bytes = (&dummy_byte)[0..1] };
    const words: *const [@sizeOf(BufferData) / 8]usize = @ptrCast(&dummy_buf);
    for (words, 0..) |w, idx| {
        if (w == @intFromPtr(&dummy_byte)) return @intCast(idx);
    }
    unreachable;
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

pub const LengthExits = struct {
    not_ta: u32,
    slow_own: u32,
    slow_big: u32,
    done: u32,
};

pub fn emitTypedLength(e: *Emitter, reg_class: u5) LengthExits {
    e.cmpImm64(reg_class, @backingInt(objmod.Class.typedarray));
    const b_not_ta = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(3, 2, @intCast(@offsetOf(Object, "shape") / 8));
    e.ldrImm32(3, 3, @intCast(@offsetOf(Shape, "count") / 4));
    const b_own = e.len;
    e.cbnz32(3, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm64(3, 4, @intCast(@offsetOf(TypedData, "len") / 8));
    e.lsrImm64(5, 3, 31);
    const b_big = e.len;
    e.cbnz64(5, 0);
    e.ldrImm64(5, 4, @intCast(@offsetOf(TypedData, "buffer") / 8));
    e.ldrImm64(5, 5, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrbImm(5, 5, @intCast(@offsetOf(BufferData, "detached")));
    e.cmpImm64(5, 0);
    e.csel64(0, 3, 31, .eq);
    e.orrReg64(0, 0, 25);
    const b_done = e.len;
    e.bImm(0);
    return .{ .not_ta = b_not_ta, .slow_own = b_own, .slow_big = b_big, .done = b_done };
}

pub const GetExits = struct {
    ta_neg: u32,
    not_ta: u32,
    not_kind: u32,
};

/// Emit TypedArray indexed read when `x2` is an exotic `*Object` and `x1` is `T_INT`.
/// Writes `Value` into `x0` on fast hit (including `undefined` for `i >= len` or detached).
pub fn emitTypedGet(e: *Emitter) GetExits {
    const b_ta_neg = e.len;
    e.tbnz32(1, 31, 0);
    e.ldrbImm(4, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(4, @backingInt(objmod.Class.typedarray));
    const b_not_ta = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(TypedData, "len") / 8));
    e.mov32(6, 1);
    e.cmpReg64(6, 5);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(5, 4, @intCast(@offsetOf(TypedData, "buffer") / 8));
    e.ldrImm64(5, 5, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrbImm(7, 5, @intCast(@offsetOf(BufferData, "detached")));
    const b_det = e.len;
    e.cbnz32(7, 0);
    e.ldrImm64(7, 5, bufBytesPtrWordIdx());
    e.ldrImm64(8, 4, @intCast(@offsetOf(TypedData, "offset") / 8));
    e.addReg64(7, 7, 8);
    e.ldrbImm(8, 4, @intCast(@offsetOf(TypedData, "kind")));

    e.cmpImm64(8, @backingInt(b_typed.Kind.Float64));
    const b_not_f64 = e.len;
    e.bCond(.ne, 0);
    e.ldrRegScaled64(0, 7, 6);
    e.fmovToD(0, 0);
    ops.emitBoxNumberFromD0(e);
    const b_done_f64 = e.len;
    e.bImm(0);

    patch19(e, b_not_f64, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Float32));
    const b_not_f32 = e.len;
    e.bCond(.ne, 0);
    e.ldrSRegScaled(0, 7, 6);
    e.fcvtStoD(0, 0);
    ops.emitBoxNumberFromD0(e);
    const b_done_f32 = e.len;
    e.bImm(0);

    patch19(e, b_not_f32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int32));
    const b_not_i32 = e.len;
    e.bCond(.ne, 0);
    e.ldrRegScaled32(0, 7, 6);
    e.orrReg64(0, 0, 25);
    const b_done_i32 = e.len;
    e.bImm(0);

    patch19(e, b_not_i32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint8));
    const b_is_u8 = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint8Clamped));
    const b_not_u8 = e.len;
    e.bCond(.ne, 0);
    patch19(e, b_is_u8, e.len);
    e.ldrbReg(0, 7, 6);
    e.orrReg64(0, 0, 25);
    const b_done_u8 = e.len;
    e.bImm(0);

    patch19(e, b_not_u8, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint32));
    const b_not_u32 = e.len;
    e.bCond(.ne, 0);
    e.ldrRegScaled32(0, 7, 6);
    const b_u32_hi = e.len;
    e.tbnz32(0, 31, 0);
    e.orrReg64(0, 0, 25);
    const b_done_u32 = e.len;
    e.bImm(0);
    e.buf[b_u32_hi] |= (@as(u32, @intCast(e.len - b_u32_hi)) & 0x3FFF) << 5;
    e.scvtf64(0, 0);
    e.fmovFromD(0, 0);
    const b_done_u32hi = e.len;
    e.bImm(0);

    patch19(e, b_not_u32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint16));
    const b_not_u16 = e.len;
    e.bCond(.ne, 0);
    e.ldrhRegScaled(0, 7, 6);
    e.orrReg64(0, 0, 25);
    const b_done_u16 = e.len;
    e.bImm(0);

    patch19(e, b_not_u16, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int8));
    const b_not_i8 = e.len;
    e.bCond(.ne, 0);
    e.ldrsbReg32(0, 7, 6);
    e.orrReg64(0, 0, 25);
    const b_done_i8 = e.len;
    e.bImm(0);

    patch19(e, b_not_i8, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int16));
    const b_not_kind = e.len;
    e.bCond(.ne, 0);
    e.ldrshRegScaled32(0, 7, 6);
    e.orrReg64(0, 0, 25);
    const b_done_i16 = e.len;
    e.bImm(0);

    const undef_idx = e.len;
    patch19(e, b_oob, undef_idx);
    patch19(e, b_det, undef_idx);
    e.subImm64(0, 26, 2);

    const done_idx = e.len;
    inline for (.{
        b_done_f64, b_done_f32,   b_done_i32, b_done_u8,
        b_done_u32, b_done_u32hi, b_done_u16, b_done_i8,
        b_done_i16,
    }) |bi| patch26(e, bi, done_idx);

    return .{ .ta_neg = b_ta_neg, .not_ta = b_not_ta, .not_kind = b_not_kind };
}

pub const PutExits = struct {
    ta_neg: u32,
    slow19: [7]u32,
    slow_kind: u32,
};

/// Emit TypedArray indexed write when `x2` is exotic `*Object`, `x1` is `T_INT`, `x6` is RHS `Value`.
/// Leaves `x22` untouched; callers update the VM stack on return.
pub fn emitTypedPut(e: *Emitter) PutExits {
    const b_ta_neg = e.len;
    e.tbnz32(1, 31, 0);
    e.ldrbImm(4, 2, @intCast(@offsetOf(Object, "class")));
    e.cmpImm64(4, @backingInt(objmod.Class.typedarray));
    const b_not_ta = e.len;
    e.bCond(.ne, 0);
    e.ldrImm64(4, 2, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrImm64(5, 4, @intCast(@offsetOf(TypedData, "len") / 8));
    e.mov32(7, 1);
    e.cmpReg64(7, 5);
    const b_oob = e.len;
    e.bCond(.hs, 0);
    e.ldrImm64(5, 4, @intCast(@offsetOf(TypedData, "buffer") / 8));
    e.ldrImm64(5, 5, @intCast(@offsetOf(Object, "payload") / 8));
    e.ldrbImm(8, 5, @intCast(@offsetOf(BufferData, "detached")));
    const b_det = e.len;
    e.cbnz32(8, 0);
    e.ldrImm64(5, 5, bufBytesPtrWordIdx());
    e.ldrImm64(8, 4, @intCast(@offsetOf(TypedData, "offset") / 8));
    e.addReg64(5, 5, 8);
    e.ldrbImm(8, 4, @intCast(@offsetOf(TypedData, "kind")));

    // Float64: int + double
    e.cmpImm64(8, @backingInt(b_typed.Kind.Float64));
    const b_not_f64 = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(6, 25);
    const b_f64_dbl = e.len;
    e.bCond(.lo, 0);
    e.eorReg64(9, 6, 25);
    e.lsrImm64(9, 9, 48);
    const b_f64_bad = e.len;
    e.cbnz64(9, 0);
    e.scvtf32(0, 6);
    e.fmovFromD(9, 0);
    e.strRegScaled64(9, 5, 7);
    const b_c1 = e.len;
    e.bImm(0);
    patch19(e, b_f64_dbl, e.len);
    e.strRegScaled64(6, 5, 7);
    const b_c2 = e.len;
    e.bImm(0);

    // Float32: int + double
    patch19(e, b_not_f64, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Float32));
    const b_not_f32 = e.len;
    e.bCond(.ne, 0);
    e.cmpReg64(6, 25);
    const b_f32_dbl = e.len;
    e.bCond(.lo, 0);
    e.eorReg64(9, 6, 25);
    e.lsrImm64(9, 9, 48);
    const b_f32_bad = e.len;
    e.cbnz64(9, 0);
    e.scvtfS32(0, 6);
    e.strSRegScaled(0, 5, 7);
    const b_c3 = e.len;
    e.bImm(0);
    patch19(e, b_f32_dbl, e.len);
    e.fmovToD(0, 6);
    e.fcvtDtoS(0, 0);
    e.strSRegScaled(0, 5, 7);
    const b_c4 = e.len;
    e.bImm(0);

    // Uint8Clamped: branchless clamp for T_INT; doubles fall back for round-to-even.
    patch19(e, b_not_f32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint8Clamped));
    const b_not_u8c = e.len;
    e.bCond(.ne, 0);
    e.eorReg64(9, 6, 25);
    e.lsrImm64(9, 9, 48);
    const b_u8c_bad = e.len;
    e.cbnz64(9, 0);
    e.cmpReg32(6, 31);
    e.csel32(4, 31, 6, .le);
    e.movz(9, 255, 0);
    e.cmpReg32(4, 9);
    e.csel32(4, 9, 4, .gt);
    e.strbReg(4, 5, 7);
    const b_c5 = e.len;
    e.bImm(0);

    // Integer / wrapping kinds: extract `ToInt32(x6)` into `w4` from T_INT or f64 via `fjcvtzs`.
    patch19(e, b_not_u8c, e.len);
    e.eorReg64(9, 6, 25);
    e.lsrImm64(9, 9, 48);
    const b_int_fast = e.len;
    e.cbz64(9, 0);
    e.cmpReg64(6, 25);
    const b_int_bad = e.len;
    e.bCond(.hs, 0);
    e.fmovToD(0, 6);
    e.fjcvtzs(4, 0);
    const b_have_i32 = e.len;
    e.bImm(0);
    patch19(e, b_int_fast, e.len);
    e.mov32(4, 6);

    patch26(e, b_have_i32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int32));
    const b_is_32 = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint32));
    const b_not_32 = e.len;
    e.bCond(.ne, 0);
    patch19(e, b_is_32, e.len);
    e.strRegScaled32(4, 5, 7);
    const b_c6 = e.len;
    e.bImm(0);

    patch19(e, b_not_32, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint8));
    const b_is_8 = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int8));
    const b_not_8 = e.len;
    e.bCond(.ne, 0);
    patch19(e, b_is_8, e.len);
    e.strbReg(4, 5, 7);
    const b_c7 = e.len;
    e.bImm(0);

    patch19(e, b_not_8, e.len);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Uint16));
    const b_is_16 = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(8, @backingInt(b_typed.Kind.Int16));
    const b_not_16 = e.len;
    e.bCond(.ne, 0);
    patch19(e, b_is_16, e.len);
    e.strhRegScaled(4, 5, 7);
    const b_c8 = e.len;
    e.bImm(0);

    patch19(e, b_not_16, e.len);
    const b_slow_kind = e.len;
    e.bImm(0);

    const ta_commit = e.len;
    inline for (.{ b_c1, b_c2, b_c3, b_c4, b_c5, b_c6, b_c7, b_c8 }) |bi| {
        patch26(e, bi, ta_commit);
    }

    return .{
        .ta_neg = b_ta_neg,
        .slow19 = .{ b_not_ta, b_oob, b_det, b_f64_bad, b_f32_bad, b_u8c_bad, b_int_bad },
        .slow_kind = b_slow_kind,
    };
}
