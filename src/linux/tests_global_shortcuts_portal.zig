//! A D-Bus fixture for `org.freedesktop.portal.GlobalShortcuts`: CreateSession,
//! BindShortcuts, Activated, Request.Close and Session.Close. Talks on a
//! private well-known name so a real portal on the session bus is never
//! stolen or prompted. Skipped without GIO or a session bus; with a bus
//! named, failing to reach it is a failure (CI runs under dbus-run-session).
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
    \\ </interface>
    \\ <interface name="org.freedesktop.portal.Session"><method name="Close"/></interface>
    \\ <interface name="org.freedesktop.portal.Request"><method name="Close"/></interface>
    \\</node>
;

/// How the fixture answers BindShortcuts. `silent` and `hang` leave the dialog
/// open, its request there to close: `silent` replies to the call, `hang` doesn't.
const Mode = enum { accept, refuse, silent, drop, hang };

const Fixture = struct {
    conn: ?*anyopaque = null,
    info: ?*anyopaque = null,
    reg: c_uint = 0,
    /// Objects registered for sessions and unanswered requests.
    objects: [16]c_uint = @splat(0),
    mode: Mode = .accept,
    sessions: usize = 0,
    /// The newest session and the ids bound on it.
    session: [192]u8 = undefined,
    session_len: usize = 0,
    bound: [4][64]u8 = undefined,
    bound_len: [4]usize = @splat(0),
    bound_count: usize = 0,
    session_closes: usize = 0,
    request_closes: usize = 0,
    /// BindShortcuts calls seen, and one never replied to (`hang`).
    binds: usize = 0,
    held: ?*anyopaque = null,

    fn sessionPath(f: *const Fixture) []const u8 {
        return f.session[0..f.session_len];
    }

    fn isBound(f: *const Fixture, id: []const u8) bool {
        for (0..f.bound_count) |i| if (std.mem.eql(u8, f.bound[i][0..f.bound_len[i]], id)) return true;
        return false;
    }

    fn keep(f: *Fixture, path: [*:0]const u8, name: [*:0]const u8) void {
        const i = gio.api.g_dbus_node_info_lookup_interface(f.info, name) orelse return;
        var err: ?*anyopaque = null;
        const id = gio.api.g_dbus_connection_register_object(f.conn, path, i, &close_vtable, f, null, &err);
        if (err) |e| gio.api.g_error_free(e);
        for (&f.objects) |*slot| if (slot.* == 0) {
            slot.* = id;
            return;
        };
    }
};

fn optionStr(options: ?*anyopaque, key: []const u8) []const u8 {
    const n = gio.api.g_variant_n_children(options orelse return "");
    for (0..n) |i| {
        const e = gio.child(options, i) orelse continue;
        defer gio.unref(e);
        if (!std.mem.eql(u8, gio.stringAt(e, 0), key)) continue;
        const wrapped = gio.child(e, 1) orelse return "";
        defer gio.unref(wrapped);
        const inner = gio.api.g_variant_get_variant(wrapped) orelse return "";
        defer gio.unref(inner);
        // Points into `options`, which the method call holds.
        return gio.string(inner);
    }
    return "";
}

/// `/org/freedesktop/portal/desktop/<kind>/<sender>/<token>`, as the spec has it.
fn objectPath(buf: []u8, kind: []const u8, sender: [*:0]const u8, token: []const u8) ![:0]u8 {
    var tok_buf: [64]u8 = undefined;
    const tok = portal.senderTokenOf(std.mem.span(sender), &tok_buf);
    return std.fmt.bufPrintSentinel(buf, "/org/freedesktop/portal/desktop/{s}/{s}/{s}", .{ kind, tok, token }, 0);
}

fn respond(f: *Fixture, path: [*:0]const u8, code: u32, results: ?*anyopaque) void {
    var err: ?*anyopaque = null;
    _ = gio.api.g_dbus_connection_emit_signal(f.conn, null, path, "org.freedesktop.portal.Request", "Response", gio.api.g_variant_new("(u@a{sv})", code, results), &err);
    if (err) |e| gio.api.g_error_free(e);
}

fn onMethod(_: ?*anyopaque, sender: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, member: [*:0]const u8, params: ?*anyopaque, invocation: *anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const f: *Fixture = @ptrCast(@alignCast(user_data orelse return));
    const m = std.mem.span(member);
    const options = gio.child(params, if (std.mem.eql(u8, m, "CreateSession")) 0 else 3);
    defer gio.unref(options);
    if (std.mem.eql(u8, m, "BindShortcuts")) f.binds += 1;
    var req_buf: [192]u8 = undefined;
    const req = objectPath(&req_buf, "request", sender, optionStr(options, "handle_token")) catch
        return gio.api.g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.Failed", "path");
    if (f.mode == .hang and std.mem.eql(u8, m, "BindShortcuts")) {
        f.keep(req.ptr, "org.freedesktop.portal.Request");
        f.held = invocation;
        return;
    }
    gio.api.g_dbus_method_invocation_return_value(invocation, gio.api.g_variant_new("(o)", req.ptr));
    if (std.mem.eql(u8, m, "CreateSession")) {
        const sess = objectPath(&f.session, "session", sender, optionStr(options, "session_handle_token")) catch return;
        f.session_len = sess.len;
        f.sessions += 1;
        f.keep(sess.ptr, "org.freedesktop.portal.Session");
        const results = gio.Array.init("a{sv}");
        results.add(gio.dictEntry(gio.str("session_handle"), gio.str(sess)));
        return respond(f, req.ptr, 0, results.end());
    }
    switch (f.mode) {
        .refuse => return respond(f, req.ptr, 1, gio.Array.init("a{sv}").end()),
        .silent => return f.keep(req.ptr, "org.freedesktop.portal.Request"),
        .accept, .drop, .hang => {},
    }
    const list = gio.child(params, 1);
    defer gio.unref(list);
    const n = gio.api.g_variant_n_children(list);
    const out = gio.Array.init("a(sa{sv})");
    f.bound_count = 0;
    for (0..n) |i| {
        if (f.mode == .drop and i == n - 1) break;
        const e = gio.child(list, i) orelse continue;
        defer gio.unref(e);
        var id_z: [64]u8 = undefined;
        const id = std.fmt.bufPrintSentinel(&id_z, "{s}", .{gio.stringAt(e, 0)}, 0) catch continue;
        if (f.bound_count < f.bound.len) {
            @memcpy(f.bound[f.bound_count][0..id.len], id);
            f.bound_len[f.bound_count] = id.len;
            f.bound_count += 1;
        }
        const props = gio.Array.init("a{sv}");
        props.add(gio.dictEntry(gio.str("trigger_description"), gio.str(id)));
        out.add(gio.api.g_variant_new("(s@a{sv})", id.ptr, props.end()));
    }
    const results = gio.Array.init("a{sv}");
    results.add(gio.dictEntry(gio.str("shortcuts"), out.end()));
    respond(f, req.ptr, 0, results.end());
}

fn onClose(_: ?*anyopaque, _: [*:0]const u8, _: [*:0]const u8, iface: [*:0]const u8, _: [*:0]const u8, _: ?*anyopaque, invocation: *anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const f: *Fixture = @ptrCast(@alignCast(user_data orelse return));
    if (std.mem.eql(u8, std.mem.span(iface), "org.freedesktop.portal.Session")) f.session_closes += 1 else f.request_closes += 1;
    gio.api.g_dbus_method_invocation_return_value(invocation, null);
}

const portal_vtable = gio.VTable{ .method_call = onMethod };
const close_vtable = gio.VTable{ .method_call = onClose };

fn activate(f: *Fixture, session: []const u8, id: []const u8) void {
    var s_z: [192]u8 = undefined;
    var id_z: [64]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&s_z, "{s}", .{session}, 0) catch return;
    const i = std.fmt.bufPrintSentinel(&id_z, "{s}", .{id}, 0) catch return;
    var err: ?*anyopaque = null;
    _ = gio.api.g_dbus_connection_emit_signal(f.conn, null, desktop_path, "org.freedesktop.portal.GlobalShortcuts", "Activated", gio.api.g_variant_new("(ost@a{sv})", s.ptr, i.ptr, @as(u64, 0), gio.Array.init("a{sv}").end()), &err);
    if (err) |e| gio.api.g_error_free(e);
}

/// Runs the loop until `done(ctx)`, or for three seconds at most.
fn spinUntil(ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) void {
    const Timer = struct {
        fired: bool = false,
        fn fire(t: ?*anyopaque) callconv(.c) c_int {
            @as(*@This(), @ptrCast(@alignCast(t))).fired = true;
            return 0;
        }
    };
    var timer: Timer = .{};
    const source = gio.api.g_timeout_add(3000, Timer.fire, &timer);
    while (!done(ctx) and !timer.fired) _ = gio.api.g_main_context_iteration(null, 1);
    if (!timer.fired) _ = gio.api.g_source_remove(source);
}

fn startFixture(f: *Fixture) !void {
    if (!gio.ready()) return error.SkipZigTest;
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return error.SkipZigTest;
    var err: ?*anyopaque = null;
    const conn = gio.api.g_bus_get_sync(gio.session_bus, null, &err) orelse {
        if (err) |e| gio.api.g_error_free(e);
        return error.NoSessionBus;
    };
    f.conn = conn;
    errdefer stopFixture(f);
    // DBUS_NAME_FLAG_DO_NOT_QUEUE; 1 is "now the primary owner".
    const claimed = gio.api.g_dbus_connection_call_sync(conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", gio.api.g_variant_new("(su)", test_name.ptr, @as(c_uint, 4)), null, gio.no_flags, gio.timeout_ms, null, &err) orelse {
        if (err) |e| gio.api.g_error_free(e);
        return error.RequestNameFailed;
    };
    defer gio.unref(claimed);
    if (gio.firstU32(claimed) != 1) return error.RequestNameFailed;
    f.info = gio.api.g_dbus_node_info_new_for_xml(xml, &err) orelse return error.BadXml;
    const iface = gio.api.g_dbus_node_info_lookup_interface(f.info, "org.freedesktop.portal.GlobalShortcuts") orelse return error.BadXml;
    f.reg = gio.api.g_dbus_connection_register_object(conn, desktop_path, iface, &portal_vtable, f, null, &err);
    if (err) |e| gio.api.g_error_free(e);
    if (f.reg == 0) return error.RegisterFailed;
}

fn stopFixture(f: *Fixture) void {
    if (f.held) |i| gio.api.g_dbus_method_invocation_return_dbus_error(i, "org.freedesktop.DBus.Error.Failed", "held");
    for (f.objects) |id| if (id != 0) {
        _ = gio.api.g_dbus_connection_unregister_object(f.conn, id);
    };
    if (f.reg != 0) _ = gio.api.g_dbus_connection_unregister_object(f.conn, f.reg);
    if (f.info) |i| gio.api.g_dbus_node_info_unref(i);
    if (f.conn) |c| {
        gio.api.g_dbus_connection_call(c, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReleaseName", gio.api.g_variant_new("(s)", test_name.ptr), null, gio.no_flags, gio.timeout_ms, null, null, null);
        gio.api.g_object_unref(c);
    }
    f.* = .{};
}

const Probe = struct {
    calls: usize = 0,
    fn call(ctx: ?*anyopaque) void {
        const p: *@This() = @ptrCast(@alignCast(ctx.?));
        p.calls += 1;
    }
    fn cb(p: *Probe) shortcuts.Callback {
        return .{ .ctx = p, .func = call };
    }
};

fn usePortal() void {
    portal.bus_name = test_name;
}

fn restorePortal() void {
    portal.bus_name = portal.desktop_name;
    portal.response_timeout_ms = 120_000;
}

test "the GlobalShortcuts portal binds, calls once per Activated, rebinds and closes" {
    const gpa = std.testing.allocator;
    var f: Fixture = .{};
    try startFixture(&f);
    defer stopFixture(&f);
    usePortal();
    defer restorePortal();

    var a: Probe = .{};
    var b: Probe = .{};
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    const first = try owner.register(gpa, .portal, .{ .key = Shortcut.f(10), .ctrl = true, .alt = true }, a.cb());
    try std.testing.expect(f.isBound("CTRL+ALT+F10"));
    const session1 = f.session;
    const session1_len = f.session_len;

    activate(&f, f.sessionPath(), "CTRL+ALT+F10");
    spinUntil(&a, struct {
        fn done(p: *Probe) bool {
            return p.calls >= 1;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    // The same chord again is taken.
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, .{ .key = Shortcut.f(10), .ctrl = true, .alt = true }, b.cb()));

    // A second chord: both bound on a new session, the first one closed.
    const second = try owner.register(gpa, .portal, .{ .key = 'K', .ctrl = true, .shift = true }, b.cb());
    try std.testing.expect(f.isBound("CTRL+ALT+F10") and f.isBound("CTRL+SHIFT+k"));
    try std.testing.expectEqual(@as(usize, 2), f.sessions);
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.session_closes >= 1;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 1), f.session_closes);
    // The old session's keys, and unknown ids, call nothing.
    activate(&f, session1[0..session1_len], "CTRL+ALT+F10");
    activate(&f, f.sessionPath(), "nanoui-1");
    activate(&f, f.sessionPath(), "CTRL+SHIFT+k");
    spinUntil(&b, struct {
        fn done(p: *Probe) bool {
            return p.calls >= 1;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    try std.testing.expectEqual(@as(usize, 1), b.calls);

    // Dropping one binds the other alone, so the compositor lets it go.
    owner.unregister(first);
    try std.testing.expect(!f.isBound("CTRL+ALT+F10") and f.isBound("CTRL+SHIFT+k"));
    try std.testing.expectEqual(@as(usize, 3), f.sessions);
    // The last one closes the session.
    owner.unregister(second);
    owner.unregister(second);
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.session_closes >= 3;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 3), f.session_closes);
}

test "the GlobalShortcuts portal: a refusal, no answer, or a chord left out is unavailable" {
    const gpa = std.testing.allocator;
    var f: Fixture = .{};
    try startFixture(&f);
    defer stopFixture(&f);
    usePortal();
    defer restorePortal();
    var p: Probe = .{};
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    const chord: Shortcut = .{ .key = Shortcut.f(9), .alt = true };

    f.mode = .refuse;
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));
    // Nothing kept: the session made for it is closed, and the chord is free.
    try std.testing.expectEqual(@as(usize, 0), owner.portal.entries.count());
    try std.testing.expect(owner.portal.session_path == null);

    f.mode = .drop;
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));

    f.mode = .silent;
    portal.response_timeout_ms = 50;
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.request_closes >= 1 and x.session_closes >= 3;
        }
    }.done);
    // The unanswered dialog is taken down, and each session made is closed.
    try std.testing.expectEqual(@as(usize, 1), f.request_closes);
    try std.testing.expectEqual(@as(usize, 3), f.session_closes);

    f.mode = .accept;
    const ok = try owner.register(gpa, .portal, chord, p.cb());
    try std.testing.expect(owner.portal.contains(ok.id));
}

test "the GlobalShortcuts portal: while a bind waits, another is refused and one may go" {
    const gpa = std.testing.allocator;
    var f: Fixture = .{};
    try startFixture(&f);
    defer stopFixture(&f);
    usePortal();
    defer restorePortal();
    var p: Probe = .{};
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    const first = try owner.register(gpa, .portal, .{ .key = 'j', .ctrl = true, .alt = true }, p.cb());

    // Meanwhile, from the loop the bind runs: a second bind, and the first let go.
    const During = struct {
        owner: *shortcuts.Registry,
        first: shortcuts.Registration,
        probe: *Probe,
        nested: anyerror!shortcuts.Registration = error.Unset,
        fn run(ctx: ?*anyopaque) callconv(.c) c_int {
            const d: *@This() = @ptrCast(@alignCast(ctx));
            d.nested = d.owner.register(std.testing.allocator, .portal, .{ .key = 'm', .ctrl = true, .alt = true }, d.probe.cb());
            d.owner.unregister(d.first);
            return 0;
        }
    };
    var during: During = .{ .owner = &owner, .first = first, .probe = &p };
    _ = gio.api.g_timeout_add(10, During.run, &during);
    f.mode = .silent;
    portal.response_timeout_ms = 300;
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, .{ .key = 'l', .ctrl = true, .alt = true }, p.cb()));
    try std.testing.expectError(error.ShortcutUnavailable, during.nested);
    // None left: the session the first was bound on is closed too.
    try std.testing.expectEqual(@as(usize, 0), owner.portal.entries.count());
    try std.testing.expect(owner.portal.session_path == null);
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.session_closes >= 2;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 2), f.session_closes);
}

test "the GlobalShortcuts portal is unsupported where no portal answers" {
    if (!gio.ready()) return error.SkipZigTest;
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    portal.bus_name = "org.nanoui.Test.NoPortal";
    defer restorePortal();
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    var p: Probe = .{};
    try std.testing.expectError(error.GlobalShortcutsUnsupported, owner.register(gpa, .portal, .{ .key = 'k', .ctrl = true }, p.cb()));
    try std.testing.expectError(error.UnsupportedShortcut, owner.register(gpa, .portal, .{ .key = 'k' }, p.cb()));
    try std.testing.expectEqual(@as(usize, 0), owner.portal.entries.count());
}

/// Sets `flag` once the fixture has seen a BindShortcuts (left unanswered);
/// with `after_reply`, once the client has had the call's reply too.
const QuitWhenAsked = struct {
    f: *Fixture,
    flag: *bool,
    after_reply: bool,
    fn poll(ctx: ?*anyopaque) callconv(.c) c_int {
        const q: *@This() = @ptrCast(@alignCast(ctx));
        if (q.f.binds == 0) return 1;
        if (q.after_reply) {
            // The fixture and the client share a connection, and the bus keeps
            // its order: a call made now is answered after the reply came.
            gio.api.g_dbus_connection_call(q.f.conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetId", null, null, gio.no_flags, -1, null, @ptrCast(&onAnswered), q);
        } else q.flag.* = true;
        return 0;
    }
    fn onAnswered(_: ?*anyopaque, result: ?*anyopaque, ctx: ?*anyopaque) callconv(.c) void {
        const q: *@This() = @ptrCast(@alignCast(ctx));
        var err: ?*anyopaque = null;
        gio.unref(gio.api.g_dbus_connection_call_finish(q.f.conn, result, &err));
        if (err) |e| gio.api.g_error_free(e);
        q.flag.* = true;
    }
};

fn seconds(since: i64) f64 {
    return @as(f64, @floatFromInt(gio.api.g_get_monotonic_time() - since)) / 1e6;
}

test "the GlobalShortcuts portal: a quit ends the wait for the dialog and for the reply" {
    const gpa = std.testing.allocator;
    var f: Fixture = .{};
    try startFixture(&f);
    defer stopFixture(&f);
    usePortal();
    defer restorePortal();
    portal.response_timeout_ms = 60_000;
    var p: Probe = .{};
    var owner: shortcuts.Registry = .{};
    defer owner.deinit(gpa);
    var quitting = false;
    owner.portal.quitting = &quitting;
    const chord: Shortcut = .{ .key = 'q', .ctrl = true, .alt = true };

    // Already quitting (before `run`, say): the portal isn't asked.
    quitting = true;
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));
    try std.testing.expectEqual(@as(usize, 0), f.sessions);

    // The call replied to, the dialog open: the quit closes the request.
    quitting = false;
    f.mode = .silent;
    var q: QuitWhenAsked = .{ .f = &f, .flag = &quitting, .after_reply = true };
    _ = gio.api.g_timeout_add(5, QuitWhenAsked.poll, &q);
    var start = gio.api.g_get_monotonic_time();
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));
    try std.testing.expect(seconds(start) < 5);
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.request_closes >= 1;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 1), f.request_closes);

    // The method itself unanswered: the call is cancelled, and finishes first.
    // The dialog is open already, and its request is closed all the same.
    quitting = false;
    f.mode = .hang;
    f.binds = 0;
    q.after_reply = false;
    _ = gio.api.g_timeout_add(5, QuitWhenAsked.poll, &q);
    start = gio.api.g_get_monotonic_time();
    try std.testing.expectError(error.ShortcutUnavailable, owner.register(gpa, .portal, chord, p.cb()));
    try std.testing.expect(seconds(start) < 5);
    try std.testing.expectEqual(@as(usize, 0), owner.portal.entries.count());
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.request_closes >= 2;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 2), f.request_closes);
}

test "an app quit while the portal's dialog is open ends the wait and the app's loop" {
    const gpa = std.testing.allocator;
    const App = @import("app.zig").App;
    var f: Fixture = .{};
    try startFixture(&f);
    defer stopFixture(&f);
    usePortal();
    defer restorePortal();
    portal.response_timeout_ms = 60_000;
    f.mode = .silent;
    for ([_]bool{ true, false }) |in_run| {
        var app: App = .{ .gpa = gpa, .io = std.testing.io, .options = .{}, .main_thread = std.Thread.getCurrentId(), .shortcut_session = .portal };
        defer app.global_shortcuts.deinit(gpa);
        // GTK 3 or 4 as NANOUI_GTK says; skipped without a display.
        app.startGtk(false) catch return error.SkipZigTest;
        const Steps = struct {
            app: *App,
            f: *Fixture,
            result: anyerror!App.GlobalShortcut = error.Unset,
            fn register(ctx: ?*anyopaque) callconv(.c) c_int {
                const d: *@This() = @ptrCast(@alignCast(ctx));
                d.result = d.app.registerGlobalShortcut(.{ .key = 'w', .ctrl = true, .alt = true }, .{ .func = Probe.call });
                return 0;
            }
            fn quit(ctx: ?*anyopaque) callconv(.c) c_int {
                const d: *@This() = @ptrCast(@alignCast(ctx));
                if (d.f.binds == 0) return 1;
                // gtk_main_quit (GTK 3) or g_main_loop_quit (GTK 4), from the nested loop.
                d.app.quit();
                return 0;
            }
        };
        var steps: Steps = .{ .app = &app, .f = &f };
        f.binds = 0;
        _ = gio.api.g_timeout_add(5, Steps.quit, &steps);
        const start = gio.api.g_get_monotonic_time();
        if (in_run) {
            _ = gio.api.g_timeout_add(0, Steps.register, &steps);
        } else {
            // Registered before `run`: the quit can only mark the app.
            _ = Steps.register(&steps);
        }
        // The app's own loop sees the quit and ends; before `run`, it never starts.
        try app.runImpl();
        try std.testing.expect(seconds(start) < 5);
        try std.testing.expectError(error.ShortcutUnavailable, steps.result);
        try std.testing.expect(app.stopping and !app.running);
    }
    spinUntil(&f, struct {
        fn done(x: *Fixture) bool {
            return x.request_closes >= 2;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 2), f.request_closes);
}
