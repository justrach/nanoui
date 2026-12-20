//! Window-owned macOS dialog sheets (open, save, text/secure prompt, message)
//! with single-flight locking, generation tokens, and exactly-once
//! cancellation.
const std = @import("std");
const objc = @import("objc.zig");
const dialog_types = @import("dialog_types.zig");
const dialog_session = @import("dialog_session.zig");
const filters = @import("dialog_filters.zig");
const ensureLaunched = @import("app_launch.zig").ensureLaunched;
const Window = @import("window.zig").Window;

pub const OpenOptions = dialog_types.OpenOptions;
pub const SaveOptions = dialog_types.SaveOptions;
pub const Filter = dialog_types.Filter;
pub const PromptOptions = dialog_types.PromptOptions;
pub const OpenCallback = dialog_types.OpenCallback;
pub const SaveCallback = dialog_types.SaveCallback;
pub const PromptCallback = dialog_types.PromptCallback;
pub const MessageOptions = dialog_types.MessageOptions;
pub const MessageCallback = dialog_types.MessageCallback;

pub const Host = struct {
    session: dialog_session.Session = .{},
    pending: ?*Completion = null,
    active_panel: ?objc.Object = null,
    active_window: ?objc.Object = null,
    active_field: ?objc.Object = null,
    active_accessory: ?*filters.Accessory = null,
    active_secure: bool = false,
    active_token: u64 = 0,
};

const Completion = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    host: ?*Host,
    token: u64,
    kind: enum { open, save, prompt, message },
    obj: objc.Object,
    sheet_win: objc.Object,
    field: ?objc.Object = null,
    /// A message's buttons, and whether it shows a checkbox.
    buttons: usize = 0,
    checkbox: bool = false,
    accessory: ?*filters.Accessory = null,
    secure: bool = false,
    released: bool = false,

    fn releaseResources(c: *Completion) void {
        if (c.released) return;
        c.released = true;
        const pool = objc.Pool.push();
        defer pool.pop();
        if (c.field) |f| {
            if (c.secure) wipeField(f);
            objc.release(f);
            c.field = null;
        }
        if (c.accessory) |acc| {
            acc.deinit();
            c.gpa.destroy(acc);
            c.accessory = null;
        }
        objc.release(c.obj);
        c.arena.deinit();
    }

    fn onDone(c: *Completion, response: objc.NSInteger) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const host = c.host orelse {
            c.releaseResources();
            c.gpa.destroy(c);
            return;
        };
        if (host.pending == c) clearHost(host);
        defer c.gpa.destroy(c);
        defer c.releaseResources();

        switch (c.kind) {
            .open => {
                if (response != 1) {
                    _ = host.session.cancel(c.token);
                    return;
                }
                const urls = objc.msg(objc.Object, c.obj, "URLs", .{});
                const n = objc.msg(objc.NSUInteger, urls, "count", .{});
                const owned = c.gpa.alloc([]u8, n) catch {
                    _ = host.session.cancel(c.token);
                    return;
                };
                var filled: usize = 0;
                defer dialog_types.freePaths(c.gpa, owned[0..filled]);
                for (0..n) |i| {
                    const url = objc.msg(objc.Object, urls, "objectAtIndex:", .{i});
                    owned[i] = c.gpa.dupe(u8, objc.fromNSString(objc.msg(?objc.Object, url, "path", .{}))) catch {
                        _ = host.session.cancel(c.token);
                        return;
                    };
                    filled += 1;
                }
                const views = c.gpa.alloc([]const u8, filled) catch {
                    _ = host.session.cancel(c.token);
                    return;
                };
                defer c.gpa.free(views);
                for (owned, 0..) |p, i| views[i] = p;
                _ = host.session.finishOpen(c.token, views);
            },
            .save => {
                if (response != 1) {
                    _ = host.session.cancel(c.token);
                    return;
                }
                const url = objc.msg(?objc.Object, c.obj, "URL", .{}) orelse {
                    _ = host.session.cancel(c.token);
                    return;
                };
                _ = host.session.finishSave(c.token, objc.fromNSString(objc.msg(?objc.Object, url, "path", .{})));
            },
            .prompt => {
                if (response != 1000) {
                    _ = host.session.cancel(c.token);
                    return;
                }
                const f = c.field orelse {
                    _ = host.session.cancel(c.token);
                    return;
                };
                objc.msg(void, f, "validateEditing", .{});
                const text = objc.fromNSString(objc.msg(?objc.Object, f, "stringValue", .{}));
                _ = host.session.finishPrompt(c.gpa, c.token, text);
            },
            .message => _ = host.session.finishMessage(c.token, messageAnswer(c.obj, response, c.buttons, c.checkbox)),
        }
    }
};

const SheetBlock = objc.Block(Completion, &.{objc.NSInteger});

fn clearHost(host: *Host) void {
    host.pending = null;
    host.active_panel = null;
    host.active_window = null;
    host.active_field = null;
    host.active_accessory = null;
    host.active_secure = false;
    host.active_token = 0;
}

/// Allocates an owned text or secure input field (`NSSecureTextField` when `secure`).
pub fn makePromptField(opts: PromptOptions) objc.Object {
    const obj = if (opts.secure) objc.alloc("NSSecureTextField") else objc.alloc("NSTextField");
    const field = objc.msg(objc.Object, obj, "initWithFrame:", .{objc.CGRect{ .size = .{ .width = 240, .height = 24 } }});
    if (opts.placeholder.len > 0) objc.msg(void, field, "setPlaceholderString:", .{objc.nsString(opts.placeholder)});
    if (!opts.secure and opts.initial.len > 0) objc.msg(void, field, "setStringValue:", .{objc.nsString(opts.initial)});
    return field;
}

/// An owned alert as `opts` says: its text, its style, its buttons ("OK"
/// when none) and its checkbox. AppKit gives Return to the first button,
/// Escape to one titled "Cancel" and Command-D to one titled "Don't Save".
pub fn makeMessageAlert(opts: MessageOptions) objc.Object {
    const alert = objc.new("NSAlert");
    objc.msg(void, alert, "setMessageText:", .{objc.nsString(opts.title)});
    if (opts.detail.len > 0) objc.msg(void, alert, "setInformativeText:", .{objc.nsString(opts.detail)});
    const style: objc.NSUInteger = switch (opts.kind) {
        .warning => 0,
        .info => 1,
        .critical => 2,
    };
    objc.msg(void, alert, "setAlertStyle:", .{style});
    for (opts.buttons) |b| _ = objc.msg(objc.Object, alert, "addButtonWithTitle:", .{objc.nsString(b)});
    if (opts.checkbox.len > 0) {
        objc.msg(void, alert, "setShowsSuppressionButton:", .{objc.YES});
        const cb = objc.msg(objc.Object, alert, "suppressionButton", .{});
        objc.msg(void, cb, "setTitle:", .{objc.nsString(opts.checkbox)});
    }
    return alert;
}

/// The button an alert's `response` names (NSAlertFirstButtonReturn is
/// 1000) and its checkbox, or null for a response that names none of its
/// `buttons` (the sheet ended another way).
pub fn messageAnswer(alert: objc.Object, response: objc.NSInteger, buttons: usize, checkbox: bool) ?dialog_types.MessageResult {
    const index = response - 1000;
    if (index < 0 or index >= @as(objc.NSInteger, @intCast(@max(buttons, 1)))) return null;
    const checked = checkbox and objc.msg(objc.NSInteger, objc.msg(objc.Object, alert, "suppressionButton", .{}), "state", .{}) == 1;
    return .{ .button = @intCast(index), .checked = checked };
}

pub fn wipeField(field: objc.Object) void {
    objc.msg(void, field, "setStringValue:", .{objc.nsString("")});
}

pub fn configurePanel(panel: objc.Object, title: []const u8, button: []const u8, text: []const u8, directory: []const u8, show_hidden: bool) void {
    if (title.len > 0) objc.msg(void, panel, "setTitle:", .{objc.nsString(title)});
    if (button.len > 0) objc.msg(void, panel, "setPrompt:", .{objc.nsString(button)});
    if (text.len > 0) objc.msg(void, panel, "setMessage:", .{objc.nsString(text)});
    objc.msg(void, panel, "setShowsHiddenFiles:", .{show_hidden});
    if (directory.len > 0) {
        const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:isDirectory:", .{ objc.nsString(directory), objc.YES });
        objc.msg(void, panel, "setDirectoryURL:", .{url});
    }
}

fn dupeGroups(arena: std.mem.Allocator, filter_list: []const Filter, extensions: []const []const u8) ![]const Filter {
    var one: [1]Filter = undefined;
    const src = dialog_types.groups(filter_list, extensions, &one);
    const out = try arena.alloc(Filter, src.len);
    for (src, 0..) |g, i| {
        const exts = try arena.alloc([]const u8, g.extensions.len);
        for (g.extensions, 0..) |ext, j| exts[j] = try arena.dupe(u8, ext);
        out[i] = .{ .name = try arena.dupe(u8, g.name), .extensions = exts };
    }
    return out;
}

pub fn openSheet(win: *Window, opts: OpenOptions, cb: OpenCallback) !void {
    if (win.closed) return error.OwnerClosed;
    const pool = objc.Pool.push();
    defer pool.pop();
    ensureLaunched();
    const gpa = win.app.gpa;
    const token = try win.dialogs.session.beginOpen(cb);
    errdefer win.dialogs.session.abort();

    const panel = objc.retain(objc.msg(objc.Object, objc.class("NSOpenPanel"), "openPanel", .{}));
    errdefer objc.release(panel);
    objc.msg(void, panel, "setCanChooseFiles:", .{opts.files});
    objc.msg(void, panel, "setCanChooseDirectories:", .{opts.directories});
    objc.msg(void, panel, "setAllowsMultipleSelection:", .{opts.multiple});
    configurePanel(panel, opts.title, opts.button, opts.message, opts.directory, opts.show_hidden);

    const comp = try gpa.create(Completion);
    errdefer gpa.destroy(comp);
    comp.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .host = &win.dialogs,
        .token = token,
        .kind = .open,
        .obj = panel,
        .sheet_win = panel,
    };
    errdefer comp.arena.deinit();
    const acc = try gpa.create(filters.Accessory);
    errdefer gpa.destroy(acc);
    acc.* = .{ .panel = panel, .groups = try dupeGroups(comp.arena.allocator(), opts.filters, opts.extensions), .match_compound = true };
    acc.attach();
    comp.accessory = acc;
    setActive(&win.dialogs, comp, win.nswindow);
    var blk = SheetBlock.init(comp, Completion.onDone);
    objc.msg(void, panel, "beginSheetModalForWindow:completionHandler:", .{ win.nswindow, @as(*anyopaque, @ptrCast(&blk)) });
}

pub fn saveSheet(win: *Window, opts: SaveOptions, cb: SaveCallback) !void {
    if (win.closed) return error.OwnerClosed;
    const pool = objc.Pool.push();
    defer pool.pop();
    ensureLaunched();
    const gpa = win.app.gpa;
    const token = try win.dialogs.session.beginSave(cb);
    errdefer win.dialogs.session.abort();

    const panel = objc.retain(objc.msg(objc.Object, objc.class("NSSavePanel"), "savePanel", .{}));
    errdefer objc.release(panel);
    objc.msg(void, panel, "setCanCreateDirectories:", .{opts.create_directories});
    if (opts.name.len > 0) objc.msg(void, panel, "setNameFieldStringValue:", .{objc.nsString(opts.name)});
    configurePanel(panel, opts.title, opts.button, opts.message, opts.directory, opts.show_hidden);

    const comp = try gpa.create(Completion);
    errdefer gpa.destroy(comp);
    comp.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .host = &win.dialogs,
        .token = token,
        .kind = .save,
        .obj = panel,
        .sheet_win = panel,
    };
    errdefer comp.arena.deinit();
    const acc = try gpa.create(filters.Accessory);
    errdefer gpa.destroy(acc);
    acc.* = .{ .panel = panel, .groups = try dupeGroups(comp.arena.allocator(), opts.filters, opts.extensions) };
    acc.attach();
    comp.accessory = acc;
    setActive(&win.dialogs, comp, win.nswindow);
    var blk = SheetBlock.init(comp, Completion.onDone);
    objc.msg(void, panel, "beginSheetModalForWindow:completionHandler:", .{ win.nswindow, @as(*anyopaque, @ptrCast(&blk)) });
}

pub fn promptSheet(win: *Window, opts: PromptOptions, cb: PromptCallback) !void {
    if (win.closed) return error.OwnerClosed;
    const pool = objc.Pool.push();
    defer pool.pop();
    ensureLaunched();
    const gpa = win.app.gpa;
    const token = try win.dialogs.session.beginPrompt(cb, opts.secure);
    errdefer win.dialogs.session.abort();

    const alert = objc.new("NSAlert");
    errdefer objc.release(alert);
    objc.msg(void, alert, "setMessageText:", .{objc.nsString(opts.title)});
    if (opts.detail.len > 0) objc.msg(void, alert, "setInformativeText:", .{objc.nsString(opts.detail)});
    _ = objc.msg(objc.Object, alert, "addButtonWithTitle:", .{objc.nsString(if (opts.ok.len > 0) opts.ok else "OK")});
    _ = objc.msg(objc.Object, alert, "addButtonWithTitle:", .{objc.nsString(if (opts.cancel.len > 0) opts.cancel else "Cancel")});
    const field = makePromptField(opts);
    errdefer {
        if (opts.secure) wipeField(field);
        objc.release(field);
    }
    objc.msg(void, alert, "setAccessoryView:", .{field});
    const alert_win = objc.msg(objc.Object, alert, "window", .{});
    objc.msg(void, alert_win, "setInitialFirstResponder:", .{field});

    const comp = try gpa.create(Completion);
    comp.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .host = &win.dialogs,
        .token = token,
        .kind = .prompt,
        .obj = alert,
        .sheet_win = alert_win,
        .field = field,
        .secure = opts.secure,
    };
    setActive(&win.dialogs, comp, win.nswindow);
    var blk = SheetBlock.init(comp, Completion.onDone);
    objc.msg(void, alert, "beginSheetModalForWindow:completionHandler:", .{ win.nswindow, @as(*anyopaque, @ptrCast(&blk)) });
}

/// A message box as a sheet on `win`: as `dialog.message`, but the app keeps
/// running and only `win` waits for the answer, which `cb` gets.
pub fn messageSheet(win: *Window, opts: MessageOptions, cb: MessageCallback) !void {
    if (win.closed) return error.OwnerClosed;
    const pool = objc.Pool.push();
    defer pool.pop();
    ensureLaunched();
    const gpa = win.app.gpa;
    const token = try win.dialogs.session.beginMessage(cb);
    errdefer win.dialogs.session.abort();

    const alert = makeMessageAlert(opts);
    errdefer objc.release(alert);
    const comp = try gpa.create(Completion);
    comp.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .host = &win.dialogs,
        .token = token,
        .kind = .message,
        .obj = alert,
        .sheet_win = objc.msg(objc.Object, alert, "window", .{}),
        .buttons = opts.buttons.len,
        .checkbox = opts.checkbox.len > 0,
    };
    setActive(&win.dialogs, comp, win.nswindow);
    var blk = SheetBlock.init(comp, Completion.onDone);
    objc.msg(void, alert, "beginSheetModalForWindow:completionHandler:", .{ win.nswindow, @as(*anyopaque, @ptrCast(&blk)) });
}

fn setActive(host: *Host, comp: *Completion, win_obj: objc.Object) void {
    host.pending = comp;
    host.active_panel = comp.obj;
    host.active_window = win_obj;
    host.active_field = comp.field;
    host.active_accessory = comp.accessory;
    host.active_secure = comp.secure;
    host.active_token = comp.token;
}

pub fn cancel(win: *Window) void {
    detachAndDismiss(&win.dialogs, win.nswindow, false);
}

pub fn ownerClosed(win: *Window) void {
    detachAndDismiss(&win.dialogs, win.nswindow, true);
}

fn detachAndDismiss(host: *Host, ns_win: objc.Object, closed: bool) void {
    const pend = host.pending;
    clearHost(host);
    if (pend) |c| {
        c.host = null;
        if (c.secure) if (c.field) |f| wipeField(f);
        if (objc.msg(?objc.Object, ns_win, "attachedSheet", .{})) |attached| {
            if (attached == c.sheet_win) objc.msg(void, ns_win, "endSheet:", .{c.sheet_win});
        }
    }
    if (closed) host.session.ownerClosed() else _ = host.session.cancel(null);
}

test "NSSecureTextField hides secure prompt value from accessibility and ignores initial" {
    const t = std.testing;
    const pool = objc.Pool.push();
    defer pool.pop();
    const field = makePromptField(.{
        .title = "API token",
        .placeholder = "Enter secret",
        .initial = "should-ignore",
        .secure = true,
    });
    defer {
        wipeField(field);
        objc.release(field);
    }
    try t.expect(objc.msg(objc.BOOL, field, "isKindOfClass:", .{objc.class("NSSecureTextField")}));
    try t.expectEqualStrings("", objc.fromNSString(objc.msg(?objc.Object, field, "stringValue", .{})));
    objc.msg(void, field, "setStringValue:", .{objc.nsString("s3cr3t-value")});
    const ax = objc.msg(?objc.Object, field, "accessibilityValue", .{});
    if (ax) |v| {
        try t.expect(std.mem.indexOf(u8, objc.fromNSString(v), "s3cr3t-value") == null);
    }
}

test "dialog Host cancels active sheet exactly once on owner close and ignores late callbacks" {
    const t = std.testing;
    const App = @import("app.zig").App;
    const ui = @import("ui/ui.zig");
    const pool = objc.Pool.push();
    defer pool.pop();

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const app = try App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "dialog-sheet-test", "--nanoui-hidden" } } },
        .arena = &arena,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    }), .{ .quit_on_last_window_closed = false });
    defer app.destroy();
    var dummy: u8 = 0;
    const view = struct {
        fn draw(_: *u8, _: *ui.Context) void {}
    }.draw;
    const win = try app.newWindow(.{ .title = "hidden-dialog", .visible = false, .content = .{ .view = .init(&dummy, view) } });

    const Rec = struct { cancels: usize = 0 };
    var rec: Rec = .{};
    const tok = try win.dialogs.session.beginPrompt(.{
        .ctx = &rec,
        .func = struct {
            fn f(ctx: ?*anyopaque, res: dialog_types.PromptResult) void {
                if (res == .cancelled) @as(*Rec, @ptrCast(@alignCast(ctx.?))).cancels += 1;
            }
        }.f,
    }, true);
    try t.expectError(error.DialogBusy, win.dialogs.session.beginOpen(.{
        .ctx = null,
        .func = struct {
            fn f(_: ?*anyopaque, _: dialog_types.OpenResult) void {}
        }.f,
    }));

    const field = makePromptField(.{ .title = "Token", .secure = true });
    objc.msg(void, field, "setStringValue:", .{objc.nsString("live-secret")});
    const panel = objc.new("NSObject");
    const comp = try t.allocator.create(Completion);
    comp.* = .{
        .gpa = t.allocator,
        .arena = .init(t.allocator),
        .host = &win.dialogs,
        .token = tok,
        .kind = .prompt,
        .obj = panel,
        .sheet_win = win.nswindow,
        .field = field,
        .secure = true,
    };
    setActive(&win.dialogs, comp, win.nswindow);

    win.close();
    try t.expectEqual(@as(usize, 1), rec.cancels);
    try t.expectEqualStrings("", objc.fromNSString(objc.msg(?objc.Object, field, "stringValue", .{})));

    // Late OS completion after owner teardown frees its own state without crashing or double-cancelling.
    Completion.onDone(comp, 1000);
    try t.expectEqual(@as(usize, 1), rec.cancels);
}

test "a message alert has the buttons, style and checkbox asked, and AppKit's keys" {
    const t = std.testing;
    const pool = objc.Pool.push();
    defer pool.pop();
    const alert = makeMessageAlert(.{
        .title = "Save changes to Notes?",
        .detail = "Your changes will be lost if you don't save them.",
        .kind = .warning,
        .buttons = &.{ "Save", "Don't Save", "Cancel" },
        .checkbox = "Do this for every document",
    });
    defer objc.release(alert);
    try t.expectEqual(@as(objc.NSUInteger, 0), objc.msg(objc.NSUInteger, alert, "alertStyle", .{}));
    const buttons = objc.msg(objc.Object, alert, "buttons", .{});
    try t.expectEqual(@as(objc.NSUInteger, 3), objc.msg(objc.NSUInteger, buttons, "count", .{}));
    const key = struct {
        fn of(list: objc.Object, i: objc.NSUInteger) []const u8 {
            return objc.fromNSString(objc.msg(?objc.Object, objc.msg(objc.Object, list, "objectAtIndex:", .{i}), "keyEquivalent", .{}));
        }
    }.of;
    try t.expectEqualStrings("\r", key(buttons, 0));
    try t.expectEqualStrings("d", key(buttons, 1));
    try t.expectEqualStrings("\x1b", key(buttons, 2));
    try t.expect(objc.msg(objc.BOOL, alert, "showsSuppressionButton", .{}) == objc.YES);

    // The second button pressed, the checkbox on.
    objc.msg(void, objc.msg(objc.Object, alert, "suppressionButton", .{}), "setState:", .{@as(objc.NSInteger, 1)});
    const got = messageAnswer(alert, 1001, 3, true).?;
    try t.expectEqual(@as(usize, 1), got.button);
    try t.expect(got.checked);
    // A response that names no button: the sheet ended another way.
    try t.expectEqual(null, messageAnswer(alert, 1003, 3, true));
    try t.expectEqual(null, messageAnswer(alert, -1000, 3, true));
    // No buttons asked: AppKit's one "OK".
    try t.expectEqual(@as(usize, 0), messageAnswer(alert, 1000, 0, false).?.button);
}

test "a message sheet's answer reaches its callback once, and its window closing cancels it" {
    const t = std.testing;
    const App = @import("app.zig").App;
    const ui = @import("ui/ui.zig");
    const pool = objc.Pool.push();
    defer pool.pop();

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const app = try App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "message-sheet-test", "--nanoui-hidden" } } },
        .arena = &arena,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    }), .{ .quit_on_last_window_closed = false });
    defer app.destroy();
    var dummy: u8 = 0;
    const view = struct {
        fn draw(_: *u8, _: *ui.Context) void {}
    }.draw;
    const win = try app.newWindow(.{ .title = "hidden-message", .visible = false, .content = .{ .view = .init(&dummy, view) } });

    const Rec = struct {
        answers: usize = 0,
        cancels: usize = 0,
        button: usize = 0,
        fn on(ctx: ?*anyopaque, res: dialog_types.MessageSheetResult) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (res) {
                .answered => |a| {
                    r.answers += 1;
                    r.button = a.button;
                },
                .cancelled => r.cancels += 1,
            }
        }
    };
    var rec: Rec = .{};
    const opts: MessageOptions = .{ .title = "Save changes?", .buttons = &.{ "Save", "Don't Save", "Cancel" } };

    // As `messageSheet` sets it up, without showing it: AppKit's
    // completion with the third button.
    const tok = try win.dialogs.session.beginMessage(.{ .ctx = &rec, .func = Rec.on });
    const alert = makeMessageAlert(opts);
    const comp = try t.allocator.create(Completion);
    comp.* = .{ .gpa = t.allocator, .arena = .init(t.allocator), .host = &win.dialogs, .token = tok, .kind = .message, .obj = alert, .sheet_win = objc.msg(objc.Object, alert, "window", .{}), .buttons = 3 };
    setActive(&win.dialogs, comp, win.nswindow);
    Completion.onDone(comp, 1002);
    try t.expectEqual(@as(usize, 1), rec.answers);
    try t.expectEqual(@as(usize, 2), rec.button);
    try t.expect(!win.dialogs.session.isOpen());

    // Another, its window closed before a button: cancelled once, and
    // AppKit's late completion frees it without a second answer.
    const tok2 = try win.dialogs.session.beginMessage(.{ .ctx = &rec, .func = Rec.on });
    const alert2 = makeMessageAlert(opts);
    const comp2 = try t.allocator.create(Completion);
    comp2.* = .{ .gpa = t.allocator, .arena = .init(t.allocator), .host = &win.dialogs, .token = tok2, .kind = .message, .obj = alert2, .sheet_win = objc.msg(objc.Object, alert2, "window", .{}), .buttons = 3 };
    setActive(&win.dialogs, comp2, win.nswindow);
    win.close();
    try t.expectEqual(@as(usize, 1), rec.cancels);
    Completion.onDone(comp2, 1000);
    try t.expectEqual(@as(usize, 1), rec.answers);
    try t.expectEqual(@as(usize, 1), rec.cancels);
}
