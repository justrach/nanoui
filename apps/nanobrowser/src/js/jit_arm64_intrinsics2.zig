//! Extended ARM64 inline intrinsics for DOM/collection getters (`dom_is_connected`,
//! `dom_last_elem_child`, `dom_id`, `dom_class_name`, `dom_child_nodes`, `dom_children`,
//! `dom_tag_name`, `dom_node_value`, `dom_char_data`, `dom_text_content`,
//! `dom_input_value`, `dom_input_checked`, `map_size`, `set_size`) and DOM/`$`/Map/Set calls.

const std = @import("std");
const objmod = @import("object.zig");
const Intrinsic = objmod.Intrinsic;
const Frame = @import("frame.zig").Frame;
const enc = @import("jit_arm64_enc.zig");
const Emitter = enc.Emitter;
const dom = @import("../dom.zig");
const jit_calls_dom = @import("jit_calls_dom.zig");
const jit_calls_dom2 = @import("jit_calls_dom2.zig");
const jit_calls_dom3 = @import("jit_calls_dom3.zig");
const b_coll = @import("b_collections.zig");

comptime {
    std.debug.assert(@offsetOf(Frame, "pc") % 8 == 0);
    std.debug.assert(@offsetOf(b_coll.MapData, "live") % 4 == 0);
}

inline fn patch19(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= (@as(u32, @intCast(target - br)) & 0x7FFFF) << 5;
}

inline fn patch26(e: *Emitter, br: u32, target: u32) void {
    e.buf[br] |= @as(u32, @intCast(target - br)) & 0x03FF_FFFF;
}

/// Compact O(1) ARM64 branch-table dispatcher for `Intrinsic` IDs.
pub const JumpTable = struct {
    table_start: u32,
    slots: [max_intr]u32 = @splat(0),

    const max_intr: usize = blk: {
        var m: usize = 0;
        for (@typeInfo(Intrinsic).@"enum".field_values) |v| {
            if (v > m) m = v;
        }
        break :blk m + 1;
    };

    const external_slot = std.math.maxInt(u32);

    pub fn emit(e: *Emitter, idx_reg: u5, tmp_reg: u5, oob: anytype) JumpTable {
        e.cmpImm64(idx_reg, @intCast(max_intr));
        oob.cond(e, .hs);
        const adr_pos = e.len;
        e.adrWords(tmp_reg, 3);
        e.addRegLsl64(tmp_reg, tmp_reg, idx_reg, 2);
        e.br(tmp_reg);
        const table_start = e.len;
        std.debug.assert(table_start - adr_pos == 3);
        for (0..max_intr) |_| e.bImm(0);
        return .{ .table_start = table_start };
    }

    pub fn bind(self: *JumpTable, intr: Intrinsic, target: u32) void {
        self.slots[@intCast(@backingInt(intr))] = target;
    }

    pub fn slot(self: *JumpTable, intr: Intrinsic) u32 {
        const idx: usize = @intCast(@backingInt(intr));
        self.slots[idx] = external_slot;
        return self.table_start + @as(u32, @intCast(idx));
    }

    pub fn finish(self: *const JumpTable, e: *Emitter, default_target: u32) void {
        for (self.slots, 0..) |target, i| {
            if (target == external_slot) continue;
            const br = self.table_start + @as(u32, @intCast(i));
            const dst = if (target != 0) target else default_target;
            std.debug.assert(dst > br);
            patch26(e, br, dst);
        }
    }
};

/// Continues `emitGetterIntrinsics` before falling back to `jitCallNativeGetter`.
/// Entry: `x7` = getter, `x8` = `*dom.Node` (non-shadow), `x9` = `Intrinsic`, `x3` = `pc_addr`.
pub fn emitGetterIntrinsics2(e: *Emitter, jt: *JumpTable, falls: anytype, nulls: anytype, wraps: anytype) void {
    const cases = [_]Intrinsic{
        .dom_is_connected,
        .dom_last_elem_child,
        .dom_id,
        .dom_class_name,
        .dom_child_nodes,
        .dom_children,
        .dom_tag_name,
        .dom_node_value,
        .dom_char_data,
        .dom_text_content,
        .dom_input_value,
        .dom_input_checked,
    };

    // 0: Node.isConnected
    jt.bind(cases[0], e.len);
    e.mov64(10, 8);
    const conn_loop = e.len;
    const b_conn_false = e.len;
    e.cbz64(10, 0);
    e.ldrbImm(11, 10, @intCast(@offsetOf(dom.Node, "kind")));
    const b_conn_true = e.len;
    e.cbz32(11, 0);
    e.ldrImm64(10, 10, @intCast(@offsetOf(dom.Node, "parent") / 8));
    e.bImm(@as(i32, @intCast(conn_loop)) - @as(i32, @intCast(e.len)));

    patch19(e, b_conn_false, e.len);
    e.mov64(0, 26);
    e.movz(1, 0, 0);
    e.ret();

    patch19(e, b_conn_true, e.len);
    e.addImm64(0, 26, 1);
    e.movz(1, 0, 0);
    e.ret();

    // 1: ParentNode.lastElementChild
    jt.bind(cases[1], e.len);
    e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(11, @backingInt(dom.Kind.element));
    falls.cond(e, .hi);
    e.ldrImm64(10, 8, @intCast(@offsetOf(dom.Node, "last_child") / 8));
    const elem_loop = e.len;
    nulls.cbz64(e, 10);
    e.ldrbImm(11, 10, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(11, @backingInt(dom.Kind.element));
    wraps.cond(e, .eq);
    e.ldrImm64(10, 10, @intCast(@offsetOf(dom.Node, "prev") / 8));
    e.bImm(@as(i32, @intCast(elem_loop)) - @as(i32, @intCast(e.len)));

    // 4..5: childNodes / children cached wrapper pointers
    inline for (.{ @offsetOf(dom.Node, "js_child_nodes"), @offsetOf(dom.Node, "js_children") }, 4..) |field_off, idx| {
        jt.bind(cases[idx], e.len);
        e.ldrImm64(10, 8, @intCast(field_off / 8));
        falls.cbz64(e, 10);
        e.orrReg64(0, 10, 27);
        e.movz(1, 0, 0);
        e.ret();
    }

    var tails: [8]u32 = undefined;
    var tails_len: usize = 0;

    // 2..3: Element.id / Element.className, 6: Element.tagName
    inline for (.{
        .{ 2, @intFromPtr(&jit_calls_dom.jitDomId) },
        .{ 3, @intFromPtr(&jit_calls_dom.jitDomClassName) },
        .{ 6, @intFromPtr(&jit_calls_dom3.jitDomTagName) },
    }) |spec| {
        jt.bind(cases[spec[0]], e.len);
        e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
        e.cmpImm64(11, @backingInt(dom.Kind.element));
        falls.cond(e, .ne);
        e.movImm64(9, spec[1]);
        tails[tails_len] = e.len;
        tails_len += 1;
        e.bImm(0);
    }

    // 7: Node.nodeValue
    jt.bind(cases[7], e.len);
    e.ldrbImm(11, 8, @intCast(@offsetOf(dom.Node, "kind")));
    e.cmpImm64(11, @backingInt(dom.Kind.text));
    const b_nv_text = e.len;
    e.bCond(.eq, 0);
    e.cmpImm64(11, @backingInt(dom.Kind.comment));
    nulls.cond(e, .ne);
    patch19(e, b_nv_text, e.len);
    e.movImm64(9, @intFromPtr(&jit_calls_dom3.jitDomNodeData));
    tails[tails_len] = e.len;
    tails_len += 1;
    e.bImm(0);

    // 8..11: CharacterData.data, Node.textContent, HTMLInputElement.value, HTMLInputElement.checked
    const node_helpers = [_]struct { idx: usize, addr: usize }{
        .{ .idx = 8, .addr = @intFromPtr(&jit_calls_dom3.jitDomNodeData) },
        .{ .idx = 9, .addr = @intFromPtr(&jit_calls_dom3.jitDomTextContent) },
        .{ .idx = 10, .addr = @intFromPtr(&jit_calls_dom3.jitDomInputValue) },
        .{ .idx = 11, .addr = @intFromPtr(&jit_calls_dom3.jitDomInputChecked) },
    };
    for (node_helpers, 0..) |nh, i| {
        jt.bind(cases[nh.idx], e.len);
        e.movImm64(9, nh.addr);
        if (i + 1 < node_helpers.len) {
            tails[tails_len] = e.len;
            tails_len += 1;
            e.bImm(0);
        }
    }

    const tail_idx = e.len;
    for (tails[0..tails_len]) |j| patch26(e, j, tail_idx);
    e.mov64(0, 19);
    e.mov64(1, 20);
    e.mov64(2, 22);
    e.mov64(4, 8);
    e.br(9);
}

/// Emits non-Node getter intrinsics (`Map.size`, `Set.size`) when `x10` is an object without `tag_node`.
pub fn emitNonNodeGetters(e: *Emitter, falls: anytype) void {
    const live_off = @offsetOf(b_coll.MapData, "live") / 4;
    e.ldrbImm(11, 10, @intCast(@offsetOf(objmod.Object, "class")));
    e.cmpImm64(9, @backingInt(Intrinsic.map_size));
    const b_not_map = e.len;
    e.bCond(.ne, 0);
    e.cmpImm64(11, @backingInt(objmod.Class.map));
    falls.cond(e, .ne);
    const hit = e.len;
    e.ldrImm64(12, 10, @intCast(@offsetOf(objmod.Object, "payload") / 8));
    e.ldrImm32(11, 12, @intCast(live_off));
    e.orrReg64(0, 11, 25);
    e.movz(1, 0, 0);
    e.ret();

    patch19(e, b_not_map, e.len);
    e.cmpImm64(9, @backingInt(Intrinsic.set_size));
    falls.cond(e, .ne);
    e.cmpImm64(11, @backingInt(objmod.Class.set));
    falls.cond(e, .ne);
    e.bImm(@as(i32, @intCast(hit)) - @as(i32, @intCast(e.len)));
}

/// Continues `emitCallIntrinsics` before falling back to `normal_native`.
/// Preserves `x3..x5, x7, x10, x13..x17, x19..x27` if taking `norms`.
pub fn emitCallIntrinsics2(e: *Emitter, jt: *JumpTable) void {
    const Spec = struct { intr: Intrinsic, addr: usize };
    const specs = [_]Spec{
        .{ .intr = .reflect_get, .addr = @intFromPtr(&jit_calls_dom.jitReflectGet) },
        .{ .intr = .reflect_set, .addr = @intFromPtr(&jit_calls_dom.jitReflectSet) },
        .{ .intr = .dom_get_attribute, .addr = @intFromPtr(&jit_calls_dom.jitDomGetAttr) },
        .{ .intr = .dom_has_attribute, .addr = @intFromPtr(&jit_calls_dom.jitDomHasAttr) },
        .{ .intr = .dom_token_contains, .addr = @intFromPtr(&jit_calls_dom.jitDomTokenContains) },
        .{ .intr = .dom_get_element_by_id, .addr = @intFromPtr(&jit_calls_dom.jitDomGetElementById) },
        .{ .intr = .dom_set_attribute, .addr = @intFromPtr(&jit_calls_dom2.jitDomSetAttr) },
        .{ .intr = .dom_remove_attribute, .addr = @intFromPtr(&jit_calls_dom2.jitDomRemoveAttr) },
        .{ .intr = .dom_create_element, .addr = @intFromPtr(&jit_calls_dom2.jitDomCreateElement) },
        .{ .intr = .dom_create_element_ns, .addr = @intFromPtr(&jit_calls_dom2.jitDomCreateElementNS) },
        .{ .intr = .dom_create_text_node, .addr = @intFromPtr(&jit_calls_dom2.jitDomCreateTextNode) },
        .{ .intr = .dom_append_child, .addr = @intFromPtr(&jit_calls_dom2.jitDomAppendChild) },
        .{ .intr = .dom_insert_before, .addr = @intFromPtr(&jit_calls_dom2.jitDomInsertBefore) },
        .{ .intr = .dom_remove_child, .addr = @intFromPtr(&jit_calls_dom2.jitDomRemoveChild) },
        .{ .intr = .obj_has_own_prop, .addr = @intFromPtr(&jit_calls_dom2.jitObjHasOwnProp) },
        .{ .intr = .regexp_test, .addr = @intFromPtr(&jit_calls_dom2.jitRegExpTest) },
        .{ .intr = .dom_token_add, .addr = @intFromPtr(&jit_calls_dom3.jitDomTokenAdd) },
        .{ .intr = .dom_token_remove, .addr = @intFromPtr(&jit_calls_dom3.jitDomTokenRemove) },
        .{ .intr = .dom_token_toggle, .addr = @intFromPtr(&jit_calls_dom3.jitDomTokenToggle) },
        .{ .intr = .dom_query_selector, .addr = @intFromPtr(&jit_calls_dom3.jitDomQuerySelector) },
        .{ .intr = .dom_query_selector_all, .addr = @intFromPtr(&jit_calls_dom3.jitDomQuerySelectorAll) },
        .{ .intr = .dom_matches, .addr = @intFromPtr(&jit_calls_dom3.jitDomMatches) },
        .{ .intr = .dom_closest, .addr = @intFromPtr(&jit_calls_dom3.jitDomClosest) },
        .{ .intr = .dom_replace_child, .addr = @intFromPtr(&jit_calls_dom3.jitDomReplaceChild) },
        .{ .intr = .dom_clone_node, .addr = @intFromPtr(&jit_calls_dom3.jitDomCloneNode) },
        .{ .intr = .dom_contains, .addr = @intFromPtr(&jit_calls_dom3.jitDomContains) },
        .{ .intr = .dom_has_child_nodes, .addr = @intFromPtr(&jit_calls_dom3.jitDomHasChildNodes) },
        .{ .intr = .dom_create_comment, .addr = @intFromPtr(&jit_calls_dom3.jitDomCreateComment) },
        .{ .intr = .dom_create_fragment, .addr = @intFromPtr(&jit_calls_dom3.jitDomCreateFragment) },
        .{ .intr = .int_mark_target, .addr = @intFromPtr(&jit_calls_dom3.jitIntMarkTarget) },
        .{ .intr = .int_push_path, .addr = @intFromPtr(&jit_calls_dom3.jitIntPushPath) },
        .{ .intr = .int_pop_path, .addr = @intFromPtr(&jit_calls_dom3.jitIntPopPath) },
        .{ .intr = .int_is_node, .addr = @intFromPtr(&jit_calls_dom3.jitIntIsNode) },
        .{ .intr = .map_get, .addr = @intFromPtr(&jit_calls_dom3.jitMapGet) },
        .{ .intr = .map_set, .addr = @intFromPtr(&jit_calls_dom3.jitMapSet) },
        .{ .intr = .map_has, .addr = @intFromPtr(&jit_calls_dom3.jitMapHas) },
        .{ .intr = .set_has, .addr = @intFromPtr(&jit_calls_dom3.jitSetHas) },
        .{ .intr = .set_add, .addr = @intFromPtr(&jit_calls_dom3.jitSetAdd) },
        .{ .intr = .dom_get_bounding_client_rect, .addr = @intFromPtr(&jit_calls_dom3.jitDomGetBoundingClientRect) },
    };
    var tail_jumps: [specs.len - 1]u32 = undefined;
    for (specs, 0..) |s, i| {
        jt.bind(s.intr, e.len);
        e.movImm64(9, s.addr);
        if (i + 1 < specs.len) {
            tail_jumps[i] = e.len;
            e.bImm(0);
        }
    }
    const tail_idx = e.len;
    for (tail_jumps) |j| patch26(e, j, tail_idx);
    e.strImm64(3, 20, @intCast(@offsetOf(Frame, "pc") / 8));
    e.mov32(5, 4);
    e.mov64(4, 16);
    e.mov64(3, 13);
    e.mov64(2, 10);
    e.mov64(1, 22);
    e.mov64(0, 19);
    e.br(9);
}
