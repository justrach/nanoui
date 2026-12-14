//! An opt-in accessibility bridge for an app-owned Android host.
const std = @import("std");
const access = @import("../ui/access.zig");
const access_selection = @import("../ui/access_selection.zig");
const input = @import("../ui/input.zig");
const access_text = @import("access_text.zig");
const App = @import("app.zig").App;
const Surface = @import("surface.zig").Surface;

pub const Element = access.Element;
pub const Selection = access_text.Selection;
pub const TextRange = access_text.TextRange;
pub const Snapshot = struct {
    /// Opaque identity of this visible window and host registration. Zero clears the host.
    window: u64,
    /// Pixels per point. Element rectangles are relative to the NativeActivity's content.
    scale: f32,
    elements: []const Element,
    /// Current selection & UTF-16 length for the focused text element, omitted for password fields.
    selection: ?Selection = null,
    /// Optional spoken announcement (explicit view announcement or picker move).
    announcement: []const u8 = "",
    /// Newly highlighted listbox option id when active picker selection changed, or 0.
    selected_option: u64 = 0,
    /// Documents custom editors published this frame (`ui.access.document`).
    documents: []const access.Document = &.{},
    /// Misspelled UTF-8 ranges in the focused field (`FocusedText.misspellings`).
    misspellings: []const @import("../ui/text_services.zig").ByteRange = &.{},
};

/// Callbacks run on the NanoUI app thread. Copy any snapshot data needed
/// after the callback returns. Callbacks may queue work with request or
/// App.onMain. Defer host and UI changes until after the callback returns.
pub const Host = struct {
    context: *anyopaque,
    enabled: *const fn (*anyopaque) bool,
    publish: *const fn (*anyopaque, Snapshot) void,
};

pub const Action = access_text.Action;
const Request = struct { window: u64, element: u64, action: Action };
var mutex: std.c.pthread_mutex_t = .{};
var pending: ?Request = null;
var next_window: u64 = 0;
var action_op: [1]input.TextOp = undefined;
var action_paste: ?[]u8 = null;

pub const State = struct {
    host: ?Host = null,
    window: u64 = 0,
    selection: access_selection.Tracker = .{},

    pub fn clear(state: *State) void {
        reset();
        state.selection.reset();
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
    var selection: ?Selection = null;
    if (surface.ctx.focused_text) |f| {
        for (elements.items) |element| {
            if (element.id != f.id) continue;
            selection = access_text.selectionFor(f.id, f.text, f.anchor, f.caret, element.password);
            break;
        }
    }
    const sel_change = state.selection.update(elements.items);
    var ann: []const u8 = "";
    if (surface.ctx.access.announcement_len > 0) {
        ann = a.dupe(u8, surface.ctx.access.announcement[0..surface.ctx.access.announcement_len]) catch "";
        surface.ctx.access.announcement_len = 0;
    } else if (sel_change) |sc| {
        var msg_buf: [256]u8 = undefined;
        const formatted = access_selection.formatAnnouncement(&msg_buf, sc);
        ann = a.dupe(u8, formatted) catch "";
    }
    host.publish(host.context, .{
        .window = state.window,
        .scale = surface.scale,
        .elements = elements.items,
        .selection = selection,
        .announcement = ann,
        .selected_option = if (sel_change) |sc| sc.option else 0,
        .documents = surface.ctx.access.documents,
        .misspellings = if (surface.ctx.focused_text) |f|
            (if (surface.ctx.focused_password) &.{} else f.misspellings)
        else
            &.{},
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
    freePaste();
}

fn freePaste() void {
    if (action_paste) |buf| {
        action_paste = null;
        std.heap.c_allocator.free(buf);
    }
}

/// Clears transient accessibility input state after the frame completes.
pub fn finishApply(surface: *Surface) void {
    surface.ctx.input.a11y_press = 0;
    surface.ctx.input.a11y_step = null;
    surface.ctx.input.ops = &.{};
    surface.ctx.input.ops_field = 0;
    freePaste();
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
        if (element.id != queued.element or !access_text.supports(element, queued.action)) continue;
        switch (queued.action) {
            .activate => surface.ctx.a11yPress(element.id),
            .increment => surface.ctx.a11yStep(element.id, 1),
            .decrement => surface.ctx.a11yStep(element.id, -1),
            .set_selection, .copy, .cut, .paste, .select_all => {
                if (queued.action == .set_selection and queued.action.set_selection.paragraph != 0) {
                    return access_text.applyDocumentSelect(&surface.ctx, element.id, queued.action.set_selection);
                }
                const focused = surface.ctx.focused_text orelse return false;
                if (focused.id != element.id) return false;
                action_op[0] = switch (queued.action) {
                    .set_selection => |range| .{ .select = .{
                        .anchor = access_text.utf16ToUtf8(focused.text, range.start),
                        .caret = access_text.utf16ToUtf8(focused.text, range.end),
                    } },
                    .copy => .{ .command = .copy },
                    .cut => .{ .command = .cut },
                    .select_all => .{ .command = .select_all },
                    .paste => blk: {
                        const txt = @import("desktop.zig").clipboard.readText(std.heap.c_allocator) catch return false;
                        const owned = txt orelse return false;
                        freePaste();
                        action_paste = owned;
                        break :blk .{ .insert = owned };
                    },
                    .activate, .increment, .decrement => unreachable,
                };
                @import("keys.zig").cancelComposition(surface);
                surface.ctx.input.ops = &action_op;
                surface.ctx.input.ops_field = focused.id;
            },
        }
        return true;
    }
    return false;
}

test "Android accessibility State.clear drops a pending request" {
    pending = .{ .window = 1, .element = 2, .action = .activate };
    var state: State = .{};
    state.clear();
    try std.testing.expectEqual(@as(?Request, null), pending);
}
