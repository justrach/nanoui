//! A UI Automation fragment for the buttons of a native NanoUI window.
const std = @import("std");
const access = @import("../ui/access.zig");
const w = @import("win32.zig");
const Surface = @import("surface.zig").Surface;
const Window = @import("window.zig").Window;

const allocator = std.heap.smp_allocator;
const HR = i32;
const ok = 0;
const unavailable: HR = @bitCast(@as(u32, 0x80040201));
const disabled: HR = @bitCast(@as(u32, 0x80040200));
const no_interface: HR = @bitCast(@as(u32, 0x80004002));
const out_of_memory: HR = @bitCast(@as(u32, 0x8007000e));
const failed: HR = @bitCast(@as(u32, 0x80004005));
const invoke_message = 0x8000 + 0x557;
const focus_message = invoke_message + 1;
const unknown_iid: w.Guid = .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
const simple_iid: w.Guid = .{ .a = 0xd6dd68d1, .b = 0x86fd, .c = 0x4332, .d = .{ 0x86, 0x66, 0x9a, 0xbe, 0xde, 0xa2, 0xd2, 0x4c } };
const fragment_iid: w.Guid = .{ .a = 0xf7063da8, .b = 0x8359, .c = 0x439c, .d = .{ 0x92, 0x97, 0xbb, 0xc5, 0x29, 0x9a, 0x7d, 0x87 } };
const root_iid: w.Guid = .{ .a = 0x620ce2a5, .b = 0xab8f, .c = 0x40a9, .d = .{ 0x86, 0xcb, 0xde, 0x3c, 0x75, 0x59, 0x9b, 0x58 } };
const invoke_iid: w.Guid = .{ .a = 0x54fcb24b, .b = 0xe18e, .c = 0x47a2, .d = .{ 0xb4, 0xd3, 0xec, 0xcb, 0xe7, 0x75, 0x99, 0xa2 } };

extern "uiautomationcore" fn UiaClientsAreListening() callconv(.winapi) w.BOOL;
extern "uiautomationcore" fn UiaRaiseAutomationEvent(provider: *Interface, event: i32) callconv(.winapi) HR;

const Variant = extern struct {
    kind: u16 = 0,
    reserved: [3]u16 = @splat(0),
    value: extern union {
        integer: i32,
        boolean: i16,
        string: ?*anyopaque,
        storage: [2]usize,
    } = .{ .storage = @splat(0) },

    fn integer(value: i32) Variant {
        return .{ .kind = 3, .value = .{ .integer = value } };
    }

    fn boolean(value: bool) Variant {
        return .{ .kind = 11, .value = .{ .boolean = if (value) -1 else 0 } };
    }
};

const Rect = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
};

const Interface = extern struct { table: *const anyopaque, node: *Node };
const Unknown = extern struct {
    query: *const fn (*Interface, *const w.Guid, *?*Interface) callconv(.winapi) HR = query,
    retain: *const fn (*Interface) callconv(.winapi) u32 = retain,
    release: *const fn (*Interface) callconv(.winapi) u32 = release,
};
const simple = (extern struct {
    unknown: Unknown = .{},
    options: *const fn (*Interface, *i32) callconv(.winapi) HR = options,
    pattern: *const fn (*Interface, i32, *?*Interface) callconv(.winapi) HR = pattern,
    property: *const fn (*Interface, i32, *Variant) callconv(.winapi) HR = property,
    host: *const fn (*Interface, *?*anyopaque) callconv(.winapi) HR = host,
}){};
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

pub const State = struct {
    refs: std.atomic.Value(u32) = .init(1),
    thread: u32,
    surface: ?*Surface,
    focused: u64 = 0,

    pub fn close(s: *State) void {
        const surface = s.surface;
        s.surface = null;
        if (surface) |owner| if (owner.window.hwnd) |window| {
            _ = w.UiaReturnRawElementProvider(window, 0, 0, null);
        };
        s.releaseRef();
    }

    fn releaseRef(s: *State) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) allocator.destroy(s);
    }

    fn live(s: *State) ?*Surface {
        if (w.GetCurrentThreadId() != s.thread) return null;
        const surface = s.surface orelse return null;
        return if (!surface.window.closed and surface.window.hwnd != null) surface else null;
    }
};

const Node = struct {
    refs: std.atomic.Value(u32) = .init(1),
    state: *State,
    id: u64,
    simple: Interface,
    fragment: Interface,
    root: Interface,
    invoke: Interface,

    fn create(state: *State, id: u64) ?*Node {
        const node = allocator.create(Node) catch return null;
        _ = state.refs.fetchAdd(1, .monotonic);
        node.* = .{
            .state = state,
            .id = id,
            .simple = .{ .node = node, .table = &simple },
            .fragment = .{ .node = node, .table = &fragment },
            .root = .{ .node = node, .table = &root },
            .invoke = .{ .node = node, .table = &invoke },
        };
        return node;
    }
};

const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    elements: std.ArrayList(access.Element) = .empty,

    fn read(s: *Snapshot, surface: *Surface) bool {
        if (surface.in_frame) return false;
        access.tree(&surface.ctx, s.arena.allocator(), &s.elements) catch return false;
        var count: usize = 0;
        for (s.elements.items) |item| {
            if (item.role != .button) continue;
            s.elements.items[count] = item;
            count += 1;
        }
        s.elements.items.len = count;
        return true;
    }

    fn index(s: Snapshot, id: u64) ?usize {
        for (s.elements.items, 0..) |item, i| if (item.id == id) return i;
        return null;
    }

    fn find(s: Snapshot, id: u64) ?access.Element {
        return s.elements.items[s.index(id) orelse return null];
    }
};

fn query(interface: *Interface, iid: *const w.Guid, out: *?*Interface) callconv(.winapi) HR {
    const n = interface.node;
    out.* = if (std.meta.eql(iid.*, unknown_iid) or std.meta.eql(iid.*, simple_iid)) &n.simple else if (std.meta.eql(iid.*, fragment_iid)) &n.fragment else if (n.id == 0 and std.meta.eql(iid.*, root_iid)) &n.root else if (n.id != 0 and std.meta.eql(iid.*, invoke_iid)) &n.invoke else null;
    if (out.* == null) return no_interface;
    _ = retain(interface);
    return ok;
}

fn retain(interface: *Interface) callconv(.winapi) u32 {
    return interface.node.refs.fetchAdd(1, .monotonic) + 1;
}

fn release(interface: *Interface) callconv(.winapi) u32 {
    const n = interface.node;
    const left = n.refs.fetchSub(1, .acq_rel) - 1;
    if (left == 0) {
        n.state.releaseRef();
        allocator.destroy(n);
    }
    return left;
}

fn options(_: *Interface, out: *i32) callconv(.winapi) HR {
    out.* = 0x02 | 0x20; // ServerSideProvider | UseComThreading (the window's STA).
    return ok;
}

fn pattern(interface: *Interface, id: i32, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    if (id != 10000 or n.id == 0) return ok; // UIA_InvokePatternId
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface) or items.find(n.id) == null) return unavailable;
    _ = retain(interface);
    out.* = &n.invoke;
    return ok;
}

fn property(interface: *Interface, id: i32, out: *Variant) callconv(.winapi) HR {
    out.* = .{};
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    if (n.id == 0) return ok; // The HWND host supplies the window properties.
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    const item = items.find(n.id) orelse return unavailable;
    switch (id) {
        w.Uia.name => {
            const label = std.unicode.utf8ToUtf16LeAllocZ(items.arena.allocator(), item.label) catch return out_of_memory;
            out.* = .{ .kind = 8, .value = .{ .string = w.SysAllocString(label.ptr) orelse return out_of_memory } };
        },
        w.Uia.control_type => out.* = .integer(w.Uia.button_control),
        w.Uia.is_enabled => out.* = .boolean(item.enabled),
        w.Uia.is_control_element, w.Uia.is_content_element, 30031 => out.* = .boolean(true),
        w.Uia.has_keyboard_focus => out.* = .boolean(surface.window.isFocused() and surface.ctx.focus == item.id),
        30009 => out.* = .boolean(canFocus(surface, item)), // UIA_IsKeyboardFocusablePropertyId
        else => {},
    }
    return ok;
}

fn canFocus(surface: *Surface, item: access.Element) bool {
    return item.enabled and std.mem.indexOfScalar(u64, surface.ctx.last_focusable_ids.items, item.id) != null;
}

fn host(interface: *Interface, out: *?*anyopaque) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    return if (n.id == 0) w.UiaHostProviderFromHwnd(surface.window.hwnd.?, out) else ok;
}

fn outputFragment(state: *State, id: u64, out: *?*Interface) HR {
    const n = Node.create(state, id) orelse return out_of_memory;
    out.* = &n.fragment;
    return ok;
}

fn navigate(interface: *Interface, direction: i32, out: *?*Interface) callconv(.winapi) HR {
    out.* = null;
    const n = interface.node;
    const surface = n.state.live() orelse return unavailable;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return unavailable;
    const list = items.elements.items;
    if (n.id == 0) {
        if (list.len == 0) return ok;
        return switch (direction) {
            3 => outputFragment(n.state, list[0].id, out),
            4 => outputFragment(n.state, list[list.len - 1].id, out),
            else => ok,
        };
    }
    const i = items.index(n.id) orelse return unavailable;
    return switch (direction) {
        0 => outputFragment(n.state, 0, out),
        1 => if (i + 1 < list.len) outputFragment(n.state, list[i + 1].id, out) else ok,
        2 => if (i > 0) outputFragment(n.state, list[i - 1].id, out) else ok,
        else => ok,
    };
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

fn clientRect(surface: *Surface, item: access.Element) Rect {
    var origin: w.POINT = .{ .x = 0, .y = 0 };
    _ = w.ClientToScreen(surface.window.hwnd.?, &origin);
    return .{
        .x = @as(f64, @floatFromInt(origin.x)) + item.rect.x * surface.scale,
        .y = @as(f64, @floatFromInt(origin.y)) + item.rect.y * surface.scale,
        .width = item.rect.w * surface.scale,
        .height = item.rect.h * surface.scale,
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
    out.* = clientRect(surface, items.find(n.id) orelse return unavailable);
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

fn post(n: *Node, action: u32) HR {
    const surface = n.state.live() orelse return unavailable;
    if (n.id != 0) {
        var items: Snapshot = .{};
        defer items.arena.deinit();
        if (!items.read(surface)) return unavailable;
        const item = items.find(n.id) orelse return unavailable;
        if (!item.enabled) return disabled;
        if (action == focus_message and !canFocus(surface, item)) return failed;
    }
    const hi: i32 = @bitCast(@as(u32, @truncate(n.id >> 32)));
    const lo: u32 = @truncate(n.id);
    return if (w.PostMessageW(surface.window.hwnd.?, action, lo, hi) != 0) ok else failed;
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
        const rect = clientRect(surface, item);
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

pub fn afterFrame(surface: *Surface) void {
    const state = surface.automation orelse return;
    const id = if (surface.window.isFocused()) surface.ctx.focus else 0;
    if (state.focused == id) return;
    state.focused = id;
    if (id == 0) return;
    raise(state, id, 20005); // UIA_AutomationFocusChangedEventId
}

fn raise(state: *State, id: u64, event: i32) void {
    if (UiaClientsAreListening() == 0) return;
    const surface = state.live() orelse return;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface) or items.find(id) == null) return;
    const n = Node.create(state, id) orelse return;
    defer _ = release(&n.simple);
    _ = UiaRaiseAutomationEvent(&n.simple, event);
}

pub fn message(window: *Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
    if (msg != w.WM_GETOBJECT and msg != invoke_message and msg != focus_message) return null;
    const surface = window.surface orelse return null;
    const hwnd = window.hwnd orelse return null;
    if (msg == w.WM_GETOBJECT) {
        if (@as(i32, @truncate(lp)) != w.UiaRootObjectId) return null;
        const state = surface.automation orelse create: {
            const result = allocator.create(State) catch return 0;
            result.* = .{ .thread = w.GetCurrentThreadId(), .surface = surface };
            surface.automation = result;
            break :create result;
        };
        const n = Node.create(state, 0) orelse return 0;
        defer _ = release(&n.simple);
        return w.UiaReturnRawElementProvider(hwnd, wp, lp, &n.simple);
    }
    const state = surface.automation orelse return 0;
    const id = @as(u64, @as(u32, @truncate(wp))) | @as(u64, @as(u32, @bitCast(@as(i32, @truncate(lp))))) << 32;
    var items: Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return 0;
    if (msg == focus_message and id == 0) {
        _ = w.SetFocus(hwnd);
        return 0;
    }
    const item = items.find(id) orelse return 0;
    if (!item.enabled) return 0;
    if (msg == focus_message) {
        if (!canFocus(surface, item)) return 0;
        surface.ctx.focus = item.id;
        _ = state.refs.fetchAdd(1, .monotonic);
        defer state.releaseRef();
        _ = w.SetFocus(hwnd);
        if (state.live()) |live_surface| live_surface.requestFrame();
    } else {
        _ = state.refs.fetchAdd(1, .monotonic);
        defer state.releaseRef();
        surface.ctx.a11yPress(item.id);
        surface.frame();
        raise(state, item.id, 20009); // UIA_Invoke_InvokedEventId
    }
    return 0;
}

test "UI Automation navigates buttons, invokes only enabled controls and rejects late calls" {
    const t = std.testing;
    const App = @import("app.zig").App;
    const ui = @import("../ui/ui.zig");
    const Page = struct {
        presses: usize = 0,
        fn view(page: *@This(), c: *ui.Context) void {
            ui.column(c, .{});
            defer ui.end(c);
            if (ui.button(c, "Apply", .{ .focusable = true }).clicked) page.presses += 1;
            if (ui.button(c, "Unavailable", .{ .focusable = true, .disabled = true }).clicked) unreachable;
        }
    };
    const app = try t.allocator.create(App);
    app.* = .{
        .gpa = t.allocator,
        .io = t.io,
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();
    var page: Page = .{};
    const window = try app.newWindow(.{ .title = "UIA fixture", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const surface = window.surface.?;
    surface.frame();
    // Drive the same HWND message boundary a UI Automation client uses.
    _ = w.SendMessageW(window.hwnd.?, w.WM_GETOBJECT, 0, w.UiaRootObjectId);
    const state = surface.automation orelse return error.MissingProvider;
    const n = Node.create(state, 0) orelse return error.OutOfMemory;
    defer _ = release(&n.simple);

    var first: ?*Interface = null;
    try t.expectEqual(ok, navigate(&n.fragment, 3, &first));
    const button = first orelse return error.MissingButton;
    defer _ = release(button);
    var value: Variant = .{};
    try t.expectEqual(ok, property(button, w.Uia.name, &value));
    const label = value.value.string orelse return error.MissingLabel;
    defer w.SysFreeString(label);
    const wide_label: [*:0]const u16 = @ptrCast(@alignCast(label));
    const utf8_label = try std.unicode.utf16LeToUtf8Alloc(t.allocator, std.mem.span(wide_label));
    defer t.allocator.free(utf8_label);
    try t.expectEqualStrings("Apply", utf8_label);
    try t.expectEqual(ok, property(button, w.Uia.control_type, &value));
    try t.expectEqual(w.Uia.button_control, value.value.integer);
    try t.expectEqual(ok, property(button, 30009, &value));
    try t.expectEqual(@as(i16, -1), value.value.boolean);
    _ = w.SendMessageW(window.hwnd.?, w.WM_KEYDOWN, 9, 0); // Tab, sent only to this hidden HWND.
    try t.expectEqual(button.node.id, surface.ctx.focus);

    var sibling: ?*Interface = null;
    try t.expectEqual(ok, navigate(button, 1, &sibling));
    const unavailable_button = sibling orelse return error.MissingDisabledButton;
    defer _ = release(unavailable_button);
    try t.expectEqual(ok, property(unavailable_button, w.Uia.is_enabled, &value));
    try t.expectEqual(@as(i16, 0), value.value.boolean);
    try t.expectEqual(disabled, invokeAction(unavailable_button));
    try t.expectEqual(ok, invokeAction(button));
    @import("loop.zig").runFor(0.1);
    try t.expectEqual(@as(usize, 1), page.presses);

    window.destroyNow();
    try t.expectEqual(unavailable, invokeAction(button));
}
