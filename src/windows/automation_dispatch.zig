//! UI Automation message dispatch, action posting, and focus/selection events
//! for Windows native NanoUI windows.
const std = @import("std");
const access = @import("../ui/access.zig");
const access_selection = @import("../ui/access_selection.zig");
const input = @import("../ui/input.zig");
const w = @import("win32.zig");
const model = @import("automation_model.zig");
const core = @import("automation.zig");

const allocator = core.allocator;
const HR = core.HR;
const ok = core.ok;
const unavailable = core.unavailable;
const disabled = core.disabled;
const failed = core.failed;

extern "uiautomationcore" fn UiaClientsAreListening() callconv(.winapi) w.BOOL;
extern "uiautomationcore" fn UiaRaiseAutomationEvent(provider: *core.Interface, event: i32) callconv(.winapi) HR;

/// UiaRaiseNotificationEvent, found at run time: Windows 10 1709 added it,
/// and older systems go on without announcements.
fn notification() ?core.RaiseNotification {
    const module = w.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("uiautomationcore.dll")) orelse return null;
    return @ptrCast(@alignCast(w.GetProcAddress(module, "UiaRaiseNotificationEvent") orelse return null));
}

pub fn canFocus(surface: *core.Surface, item: access.Element) bool {
    return item.enabled and std.mem.indexOfScalar(u64, surface.ctx.last_focusable_ids.items, item.id) != null;
}

pub fn post(n: *core.Node, action: u32) HR {
    const surface = n.state.live() orelse return unavailable;
    if (n.id != 0) {
        var items: core.Snapshot = .{};
        defer items.arena.deinit();
        if (!items.read(surface)) return unavailable;
        const item = items.find(n.id) orelse return unavailable;
        if (!item.enabled) return disabled;
        if (action == core.focus_message and !canFocus(surface, item)) return failed;
    }
    return postId(surface, n.id, action);
}

pub fn postSetValue(state: *core.State, surface: *core.Surface, id: u64, owned_utf8: []u8) HR {
    state.freePendingValue();
    state.pending_value_id = id;
    state.pending_value = owned_utf8;
    const hr = postId(surface, id, core.set_value_message);
    if (hr != ok) state.freePendingValue();
    return hr;
}

pub fn postSelectText(state: *core.State, surface: *core.Surface, id: u64, start_u16: usize, end_u16: usize) HR {
    state.pending_select = .{ .id = id, .start_u16 = start_u16, .end_u16 = end_u16 };
    const hr = postId(surface, id, core.select_text_message);
    if (hr != ok) state.pending_select = null;
    return hr;
}

pub fn postStep(state: *core.State, surface: *core.Surface, id: u64, dir: i8) HR {
    state.pending_step = .{ .id = id, .dir = dir };
    const hr = postId(surface, id, core.step_message);
    if (hr != ok) state.pending_step = null;
    return hr;
}

/// ScrollIntoView: the next frame scrolls the text's view to the range,
/// at its top (`top`) or bottom (`Context.a11yRevealText`).
pub fn postRevealText(state: *core.State, surface: *core.Surface, id: u64, start_u16: usize, end_u16: usize, top: bool) HR {
    state.pending_reveal = .{ .id = id, .start_u16 = start_u16, .end_u16 = end_u16, .top = top };
    const hr = postId(surface, id, core.reveal_text_message);
    if (hr != ok) state.pending_reveal = null;
    return hr;
}

fn postId(surface: *core.Surface, id: u64, action: u32) HR {
    const hi: i32 = @bitCast(@as(u32, @truncate(id >> 32)));
    const lo: u32 = @truncate(id);
    return if (w.PostMessageW(surface.window.hwnd.?, action, lo, hi) != 0) ok else failed;
}

pub fn afterFrame(surface: *core.Surface) void {
    const state = surface.automation orelse {
        // No client has asked yet: nothing is spoken later that was meant now.
        surface.ctx.access.announcement_len = 0;
        return;
    };
    const focus_id = if (surface.window.isFocused()) surface.ctx.focus else 0;
    const focus_changed = state.focused != focus_id;
    state.focused = focus_id;

    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    const ready = items.read(surface);
    var change: ?access_selection.Change = null;
    if (ready) {
        if (focus_changed and focus_id != 0 and items.find(focus_id) != null) {
            raiseChecked(state, focus_id, model.EventId.focus_changed);
        }
        change = state.selection.update(items.elements.items);
        if (change) |sc| {
            state.last_selected_option = sc.option;
            state.selection_events += 1;
            if (items.find(sc.option) != null) {
                raiseChecked(state, sc.option, model.EventId.selection_item_selected);
            }
        }
    }
    // Take even when the tree could not be read, so a later frame does not
    // speak a stale announcement.
    var said: [256]u8 = undefined;
    announce(state, items.arena.allocator(), access_selection.takeAnnouncement(&surface.ctx.access, change, &said));
}

/// Speaks `text` through the window's provider, as Narrator's notification.
fn announce(state: *core.State, arena: std.mem.Allocator, text: []const u8) void {
    if (text.len == 0) return;
    const raise = state.notify orelse return;
    var display: ?*anyopaque = null;
    if (core.allocBstr(arena, text, &display) != ok) return;
    defer w.SysFreeString(display);
    const activity = w.SysAllocString(std.unicode.utf8ToUtf16LeStringLiteral("nanoui.announcement")) orelse return;
    defer w.SysFreeString(activity);
    const n = core.Node.create(state, 0) orelse return;
    defer _ = core.release(&n.simple);
    _ = raise(&n.simple, model.Notification.action_completed, model.Notification.most_recent, display, activity);
}

fn raiseChecked(state: *core.State, id: u64, event: i32) void {
    if (UiaClientsAreListening() == 0) return;
    const n = core.Node.create(state, id) orelse return;
    defer _ = core.release(&n.simple);
    _ = UiaRaiseAutomationEvent(&n.simple, event);
}

pub fn message(window: *core.Window, msg: u32, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
    const is_action = msg == core.invoke_message or msg == core.focus_message or
        msg == core.set_value_message or msg == core.select_text_message or msg == core.step_message or
        msg == core.reveal_text_message;
    if (msg != w.WM_GETOBJECT and !is_action) return null;
    const surface = window.surface orelse return null;
    const hwnd = window.hwnd orelse return null;
    if (msg == w.WM_GETOBJECT) {
        if (@as(i32, @truncate(lp)) != w.UiaRootObjectId) return null;
        const state = surface.automation orelse create: {
            const result = allocator.create(core.State) catch return 0;
            result.* = .{ .thread = w.GetCurrentThreadId(), .surface = surface, .notify = notification() };
            surface.automation = result;
            break :create result;
        };
        const n = core.Node.create(state, 0) orelse return 0;
        defer _ = core.release(&n.simple);
        return w.UiaReturnRawElementProvider(hwnd, wp, lp, &n.simple);
    }
    const state = surface.automation orelse return 0;
    const id = @as(u64, @as(u32, @truncate(wp))) | @as(u64, @as(u32, @bitCast(@as(i32, @truncate(lp))))) << 32;
    var items: core.Snapshot = .{};
    defer items.arena.deinit();
    if (!items.read(surface)) return 0;
    if (msg == core.focus_message and id == 0) {
        _ = w.SetFocus(hwnd);
        return 0;
    }
    const item = items.find(id) orelse return 0;
    if (!item.enabled) return 0;

    _ = state.refs.fetchAdd(1, .monotonic);
    defer state.releaseRef();

    switch (msg) {
        core.focus_message => {
            if (!canFocus(surface, item)) return 0;
            surface.ctx.focus = item.id;
            _ = w.SetFocus(hwnd);
            if (state.live()) |live_surface| live_surface.requestFrame();
        },
        core.invoke_message => {
            surface.ctx.a11yPress(item.id);
            surface.frame();
            raiseChecked(state, item.id, model.EventId.invoke_invoked);
        },
        core.step_message => {
            const pending = state.pending_step orelse return 0;
            state.pending_step = null;
            if (pending.id != item.id or !item.adjustable) return 0;
            surface.ctx.a11yStep(item.id, pending.dir);
            surface.frame();
            surface.ctx.input.a11y_step = null;
        },
        core.set_value_message => {
            const owned = state.takePendingValue(item.id) orelse return 0;
            defer allocator.free(owned);
            if (model.isValueReadOnly(item)) return 0;
            var ops: [2]input.TextOp = .{
                .{ .command = .select_all },
                if (owned.len == 0) .{ .command = .delete_backward } else .{ .insert = owned },
            };
            applyTextOps(surface, item.id, &ops);
            raiseChecked(state, item.id, model.EventId.text_changed);
        },
        core.select_text_message => {
            const sel = state.pending_select orelse return 0;
            state.pending_select = null;
            if (sel.id != item.id or item.password) return 0;
            const b0 = model.utf16ToUtf8(item.value, sel.start_u16);
            const b1 = model.utf16ToUtf8(item.value, sel.end_u16);
            var ops: [1]input.TextOp = .{.{ .select = .{ .anchor = b0, .caret = b1 } }};
            applyTextOps(surface, item.id, &ops);
            raiseChecked(state, item.id, model.EventId.text_selection_changed);
        },
        core.reveal_text_message => {
            const rv = state.pending_reveal orelse return 0;
            state.pending_reveal = null;
            if (rv.id != item.id) return 0;
            const b0 = model.utf16ToUtf8(item.value, rv.start_u16);
            const b1 = model.utf16ToUtf8(item.value, rv.end_u16);
            surface.ctx.a11yRevealText(item.id, .{ .start = b0, .end = b1 }, if (rv.top) .top else .bottom);
            surface.frame();
            surface.ctx.input.a11y_reveal = null;
        },
        else => {},
    }
    return 0;
}

fn applyTextOps(surface: *core.Surface, id: u64, ops: []const input.TextOp) void {
    surface.ctx.input.a11y_press = id;
    surface.ctx.input.ops = ops;
    surface.ctx.input.ops_field = id;
    defer {
        surface.ctx.input.a11y_press = 0;
        surface.ctx.input.ops = &.{};
        surface.ctx.input.ops_field = 0;
    }
    surface.frame();
}
