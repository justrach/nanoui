//! zig build run-backdrop
//! Move the window over another app and compare the native view with a
//! transparent WebView. The OS decides how much of the background to show.
const std = @import("std");
const os = @import("builtin").os.tag;
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Window = nanoui.Window;
const Backdrop = nanoui.Backdrop;

const Choice = struct { mode: Backdrop, label: []const u8 };
const common = [_]Choice{
    .{ .mode = .none, .label = "None" },
    .{ .mode = .auto, .label = "Auto" },
    .{ .mode = .blur, .label = "Blur" },
};
const platform = switch (os) {
    .windows => "Windows",
    .macos => "macOS",
    else => "Linux",
};
const materials: []const Choice = switch (os) {
    // Windows 11 21H2 has Mica. Acrylic and Mica Alt (Tabbed) need 22H2+.
    .windows => &.{
        .{ .mode = .mica, .label = "Mica" },
        .{ .mode = .acrylic, .label = "Acrylic" },
        .{ .mode = .mica_alt, .label = "Mica Alt" },
    },
    // Vibrancy dates to macOS 10.14. This native view needs macOS 14+.
    .macos => &.{
        .{ .mode = .vibrancy, .label = "Vibrancy" },
        .{ .mode = .liquid_glass, .label = "Liquid Glass" }, // macOS 26+
    },
    // GTK 4.24+ on Wayland with ext-background-effect-v1.
    else => &.{.{ .mode = .background_effect, .label = "Background Effect" }},
};

const assets = [_]nanoui.Asset{.{ .path = "/index.html", .data = @embedFile("index.html") }};
const Preview = nanoui.Event("preview", struct { material: []const u8, dark: bool, tint: f32, custom: bool });

pub const Demo = struct {
    window: ?*Window = null,
    web: ?*Window = null,
    backdrop: Backdrop = .auto,
    tint: f32 = 0.2,
    appearance: enum { light, dark, system } = .system,
    custom: bool = true,
    dark: bool = false,

    fn theme(self: *Demo) ?ui.Theme {
        return switch (self.appearance) {
            .light => ui.Theme.light,
            .dark => ui.Theme.dark_theme,
            .system => null,
        };
    }

    pub fn view(self: *Demo, c: *ui.Context) void {
        c.theme_chosen = self.theme();
        if (c.theme_chosen) |chosen| c.theme = chosen;
        if (self.dark != c.theme.dark) {
            self.dark = c.theme.dark;
            self.updateWeb();
        }

        // The OS draws one material beneath the whole window. Leave the
        // title bar clear and let that same layer through the panels and
        // controls. Keep text opaque, even with the tint all the way down.
        const effective = if (self.window) |w| w.effectiveBackdrop() else self.backdrop;
        if (effective.isMaterial()) {
            c.theme.surface = c.theme.surface.alpha(0.55);
            c.theme.surface_hover = c.theme.surface_hover.alpha(0.8);
            c.theme.track = c.theme.text.alpha(0.13);
            c.theme.border = c.theme.text.alpha(0.16);
            c.theme.muted = c.theme.text.alpha(0.78);
        }
        const root = ui.div(c).column().sizeFull();
        defer root.end();
        if (self.custom) titleBar(c) else c.title_bar_height = 0;
        const body = ui.div(c).column().grow().wFull().center().gap(12);
        defer body.end();
        self.windowSettings(c);
        self.materialSettings(c, effective);
    }

    fn panel(c: *ui.Context) ui.Div {
        const compact = c.size.h < 460;
        return ui.div(c).column().w(@min(460, c.size.w - 32)).px(18)
            .py(if (compact) 10 else 14).gap(if (compact) 6 else 10)
            .bg(c.theme.surface).border(c.theme.border).rounded(16).shadowSm();
    }

    fn materialSettings(self: *Demo, c: *ui.Context, effective: Backdrop) void {
        const box = panel(c);
        defer box.end();
        self.status(c, effective);
        ui.divider(c);
        const before = self.backdrop;
        self.choices(c, "Common", &common);
        self.choices(c, platform, materials);
        ui.divider(c);
        const tinted = self.tintControl(c, effective);
        if (before != self.backdrop or tinted) {
            if (self.window) |w| w.setBackdrop(self.backdrop, .{ .opacity = self.tint });
            if (before != self.backdrop) {
                if (self.web) |w| w.setBackdrop(self.backdrop, .{});
            }
            self.updateWeb();
            c.changed = true;
        }
    }

    fn windowSettings(self: *Demo, c: *ui.Context) void {
        const box = panel(c);
        defer box.end();
        {
            const row = setting(c, "Theme");
            defer row.end();
            var index: usize = @backingInt(self.appearance);
            if (ui.segmented(c, &.{ "Light", "Dark", "System" }, &index)) {
                self.appearance = @fromBackingInt(@intCast(index));
                if (self.web) |child| child.setTheme(self.theme());
            }
        }
        ui.divider(c);
        const row = setting(c, "Title bar");
        defer row.end();
        var index: usize = @intFromBool(self.custom);
        if (ui.segmented(c, &.{ "System", "Custom" }, &index)) self.chooseBar(index == 1);
    }

    fn titleBar(c: *ui.Context) void {
        const room = c.title_bar_insets;
        c.title_bar_height = @max(nanoui.kit.caption.height, room.top);
        const left = if (os == .macos) 80 else room.left;
        const bar = ui.div(c).row().wFull().h(c.title_bar_height).itemsCenter()
            .pl(left + 14).pr(room.right).windowDrag();
        defer bar.end();
        if (os != .macos) _ = bar.interaction();
        ui.text(c, "Backdrop", .{ .weight = .bold, .color = if (c.theme.dark) c.theme.text else ui.Color.black });
    }

    fn status(self: *Demo, c: *ui.Context, effective: Backdrop) void {
        {
            const row = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            defer row.end();
            const name = if (self.backdrop == effective)
                c.print(".{t}", .{effective})
            else
                c.print(".{t} → .{t}", .{ self.backdrop, effective });
            ui.text(c, name, .{ .size = 14, .mono = true, .weight = .semibold });
            if (ui.button(c, if (self.web == null) "Open WebView" else "Close WebView", .{
                .icon = "globe",
                .size = 12,
                .focusable = true,
            }).clicked) {
                if (self.window) |w| if (w.app.flags.snapshot == null)
                    self.toggleWeb(w) catch |err| std.log.err("Could not open the WebView ({t})", .{err});
                c.changed = true;
            }
        }
        const hint = if (self.window != null and !self.window.?.supportsBackdrop(.auto)) switch (os) {
            .windows => "System materials require Windows 11 or later.",
            .macos => "This native preview requires macOS 14 or later.",
            else => "Requires GTK 4.24+ on Wayland with ext-background-effect-v1.",
        } else switch (effective) {
            .none => "Choose a material to replace the window background.",
            .mica => "Mica uses your wallpaper. Acrylic and Mica Alt need Windows 11 22H2+.",
            .mica_alt, .tabbed => "Mica Alt (Tabbed) adds a stronger tint to your wallpaper.",
            .vibrancy => "Vibrancy blurs what's behind the window. Liquid Glass needs macOS 26+.",
            .background_effect => "Move the window over another app. The compositor controls the blur.",
            else => "Drag the title bar over another window to see the effect.",
        };
        ui.text(c, hint, .{ .size = 13, .color = c.theme.muted, .wrap = true });
    }

    fn setting(c: *ui.Context, label: []const u8) ui.Div {
        const row = ui.div(c).row().wFull().h(32).itemsCenter().justifyBetween();
        ui.text(c, label, .{ .weight = .semibold });
        return row;
    }

    fn choices(self: *Demo, c: *ui.Context, label: []const u8, options: []const Choice) void {
        const row = setting(c, label);
        defer row.end();
        const group = ui.div(c).row().gap(6).itemsCenter();
        defer group.end();
        for (options) |opt| {
            // Leave the common aliases selectable to show their fallback.
            const direct = opt.mode != .auto and opt.mode != .blur;
            if (ui.button(c, opt.label, .{
                .size = 13,
                .variant = if (self.backdrop == opt.mode) .primary else .secondary,
                .disabled = direct and self.window != null and !self.window.?.supportsBackdrop(opt.mode),
                .focusable = true,
            }).clicked) self.backdrop = opt.mode;
        }
    }

    fn tintControl(self: *Demo, c: *ui.Context, effective: Backdrop) bool {
        const row = setting(c, "Tint opacity");
        defer row.end();
        if (effective == .none) {
            ui.label(c, "No material");
            return false;
        }
        const controls = ui.div(c).row().w(208).justifyBetween().itemsCenter();
        defer controls.end();
        const changed = ui.slider(c, &self.tint, .{ .width = .{ .px = 160 }, .label = "Tint opacity" });
        ui.textf(c, .{ .size = 13, .mono = true }, "{d:.0}%", .{self.tint * 100});
        return changed;
    }

    pub fn open(self: *Demo, app: *nanoui.App, web: bool) !*Window {
        const old = if (web) self.web else self.window;
        const zoomed = if (old) |w| w.isMaximized() else false;
        var size: [2]f64 = if (web) .{ 360, 240 } else .{ 640, 540 };
        var x: ?f64 = null;
        var y: ?f64 = null;
        if (old) |w| {
            if (!zoomed) {
                const f = w.frame();
                x = f.x;
                y = f.y;
                size = w.contentSize();
            }
        } else if (web) {
            const parent = self.window.?;
            const f = parent.frame();
            const right = f.x + f.width + 12;
            const left = f.x - size[0] - 12;
            if (right + size[0] <= parent.monitorSize()[0]) x = right else if (left >= 0) x = left;
            if (x != null) y = f.y;
        }
        const win = try app.newWindow(.{
            .title = if (web) "Backdrop · WebView" else "Backdrop",
            .width = size[0],
            .height = size[1],
            .min_width = if (web) 280 else 440,
            .min_height = if (web) 180 else 390,
            .x = x,
            .y = y,
            .title_bar = if (self.custom) .hidden else .default,
            .theme = if (web) self.theme() else null,
            .backdrop = self.backdrop,
            .backdrop_tint = .{ .opacity = self.tint },
            // Windows 11 needs composition even if the preview opens on None.
            .composition_ready = os == .windows and nanoui.windows_backdrop.supported(.mica),
            .content = if (web)
                .{ .page = .{ .assets = &assets, .transparent = true } }
            else
                .{ .view = .init(self, Demo.view) },
            .on_close = .{ .ctx = self, .func = closed },
        });
        if (zoomed and !win.isMaximized()) win.zoom();
        return win;
    }

    // The host chooses the title bar at creation. Replace the windows
    // after the frame, keeping the old ones if either replacement fails.
    fn chooseBar(self: *Demo, custom: bool) void {
        if (self.window) |w| {
            if (w.app.flags.snapshot == null) {
                _ = w.after(0, self, reopen) catch |err| {
                    std.log.err("Could not switch the title bar ({t})", .{err});
                    return;
                };
            }
        }
        self.custom = custom;
    }

    fn reopen(ptr: ?*anyopaque) callconv(.c) void {
        const self: *Demo = @ptrCast(@alignCast(ptr.?));
        const old = self.window orelse return;
        const previous = old.title_bar == .hidden;
        if (previous == self.custom) return;
        self.replace(old) catch |err| {
            self.custom = previous;
            old.redraw();
            std.log.err("Could not reopen with the new title bar ({t})", .{err});
        };
    }

    fn replace(self: *Demo, old: *Window) !void {
        const win = try self.open(old.app, false);
        errdefer win.close();
        if (self.web) |child| {
            self.web = try self.open(old.app, true);
            child.close();
            self.updateWeb();
        }
        self.window = win;
        old.close();
    }

    fn toggleWeb(self: *Demo, parent: *Window) !void {
        if (self.web) |child| return child.close();
        self.web = try self.open(parent.app, true);
        self.updateWeb();
    }

    fn updateWeb(self: *Demo) void {
        const child = self.web orelse return;
        // A web page paints its own tint. Match the native view's solid
        // theme background when the system selected no material.
        const material = child.effectiveBackdrop();
        Preview.emit(child, .{
            .material = @tagName(material),
            .dark = self.dark,
            .tint = if (material == .none) 1 else self.tint,
            .custom = self.custom,
        });
    }

    fn closed(ctx: *anyopaque, win: *Window) void {
        const self: *Demo = @ptrCast(@alignCast(ctx));
        if (self.web == win) {
            self.web = null;
            if (self.window) |parent| parent.redraw();
        } else if (self.window == win) {
            self.window = null;
            if (self.web) |child| child.close();
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Backdrop" });
    defer app.destroy();
    var demo: Demo = .{};
    demo.window = try demo.open(app, false);
    try app.run();
}

test {
    _ = @import("tests.zig");
}
