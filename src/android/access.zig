//! An opt-in accessibility bridge for an app-owned Android host.
const std = @import("std");
const access = @import("../ui/access.zig");
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;

pub const Element = access.Element;
pub const Snapshot = struct {
    /// Opaque identity of this visible window and host registration. Zero clears the host.
    window: u64,
    /// Pixels per point. Element rectangles are relative to the NativeActivity's content.
    scale: f32,
    elements: []const Element,
};

/// Callbacks run on the NanoUI app thread. Copy any snapshot data needed
/// after the callback returns. Callbacks may queue work with request or
/// App.onMain. Defer host and UI changes until after the callback returns.
pub const Host = struct {
    context: *anyopaque,
    enabled: *const fn (*anyopaque) bool,
    publish: *const fn (*anyopaque, Snapshot) void,
};

pub const Action = enum { activate, increment, decrement };
const Request = struct { window: u64, element: u64, action: Action };
var mutex: std.c.pthread_mutex_t = .{};
var pending: ?Request = null;
var next_window: u64 = 0;

pub const State = struct {
    host: ?Host = null,
    window: u64 = 0,

    pub fn clear(state: *State) void {
        reset();
        if (state.window == 0) return;
        state.window = 0;
        if (state.host) |host| host.publish(host.context, .{ .window = 0, .scale = 1, .elements = &.{} });
    }
};

/// Install or remove the app's accessibility host, on the app thread.
/// Remove it before destroying its context.
pub fn setHost(app: *App, host: ?Host) void {
    app.accessibility.clear();
    app.accessibility.host = host;
    if (host != null) app.wantFrame();
}

/// Call from any thread when the host's accessibility-service state changes.
pub fn refresh() bool {
    return App.onMain(null, redraw);
}

fn redraw(_: ?*anyopaque) callconv(.c) void {
    const app = App.shared() orelse {
        reset();
        return;
    };
    if (app.accessibility.host) |host| {
        const has_surface = if (app.top) |top| top.shown and top.surface != null else false;
        if (host.enabled(host.context) and app.focused() and app.screen != null and has_surface) {
            app.wantFrame();
        } else app.accessibility.clear();
        return;
    }
    reset();
}

pub fn publish(surface: *Surface) void {
    const app = surface.app;
    const state = &app.accessibility;
    const host = state.host orelse return;
    if (!app.focused() or !host.enabled(host.context)) {
        state.clear();
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(surface.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var elements: std.ArrayList(Element) = .empty;
    access.tree(&surface.ctx, a, &elements) catch {
        state.clear();
        return;
    };
    for (elements.items) |*element| if (element.password) {
        element.value = "";
    };
    if (state.window == 0) {
        next_window += 1;
        state.window = next_window;
    }
    host.publish(host.context, .{
        .window = state.window,
        .scale = surface.scale,
        .elements = elements.items,
    });
}

/// Queue a request from any thread. A successful call reserves the single
/// pending slot. The live window and tree are checked before dispatch. False
/// means the IDs are zero, the slot is occupied, or the app queue is closed
/// or could not allocate.
pub fn request(window: u64, element: u64, action: Action) bool {
    if (window == 0 or element == 0) return false;
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    if (pending != null) return false;
    pending = .{ .window = window, .element = element, .action = action };
    if (App.onMain(null, redraw)) return true;
    pending = null;
    return false;
}

fn take() ?Request {
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    const queued = pending;
    pending = null;
    return queued;
}

pub fn reset() void {
    _ = take();
}

/// Before the view rebuilds, validate against the last completed frame.
pub fn apply(surface: *Surface) bool {
    const app = surface.app;
    const window = app.top orelse return false;
    if (window != surface.window) return false;
    const queued = take() orelse return false;
    const host = app.accessibility.host orelse return false;
    if (app.accessibility.window != queued.window or !app.focused() or
        !host.enabled(host.context)) return false;
    var arena: std.heap.ArenaAllocator = .init(surface.gpa);
    defer arena.deinit();
    var elements: std.ArrayList(Element) = .empty;
    access.tree(&surface.ctx, arena.allocator(), &elements) catch return false;
    for (elements.items) |element| {
        if (element.id != queued.element or !supports(element, queued.action)) continue;
        switch (queued.action) {
            .activate => surface.ctx.a11yPress(element.id),
            .increment => surface.ctx.a11yStep(element.id, 1),
            .decrement => surface.ctx.a11yStep(element.id, -1),
        }
        return true;
    }
    return false;
}

fn supports(element: Element, action: Action) bool {
    if (!element.enabled) return false;
    if (action != .activate) return element.adjustable;
    if (element.adjustable) return false;
    return switch (element.role) {
        .button, .tab, .checkbox, .switch_toggle, .radio_button, .row, .option, .menu_button, .link => true,
        else => false,
    };
}

test "Android accessibility actions respect the current role and availability" {
    const slider: Element = .{ .id = 1, .role = .slider, .label = "Day", .rect = .{}, .adjustable = true };
    try std.testing.expect(supports(slider, .increment));
    try std.testing.expect(supports(slider, .decrement));
    try std.testing.expect(!supports(slider, .activate));
    var button = slider;
    button.role = .button;
    button.adjustable = false;
    try std.testing.expect(supports(button, .activate));
    try std.testing.expect(!supports(button, .increment));
    button.enabled = false;
    try std.testing.expect(!supports(button, .activate));
}

test "Android accessibility State.clear drops a pending request" {
    pending = .{ .window = 1, .element = 2, .action = .activate };
    var state: State = .{};
    state.clear();
    try std.testing.expectEqual(@as(?Request, null), pending);
}
