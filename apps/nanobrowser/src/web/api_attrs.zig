//! Element `dataset` (`DOMStringMap`) and `attributes` (`NamedNodeMap`) host views.
const std = @import("std");
const js = @import("../js/js.zig");
const dom = @import("../dom.zig");
const bind = @import("bind.zig");
const mutate = @import("mutate.zig");
const world_mod = @import("world.zig");
const Node = dom.Node;
const Value = js.Value;
const Vm = js.Vm;
const Error = js.Error;
const World = bind.World;

fn hostNode(o: *js.Object) *Node {
    return @ptrCast(@alignCast(o.host));
}

fn dataAttrName(w: *World, name: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const a = w.page.arena();
    try out.appendSlice(a, "data-");
    for (name) |c| {
        if (c >= 'A' and c <= 'Z') {
            try out.append(a, '-');
            try out.append(a, c + 32);
        } else try out.append(a, c);
    }
    return out.items;
}

fn dataGet(vm: *Vm, o: *js.Object, name: []const u8) Error!?Value {
    const n = hostNode(o);
    var buf: [128]u8 = undefined;
    const key = dataKey(&buf, name) orelse return null;
    const v = n.attr(key) orelse return null;
    return try vm.newString(v);
}

/// `fooBar` as `data-foo-bar` without allocating, when short enough.
fn dataKey(buf: []u8, name: []const u8) ?[]const u8 {
    var i: usize = 5;
    if (name.len * 2 + 5 > buf.len) return null;
    @memcpy(buf[0..5], "data-");
    for (name) |c| {
        if (c >= 'A' and c <= 'Z') {
            buf[i] = '-';
            buf[i + 1] = c + 32;
            i += 2;
        } else {
            buf[i] = c;
            i += 1;
        }
    }
    return buf[0..i];
}

fn dataSet(vm: *Vm, o: *js.Object, name: []const u8, v: Value) Error!bool {
    const w = bind.world(vm);
    try mutate.setAttr(w, hostNode(o), try dataAttrName(w, name), try vm.toStringSlice(v));
    return true;
}

fn dataDelete(vm: *Vm, o: *js.Object, name: []const u8) Error!bool {
    const w = bind.world(vm);
    try mutate.removeAttr(w, hostNode(o), try dataAttrName(w, name));
    return true;
}

fn dataNames(vm: *Vm, o: *js.Object, out: *std.ArrayList(Value)) Error!void {
    const n = hostNode(o);
    for (n.attrs.items) |a| {
        if (!std.mem.startsWith(u8, a.name, "data-")) continue;
        var buf: [128]u8 = undefined;
        var i: usize = 0;
        var up = false;
        for (a.name[5..]) |c| {
            if (i >= buf.len) break;
            if (c == '-') {
                up = true;
                continue;
            }
            buf[i] = if (up) std.ascii.toUpper(c) else c;
            up = false;
            i += 1;
        }
        try out.append(vm.gpa, try vm.newString(buf[0..i]));
    }
}

const data_hooks = js.HostHooks{
    .get_named = dataGet,
    .set_named = dataSet,
    .delete_named = dataDelete,
    .own_names = dataNames,
};

pub fn dataset(w: *World, n: *Node) Error!Value {
    const key = world_mod.CacheKey{ .node = n, .kind = .dataset };
    if (w.cached.get(key)) |o| return o.value();
    const o = try w.vm.newExoticObject(w.extra.dom_string_map, 1, n, &data_hooks);
    try w.cached.put(w.gpa, key, o);
    return o.value();
}

// NamedNodeMap: `attributes`, its items made by the prelude's `Attr`.

fn attrsIndex(vm: *Vm, o: *js.Object, i: u32) Error!?Value {
    const n = hostNode(o);
    if (i >= n.attrs.items.len) return null;
    const w = bind.world(vm);
    const args = [_]Value{ try bind.wrap(vm, n), try vm.newString(n.attrs.items[i].name) };
    return try vm.call(w.h.makeAttr, Value.undefined, &args);
}

fn attrsLength(_: *Vm, o: *js.Object) Error!u32 {
    return @intCast(hostNode(o).attrs.items.len);
}

fn attrsNamed(vm: *Vm, o: *js.Object, name: []const u8) Error!?Value {
    if (reservedAttrs(name)) return null;
    const n = hostNode(o);
    if (!n.hasAttr(name)) return null;
    const args = [_]Value{ try bind.wrap(vm, n), try vm.newString(name) };
    return try vm.call(bind.world(vm).h.makeAttr, Value.undefined, &args);
}

fn reservedAttrs(name: []const u8) bool {
    const list = [_][]const u8{
        "length",
        "item",
        "getNamedItem",
        "setNamedItem",
        "removeNamedItem",
        "getNamedItemNS",
        "setNamedItemNS",
        "removeNamedItemNS",
        "constructor",
    };
    for (list) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

const attrs_hooks = js.HostHooks{
    .get_index = attrsIndex,
    .length_index = attrsLength,
    .get_named = attrsNamed,
    .length_shadows_named = true,
    .is_proto_only_name = reservedAttrs,
};

pub fn attributes(w: *World, n: *Node) Error!Value {
    const key = world_mod.CacheKey{ .node = n, .kind = .attributes };
    if (w.cached.get(key)) |o| return o.value();
    const o = try w.vm.newExoticObject(w.extra.named_node_map, 1, n, &attrs_hooks);
    try w.cached.put(w.gpa, key, o);
    return o.value();
}
