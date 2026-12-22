//! Dialogs on Linux: GTK's message dialogs and native file choosers (the
//! desktop portal's where there is one), modal on the main thread. GTK 4's
//! answer with a "response" signal, waited for on GLib's loop.
const std = @import("std");
const gtk = @import("gtk.zig");
const Window = @import("window.zig").Window;
const app = @import("app.zig");
const dialog_types = @import("../dialog_types.zig");

pub const OpenOptions = dialog_types.OpenOptions;
pub const SaveOptions = dialog_types.SaveOptions;
pub const MessageKind = dialog_types.MessageKind;
pub const MessageOptions = dialog_types.MessageOptions;
pub const MessageResult = dialog_types.MessageResult;
pub const freePaths = dialog_types.freePaths;
pub const Filter = dialog_types.Filter;
pub const OpenResult = dialog_types.OpenResult;
pub const SaveResult = dialog_types.SaveResult;
pub const PromptOptions = dialog_types.PromptOptions;
pub const PromptResult = dialog_types.PromptResult;
pub const OpenCallback = dialog_types.OpenCallback;
pub const SaveCallback = dialog_types.SaveCallback;
pub const PromptCallback = dialog_types.PromptCallback;
pub const MessageSheetResult = dialog_types.MessageSheetResult;
pub const MessageCallback = dialog_types.MessageCallback;

fn z(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

/// A GTK 4 dialog's answer, waited for.
const Answer = struct {
    response: ?c_int = null,
    fn on(_: *anyopaque, response: c_int, data: ?*anyopaque) callconv(.c) void {
        const a: *Answer = @ptrCast(@alignCast(data));
        a.response = response;
    }
    fn wait(a: *Answer) c_int {
        while (a.response == null) _ = gtk.api.g_main_context_iteration(null, 1);
        return a.response.?;
    }
};

/// A chooser waiting inside the GTK loop. Window destruction clears the
/// owner before dispatching the app's close callback.
pub const ChooserWait = struct {
    owner: ?*Window,
    chooser: *anyopaque,
    answer: Answer = .{},

    pub fn ownerClosed(wait: *ChooserWait) void {
        wait.owner = null;
        wait.answer.response = -6; // GTK_RESPONSE_CANCEL
        gtk.api.gtk_native_dialog_hide(wait.chooser);
    }
};

fn chooserParent(owner: ?*Window) !?*gtk.Widget {
    const win = owner orelse return null;
    if (win.closed) return error.ChooserOwnerUnavailable;
    if (win.file_chooser != null) return error.ChooserBusy;
    return win.gtkwindow orelse error.ChooserOwnerUnavailable;
}

fn runChooser(chooser: *anyopaque, owner: ?*Window) c_int {
    // A chooser drawn in process is not one of the app's windows: whether the
    // person left the app while it was up is asked once it has answered.
    defer app.noticeActive();
    if (!gtk.v4 and owner == null) return gtk.v3.gtk_native_dialog_run(chooser);
    var wait: ChooserWait = .{ .owner = owner, .chooser = chooser };
    if (owner) |win| {
        win.file_chooser = &wait;
        gtk.api.gtk_native_dialog_set_modal(chooser, 1);
    }
    defer if (wait.owner) |win| {
        win.file_chooser = null;
    };
    const handler = gtk.api.g_signal_connect_data(chooser, "response", @ptrCast(&Answer.on), &wait.answer, null, 0);
    defer gtk.api.g_signal_handler_disconnect(chooser, handler);
    gtk.api.gtk_native_dialog_show(chooser);
    return wait.answer.wait();
}

/// How long a GTK 4 chooser is kept, hidden, after it answers. This works
/// around GTK 4 itself: destroying the chooser disposes its path bar while
/// the path bar's own file queries are still pending, and when they finish
/// (cancelled) their callback writes to the disposed path bar and crashes
/// (gtk_path_bar_set_file_finish; GTK 3's cancelled path leaves the bar
/// alone). GTK says nothing when those queries are done, so the chooser is
/// let go after a delay that local queries finish well within; a query
/// slower than this (a slow remote folder) could still race.
const chooser_release_ms = 2000;

fn freeChooser(chooser: *anyopaque, owned: bool) void {
    if (gtk.v4) {
        // Out of sight now, destroyed later from one timeout that holds the
        // only reference. It touches nothing but the chooser, whose owner
        // window it doesn't keep (GTK drops that on the owner's destroy).
        // If the app stops first, the timeout still runs whenever GLib's
        // loop next turns, or the process ends with the chooser unfreed:
        // releasing it at teardown would bring back the race it avoids.
        gtk.api.gtk_native_dialog_hide(chooser);
        _ = gtk.api.g_timeout_add(chooser_release_ms, releaseChooser, chooser);
        return;
    }
    if (owned) gtk.api.gtk_native_dialog_destroy(chooser);
    gtk.api.g_object_unref(chooser);
}

fn releaseChooser(data: ?*anyopaque) callconv(.c) c_int {
    const chooser = data orelse return 0;
    gtk.api.gtk_native_dialog_destroy(chooser);
    gtk.api.g_object_unref(chooser);
    return 0; // G_SOURCE_REMOVE: once
}

fn setFolder(chooser: *anyopaque, path: [*:0]const u8) void {
    if (!gtk.v4) {
        _ = gtk.v3.gtk_file_chooser_set_current_folder(chooser, path);
        return;
    }
    const file = gtk.v4api.g_file_new_for_path(path);
    defer gtk.api.g_object_unref(file);
    _ = gtk.v4api.gtk_file_chooser_set_current_folder(chooser, file, null);
}

/// A GFile's path, as `gpa`'s; the file is released.
fn pathOf(gpa: std.mem.Allocator, file: *anyopaque) !?[]u8 {
    defer gtk.api.g_object_unref(file);
    const p = gtk.v4api.g_file_get_path(file) orelse return null;
    defer gtk.api.g_free(p);
    return try gpa.dupe(u8, std.mem.span(p));
}

pub fn open(gpa: std.mem.Allocator, opts: OpenOptions) !?[][]u8 {
    return openOwned(gpa, opts, null);
}

/// Open a modal chooser for a live GTK window. Closing it cancels the chooser.
pub fn openForWindow(gpa: std.mem.Allocator, window: *Window, opts: OpenOptions) !?[][]u8 {
    return openOwned(gpa, opts, window);
}

fn applyFilters(chooser: *anyopaque, filters: []const Filter, extensions: []const []const u8) void {
    const g = &gtk.api;
    var one: [1]Filter = undefined;
    const list = dialog_types.groups(filters, extensions, &one);
    for (list) |f| {
        const gf = g.gtk_file_filter_new();
        var nb: [128]u8 = undefined;
        if (f.name.len > 0) g.gtk_file_filter_set_name(gf, z(&nb, f.name));
        if (f.extensions.len == 0) {
            g.gtk_file_filter_add_pattern(gf, "*");
        } else for (f.extensions) |ext| {
            var pbuf: [256]u8 = undefined;
            if (dialog_types.gtkCaseInsensitivePattern(&pbuf, ext)) |pat| g.gtk_file_filter_add_pattern(gf, pat);
        }
        g.gtk_file_chooser_add_filter(chooser, gf);
    }
}

fn openOwned(gpa: std.mem.Allocator, opts: OpenOptions, owner: ?*Window) !?[][]u8 {
    if (!gtk.ready()) return error.GtkMissing;
    const g = &gtk.api;
    var tb: [256]u8 = undefined;
    // Open file 0, select folder 2.
    const action: c_int = if (opts.directories and !opts.files) 2 else 0;
    const chooser = g.gtk_file_chooser_native_new(z(&tb, if (opts.title.len > 0) opts.title else "Open"), try chooserParent(owner), action, null, null);
    defer freeChooser(chooser, owner != null);
    g.gtk_file_chooser_set_select_multiple(chooser, @intFromBool(opts.multiple));
    if (action == 0) applyFilters(chooser, opts.filters, opts.extensions);
    var db: [1024]u8 = undefined;
    if (opts.directory.len > 0) setFolder(chooser, z(&db, opts.directory));
    // GTK_RESPONSE_ACCEPT is -3.
    if (runChooser(chooser, owner) != -3) return null;
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    if (gtk.v4) {
        const files = gtk.v4api.gtk_file_chooser_get_files(chooser);
        defer g.g_object_unref(files);
        var i: c_uint = 0;
        while (i < gtk.v4api.g_list_model_get_n_items(files)) : (i += 1) {
            const file = gtk.v4api.g_list_model_get_item(files, i) orelse continue;
            if (try pathOf(gpa, file)) |p| try paths.append(gpa, p);
        }
        return try paths.toOwnedSlice(gpa);
    }
    const list = gtk.v3.gtk_file_chooser_get_filenames(chooser);
    var node = list;
    while (node) |n| : (node = n.next) {
        const name: [*:0]u8 = @ptrCast(n.data orelse continue);
        try paths.append(gpa, try gpa.dupe(u8, std.mem.span(name)));
        g.g_free(name);
    }
    g.g_slist_free(list);
    return try paths.toOwnedSlice(gpa);
}

pub fn save(gpa: std.mem.Allocator, opts: SaveOptions) !?[]u8 {
    return saveOwned(gpa, opts, null);
}

/// Save with a modal chooser owned by a live GTK window.
pub fn saveForWindow(gpa: std.mem.Allocator, window: *Window, opts: SaveOptions) !?[]u8 {
    return saveOwned(gpa, opts, window);
}

fn saveOwned(gpa: std.mem.Allocator, opts: SaveOptions, owner: ?*Window) !?[]u8 {
    if (!gtk.ready()) return error.GtkMissing;
    const g = &gtk.api;
    var tb: [256]u8 = undefined;
    const chooser = g.gtk_file_chooser_native_new(z(&tb, if (opts.title.len > 0) opts.title else "Save"), try chooserParent(owner), 1, null, null);
    defer freeChooser(chooser, owner != null);
    applyFilters(chooser, opts.filters, opts.extensions);
    var nb: [512]u8 = undefined;
    if (opts.name.len > 0) g.gtk_file_chooser_set_current_name(chooser, z(&nb, opts.name));
    var db: [1024]u8 = undefined;
    if (opts.directory.len > 0) setFolder(chooser, z(&db, opts.directory));
    if (runChooser(chooser, owner) != -3) return null;
    if (gtk.v4) return pathOf(gpa, gtk.v4api.gtk_file_chooser_get_file(chooser) orelse return null);
    const name = gtk.v3.gtk_file_chooser_get_filename(chooser) orelse return null;
    defer g.g_free(name);
    return try gpa.dupe(u8, std.mem.span(name));
}

fn dialogActive(_: *gtk.Widget, _: *anyopaque, _: ?*anyopaque) callconv(.c) void {
    app.noticeActive();
}

pub fn message(opts: MessageOptions) MessageResult {
    if (!gtk.ready()) return .{ .button = 0 };
    const g = &gtk.api;
    var tb: [1024]u8 = undefined;
    // Info 0, warning 1, error 3; no buttons of its own (0): ours follow.
    const kind: c_int = switch (opts.kind) {
        .info => 0,
        .warning => 1,
        .critical => 3,
    };
    const dlg = g.gtk_message_dialog_new(null, 2, kind, 0, "%s", z(&tb, opts.title));
    defer if (gtk.v4) gtk.v4api.gtk_window_destroy(dlg) else gtk.v3.gtk_widget_destroy(dlg);
    // The dialog's focus is the app's (`Options.on_active`): leaving the app
    // while it is up is heard, and its going is asked about.
    const active_signal = g.g_signal_connect_data(dlg, "notify::is-active", @ptrCast(&dialogActive), null, null, 0);
    defer {
        g.g_signal_handler_disconnect(dlg, active_signal);
        app.noticeActive();
    }
    const labels: []const []const u8 = if (opts.buttons.len > 0) opts.buttons else &.{"OK"};
    // GTK puts the last added at the right, where the default goes.
    var i = labels.len;
    while (i > 0) {
        i -= 1;
        var lb: [128]u8 = undefined;
        _ = g.gtk_dialog_add_button(dlg, z(&lb, labels[i]), @intCast(i));
    }
    const r = if (gtk.v4) blk: {
        var a: Answer = .{};
        gtk.connect(dlg, "response", @ptrCast(&Answer.on), &a);
        g.gtk_window_present(dlg);
        break :blk a.wait();
    } else gtk.v3.gtk_dialog_run(dlg);
    return .{ .button = if (r >= 0) @intCast(r) else labels.len - 1 };
}

test "GTK file chooser filters accept compound extensions when display is ready" {
    if (!gtk.ready()) return error.SkipZigTest;
    const g = &gtk.api;
    const chooser = g.gtk_file_chooser_native_new("Filter test", null, 0, null, null);
    defer freeChooser(chooser, false);
    const list = [_]Filter{
        .{ .name = "Compressed datasets", .extensions = &.{ "tsv.gz", "jpg" } },
        .{ .name = "All Files" },
    };
    applyFilters(chooser, &list, &.{});
}
