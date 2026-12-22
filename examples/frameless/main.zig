//! zig build run-frameless
//! Try the same window options on a native view and a web page. Turn
//! Frameless on to leave just the content in both windows.
const std = @import("std");
const os = @import("builtin").os.tag;
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const Window = nanoui.Window;
const backdrop_row_height = if (os == .windows) 49 else 0;

const assets = [_]nanoui.Asset{
    .{ .path = "/index.html", .data = @embedFile("index.html") },
};
const Preview = nanoui.Event("preview", struct {
    theme: []const u8,
    bar: bool,
    buttons: []const u8,
    material: bool,
});

const Caption = struct {
    pub fn isMaximized(_: *Caption, call: *nanoui.Call) bool {
        return call.window.isMaximized();
    }
};

const Style = struct {
    title_bar: @FieldType(nanoui.WindowOptions, "title_bar") = .hidden,
    decorations: bool = true,
    buttons: enum { default, custom, none } = .default,
    backdrop: nanoui.Backdrop = .none,

    // With no frame there is no title bar to replace. Keep the choices
    // so turning decorations back on restores the same bar and buttons.
    fn drawsBar(s: Style) bool {
        return s.decorations and s.title_bar == .hidden;
    }

    fn hideButtons(s: Style) bool {
        return s.drawsBar() and s.buttons != .default;
    }

    fn sameFrame(s: Style, other: Style) bool {
        return s.backdrop == other.backdrop and s.decorations == other.decorations and s.drawsBar() == other.drawsBar() and
            s.hideButtons() == other.hideButtons();
    }
};

const Demo = struct {
    app: *nanoui.App,
    window: ?*Window = null,
    web: ?*Window = null,
    style: Style = .{},
    pending: ?Style = null,
    appearance: enum { light, dark, system } = .system,
    dark: bool = false,
    width: f64 = 560,
    height: f64 = 410 + backdrop_row_height,

    fn theme(self: *Demo) ?ui.Theme {
        return switch (self.appearance) {
            .light => ui.Theme.light,
            .dark => ui.Theme.dark_theme,
            .system => null,
        };
    }

    // A script keeps one window as it switches modes. Draw both sets of
    // Windows buttons with Kit so the script can also turn them off.
    fn previewButtons(self: *Demo) bool {
        return os == .windows and self.app.flags.snapshot != null and self.app.flags.script.len != 0;
    }

    fn open(self: *Demo, web: bool) !*Window {
        const old = if (web) self.web else self.window;
        const zoomed = if (old) |win| win.isMaximized() else false;
        var size = if (web) [2]f64{ 360, 220 } else [2]f64{ self.width, self.height };
        var x: ?f64 = null;
        var y: ?f64 = null;
        if (old) |win| {
            if (!zoomed) {
                const frame = win.frame();
                x = frame.x;
                y = frame.y;
                if (web) size = win.contentSize();
            }
        } else if (web) {
            // Leave the controls in reach. The compositor places windows on Wayland.
            const parent = self.window.?;
            const f = parent.frame();
            const right = f.x + f.width + 12;
            const left = f.x - size[0] - 12;
            if (right + size[0] <= parent.monitorSize()[0]) x = right else if (left >= 0) x = left;
            if (x != null) y = f.y;
        }
        const win = try self.app.newWindow(.{
            .title = if (web) "Frameless · WebView" else "Frameless",
            .width = size[0],
            .height = size[1],
            .min_width = if (web) 280 else 400,
            .min_height = if (web) 200 else 360 + backdrop_row_height,
            .x = x,
            .y = y,
            .title_bar = if (self.style.decorations) self.style.title_bar else .default,
            .decorations = self.style.decorations,
            .backdrop = self.style.backdrop,
            .hide_caption_buttons = self.style.hideButtons() or self.previewButtons(),
            .theme = if (web) self.theme() else null,
            .on_close = .{ .ctx = self, .func = closed },
            .content = if (web) .{ .page = .{ .assets = &assets } } else .{ .view = .init(self, Demo.view) },
        });
        if (zoomed and !win.isMaximized()) win.zoom();
        return win;
    }

    fn closed(ctx: *anyopaque, win: *Window) void {
        const self: *Demo = @ptrCast(@alignCast(ctx));
        // A window replaced by a new one can finish closing later.
        if (self.web == win) {
            self.web = null;
            if (self.window) |parent| parent.redraw();
        } else if (self.window == win) {
            self.window = null;
            if (self.web) |child| child.close();
        }
    }

    fn toggleWeb(self: *Demo) !void {
        if (self.web) |child| return child.close();
        self.web = try self.open(true);
        self.updateWeb();
    }

    fn updateWeb(self: *Demo) void {
        const child = self.web orelse return;
        if (os == .linux or os == .windows) child.theme = if (self.dark) ui.Theme.dark_theme else ui.Theme.light;
        if (os == .linux) self.app.updateChrome();
        if (os == .windows) child.setTitleBarDark(self.dark);
        // The event waits for the page's DOM, including on the first load.
        Preview.emit(child, .{
            .theme = if (self.dark) "dark" else "light",
            .bar = self.style.drawsBar(),
            .buttons = @tagName(self.style.buttons),
            .material = self.style.backdrop.isMaterial(),
        });
    }

    // The frame is chosen at creation. Replace the windows after this
    // frame, opening their successors first so the app always has a window.
    fn choose(self: *Demo, next: Style, c: *ui.Context) void {
        if (self.window == null or self.app.flags.snapshot != null or next.sameFrame(self.style)) {
            self.style = next;
            self.updateWeb();
            return;
        }
        if (!self.isMaximized()) {
            self.width = c.size.w;
            self.height = c.size.h;
        }
        if (self.pending == null) _ = self.window.?.after(0, self, reopen) catch |err| {
            std.log.err("Could not switch window styles ({t})", .{err});
            return;
        };
        self.pending = next;
    }

    fn reopen(data: ?*anyopaque) callconv(.c) void {
        const self: *Demo = @ptrCast(@alignCast(data));
        const old = self.window.?;
        const previous = self.style;
        self.style = self.pending.?;
        self.pending = null;
        const replacement = self.open(false) catch |err| {
            self.style = previous;
            std.log.err("Could not open the window ({t})", .{err});
            return;
        };
        if (self.web) |child| {
            self.web = self.open(true) catch |err| {
                self.style = previous;
                replacement.close();
                std.log.err("Could not open the WebView ({t})", .{err});
                return;
            };
            child.close();
            self.updateWeb();
        }
        self.window = replacement;
        old.close();
    }

    fn view(self: *Demo, c: *ui.Context) void {
        c.theme_chosen = self.theme();
        if (c.theme_chosen) |chosen| c.theme = chosen;
        // With System selected the web engine may prefer a different theme.
        // Send the one this view actually draws, including later changes.
        if (self.dark != c.theme.dark) {
            self.dark = c.theme.dark;
            self.updateWeb();
        }
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        if (self.style.drawsBar()) {
            self.titleBar(c);
            ui.divider(c);
        } else c.title_bar_height = 0;

        const body = ui.div(c).column().grow().wFull().center().gap(if (c.size.h < 390 + backdrop_row_height) 8 else 14);
        defer body.end();
        const width = std.math.clamp(c.size.w - 40, 360, 420);
        ui.textf(c, .{ .size = 26, .weight = .bold }, "{d:.0} × {d:.0}", .{ c.size.w, c.size.h });
        self.settings(c, width);
        {
            const actions = ui.div(c).row().gap(10);
            defer actions.end();
            if (ui.button(c, if (self.web == null) "Open WebView" else "Close WebView", .{ .variant = .primary }).clicked) {
                if (self.window != null and self.app.flags.snapshot == null)
                    self.toggleWeb() catch |err| std.log.err("Could not open the WebView ({t})", .{err});
                c.changed = true;
            }
            if (ui.button(c, "Close", .{}).clicked) self.close();
        }
        ui.text(c, if (self.style.decorations) "Drag the title bar to move. Double-click to zoom." else "Turn off Frameless to restore the window frame.", .{ .size = 13, .color = c.theme.muted });
    }

    fn settings(self: *Demo, c: *ui.Context, width: f32) void {
        const panel = ui.div(c).column().w(width).px(14).py(10).gap(8).bg(c.theme.surface).rounded(12);
        defer panel.end();
        {
            const row = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            defer row.end();
            ui.text(c, "Theme", .{ .weight = .semibold });
            var choice: usize = @backingInt(self.appearance);
            if (ui.segmented(c, &.{ "Light", "Dark", "System" }, &choice)) {
                self.appearance = @fromBackingInt(@intCast(choice));
                c.changed = true;
            }
        }
        var next = self.style;
        ui.divider(c);
        {
            const row = ui.div(c).row().wFull().h(32).itemsCenter().justifyBetween();
            defer row.end();
            ui.text(c, "Frameless", .{ .weight = .semibold });
            var frameless: usize = @intFromBool(!next.decorations);
            if (ui.segmented(c, &.{ "Off", "On" }, &frameless)) next.decorations = frameless == 0;
        }
        ui.divider(c);
        {
            const row = ui.div(c).row().wFull().h(32).itemsCenter().justifyBetween();
            defer row.end();
            ui.text(c, "Title bar", .{ .weight = .semibold });
            var bar: usize = @backingInt(next.title_bar);
            if (kit.radioGroup(c, &.{ "Default", "Hidden" }, &bar, .{ .horizontal = true, .disabled = !next.decorations }))
                next.title_bar = @fromBackingInt(@intCast(bar));
        }
        ui.divider(c);
        {
            const row = ui.div(c).row().wFull().h(32).itemsCenter().justifyBetween();
            defer row.end();
            ui.text(c, "Buttons", .{ .weight = .semibold });
            var buttons: usize = @backingInt(next.buttons);
            if (kit.radioGroup(c, &.{ "Default", "Custom", "None" }, &buttons, .{ .horizontal = true, .disabled = !next.drawsBar() }))
                next.buttons = @fromBackingInt(@intCast(buttons));
        }
        if (os == .windows) {
            ui.divider(c);
            const row = ui.div(c).row().wFull().h(32).itemsCenter().justifyBetween();
            defer row.end();
            ui.text(c, "Backdrop", .{ .weight = .semibold });
            const choices = ui.div(c).row().itemsCenter().gap(6);
            defer choices.end();
            const build = nanoui.windows_backdrop.build();
            for ([_]nanoui.Backdrop{ .none, .mica, .acrylic, .mica_alt }, [_][]const u8{ "None", "Mica", "Acrylic", "Tabbed" }) |b, label| {
                if (ui.button(c, label, .{
                    .size = 12,
                    .variant = if (next.backdrop == b) .primary else .secondary,
                    .disabled = b.isMaterial() and !nanoui.windows_backdrop.supportedAt(build, b),
                }).clicked) next.backdrop = b;
            }
        }
        if (!std.meta.eql(self.style, next)) self.choose(next, c);
    }

    fn titleBar(self: *Demo, c: *ui.Context) void {
        const drawn = self.style.buttons == .custom or (self.style.buttons == .default and self.previewButtons());
        const lights = os == .macos and self.style.buttons == .default;
        // Keep the same bar when switching buttons. GTK's controls may
        // need more height, and AppKit's traffic lights sit on the left.
        const room = c.title_bar_insets;
        c.title_bar_height = @max(kit.caption.height, room.top);
        const left = if (lights) 80 else room.left;
        const bar = ui.div(c).row().wFull().h(c.title_bar_height);
        defer bar.end();
        if (!self.style.backdrop.isMaterial()) _ = bar.bg(c.theme.surface);
        {
            const drag = ui.div(c).row().grow().hFull().itemsCenter().pl(left + 14).pr(room.right).windowDrag();
            defer drag.end();
            if (os != .macos) _ = drag.interaction();
            ui.text(c, "Custom title bar", .{ .weight = .bold, .truncate = .ellipsis });
        }
        if (drawn) kit.captionButtons(c, self, .{ .height = c.title_bar_height });
    }

    // The view can run before newWindow returns. Close after the frame,
    // since destroying the window also frees the view's context.
    pub fn isMaximized(self: *Demo) bool {
        return if (self.window) |win| win.isMaximized() else false;
    }
    pub fn minimize(self: *Demo) void {
        if (self.window) |win| win.minimize();
    }
    pub fn zoom(self: *Demo) void {
        if (self.window) |win| win.zoom();
    }
    pub fn close(self: *Demo) void {
        if (self.window) |win| _ = win.after(0, win, closeLater) catch return;
    }
    fn closeLater(data: ?*anyopaque) callconv(.c) void {
        const win: *Window = @ptrCast(@alignCast(data));
        win.close();
    }
};

extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: [*:0]const u16) callconv(.winapi) i32;

pub fn main(init: std.process.Init) !void {
    // WebView2 reads its default colour once. The page paints its own
    // background unless it wants the window's material to show through.
    if (os == .windows and nanoui.windows_backdrop.supported(.mica)) {
        const wide = std.unicode.utf8ToUtf16LeStringLiteral;
        if (SetEnvironmentVariableW(wide("WEBVIEW2_DEFAULT_BACKGROUND_COLOR"), wide("00000000")) == 0)
            std.log.warn("Could not make the WebView2 background transparent", .{});
    }
    const app = try nanoui.App.create(init, .{ .name = "Frameless" });
    defer app.destroy();
    // Pick a GTK supported by the installed WebKit before the native window opens.
    if (os == .linux) try app.startGtk(true);
    var caption: Caption = .{};
    try app.bind(&caption);
    var demo: Demo = .{ .app = app };
    demo.window = try demo.open(false);
    try app.run();
}
