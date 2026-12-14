//! Wayland global shortcuts through `org.freedesktop.portal.GlobalShortcuts`.
//! CreateSession, BindShortcuts, Activated; Session.Close on teardown. The
//! bus name is the desktop portal, or `bus_name` in the D-Bus fixture test.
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

const Entry = struct {
    callback: Callback,
    shortcut: Shortcut,
};

const Wait = struct {
    done: bool = false,
    code: u32 = 1,
    results: ?*anyopaque = null,
};

pub const Client = struct {
    conn: ?*anyopaque = null,
    session_path: ?[:0]u8 = null,
    activated_sub: c_uint = 0,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    tokens: u32 = 0,
    gpa: std.mem.Allocator = std.heap.page_allocator,

    pub fn bind(self: *Client, gpa: std.mem.Allocator, id: u32, shortcut: Shortcut, callback: Callback) !void {
        var trig: [64]u8 = undefined;
        if (model.portalTrigger(shortcut, &trig) == null) return error.UnsupportedShortcut;
        if (self.hasShortcut(shortcut)) return error.ShortcutUnavailable;
        self.gpa = gpa;
        try self.entries.put(gpa, id, .{ .callback = callback, .shortcut = shortcut });
        errdefer _ = self.entries.remove(id);
        try self.ensureBus();
        try self.rebind();
    }

    pub fn unbind(self: *Client, gpa: std.mem.Allocator, id: u32) void {
        _ = self.entries.fetchRemove(id) orelse return;
        if (self.entries.count() == 0) {
            self.closeSession(gpa);
            return;
        }
        self.rebind() catch {};
    }

    pub fn contains(self: *const Client, id: u32) bool {
        return self.entries.contains(id);
    }

    pub fn hasShortcut(self: *const Client, shortcut: Shortcut) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |e| {
            if (e.shortcut.key == shortcut.key and e.shortcut.ctrl == shortcut.ctrl and
                e.shortcut.alt == shortcut.alt and e.shortcut.shift == shortcut.shift)
                return true;
        }
        return false;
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

    pub fn dispatchActivated(self: *Client, shortcut_id: []const u8) void {
        const id = parseId(shortcut_id) orelse return;
        const e = self.entries.get(id) orelse return;
        e.callback.func(e.callback.ctx);
    }

    fn ensureBus(self: *Client) !void {
        if (self.conn != null) return;
        if (!gio.ready()) return error.GlobalShortcutsUnsupported;
        var err: ?*anyopaque = null;
        const conn = gio.api.g_bus_get_sync(gio.session_bus, null, &err) orelse {
            if (err) |e| gio.api.g_error_free(e);
            return error.GlobalShortcutsUnsupported;
        };
        if (!nameOwned(conn, bus_name)) {
            gio.api.g_object_unref(conn);
            return error.GlobalShortcutsUnsupported;
        }
        self.conn = conn;
        self.activated_sub = gio.api.g_dbus_connection_signal_subscribe(
            conn,
            bus_name.ptr,
            iface,
            "Activated",
            desktop_path,
            null,
            gio.signal_flags,
            onActivated,
            self,
            null,
        );
    }

    fn rebind(self: *Client) !void {
        const new_session = try self.createSession();
        errdefer self.freePath(new_session);
        try self.bindOn(new_session);
        self.closeSession(self.gpa);
        self.session_path = new_session;
    }

    fn createSession(self: *Client) ![:0]u8 {
        const handle = self.nextToken();
        const session_tok = self.nextToken();
        var handle_z: [16]u8 = undefined;
        var session_z: [16]u8 = undefined;
        const handle_s = std.fmt.bufPrintSentinel(&handle_z, "n{d}", .{handle}, 0) catch return error.ShortcutUnavailable;
        const session_s = std.fmt.bufPrintSentinel(&session_z, "s{d}", .{session_tok}, 0) catch return error.ShortcutUnavailable;
        const opts = gio.Array.init("a{sv}");
        opts.add(gio.dictEntry(gio.str("handle_token"), gio.str(handle_s)));
        opts.add(gio.dictEntry(gio.str("session_handle_token"), gio.str(session_s)));
        const results = try self.call("CreateSession", gio.api.g_variant_new("(@a{sv})", opts.end()), handle_s);
        defer gio.unref(results);
        return dictStrDup(self.gpa, results, "session_handle") orelse error.ShortcutUnavailable;
    }

    fn bindOn(self: *Client, session: [:0]const u8) !void {
        const handle = self.nextToken();
        var handle_z: [16]u8 = undefined;
        const handle_s = std.fmt.bufPrintSentinel(&handle_z, "b{d}", .{handle}, 0) catch return error.ShortcutUnavailable;
        const shortcuts = self.shortcutsVariant() orelse return error.ShortcutUnavailable;
        const opts = gio.Array.init("a{sv}");
        opts.add(gio.dictEntry(gio.str("handle_token"), gio.str(handle_s)));
        const results = try self.call(
            "BindShortcuts",
            gio.api.g_variant_new("(o@a(sa{sv})s@a{sv})", session.ptr, shortcuts, @as([*:0]const u8, ""), opts.end()),
            handle_s,
        );
        defer gio.unref(results);
    }

    fn shortcutsVariant(self: *Client) ?*anyopaque {
        const a = gio.Array.init("a(sa{sv})");
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            var id_buf: [32]u8 = undefined;
            const id = std.fmt.bufPrintSentinel(&id_buf, "nanoui-{d}", .{kv.key_ptr.*}, 0) catch continue;
            var trig_buf: [64]u8 = undefined;
            const trig = model.portalTrigger(kv.value_ptr.shortcut, &trig_buf) orelse continue;
            var trig_z: [65]u8 = undefined;
            const trig_s = std.fmt.bufPrintSentinel(&trig_z, "{s}", .{trig}, 0) catch continue;
            const opts = gio.Array.init("a{sv}");
            opts.add(gio.dictEntry(gio.str("description"), gio.str("nanoui")));
            opts.add(gio.dictEntry(gio.str("preferred_trigger"), gio.str(trig_s)));
            a.add(gio.api.g_variant_new("(s@a{sv})", id.ptr, opts.end()));
        }
        return a.end();
    }

    fn call(self: *Client, method: [*:0]const u8, params: ?*anyopaque, handle_token: [*:0]const u8) !?*anyopaque {
        const conn = self.conn orelse return error.GlobalShortcutsUnsupported;
        var wait: Wait = .{};
        const path = try self.requestPath(handle_token);
        defer self.gpa.free(path);
        const sub = gio.api.g_dbus_connection_signal_subscribe(
            conn,
            bus_name.ptr,
            request_iface,
            "Response",
            path.ptr,
            null,
            gio.signal_flags,
            onResponse,
            &wait,
            null,
        );
        defer gio.api.g_dbus_connection_signal_unsubscribe(conn, sub);
        // Async: call_sync on the same connection as the fixture deadlocks.
        var c = Call{ .conn = conn };
        gio.api.g_dbus_connection_call(
            conn,
            bus_name.ptr,
            desktop_path,
            iface,
            method,
            params,
            null,
            gio.no_flags,
            gio.timeout_ms,
            null,
            @ptrCast(&onCallDone),
            &c,
        );
        var spins: usize = 0;
        while ((!c.done or !wait.done) and spins < 5000) : (spins += 1)
            _ = gio.api.g_main_context_iteration(null, 1);
        if (c.err) |e| {
            const ge: *const extern struct { domain: u32, code: c_int, message: [*:0]u8 } = @ptrCast(@alignCast(e));
            std.log.scoped(.nanoui).warn("portal {s}: {s}", .{ method, std.mem.span(ge.message) });
            gio.api.g_error_free(e);
            if (c.reply) |r| gio.unref(r);
            if (wait.results) |r| gio.unref(r);
            return error.GlobalShortcutsUnsupported;
        }
        if (c.reply) |r| gio.unref(r) else return error.GlobalShortcutsUnsupported;
        if (!wait.done or wait.code != 0) {
            if (wait.results) |r| gio.unref(r);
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
        closeAt(self.conn, path);
        gpa.free(path);
    }

    fn freePath(self: *Client, path: [:0]u8) void {
        closeAt(self.conn, path);
        self.gpa.free(path);
    }

    fn nextToken(self: *Client) u32 {
        self.tokens += 1;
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

fn closeAt(conn: ?*anyopaque, path: [:0]const u8) void {
    const c = conn orelse return;
    var call_state = Call{ .conn = c };
    gio.api.g_dbus_connection_call(
        c,
        bus_name.ptr,
        path.ptr,
        session_iface,
        "Close",
        null,
        null,
        gio.no_flags,
        gio.timeout_ms,
        null,
        @ptrCast(&onCallDone),
        &call_state,
    );
    var spins: usize = 0;
    while (!call_state.done and spins < 5000) : (spins += 1) _ = gio.api.g_main_context_iteration(null, 1);
    if (call_state.err) |e| gio.api.g_error_free(e);
    if (call_state.reply) |r| gio.unref(r);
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
    self.dispatchActivated(gio.stringAt(params, 1));
}

fn parseId(s: []const u8) ?u32 {
    const prefix = "nanoui-";
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    return std.fmt.parseInt(u32, s[prefix.len..], 10) catch null;
}

fn senderToken(conn: ?*anyopaque, buf: []u8) []const u8 {
    const unique = gio.api.g_dbus_connection_get_unique_name(conn) orelse return "_";
    var n: usize = 0;
    for (std.mem.span(unique)) |c| {
        if (n >= buf.len) break;
        buf[n] = if (c == ':' or c == '.') '_' else c;
        n += 1;
    }
    return buf[0..n];
}

fn nameOwned(conn: ?*anyopaque, name: [:0]const u8) bool {
    var err: ?*anyopaque = null;
    const reply = gio.api.g_dbus_connection_call_sync(
        conn,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner",
        gio.api.g_variant_new("(s)", name.ptr),
        null,
        gio.no_flags,
        gio.timeout_ms,
        null,
        &err,
    ) orelse {
        if (err) |e| gio.api.g_error_free(e);
        return false;
    };
    defer gio.unref(reply);
    const child = gio.child(reply, 0) orelse return false;
    defer gio.unref(child);
    return gio.boolean(child);
}

fn dupeZ(gpa: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const z = try gpa.alloc(u8, s.len + 1);
    @memcpy(z[0..s.len], s);
    z[s.len] = 0;
    return z[0..s.len :0];
}

fn dictStrDup(gpa: std.mem.Allocator, v: ?*anyopaque, key: []const u8) ?[:0]u8 {
    const n = gio.api.g_variant_n_children(v orelse return null);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = gio.child(v, i) orelse continue;
        defer gio.unref(e);
        if (!std.mem.eql(u8, gio.stringAt(e, 0), key)) continue;
        const wrapped = gio.child(e, 1) orelse return null;
        defer gio.unref(wrapped);
        const inner = gio.api.g_variant_get_variant(wrapped) orelse return null;
        defer gio.unref(inner);
        return dupeZ(gpa, gio.string(inner)) catch null;
    }
    return null;
}

test "portal shortcut ids parse" {
    try std.testing.expectEqual(@as(?u32, 7), parseId("nanoui-7"));
    try std.testing.expectEqual(@as(?u32, null), parseId("other-7"));
    try std.testing.expectEqual(@as(?u32, null), parseId("nanoui-"));
}
