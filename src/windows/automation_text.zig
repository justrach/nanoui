//! UI Automation `ITextProvider2` (`ITextProvider` and the caret's range)
//! and `ITextRangeProvider` COM implementations for Windows native NanoUI
//! text fields.
const std = @import("std");
const access = @import("../ui/access.zig");
const access_range = @import("../ui/access_range.zig");
const types = @import("../ui/types.zig");
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const core = @import("automation.zig");
const annotations = @import("automation_annotations.zig");

const HR = core.HR;
const ok = core.ok;
const unavailable = core.unavailable;
const disabled = core.disabled;
const no_interface = core.no_interface;
const out_of_memory = core.out_of_memory;
const failed = core.failed;
const invalid_arg = core.invalid_arg;
const Interface = core.Interface;
const Unknown = core.Unknown;

pub const text_iid: w.Guid = .{ .a = 0x3589c92c, .b = 0x63f3, .c = 0x4367, .d = .{ 0x99, 0xbb, 0xad, 0xa6, 0x53, 0xb7, 0x7c, 0xf2 } };
pub const text2_iid: w.Guid = .{ .a = 0x0dc5e6ed, .b = 0x3e16, .c = 0x4bf1, .d = .{ 0x8f, 0x9a, 0xa9, 0x79, 0x87, 0x8b, 0xc1, 0x95 } };
pub const text_range_iid: w.Guid = .{ .a = 0x5347ad7b, .b = 0xc355, .c = 0x46f8, .d = .{ 0xaf, 0xf5, 0x90, 0x90, 0x33, 0x58, 0x2f, 0x63 } };

pub const UiaPoint = extern struct { x: f64 = 0, y: f64 = 0 };

pub const text_vtable = (extern struct {
    unknown: Unknown = .{},
    get_selection: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = textGetSelection,
    get_visible_ranges: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = textGetVisibleRanges,
    range_from_child: *const fn (*Interface, ?*Interface, *?*TextRangeInterface) callconv(.winapi) HR = textRangeFromChild,
    range_from_point: *const fn (*Interface, UiaPoint, *?*TextRangeInterface) callconv(.winapi) HR = textRangeFromPoint,
    get_document_range: *const fn (*Interface, *?*TextRangeInterface) callconv(.winapi) HR = textGetDocumentRange,
    get_supported_selection: *const fn (*Interface, *i32) callconv(.winapi) HR = textSupportedSelection,
    // ITextProvider2's, after ITextProvider's: one table serves both.
    range_from_annotation: *const fn (*Interface, ?*Interface, *?*TextRangeInterface) callconv(.winapi) HR = textRangeFromAnnotation,
    get_caret_range: *const fn (*Interface, *w.BOOL, *?*TextRangeInterface) callconv(.winapi) HR = textGetCaretRange,
}){};

pub const TextRangeInterface = extern struct {
    table: *const anyopaque,
    range: *TextRangeNode,
};

pub const TextRangeVTable = extern struct {
    query: *const fn (*TextRangeInterface, *const w.Guid, *?*TextRangeInterface) callconv(.winapi) HR = trQuery,
    retain: *const fn (*TextRangeInterface) callconv(.winapi) u32 = trRetain,
    release: *const fn (*TextRangeInterface) callconv(.winapi) u32 = trRelease,
    clone: *const fn (*TextRangeInterface, *?*TextRangeInterface) callconv(.winapi) HR = trClone,
    compare: *const fn (*TextRangeInterface, ?*TextRangeInterface, *w.BOOL) callconv(.winapi) HR = trCompare,
    compare_endpoints: *const fn (*TextRangeInterface, i32, ?*TextRangeInterface, i32, *i32) callconv(.winapi) HR = trCompareEndpoints,
    expand_to_enclosing_unit: *const fn (*TextRangeInterface, i32) callconv(.winapi) HR = trExpandToEnclosingUnit,
    find_attribute: *const fn (*TextRangeInterface, i32, core.Variant, w.BOOL, *?*TextRangeInterface) callconv(.winapi) HR = trFindAttribute,
    find_text: *const fn (*TextRangeInterface, ?*anyopaque, w.BOOL, w.BOOL, *?*TextRangeInterface) callconv(.winapi) HR = trFindText,
    get_attribute_value: *const fn (*TextRangeInterface, i32, *core.Variant) callconv(.winapi) HR = trGetAttributeValue,
    get_bounding_rectangles: *const fn (*TextRangeInterface, *?*anyopaque) callconv(.winapi) HR = trGetBoundingRectangles,
    get_enclosing_element: *const fn (*TextRangeInterface, *?*Interface) callconv(.winapi) HR = trGetEnclosingElement,
    get_text: *const fn (*TextRangeInterface, i32, *?*anyopaque) callconv(.winapi) HR = trGetText,
    move: *const fn (*TextRangeInterface, i32, i32, *i32) callconv(.winapi) HR = trMove,
    move_endpoint_by_unit: *const fn (*TextRangeInterface, i32, i32, i32, *i32) callconv(.winapi) HR = trMoveEndpointByUnit,
    move_endpoint_by_range: *const fn (*TextRangeInterface, i32, ?*TextRangeInterface, i32) callconv(.winapi) HR = trMoveEndpointByRange,
    select: *const fn (*TextRangeInterface) callconv(.winapi) HR = trSelect,
    add_to_selection: *const fn (*TextRangeInterface) callconv(.winapi) HR = trNoop,
    remove_from_selection: *const fn (*TextRangeInterface) callconv(.winapi) HR = trNoop,
    scroll_into_view: *const fn (*TextRangeInterface, w.BOOL) callconv(.winapi) HR = trScrollIntoView,
    get_children: *const fn (*TextRangeInterface, *?*anyopaque) callconv(.winapi) HR = trGetChildren,
};
const text_range_vtable: TextRangeVTable = .{};

pub const TextRangeNode = struct {
    refs: std.atomic.Value(u32) = .init(1),
    state: *core.State,
    id: u64,
    start_u16: usize,
    end_u16: usize,
    iface: TextRangeInterface,

    pub fn create(state: *core.State, id: u64, start_u16: usize, end_u16: usize) ?*TextRangeNode {
        const node = core.allocator.create(TextRangeNode) catch return null;
        _ = state.refs.fetchAdd(1, .monotonic);
        node.* = .{
            .state = state,
            .id = id,
            .start_u16 = @min(start_u16, end_u16),
            .end_u16 = @max(start_u16, end_u16),
            .iface = .{ .table = &text_range_vtable, .range = node },
        };
        return node;
    }
};

fn readItem(interface: *Interface, out_surface: *?*core.Surface, items: *core.Snapshot) ?access.Element {
    const n = interface.node;
    const surface = n.state.live() orelse return null;
    if (!items.read(surface)) return null;
    out_surface.* = surface;
    return items.find(n.id);
}

fn readRangeItem(iface: *TextRangeInterface, out_surface: *?*core.Surface, items: *core.Snapshot) ?access.Element {
    const r = iface.range;
    const s = r.state.live() orelse return null;
    if (!items.read(s)) return null;
    out_surface.* = s;
    return items.find(r.id);
}

fn makeSingleRangeArray(state: *core.State, id: u64, start_u16: usize, end_u16: usize, out: *?*anyopaque) HR {
    const arr = w.SafeArrayCreateVector(13, 0, 1) orelse return out_of_memory;
    const range = TextRangeNode.create(state, id, start_u16, end_u16) orelse {
        _ = w.SafeArrayDestroy(arr);
        return out_of_memory;
    };
    defer _ = trRelease(&range.iface);
    const hr = w.SafeArrayPutElement(arr, &@as(i32, 0), &range.iface);
    if (hr < 0) {
        _ = w.SafeArrayDestroy(arr);
        return failed;
    }
    out.* = arr;
    return ok;
}

fn textGetSelection(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    const s = surf.?;
    if (s.ctx.focus == item.id) if (s.ctx.focused_text) |ft| if (ft.id == item.id) {
        if (item.password) return makeSingleRangeArray(n.state, item.id, 0, 0, out);
        const a = model.utf8ToUtf16(ft.text, ft.anchor);
        const b = model.utf8ToUtf16(ft.text, ft.caret);
        return makeSingleRangeArray(n.state, item.id, @min(a, b), @max(a, b), out);
    };
    out.* = w.SafeArrayCreateVector(13, 0, 0) orelse return out_of_memory;
    return ok;
}

fn textGetVisibleRanges(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    const len_u16 = model.utf16Len(model.valueText(item));
    return makeSingleRangeArray(n.state, item.id, 0, len_u16, out);
}

fn textRangeFromChild(interface: *Interface, _: ?*Interface, out: *?*TextRangeInterface) callconv(.winapi) HR {
    return textGetDocumentRange(interface, out);
}

fn textRangeFromPoint(interface: *Interface, _: UiaPoint, out: *?*TextRangeInterface) callconv(.winapi) HR {
    return textGetDocumentRange(interface, out);
}

fn textGetDocumentRange(interface: *Interface, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    const len_u16 = model.utf16Len(model.valueText(item));
    const range = TextRangeNode.create(n.state, item.id, 0, len_u16) orelse return out_of_memory;
    out.* = &range.iface;
    return ok;
}

fn textSupportedSelection(interface: *Interface, out: *i32) callconv(.winapi) HR {
    _ = interface.node.state.live() orelse return unavailable;
    out.* = 1; // SupportedTextSelection_Single
    return ok;
}

/// Misspellings are annotated by type alone (`annotations.types`): no
/// element is an annotation of the text.
fn textRangeFromAnnotation(interface: *Interface, _: ?*Interface, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    _ = interface.node.state.live() orelse return unavailable;
    return invalid_arg;
}

/// An empty range at the caret (`access_range.caret`): the focused text's,
/// or where another field's was left. A password's is at its start, as
/// `GetSelection` gives it: where its characters are is not told. Active
/// when the text has the keyboard focus (as `HasKeyboardFocus`).
fn textGetCaretRange(interface: *Interface, active: *w.BOOL, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    active.* = 0;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    const s = surf.?;
    const text = model.valueText(item);
    const at = if (item.password) 0 else model.utf8ToUtf16(text, access_range.caret(&s.ctx, item.id) orelse 0);
    const range = TextRangeNode.create(interface.node.state, item.id, at, at) orelse return out_of_memory;
    active.* = @intFromBool(s.window.isFocused() and s.ctx.focus == item.id);
    out.* = &range.iface;
    return ok;
}

fn trQuery(iface: *TextRangeInterface, iid: *const w.Guid, out: *?*TextRangeInterface) callconv(.winapi) HR {
    if (std.meta.eql(iid.*, core.unknown_iid) or std.meta.eql(iid.*, text_range_iid)) {
        out.* = iface;
        _ = trRetain(iface);
        return ok;
    }
    out.* = null;
    return no_interface;
}

fn trRetain(iface: *TextRangeInterface) callconv(.winapi) u32 {
    return iface.range.refs.fetchAdd(1, .monotonic) + 1;
}

fn trRelease(iface: *TextRangeInterface) callconv(.winapi) u32 {
    const r = iface.range;
    const left = r.refs.fetchSub(1, .acq_rel) - 1;
    if (left == 0) {
        r.state.releaseRef();
        core.allocator.destroy(r);
    }
    return left;
}

fn trClone(iface: *TextRangeInterface, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    const r = iface.range;
    _ = r.state.live() orelse return unavailable;
    const copy = TextRangeNode.create(r.state, r.id, r.start_u16, r.end_u16) orelse return out_of_memory;
    out.* = &copy.iface;
    return ok;
}

fn trCompare(iface: *TextRangeInterface, other: ?*TextRangeInterface, out: *w.BOOL) callconv(.winapi) HR {
    _ = iface.range.state.live() orelse return unavailable;
    const o = other orelse return invalid_arg;
    out.* = if (iface.range.id == o.range.id and iface.range.start_u16 == o.range.start_u16 and iface.range.end_u16 == o.range.end_u16) 1 else 0;
    return ok;
}

fn trCompareEndpoints(iface: *TextRangeInterface, ep: i32, other: ?*TextRangeInterface, o_ep: i32, out: *i32) callconv(.winapi) HR {
    _ = iface.range.state.live() orelse return unavailable;
    const o = other orelse return invalid_arg;
    const a = if (ep == 0) iface.range.start_u16 else iface.range.end_u16;
    const b = if (o_ep == 0) o.range.start_u16 else o.range.end_u16;
    out.* = if (a < b) -1 else if (a > b) 1 else 0;
    return ok;
}

fn trExpandToEnclosingUnit(iface: *TextRangeInterface, unit_raw: i32) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const r = iface.range;
    const len_u16 = model.utf16Len(model.valueText(item));
    const unit = model.TextUnit.fromInt(unit_raw);
    if (unit == .document or unit == .line or unit == .paragraph) {
        r.start_u16 = 0;
        r.end_u16 = len_u16;
    } else {
        r.start_u16 = @min(r.start_u16, len_u16);
        r.end_u16 = @min(r.start_u16 + 1, len_u16);
    }
    return ok;
}

/// The range itself when attribute `id` is `value` over it, else none: a
/// field draws all its text in one style, so a match is all of it or
/// nothing. Per-range styles would come from a custom editor publishing
/// them; none does yet. Annotation types vary with the misspellings: the
/// first run (or with `backward` the last) that has the value.
fn trFindAttribute(iface: *TextRangeInterface, id: i32, value: core.Variant, backward: w.BOOL, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const r = iface.range;
    if (r.start_u16 == r.end_u16) return ok;
    const text = model.valueText(item);
    if (id == model.TextAttributeId.annotation_types) {
        const misspelled = annotations.wanted(value) orelse return ok;
        const run = access_range.spellingRun(&surf.?.ctx, item.id, byteRange(text, r), misspelled, backward != 0) orelse return ok;
        const found = TextRangeNode.create(r.state, r.id, model.utf8ToUtf16(text, run.start), model.utf8ToUtf16(text, run.end)) orelse return out_of_memory;
        out.* = &found.iface;
        return ok;
    }
    var have: core.Variant = .{};
    const hr = attributeValue(surf.?, item, byteRange(text, r), id, items.arena.allocator(), &have);
    if (hr != ok) return hr;
    defer if (have.kind == 8) w.SysFreeString(have.value.string);
    if (!sameValue(have, value)) return ok;
    const copy = TextRangeNode.create(r.state, r.id, r.start_u16, r.end_u16) orelse return out_of_memory;
    out.* = &copy.iface;
    return ok;
}

/// Whether two attribute values are equal; not-supported never is.
fn sameValue(a: core.Variant, b: core.Variant) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        3 => a.value.integer == b.value.integer,
        5 => a.value.real == b.value.real,
        11 => (a.value.boolean != 0) == (b.value.boolean != 0),
        8 => std.mem.eql(u16, bstrSlice(a.value.string), bstrSlice(b.value.string)),
        else => false,
    };
}

fn bstrSlice(p: ?*anyopaque) []const u16 {
    const wide: [*:0]const u16 = @ptrCast(@alignCast(p orelse return &.{}));
    return std.mem.span(wide);
}

fn trFindText(iface: *TextRangeInterface, _: ?*anyopaque, _: w.BOOL, _: w.BOOL, out: *?*TextRangeInterface) callconv(.winapi) HR {
    out.* = null;
    _ = iface.range.state.live() orelse return unavailable;
    return ok;
}

/// Attribute `id` of the range's text (`access_range.attributes`), the
/// same over all of it but its annotation types (`annotations.types`);
/// UIA's not-supported object for an attribute not kept, or for text that
/// is not focused (only its read-only state is known then).
fn trGetAttributeValue(iface: *TextRangeInterface, id: i32, out: *core.Variant) callconv(.winapi) HR {
    out.* = .{};
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const range = byteRange(model.valueText(item), iface.range);
    return attributeValue(surf.?, item, range, id, items.arena.allocator(), out);
}

/// A range's UTF-16 units as bytes of `text`.
fn byteRange(text: []const u8, r: *const TextRangeNode) access_range.ByteRange {
    return .{ .start = model.utf16ToUtf8(text, r.start_u16), .end = model.utf16ToUtf8(text, r.end_u16) };
}

fn attributeValue(s: *core.Surface, item: access.Element, range: access_range.ByteRange, id: i32, arena: std.mem.Allocator, out: *core.Variant) HR {
    const A = model.TextAttributeId;
    // Spelling-error annotations, which vary over the text: from its misspellings.
    if (id == A.annotation_types) return annotations.types(&s.ctx, item.id, range, out) orelse notSupported(out);
    var name: [128]u8 = undefined;
    const found = access_range.attributes(&s.ctx, item.id, &name);
    if (id == A.is_read_only) {
        out.* = .boolean(model.isValueReadOnly(item) or (found != null and found.?.read_only));
        return ok;
    }
    const a = found orelse return notSupported(out);
    switch (id) {
        A.font_name => {
            if (a.font_name.len == 0) return notSupported(out);
            var ptr: ?*anyopaque = null;
            const hr = core.allocBstr(arena, a.font_name, &ptr);
            if (hr != ok) return hr;
            out.* = .bstr(ptr);
        },
        A.font_size => out.* = .real(model.fontPoints(a.size)),
        A.font_weight => out.* = .integer(a.weight),
        A.is_italic => out.* = .boolean(a.italic),
        A.foreground_color => out.* = .integer(model.colorRef(a.color)),
        A.caret_position => out.* = .integer(model.caretPosition(access_range.caretPosition(&s.ctx, item.id) orelse .unknown)),
        // nanoui's own text lays every line out left to right.
        A.caret_bidi_mode => out.* = .integer(0), // CaretBidiMode_LTR
        else => return notSupported(out),
    }
    return ok;
}

fn notSupported(out: *core.Variant) HR {
    var unk: ?*anyopaque = null;
    const hr = w.UiaGetReservedNotSupportedValue(&unk);
    if (hr < 0) return hr;
    out.* = .unknown(unk);
    return ok;
}

/// One rectangle per visual line the range covers (`access_range`), cut to
/// the element's visible box; the whole element when its text is not the
/// focused text, whose lines only the frame keeps.
fn trGetBoundingRectangles(iface: *TextRangeInterface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const s = surf.?;
    const range = byteRange(model.valueText(item), iface.range);
    var buf: [16]types.Rect = undefined;
    var rects: []types.Rect = &buf;
    const total = access_range.rangeRects(&s.ctx, item.id, range, rects);
    if (total > rects.len) {
        rects = items.arena.allocator().alloc(types.Rect, total) catch return out_of_memory;
        _ = access_range.rangeRects(&s.ctx, item.id, range, rects);
    }
    if (total == 0) {
        buf[0] = item.rect;
        rects = buf[0..1];
    } else rects = rects[0..access_range.clip(rects[0..total], item.rect)];
    const arr = w.SafeArrayCreateVector(5, 0, @intCast(rects.len * 4)) orelse return out_of_memory;
    for (rects, 0..) |rect, k| {
        const screen = core.rectToScreen(s, rect);
        const coords = [_]f64{ screen.x, screen.y, screen.width, screen.height };
        for (coords, 0..) |val, j| {
            if (w.SafeArrayPutElement(arr, &@as(i32, @intCast(k * 4 + j)), &val) < 0) {
                _ = w.SafeArrayDestroy(arr);
                return failed;
            }
        }
    }
    out.* = arr;
    return ok;
}

fn trGetEnclosingElement(iface: *TextRangeInterface, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const r = iface.range;
    _ = r.state.live() orelse return unavailable;
    return core.outputSimple(r.state, r.id, out);
}

fn trGetText(iface: *TextRangeInterface, max_len: i32, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const cap: ?usize = if (max_len >= 0) @intCast(max_len) else null;
    const slice = model.sliceUtf16(model.valueText(item), iface.range.start_u16, iface.range.end_u16, cap);
    return core.allocBstr(items.arena.allocator(), slice, out);
}

fn trMove(iface: *TextRangeInterface, unit_raw: i32, count: i32, moved: *i32) callconv(.winapi) HR {
    moved.* = 0;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const len_u16 = model.utf16Len(model.valueText(item));
    const unit = model.TextUnit.fromInt(unit_raw);
    const res = model.stepByUnit(len_u16, iface.range.start_u16, unit, count);
    iface.range.start_u16 = res.pos;
    iface.range.end_u16 = res.pos;
    moved.* = res.moved;
    return ok;
}

fn trMoveEndpointByUnit(iface: *TextRangeInterface, ep: i32, unit_raw: i32, count: i32, moved: *i32) callconv(.winapi) HR {
    moved.* = 0;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const r = iface.range;
    const len_u16 = model.utf16Len(model.valueText(item));
    const unit = model.TextUnit.fromInt(unit_raw);
    const cur = if (ep == 0) r.start_u16 else r.end_u16;
    const res = model.stepByUnit(len_u16, cur, unit, count);
    if (ep == 0) {
        r.start_u16 = res.pos;
        if (r.start_u16 > r.end_u16) r.end_u16 = r.start_u16;
    } else {
        r.end_u16 = res.pos;
        if (r.end_u16 < r.start_u16) r.start_u16 = r.end_u16;
    }
    moved.* = res.moved;
    return ok;
}

fn trMoveEndpointByRange(iface: *TextRangeInterface, ep: i32, other: ?*TextRangeInterface, o_ep: i32) callconv(.winapi) HR {
    _ = iface.range.state.live() orelse return unavailable;
    const o = other orelse return invalid_arg;
    const val = if (o_ep == 0) o.range.start_u16 else o.range.end_u16;
    const r = iface.range;
    if (ep == 0) {
        r.start_u16 = val;
        if (r.start_u16 > r.end_u16) r.end_u16 = r.start_u16;
    } else {
        r.end_u16 = val;
        if (r.end_u16 < r.start_u16) r.start_u16 = r.end_u16;
    }
    return ok;
}

fn trSelect(iface: *TextRangeInterface) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readRangeItem(iface, &surf, &items) orelse return unavailable;
    if (!item.enabled or item.password) return disabled;
    const r = iface.range;
    return core.postSelectText(r.state, surf.?, r.id, r.start_u16, r.end_u16);
}

fn trNoop(iface: *TextRangeInterface) callconv(.winapi) HR {
    _ = iface.range.state.live() orelse return unavailable;
    return ok;
}

/// Scrolls the text's own view on the next frame so the range is at its
/// top (`align_top`) or bottom; a range already in view stays.
fn trScrollIntoView(iface: *TextRangeInterface, align_top: w.BOOL) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    _ = readRangeItem(iface, &surf, &items) orelse return unavailable;
    const r = iface.range;
    return core.postRevealText(r.state, surf.?, r.id, r.start_u16, r.end_u16, align_top != 0);
}

fn trGetChildren(iface: *TextRangeInterface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    _ = iface.range.state.live() orelse return unavailable;
    out.* = w.SafeArrayCreateVector(13, 0, 0) orelse return out_of_memory;
    return ok;
}
