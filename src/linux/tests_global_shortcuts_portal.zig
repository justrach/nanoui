//! A D-Bus fixture for `org.freedesktop.portal.GlobalShortcuts`: CreateSession,
//! BindShortcuts, Activated, Session.Close. Talks on a private well-known name
//! so a real portal on the session bus is never stolen or prompted.
const std = @import("std");
const gio = @import("gio.zig");
const portal = @import("global_shortcuts_portal.zig");
const shortcuts = @import("global_shortcuts.zig");
const Shortcut = @import("../ui/input.zig").Shortcut;

const test_name: [:0]const u8 = "org.nanoui.Test.Portal";
const desktop_path = portal.desktop_path;

const xml =
    \\<node>
    \\ <interface name="org.freedesktop.portal.GlobalShortcuts">
    \\  <method name="CreateSession">
    \\   <arg type="a{sv}" name="options" direction="in"/>
    \\   <arg type="o" name="handle" direction="out"/>
    \\  </method>
    \\  <method name="BindShortcuts">
    \\   <arg type="o" name="session_handle" direction="in"/>
    \\   <arg type="a(sa{sv})" name="shortcuts" direction="in"/>
    \\   <arg type="s" name="parent_window" direction="in"/>
    \\   <arg type="a{sv}" name="options" direction="in"/>
    \\   <arg type="o" name="request_handle" direction="out"/>
    \\  </method>
    \\  <signal name="Activated">
    \\   <arg type="o" name="session_handle"/>
    \\   <arg type="s" name="shortcut_id"/>
    \\   <arg type="t" name="timestamp"/>
    \\   <arg type="a{sv}" name="options"/>
    \\  </signal>
    \\  <property name="version" type="u" access="read"/>
    \\ </interface>
    \\</node>
;

const session_xml =
    \\<node>
    \\ <interface name="org.freedesktop.portal.Session">
    \\  <method name="Close"/>
    \\ </interface>
    \\</node>
;

fn dupeZ(gpa: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const z = try gpa.alloc(u8, s.len + 1);
    @memcpy(z[0..s.len], s);
    z[s.len] = 0;
    return z[0..s.len :0];
}

const Fixture = struct {
    gpa: std.mem.Allocator,
    conn: ?*anyopaque,
    info: ?*anyopaque = null,
    session_info: ?*anyopaque = null,
    reg: c_uint = 0,
    session_reg: c_uint = 0,
    session_path: ?[:0]u8 = null,
    bound_id: ?[]u8 = null,
    closed: bool = false,
};

fn optionStr(options: ?*anyopaque, key: []const u8, buf: []u8) []const u8 {
    const n = gio.api.g_variant_n_children(options orelse return "");
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e = gio.child(options, i) orelse continue;
        defer gio.unref(e);
        if (!std.mem.eql(u8, gio.stringAt(e, 0), key)) continue;
        const wrapped = gio.child(e, 1) orelse return "";
        defer gio.unref(wrapped);
        const inner = gio.api.g_variant_get_variant(wrapped) orelse return "";
        defer gio.unref(inner);
        const s = gio.string(inner);
        const copy_len = @min(s.len, buf.len);
        @memcpy(buf[0..copy_len], s[0..copy_len]);
        return buf[0..copy_len];
    }
    return "";
}

fn senderTok(sender: [*:0]const u8, buf: []u8) []u8 {
    var n: usize = 0;
    for (std.mem.span(sender)) |c| {
        if (n >= buf.len) break;
        buf[n] = if (c == ':' or c == '.') '_' else c;
        n += 1;
    }
    return buf[0..n];
}

fn requestPath(sender: [*:0]const u8, handle: []const u8, buf: []u8) ![*:0]u8 {
    var tok_buf: [64]u8 = undefined;
    const tok = senderTok(sender, &tok_buf);
    const path = try std.fmt.bufPrintSentinel(buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ tok, handle }, 0);
    return path.ptr;
}

fn emitResponse(f: *Fixture, path: [*:0]const u8, results: ?*anyopaque) void {
    var err: ?*anyopaque = null;
    _ = gio.api.g_dbus_connection_emit_signal(
        f.conn,
        null,
        path,
        "org.freedesktop.portal.Request",
        "Response",
        gio.api.g_variant_new("(u@a{sv})", @as(u32, 0), results),
        &err,
    );
    if (err) |e| gio.api.g_error_free(e);
}

fn onMethod(conn: ?*anyopaque, sender: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, member: [*:0]const u8, params: ?*anyopaque, invocation: *anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const f: *Fixture = @ptrCast(@alignCast(user_data orelse return));
    const m = std.mem.span(member);
    if (std.mem.eql(u8, m, "CreateSession")) return createSession(f, conn, sender, params, invocation);
    if (std.mem.eql(u8, m, "BindShortcuts")) return bindShortcuts(f, sender, params, invocation);
    gio.api.g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "unknown");
}

fn createSession(f: *Fixture, conn: ?*anyopaque, sender: [*:0]const u8, params: ?*anyopaque, invocation: *anyopaque) void {
    const options = gio.child(params, 0);
    defer gio.unref(options);
    var handle_buf: [32]u8 = undefined;
    var session_buf: [32]u8 = undefined;
    const handle = optionStr(options, "handle_token", &handle_buf);
    const session_tok = optionStr(options, "session_handle_token", &session_buf);
    var tok_buf: [64]u8 = undefined;
    const tok = senderTok(sender, &tok_buf);
    var path_buf: [192]u8 = undefined;
    const req = requestPath(sender, if (handle.len == 0) "x" else handle, &path_buf) catch {
        return gio.api.g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.Failed", "path");
    };
    var sess_buf: [192]u8 = undefined;
    const sess = std.fmt.bufPrintSentinel(&sess_buf, "/org/freedesktop/portal/desktop/session/{s}/{s}", .{ tok, if (session_tok.len == 0) "s" else session_tok }, 0) catch {
        return gio.api.g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.Failed", "session");
    };
    if (f.session_path) |old| f.gpa.free(old);
    f.session_path = dupeZ(f.gpa, sess) catch null;
    if (f.session_reg != 0) {
        _ = gio.api.g_dbus_connection_unregister_object(conn, f.session_reg);
        f.session_reg = 0;
    }
    if (f.session_info) |info| {
        var err: ?*anyopaque = null;
        const iface = gio.api.g_dbus_node_info_lookup_interface(info, "org.freedesktop.portal.Session");
        if (iface) |i| f.session_reg = gio.api.g_dbus_connection_register_object(conn, sess, i, &session_vtable, f, null, &err);
        if (err) |e| gio.api.g_error_free(e);
    }
    gio.api.g_dbus_method_invocation_return_value(invocation, gio.api.g_variant_new("(o)", req));
    const results = gio.Array.init("a{sv}");
    results.add(gio.dictEntry(gio.str("session_handle"), gio.str(sess)));
    emitResponse(f, req, results.end());
}

fn bindShortcuts(f: *Fixture, sender: [*:0]const u8, params: ?*anyopaque, invocation: *anyopaque) void {
    const options = gio.child(params, 3);
    defer gio.unref(options);
    var handle_buf: [32]u8 = undefined;
    const handle = optionStr(options, "handle_token", &handle_buf);
    var path_buf: [192]u8 = undefined;
    const req = requestPath(sender, if (handle.len == 0) "x" else handle, &path_buf) catch {
        return gio.api.g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.Failed", "path");
    };
    const shortcuts_in = gio.child(params, 1);
    defer gio.unref(shortcuts_in);
    if (f.bound_id) |old| f.gpa.free(old);
    f.bound_id = null;
    if (gio.api.g_variant_n_children(shortcuts_in) > 0) {
        const first = gio.child(shortcuts_in, 0);
        defer gio.unref(first);
        f.bound_id = f.gpa.dupe(u8, gio.stringAt(first, 0)) catch null;
    }
    gio.api.g_dbus_method_invocation_return_value(invocation, gio.api.g_variant_new("(o)", req));
    const out = gio.Array.init("a(sa{sv})");
    if (f.bound_id) |id| {
        var id_z: [64]u8 = undefined;
        const id_s = std.fmt.bufPrintSentinel(&id_z, "{s}", .{id}, 0) catch return;
        const props = gio.Array.init("a{sv}");
        props.add(gio.dictEntry(gio.str("description"), gio.str("nanoui")));
        props.add(gio.dictEntry(gio.str("trigger_description"), gio.str("test")));
        out.add(gio.api.g_variant_new("(s@a{sv})", id_s.ptr, props.end()));
    }
    const results = gio.Array.init("a{sv}");
    results.add(gio.dictEntry(gio.str("shortcuts"), out.end() orelse gio.Array.init("a(sa{sv})").end()));
    emitResponse(f, req, results.end());
}

fn onProperty(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, name: [*:0]const u8, err: *?*anyopaque, _: ?*anyopaque) callconv(.c) ?*anyopaque {
    if (std.mem.eql(u8, std.mem.span(name), "version")) return gio.api.g_variant_new_uint32(2);
    gio.api.g_set_error_literal(err, gio.api.g_quark_from_static_string("nanoui-portal"), 0, "no such property");
    return null;
}

fn onSession(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, member: [*:0]const u8, _: ?*anyopaque, invocation: *anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const f: *Fixture = @ptrCast(@alignCast(user_data orelse return));
    if (std.mem.eql(u8, std.mem.span(member), "Close")) f.closed = true;
    gio.api.g_dbus_method_invocation_return_value(invocation, null);
}

const portal_vtable = gio.VTable{ .method_call = onMethod, .get_property = onProperty };
const session_vtable = gio.VTable{ .method_call = onSession };

fn emitActivated(f: *Fixture, id: []const u8) void {
    const session = f.session_path orelse return;
    var id_z: [64]u8 = undefined;
    const id_s = std.fmt.bufPrintSentinel(&id_z, "{s}", .{id}, 0) catch return;
    var err: ?*anyopaque = null;
    _ = gio.api.g_dbus_connection_emit_signal(
        f.conn,
        null,
        desktop_path,
        "org.freedesktop.portal.GlobalShortcuts",
        "Activated",
        gio.api.g_variant_new("(ost@a{sv})", session.ptr, id_s.ptr, @as(u64, 0), gio.Array.init("a{sv}").end()),
        &err,
    );
    if (err) |e| gio.api.g_error_free(e);
}

fn startFixture(f: *Fixture) !void {
    if (!gio.ready()) return error.SkipZigTest;
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return error.SkipZigTest;
    var err: ?*anyopaque = null;
    const conn = gio.api.g_bus_get_sync(gio.session_bus, null, &err) orelse {
        if (err) |e| gio.api.g_error_free(e);
        return error.SkipZigTest;
    };
    const claimed = gio.api.g_dbus_connection_call_sync(
        conn,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "RequestName",
        gio.api.g_variant_new("(su)", test_name.ptr, @as(c_uint, 4)),
        null,
        gio.no_flags,
        gio.timeout_ms,
        null,
        &err,
    ) orelse {
        gio.api.g_object_unref(conn);
        if (err) |e| gio.api.g_error_free(e);
        return error.SkipZigTest;
    };
    defer gio.unref(claimed);
    if (gio.firstU32(claimed) != 1) {
        gio.api.g_object_unref(conn);
        return error.SkipZigTest;
    }
    const info = gio.api.g_dbus_node_info_new_for_xml(xml, &err) orelse {
        gio.api.g_object_unref(conn);
        return error.SkipZigTest;
    };
    const session_info = gio.api.g_dbus_node_info_new_for_xml(session_xml, &err) orelse {
        gio.api.g_dbus_node_info_unref(info);
        gio.api.g_object_unref(conn);
        return error.SkipZigTest;
    };
    const iface = gio.api.g_dbus_node_info_lookup_interface(info, "org.freedesktop.portal.GlobalShortcuts") orelse {
        gio.api.g_dbus_node_info_unref(session_info);
        gio.api.g_dbus_node_info_unref(info);
        gio.api.g_object_unref(conn);
        return error.SkipZigTest;
    };
    f.conn = conn;
    f.info = info;
    f.session_info = session_info;
    f.reg = gio.api.g_dbus_connection_register_object(conn, desktop_path, iface, &portal_vtable, f, null, &err);
    if (f.reg == 0) {
        if (err) |e| gio.api.g_error_free(e);
        stopFixture(f);
        return error.SkipZigTest;
    }
}

fn stopFixture(f: *Fixture) void {
    if (f.session_reg != 0) _ = gio.api.g_dbus_connection_unregister_object(f.conn, f.session_reg);
    if (f.reg != 0) _ = gio.api.g_dbus_connection_unregister_object(f.conn, f.reg);
    if (f.session_info) |i| gio.api.g_dbus_node_info_unref(i);
    if (f.info) |i| gio.api.g_dbus_node_info_unref(i);
    if (f.session_path) |p| f.gpa.free(p);
    if (f.bound_id) |id| f.gpa.free(id);
    if (f.conn) |c| {
        gio.api.g_dbus_connection_call(
            c,
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "ReleaseName",
            gio.api.g_variant_new("(s)", test_name.ptr),
            null,
            gio.no_flags,
            gio.timeout_ms,
            null,
            null,
            null,
        );
        gio.api.g_object_unref(c);
    }
    f.* = .{ .gpa = f.gpa, .conn = null };
}

test "the GlobalShortcuts portal binds through a D-Bus fixture and Activated calls once" {
    const gpa = std.testing.allocator;
    var f: Fixture = .{ .gpa = gpa, .conn = null };
    try startFixture(&f);
    defer stopFixture(&f);
    const prev = portal.bus_name;
    portal.bus_name = test_name;
    defer portal.bus_name = prev;

    const Probe = struct {
        calls: usize = 0,
        fn call(ctx: ?*anyopaque) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            p.calls += 1;
        }
    };
    var probe: Probe = .{};
    const chord: Shortcut = .{ .key = Shortcut.f(10), .ctrl = true, .alt = true };
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    const first = try owner.register(gpa, .portal, chord, .{ .ctx = &probe, .func = Probe.call });
    try std.testing.expect(f.session_path != null);
    try std.testing.expect(f.bound_id != null);

    emitActivated(&f, f.bound_id.?);
    var spins: usize = 0;
    while (probe.calls == 0 and spins < 200) : (spins += 1) _ = gio.api.g_main_context_iteration(null, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);

    emitActivated(&f, f.bound_id.?);
    spins = 0;
    while (probe.calls < 2 and spins < 200) : (spins += 1) _ = gio.api.g_main_context_iteration(null, 1);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, .{ .ctx = &probe, .func = Probe.call }));
    owner.unregister(first);
    spins = 0;
    while (!f.closed and spins < 200) : (spins += 1) _ = gio.api.g_main_context_iteration(null, 1);
    try std.testing.expect(f.closed);
}

test "GNOME's GlobalShortcuts portal names CreateSession, BindShortcuts and Activated" {
    if (!gio.ready()) return error.SkipZigTest;
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return error.SkipZigTest;
    const desktop = std.c.getenv("XDG_CURRENT_DESKTOP");
    const gnome = if (desktop) |d| std.mem.indexOf(u8, std.mem.span(d), "GNOME") != null else false;
    var err: ?*anyopaque = null;
    const conn = gio.api.g_bus_get_sync(gio.session_bus, null, &err) orelse {
        if (err) |e| gio.api.g_error_free(e);
        if (gnome) return error.NoSessionBus;
        return error.SkipZigTest;
    };
    defer gio.api.g_object_unref(conn);
    const owned = gio.api.g_dbus_connection_call_sync(
        conn,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner",
        gio.api.g_variant_new("(s)", portal.desktop_name.ptr),
        null,
        gio.no_flags,
        gio.timeout_ms,
        null,
        &err,
    ) orelse {
        if (err) |e| gio.api.g_error_free(e);
        if (gnome) return error.NoPortal;
        return error.SkipZigTest;
    };
    defer gio.unref(owned);
    const flag = gio.child(owned, 0) orelse return error.SkipZigTest;
    defer gio.unref(flag);
    if (!gio.boolean(flag)) {
        if (gnome) return error.NoPortal;
        return error.SkipZigTest;
    }
    const xml_reply = gio.api.g_dbus_connection_call_sync(
        conn,
        portal.desktop_name.ptr,
        desktop_path,
        "org.freedesktop.DBus.Introspectable",
        "Introspect",
        null,
        null,
        gio.no_flags,
        gio.timeout_ms,
        null,
        &err,
    ) orelse {
        if (err) |e| gio.api.g_error_free(e);
        if (gnome) return error.NoPortal;
        return error.SkipZigTest;
    };
    defer gio.unref(xml_reply);
    const body = gio.stringAt(xml_reply, 0);
    try std.testing.expect(std.mem.indexOf(u8, body, "org.freedesktop.portal.GlobalShortcuts") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "CreateSession") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "BindShortcuts") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Activated") != null);
}
