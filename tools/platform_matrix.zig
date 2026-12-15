//! Current host support for public features. `zig build platform` greps the
//! evidence. A `no` or `stub` cell needs an issue number (or `why` for an
//! intentional absence). Closing the issue means flipping the cell to `yes`
//! in the same PR, or this check fails.
const std = @import("std");

pub const Host = enum { macos, ios, linux, windows, android, web };

pub const Kind = enum {
    /// Wired and used.
    yes,
    /// Compiles, returns Unsupported / no-ops.
    stub,
    /// Missing. Silent on this host.
    no,
    /// Not applicable.
    na,
};

pub const Want = enum { present, absent };

pub const Ev = struct {
    path: []const u8,
    needle: []const u8,
    want: Want,
};

pub const Feature = struct {
    name: []const u8,
    issue: ?u32 = null,
    why: []const u8 = "",
    macos: Kind = .na,
    ios: Kind = .na,
    linux: Kind = .na,
    windows: Kind = .na,
    android: Kind = .na,
    web: Kind = .na,
    evidence: []const Ev = &.{},
};

pub const OptionGap = struct {
    field: []const u8,
    /// Hosts whose `Options` struct must not contain `field`.
    absent: []const Host,
    issue: ?u32 = null,
    why: []const u8 = "",
};

pub const StubFile = struct {
    path: []const u8,
    issue: ?u32 = null,
    why: []const u8 = "",
};

pub const AlignCastAllow = struct {
    path: []const u8,
    ident: []const u8,
    issue: u32,
};

/// Hosts that expose `App.Options` (web's App is opaque).
pub const option_hosts = [_]struct { host: Host, path: []const u8 }{
    .{ .host = .macos, .path = "src/app.zig" },
    .{ .host = .ios, .path = "src/ios/app.zig" },
    .{ .host = .linux, .path = "src/linux/app.zig" },
    .{ .host = .windows, .path = "src/windows/app.zig" },
    .{ .host = .android, .path = "src/android/app.zig" },
};

pub const option_gaps = [_]OptionGap{
    .{ .field = "runtime_segfault_handler", .absent = &.{ .ios, .linux, .windows, .android }, .why = "Mac runtime debug handlers" },
    .{ .field = "about", .absent = &.{ .ios, .linux, .windows, .android }, .why = "AppKit About panel" },
    .{ .field = "on_activity", .absent = &.{ .macos, .linux, .windows }, .why = "mobile foreground" },
    .{ .field = "ctx", .absent = &.{ .ios, .android }, .issue = 490 },
    .{ .field = "on_open_urls", .absent = &.{ .ios, .android }, .issue = 490 },
    .{ .field = "on_reopen", .absent = &.{ .ios, .android }, .why = "Dock reopen" },
    .{ .field = "dock_menu", .absent = &.{ .ios, .android }, .why = "Dock menu" },
    .{ .field = "should_terminate", .absent = &.{ .ios, .android }, .why = "desktop quit veto" },
    .{ .field = "on_terminate", .absent = &.{ .ios, .android }, .why = "desktop quit" },
    .{ .field = "on_continue_activity", .absent = &.{ .ios, .android }, .why = "Handoff; mobile is a separate API" },
    .{ .field = "on_active", .absent = &.{ .ios, .android }, .why = "desktop active; mobile uses on_activity" },
    .{ .field = "on_settings", .absent = &.{ .ios, .android }, .why = "desktop Settings menu role" },
    .{ .field = "activation", .absent = &.{ .ios, .android }, .why = "Dock vs accessory" },
};

pub const stub_files = [_]StubFile{
    .{ .path = "src/global_shortcuts_stub.zig", .issue = 502, .why = "Linux; iOS/Android share the file because they have no OS global shortcut API" },
};

pub const aligncast_allow = [_]AlignCastAllow{
    .{ .path = "src/windows/task_dialog.zig", .ident = "proc", .issue = 515 },
};

pub const features = [_]Feature{
    .{
        .name = "App.Options.on_open_urls",
        .issue = 490,
        .macos = .yes,
        .ios = .no,
        .linux = .yes,
        .windows = .yes,
        .android = .no,
        .web = .na,
        .evidence = &.{
            .{ .path = "src/app.zig", .needle = "on_open_urls", .want = .present },
            .{ .path = "src/windows/app.zig", .needle = "on_open_urls", .want = .present },
            .{ .path = "src/linux/app.zig", .needle = "on_open_urls", .want = .present },
            .{ .path = "src/ios/app.zig", .needle = "on_open_urls", .want = .absent },
            .{ .path = "src/android/app.zig", .needle = "on_open_urls", .want = .absent },
        },
    },
    .{
        .name = "time_driven pacing",
        .issue = 489,
        .macos = .yes,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/surface_pacing.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/web/web.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/linux/surface.zig", .needle = "time_driven", .want = .absent },
            .{ .path = "src/windows/surface.zig", .needle = "time_driven", .want = .absent },
            .{ .path = "src/windows/surface_pace.zig", .needle = "time_driven", .want = .absent },
            .{ .path = "src/ios/surface.zig", .needle = "time_driven", .want = .absent },
            .{ .path = "src/android/surface.zig", .needle = "time_driven", .want = .absent },
        },
    },
    .{
        .name = "shader applies spin from time",
        .issue = 489,
        .macos = .yes,
        .ios = .yes,
        .linux = .yes,
        .windows = .no,
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/shader.metal", .needle = "xf.y * time", .want = .present },
            .{ .path = "src/ui/shader.glsl", .needle = "a_xf.y * time", .want = .present },
            .{ .path = "src/ui/shader.wgsl", .needle = "xf.y * params.time", .want = .present },
            .{ .path = "src/ui/shader.hlsl", .needle = "xf.y * time", .want = .absent },
            .{ .path = "src/ui/raster.zig", .needle = "xf[1]", .want = .absent },
            .{ .path = "src/ui/shader.metal", .needle = "time / i.pulse.x", .want = .present },
            .{ .path = "src/ui/shader.glsl", .needle = "time / a_pulse.x", .want = .present },
            .{ .path = "src/ui/shader.wgsl", .needle = "params.time / i.pulse.x", .want = .present },
            .{ .path = "src/ui/shader.hlsl", .needle = "time / a.pulse.x", .want = .absent },
            .{ .path = "src/ui/raster.zig", .needle = "i.pulse[0]", .want = .absent },
        },
    },
    .{
        .name = "ui.access.announce reaches the OS",
        .issue = 491,
        .macos = .yes,
        .ios = .yes,
        .linux = .no,
        .windows = .no,
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/a11y.zig", .needle = "AXAnnouncementRequested", .want = .present },
            .{ .path = "src/ios/access.zig", .needle = "UIAccessibilityAnnouncementNotification", .want = .present },
            .{ .path = "src/android/access.zig", .needle = "announcement", .want = .present },
            .{ .path = "src/web/interaction.zig", .needle = "announcement", .want = .present },
            .{ .path = "src/windows/automation.zig", .needle = "UiaRaiseNotificationEvent", .want = .absent },
        },
    },
    .{
        .name = "UIA text range line rectangles",
        .issue = 492,
        .windows = .no,
        .evidence = &.{
            .{ .path = "src/windows/automation_text.zig", .needle = "fn trGetAttributeValue", .want = .present },
            .{ .path = "src/windows/automation_text.zig", .needle = "rangeRects", .want = .absent },
        },
    },
    .{
        .name = "access.document for custom editors",
        .issue = 493,
        .macos = .no,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .web = .no,
        .evidence = &.{
            .{ .path = "src/ui/access.zig", .needle = "pub fn document", .want = .absent },
        },
    },
    .{
        .name = "Android IME selection range",
        .issue = 494,
        .android = .no,
        .evidence = &.{
            .{ .path = "src/android/ime.zig", .needle = "getSelectionStart", .want = .absent },
            .{ .path = "src/android/ime.zig", .needle = "setSelection", .want = .present },
        },
    },
    .{
        .name = "Android keyboard after window focus",
        .issue = 495,
        .android = .no,
        .evidence = &.{
            .{ .path = "src/android/ime_sync_model.zig", .needle = "window_focused", .want = .absent },
        },
    },
    .{
        .name = "Android glyph_fallback hooks",
        .issue = 499,
        .android = .no,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/web/web.zig", .needle = "glyph_fallback.Hooks", .want = .present },
            .{ .path = "src/android/surface.zig", .needle = "fallback_glyphs", .want = .absent },
            .{ .path = "src/android/glyphs.zig", .needle = "glyph_fallback.Hooks", .want = .absent },
        },
    },
    .{
        .name = "PageOptions.ipc origin policy",
        .issue = 500,
        .macos = .no,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .web = .na,
        .evidence = &.{
            .{ .path = "src/window_types.zig", .needle = "ipc_policy", .want = .absent },
            .{ .path = "src/window_types.zig", .needle = "PageIpcPolicy", .want = .absent },
            .{ .path = "src/page_ipc.zig", .needle = "PageIpcPolicy", .want = .absent },
        },
    },
    .{
        .name = "Page.startFileDrag",
        .issue = 501,
        .macos = .yes,
        .linux = .no,
        .windows = .no,
        .evidence = &.{
            .{ .path = "src/page_webkit.zig", .needle = "pub fn startFileDrag", .want = .present },
            .{ .path = "src/page_webview2.zig", .needle = "startFileDrag", .want = .absent },
            .{ .path = "src/page_webkitgtk.zig", .needle = "startFileDrag", .want = .absent },
        },
    },
    .{
        .name = "App.registerGlobalShortcut",
        .issue = 502,
        .macos = .yes,
        .ios = .stub,
        .linux = .stub,
        .windows = .yes,
        .android = .stub,
        .evidence = &.{
            .{ .path = "src/global_shortcuts_mac.zig", .needle = "pub fn register", .want = .present },
            .{ .path = "src/windows/global_shortcuts.zig", .needle = "pub fn register", .want = .present },
            .{ .path = "src/linux/app.zig", .needle = "global_shortcuts_stub", .want = .present },
            .{ .path = "src/ios/app.zig", .needle = "global_shortcuts_stub", .want = .present },
            .{ .path = "src/android/app.zig", .needle = "global_shortcuts_stub", .want = .present },
        },
    },
    .{
        .name = "text_services.SpellMatch stored",
        .issue = 524,
        .macos = .no,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .web = .no,
        .evidence = &.{
            .{ .path = "src/ui/text_services.zig", .needle = "pub const SpellMatch", .want = .present },
            .{ .path = "src/ui/context.zig", .needle = "SpellMatch", .want = .absent },
        },
    },
};

pub fn kindOf(f: Feature, host: Host) Kind {
    return switch (host) {
        .macos => f.macos,
        .ios => f.ios,
        .linux => f.linux,
        .windows => f.windows,
        .android => f.android,
        .web => f.web,
    };
}

pub fn hasGap(f: Feature) bool {
    const kinds = [_]Kind{ f.macos, f.ios, f.linux, f.windows, f.android, f.web };
    for (kinds) |k| if (k == .no or k == .stub) return true;
    return false;
}

pub fn validate() !void {
    for (option_gaps) |g| {
        if (g.issue == null and g.why.len == 0) return error.OptionGapUnexplained;
    }
    for (stub_files) |s| {
        if (s.issue == null and s.why.len == 0) return error.StubUnexplained;
    }
    for (features) |f| {
        if (hasGap(f) and f.issue == null and f.why.len == 0) return error.FeatureGapNeedsIssue;
    }
}

test "matrix gaps are explained" {
    try validate();
}
