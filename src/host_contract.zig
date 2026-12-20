//! Compile-time host interface: every public App method and Options field
//! either exists on all hosts, or is listed here as `.unsupported` (issue)
//! or `.na` (intentional). Importing this module greps every `**/app.zig`
//! via `@embedFile`, so a Mac-only method fails the Linux (and web) build.
//!
//! Add a row with `zig build new-feature -- --name foo --kind app-fn`.
//! Host-only helpers go in `private_fns`, not this table.
const std = @import("std");

pub const Host = enum { macos, ios, linux, windows, android };

pub const Kind = enum { app_fn, options_field };

pub const Cell = union(enum) {
    yes,
    unsupported: u32,
    na: []const u8,
};

pub const Feature = struct {
    name: []const u8,
    kind: Kind,
    macos: Cell = .yes,
    ios: Cell = .yes,
    linux: Cell = .yes,
    windows: Cell = .yes,
    android: Cell = .yes,
};

pub fn cellOf(f: Feature, host: Host) Cell {
    return switch (host) {
        .macos => f.macos,
        .ios => f.ios,
        .linux => f.linux,
        .windows => f.windows,
        .android => f.android,
    };
}

pub fn hasFeature(name: []const u8) bool {
    for (features) |f| if (std.mem.eql(u8, f.name, name)) return true;
    return false;
}

/// Host-only App methods (not the public cross-host API). A new `pub fn`
/// on one App that is not here and not in `features` fails the build.
pub const private_fns = [_][]const u8{
    "accelerator",          "acceleratorFor",    "activeChanged",
    "activeNoticed",        "addRecentDocument", "arrange",
    "attach",               "back",              "barsFor",
    "clearRecentDocuments", "cpuFromNow",        "createImpl",
    "deliverLaunchUrls",    "destroyImpl",       "detach",
    "focused",              "makeCurrent",       "moving",
    "newWindowImpl",        "nextOrder",         "refocus",
    "runImpl",              "runSeconds",        "scheduleArrange",
    "screens",              "setActive",         "setPresentationOptions",
    "shared",               "showAbout",         "soon",
    "startGtk",             "topController",     "topControllerOf",
    "updateChrome",         "wantFrame",         "wantFrameIn",
    "wantLayerShell",       "wentAway",
};

/// Public App / Options surface. Defaults are `.yes` on every host.
/// new-feature inserts the next row above the marker.
pub const features = [_]Feature{
    .{ .name = "create", .kind = .app_fn },
    .{ .name = "destroy", .kind = .app_fn },
    .{ .name = "bind", .kind = .app_fn },
    .{ .name = "registerEvent", .kind = .app_fn },
    .{ .name = "newWindow", .kind = .app_fn },
    .{ .name = "removeWindow", .kind = .app_fn },
    .{ .name = "run", .kind = .app_fn },
    .{ .name = "quit", .kind = .app_fn },
    .{ .name = "onMain", .kind = .app_fn },
    .{ .name = "after", .kind = .app_fn },
    .{ .name = "onNewWindow", .kind = .app_fn },
    .{ .name = "onOpenFiles", .kind = .app_fn },
    .{ .name = "setMenu", .kind = .app_fn },
    .{ .name = "menuItem", .kind = .app_fn },
    .{ .name = "newTray", .kind = .app_fn },
    .{ .name = "registerGlobalShortcut", .kind = .app_fn },
    .{ .name = "unregisterGlobalShortcut", .kind = .app_fn },
    .{
        .name = "clientJs",
        .kind = .app_fn,
        .android = .{ .na = "no webview client on the Android App" },
    },
    .{
        .name = "clientDts",
        .kind = .app_fn,
        .ios = .{ .na = "TypeScript client is not generated on the iOS App" },
        .android = .{ .na = "no webview client on the Android App" },
    },
    .{ .name = "name", .kind = .options_field },
    .{ .name = "quit_on_last_window_closed", .kind = .options_field },
    .{
        .name = "on_open_urls",
        .kind = .options_field,
        .android = .{ .unsupported = 490 },
    },
    .{
        .name = "ctx",
        .kind = .options_field,
        .android = .{ .unsupported = 490 },
    },
    .{
        .name = "on_activity",
        .kind = .options_field,
        .macos = .{ .na = "mobile foreground; desktop uses on_active" },
        .linux = .{ .na = "mobile foreground; desktop uses on_active" },
        .windows = .{ .na = "mobile foreground; desktop uses on_active" },
    },
    .{
        .name = "runtime_segfault_handler",
        .kind = .options_field,
        .ios = .{ .na = "Mac runtime debug handlers" },
        .linux = .{ .na = "Mac runtime debug handlers" },
        .windows = .{ .na = "Mac runtime debug handlers" },
        .android = .{ .na = "Mac runtime debug handlers" },
    },
    .{
        .name = "about",
        .kind = .options_field,
        .ios = .{ .na = "AppKit About panel" },
        .linux = .{ .na = "AppKit About panel" },
        .windows = .{ .na = "AppKit About panel" },
        .android = .{ .na = "AppKit About panel" },
    },
    desktopOption("on_reopen", "Dock reopen"),
    desktopOption("dock_menu", "Dock menu"),
    desktopOption("should_terminate", "desktop quit veto"),
    desktopOption("on_terminate", "desktop quit"),
    desktopOption("on_continue_activity", "Handoff; mobile is a separate API"),
    desktopOption("on_active", "desktop active; mobile uses on_activity"),
    desktopOption("on_settings", "desktop Settings menu role"),
    desktopOption("activation", "Dock vs accessory"),
    // new-feature inserts the next row above this line
};

fn desktopOption(comptime name: []const u8, comptime why: []const u8) Feature {
    return .{
        .name = name,
        .kind = .options_field,
        .ios = .{ .na = why },
        .android = .{ .na = why },
    };
}

const HostSrc = struct { host: Host, src: []const u8 };

fn hostSources() [5]HostSrc {
    return .{
        .{ .host = .macos, .src = @embedFile("app.zig") },
        .{ .host = .ios, .src = @embedFile("ios/app.zig") },
        .{ .host = .linux, .src = @embedFile("linux/app.zig") },
        .{ .host = .windows, .src = @embedFile("windows/app.zig") },
        .{ .host = .android, .src = @embedFile("android/app.zig") },
    };
}

const Parsed = struct {
    fns: [48][]const u8 = @splat(""),
    n_fns: u8 = 0,
    fields: [24][]const u8 = @splat(""),
    n_fields: u8 = 0,

    fn hasFn(self: Parsed, name: []const u8) bool {
        for (self.fns[0..self.n_fns]) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    fn hasOpt(self: Parsed, name: []const u8) bool {
        for (self.fields[0..self.n_fields]) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

/// Grep every host's App/Options source. Runs on any target, including web.
pub fn checkSources() void {
    @setEvalBranchQuota(500_000);
    inline for (hostSources()) |h| {
        const parsed = parseHost(h.src);
        inline for (features) |f| {
            const cell = cellOf(f, h.host);
            const has = if (f.kind == .app_fn) parsed.hasFn(f.name) else parsed.hasOpt(f.name);
            switch (cell) {
                .yes => if (!has) @compileError(std.fmt.comptimePrint(
                    "host_contract: {s} {s} is missing {s}; implement it or set .{s} = .{{ .unsupported = ISSUE }} in src/host_contract.zig (zig build new-feature)",
                    .{ @tagName(h.host), if (f.kind == .app_fn) "App" else "Options", f.name, @tagName(h.host) },
                )),
                .unsupported => |n| if (has) @compileError(std.fmt.comptimePrint(
                    "host_contract: {s} {s}.{s} is listed .unsupported (#{d}) but is present; flip the cell to .yes and close the issue",
                    .{ @tagName(h.host), if (f.kind == .app_fn) "App" else "Options", f.name, n },
                )),
                .na => if (has) @compileError(std.fmt.comptimePrint(
                    "host_contract: {s} {s}.{s} is listed .na but is present; flip the cell to .yes",
                    .{ @tagName(h.host), if (f.kind == .app_fn) "App" else "Options", f.name },
                )),
            }
        }
        inline for (parsed.fns) |name| {
            if (name.len == 0) continue;
            if (!isPrivate(name) and !isFeatureName(name, .app_fn)) {
                @compileError(std.fmt.comptimePrint(
                    "host_contract: {s} App.{s} is not in features[] or private_fns; run zig build new-feature -- --name {s} --kind app-fn",
                    .{ @tagName(h.host), name, name },
                ));
            }
        }
        inline for (parsed.fields) |name| {
            if (name.len == 0) continue;
            if (!isFeatureName(name, .options_field)) {
                @compileError(std.fmt.comptimePrint(
                    "host_contract: {s} Options.{s} is not in features[]; run zig build new-feature -- --name {s} --kind options-field",
                    .{ @tagName(h.host), name, name },
                ));
            }
        }
    }
}

fn parseHost(comptime src: []const u8) Parsed {
    var out: Parsed = .{};
    var app = structBody(src, "pub const App = struct {");
    while (app.len > 0) {
        const nl = std.mem.indexOfScalar(u8, app, '\n') orelse app.len;
        const line = skipWs(app[0..nl]);
        if (methodIdent(line)) |name| {
            if (out.n_fns >= out.fns.len) @compileError("host_contract: too many App methods; raise Parsed.fns");
            out.fns[out.n_fns] = name;
            out.n_fns += 1;
        }
        if (nl >= app.len) break;
        app = app[nl + 1 ..];
    }
    var opts = structBody(src, "pub const Options = struct {");
    while (opts.len > 0) {
        const nl = std.mem.indexOfScalar(u8, opts, '\n') orelse opts.len;
        const line = skipWs(opts[0..nl]);
        if (fieldIdent(line)) |name| {
            if (out.n_fields >= out.fields.len) @compileError("host_contract: too many Options fields; raise Parsed.fields");
            out.fields[out.n_fields] = name;
            out.n_fields += 1;
        }
        if (nl >= opts.len) break;
        opts = opts[nl + 1 ..];
    }
    return out;
}

/// Current-host `@hasDecl` check (parser belt-and-suspenders).
pub fn checkHost(comptime App: type, comptime Options: type, comptime host: Host) void {
    inline for (features) |f| {
        const cell = cellOf(f, host);
        const has = if (f.kind == .app_fn) @hasDecl(App, f.name) else @hasField(Options, f.name);
        switch (cell) {
            .yes => if (!has) @compileError(std.fmt.comptimePrint(
                "host_contract: {s} {s} is missing {s} (@hasDecl)",
                .{ @tagName(host), if (f.kind == .app_fn) "App" else "Options", f.name },
            )),
            .unsupported => |n| if (has) @compileError(std.fmt.comptimePrint(
                "host_contract: {s} {s}.{s} is listed .unsupported (#{d}) but is present (@hasDecl); flip the cell to .yes and close the issue",
                .{ @tagName(host), if (f.kind == .app_fn) "App" else "Options", f.name, n },
            )),
            .na => if (has) @compileError(std.fmt.comptimePrint(
                "host_contract: {s} {s}.{s} is listed .na but is present (@hasDecl); flip the cell to .yes",
                .{ @tagName(host), if (f.kind == .app_fn) "App" else "Options", f.name },
            )),
        }
    }
}

fn isPrivate(name: []const u8) bool {
    for (private_fns) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

fn isFeatureName(name: []const u8, kind: Kind) bool {
    for (features) |f| {
        if (f.kind == kind and std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

fn structBody(src: []const u8, marker: []const u8) []const u8 {
    @setEvalBranchQuota(50_000);
    const start = std.mem.indexOf(u8, src, marker) orelse return "";
    var depth: i32 = 1;
    var i = start + marker.len;
    const begin = i;
    while (i < src.len) : (i += 1) {
        if (src[i] == '{') depth += 1;
        if (src[i] == '}') {
            depth -= 1;
            if (depth == 0) return src[begin..i];
        }
    }
    return src[begin..];
}

fn hasPubFn(body: []const u8, name: []const u8) bool {
    var rest = body;
    while (rest.len > 0) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const line = skipWs(rest[0..nl]);
        if (std.mem.startsWith(u8, line, "pub fn ") and std.mem.startsWith(u8, line[7..], name)) {
            const after = line[7 + name.len ..];
            if (after.len > 0 and (after[0] == '(' or after[0] == ' ')) return true;
        }
        if (nl >= rest.len) break;
        rest = rest[nl + 1 ..];
    }
    return false;
}

fn hasField(body: []const u8, name: []const u8) bool {
    var rest = body;
    while (rest.len > 0) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        if (fieldIdent(skipWs(rest[0..nl]))) |ident| {
            if (std.mem.eql(u8, ident, name)) return true;
        }
        if (nl >= rest.len) break;
        rest = rest[nl + 1 ..];
    }
    return false;
}

fn skipWs(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return s[i..];
}

/// The method a line of `App` declares: `pub fn foo(`, or an alias to one in
/// a sibling file, `pub const foo = sibling.foo;`. By Zig's naming, an
/// alias in camelCase is a function; TitleCase is a type, snake_case a value.
fn methodIdent(line: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, line, "pub fn ")) {
        const name = identAfter(line, "pub fn ".len);
        return if (name.len > 0) name else null;
    }
    const start = "pub const ";
    if (!std.mem.startsWith(u8, line, start)) return null;
    const name = identAfter(line, start.len);
    if (name.len == 0 or !std.ascii.isLower(name[0])) return null;
    for (name) |ch| if (ch == '_') return null;
    // `= a.b;` or `= @import("a.zig").b;`, not a literal or a typed value.
    const rest = line[start.len + name.len ..];
    if (!std.mem.startsWith(u8, rest, " = ") or rest[rest.len - 1] != ';') return null;
    var i = rest.len - 1;
    while (i > 0 and (std.ascii.isAlphanumeric(rest[i - 1]) or rest[i - 1] == '_')) i -= 1;
    if (i == rest.len - 1 or rest[i - 1] != '.') return null;
    return if (std.ascii.isAlphabetic(rest[i])) name else null;
}

fn fieldIdent(trimmed: []const u8) ?[]const u8 {
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '/' or trimmed[0] == '}') return null;
    if (!std.ascii.isAlphabetic(trimmed[0]) and trimmed[0] != '_') return null;
    var i: usize = 1;
    while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '_')) i += 1;
    if (i >= trimmed.len or trimmed[i] != ':') return null;
    return trimmed[0..i];
}

fn identAfter(body: []const u8, at: usize) []const u8 {
    var i = at;
    while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) i += 1;
    return body[at..i];
}

comptime {
    checkSources();
}

test "every gap names an issue or a why" {
    for (features) |f| {
        for (std.meta.tags(Host)) |h| {
            switch (cellOf(f, h)) {
                .yes => {},
                .unsupported => |n| try std.testing.expect(n > 0),
                .na => |why| try std.testing.expect(why.len > 0),
            }
        }
    }
}

test "a method aliased from a sibling file counts; types and values do not" {
    const parsed = comptime parseHost(
        \\pub const App = struct {
        \\    pub const Kind = sibling.Kind;
        \\    pub const default_menu = sibling.default_menu;
        \\    pub const limit = 1.5;
        \\    pub const aliased = sibling.aliased;
        \\    pub const imported = @import("sibling.zig").imported;
        \\    pub fn plain(self: *App) void {}
        \\};
    );
    try std.testing.expectEqual(@as(usize, 3), parsed.n_fns);
    for ([_][]const u8{ "aliased", "imported", "plain" }) |name| try std.testing.expect(parsed.hasFn(name));
}

test "known App methods are present on Linux source" {
    const linux = @embedFile("linux/app.zig");
    const body = structBody(linux, "pub const App = struct {");
    try std.testing.expect(hasPubFn(body, "registerGlobalShortcut"));
    try std.testing.expect(hasPubFn(body, "create"));
    try std.testing.expect(hasField(structBody(linux, "pub const Options = struct {"), "on_open_urls"));
}
