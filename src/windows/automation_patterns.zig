//! UI Automation COM pattern providers (`IValueProvider`, `IToggleProvider`,
//! `ISelectionProvider`, `ISelectionItemProvider`, `IRangeValueProvider`)
//! for Windows native NanoUI nodes (`ITextProvider` lives in `automation_text.zig`).
const std = @import("std");
const access = @import("../ui/access.zig");
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const core = @import("automation.zig");

const HR = core.HR;
const ok = core.ok;
const unavailable = core.unavailable;
const disabled = core.disabled;
const out_of_memory = core.out_of_memory;
const failed = core.failed;
const Interface = core.Interface;
const Unknown = core.Unknown;

pub const value_iid: w.Guid = .{ .a = 0xc7935180, .b = 0x6fb3, .c = 0x4201, .d = .{ 0xb1, 0x74, 0x7d, 0xf7, 0x3a, 0xdb, 0xf6, 0x4a } };
pub const toggle_iid: w.Guid = .{ .a = 0x56d00bd0, .b = 0xc4f4, .c = 0x433c, .d = .{ 0xa8, 0x36, 0x1a, 0x52, 0xa5, 0x7e, 0x08, 0x92 } };
pub const selection_iid: w.Guid = .{ .a = 0xfb8b03af, .b = 0x3bdf, .c = 0x48d4, .d = .{ 0xbd, 0x36, 0x1a, 0x65, 0x79, 0x3b, 0xe1, 0x68 } };
pub const selection_item_iid: w.Guid = .{ .a = 0x2acad808, .b = 0xb2d4, .c = 0x452d, .d = .{ 0xa4, 0x07, 0x91, 0xff, 0x1a, 0xd1, 0x67, 0xb2 } };
pub const range_value_iid: w.Guid = .{ .a = 0x36dc7aef, .b = 0x33e6, .c = 0x4691, .d = .{ 0xaf, 0xe1, 0x2b, 0xe7, 0x27, 0x4b, 0x3d, 0x33 } };

pub const value_vtable = (extern struct {
    unknown: Unknown = .{},
    set_value: *const fn (*Interface, [*:0]const u16) callconv(.winapi) HR = valueSetValue,
    get_value: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = valueGetValue,
    get_is_read_only: *const fn (*Interface, *w.BOOL) callconv(.winapi) HR = valueIsReadOnly,
}){};

pub const toggle_vtable = (extern struct {
    unknown: Unknown = .{},
    toggle: *const fn (*Interface) callconv(.winapi) HR = toggleAction,
    get_toggle_state: *const fn (*Interface, *i32) callconv(.winapi) HR = toggleGetState,
}){};

pub const selection_vtable = (extern struct {
    unknown: Unknown = .{},
    get_selection: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = selectionGetSelection,
    get_can_select_multiple: *const fn (*Interface, *w.BOOL) callconv(.winapi) HR = selectionCanMultiple,
    get_is_selection_required: *const fn (*Interface, *w.BOOL) callconv(.winapi) HR = selectionIsRequired,
}){};

pub const selection_item_vtable = (extern struct {
    unknown: Unknown = .{},
    select: *const fn (*Interface) callconv(.winapi) HR = selectionItemSelect,
    add_to_selection: *const fn (*Interface) callconv(.winapi) HR = selectionItemNoop,
    remove_from_selection: *const fn (*Interface) callconv(.winapi) HR = selectionItemNoop,
    get_is_selected: *const fn (*Interface, *w.BOOL) callconv(.winapi) HR = selectionItemIsSelected,
    get_selection_container: *const fn (*Interface, *?*Interface) callconv(.winapi) HR = selectionItemContainer,
}){};

pub const range_value_vtable = (extern struct {
    unknown: Unknown = .{},
    set_value: *const fn (*Interface, f64) callconv(.winapi) HR = rangeSetValue,
    get_value: *const fn (*Interface, *f64) callconv(.winapi) HR = rangeGetValue,
    get_is_read_only: *const fn (*Interface, *w.BOOL) callconv(.winapi) HR = rangeIsReadOnly,
    get_maximum: *const fn (*Interface, *f64) callconv(.winapi) HR = rangeGetMaximum,
    get_minimum: *const fn (*Interface, *f64) callconv(.winapi) HR = rangeGetMinimum,
    get_large_change: *const fn (*Interface, *f64) callconv(.winapi) HR = rangeGetLargeChange,
    get_small_change: *const fn (*Interface, *f64) callconv(.winapi) HR = rangeGetSmallChange,
}){};

fn readItem(interface: *Interface, out_surface: *?*core.Surface, items: *core.Snapshot) ?access.Element {
    const n = interface.node;
    const surface = n.state.live() orelse return null;
    if (!items.read(surface)) return null;
    out_surface.* = surface;
    return items.find(n.id);
}

fn valueSetValue(interface: *Interface, wide_ptr: [*:0]const u16) callconv(.winapi) HR {
    const n = interface.node;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (model.isValueReadOnly(item)) return disabled;
    const slice = std.mem.span(wide_ptr);
    const utf8 = std.unicode.utf16LeToUtf8Alloc(core.allocator, slice) catch return out_of_memory;
    return core.postSetValue(n.state, surf.?, item.id, utf8);
}

fn valueGetValue(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (!model.supportsValue(item)) return unavailable;
    return core.allocBstr(items.arena.allocator(), model.valueText(item), out);
}

fn valueIsReadOnly(interface: *Interface, out: *w.BOOL) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = if (model.isValueReadOnly(item)) 1 else 0;
    return ok;
}

fn toggleAction(interface: *Interface) callconv(.winapi) HR {
    return core.post(interface.node, core.invoke_message);
}

fn toggleGetState(interface: *Interface, out: *i32) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (!model.supportsToggle(item.role)) return unavailable;
    out.* = @backingInt(if (item.selected) model.ToggleState.on else model.ToggleState.off);
    return ok;
}

fn selectionGetSelection(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (!model.supportsSelection(item.role)) return unavailable;

    var selected_ids: [8]u64 = undefined;
    var count: u32 = 0;
    for (items.elements.items) |el| {
        if (el.container == item.id and el.selected and model.supportsSelectionItem(el.role)) {
            if (count < selected_ids.len) {
                selected_ids[count] = el.id;
                count += 1;
            }
        }
    }
    const arr = w.SafeArrayCreateVector(13, 0, count) orelse return out_of_memory;
    for (selected_ids[0..count], 0..) |cid, idx| {
        const child = core.Node.create(n.state, cid) orelse {
            _ = w.SafeArrayDestroy(arr);
            return out_of_memory;
        };
        defer _ = core.release(&child.simple);
        const hr = w.SafeArrayPutElement(arr, &@as(i32, @intCast(idx)), &child.simple);
        if (hr < 0) {
            _ = w.SafeArrayDestroy(arr);
            return failed;
        }
    }
    out.* = arr;
    return ok;
}

fn selectionCanMultiple(interface: *Interface, out: *w.BOOL) callconv(.winapi) HR {
    _ = interface.node.state.live() orelse return unavailable;
    out.* = 0;
    return ok;
}

fn selectionIsRequired(interface: *Interface, out: *w.BOOL) callconv(.winapi) HR {
    _ = interface.node.state.live() orelse return unavailable;
    out.* = 0;
    return ok;
}

fn selectionItemSelect(interface: *Interface) callconv(.winapi) HR {
    return core.post(interface.node, core.invoke_message);
}

fn selectionItemNoop(interface: *Interface) callconv(.winapi) HR {
    _ = interface.node.state.live() orelse return unavailable;
    return ok;
}

fn selectionItemIsSelected(interface: *Interface, out: *w.BOOL) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = if (item.selected) 1 else 0;
    return ok;
}

fn selectionItemContainer(interface: *Interface, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (item.container != 0 and items.find(item.container) != null) {
        return core.outputSimple(interface.node.state, item.container, out);
    }
    return ok;
}

fn rangeSetValue(interface: *Interface, val: f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    if (!item.enabled) return disabled;
    if (!item.adjustable) return unavailable;
    const rv = model.parseRangeValue(item);
    const dir: i8 = if (val > rv.value + 0.001) 1 else if (val < rv.value - 0.001) -1 else 0;
    if (dir == 0) return ok;
    return core.postStep(interface.node.state, surf.?, item.id, dir);
}

fn rangeGetValue(interface: *Interface, out: *f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = model.parseRangeValue(item).value;
    return ok;
}

fn rangeIsReadOnly(interface: *Interface, out: *w.BOOL) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = if (item.enabled and item.adjustable) 0 else 1;
    return ok;
}

fn rangeGetMaximum(interface: *Interface, out: *f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = model.parseRangeValue(item).max;
    return ok;
}

fn rangeGetMinimum(interface: *Interface, out: *f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = model.parseRangeValue(item).min;
    return ok;
}

fn rangeGetLargeChange(interface: *Interface, out: *f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = model.parseRangeValue(item).large_change;
    return ok;
}

fn rangeGetSmallChange(interface: *Interface, out: *f64) callconv(.winapi) HR {
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    var surf: ?*core.Surface = null;
    const item = readItem(interface, &surf, &items) orelse return unavailable;
    out.* = model.parseRangeValue(item).small_change;
    return ok;
}
