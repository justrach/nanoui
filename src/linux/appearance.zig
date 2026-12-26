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
var writing_chrome = false;

/// One GtkSettings preference that the apps' common theme overrides.
const Override = struct {
    pref: gtk.ThemePreference,
    /// The exact value it had, including GTK 4.20's default and unsupported.
    unforced: ?c_int = null,
    /// Whether that was an application's own value, to be written back. GTK
    /// gives the desktop's again by itself, as it is by then.
    own: bool = true,
    watch: c_ulong = 0,

    fn read(self: Override, settings: *anyopaque) c_int {
        var value: c_int = 0;
        gtk.api.g_object_get(settings, self.pref.name, &value, @as(?*anyopaque, null));
        return value;
    }

    /// What it says without nanoui's own override.
    fn chosen(self: Override, settings: *anyopaque) c_int {
        return self.unforced orelse self.read(settings);
    }

    fn write(self: Override, settings: *anyopaque, value: c_int) void {
        if (self.read(settings) != value) gtk.api.g_object_set(settings, self.pref.name, value, @as(?*anyopaque, null));
    }

    fn save(self: *Override, settings: *anyopaque) void {
        if (self.unforced != null) return;
        const value = self.read(settings);
        // An override also stops GTK from following the desktop, and only a
        // reset tells whose value it is. The desktop has none for the older one.
        if (self == color_scheme) {
            gtk.api.gtk_settings_reset_property(settings, self.pref.name);
            self.own = self.read(settings) != value;
            // Ours from here, the same value too: GTK would otherwise go on
            // following the desktop, and each change look like the app's own.
            gtk.api.g_object_set(settings, self.pref.name, value, @as(?*anyopaque, null));
        }
        self.unforced = value;
        self.watch = gtk.api.g_signal_connect_data(settings, self.pref.signal, @ptrCast(&onChromePreferenceChanged), null, null, 0);
    }

    fn restore(self: *Override, settings: *anyopaque) void {
        const previous = self.unforced orelse return;
        gtk.api.g_signal_handler_disconnect(settings, self.watch);
        self.watch = 0;
        self.unforced = null;
        // Our override first: GTK follows the desktop again from here.
        gtk.api.gtk_settings_reset_property(settings, self.pref.name);
        if (self.own) self.write(settings, previous);
        self.own = true;
    }
};

/// The older one first: from GTK 4.24 a write to it writes the scheme too.
var overrides = [_]Override{ .{ .pref = gtk.prefer_dark }, .{ .pref = gtk.color_scheme } };
const old_preference = &overrides[0];
const color_scheme = &overrides[1];

/// The preferences a fixed theme has to reach here. GTK 4.24 warns about the
/// older one, so there it is written only for a page that still reads it.
fn overridden() []Override {
    const first: usize = if (!gtk.atLeast4(24) or @import("webkit.zig").readsOldPreference()) 0 else 1;
    const end: usize = if (gtk.hasColorScheme()) 2 else 1;
    return overrides[first..end];
}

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
    if (forced == null and old_preference.unforced == null and color_scheme.unforced == null) return;
    if (!gtk.ready()) return;
    const settings = gtk.api.gtk_settings_get_default() orelse return;
    writing_chrome = true;
    defer writing_chrome = false;
    if (forced) |next| {
        // Know what both said before writing either.
        for (overridden()) |*o| o.save(settings);
        for (overridden()) |*o| o.write(settings, o.pref.value(next));
    } else {
        settings_dark = null;
        for (&overrides) |*o| o.restore(settings);
    }
    // Once both are final: some pages read the one and listen for the other.
    if (gtk.hasColorScheme() and @import("webkit.zig").missesColorScheme()) gtk.api.g_object_notify(settings, gtk.prefer_dark.name);
}

fn onChromePreferenceChanged(settings: *anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (writing_chrome) return;
    const forced = commonChrome() orelse return;
    var changed = false;
    for (&overrides) |*o| {
        if (o.unforced == null) continue;
        const current = o.read(settings);
        // GTK may deliver another notification for the write inside this handler.
        if (current == o.pref.value(forced)) continue;
        o.unforced = current;
        o.own = true;
        changed = true;
    }
    if (!changed) return;
    settings_dark = null;
    applyChrome(forced);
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
    if (gtk.hasColorScheme()) {
        const scheme = color_scheme.chosen(settings);
        if (scheme == gtk.color_scheme.dark) return true;
        if (scheme == gtk.color_scheme.light) return false;
    }
    // Without a scheme, the older preference (an app's `settings.ini`). Its
    // false still allows an explicitly dark theme name.
    if (old_preference.chosen(settings) == gtk.prefer_dark.dark) return true;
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

/// Puts both preferences back as a test found them.
const Found = struct {
    settings: *anyopaque,
    values: [2]c_int,

    fn read() !Found {
        if (!gtk.ready() or !gtk.hasColorScheme()) return error.SkipZigTest;
        const settings = gtk.api.gtk_settings_get_default() orelse return error.SkipZigTest;
        return .{ .settings = settings, .values = .{ old_preference.read(settings), color_scheme.read(settings) } };
    }

    fn set(self: Found, old: c_int, scheme: c_int) void {
        // In this order: from GTK 4.24 the older one writes the scheme.
        old_preference.write(self.settings, old);
        color_scheme.write(self.settings, scheme);
    }

    fn restore(self: Found) void {
        for (overrides) |o| gtk.api.gtk_settings_reset_property(self.settings, o.pref.name);
        self.set(self.values[0], self.values[1]);
        settings_dark = null;
    }
};

test "GtkSettings restores both neutral color schemes after light and dark overrides" {
    const found = try Found.read();
    defer found.restore();
    var chrome: Chrome = .{};
    defer chrome.update(false, null);
    for ([_]c_int{ 0, 1 }) |neutral| for ([_]c_int{ 0, 1 }) |old| {
        found.set(old, neutral);
        for ([_]bool{ true, false }) |forced| {
            chrome.update(true, forced);
            try std.testing.expectEqual(gtk.color_scheme.value(forced), color_scheme.read(found.settings));
            // Named themes and older pages follow this one: `overridden`.
            if (!gtk.atLeast4(24)) try std.testing.expectEqual(gtk.prefer_dark.value(forced), old_preference.read(found.settings));
        }
        chrome.update(true, null);
        try std.testing.expectEqual(neutral, color_scheme.read(found.settings));
        try std.testing.expectEqual(old, old_preference.read(found.settings));
    };
}

/// A desktop with a color scheme, as GTK follows one: until an application
/// writes the property, and again once it is reset.
const Desktop = struct {
    var scheme: c_int = 0;
    /// An application's, since the reset.
    var writes: usize = 0;
    var reset: *const fn (*anyopaque, [*:0]const u8) callconv(.c) void = undefined;
    var watch: c_ulong = 0;

    fn start(settings: *anyopaque) void {
        reset = gtk.api.gtk_settings_reset_property;
        gtk.api.gtk_settings_reset_property = resetProperty;
        watch = gtk.api.g_signal_connect_data(settings, gtk.color_scheme.signal, @ptrCast(&written), null, null, 0);
    }

    fn stop(settings: *anyopaque) void {
        gtk.api.g_signal_handler_disconnect(settings, watch);
        gtk.api.gtk_settings_reset_property = reset;
    }

    fn written(_: *anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        writes += 1;
    }

    fn resetProperty(settings: *anyopaque, name: [*:0]const u8) callconv(.c) void {
        reset(settings, name);
        if (std.mem.orderZ(u8, name, gtk.color_scheme.name) != .eq) return;
        color_scheme.write(settings, scheme);
        writes = 0;
    }

    fn change(settings: *anyopaque, to: c_int) void {
        scheme = to;
        if (writes != 0 or color_scheme.read(settings) == to) return;
        color_scheme.write(settings, to);
        writes -= 1;
    }
};

test "the desktop's color scheme counts again once a fixed theme is lifted" {
    const found = try Found.read();
    defer found.restore();
    Desktop.start(found.settings);
    defer Desktop.stop(found.settings);
    var chrome: Chrome = .{};
    defer chrome.update(false, null);
    const light = gtk.color_scheme.light;
    const dark_scheme = gtk.color_scheme.dark;
    // As dark as the desktop when it was fixed, and not; the desktop changed
    // since, or changed and is back.
    for ([_]bool{ true, false }) |forced| for ([_][]const c_int{ &.{light}, &.{ light, dark_scheme } }) |changes| {
        Desktop.scheme = dark_scheme;
        Desktop.resetProperty(found.settings, gtk.color_scheme.name);
        chrome.update(true, forced);
        for (changes) |to| {
            Desktop.change(found.settings, to);
            try std.testing.expectEqual(gtk.color_scheme.value(forced), color_scheme.read(found.settings));
        }
        chrome.update(true, null);
        try std.testing.expectEqual(changes[changes.len - 1], color_scheme.read(found.settings));
        for ([_]c_int{ light, dark_scheme }) |to| {
            Desktop.change(found.settings, to);
            try std.testing.expectEqual(to, color_scheme.read(found.settings));
        }
    };
    // An application's own value comes back instead.
    color_scheme.write(found.settings, 1);
    chrome.update(true, false);
    Desktop.change(found.settings, light);
    chrome.update(true, null);
    try std.testing.expectEqual(1, color_scheme.read(found.settings));
}

test "an embedder's older preference is kept while a fixed theme covers it" {
    const found = try Found.read();
    if (gtk.atLeast4(24)) return error.SkipZigTest;
    defer found.restore();
    found.set(0, 1);
    var chrome: Chrome = .{};
    defer chrome.update(false, null);
    chrome.update(true, false);
    gtk.api.g_object_set(found.settings, gtk.prefer_dark.name, @as(c_int, 1), @as(?*anyopaque, null));
    try std.testing.expectEqual(@as(c_int, 0), old_preference.read(found.settings));
    try std.testing.expectEqual(gtk.color_scheme.light, color_scheme.read(found.settings));
    chrome.update(true, null);
    try std.testing.expectEqual(@as(c_int, 1), old_preference.read(found.settings));
    try std.testing.expectEqual(@as(c_int, 1), color_scheme.read(found.settings));
}

test "the older dark preference counts where GTK has no color scheme to give" {
    const found = try Found.read();
    defer found.restore();
    for ([_]c_int{ 0, 1 }) |neutral| {
        found.set(1, neutral);
        try std.testing.expect(readSettings());
    }
    // A scheme that says light or dark has the last word.
    found.set(1, gtk.color_scheme.light);
    try std.testing.expect(!readSettings());
    found.set(0, gtk.color_scheme.dark);
    try std.testing.expect(readSettings());
}

test "a watch hears of the older dark preference, and of the color scheme" {
    const found = try Found.read();
    defer found.restore();
    found.set(0, 1);
    var hits: usize = 0;
    const cb = struct {
        fn hit(ctx: ?*anyopaque) void {
            const p: *usize = @ptrCast(@alignCast(ctx.?));
            p.* += 1;
        }
    }.hit;
    var w: Watch = .{};
    w.start(&hits, cb);
    defer w.stop();
    color_scheme.write(found.settings, gtk.color_scheme.dark);
    try std.testing.expect(hits > 0);
    hits = 0;
    old_preference.write(found.settings, 1);
    try std.testing.expect(hits > 0);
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
    settings_handlers: [3]c_ulong = @splat(0),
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
