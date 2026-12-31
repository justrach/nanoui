//! Current host support for public features. `zig build platform` greps the
//! evidence. A `no` or `stub` cell needs an open issue's number, or a `why`.
//! Closing the gap means flipping the cell to `yes` in the same PR, or this
//! check fails. Which `App.Options` fields each host has is in
//! `src/host_contract.zig` alone.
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

pub const Want = enum {
    present,
    absent,
    /// `needle` is an `App.Options` hook, and `path` calls it: reads
    /// `options.<needle>` to call it (`orelse`, `) |f|`, `.?(`). A field's
    /// declaration is not a call.
    called,
    /// `path` never calls the hook `needle`.
    not_called,
};

pub const Ev = struct {
    path: []const u8,
    needle: []const u8,
    want: Want,
    /// The host whose cell a `called` line proves.
    host: ?Host = null,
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

pub const StubFile = struct {
    path: []const u8,
    issue: ?u32 = null,
    why: []const u8 = "",
};

pub const stub_files = [_]StubFile{
    .{ .path = "src/global_shortcuts_stub.zig", .why = "iOS and Android have no OS global shortcut API" },
};

pub const features = [_]Feature{
    // `App.Options` hooks: a `yes` cell needs a `called` line for that host,
    // or `validate` fails. A host that declares a hook and never calls it
    // is `no` (with an issue or a why) or `na`, never `yes`.
    .{
        .name = "App.Options.on_open_urls",
        .why = "Android's Options has no on_open_urls yet; Linux and Windows: the URLs a launch carries, not a running app's",
        .macos = .yes,
        .ios = .yes,
        .linux = .yes,
        .windows = .yes,
        .android = .no,
        .web = .na,
        .evidence = &.{
            .{ .path = "src/app.zig", .needle = "on_open_urls", .want = .called, .host = .macos },
            .{ .path = "src/ios/scenes.zig", .needle = "on_open_urls", .want = .called, .host = .ios },
            .{ .path = "src/linux/app.zig", .needle = "on_open_urls", .want = .called, .host = .linux },
            .{ .path = "src/windows/app.zig", .needle = "on_open_urls", .want = .called, .host = .windows },
            .{ .path = "src/android/app.zig", .needle = "on_open_urls", .want = .absent },
        },
    },
    .{
        .name = "App.Options.on_active",
        .macos = .yes,
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/app.zig", .needle = "on_active", .want = .called, .host = .macos },
            .{ .path = "src/linux/app.zig", .needle = "on_active", .want = .called, .host = .linux },
            .{ .path = "src/windows/app.zig", .needle = "on_active", .want = .called, .host = .windows },
        },
    },
    .{
        .name = "App.Options.on_reopen",
        .why = "the Dock's: Linux and Windows have no Dock, and nanoui keeps no single instance there",
        .macos = .yes,
        .evidence = &.{
            .{ .path = "src/app.zig", .needle = "on_reopen", .want = .called, .host = .macos },
            .{ .path = "src/linux/app.zig", .needle = "on_reopen", .want = .not_called },
            .{ .path = "src/windows/app.zig", .needle = "on_reopen", .want = .not_called },
        },
    },
    .{
        .name = "App.Options.on_continue_activity",
        .why = "Handoff is Apple's",
        .macos = .yes,
        .evidence = &.{
            .{ .path = "src/app.zig", .needle = "on_continue_activity", .want = .called, .host = .macos },
            .{ .path = "src/linux/app.zig", .needle = "on_continue_activity", .want = .not_called },
            .{ .path = "src/windows/app.zig", .needle = "on_continue_activity", .want = .not_called },
        },
    },
    .{
        .name = "time_driven pacing",
        .macos = .yes,
        .ios = .yes,
        .linux = .yes,
        .windows = .yes,
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/surface_pacing.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/web/web.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/linux/surface.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/windows/surface_pace.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/ios/surface.zig", .needle = "time_driven", .want = .present },
            .{ .path = "src/android/surface.zig", .needle = "time_driven", .want = .present },
        },
    },
    .{
        .name = "shader applies spin from time",
        .macos = .yes,
        .ios = .yes,
        .linux = .yes,
        .windows = .yes,
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/shader.metal", .needle = "xf.y * time", .want = .present },
            .{ .path = "src/ui/shader.glsl", .needle = "a_xf.y * time", .want = .present },
            .{ .path = "src/ui/shader.wgsl", .needle = "xf.y * params.time", .want = .present },
            .{ .path = "src/ios/surface.zig", .needle = "renderer.time", .want = .present },
            .{ .path = "src/ui/shader.hlsl", .needle = "xf.y * time", .want = .present },
            .{ .path = "src/ui/raster.zig", .needle = "xf[1]", .want = .present },
            .{ .path = "src/ui/shader.metal", .needle = "time / i.pulse.x", .want = .present },
            .{ .path = "src/ui/shader.glsl", .needle = "time / a_pulse.x", .want = .present },
            .{ .path = "src/ui/shader.wgsl", .needle = "params.time / i.pulse.x", .want = .present },
            .{ .path = "src/ui/shader.hlsl", .needle = "time / a.pulse.x", .want = .present },
            .{ .path = "src/ui/raster.zig", .needle = "i.pulse[0]", .want = .present },
        },
    },
    .{
        .name = "ui.access.announce reaches the OS",
        .why = "nanoui has no AT-SPI provider on Linux, so nothing there hears it; Android's yes holds only through a host the app supplies (android/access.zig's opt-in bridge)",
        .macos = .yes,
        .ios = .yes,
        .linux = .no,
        .windows = .yes,
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/ui/a11y.zig", .needle = "AXAnnouncementRequested", .want = .present },
            .{ .path = "src/ios/access.zig", .needle = "UIAccessibilityAnnouncementNotification", .want = .present },
            .{ .path = "src/android/access.zig", .needle = "announcement", .want = .present },
            .{ .path = "src/web/interaction.zig", .needle = "announcement", .want = .present },
            // Quoted: the name looked up at run time, not a comment's.
            .{ .path = "src/windows/automation_dispatch.zig", .needle = "\"UiaRaiseNotificationEvent\"", .want = .present },
        },
    },
    .{
        .name = "UIA text range line rectangles",
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/windows/automation_text.zig", .needle = "rangeRects", .want = .present },
        },
    },
    .{
        .name = "UIA spelling annotations on text ranges",
        .windows = .yes,
        .evidence = &.{
            // Beside the other ids in `TextAttributeId`.
            .{ .path = "src/windows/automation_model.zig", .needle = "pub const annotation_types", .want = .present },
            .{ .path = "src/windows/automation_attributes.zig", .needle = "annotations.types", .want = .present },
        },
    },
    .{
        .name = "access.document reaches the host",
        .why = "only Android's Snapshot carries published documents; the other hosts' screen reader bridges do not read them yet",
        .macos = .no,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .yes,
        .web = .no,
        .evidence = &.{
            .{ .path = "src/ui/access.zig", .needle = "pub const document ", .want = .present },
            .{ .path = "src/android/access.zig", .needle = "access.documents", .want = .present },
            .{ .path = "src/ui/a11y.zig", .needle = "access.documents", .want = .absent },
            .{ .path = "src/ios/access.zig", .needle = "access.documents", .want = .absent },
            .{ .path = "src/windows/automation.zig", .needle = "access.documents", .want = .absent },
            .{ .path = "src/windows/automation_text.zig", .needle = "access.documents", .want = .absent },
            .{ .path = "src/web/interaction.zig", .needle = "access.documents", .want = .absent },
        },
    },
    .{
        .name = "a11y page scroll reaches the host",
        .why = "access_scroll pages a scroll box from the last layout: VoiceOver's three-finger swipe on iOS, and an AXScrollArea's scroll bars on macOS; the other hosts' bridges do not call it yet",
        .macos = .yes,
        .ios = .yes,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .web = .no,
        .evidence = &.{
            .{ .path = "src/ui/access_scroll.zig", .needle = "pub fn pageBy(", .want = .present },
            .{ .path = "src/ui/a11y_scroll.zig", .needle = "access_scroll.pageBy", .want = .present },
            .{ .path = "src/ios/access.zig", .needle = "access_scroll.pageBy", .want = .present },
            .{ .path = "src/android/access.zig", .needle = "access_scroll", .want = .absent },
            .{ .path = "src/windows/automation.zig", .needle = "access_scroll", .want = .absent },
            .{ .path = "src/web/interaction.zig", .needle = "access_scroll", .want = .absent },
        },
    },
    .{
        .name = "Android IME selection range",
        .android = .yes,
        .evidence = &.{
            .{ .path = "src/android/ime.zig", .needle = "getSelectionStart", .want = .present },
            .{ .path = "src/android/ime.zig", .needle = "setSelection", .want = .present },
        },
    },
    .{
        .name = "Android keyboard after window focus",
        .android = .yes,
        .evidence = &.{
            .{ .path = "src/android/ime_sync_model.zig", .needle = "window_focused", .want = .present },
        },
    },
    .{
        .name = "Android glyph_fallback hooks",
        .android = .yes,
        .web = .yes,
        .evidence = &.{
            .{ .path = "src/web/web.zig", .needle = "glyph_fallback.Hooks", .want = .present },
            .{ .path = "src/android/surface.zig", .needle = "fallback_glyphs", .want = .present },
            .{ .path = "src/android/glyphs_model.zig", .needle = ") glyph_fallback.Hooks", .want = .present },
        },
    },
    .{
        .name = "PageOptions.transparent",
        .why = "Desktop only. iOS ignores the flag. macOS 10.14+ needs the private drawsBackground KVC key on WKWebViewConfiguration.",
        .macos = .yes,
        .ios = .stub,
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/page_webkit.zig", .needle = "objc.nsString(\"drawsBackground\")", .want = .present },
            .{ .path = "src/page_webkitgtk.zig", .needle = "webkit_web_view_set_background_color", .want = .present },
            .{ .path = "src/page_webview2.zig", .needle = "dock.prepareBackground(self, ctl)", .want = .present },
        },
    },
    .{
        .name = "PageOptions.ipc_policy",
        .macos = .yes,
        .ios = .yes,
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/window_types.zig", .needle = "ipc_policy", .want = .present },
            .{ .path = "src/page_ipc.zig", .needle = "PageIpcPolicy", .want = .present },
            .{ .path = "src/ipc.zig", .needle = "ipc_policy", .want = .present },
        },
    },
    .{
        .name = "Page.startFileDrag",
        .why = "iOS has no prepared-file drag session; startPageFileDrag returns FileDragUnsupported",
        .macos = .yes,
        .ios = .stub,
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/page_webkit.zig", .needle = "pub fn startFileDrag", .want = .present },
            .{ .path = "src/page_webview2.zig", .needle = "startFileDrag", .want = .present },
            .{ .path = "src/page_webkitgtk.zig", .needle = "startFileDrag", .want = .present },
            .{ .path = "src/ios/window.zig", .needle = "FileDragUnsupported", .want = .present },
        },
    },
    .{
        .name = "App.registerGlobalShortcut",
        .why = "iOS and Android give apps no system-wide shortcuts",
        .macos = .yes,
        .ios = .stub,
        .linux = .yes,
        .windows = .yes,
        .android = .stub,
        .evidence = &.{
            .{ .path = "src/global_shortcuts_mac.zig", .needle = "pub fn register", .want = .present },
            .{ .path = "src/windows/global_shortcuts.zig", .needle = "pub fn register", .want = .present },
            .{ .path = "src/linux/global_shortcuts.zig", .needle = "pub fn register", .want = .present },
            .{ .path = "src/linux/app.zig", .needle = "global_shortcuts_stub", .want = .absent },
            .{ .path = "src/ios/app.zig", .needle = "global_shortcuts_stub", .want = .present },
            .{ .path = "src/android/app.zig", .needle = "global_shortcuts_stub", .want = .present },
        },
    },
    .{
        .name = "the host's spell checker marks focused text",
        .why = "only macOS's checker is wired; elsewhere FocusedText.misspellings holds only what the app supplies",
        .macos = .yes,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .web = .no,
        .evidence = &.{
            .{ .path = "src/ui/input.zig", .needle = "misspellings", .want = .present },
            .{ .path = "src/ui/text_services_mac.zig", .needle = "spellings", .want = .present },
        },
    },
    .{
        .name = "Window.Options.backdrop and live material selection",
        .why = "Desktop system materials only. Linux needs GTK 4.24+ and ext-background-effect-v1 on Wayland.",
        .macos = .yes,
        .ios = .stub,
        .linux = .yes,
        .windows = .yes,
        .android = .stub,
        .evidence = &.{
            .{ .path = "src/backdrop_mac.zig", .needle = "NSGlassEffectView", .want = .present },
            .{ .path = "src/backdrop_mac.zig", .needle = "NSVisualEffectView", .want = .present },
            .{ .path = "src/linux/transparent.zig", .needle = "ext_background_effect_manager_v1", .want = .present },
            .{ .path = "src/linux/backdrop.zig", .needle = "gtk_snapshot_push_blur(", .want = .present },
            .{ .path = "src/linux/window.zig", .needle = "@import(\"backdrop.zig\").wrap(", .want = .present },
            .{ .path = "src/linux/backdrop.zig", .needle = "gtk_graphics_offload_new(content)", .want = .present },
            .{ .path = "src/windows/chrome.zig", .needle = "applyBackdrop(win)", .want = .present },
        },
    },
    .{
        .name = "Options.ignores_mouse lets clicks through",
        .why = "Windows is not wired yet (WS_EX_TRANSPARENT)",
        .macos = .yes,
        .linux = .yes,
        .windows = .no,
        .evidence = &.{
            .{ .path = "src/window.zig", .needle = "setIgnoresMouseEvents:", .want = .present },
            .{ .path = "src/linux/window_widget.zig", .needle = "gdk_surface_set_input_region", .want = .present },
            .{ .path = "src/linux/window_widget.zig", .needle = "gtk_widget_input_shape_combine_region", .want = .present },
            .{ .path = "src/windows/window.zig", .needle = "WS_EX_TRANSPARENT", .want = .absent },
        },
    },
    .{
        .name = "Options.always_on_top keeps the window above others",
        .why = "Wayland: only as a layer surface, or on XWayland; xdg-shell has no such request",
        .macos = .yes,
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{
            .{ .path = "src/window.zig", .needle = "NSFloatingWindowLevel", .want = .present },
            .{ .path = "src/windows/window.zig", .needle = "WS_EX_TOPMOST", .want = .present },
            .{ .path = "src/linux/window_widget.zig", .needle = "gtk_window_set_keep_above", .want = .present },
            .{ .path = "src/linux/widget_model.zig", .needle = "_NET_WM_STATE_ABOVE", .want = .present },
        },
    },
    .{
        .name = "Options.all_spaces shows it on every workspace",
        .why = "Windows has no public call for every virtual desktop; Wayland: only as a layer surface, or on XWayland",
        .macos = .yes,
        .linux = .yes,
        .windows = .no,
        .evidence = &.{
            .{ .path = "src/window.zig", .needle = "options.all_spaces", .want = .present },
            .{ .path = "src/linux/window_widget.zig", .needle = "gtk_window_stick", .want = .present },
            .{ .path = "src/linux/x11.zig", .needle = "setAllDesktops", .want = .present },
            .{ .path = "src/windows/window.zig", .needle = "all_spaces", .want = .absent },
        },
    },
    .{
        .name = "the Edit menu's Undo and Redo show Context.offerUndo",
        .why = "nanoui builds no menu bar there (menu_accel.zig keeps accelerators only); Ctrl+Z and Ctrl+Shift+Z reach the view either way",
        .macos = .yes,
        .ios = .no,
        .linux = .no,
        .windows = .no,
        .android = .no,
        .evidence = &.{
            .{ .path = "src/menu.zig", .needle = "menuWillOpen", .want = .present },
            .{ .path = "src/ui/textinput.zig", .needle = "undoItemFor", .want = .present },
            .{ .path = "src/menu_accel.zig", .needle = "undoItem", .want = .absent },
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
    for (stub_files) |s| {
        if (s.issue == null and s.why.len == 0) return error.StubUnexplained;
    }
    for (features) |f| try validateFeature(f);
}

/// A row of `App.Options` hooks: its `yes` cells need a call, not a field.
pub fn isHook(f: Feature) bool {
    return std.mem.startsWith(u8, f.name, "App.Options.on_");
}

pub fn validateFeature(f: Feature) !void {
    if (hasGap(f) and f.issue == null and f.why.len == 0) return error.FeatureGapNeedsIssue;
    if (!isHook(f)) return;
    // A declaration proves nothing about a hook.
    for (f.evidence) |ev| if (ev.want == .present) return error.HookEvidenceMustBeACall;
    for ([_]Host{ .macos, .ios, .linux, .windows, .android, .web }) |host| {
        if (kindOf(f, host) != .yes) continue;
        const called = for (f.evidence) |ev| {
            if (ev.want == .called and ev.host == host) break true;
        } else false;
        if (!called) return error.HookYesNeedsCallSite;
    }
}

test "matrix gaps are explained" {
    try validate();
}

test "a hook declared and never called cannot be yes" {
    const declared: Feature = .{
        .name = "App.Options.on_example",
        .linux = .yes,
        .evidence = &.{.{ .path = "src/linux/app.zig", .needle = "on_example", .want = .present }},
    };
    try std.testing.expectError(error.HookEvidenceMustBeACall, validateFeature(declared));
    const elsewhere: Feature = .{
        .name = "App.Options.on_example",
        .linux = .yes,
        .windows = .yes,
        .evidence = &.{.{ .path = "src/windows/app.zig", .needle = "on_example", .want = .called, .host = .windows }},
    };
    try std.testing.expectError(error.HookYesNeedsCallSite, validateFeature(elsewhere));
    const called: Feature = .{
        .name = "App.Options.on_example",
        .linux = .yes,
        .evidence = &.{.{ .path = "src/linux/app.zig", .needle = "on_example", .want = .called, .host = .linux }},
    };
    try validateFeature(called);
}
