//! Reflect builtins (`Reflect.get`, `Reflect.set`, `Reflect.has`, etc.),
//! split from `b_proxy.zig` to keep every file well under 600 lines.

const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const u = @import("b_util.zig");
const Value = u.Value;
const PropKey = u.PropKey;
const Object = u.Object;
const objmod = @import("object.zig");
const props = @import("props.zig");
const conv = @import("conv.zig");
const str = @import("string.zig");
const calls = @import("interp_call.zig");
const api = @import("vm_api.zig");
const b_object = @import("b_object.zig");
const b_function = @import("b_function.zig");

fn target(vm: *Vm, args: []const Value) Error!*Object {
    const t = u.arg(args, 0);
    if (!t.isObject()) return vm.throwError(.TypeError, "Reflect method called on non-object");
    return t.asObject();
}

inline fn fastPropKey(vm: *Vm, v: Value) Error!PropKey {
    if (v.isString()) {
        const s = v.asString();
        if (s.key.bits != 0) return s.key;
    } else if (v.isSymbol()) {
        return PropKey.fromSymbol(v.asSymbol());
    } else if (v.isInt() and v.asInt() >= 0) {
        return PropKey.fromIndex(@intCast(v.asInt()));
    }
    return conv.toPropKey(vm, v);
}

fn hasNoTrap(vm: *Vm, h: *Object, k: PropKey) bool {
    if (h.flags.exotic or h.flags.lazy_fn or h.shape.is_dict) return false;
    const sh = h.shape;
    if (vm.megaLookup(sh, k.bits)) |me| {
        return me.holder == null and me.slot == @import("bytecode.zig").IC.missing_slot and me.epoch == vm.proto_epoch;
    }
    if (sh.find(k) != null) return false;
    var cur = sh.proto;
    while (cur) |ph| : (cur = ph.shape.proto) {
        if (ph.flags.exotic or ph.flags.lazy_fn or ph.shape.is_dict) return false;
        if (ph.shape.find(k) != null) return false;
    }
    vm.megaWrite(sh, k.bits, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = @import("bytecode.zig").IC.missing_slot, .epoch = vm.proto_epoch });
    return true;
}

inline fn proxyForwardsOwnSet(vm: *Vm, recv: Value, t: *const Object) bool {
    if (!recv.isObject()) return false;
    const ro = recv.asObject();
    if (ro.class != .proxy) return false;
    const pd = ro.payload.proxy;
    const rh = pd.handler orelse return false;
    if (pd.target != t) return false;
    if (!rh.flags.exotic and !rh.flags.lazy_fn and vm.proxy_clean_handler_shape == rh.shape and vm.proxy_clean_handler_epoch == vm.proto_epoch) {
        return true;
    }
    const ok = hasNoTrap(vm, rh, vm.k.getOwnPropertyDescriptor) and hasNoTrap(vm, rh, vm.k.defineProperty);
    if (ok and !rh.flags.exotic and !rh.flags.lazy_fn and !rh.shape.is_dict) {
        vm.proxy_clean_handler_shape = rh.shape;
        vm.proxy_clean_handler_epoch = vm.proto_epoch;
    }
    return ok;
}

pub fn rGet(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t = try target(vm, args);
    const key = try fastPropKey(vm, u.arg(args, 1));
    const recv = if (args.len > 2) args[2] else t.value();
    if (key.isIndex()) {
        if (key.index() < t.elems_len and !t.flags.exotic) {
            const ev = t.elems[key.index()];
            if (!ev.isHole()) return ev;
        }
        return props.getR(vm, t, key, recv);
    }
    if (!t.flags.exotic and !t.flags.lazy_fn) {
        if (t.class == .array and key.eql(vm.k.length)) return Value.fromUsize(t.arr_len);
        const sh = t.shape;
        if (vm.megaLookup(sh, key.bits)) |me| {
            if (me.holder) |mh| {
                if (me.epoch == vm.proto_epoch and mh.shape == me.holder_shape) {
                    const sv = mh.slots[me.slot & ~vm_mod.MegaICEntry.acc_flag];
                    return if ((me.slot & vm_mod.MegaICEntry.acc_flag) != 0) props.callGetter(vm, sv, recv) else sv;
                }
            } else if (me.slot == @import("bytecode.zig").IC.missing_slot) {
                if (me.epoch == vm.proto_epoch) return Value.undefined;
            } else {
                return t.slots[me.slot];
            }
        }
        if (!sh.is_dict) {
            if (sh.find(key)) |slot| {
                const fl = sh.flagsAt(slot);
                if (!fl.accessor) {
                    vm.megaWrite(sh, key.bits, .{ .shape = sh, .key_bits = key.bits, .holder = null, .holder_shape = null, .slot = slot, .epoch = @intFromBool(fl.writable) });
                    return t.slots[slot];
                }
                return props.callGetter(vm, t.slots[slot], recv);
            }
            const is_lazy_key = key.eql(vm.k.name) or key.eql(vm.k.length) or key.eql(vm.k.prototype);
            var cur = sh.proto;
            while (cur) |ph| : (cur = ph.shape.proto) {
                if (ph.flags.exotic or ph.flags.lazy_fn) break;
                if (ph.class == .array and key.eql(vm.k.length)) break;
                if (is_lazy_key and (ph.class == .closure or ph.class == .native or ph.shape == vm.fn_root)) break;
                ph.flags.is_proto = true;
                if (ph.shape.find(key)) |pslot| {
                    const acc = ph.shape.flagsAt(pslot).accessor;
                    vm.megaWrite(sh, key.bits, .{ .shape = sh, .key_bits = key.bits, .holder = ph, .holder_shape = ph.shape, .slot = pslot | (if (acc) vm_mod.MegaICEntry.acc_flag else 0), .epoch = vm.proto_epoch });
                    const sv = ph.slots[pslot];
                    return if (acc) props.callGetter(vm, sv, recv) else sv;
                }
            } else {
                vm.megaWrite(sh, key.bits, .{ .shape = sh, .key_bits = key.bits, .holder = null, .holder_shape = null, .slot = @import("bytecode.zig").IC.missing_slot, .epoch = vm.proto_epoch });
                return Value.undefined;
            }
        }
    }
    return props.getR(vm, t, key, recv);
}

pub fn rSet(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t = try target(vm, args);
    const key = try fastPropKey(vm, u.arg(args, 1));
    const val = u.arg(args, 2);
    const recv = if (args.len > 3) args[3] else t.value();
    if (!t.flags.exotic and !t.flags.lazy_fn and !t.flags.is_proto) {
        if (key.isIndex()) {
            const idx = key.index();
            if (idx < t.elems_len and !t.elems[idx].isHole() and !t.flags.elems_frozen) {
                if (recv.bits == t.value().bits or proxyForwardsOwnSet(vm, recv, t)) {
                    t.elems[idx] = val;
                    return Value.true;
                }
            }
        } else if (t.shape.find(key)) |slot| {
            const fl = t.shape.flagsAt(slot);
            if (fl.writable and !fl.accessor and (recv.bits == t.value().bits or proxyForwardsOwnSet(vm, recv, t))) {
                t.slots[slot] = val;
                return Value.true;
            }
        }
    }
    return Value.fromBool(try props.setR(vm, t, key, val, recv));
}

fn rHas(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.fromBool(try props.has(vm, try target(vm, args), try fastPropKey(vm, u.arg(args, 1))));
}

fn rDelete(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.fromBool(try props.delete(vm, try target(vm, args), try conv.toPropKey(vm, u.arg(args, 1))));
}

fn rOwnKeys(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const keys = try props.ownKeys(vm, try target(vm, args));
    defer vm.gpa.free(keys);
    const out = try objmod.newArray(vm, &.{});
    for (keys) |k| try objmod.arrayPush(vm, out, try str.keyToValue(vm, k));
    return out.value();
}

fn rDefine(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t = try target(vm, args);
    const key = try conv.toPropKey(vm, u.arg(args, 1));
    return Value.fromBool(try props.defineOwn(vm, t, key, try b_object.toPropertyDescriptor(vm, u.arg(args, 2))));
}

fn rGetOwn(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const own = try props.getOwn(vm, try target(vm, args), try conv.toPropKey(vm, u.arg(args, 1))) orelse return Value.undefined;
    return b_object.fromPropertyDescriptor(vm, own);
}

fn rGetProto(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = try props.getProto(vm, try target(vm, args));
    return if (p) |x| x.value() else Value.null;
}

fn rSetProto(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = u.arg(args, 1);
    if (!p.isObject() and !p.isNull()) return vm.throwError(.TypeError, "Object prototype may only be an Object or null");
    return Value.fromBool(try props.setProto(vm, try target(vm, args), if (p.isObject()) p.asObject() else null));
}

fn rIsExtensible(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.fromBool(try props.isExtensible(vm, try target(vm, args)));
}

fn rPreventExtensions(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.fromBool(try props.preventExtensions(vm, try target(vm, args)));
}

fn rApply(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const list = try b_function.listFromArrayLike(vm, u.arg(args, 2));
    defer vm.gpa.free(list);
    return calls.call(vm, u.arg(args, 0), u.arg(args, 1), list);
}

fn rConstruct(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = if (args.len > 2) args[2] else u.arg(args, 0);
    if (!nt.isConstructor()) return vm.throwError(.TypeError, "newTarget is not a constructor");
    const list = try b_function.listFromArrayLike(vm, u.arg(args, 1));
    defer vm.gpa.free(list);
    return calls.construct(vm, u.arg(args, 0), list, nt);
}

pub fn init(vm: *Vm) Error!void {
    const r = try objmod.newPlain(vm);
    try u.data(vm, vm.global_obj, "Reflect", r.value());
    try u.toStringTag(vm, r, "Reflect");
    try u.method(vm, r, "get", 2, rGet);
    try u.method(vm, r, "set", 3, rSet);
    try api.setPropIntrinsic(vm, r, "get", .reflect_get);
    try api.setPropIntrinsic(vm, r, "set", .reflect_set);
    try u.method(vm, r, "has", 2, rHas);
    try u.method(vm, r, "deleteProperty", 2, rDelete);
    try u.method(vm, r, "ownKeys", 1, rOwnKeys);
    try u.method(vm, r, "defineProperty", 3, rDefine);
    try u.method(vm, r, "getOwnPropertyDescriptor", 2, rGetOwn);
    try u.method(vm, r, "getPrototypeOf", 1, rGetProto);
    try u.method(vm, r, "setPrototypeOf", 2, rSetProto);
    try u.method(vm, r, "isExtensible", 1, rIsExtensible);
    try u.method(vm, r, "preventExtensions", 1, rPreventExtensions);
    try u.method(vm, r, "apply", 3, rApply);
    try u.method(vm, r, "construct", 2, rConstruct);
}
