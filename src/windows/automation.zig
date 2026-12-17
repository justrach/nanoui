//! Windows UI Automation provider fragment for native NanoUI windows.
const std = @import("std");
const access = @import("../ui/access.zig");
const access_selection = @import("../ui/access_selection.zig");
const types = @import("../ui/types.zig");
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const patterns = @import("automation_patterns.zig");
const text_pat = @import("automation_text.zig");
const dispatch = @import("automation_dispatch.zig");
pub const Surface = @import("surface.zig").Surface;
pub const Window = @import("window.zig").Window;

pub const afterFrame = dispatch.afterFrame;
pub const message = dispatch.message;
pub const post = dispatch.post;
pub const postSetValue = dispatch.postSetValue;
pub const postSelectText = dispatch.postSelectText;
pub const postStep = dispatch.postStep;
pub const postRevealText = dispatch.postRevealText;
pub const canFocus = dispatch.canFocus;

pub const allocator = std.heap.smp_allocator;
pub const HR = i32;
pub const ok: HR = 0;
pub const unavailable: HR = @bitCast(@as(u32, 0x80040201));
pub const disabled: HR = @bitCast(@as(u32, 0x80040200));
pub const no_interface: HR = @bitCast(@as(u32, 0x80004002));
pub const out_of_memory: HR = @bitCast(@as(u32, 0x8007000e));
pub const failed: HR = @bitCast(@as(u32, 0x80004005));
pub const invalid_arg: HR = @bitCast(@as(u32, 0x80070057));

pub const invoke_message: u32 = 0x8000 + 0x557;
pub const focus_message: u32 = invoke_message + 1;
pub const set_value_message: u32 = invoke_message + 2;
pub const select_text_message: u32 = invoke_message + 3;
pub const step_message: u32 = invoke_message + 4;
pub const reveal_text_message: u32 = invoke_message + 5;

pub const unknown_iid: w.Guid = .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
pub const simple_iid: w.Guid = .{ .a = 0xd6dd68d1, .b = 0x86fd, .c = 0x4332, .d = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c } };
pub const fragment_iid: w.Guid = .{ .a = 0xf7063da8, .b = 0x8359, .c = 0x439c, .d = .{ 0x92, 0x97, 0xbb, 0xc5, 0x29, 0x9a, 0x7d, 0x87 } };
const root_iid: w.Guid = .{ .a = 0x620ce2a5, .b = 0xab8f, .c = 0x40a9, .d = .{ 0x86, 0xcb, 0xde, 0x3c, 0x75, 0x59, 0x9b, 0x58 } };
const invoke_iid: w.Guid = .{ .a = 0x54fcb24b, .b = 0xe18e, .c = 0x47a2, .d = .{ 0xb4, 0xd3, 0xec, 0xcb, 0xe7, 0x75, 0x99, 0xa2 } };

pub const Variant = extern struct {
    kind: u16 = 0,
    reserved: [3]u16 = @splat(0),
    value: extern union {
        integer: i32,
        boolean: i16,
        real: f64,
        string: ?*anyopaque,
        unknown: ?*anyopaque,
        storage: [2]usize,
    } = .{ .storage = @splat(0) },

    pub fn integer(value: i32) Variant {
        return .{ .kind = 3, .value = .{ .integer = value } };
    }

    pub fn boolean(value: bool) Variant {
        return .{ .kind = 11, .value = .{ .boolean = if (value) -1 else 0 } };
    }

    pub fn bstr(ptr: ?*anyopaque) Variant {
        return .{ .kind = 8, .value = .{ .string = ptr } };
    }

    pub fn real(value: f64) Variant {
        return .{ .kind = 5, .value = .{ .real = value } };
    }

    pub fn unknown(ptr: ?*anyopaque) Variant {
        return .{ .kind = 13, .value = .{ .unknown = ptr } };
    }

    /// A SAFEARRAY of 32-bit integers (VT_ARRAY | VT_I4), owned by the caller.
    pub fn intArray(ptr: ?*anyopaque) Variant {
        return .{ .kind = 0x2003, .value = .{ .unknown = ptr } };
    }
};

pub const Rect = extern struct { x: f64 = 0, y: f64 = 0, width: f64 = 0, height: f64 = 0 };
pub const Interface = extern struct { table: *const anyopaque, node: *Node };
pub const Unknown = extern struct {
    query: *const fn (*Interface, *const w.Guid, *?*Interface) callconv(.winapi) HR = query,
    retain: *const fn (*Interface) callconv(.winapi) u32 = retain,
    release: *const fn (*Interface) callconv(.winapi) u32 = release,
};

pub const SimpleVTable = extern struct {
    unknown: Unknown = .{},
    options: *const fn (*Interface, *i32) callconv(.winapi) HR = options,
    pattern: *const fn (*Interface, i32, *?*Interface) callconv(.winapi) HR = pattern,
    property: *const fn (*Interface, i32, *Variant) callconv(.winapi) HR = property,
    host: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = host,
};
const simple: SimpleVTable = .{};
const fragment = (extern struct {
    unknown: Unknown = .{},
    navigate: *const fn (*Interface, i32, *?*Interface) callconv(.winapi) HR = navigate,
    runtime_id: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = runtimeId,
    bounding_rect: *const fn (*Interface, *Rect) callconv(.winapi) HR = boundingRect,
    embedded: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = embedded,
    set_focus: *const fn (*Interface) callconv(.winapi) HR = setFocus,
    fragment_root: *const fn (*Interface, *?*Interface) callconv(.winapi) HR = fragmentRoot,
}){};
const root = (extern struct {
    unknown: Unknown = .{},
    from_point: *const fn (*Interface, f64, f64, *?*Interface) callconv(.winapi) HR = fromPoint,
    get_focus: *const fn (*Interface, *?*Interface) callconv(.winapi) HR = getFocus,
}){};
const invoke = (extern struct {
    unknown: Unknown = .{},
    action: *const fn (*Interface) callconv(.winapi) HR = invokeAction,
}){};

/// UiaRaiseNotificationEvent: the provider, NotificationKind,
/// NotificationProcessing, the text and an activity id, both BSTRs.
pub const RaiseNotification = *const fn (*Interface, i32, i32, ?*anyopaque, ?*anyopaque) callconv(.winapi) HR;

pub const State = struct {
    refs: std.atomic.Value(u32) = .init(1),
    thread: u32,
    surface: ?*Surface,
    /// How announcements are spoken; null before Windows 10 1709.
    notify: ?RaiseNotification = null,
    focused: u64 = 0,
    selection: access_selection.Tracker = .{},
    last_selected_option: u64 = 0,
    selection_events: u32 = 0,
    pending_value_id: u64 = 0,
    pending_value: ?[]u8 = null,
    pending_select: ?struct { id: u64, start_u16: usize, end_u16: usize } = null,
    pending_step: ?struct { id: u64, dir: i8 } = null,
    pending_reveal: ?struct { id: u64, start_u16: usize, end_u16: usize, top: bool } = null,

    pub fn close(s: *State) void {
        const surface = s.surface;
        s.surface = null;
        s.freePendingValue();
        s.pending_select = null;
        s.pending_step = null;
        s.pending_reveal = null;
        s.selection.reset();
        if (surface) |owner| if (owner.window.hwnd) |window| {
            _ = w.UiaReturnRawElementProvider(window, 0, 0, null);
        };
        s.releaseRef();
    }

    pub fn releaseRef(s: *State) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) {
            s.freePendingValue();
            allocator.destroy(s);
        }
    }

    pub fn live(s: *State) ?*Surface {
        if (w.GetCurrentThreadId() != s.thread) return null;
        const surface = s.surface orelse return null;
        return if (!surface.window.closed and surface.window.hwnd != null) surface else null;
    }

    pub fn freePendingValue(s: *State) void {
        if (s.pending_value) |buf| allocator.free(buf);
        s.pending_value = null;
        s.pending_value_id = 0;
    }

    pub fn takePendingValue(s: *State, id: u64) ?[]u8 {
        if (s.pending_value_id != id) {
            s.freePendingValue();
            return null;
        }
        const buf = s.pending_value;
        s.pending_value = null;
        s.pending_value_id = 0;
        return buf;
    }
};

pub const Node = struct {
    refs: std.atomic.Value(u32) = .init(1),
    state: *State,
    id: u64,
    simple: Interface,
    fragment: Interface,
    root: Interface,
    invoke: Interface,
    value: Interface,
    toggle: Interface,
    selection: Interface,
    selection_item: Interface,
    range_value: Interface,
    text: Interface,

    pub fn create(state: *State, id: u64) ?*Node {
        const node = allocator.create(Node) catch return null;
        _ = state.refs.fetchAdd(1, .monotonic);
        node.* = .{
            .state = state,
            .id = id,
            .simple = .{ .node = node, .table = &simple },
            .fragment = .{ .node = node, .table = &fragment },
            .root = .{ .node = node, .table = &root },
            .invoke = .{ .node = node, .table = &invoke },
            .value = .{ .node = node, .table = &patterns.value_vtable },
            .toggle = .{ .node = node, .table = &patterns.toggle_vtable },
            .selection = .{ .node = node, .table = &patterns.selection_vtable },
            .selection_item = .{ .node = node, .table = &patterns.selection_item_vtable },
            .range_value = .{ .node = node, .table = &patterns.range_value_vtable },
            .text = .{ .node = node, .table = &text_pat.text_vtable },
        };
        return node;
    }
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    elements: std.ArrayList(access.Element) = .empty,

    pub fn read(s: *Snapshot, surface: *Surface) bool {
        if (surface.in_frame) return false;
        access.tree(&surface.ctx, s.arena.allocator(), &s.elements) catch return false;
        var count: usize = 0;
        for (s.elements.items) |item| {
            if (!model.includeRole(item.role, item.label)) continue;
            s.elements.items[count] = item;
            count += 1;
        }
        s.elements.items.len = count;
        return true;
    }

    pub fn find(s: Snapshot, id: u64) ?access.Element {
        for (s.elements.items) |item| if (item.id == id) return item;
        return null;
    }
};

pub fn allocBstr(arena: std.mem.Allocator, text: []const u8, out: *?*anyopaque) HR {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(arena, text) catch return out_of_memory;
    out.* = w.SysAllocString(wide.ptr) orelse return out_of_memory;
    return ok;
}

pub fn query(interface: *Interface, iid: *const w.Guid, out: *?*Interface) callconv(.winapi) HR {
    const n = interface.node;
    out.* = if (std.meta.eql(iid.*, unknown_iid) or std.meta.eql(iid.*, simple_iid))
        &n.simple
    else if (std.meta.eql(iid.*, fragment_iid))
        &n.fragment
    else if (n.id == 0 and std.meta.eql(iid.*, root_iid))
        &n.root
    else if (n.id != 0)
        patternInterface(n, iid.*)
    else
        null;
    if (out.* == null) return no_interface;
    _ = retain(interface);
    return ok;
}

fn patternInterface(n: *Node, iid: w.Guid) ?*Interface {
    const pat_id: i32 = if (std.meta.eql(iid, invoke_iid))
        model.PatternId.invoke
    else if (std.meta.eql(iid, patterns.value_iid))
        model.PatternId.value
    else if (std.meta.eql(iid, patterns.toggle_iid))
        model.PatternId.toggle
    else if (std.meta.eql(iid, patterns.selection_iid))
        model.PatternId.selection
    else if (std.meta.eql(iid, patterns.selection_item_iid))
        model.PatternId.selection_item
    else if (std.meta.eql(iid, patterns.range_value_iid))
        model.PatternId.range_value
    else if (std.meta.eql(iid, text_pat.text_iid))
        model.PatternId.text
    else if (std.meta.eql(iid, text_pat.text2_iid))
        model.PatternId.text2
    else
        return null;

    const surface = n.state.live() orelse return null;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return null;
    const item = items.find(n.id) orelse return null;
    return if (model.supportsPattern(item, pat_id)) patternPtr(n, pat_id) else null;
}

fn patternPtr(n: *Node, pat_id: i32) ?*Interface {
    return switch (pat_id) {
        model.PatternId.invoke => &n.invoke,
        model.PatternId.value => &n.value,
        model.PatternId.toggle => &n.toggle,
        model.PatternId.selection => &n.selection,
        model.PatternId.selection_item => &n.selection_item,
        model.PatternId.range_value => &n.range_value,
        model.PatternId.text, model.PatternId.text2 => &n.text,
        else => null,
    };
}

pub fn retain(interface: *Interface) callconv(.winapi) u32 {
    return interface.node.refs.fetchAdd(1, .monotonic) + 1;
}

pub fn release(interface: *Interface) callconv(.winapi) u32 {
    const n = interface.node;
    const left = n.refs.fetchSub(1, .acq_rel) - 1;
    if (left == 0) {
        n.state.releaseRef();
        allocator.destroy(n);
    }
    return left;
}

fn options(_: *Interface, out: *i32) callconv(.winapi) HR {
    out.* = 0x02 | 0x20; // ServerSideProvider | UseComThreading
    return ok;
}

fn pattern(interface: *Interface, id: i32, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    if (n.id == 0) return ok;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    const item = items.find(n.id) orelse return unavailable;
    if (!model.supportsPattern(item, id)) return ok;
    if (patternPtr(n, id)) |ptr| {
        _ = retain(interface);
        out.* = ptr;
    }
    return ok;
}

pub fn property(interface: *Interface, id: i32, out: *Variant) callconv(.winapi) HR {
    out.* = .{};
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    if (n.id == 0) return ok;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    const item = items.find(n.id) orelse return unavailable;
    const P = model.PropertyId;
    switch (id) {
        P.name => {
            var ptr: ?*anyopaque = null;
            const hr = allocBstr(items.arena.allocator(), item.label, &ptr);
            if (hr != ok) return hr;
            out.* = Variant.bstr(ptr);
        },
        P.control_type => out.* = .integer(model.controlType(item.role)),
        P.is_enabled => out.* = .boolean(item.enabled),
        P.is_control_element => out.* = .boolean(true),
        P.is_content_element => out.* = .boolean(model.isContentElement(item.role)),
        P.is_password => out.* = .boolean(item.password),
        P.help_text => if (item.hint.len > 0) {
            var ptr: ?*anyopaque = null;
            const hr = allocBstr(items.arena.allocator(), item.hint, &ptr);
            if (hr != ok) return hr;
            out.* = Variant.bstr(ptr);
        },
        P.has_keyboard_focus => out.* = .boolean(surface.window.isFocused() and surface.ctx.focus == item.id),
        P.is_keyboard_focusable => out.* = .boolean(canFocus(surface, item)),
        P.position_in_set => if (item.position > 0) {
            out.* = .integer(@intCast(item.position));
        },
        P.size_of_set => if (item.set_size > 0) {
            out.* = .integer(@intCast(item.set_size));
        },
        P.value_value => if (model.supportsValue(item)) {
            var ptr: ?*anyopaque = null;
            const hr = allocBstr(items.arena.allocator(), model.valueText(item), &ptr);
            if (hr != ok) return hr;
            out.* = Variant.bstr(ptr);
        },
        P.value_is_read_only => if (model.supportsValue(item)) {
            out.* = .boolean(model.isValueReadOnly(item));
        },
        P.is_invoke_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.invoke)),
        P.is_range_value_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.range_value)),
        P.is_selection_item_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.selection_item)),
        P.is_selection_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.selection)),
        P.is_text_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.text)),
        P.is_text_pattern2_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.text2)),
        P.is_toggle_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.toggle)),
        P.is_value_available => out.* = .boolean(model.supportsPattern(item, model.PatternId.value)),
        else => {},
    }
    return ok;
}

fn host(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    return if (n.id == 0) w.UiaHostProviderFromHwnd(surface.window.hwnd.?, out) else ok;
}

pub fn outputSimple(state: *State, id: u64, out: *?*Interface) HR {
    const n = Node.create(state, id) orelse return out_of_memory;
    out.* = &n.simple;
    return ok;
}

pub fn outputFragment(state: *State, id: u64, out: *?*Interface) HR {
    const n = Node.create(state, id) orelse return out_of_memory;
    out.* = &n.fragment;
    return ok;
}

pub fn navigate(interface: *Interface, direction: i32, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    const list = items.elements.items;
    if (n.id != 0 and items.find(n.id) == null) return unavailable;
    const dir = model.NavigateDirection.fromInt(direction) orelse return ok;
    const target: ?u64 = switch (dir) {
        .parent => if (n.id == 0) null else model.parentId(list, n.id),
        .next_sibling => if (n.id == 0) null else model.nextSibling(list, n.id),
        .previous_sibling => if (n.id == 0) null else model.prevSibling(list, n.id),
        .first_child => model.firstChild(list, n.id),
        .last_child => model.lastChild(list, n.id),
    };
    return if (target) |tid| outputFragment(n.state, tid, out) else ok;
}

fn runtimeId(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    _ = n.state.live() orelse return unavailable;
    if (n.id == 0) return ok;
    const parts = [_]i32{ 3, @bitCast(@as(u32, @truncate(n.id))), @bitCast(@as(u32, @truncate(n.id >> 32))) };
    const array = w.SafeArrayCreateVector(3, 0, parts.len) orelse return out_of_memory;
    for (&parts, 0..) |*part, i| {
        if (w.SafeArrayPutElement(array, &@as(i32, @intCast(i)), part) < 0) {
            _ = w.SafeArrayDestroy(array);
            return failed;
        }
    }
    out.* = array;
    return ok;
}

pub fn rectToScreen(surface: *Surface, rect: types.Rect) Rect {
    var origin: w.POINT = .{ .x = 0, .y = 0 };
    _ = w.ClientToScreen(surface.window.hwnd.?, &origin);
    return .{
        .x = @as(f64, @floatFromInt(origin.x)) + rect.x * surface.scale,
        .y = @as(f64, @floatFromInt(origin.y)) + rect.y * surface.scale,
        .width = rect.w * surface.scale,
        .height = rect.h * surface.scale,
    };
}

fn boundingRect(interface: *Interface, out: *Rect) callconv(.winapi) HR {
    out.* = .{};
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    if (n.id == 0) {
        var rect: w.RECT = undefined;
        if (w.GetWindowRect(surface.window.hwnd.?, &rect) == 0) return failed;
        out.* = .{ .x = @floatFromInt(rect.left), .y = @floatFromInt(rect.top), .width = @floatFromInt(rect.right - rect.left), .height = @floatFromInt(rect.bottom - rect.top) };
        return ok;
    }
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    out.* = rectToScreen(surface, (items.find(n.id) orelse return unavailable).rect);
    return ok;
}

fn embedded(_: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    return ok;
}

fn setFocus(interface: *Interface) callconv(.winapi) HR {
    return post(interface.node, focus_message);
}

fn invokeAction(interface: *Interface) callconv(.winapi) HR {
    return post(interface.node, invoke_message);
}

fn fragmentRoot(interface: *Interface, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    _ = n.state.live() orelse return unavailable;
    const parent = Node.create(n.state, 0) orelse return out_of_memory;
    out.* = &parent.root;
    return ok;
}

fn fromPoint(interface: *Interface, x: f64, y: f64, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    var i = items.elements.items.len;
    while (i > 0) {
        i -= 1;
        const item = items.elements.items[i];
        const rect = rectToScreen(surface, item.rect);
        if (x >= rect.x and x < rect.x + rect.width and y >= rect.y and y < rect.y + rect.height)
            return outputFragment(n.state, item.id, out);
    }
    return outputFragment(n.state, 0, out);
}

fn getFocus(interface: *Interface, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    if (!surface.window.isFocused()) return ok;
    return outputFragment(n.state, if (items.find(surface.ctx.focus)) |item| item.id else 0, out);
}
