//! WebKitGTK and JavaScriptCore, loaded when a window first shows a page (as
//! `gtk.zig` loads GTK): no headers and no libraries at build time. Each
//! function is looked up by its field's name.
//!
//! A WebKitGTK is built for one GTK, and two GTKs in one process abort. So
//! 6.0 goes with GTK 4, and 4.1 or 4.0 with GTK 3.
const std = @import("std");
const gtk = @import("gtk.zig");

extern "c" var environ: [*:null]const ?[*:0]const u8;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn posix_spawnp(pid: *c_int, file: [*:0]const u8, actions: ?*const anyopaque, attr: ?*const anyopaque, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn posix_spawn_file_actions_init(actions: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_destroy(actions: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_addopen(actions: *anyopaque, fd: c_int, path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;

const Obj = *anyopaque;
const Str = [*:0]const u8;
const OptStr = ?[*:0]const u8;

pub const SchemeFn = *const fn (request: Obj, data: ?*anyopaque) callconv(.c) void;

/// What every supported WebKitGTK has: 2.40 and later, because
/// `webkit_web_view_evaluate_javascript` is 2.40's.
pub const Api = struct {
    webkit_web_context_register_uri_scheme: *const fn (context: Obj, scheme: Str, callback: SchemeFn, data: ?*anyopaque, destroy: ?*anyopaque) callconv(.c) void,
    webkit_web_context_get_security_manager: *const fn (context: Obj) callconv(.c) Obj,
    webkit_security_manager_register_uri_scheme_as_secure: *const fn (manager: Obj, scheme: Str) callconv(.c) void,
    webkit_security_manager_register_uri_scheme_as_cors_enabled: *const fn (manager: Obj, scheme: Str) callconv(.c) void,
    webkit_web_view_get_type: *const fn () callconv(.c) usize,
    webkit_web_view_load_uri: *const fn (view: Obj, uri: Str) callconv(.c) void,
    webkit_web_view_get_uri: *const fn (view: Obj) callconv(.c) OptStr,
    webkit_web_view_get_settings: *const fn (view: Obj) callconv(.c) Obj,
    webkit_web_view_get_user_content_manager: *const fn (view: Obj) callconv(.c) Obj,
    webkit_web_view_evaluate_javascript: *const fn (view: Obj, script: [*]const u8, length: isize, world: OptStr, source_uri: OptStr, cancellable: ?Obj, callback: ?*anyopaque, data: ?*anyopaque) callconv(.c) void,
    webkit_settings_set_enable_developer_extras: *const fn (settings: Obj, on: c_int) callconv(.c) void,
    webkit_user_script_new: *const fn (source: Str, frames: c_int, time: c_int, allow: ?*anyopaque, block: ?*anyopaque) callconv(.c) Obj,
    webkit_user_script_unref: *const fn (script: Obj) callconv(.c) void,
    webkit_user_content_manager_add_script: *const fn (manager: Obj, script: Obj) callconv(.c) void,
    // 4.x takes the first two; 6.0 also a world, null for the page's own.
    webkit_user_content_manager_register_script_message_handler: *const fn (manager: Obj, name: Str, world: OptStr) callconv(.c) c_int,
    webkit_uri_scheme_request_get_path: *const fn (request: Obj) callconv(.c) Str,
    webkit_uri_scheme_request_get_web_view: *const fn (request: Obj) callconv(.c) Obj,
    webkit_uri_scheme_request_finish_with_response: *const fn (request: Obj, response: Obj) callconv(.c) void,
    webkit_uri_scheme_response_new: *const fn (stream: Obj, length: i64) callconv(.c) Obj,
    webkit_uri_scheme_response_set_content_type: *const fn (response: Obj, content_type: Str) callconv(.c) void,
    webkit_uri_scheme_response_set_status: *const fn (response: Obj, code: c_uint, reason: OptStr) callconv(.c) void,
    jsc_value_to_string: *const fn (value: Obj) callconv(.c) ?[*:0]u8,
};

/// The posting frame's JSC context: not every WebKitGTK re-exports these
/// from libwebkit, so they are loaded from it or from JavaScriptCore.
/// Property access, not `jsc_context_evaluate`: evaluating from the
/// script-message handler reenters a live JS stack and can yield garbage.
pub const JscFrame = struct {
    jsc_value_get_context: *const fn (value: Obj) callconv(.c) ?Obj,
    jsc_context_get_global_object: *const fn (ctx: Obj) callconv(.c) ?Obj,
    jsc_value_object_get_property: *const fn (value: Obj, name: Str) callconv(.c) ?Obj,
    jsc_value_is_equal: *const fn (value: Obj, other: Obj) callconv(.c) c_int,
    jsc_value_is_object: *const fn (value: Obj) callconv(.c) c_int,
    jsc_value_is_string: *const fn (value: Obj) callconv(.c) c_int,
};

/// Optional request-building & policy APIs (`PageRequest` headers + cross-origin redirect stripping).
pub const RequestApi = struct {
    webkit_uri_request_new: *const fn (uri: Str) callconv(.c) Obj,
    webkit_uri_request_get_uri: *const fn (request: Obj) callconv(.c) OptStr,
    webkit_uri_request_get_http_headers: *const fn (request: Obj) callconv(.c) ?Obj,
    webkit_web_view_load_request: *const fn (view: Obj, request: Obj) callconv(.c) void,
    webkit_navigation_policy_decision_get_navigation_action: *const fn (decision: Obj) callconv(.c) ?Obj,
    webkit_navigation_action_get_request: *const fn (action: Obj) callconv(.c) ?Obj,
    webkit_policy_decision_ignore: *const fn (decision: Obj) callconv(.c) void,
    soup_message_headers_replace: *const fn (hdrs: Obj, name: Str, value: Str) callconv(.c) void,
};

/// WebKitGTK 6.0's own: the profile is a network session.
pub const Api6 = struct {
    webkit_web_context_new: *const fn () callconv(.c) Obj,
    webkit_network_session_new: *const fn (data: Str, cache: Str) callconv(.c) Obj,
    webkit_network_session_new_ephemeral: *const fn () callconv(.c) ?Obj,
};

/// WebKitGTK 4.x's own: the profile is a data manager, and script messages
/// arrive wrapped.
pub const Api4x = struct {
    webkit_web_context_new_with_website_data_manager: *const fn (manager: Obj) callconv(.c) ?Obj,
    webkit_website_data_manager_get_type: *const fn () callconv(.c) usize,
    webkit_website_data_manager_new_ephemeral: *const fn () callconv(.c) ?Obj,
    webkit_javascript_result_get_js_value: *const fn (result: Obj) callconv(.c) Obj,
};

/// Host-controlled downloads (`PageOptions.download`, `page_download.zig`):
/// the same in 4.x and 6.0, where 2.40 made `decide-destination` answerable
/// later and `webkit_download_set_destination` take an absolute path in both.
/// Only `download-started`'s source differs: the view's web context in 4.x,
/// its network session in 6.0 (`DownloadSource6`).
pub const DownloadApi = struct {
    webkit_web_view_get_context: *const fn (view: Obj) callconv(.c) ?Obj,
    webkit_download_get_web_view: *const fn (download: Obj) callconv(.c) ?Obj,
    webkit_download_get_request: *const fn (download: Obj) callconv(.c) ?Obj,
    webkit_download_get_response: *const fn (download: Obj) callconv(.c) ?Obj,
    webkit_download_set_destination: *const fn (download: Obj, destination: Str) callconv(.c) void,
    webkit_download_set_allow_overwrite: *const fn (download: Obj, allowed: c_int) callconv(.c) void,
    webkit_download_cancel: *const fn (download: Obj) callconv(.c) void,
    webkit_uri_request_get_uri: *const fn (request: Obj) callconv(.c) OptStr,
    webkit_uri_response_get_uri: *const fn (response: Obj) callconv(.c) OptStr,
    webkit_uri_response_get_suggested_filename: *const fn (response: Obj) callconv(.c) OptStr,
    webkit_uri_response_get_mime_type: *const fn (response: Obj) callconv(.c) OptStr,
    webkit_uri_response_get_content_length: *const fn (response: Obj) callconv(.c) u64,
    webkit_uri_response_get_http_headers: *const fn (response: Obj) callconv(.c) ?Obj,
    soup_message_headers_get_one: *const fn (headers: Obj, name: Str) callconv(.c) OptStr,
    g_quark_try_string: *const fn (name: Str) callconv(.c) u32,
    webkit_response_policy_decision_get_response: *const fn (decision: Obj) callconv(.c) ?Obj,
    webkit_response_policy_decision_is_mime_type_supported: *const fn (decision: Obj) callconv(.c) c_int,
    webkit_response_policy_decision_is_main_frame_main_resource: *const fn (decision: Obj) callconv(.c) c_int,
    webkit_policy_decision_download: *const fn (decision: Obj) callconv(.c) void,
};

pub const DownloadSource6 = struct {
    webkit_web_view_get_network_session: *const fn (view: Obj) callconv(.c) ?Obj,
};

pub var api: Api = undefined;
pub var v6: Api6 = undefined;
pub var v4x: Api4x = undefined;
pub var req_api: RequestApi = undefined;
pub var nav_is_redirect: ?*const fn (action: Obj) callconv(.c) c_int = null;
pub var has_request_api = false;
pub var dl_api: DownloadApi = undefined;
pub var dl6: DownloadSource6 = undefined;
pub var has_download_api = false;
pub var jsc_frame: JscFrame = undefined;
pub var has_jsc_frame = false;
/// WebKitGTK 6.0 is loaded (else 4.1 or 4.0).
pub var six = false;
/// 6.0 is here, and bubblewrap can't run for it (`sandboxFails`).
pub var blocked = false;
var state: enum { untried, loaded, missing } = .untried;
var sandbox_fails: ?bool = null;

const name6 = "libwebkitgtk-6.0.so.4";
const names4x = [_][*:0]const u8{ "libwebkit2gtk-4.1.so.0", "libwebkit2gtk-4.0.so.37" };

/// Before GTK is chosen, for an app whose first window shows a page: picks
/// the GTK that has a WebKitGTK. GTK 4 is preferred, as it is for native UI,
/// but only with 6.0 and only where its sandbox can start; many machines have
/// GTK 4 and only 4.1.
pub fn prepare() void {
    const three = gtk.wantsThree();
    const six_here = !three and open(name6) != null;
    if (six_here and !sandboxFails()) return;
    for (names4x) |n| if (open(n) != null) {
        gtk.force3 = true;
        if (six_here) std.log.info("nanoui: bubblewrap can't run here: pages take WebKitGTK 4.x, without WebKit's sandbox", .{});
        return;
    };
}

/// Whether 6.0's web process can't start here. 6.0 always sandboxes it with
/// bubblewrap, which can't run where user namespaces are restricted (Ubuntu
/// 24.04's AppArmor, some containers), and WebKitGTK 2.52 then aborts the
/// whole app. Only asked when WebKit would use bubblewrap: not when it's told
/// not to, and not in Flatpak, Snap or a Podman container, where it decides
/// for itself (its `shouldUseBubblewrap`).
pub fn sandboxFails() bool {
    if (sandbox_fails == null) sandbox_fails = !skipsBubblewrap() and refuses("bwrap");
    return sandbox_fails.?;
}

fn skipsBubblewrap() bool {
    const env = std.c.getenv;
    return env("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS") != null or
        access("/.flatpak-info", 0) == 0 or
        access("/run/.containerenv", 0) == 0 or
        (env("SNAP") != null and env("SNAP_NAME") != null and env("SNAP_REVISION") != null);
}

/// Runs what WebKit itself runs to see whether bubblewrap works in a
/// container. Only a refusal counts: without the program nothing is known
/// (a WebKitGTK built to need it depends on it).
pub fn refuses(file: [*:0]const u8) bool {
    const argv = [_:null]?[*:0]const u8{ file, "--ro-bind", "/", "/", "--proc", "/proc", "--dev", "/dev", "--unshare-all", "true" };
    // glibc's posix_spawn_file_actions_t is 80 bytes.
    var actions: [128]u8 align(@alignOf(usize)) = undefined;
    if (posix_spawn_file_actions_init(&actions) != 0) return false;
    defer _ = posix_spawn_file_actions_destroy(&actions);
    const write_only = 1;
    for ([_]c_int{ 1, 2 }) |fd| _ = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", write_only, 0);
    var pid: c_int = 0;
    if (posix_spawnp(&pid, file, &actions, null, &argv, environ) != 0) return false;
    var status: c_int = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (std.c.errno(-1) != .INTR) return false;
    }
    return status != 0;
}

fn open(name: [*:0]const u8) ?*anyopaque {
    return std.c.dlopen(name, .{ .LAZY = true });
}

/// Loads the WebKitGTK of the GTK that is loaded; false when there is none,
/// or when it is too old. GTK must be loaded first.
pub fn load() bool {
    switch (state) {
        .loaded => return true,
        .missing => return false,
        .untried => {},
    }
    state = .missing;
    if (gtk.v4) {
        const lib = open(name6) orelse return false;
        if (sandboxFails()) {
            blocked = true;
            std.log.warn("nanoui: bubblewrap can't run here, and WebKitGTK 6.0 needs it", .{});
            return false;
        }
        if (!table(Api, lib, &api) or !table(Api6, lib, &v6)) return false;
        six = true;
        has_request_api = optionalTable(RequestApi, lib, &req_api);
        if (has_request_api) nav_is_redirect = lookupSym(?*const fn (Obj) callconv(.c) c_int, lib, "webkit_navigation_action_is_redirect");
        has_download_api = optionalTable(DownloadApi, lib, &dl_api) and optionalTable(DownloadSource6, lib, &dl6);
        has_jsc_frame = loadJscFrame(lib);
    } else {
        const lib = for (names4x) |n| {
            if (open(n)) |l| break l;
        } else return false;
        if (!table(Api, lib, &api) or !table(Api4x, lib, &v4x)) return false;
        has_request_api = optionalTable(RequestApi, lib, &req_api);
        if (has_request_api) nav_is_redirect = lookupSym(?*const fn (Obj) callconv(.c) c_int, lib, "webkit_navigation_action_is_redirect");
        has_download_api = optionalTable(DownloadApi, lib, &dl_api);
        has_jsc_frame = loadJscFrame(lib);
    }
    state = .loaded;
    return true;
}

fn loadJscFrame(lib: *anyopaque) bool {
    if (optionalTable(JscFrame, lib, &jsc_frame)) return true;
    const extra: []const [*:0]const u8 = if (six)
        &.{"libjavascriptcoregtk-6.0.so.1"}
    else
        &.{ "libjavascriptcoregtk-4.1.so.0", "libjavascriptcoregtk-4.0.so.18" };
    for (extra) |n| if (open(n)) |j| {
        if (optionalTable(JscFrame, j, &jsc_frame)) return true;
    };
    return false;
}

fn lookupSym(comptime T: type, lib: *anyopaque, name: [*:0]const u8) T {
    const sym = std.c.dlsym(lib, name) orelse std.c.dlsym(null, name) orelse return null;
    return @ptrCast(@alignCast(sym));
}

fn optionalTable(comptime T: type, lib: *anyopaque, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse std.c.dlsym(null, name) orelse return false;
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

fn table(comptime T: type, lib: *anyopaque, out: *T) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const sym = std.c.dlsym(lib, name) orelse {
            std.log.warn("nanoui: WebKitGTK lacks {s} (2.40 or later is needed)", .{name});
            return false;
        };
        @field(out.*, name) = @ptrCast(@alignCast(sym));
    }
    return true;
}

// `WebKitUserContentInjectedFrames` and `WebKitUserScriptInjectionTime`.
pub const top_frame = 1;
pub const document_start = 0;
