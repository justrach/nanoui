//! Fast-path inline caches for exotic objects (`module_ns`, `style`, `computed_style`, `proxy`).

const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const value = @import("value.zig");
const Value = value.Value;
const objmod = @import("object.zig");
const Object = objmod.Object;
const bc = @import("bytecode.zig");
const props = @import("props.zig");
const module = @import("module.zig");
const proxy = @import("b_proxy.zig");
const style_api = @import("../web/api_style.zig");

pub inline fn tryFastGet(vm: *Vm, ic: *bc.IC, v: Value, o: *Object) Error!?Value {
    if (o.class == .proxy) return try proxy.get(vm, o, ic.key, v);
    if (o.class == .module_ns and ic.key.isAtom()) {
        if (ic.is_mod_ns and ic.holder == o and ic.shape == null) {
            if (ic.ns_env) |env| {
                const rv = env.slots()[ic.slot];
                if (rv.isHole()) return @import("interp_ic.zig").throwTdzKey(vm, ic.key);
                return rv;
            }
            if (ic.slot == bc.IC.missing_slot) return Value.undefined;
        }
        const t = try module.resolveExportTarget(vm, o, ic.key.atom()) orelse {
            ic.is_mod_ns = true;
            ic.holder = o;
            ic.shape = null;
            ic.holder_shape = null;
            ic.ns_env = null;
            ic.slot = bc.IC.missing_slot;
            ic.fast_own_data = false;
            ic.fast_proto_data = false;
            ic.is_accessor = false;
            ic.is_transition = false;
            return Value.undefined;
        };
        switch (t) {
            .binding => |b| {
                ic.is_mod_ns = true;
                ic.holder = o;
                ic.shape = null;
                ic.holder_shape = null;
                ic.ns_env = b.env;
                ic.slot = b.slot;
                ic.fast_own_data = false;
                ic.fast_proto_data = false;
                ic.is_accessor = false;
                ic.is_transition = false;
                const rv = b.env.slots()[b.slot];
                if (rv.isHole()) return @import("interp_ic.zig").throwTdzKey(vm, ic.key);
                return rv;
            },
            .namespace => |dep| return (try module.namespaceOf(vm, dep)).value(),
        }
    }
    if (o.class == .host_exotic) {
        const h = o.payload.hooks;
        if (ic.key.eql(vm.k.length) and !h.proto_wins_over_named) {
            if (h.length_index) |len_fn| if (h.length_shadows_named or h.get_named == null) {
                return Value.fromUsize(try len_fn(vm, o));
            };
        }
        if (o.host_tag == style_api.tag_style or o.host_tag == style_api.tag_computed) {
            if (!ic.key.isIndex() and ic.key.isAtom() and !ic.key.eql(vm.k.length)) {
                if (ic.css_prop == 0xFFFF) {
                    ic.css_prop = style_api.resolveCssProp(try ic.key.atom().flat(vm)) orelse 0xFFFE;
                }
                if (ic.css_prop < 0xFFFE) {
                    return if (o.host_tag == style_api.tag_style)
                        try style_api.fastStyleGetIdx(vm, o, ic.css_prop)
                    else
                        try style_api.fastComputedGetIdx(vm, o, ic.css_prop);
                }
            }
        }
    }
    return null;
}

pub inline fn tryFastPut(vm: *Vm, ic: *bc.IC, o: *Object, t: Value, v: Value, strict: bool) Error!bool {
    if (o.class == .proxy) {
        if (!try proxy.set(vm, o, ic.key, v, t)) {
            if (strict) return props.throwReadonly(vm, ic.key);
        }
        return true;
    }
    if (o.class == .host_exotic and o.host_tag == style_api.tag_style and !ic.key.isIndex() and ic.key.isAtom() and !ic.key.eql(vm.k.length)) {
        if (ic.css_prop == 0xFFFF) {
            ic.css_prop = style_api.resolveCssProp(try ic.key.atom().flat(vm)) orelse 0xFFFE;
        }
        if (ic.css_prop < 0xFFFE) {
            try style_api.fastStyleSetIdx(vm, o, ic.css_prop, v);
            return true;
        }
    }
    return false;
}
