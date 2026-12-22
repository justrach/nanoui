//! C-ABI element and keyed property helpers (`jitGetElem`, `jitPutElem`) for Baseline JIT.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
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
const props = @import("props.zig");
const typed = @import("b_typed.zig");
const jit = @import("jit.zig");
const JitResult = jit.JitResult;
const errRes = jit.errRes;

inline fn exactIndexKey(k: Value) ?u32 {
    if (k.isInt() and k.asInt() >= 0) return @bitCast(k.asInt());
    if (k.isDouble()) {
        const d = k.asDouble();
        if (d >= 0 and d < 4294967295.0) {
            const u: u32 = @intFromFloat(d);
            if (@as(f64, @floatFromInt(u)) == d) return u;
        }
    }
    return null;
}

inline fn getCachedSymOrStr(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, t: Value, o: *Object, pk: PropKey, comptime is_sym: bool) ?JitResult {
    if (vm.megaLookup(o.shape, pk.bits)) |me| {
        if (me.holder) |mh| {
            if (me.epoch == vm.proto_epoch and mh.shape == me.holder_shape) {
                const sv = mh.slots[me.slot & ~vm_mod.MegaICEntry.acc_flag];
                if ((me.slot & vm_mod.MegaICEntry.acc_flag) == 0) return .{ .bits = sv.bits, .err = 0 };
                f.pc = pc;
                vm.sp = sp;
                return .{ .bits = (props.callGetter(vm, sv, t) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
            }
        } else if (me.slot == bc.IC.missing_slot) {
            if (me.epoch == vm.proto_epoch) return .{ .bits = Value.undefined.bits, .err = 0 };
        } else {
            return .{ .bits = o.slots[me.slot].bits, .err = 0 };
        }
    }
    if (o.shape.find(pk)) |slot| {
        const fl = o.shape.flagsAt(slot);
        if (!fl.accessor) {
            if (!o.shape.is_dict) vm.megaWrite(o.shape, pk.bits, .{ .shape = o.shape, .key_bits = pk.bits, .holder = null, .holder_shape = null, .slot = slot, .epoch = @intFromBool(fl.writable) });
            return .{ .bits = o.slots[slot].bits, .err = 0 };
        }
        return null;
    }
    const is_lazy_key = !is_sym and (pk.eql(vm.k.name) or pk.eql(vm.k.length) or pk.eql(vm.k.prototype));
    const recv_lazy = is_lazy_key and (o.class == .closure or o.class == .native or o.shape == vm.fn_root);
    if (!o.shape.is_dict and !recv_lazy) {
        var saw_named_proto = false;
        var cur = o.shape.proto;
        while (cur) |h| : (cur = h.shape.proto) {
            if (h.flags.exotic) {
                if (!is_sym and h.class == .host_exotic and h.payload.hooks.proto_wins_over_named) {
                    saw_named_proto = true;
                } else if (!(is_sym and h.class == .host_exotic)) {
                    break;
                }
            }
            if (h.flags.lazy_fn) break;
            if (!is_sym and h.class == .array and pk.eql(vm.k.length)) break;
            h.flags.is_proto = true;
            if (is_lazy_key and (h.class == .closure or h.class == .native or h.shape == vm.fn_root)) break;
            if (h.shape.find(pk)) |pslot| {
                if (!h.shape.flagsAt(pslot).accessor) {
                    if (!h.shape.is_dict) vm.megaWrite(o.shape, pk.bits, .{ .shape = o.shape, .key_bits = pk.bits, .holder = h, .holder_shape = h.shape, .slot = pslot, .epoch = vm.proto_epoch });
                    return .{ .bits = h.slots[pslot].bits, .err = 0 };
                }
                if (!h.shape.is_dict) vm.megaWrite(o.shape, pk.bits, .{ .shape = o.shape, .key_bits = pk.bits, .holder = h, .holder_shape = h.shape, .slot = pslot | vm_mod.MegaICEntry.acc_flag, .epoch = vm.proto_epoch });
                f.pc = pc;
                vm.sp = sp;
                return .{ .bits = (props.callGetter(vm, h.slots[pslot], t) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
            }
        } else if (!saw_named_proto) {
            vm.megaWrite(o.shape, pk.bits, .{ .shape = o.shape, .key_bits = pk.bits, .holder = null, .holder_shape = null, .slot = bc.IC.missing_slot, .epoch = vm.proto_epoch });
            return .{ .bits = Value.undefined.bits, .err = 0 };
        }
    }
    return null;
}

inline fn putCachedSymOrStr(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8, o: *Object, pk: PropKey, v: Value) ?JitResult {
    if (!o.flags.is_proto) if (vm.megaLookup(o.shape, pk.bits)) |me| {
        if (me.holder == null and me.slot != bc.IC.missing_slot and me.epoch != 0) {
            o.slots[me.slot] = v;
            return .{ .bits = 0, .err = 0 };
        }
    };
    if (o.shape.find(pk)) |slot| {
        const fl = o.shape.flagsAt(slot);
        if (fl.writable and !fl.accessor) {
            if (!o.shape.is_dict) vm.megaWrite(o.shape, pk.bits, .{ .shape = o.shape, .key_bits = pk.bits, .holder = null, .holder_shape = null, .slot = slot, .epoch = 1 });
            if (o.flags.is_proto) o.flags.proto_dirty = true;
            o.slots[slot] = v;
            return .{ .bits = 0, .err = 0 };
        }
    } else if (o.flags.extensible and !o.flags.is_proto and o.class == .object and
        (o.shape.proto == null or (o.shape.proto == vm.protos.object and !vm.protos.object.flags.proto_dirty and vm.protos.object.shape.find(pk) == null)))
    {
        if (o.shape.single) |next| {
            if (next.key.bits == pk.bits and @as(u8, @bitCast(next.flags)) == @as(u8, @bitCast(@import("shape.zig").PropFlags.all)) and next.count - 1 < o.slot_cap) {
                o.shape = next;
                o.slots[next.count - 1] = v;
                return .{ .bits = 0, .err = 0 };
            }
        }
        f.pc = pc;
        vm.sp = sp;
        props.addProp(vm, o, pk, v, .all) catch |e| return errRes(vm, sp, e);
        return .{ .bits = 0, .err = 0 };
    }
    return null;
}

pub fn jitGetElem(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const t = (sp - 2)[0];
    const k = (sp - 1)[0];
    if (exactIndexKey(k)) |i| {
        if (t.isObject()) {
            const o = t.asObject();
            if (i < o.elems_len and !o.flags.exotic) {
                const r = o.elems[i];
                if (!r.isHole()) return .{ .bits = r.bits, .err = 0 };
            } else if (o.class == .typedarray) {
                f.pc = pc;
                vm.sp = sp;
                return .{ .bits = (typed.getIndex(vm, o, i) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
            } else if (o.class == .host_exotic and o.shape.count == 0) if (o.payload.hooks.get_index) |gi| {
                f.pc = pc;
                vm.sp = sp;
                return .{ .bits = ((gi(vm, o, i) catch |e| return errRes(vm, sp, e)) orelse Value.undefined).bits, .err = 0 };
            };
        } else if (t.isString()) {
            const s = t.asString();
            if (i < s.len16 and s.is_ascii and !s.is_rope) return .{ .bits = Value.fromString(vm.char_strs[s.ptr[i]]).bits, .err = 0 };
        }
    } else if (k.isString() and t.isObject()) {
        const s = k.asString();
        const o = t.asObject();
        const pk = if (s.key.bits != 0) s.key else blk: {
            f.pc = pc;
            vm.sp = sp;
            if (str.findExistingKey(vm, s) catch |e| return errRes(vm, sp, e)) |ek| break :blk ek;
            if (s.byte_len <= 64) break :blk str.toKey(vm, s) catch |e| return errRes(vm, sp, e);
            if (icache.noExoticOnChain(o)) return .{ .bits = Value.undefined.bits, .err = 0 };
            return .{ .bits = (icache.getElem(vm, t, k) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
        };
        if (pk.isIndex()) {
            const idx = pk.index();
            if (!o.flags.exotic) {
                if (idx < o.elems_len) {
                    const r = o.elems[idx];
                    if (!r.isHole()) return .{ .bits = r.bits, .err = 0 };
                }
                if (!o.flags.has_sparse and (o.shape.proto == null or (o.shape.proto == vm.protos.object and !vm.protos.object.flags.proto_dirty) or (o.shape.proto == vm.protos.array and !vm.protos.array.flags.proto_dirty and !vm.protos.object.flags.proto_dirty))) {
                    return .{ .bits = Value.undefined.bits, .err = 0 };
                }
            }
        } else if (!o.flags.exotic and !o.flags.lazy_fn) {
            if (o.class == .array and pk.eql(vm.k.length)) return .{ .bits = Value.fromUsize(o.arr_len).bits, .err = 0 };
            if (getCachedSymOrStr(vm, f, sp, pc, t, o, pk, false)) |res| return res;
        }
    } else if (k.isSymbol() and t.isObject()) {
        const o = t.asObject();
        if (!o.flags.lazy_fn and (!o.flags.exotic or o.class == .host_exotic)) {
            const pk = PropKey.fromSymbol(k.asSymbol());
            if (getCachedSymOrStr(vm, f, sp, pc, t, o, pk, true)) |res| return res;
        }
    }
    f.pc = pc;
    vm.sp = sp;
    return .{ .bits = (icache.getElem(vm, t, k) catch |e| return errRes(vm, sp, e)).bits, .err = 0 };
}

pub fn jitPutElem(vm: *Vm, f: *Frame, sp: [*]Value, pc: [*]const u8) callconv(.c) JitResult {
    const t = (sp - 3)[0];
    const k = (sp - 2)[0];
    const v = (sp - 1)[0];
    if (t.isObject()) if (exactIndexKey(k)) |i| {
        const o = t.asObject();
        if (!o.flags.exotic and !o.flags.elems_frozen) {
            if (i < o.elems_len and !o.elems[i].isHole()) {
                o.elems[i] = v;
                return .{ .bits = 0, .err = 0 };
            }
            if (o.class == .array and i <= o.elems_len and !o.flags.has_sparse and o.shape.proto == vm.protos.array and !vm.protos.array.flags.proto_dirty and !vm.protos.object.flags.proto_dirty and o.flags.extensible and !o.flags.elems_sealed and !o.flags.length_readonly and !o.flags.is_proto) {
                if (i >= o.elems_cap) {
                    f.pc = pc;
                    vm.sp = sp;
                    objmod.growElems(vm, o, @as(usize, i) + 1) catch |e| return errRes(vm, sp, e);
                }
                o.elems[i] = v;
                if (i == o.elems_len) o.elems_len = i + 1;
                if (i >= o.arr_len) o.arr_len = i + 1;
                return .{ .bits = 0, .err = 0 };
            }
        } else if (o.class == .typedarray) {
            f.pc = pc;
            vm.sp = sp;
            typed.setIndex(vm, o, i, v) catch |e| return errRes(vm, sp, e);
            return .{ .bits = 0, .err = 0 };
        }
    } else if (k.isString()) {
        const s = k.asString();
        const o = t.asObject();
        const pk = if (s.key.bits != 0) s.key else blk: {
            f.pc = pc;
            vm.sp = sp;
            break :blk str.toKey(vm, s) catch |e| return errRes(vm, sp, e);
        };
        if (pk.isIndex()) {
            const idx = pk.index();
            if (!o.flags.exotic and !o.flags.elems_frozen and idx < o.elems_len and !o.elems[idx].isHole()) {
                o.elems[idx] = v;
                return .{ .bits = 0, .err = 0 };
            }
        } else if (!o.flags.exotic and !o.flags.lazy_fn) {
            if (putCachedSymOrStr(vm, f, sp, pc, o, pk, v)) |res| return res;
        }
    } else if (k.isSymbol()) {
        const o = t.asObject();
        if (!o.flags.lazy_fn and (!o.flags.exotic or o.class == .host_exotic)) {
            const pk = PropKey.fromSymbol(k.asSymbol());
            if (putCachedSymOrStr(vm, f, sp, pc, o, pk, v)) |res| return res;
        }
    };
    f.pc = pc;
    vm.sp = sp;
    icache.putElem(vm, t, k, v, f.fp.strict) catch |e| return errRes(vm, sp, e);
    return .{ .bits = 0, .err = 0 };
}
