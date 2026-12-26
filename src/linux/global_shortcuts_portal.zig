//! Wayland global shortcuts through `org.freedesktop.portal.GlobalShortcuts`.
//! CreateSession, BindShortcuts, Activated; Session.Close on teardown. The
//! bus name is the desktop portal, or `bus_name` in the D-Bus fixture test.
//!
//! Registration is synchronous, as on the other hosts, so a bind waits for
//! the portal's answer on a nested run of GLib's loop: the app keeps drawing
//! and handling input while the person confirms the chord. A shortcut's id
//! is its trigger (`CTRL+ALT+k`), so a portal that remembers bindings from
//! an earlier launch remembers the same chord under the same id.
const std = @import("std");
const gio = @import("gio.zig");
const model = @import("global_shortcuts_model.zig");
const Shortcut = @import("../ui/input.zig").Shortcut;

const Callback = model.Callback;

pub const desktop_path: [*:0]const u8 = "/org/freedesktop/portal/desktop";
pub const desktop_name: [:0]const u8 = "org.freedesktop.portal.Desktop";
const iface: [*:0]const u8 = "org.freedesktop.portal.GlobalShortcuts";
const request_iface: [*:0]const u8 = "org.freedesktop.portal.Request";
const session_iface: [*:0]const u8 = "org.freedesktop.portal.Session";

/// Well-known name the client calls. Tests point it at a fixture.
pub var bus_name: [:0]const u8 = desktop_name;
/// How long a bind waits for the person to answer the portal's dialog. After
/// it the request is closed and the chord is unavailable. Tests shorten it.
pub var response_timeout_ms: c_uint = 120_000;
/// GDBus's own default: the portal may be started by the bus on first use.
const call_timeout_ms: c_int = -1;

const Trigger = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn of(s: Shortcut) ?Trigger {
        var t: Trigger = .{};
        // One byte kept for the terminating zero the bus wants.
        t.len = (model.portalTrigger(s, t.buf[0 .. t.buf.len - 1]) orelse return null).len;
        t.buf[t.len] = 0;
        return t;
    }

    fn slice(t: *const Trigger) [:0]const u8 {
        return t.buf[0..t.len :0];
    }
};

const Entry = struct {
    callback: Callback,
    trigger: Trigger,
};

const Wait = struct {
    done: bool = false,
    code: u32 = 2,
    results: ?*anyopaque = null,
};

const Timer = struct {
    fired: bool = false,

    fn fire(ctx: ?*anyopaque) callconv(.c) c_int {
        const t: *Timer = @ptrCast(@alignCast(ctx));
        t.fired = true;
        return 0;
    }
};

pub const Client = struct {
    conn: ?*anyopaque = null,
    session_path: ?[:0]u8 = null,
    activated_sub: c_uint = 0,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    tokens: u32 = 0,
    gpa: std.mem.Allocator = std.heap.page_allocator,
    /// A bind is waiting for the portal: another bind is refused until it ends.
    busy: bool = false,
    /// The app's quit flag (`App.stopping`): set, a wait for the portal ends
    /// at once, so a quit while the dialog is open doesn't keep the process.
    quitting: ?*const bool = null,

    pub fn bind(self: *Client, gpa: std.mem.Allocator, id: u32, shortcut: Shortcut, callback: Callback) !void {
        const trigger = Trigger.of(shortcut) orelse return error.UnsupportedShortcut;
        if (self.find(trigger.slice()) != null) return error.ShortcutUnavailable;
        if (self.busy) return error.ShortcutUnavailable;
        self.gpa = gpa;
        try self.entries.put(gpa, id, .{ .callback = callback, .trigger = trigger });
        self.ensureBus() catch |e| {
            _ = self.entries.remove(id);
            return e;
        };
        self.rebind(trigger.slice()) catch |e| {
            _ = self.entries.remove(id);
            // Those unregistered while the portal was asked may have been the last.
            if (self.entries.count() == 0) self.closeSession(gpa);
            return e;
        };
    }

    /// Drops `id`. The others are bound again on a new session, so the
    /// compositor lets the chord go; with none left the session closes.
    pub fn unbind(self: *Client, gpa: std.mem.Allocator, id: u32) void {
        _ = self.entries.fetchRemove(id) orelse return;
        // A bind waiting on the portal ends with its own session: this
        // chord is no longer called, and goes with the next one.
        if (self.busy) return;
        if (self.entries.count() == 0) return self.closeSession(gpa);
        // Refused or failed, the old session stays: the chord is not called.
        self.rebind(null) catch {};
    }

    pub fn contains(self: *const Client, id: u32) bool {
        return self.entries.contains(id);
    }

    pub fn deinit(self: *Client, gpa: std.mem.Allocator) void {
        self.closeSession(gpa);
        if (self.activated_sub != 0) {
            if (self.conn) |c| gio.api.g_dbus_connection_signal_unsubscribe(c, self.activated_sub);
            self.activated_sub = 0;
        }
        if (self.conn) |c| gio.api.g_object_unref(c);
        self.entries.deinit(gpa);
        self.* = .{};
    }

    /// Calls the registration `shortcut_id` names, when `session` is the
    /// current one: an old session's keys, or a chord since dropped, do nothing.
    pub fn dispatchActivated(self: *Client, session: []const u8, shortcut_id: []const u8) void {
        const current = self.session_path orelse return;
        if (!std.mem.eql(u8, current, session)) return;
        const id = self.find(shortcut_id) orelse return;
        // The callback may unregister: nothing of the entry is used after it.
        const callback = self.entries.get(id).?.callback;
        callback.func(callback.ctx);
    }

    fn stopping(self: *const Client) bool {
        const q = self.quitting orelse return false;
        return q.*;
    }

    fn find(self: *const Client, trigger: []const u8) ?u32 {
        var it = self.entries.iterator();
        while (it.next()) |kv| if (std.mem.eql(u8, kv.value_ptr.trigger.slice(), trigger)) return kv.key_ptr.*;
        return null;
    }

    fn ensureBus(self: *Client) !void {
        if (self.conn != null) return;
        if (!gio.ready()) return error.GlobalShortcutsUnsupported;
        var err: ?*anyopaque = null;
        const conn = gio.api.g_bus_get_sync(gio.session_bus, null, &err) orelse {
            if (err) |e| gio.api.g_error_free(e);
            return error.GlobalShortcutsUnsupported;
        };
        self.conn = conn;
        self.activated_sub = gio.api.g_dbus_connection_signal_subscribe(conn, bus_name.ptr, iface, "Activated", desktop_path, null, gio.signal_flags, onActivated, self, null);
    }

    /// Binds every entry on a new session, then closes the old one. With
    /// `want`, the portal must have bound that trigger.
    fn rebind(self: *Client, want: ?[]const u8) !void {
        // Quitting, before `run` or during it: the portal isn't asked.
        if (self.stopping()) return error.ShortcutUnavailable;
        self.busy = true;
        defer self.busy = false;
        const new_session = try self.createSession();
        errdefer self.dropPath(new_session);
        try self.bindOn(new_session, want);
        self.closeSession(self.gpa);
        self.session_path = new_session;
        // Every registration went while the portal was asked.
        if (self.entries.count() == 0) self.closeSession(self.gpa);
    }

    fn createSession(self: *Client) ![:0]u8 {
        var handle_z: [16]u8 = undefined;
        var session_z: [16]u8 = undefined;
        const handle_s = std.fmt.bufPrintSentinel(&handle_z, "n{d}", .{self.nextToken()}, 0) catch unreachable;
        const session_s = std.fmt.bufPrintSentinel(&session_z, "s{d}", .{self.nextToken()}, 0) catch unreachable;
        const opts = gio.Array.init("a{sv}");
        opts.add(gio.dictEntry(gio.str("handle_token"), gio.str(handle_s)));
        opts.add(gio.dictEntry(gio.str("session_handle_token"), gio.str(session_s)));
        const results = try self.call("CreateSession", gio.api.g_variant_new("(@a{sv})", opts.end()), handle_s);
        defer gio.unref(results);
        return dictStrDup(self.gpa, results, "session_handle") orelse error.ShortcutUnavailable;
    }

    fn bindOn(self: *Client, session: [:0]const u8, want: ?[]const u8) !void {
        var handle_z: [16]u8 = undefined;
        const handle_s = std.fmt.bufPrintSentinel(&handle_z, "b{d}", .{self.nextToken()}, 0) catch unreachable;
        const opts = gio.Array.init("a{sv}");
        opts.add(gio.dictEntry(gio.str("handle_token"), gio.str(handle_s)));
        const params = gio.api.g_variant_new("(o@a(sa{sv})s@a{sv})", session.ptr, self.shortcutsVariant(), @as([*:0]const u8, ""), opts.end());
        const results = try self.call("BindShortcuts", params, handle_s);
        defer gio.unref(results);
        if (want) |w| if (!boundIn(results, w)) return error.ShortcutUnavailable;
    }

    fn shortcutsVariant(self: *Client) ?*anyopaque {
        const a = gio.Array.init("a(sa{sv})");
        var it = self.entries.valueIterator();
        while (it.next()) |e| {
            const opts = gio.Array.init("a{sv}");
            opts.add(gio.dictEntry(gio.str("description"), gio.str(e.trigger.slice())));
            opts.add(gio.dictEntry(gio.str("preferred_trigger"), gio.str(e.trigger.slice())));
            a.add(gio.api.g_variant_new("(s@a{sv})", e.trigger.slice().ptr, opts.end()));
        }
        return a.end();
    }

    /// Calls `method`, then waits for its Request's Response, subscribed to
    /// before the call so an early answer is not missed. Returns the
    /// results (owned); a refusal, no answer in time, or the app quitting is
    /// ShortcutUnavailable, and a portal without GlobalShortcuts
    /// GlobalShortcutsUnsupported. The waits run GLib's loop, nested: a quit
    /// made meanwhile marks the app's own loop, which ends once this returns.
    fn call(self: *Client, method: [*:0]const u8, params: ?*anyopaque, handle_token: [*:0]const u8) !?*anyopaque {
        const conn = self.conn orelse return error.GlobalShortcutsUnsupported;
        const path = try self.requestPath(handle_token);
        defer self.gpa.free(path);
        var wait: Wait = .{};
        const sub = gio.api.g_dbus_connection_signal_subscribe(conn, bus_name.ptr, request_iface, "Response", path.ptr, null, gio.signal_flags, onResponse, &wait, null);
        defer gio.api.g_dbus_connection_signal_unsubscribe(conn, sub);
        const cancellable = gio.api.g_cancellable_new();
        defer gio.api.g_object_unref(cancellable);
        // Asynchronous, so the loop runs meanwhile (the fixture answers on it).
        var c = Call{ .conn = conn };
        gio.api.g_dbus_connection_call(conn, bus_name.ptr, desktop_path, iface, method, params, null, gio.no_flags, call_timeout_ms, cancellable, @ptrCast(&onCallDone), &c);
        // GDBus always finishes the call (cancelled on quit, timed out at
        // worst), and `c` must outlive it: the wait ends only then.
        var cancelled = false;
        while (!c.done) {
            if (!cancelled and self.stopping()) {
                gio.api.g_cancellable_cancel(cancellable);
                cancelled = true;
            }
            _ = gio.api.g_main_context_iteration(null, 1);
        }
        if (c.err) |e| {
            const ge: *const extern struct { domain: u32, code: c_int, message: [*:0]u8 } = @ptrCast(@alignCast(e));
            if (!cancelled) std.log.scoped(.nanoui).warn("global shortcut portal {s}: {s}", .{ method, std.mem.span(ge.message) });
            gio.api.g_error_free(e);
            // The portal opens its dialog before it replies, so a call given
            // up on may have left one. Its request is at the path asked for,
            // and Close arrives after the call: both go on one connection.
            if (cancelled and !wait.done) closeAt(conn, path, request_iface);
            gio.unref(wait.results);
            return if (cancelled) error.ShortcutUnavailable else error.GlobalShortcutsUnsupported;
        }
        gio.unref(c.reply);
        var timer: Timer = .{};
        const source = gio.api.g_timeout_add(response_timeout_ms, Timer.fire, &timer);
        defer if (!timer.fired) {
            _ = gio.api.g_source_remove(source);
        };
        while (!wait.done and !timer.fired and !self.stopping()) _ = gio.api.g_main_context_iteration(null, 1);
        if (!wait.done) {
            // Unanswered: take the dialog down rather than leave it open.
            closeAt(conn, path, request_iface);
            return error.ShortcutUnavailable;
        }
        if (wait.code != 0) {
            gio.unref(wait.results);
            return error.ShortcutUnavailable;
        }
        return wait.results;
    }

    fn requestPath(self: *Client, handle_token: [*:0]const u8) ![:0]u8 {
        var tok_buf: [64]u8 = undefined;
        const tok = senderToken(self.conn, &tok_buf);
        return self.gpa.printSentinel("/org/freedesktop/portal/desktop/request/{s}/{s}", .{ tok, std.mem.span(handle_token) }, 0);
    }

    fn closeSession(self: *Client, gpa: std.mem.Allocator) void {
        const path = self.session_path orelse return;
        self.session_path = null;
        closeAt(self.conn, path, session_iface);
        gpa.free(path);
    }

    fn dropPath(self: *Client, path: [:0]u8) void {
        closeAt(self.conn, path, session_iface);
        self.gpa.free(path);
    }

    fn nextToken(self: *Client) u32 {
        self.tokens +%= 1;
        return self.tokens;
    }
};

const Call = struct {
    conn: ?*anyopaque,
    done: bool = false,
    reply: ?*anyopaque = null,
    err: ?*anyopaque = null,
};

fn onCallDone(_: ?*anyopaque, result: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const c: *Call = @ptrCast(@alignCast(user_data orelse return));
    c.reply = gio.api.g_dbus_connection_call_finish(c.conn, result, &c.err);
    c.done = true;
}

/// `Close` on a session or a request, sent without waiting: it is called on
/// teardown too, where nothing may run the loop.
fn closeAt(conn: ?*anyopaque, path: [:0]const u8, interface: [*:0]const u8) void {
    const c = conn orelse return;
    gio.api.g_dbus_connection_call(c, bus_name.ptr, path.ptr, interface, "Close", null, null, gio.no_flags, call_timeout_ms, null, null, null);
}

fn onResponse(_: ?*anyopaque, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, params: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const w: *Wait = @ptrCast(@alignCast(user_data orelse return));
    if (w.done) return;
    w.code = gio.firstU32(params);
    w.results = gio.child(params, 1);
    w.done = true;
}

fn onActivated(_: ?*anyopaque, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, params: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const self: *Client = @ptrCast(@alignCast(user_data orelse return));
    // Both strings point into `params`, which outlives this call.
    self.dispatchActivated(gio.stringAt(params, 0), gio.stringAt(params, 1));
}

fn senderToken(conn: ?*anyopaque, buf: []u8) []const u8 {
    const unique = gio.api.g_dbus_connection_get_unique_name(conn) orelse return "_";
    return senderTokenOf(std.mem.span(unique), buf);
}

/// A unique name as request and session paths carry it: the leading colon
/// dropped and each dot an underscore (`:1.42` is `1_42`).
pub fn senderTokenOf(unique: []const u8, buf: []u8) []const u8 {
    const name = if (std.mem.startsWith(u8, unique, ":")) unique[1..] else unique;
    const n = @min(name.len, buf.len);
    for (name[0..n], buf[0..n]) |c, *o| o.* = if (c == '.') '_' else c;
    return buf[0..n];
}

/// Whether a BindShortcuts result's `shortcuts` (`a(sa{sv})`) holds `id`.
fn boundIn(results: ?*anyopaque, id: []const u8) bool {
    const list = dictValue(results, "shortcuts") orelse return false;
    defer gio.unref(list);
    const n = gio.api.g_variant_n_children(list);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = gio.child(list, i) orelse continue;
        defer gio.unref(e);
        if (std.mem.eql(u8, gio.stringAt(e, 0), id)) return true;
    }
    return false;
}

/// The value under `key` in an `a{sv}`, unwrapped (owned).
fn dictValue(v: ?*anyopaque, key: []const u8) ?*anyopaque {
    const n = gio.api.g_variant_n_children(v orelse return null);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = gio.child(v, i) orelse continue;
        defer gio.unref(e);
        if (!std.mem.eql(u8, gio.stringAt(e, 0), key)) continue;
        const wrapped = gio.child(e, 1) orelse return null;
        defer gio.unref(wrapped);
        return gio.api.g_variant_get_variant(wrapped);
    }
    return null;
}

fn dictStrDup(gpa: std.mem.Allocator, v: ?*anyopaque, key: []const u8) ?[:0]u8 {
    const inner = dictValue(v, key) orelse return null;
    defer gio.unref(inner);
    return gpa.dupeSentinel(u8, gio.string(inner), 0) catch null;
}

test "the portal's sender token drops the colon and swaps dots; triggers are ids" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1_42", senderTokenOf(":1.42", &buf));
    try std.testing.expectEqualStrings("1_42_7", senderTokenOf(":1.42.7", &buf));
    const t = Trigger.of(.{ .key = 'K', .ctrl = true, .alt = true }).?;
    try std.testing.expectEqualStrings("CTRL+ALT+k", t.slice());
    try std.testing.expectEqual(@as(u8, 0), t.buf[t.len]);
    try std.testing.expectEqual(@as(?Trigger, null), Trigger.of(.{ .key = 'k' }));
}
