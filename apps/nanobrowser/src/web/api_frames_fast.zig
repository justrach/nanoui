//! Same-origin cross-VM proxy fast paths (`[[Get]]`, `[[Set]]`, `[[Call]]`,
//! `[[Construct]]`) bypassing JS `Proxy` traps in `prelude_frames.js`.
const std = @import("std");
const js = @import("../js/js.zig");
const bind = @import("bind.zig");
const web = @import("web.zig");
const frames = @import("../frames.zig");
const api_frames = @import("api_frames.zig");
const Value = js.Value;
const Vm = js.Vm;
const Error = js.Error;
const World = bind.World;

fn translateRemoteErr(o: *World, me: *World, e: Error) Error {
    switch (e) {
        error.Thrown => {
            const text = o.vm.exceptionString();
            const copy = try me.vm.newString(text);
            o.vm.exception = Value.undefined;
            return me.vm.throwError(.Error, try me.vm.toStringSlice(copy));
        },
        else => return e,
    }
}

/// Direct cross-VM `[[Get]]` fast path for same-origin remote proxies, skipping
/// JS trap invocation and `JSString` allocations on numeric indices.
pub fn fastRemoteGet(vm: *Vm, peer: u32, id: u32, key: js.PropKey, callable: bool) Error!?Value {
    if (key.isSymbol()) return null;
    const me = bind.world(vm);
    const owner = api_frames.lookupPeer(peer) orelse {
        return if (id != 0 and !callable) Value.undefined else null;
    };
    if (owner.dead) return if (id != 0 and !callable) Value.undefined else null;
    if (!frames.sameOrigin(me.page, owner)) return null;
    if (id == api_frames.window_export) {
        if (!key.isAtom()) return null;
        const kname = try key.atom().flat(vm);
        if (std.mem.eql(u8, kname, "postMessage")) return null;
    }
    const key_name = if (key.isAtom()) try key.atom().flat(vm) else "";
    const o = web.ensureWorld(owner) orelse return Value.undefined;
    if (id > o.exports.items.len) return Value.undefined;
    const object = if (id == api_frames.window_export) o.vm.global().value() else o.exports.items[id - 1];
    if (!object.isObject()) return Value.undefined;
    const was = o.caller;
    o.caller = me.page;
    o.enter();
    defer o.leaveRemote(was);
    const out = (if (key.isIndex())
        object.asObject().getIdx(o.vm, key.index())
    else if (key.isAtom())
        object.asObject().get(o.vm, key_name)
    else
        unreachable) catch |e| return translateRemoteErr(o, me, e);
    if (id == api_frames.window_export and out.isCallable()) {
        // Defer first callable window read to the JS trap so `localOf` is populated for orphan frames.
        const exp_id = o.export_ids.get(out.asObject()) orelse return null;
        const remote_key = (@as(u64, api_frames.idOf(owner)) << 32) | exp_id;
        if (me.import_by_remote.get(remote_key)) |cached| return cached.value();
        return null;
    }
    return try api_frames.carry(o, me, out);
}

/// Direct cross-VM `[[Set]]` fast path for same-origin non-window remote proxies.
pub fn fastRemoteSet(vm: *Vm, peer: u32, id: u32, key: js.PropKey, val: Value) Error!?bool {
    if (id == api_frames.window_export or key.isSymbol()) return null;
    const me = bind.world(vm);
    const owner = api_frames.lookupPeer(peer) orelse return true;
    if (owner.dead) return true;
    if (!frames.sameOrigin(me.page, owner)) return null;
    const key_name = if (key.isAtom()) try key.atom().flat(vm) else "";
    const o = web.ensureWorld(owner) orelse return true;
    if (id > o.exports.items.len) return true;
    const object = o.exports.items[id - 1];
    if (!object.isObject()) return true;
    const was = o.caller;
    o.caller = me.page;
    o.enter();
    defer o.leaveRemote(was);
    const carried = api_frames.carry(me, o, val) catch |e| return translateRemoteErr(o, me, e);
    if (key.isIndex()) {
        object.asObject().setIdx(o.vm, key.index(), carried) catch |e| return translateRemoteErr(o, me, e);
    } else if (key.isAtom()) {
        object.asObject().set(o.vm, key_name, carried) catch |e| return translateRemoteErr(o, me, e);
    } else return null;
    return true;
}

/// Direct cross-VM `[[Call]]` fast path bypassing proxy argument array creation.
pub fn fastRemoteCall(vm: *Vm, peer: u32, id: u32, this: Value, args: []const Value) Error!?Value {
    if (id == api_frames.window_export or args.len > 16) return null;
    const me = bind.world(vm);
    const owner = api_frames.lookupPeer(peer) orelse return null;
    if (owner.dead or !frames.sameOrigin(me.page, owner)) return null;
    const o = web.ensureWorld(owner) orelse return null;
    if (id > o.exports.items.len) return Value.undefined;
    const object = o.exports.items[id - 1];
    if (!object.isCallable()) return null;
    const was = o.caller;
    o.caller = me.page;
    o.enter();
    defer o.leaveRemote(was);
    const this_carried = api_frames.carry(me, o, this) catch |e| return translateRemoteErr(o, me, e);
    var stack_argv: [16]Value = undefined;
    for (args, 0..) |a, idx| {
        stack_argv[idx] = api_frames.carry(me, o, a) catch |e| return translateRemoteErr(o, me, e);
    }
    const out = o.vm.call(object, this_carried, stack_argv[0..args.len]) catch |e| return translateRemoteErr(o, me, e);
    return try api_frames.carry(o, me, out);
}

/// Direct cross-VM `[[Construct]]` fast path bypassing JS args array and `construct` trap.
pub fn fastRemoteConstruct(vm: *Vm, peer: u32, id: u32, args: []const Value) Error!?Value {
    if (id == api_frames.window_export or args.len > 16) return null;
    const me = bind.world(vm);
    const owner = api_frames.lookupPeer(peer) orelse return null;
    if (owner.dead or !frames.sameOrigin(me.page, owner)) return null;
    const o = web.ensureWorld(owner) orelse return null;
    if (id > o.exports.items.len) return null;
    const object = o.exports.items[id - 1];
    if (!object.isConstructor()) return null;
    const was = o.caller;
    o.caller = me.page;
    o.enter();
    defer o.leaveRemote(was);
    var stack_argv: [16]Value = undefined;
    for (args, 0..) |a, idx| {
        stack_argv[idx] = api_frames.carry(me, o, a) catch |e| return translateRemoteErr(o, me, e);
    }
    const out = o.vm.construct(object, stack_argv[0..args.len]) catch |e| return translateRemoteErr(o, me, e);
    const res = try api_frames.carry(o, me, out);
    return if (res.isObject()) res else (try me.vm.newObject()).value();
}
