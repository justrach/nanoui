//! Proxy (every trap, with the invariants that protect non-configurable properties)
//! and Reflect.

const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const u = @import("b_util.zig");
const Value = u.Value;
const PropKey = u.PropKey;
const Object = u.Object;
const PropFlags = u.PropFlags;
const objmod = @import("object.zig");
const props = @import("props.zig");
const define = @import("props_define.zig");
const Desc = define.Desc;
const Own = define.Own;
const conv = @import("conv.zig");
const ops = @import("ops.zig");
const str = @import("string.zig");
const calls = @import("interp_call.zig");
const api = @import("vm_api.zig");
const b_object = @import("b_object.zig");
const b_function = @import("b_function.zig");

const Parts = struct { target: *Object, handler: *Object };

fn parts(vm: *Vm, o: *Object) Error!Parts {
    const d = o.payload.proxy;
    if (d.handler == null) return vm.throwError(.TypeError, "Cannot perform operation on a proxy that has been revoked");
    return .{ .target = d.target.?, .handler = d.handler.? };
}

inline fn writeTrapCache(vm: *Vm, set_idx: usize, entry: vm_mod.ProxyTrapEntry) void {
    const base = set_idx * 4;
    for (vm.proxy_trap_cache[base .. base + 4]) |*slot| {
        if (slot.shape == entry.shape and slot.key_bits == entry.key_bits) {
            slot.* = entry;
            return;
        }
    }
    const hand = vm.proxy_trap_hand[set_idx];
    vm.proxy_trap_cache[base + @as(usize, hand)] = entry;
    vm.proxy_trap_hand[set_idx] = hand +% 1;
}

fn trapKey(vm: *Vm, h: *Object, k: PropKey) Error!?Value {
    const fast_eligible = !h.flags.exotic and !h.flags.lazy_fn and !k.isIndex();
    if (fast_eligible) {
        const sh = h.shape;
        const set_idx = (((@intFromPtr(sh) >> 4) ^ (k.bits >> 3)) & 3);
        const base = set_idx * 4;
        for (vm.proxy_trap_cache[base .. base + 4]) |e| {
            if (e.shape == sh and e.key_bits == k.bits) {
                if (e.holder) |gh| {
                    if (e.epoch == vm.proto_epoch and gh.shape == e.holder_shape) {
                        const v = gh.slots[e.slot];
                        if (v.isNullish()) return null;
                        if (!v.isCallable()) return vm.throwError(.TypeError, "Proxy trap is not a function");
                        return v;
                    }
                } else if (e.slot == @import("bytecode.zig").IC.missing_slot) {
                    if (e.epoch == vm.proto_epoch) return null;
                } else {
                    const v = h.slots[e.slot];
                    if (v.isNullish()) return null;
                    if (!v.isCallable()) return vm.throwError(.TypeError, "Proxy trap is not a function");
                    return v;
                }
            }
        }
    }
    const t: Value = blk: {
        if (fast_eligible) {
            const sh = h.shape;
            const set_idx = (((@intFromPtr(sh) >> 4) ^ (k.bits >> 3)) & 3);
            if (vm.megaLookup(sh, k.bits)) |me| {
                if (me.holder) |mh| {
                    if (me.epoch == vm.proto_epoch and mh.shape == me.holder_shape) {
                        const acc = (me.slot & vm_mod.MegaICEntry.acc_flag) != 0;
                        const pslot = me.slot & ~vm_mod.MegaICEntry.acc_flag;
                        if (!acc) writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = mh, .holder_shape = me.holder_shape, .slot = pslot, .epoch = vm.proto_epoch });
                        const sv = mh.slots[pslot];
                        break :blk if (acc) try props.callGetter(vm, sv, h.value()) else sv;
                    }
                } else if (me.slot == @import("bytecode.zig").IC.missing_slot) {
                    if (me.epoch == vm.proto_epoch) {
                        writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = @import("bytecode.zig").IC.missing_slot, .epoch = vm.proto_epoch });
                        break :blk Value.undefined;
                    }
                } else {
                    writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = me.slot, .epoch = 0 });
                    break :blk h.slots[me.slot];
                }
            }
            if (!sh.is_dict) {
                if (sh.find(k)) |slot| {
                    const fl = sh.flagsAt(slot);
                    if (!fl.accessor) {
                        vm.megaWrite(sh, k.bits, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = slot, .epoch = @intFromBool(fl.writable) });
                        writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = slot, .epoch = 0 });
                        break :blk h.slots[slot];
                    }
                    break :blk try props.callGetter(vm, h.slots[slot], h.value());
                }
                var cur = sh.proto;
                while (cur) |ph| : (cur = ph.shape.proto) {
                    if (ph.flags.exotic or ph.flags.lazy_fn) break;
                    ph.flags.is_proto = true;
                    if (ph.shape.find(k)) |pslot| {
                        const acc = ph.shape.flagsAt(pslot).accessor;
                        vm.megaWrite(sh, k.bits, .{ .shape = sh, .key_bits = k.bits, .holder = ph, .holder_shape = ph.shape, .slot = pslot | (if (acc) vm_mod.MegaICEntry.acc_flag else 0), .epoch = vm.proto_epoch });
                        if (!acc) {
                            writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = ph, .holder_shape = ph.shape, .slot = pslot, .epoch = vm.proto_epoch });
                        }
                        const sv = ph.slots[pslot];
                        break :blk if (acc) try props.callGetter(vm, sv, h.value()) else sv;
                    }
                } else {
                    vm.megaWrite(sh, k.bits, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = @import("bytecode.zig").IC.missing_slot, .epoch = vm.proto_epoch });
                    writeTrapCache(vm, set_idx, .{ .shape = sh, .key_bits = k.bits, .holder = null, .holder_shape = null, .slot = @import("bytecode.zig").IC.missing_slot, .epoch = vm.proto_epoch });
                    break :blk Value.undefined;
                }
            }
        }
        break :blk try props.get(vm, h, k);
    };
    if (t.isNullish()) return null;
    if (!t.isCallable()) return vm.throwError(.TypeError, "Proxy trap is not a function");
    return t;
}

inline fn targetAllConfigurable(t: *const Object) bool {
    return t.shape.all_plain_str and !t.flags.exotic and !t.flags.lazy_fn and !t.flags.has_sparse and !t.flags.elems_sealed and !t.flags.elems_frozen and t.class == .object;
}

inline fn targetNoReadonlyNonConfig(t: *const Object) bool {
    if (!t.shape.no_trap_check or t.flags.exotic or t.flags.lazy_fn or t.flags.has_sparse or t.flags.elems_frozen) return false;
    return switch (t.class) {
        .object => true,
        .array => !t.flags.length_readonly,
        else => false,
    };
}

inline fn fastKeyVal(vm: *Vm, key: PropKey) Error!Value {
    if (key.isAtom()) return Value.fromString(key.atom());
    if (key.isSymbol()) return Value.fromSymbol(key.symbol());
    return str.keyToValue(vm, key);
}

inline fn invokeTrapFn(vm: *Vm, fn_val: Value, handler: Value, args: []const Value) Error!Value {
    if (fn_val.isObject() and fn_val.asObject().class == .closure) {
        return @import("cb_runner.zig").callClosureDirect(vm, fn_val.asObject(), handler, args);
    }
    return calls.call(vm, fn_val, handler, args);
}

pub fn get(vm: *Vm, o: *Object, key: PropKey, receiver: Value) Error!Value {
    vm.proxy_tick +%= 1;
    if ((vm.proxy_tick & 7) == 0) try vm.checkNativeStack();
    const d = o.payload.proxy;
    if (d.handler != null and d.remote_peer != 0) {
        if (vm.remote_get) |rg| if (try rg(vm, d.remote_peer, d.remote_id, key, o.flags.callable)) |v| return v;
    }
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.get) orelse return props.getR(vm, p.target, key, receiver);
    const r = try invokeTrapFn(vm, t, p.handler.value(), &.{ p.target.value(), try fastKeyVal(vm, key), receiver });
    if (!targetNoReadonlyNonConfig(p.target)) {
        if (try props.getOwn(vm, p.target, key)) |own| {
            if (!own.flags.configurable) {
                if (!own.flags.accessor and !own.flags.writable and !conv.sameValue(vm, r, own.value)) {
                    return vm.throwError(.TypeError, "'get' on proxy: value differs from the non-writable, non-configurable target property");
                }
                if (own.flags.accessor and own.get.isUndefined() and !r.isUndefined()) {
                    return vm.throwError(.TypeError, "'get' on proxy: non-configurable accessor without a getter must report undefined");
                }
            }
        }
    }
    return r;
}

pub fn set(vm: *Vm, o: *Object, key: PropKey, val: Value, receiver: Value) Error!bool {
    vm.proxy_tick +%= 1;
    if ((vm.proxy_tick & 7) == 0) try vm.checkNativeStack();
    const d = o.payload.proxy;
    if (d.handler != null and d.remote_peer != 0) {
        if (vm.remote_set) |rs| if (try rs(vm, d.remote_peer, d.remote_id, key, val)) |ok| return ok;
    }
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.set) orelse return props.setR(vm, p.target, key, val, receiver);
    const r = try invokeTrapFn(vm, t, p.handler.value(), &.{ p.target.value(), try fastKeyVal(vm, key), val, receiver });
    if (!ops.truthy(r)) return false;
    if (!targetNoReadonlyNonConfig(p.target)) {
        if (try props.getOwn(vm, p.target, key)) |own| {
            if (!own.flags.configurable) {
                if (!own.flags.accessor and !own.flags.writable and !conv.sameValue(vm, val, own.value)) {
                    return vm.throwError(.TypeError, "'set' on proxy: cannot change a non-writable, non-configurable property");
                }
                if (own.flags.accessor and own.set.isUndefined()) {
                    return vm.throwError(.TypeError, "'set' on proxy: non-configurable accessor has no setter");
                }
            }
        }
    }
    return true;
}

pub fn has(vm: *Vm, o: *Object, key: PropKey) Error!bool {
    vm.proxy_tick +%= 1;
    if ((vm.proxy_tick & 7) == 0) try vm.checkNativeStack();
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.has) orelse return props.has(vm, p.target, key);
    const r = ops.truthy(try invokeTrapFn(vm, t, p.handler.value(), &.{ p.target.value(), try fastKeyVal(vm, key) }));
    if (!r and !(targetAllConfigurable(p.target) and p.target.flags.extensible)) {
        if (try props.getOwn(vm, p.target, key)) |own| {
            if (!own.flags.configurable or !try props.isExtensible(vm, p.target)) {
                return vm.throwError(.TypeError, "'has' on proxy: cannot hide this property");
            }
        }
    }
    return r;
}

pub fn delete(vm: *Vm, o: *Object, key: PropKey) Error!bool {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.deleteProperty) orelse return props.delete(vm, p.target, key);
    const r = ops.truthy(try calls.call(vm, t, p.handler.value(), &.{ p.target.value(), try str.keyToValue(vm, key) }));
    if (r) {
        if (try props.getOwn(vm, p.target, key)) |own| {
            if (!own.flags.configurable or !try props.isExtensible(vm, p.target)) {
                return vm.throwError(.TypeError, "'deleteProperty' on proxy: cannot delete this property");
            }
        }
    }
    return r;
}

/// A descriptor completed with the defaults, as [[GetOwnProperty]] reports one.
fn complete(d: Desc) Own {
    var own = Own{ .flags = .{
        .enumerable = d.enumerable orelse false,
        .configurable = d.configurable orelse false,
        .writable = d.writable orelse false,
    } };
    if (d.isAccessor()) {
        own.flags.accessor = true;
        own.flags.writable = false;
        own.get = d.get orelse Value.undefined;
        own.set = d.set orelse Value.undefined;
    } else {
        own.value = d.value orelse Value.undefined;
    }
    return own;
}

pub fn getOwn(vm: *Vm, o: *Object, key: PropKey) Error!?Own {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.getOwnPropertyDescriptor) orelse return props.getOwn(vm, p.target, key);
    const r = try calls.call(vm, t, p.handler.value(), &.{ p.target.value(), try str.keyToValue(vm, key) });
    const target_own = try props.getOwn(vm, p.target, key);
    if (r.isUndefined()) {
        if (target_own) |own| {
            if (!own.flags.configurable or !try props.isExtensible(vm, p.target)) {
                return vm.throwError(.TypeError, "'getOwnPropertyDescriptor' on proxy: cannot hide this property");
            }
        }
        return null;
    }
    if (!r.isObject()) return vm.throwError(.TypeError, "'getOwnPropertyDescriptor' on proxy: trap returned neither object nor undefined");
    const c = complete(try b_object.toPropertyDescriptor(vm, r));
    if (!c.flags.configurable and (target_own == null or target_own.?.flags.configurable)) {
        return vm.throwError(.TypeError, "'getOwnPropertyDescriptor' on proxy: cannot report a non-configurable property that isn't one on the target");
    }
    if (target_own == null and !try props.isExtensible(vm, p.target)) {
        return vm.throwError(.TypeError, "'getOwnPropertyDescriptor' on proxy: cannot report a new property on a non-extensible target");
    }
    return c;
}

pub fn defineOwn(vm: *Vm, o: *Object, key: PropKey, d: Desc) Error!bool {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.defineProperty) orelse return props.defineOwn(vm, p.target, key, d);
    const dobj = try objmod.newPlain(vm);
    const k = &vm.k;
    if (d.value) |v| try props.addProp(vm, dobj, k.value, v, PropFlags.all);
    if (d.writable) |v| try props.addProp(vm, dobj, k.writable, Value.fromBool(v), PropFlags.all);
    if (d.get) |v| try props.addProp(vm, dobj, k.get, v, PropFlags.all);
    if (d.set) |v| try props.addProp(vm, dobj, k.set, v, PropFlags.all);
    if (d.enumerable) |v| try props.addProp(vm, dobj, k.enumerable, Value.fromBool(v), PropFlags.all);
    if (d.configurable) |v| try props.addProp(vm, dobj, k.configurable, Value.fromBool(v), PropFlags.all);
    const r = try calls.call(vm, t, p.handler.value(), &.{ p.target.value(), try str.keyToValue(vm, key), dobj.value() });
    if (!ops.truthy(r)) return false;
    const target_own = try props.getOwn(vm, p.target, key);
    if (target_own == null) {
        if (!try props.isExtensible(vm, p.target)) return vm.throwError(.TypeError, "'defineProperty' on proxy: cannot add a property to a non-extensible target");
        if (d.configurable == false) return vm.throwError(.TypeError, "'defineProperty' on proxy: cannot define a non-configurable property that isn't one on the target");
    } else if (d.configurable == false and target_own.?.flags.configurable) {
        return vm.throwError(.TypeError, "'defineProperty' on proxy: cannot define a non-configurable property that isn't one on the target");
    }
    return true;
}

/// The caller frees the slice with vm.gpa.
pub fn ownKeys(vm: *Vm, o: *Object) Error![]PropKey {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.ownKeys) orelse return props.ownKeys(vm, p.target);
    const r = try calls.call(vm, t, p.handler.value(), &.{p.target.value()});
    if (!r.isObject()) return vm.throwError(.TypeError, "CreateListFromArrayLike called on non-object");
    const list = try b_function.listFromArrayLike(vm, r);
    defer vm.gpa.free(list);
    const out = try vm.gpa.alloc(PropKey, list.len);
    errdefer vm.gpa.free(out);
    for (list, out, 0..) |v, *k, i| {
        if (!v.isString() and !v.isSymbol()) return vm.throwError(.TypeError, "ownKeys trap result must hold strings and symbols");
        k.* = try conv.toPropKey(vm, v);
        for (out[0..i]) |prev| {
            if (prev.eql(k.*)) return vm.throwError(.TypeError, "ownKeys trap result must not contain duplicates");
        }
    }
    // Non-configurable target keys must be reported; a non-extensible target's keys exactly.
    const target_keys = try props.ownKeys(vm, p.target);
    defer vm.gpa.free(target_keys);
    const extensible = try props.isExtensible(vm, p.target);
    for (target_keys) |tk| {
        const own = try props.getOwn(vm, p.target, tk) orelse continue;
        if (own.flags.configurable and extensible) continue;
        var found = false;
        for (out) |k| {
            if (k.eql(tk)) found = true;
        }
        if (!found) return vm.throwError(.TypeError, "ownKeys trap result must include the non-configurable target keys");
    }
    return out;
}

pub fn getProto(vm: *Vm, o: *Object) Error!?*Object {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.getPrototypeOf) orelse return props.getProto(vm, p.target);
    const r = try calls.call(vm, t, p.handler.value(), &.{p.target.value()});
    if (!r.isObject() and !r.isNull()) return vm.throwError(.TypeError, "'getPrototypeOf' on proxy: trap returned neither object nor null");
    const res: ?*Object = if (r.isObject()) r.asObject() else null;
    if (!try props.isExtensible(vm, p.target)) {
        if (res != try props.getProto(vm, p.target)) return vm.throwError(.TypeError, "'getPrototypeOf' on proxy: must report the prototype of a non-extensible target");
    }
    return res;
}

pub fn setProto(vm: *Vm, o: *Object, proto: ?*Object) Error!bool {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.setPrototypeOf) orelse return props.setProto(vm, p.target, proto);
    const pv = if (proto) |x| x.value() else Value.null;
    const r = ops.truthy(try calls.call(vm, t, p.handler.value(), &.{ p.target.value(), pv }));
    if (r and !try props.isExtensible(vm, p.target) and proto != try props.getProto(vm, p.target)) {
        return vm.throwError(.TypeError, "'setPrototypeOf' on proxy: cannot change a non-extensible target's prototype");
    }
    return r;
}

pub fn isExtensible(vm: *Vm, o: *Object) Error!bool {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.isExtensible) orelse return props.isExtensible(vm, p.target);
    const r = ops.truthy(try calls.call(vm, t, p.handler.value(), &.{p.target.value()}));
    if (r != try props.isExtensible(vm, p.target)) return vm.throwError(.TypeError, "'isExtensible' on proxy: trap result must match the target");
    return r;
}

pub fn preventExtensions(vm: *Vm, o: *Object) Error!bool {
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.preventExtensions) orelse return props.preventExtensions(vm, p.target);
    const r = ops.truthy(try calls.call(vm, t, p.handler.value(), &.{p.target.value()}));
    if (r and try props.isExtensible(vm, p.target)) return vm.throwError(.TypeError, "'preventExtensions' on proxy: target is still extensible");
    return r;
}

pub fn callTrap(vm: *Vm, o: *Object, this: Value, args: []const Value) Error!Value {
    const d = o.payload.proxy;
    if (d.handler != null and d.remote_peer != 0) {
        if (vm.remote_call) |rc| if (try rc(vm, d.remote_peer, d.remote_id, this, args)) |v| return v;
    }
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.apply) orelse return calls.call(vm, p.target.value(), this, args);
    const arr = try objmod.newArray(vm, args);
    return calls.call(vm, t, p.handler.value(), &.{ p.target.value(), this, arr.value() });
}

pub fn constructTrap(vm: *Vm, o: *Object, args: []const Value, new_target: Value) Error!Value {
    const d = o.payload.proxy;
    if (d.handler != null and d.remote_peer != 0) {
        if (vm.remote_construct) |rc| if (try rc(vm, d.remote_peer, d.remote_id, args)) |v| return v;
    }
    const p = try parts(vm, o);
    const t = try trapKey(vm, p.handler, vm.k.construct) orelse {
        const nt = if (new_target.isObject() and new_target.asObject() == o) p.target.value() else new_target;
        return calls.construct(vm, p.target.value(), args, nt);
    };
    const arr = try objmod.newArray(vm, args);
    const r = try calls.call(vm, t, p.handler.value(), &.{ p.target.value(), arr.value(), new_target });
    if (!r.isObject()) return vm.throwError(.TypeError, "'construct' on proxy: trap returned non-object");
    return r;
}

fn makeProxy(vm: *Vm, tv: Value, hv: Value) Error!*Object {
    if (!tv.isObject() or !hv.isObject()) return vm.throwError(.TypeError, "Cannot create proxy with a non-object as target or handler");
    const data = try vm.heap.allocAux(objmod.ProxyData);
    data.* = .{ .target = tv.asObject(), .handler = hv.asObject() };
    const o = try objmod.createExotic(vm, null, .proxy);
    o.payload = .{ .proxy = data };
    o.flags.callable = tv.asObject().flags.callable;
    o.flags.constructor = tv.asObject().flags.constructor;
    return o;
}

fn proxyCtor(vm: *Vm, _: Value, args: []const Value) Error!Value {
    if (vm.new_target.isUndefined()) return vm.throwError(.TypeError, "Constructor Proxy requires 'new'");
    return (try makeProxy(vm, u.arg(args, 0), u.arg(args, 1))).value();
}

fn revokeFn(vm: *Vm, _: Value, _: []const Value) Error!Value {
    const c = vm.capture(0);
    if (c.isObject()) {
        const d = c.asObject().payload.proxy;
        d.target = null;
        d.handler = null;
        vm.callee.?.payload.native.captures[0] = Value.null;
    }
    return Value.undefined;
}

fn revocable(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const p = try makeProxy(vm, u.arg(args, 0), u.arg(args, 1));
    const out = try objmod.newPlain(vm);
    try props.addProp(vm, out, vm.k.proxy, p.value(), PropFlags.all);
    const r = try api.newNativeClosure(vm, "", 0, revokeFn, &.{p.value()});
    try props.addProp(vm, out, vm.k.revoke, r, PropFlags.all);
    return out.value();
}

const b_reflect = @import("b_reflect.zig");
pub const rGet = b_reflect.rGet;
pub const rSet = b_reflect.rSet;

pub fn init(vm: *Vm) Error!void {
    const c = try api.newNative(vm, "Proxy", 2, proxyCtor);
    c.flags.constructor = true;
    try u.data(vm, vm.global_obj, "Proxy", c.value());
    try u.method(vm, c, "revocable", 2, revocable);
    try b_reflect.init(vm);
}
