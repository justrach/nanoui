const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const val_mod = @import("value.zig");
const Value = val_mod.Value;
const objmod = @import("object.zig");
const Object = objmod.Object;
const PropFlags = @import("shape.zig").PropFlags;
const conv = @import("conv.zig");
const props = @import("props.zig");

/// `Object.assign(target, ...sources)` with shape-cache and non-dict fast paths.
pub fn assign(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const t = try conv.toObject(vm, if (args.len > 0) args[0] else Value.undefined);
    if (args.len <= 1) return t.value();
    for (args[1..]) |src| {
        if (src.isNullish()) continue;
        if (src.isObject()) {
            const from = src.asObject();
            if (try assignObjectFast(vm, t, from)) continue;
        }
        const from = try conv.toObject(vm, src);
        const keys = try props.ownKeys(vm, from);
        defer vm.gpa.free(keys);
        for (keys) |k| {
            const own = try props.getOwn(vm, from, k) orelse continue;
            if (!own.flags.enumerable) continue;
            try props.put(vm, t, k, try props.get(vm, from, k));
        }
    }
    return t.value();
}

fn assignObjectFast(vm: *Vm, t: *Object, from: *Object) Error!bool {
    if (from == t or from.flags.exotic or from.flags.lazy_fn or from.elems_len != 0 or from.flags.has_sparse or from.class != .object) return false;
    if (t.flags.exotic or t.flags.lazy_fn or t.flags.is_proto or !t.flags.extensible or t.elems_len != 0 or t.flags.has_sparse or t.class != .object) return false;
    if (t.shape.proto != null and !(t.shape.proto == vm.protos.object and !vm.protos.object.flags.proto_dirty)) return false;

    const src_sh = from.shape;
    if (src_sh.is_dict or t.shape.is_dict) return false;

    if (src_sh.all_plain_str and t.shape.all_plain_str) {
        if (t.shape == vm.object_root and from.shape.proto == vm.protos.object) {
            const n = src_sh.count;
            if (n > t.slot_cap) try objmod.growSlots(vm, t, n);
            @memcpy(t.slots[0..n], from.slots[0..n]);
            t.shape = src_sh;
            return true;
        }
        const src_count = src_sh.count;
        if (src_count == 0) return true;
        const dst_sh = t.shape;
        const dst_base = dst_sh.count;
        const ci = ((@intFromPtr(dst_sh) >> 4) ^ (@intFromPtr(src_sh) >> 3)) & 7;
        const ce = &vm.assign_cache[ci];
        if (ce.dst_shape == dst_sh and ce.src_shape == src_sh) {
            const need = ce.dst_base + ce.src_count;
            if (need > t.slot_cap) try objmod.growSlots(vm, t, need);
            @memcpy(t.slots[ce.dst_base..need], from.slots[0..ce.src_count]);
            t.shape = ce.out_shape.?;
            return true;
        }
        if (dst_base + src_count > t.slot_cap) try objmod.growSlots(vm, t, dst_base + src_count);
        var all_disjoint = true;
        for (src_sh.entries(), 0..) |e, slot| {
            if (t.shape.find(e.key)) |tslot| {
                all_disjoint = false;
                t.slots[tslot] = from.slots[slot];
            } else {
                try props.addProp(vm, t, e.key, from.slots[slot], PropFlags.all);
            }
        }
        if (all_disjoint and !t.shape.is_dict and t.shape.count == dst_base + src_count and !(t.flags.is_proto or t == vm.global_obj or t == vm.global_lex)) {
            ce.* = .{ .dst_shape = dst_sh, .src_shape = src_sh, .out_shape = t.shape, .dst_base = dst_base, .src_count = src_count };
        }
        return true;
    }

    // Expanded fast path: handles sources with non-enumerable props, non-default
    // configurable/writable flags, or symbol keys without allocating a `keys` slice.
    const entries = src_sh.entries();
    var enum_cnt: u32 = 0;
    var has_symbol = false;
    for (entries) |e| {
        if (!e.flags.enumerable) continue;
        if (e.flags.accessor or e.key.isIndex()) return false;
        if (t.shape.count > 0) {
            if (t.shape.find(e.key)) |tslot| {
                const tf = t.shape.entries()[tslot].flags;
                if (tf.accessor or !tf.writable) return false;
            }
        }
        if (e.key.isSymbol()) has_symbol = true;
        enum_cnt += 1;
    }
    if (enum_cnt == 0) return true;
    if (t.shape.count + enum_cnt > t.slot_cap) try objmod.growSlots(vm, t, t.shape.count + enum_cnt);
    for (entries, 0..) |e, slot| {
        if (!e.flags.enumerable or e.key.isSymbol()) continue;
        if (t.shape.find(e.key)) |tslot| {
            t.slots[tslot] = from.slots[slot];
        } else {
            try props.addProp(vm, t, e.key, from.slots[slot], PropFlags.all);
        }
    }
    if (has_symbol) {
        for (entries, 0..) |e, slot| {
            if (!e.flags.enumerable or !e.key.isSymbol()) continue;
            if (t.shape.find(e.key)) |tslot| {
                t.slots[tslot] = from.slots[slot];
            } else {
                try props.addProp(vm, t, e.key, from.slots[slot], PropFlags.all);
            }
        }
    }
    return true;
}
