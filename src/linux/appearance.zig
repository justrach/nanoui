//! The system's appearance on Linux: the color scheme the XDG desktop portal
//! publishes (KDE and GNOME keep it current while apps run), where GTK's own
//! settings are only what the desktop wrote for the next start.
const std = @import("std");

const gtk = @import("gtk.zig");

/// What the desktop asks for; `unset` leaves the answer to GTK.
const Scheme = enum { unset, dark, light };

const Api = struct {
    g_bus_get: *const fn (bus: c_int, cancellable: ?*anyopaque, callback: *const anyopaque, user_data: ?*anyopaque) callconv(.c) void,
    g_bus_get_finish: *const fn (res: *anyopaque, err: ?*anyopaque) callconv(.c) ?*anyopaque,
    g_dbus_connection_call: *const fn (conn: ?*anyopaque, bus_name: [*:0]const u8, path: [*:0]const u8, iface: [*:0]const u8, method: [*:0]const u8, params: ?*anyopaque, reply: ?[*:0]const u8, flags: c_int, timeout: c_int, cancellable: ?*anyopaque, callback: ?*const anyopaque, user_data: ?*anyopaque) callconv(.c) void,
    g_dbus_connection_call_finish: *const fn (conn: ?*anyopaque, res: *anyopaque, err: ?*anyopaque) callconv(.c) ?*anyopaque,
    g_dbus_connection_signal_subscribe: *const fn (conn: ?*anyopaque, sender: [*:0]const u8, iface: [*:0]const u8, member: [*:0]const u8, path: [*:0]const u8, arg0: ?[*:0]const u8, flags: c_int, callback: *const anyopaque, data: ?*anyopaque, destroy: ?*anyopaque) callconv(.c) c_uint,
    g_variant_new: *const fn (format: [*:0]const u8, ...) callconv(.c) ?*anyopaque,
    g_variant_get_child_value: *const fn (value: *anyopaque, index: usize) callconv(.c) ?*anyopaque,
    g_variant_get_variant: *const fn (value: *anyopaque) callconv(.c) ?*anyopaque,
    g_variant_get_uint32: *const fn (value: *anyopaque) callconv(.c) u32,
    g_variant_get_type_string: *const fn (value: *anyopaque) callconv(.c) [*:0]const u8,
    g_variant_unref: *const fn (value: *anyopaque) callconv(.c) void,
};

const session_bus: c_int = 2;
/// `G_DBUS_CALL_FLAGS_NO_AUTO_START`: never ask D-Bus to spawn an unstarted portal daemon.
const no_auto_start: c_int = 1;

var api: Api = undefined;
var state: enum { unknown, ready, absent } = .unknown;
var tried = false;
var connection: ?*anyopaque = null;
var scheme_cache: Scheme = .unset;
/// What GtkSettings said, kept until GTK says it changed.
var settings_dark: ?bool = null;
var watchers: ?*Watch = null;

var chrome_apps: ?*Chrome = null;
// Keep the exact GtkSettings value, including GTK 4.20's default and unsupported.
var unforced_preference: ?c_int = null;
var chrome_watch: c_ulong = 0;
var writing_chrome = false;

/// One app's vote for the process-wide GtkSettings preference.
pub const Chrome = struct {
    next: ?*Chrome = null,
    present: bool = false,
    forced: ?bool = null,

    pub fn update(self: *Chrome, present: bool, forced: ?bool) void {
        if (!self.present and !present) return;
        if (present and !self.present) {
            self.next = chrome_apps;
            chrome_apps = self;
        } else if (!present) {
            var link = &chrome_apps;
            while (link.*) |app| : (link = &app.next) {
                if (app == self) {
                    link.* = self.next;
                    break;
                }
            }
            self.next = null;
        }
        self.present = present;
        self.forced = forced;
        applyChrome(commonChrome());
    }
};

fn commonChrome() ?bool {
    var result: ?bool = null;
    var current = chrome_apps;
    while (current) |app| : (current = app.next) {
        const forced = app.forced orelse return null;
        if (result) |dark_theme| if (dark_theme != forced) return null;
        result = forced;
    }
    return result;
}

fn applyChrome(forced: ?bool) void {
    if (forced == null and unforced_preference == null) return;
    if (!gtk.ready()) return;
    const settings = gtk.api.gtk_settings_get_default() orelse return;
    const pref = gtk.themePreference();
    const current = gtkPreference(settings);
    writing_chrome = true;
    defer writing_chrome = false;
    if (forced) |next| {
        if (unforced_preference == null) {
            unforced_preference = current;
            chrome_watch = gtk.api.g_signal_connect_data(settings, pref.signal, @ptrCast(&onChromePreferenceChanged), null, null, 0);
        } else if (pref.value(next) == current) return;
        gtk.api.g_object_set(settings, pref.name, pref.value(next), @as(?*anyopaque, null));
    } else {
        const previous = unforced_preference orelse return;
        gtk.api.g_signal_handler_disconnect(settings, chrome_watch);
        chrome_watch = 0;
        unforced_preference = null;
        settings_dark = null;
        // Remove our override first. GTK exposes the resolved value, so
        // preserve a prior caller preference if reset changed what we saved.
        gtk.api.gtk_settings_reset_property(settings, pref.name);
        if (gtkPreference(settings) != previous)
            gtk.api.g_object_set(settings, pref.name, previous, @as(?*anyopaque, null));
    }
}

fn onChromePreferenceChanged(settings: *anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (writing_chrome) return;
    const forced = commonChrome() orelse return;
    const current = gtkPreference(settings);
    // GTK may deliver another notification for the write inside this handler.
    if (current == gtk.themePreference().value(forced)) return;
    unforced_preference = current;
    settings_dark = null;
    applyChrome(forced);
}

fn gtkPreference(settings: *anyopaque) c_int {
    var prefer: c_int = 0;
    gtk.api.g_object_get(settings, gtk.themePreference().name, &prefer, @as(?*anyopaque, null));
    return prefer;
}

/// Whether the desktop asks for dark colors: `gtk_theme` (`GTK_THEME`), where
/// set, as GTK itself reads it; else the portal's scheme; else GtkSettings.
pub fn dark(gtk_theme: ?[]const u8) bool {
    if (gtk_theme) |theme| return containsDark(theme);
    ensure();
    return effectiveDark();
}

fn effectiveDark() bool {
    switch (scheme_cache) {
        .dark => return true,
        .light => return false,
        .unset => {},
    }
    if (settings_dark) |dark_colors| return dark_colors;
    const dark_colors = readSettings();
    settings_dark = dark_colors;
    return dark_colors;
}

/// How often GtkSettings was read; the test below watches it stay put.
var settings_reads: usize = 0;

fn readSettings() bool {
    settings_reads += 1;
    if (!gtk.ready()) return false;
    const settings = gtk.api.gtk_settings_get_default() orelse return false;
    const prefer = unforced_preference orelse gtkPreference(settings);
    const pref = gtk.themePreference();
    if (prefer == pref.dark) return true;
    // A false legacy preference still allows an explicitly dark theme name.
    if (pref.light != 0 and prefer == pref.light) return false;
    var name: ?[*:0]u8 = null;
    gtk.api.g_object_get(settings, "gtk-theme-name", &name, @as(?*anyopaque, null));
    defer if (name) |n| gtk.api.g_free(n);
    return if (name) |n| containsDark(std.mem.span(n)) else false;
}

/// Whether a theme's name says dark: "Adwaita-dark", "Darkly".
fn containsDark(name: []const u8) bool {
    return std.ascii.findIgnoreCase(name, "dark") != null;
}

test "the portal's color scheme" {
    try std.testing.expectEqual(Scheme.dark, schemeOf(1));
    try std.testing.expectEqual(Scheme.light, schemeOf(2));
    try std.testing.expectEqual(Scheme.unset, schemeOf(0));
    try std.testing.expectEqual(Scheme.unset, schemeOf(3));
}

test "GtkSettings are read once and kept" {
    ensure();
    // As if the portal had no opinion: the fallback is what is being measured.
    scheme_cache = .unset;
    settings_dark = null;
    const before = settings_reads;

    const first = dark(null);
    try std.testing.expectEqual(before + 1, settings_reads);
    for (0..64) |_| try std.testing.expectEqual(first, dark(null));
    try std.testing.expectEqual(before + 1, settings_reads);

    // What the appearance watchers do when GTK's settings change.
    settings_dark = null;
    _ = dark(null);
    try std.testing.expectEqual(before + 2, settings_reads);
}

test "GtkSettings restores both neutral color schemes after light and dark overrides" {
    if (!gtk.ready() or !gtk.v4 or gtk.v4api.gtk_check_version(4, 20, 0) != null) return error.SkipZigTest;
    const settings = gtk.api.gtk_settings_get_default().?;
    const property = "gtk-interface-color-scheme";
    const saved = gtkPreference(settings);
    defer {
        gtk.api.gtk_settings_reset_property(settings, property);
        if (gtkPreference(settings) != saved)
            gtk.api.g_object_set(settings, property, saved, @as(?*anyopaque, null));
    }
    var chrome: Chrome = .{};
    defer chrome.update(false, null);
    for ([_]c_int{ 0, 1 }) |neutral| {
        gtk.api.g_object_set(settings, property, neutral, @as(?*anyopaque, null));
        chrome.update(true, true);
        try std.testing.expectEqual(@as(c_int, 2), gtkPreference(settings));
        chrome.update(true, false);
        try std.testing.expectEqual(@as(c_int, 3), gtkPreference(settings));
        chrome.update(true, null);
        try std.testing.expectEqual(neutral, gtkPreference(settings));
    }
}

test "GTK_THEME overrides the desktop" {
    try std.testing.expect(dark("Adwaita-dark"));
    try std.testing.expect(!dark("Breeze"));
    try std.testing.expect(!dark("Adwaita:light"));
}

test "theme names say dark" {
    try std.testing.expect(containsDark("Adwaita-dark"));
    try std.testing.expect(containsDark("Darkly"));
    try std.testing.expect(containsDark("Breeze-Dark"));
    try std.testing.expect(!containsDark("Breeze"));
    try std.testing.expect(!containsDark(""));
}

test "applyScheme is quiescent when matching and safe after Watch.stop" {
    const saved_scheme = scheme_cache;
    const saved_settings = settings_dark;
    const saved_watchers = watchers;
    defer {
        scheme_cache = saved_scheme;
        settings_dark = saved_settings;
        watchers = saved_watchers;
    }

    var hits: usize = 0;
    const cb = struct {
        fn hit(ctx: ?*anyopaque) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.hit;

    scheme_cache = .unset;
    settings_dark = false;
    var w: Watch = .{ .ctx = &hits, .notify = cb, .next = null };
    watchers = &w;

    applyScheme(.light);
    try std.testing.expectEqual(@as(usize, 0), hits);

    applyScheme(.dark);
    try std.testing.expectEqual(@as(usize, 1), hits);

    w.stop();
    applyScheme(.light);
    try std.testing.expectEqual(@as(usize, 1), hits);
}

/// A window that follows the system's appearance: `notify` is called (with
/// `ctx`) when the portal or GTK says it changed.
pub const Watch = struct {
    notify: *const fn (?*anyopaque) void = noop,
    ctx: ?*anyopaque = null,
    settings: ?*anyopaque = null,
    settings_handlers: [2]c_ulong = .{ 0, 0 },
    next: ?*Watch = null,

    fn noop(_: ?*anyopaque) void {}

    pub fn start(self: *Watch, ctx: ?*anyopaque, notify: *const fn (?*anyopaque) void) void {
        self.ctx = ctx;
        self.notify = notify;
        ensure();
        self.settings = if (gtk.ready()) gtk.api.gtk_settings_get_default() else null;
        if (self.settings) |settings| self.settings_handlers = gtk.watchAppearance(settings, @ptrCast(&onSettingsChanged), self);
        self.next = watchers;
        watchers = self;
    }

    pub fn stop(self: *Watch) void {
        if (self.settings) |settings| for (self.settings_handlers) |id| if (id != 0) gtk.api.g_signal_handler_disconnect(settings, id);
        var link = &watchers;
        while (link.*) |watch| {
            if (watch == self) {
                link.* = self.next;
                break;
            }
            link = &watch.next;
        }
        self.next = null;
    }
};

fn hasSessionBus() bool {
    if (std.c.getenv("GTK_THEME")) |v| if (std.mem.span(v).len > 0) return false;
    if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS")) |v| if (std.mem.span(v).len > 0) return true;
    const xdg = if (std.c.getenv("XDG_RUNTIME_DIR")) |v| std.mem.span(v) else return false;
    if (xdg.len == 0) return false;
    var buf: [512]u8 = undefined;
    const bus_path = std.fmt.bufPrint(&buf, "{s}/bus", .{xdg}) catch return false;
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), bus_path, .{}) catch return false;
    return true;
}

fn ensure() void {
    if (tried) return;
    tried = true;
    if (!hasSessionBus()) return;
    if (!load()) return;
    api.g_bus_get(session_bus, null, @ptrCast(&onBusReady), null);
}

fn onBusReady(_: ?*anyopaque, res: *anyopaque, _: ?*anyopaque) callconv(.c) void {
    connection = api.g_bus_get_finish(res, null) orelse return;
    _ = api.g_dbus_connection_signal_subscribe(connection, "org.freedesktop.portal.Desktop", "org.freedesktop.portal.Settings", "SettingChanged", "/org/freedesktop/portal/desktop", "org.freedesktop.appearance", 0, @ptrCast(&onSettingChanged), null, null);
    readAsync();
}

fn readAsync() void {
    const conn = connection orelse return;
    const params = api.g_variant_new("(ss)", "org.freedesktop.appearance", "color-scheme") orelse return;
    api.g_dbus_connection_call(conn, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "Read", params, null, no_auto_start, 500, null, @ptrCast(&onReadDone), null);
}

fn onReadDone(source: ?*anyopaque, res: *anyopaque, _: ?*anyopaque) callconv(.c) void {
    const conn = source orelse connection orelse return;
    const reply = api.g_dbus_connection_call_finish(conn, res, null) orelse return;
    defer api.g_variant_unref(reply);
    var value = api.g_variant_get_child_value(reply, 0) orelse return;
    defer api.g_variant_unref(value);
    // The setting comes wrapped in a variant; some portals wrap it twice.
    while (std.mem.eql(u8, std.mem.span(api.g_variant_get_type_string(value)), "v")) {
        const inner = api.g_variant_get_variant(value) orelse return;
        api.g_variant_unref(value);
        value = inner;
    }
    if (!std.mem.eql(u8, std.mem.span(api.g_variant_get_type_string(value)), "u")) return;
    applyScheme(schemeOf(api.g_variant_get_uint32(value)));
}

fn applyScheme(next: Scheme) void {
    const before = effectiveDark();
    scheme_cache = next;
    if (next != .unset) settings_dark = null;
    if (effectiveDark() == before) return;
    var watch = watchers;
    while (watch) |w| : (watch = w.next) w.notify(w.ctx);
}

/// The portal's `color-scheme`: 0 has no preference, 1 prefers dark, 2 light.
fn schemeOf(value: u32) Scheme {
    return switch (value) {
        1 => .dark,
        2 => .light,
        else => .unset,
    };
}

fn onSettingChanged(_: ?*anyopaque, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    readAsync();
}

fn onSettingsChanged(_: ?*anyopaque, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    if (writing_chrome) return;
    settings_dark = null;
    const watch: *Watch = @ptrCast(@alignCast(data.?));
    watch.notify(watch.ctx);
}

fn load() bool {
    switch (state) {
        .ready => return true,
        .absent => return false,
        .unknown => {},
    }
    state = .absent;
    const gio = std.c.dlopen("libgio-2.0.so.0", .{ .LAZY = true }) orelse return false;
    const glib = std.c.dlopen("libglib-2.0.so.0", .{ .LAZY = true }) orelse return false;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        var symbol: ?*anyopaque = null;
        for ([_]*anyopaque{ gio, glib }) |lib| {
            if (symbol == null) symbol = std.c.dlsym(lib, name);
        }
        @field(api, name) = @ptrCast(@alignCast(symbol orelse return false));
    }
    state = .ready;
    return true;
}
