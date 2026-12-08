//! The Windows page of the gallery: options only Windows can show on a
//! second window (decorations, the taskbar, the material and its cover), and
//! the same material controls for the page's own window.
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const phone = @import("phone.zig");

/// The Backdrop card is Windows-only: the material, and the API that
/// switches it, exist only there.
const windows = @import("builtin").os.tag == .windows;

pub const Demo = struct {
    /// The window the Windows page made, if it is open: one at a time, and
    /// every control on that card writes to it.
    demo_window: ?*nanoui.Window = null,

    // ---- The second window, and only it ----------------------------------
    /// Its material, and how much of the theme's background covers it. There
    /// is no opacity of its own to set: the window presents through
    /// DirectComposition for its whole life, so its frames carry no alpha and
    /// Cover is the only continuous control over it.
    demo_backdrop: nanoui.Backdrop = .none,
    demo_cover: f32 = 0,

    // ---- The gallery's own window, and only it ---------------------------
    /// Its material, and how much of the theme's background covers it.
    host_backdrop: nanoui.Backdrop = .mica,
    host_cover: f32 = 0,

    demo_borderless: bool = true,
    demo_skip_taskbar: bool = true,

    const demo_w: f64 = 320;
    const demo_h: f64 = 180;

    /// The Windows page's whole body, in the same scrolling column the other
    /// pages use: the three cards stack, they do not sit side by side.
    pub fn view(d: *Demo, c: *ui.Context, app: ?*nanoui.App, host_window: ?*nanoui.Window) void {
        ui.scroll(c, .{ .grow = 1, .width = .fill, .height = .fill, .padding = .all(if (phone.compact(c)) 24 else 28), .gap = 20 });
        defer ui.end(c);
        d.pageCard(c, app, host_window);
        if (comptime windows) d.backdropCard(c, host_window);
        notesCard(c);
    }

    /// The second window: what it is made of, and its own material and cover. Everything in this card acts on that window and nothing else.
    fn pageCard(d: *Demo, c: *ui.Context, app: ?*nanoui.App, host_window: ?*nanoui.Window) void {
        const th = c.theme;
        @import("page.zig").demoTitle(c, "Windows");
        ui.text(c, "A second window, made with the options below.", .{ .color = th.muted });
        ui.card(c, .{ .width = .fill, .gap = 12 });
        defer ui.end(c);
        ui.text(c, "The second window", .{ .weight = .semibold });
        ui.textf(c, .{ .size = 12, .color = th.muted }, "decorations = {s}   skip_taskbar = {s}", .{
            if (d.demo_borderless) "false (borderless)" else "true",
            if (d.demo_skip_taskbar) "true" else "false",
        });
        if (ui.button(c, if (d.demo_window == null) "Open" else "Close", .{ .variant = .primary }).clicked) d.toggle(c, app, host_window);
        if (d.demo_window != null) {
            if (ui.checkbox(c, "Borderless", &d.demo_borderless)) d.reopen(c, app, host_window);
            if (ui.checkbox(c, "Out of the taskbar", &d.demo_skip_taskbar)) d.reopen(c, app, host_window);
        }
        // No opacity slider: this window presents through DirectComposition
        // for its whole life, so its frames carry no alpha of their own and a
        // slider would move a number nothing reads. Cover is the continuous
        // control for a window like this, and it is in the row below.
        if (comptime windows) Demo.materialControls(c, .{
            .backdrop = &d.demo_backdrop,
            .cover = &d.demo_cover,
            .on_change = Demo.applyDemo,
            .ctx = d,
        });
    }

    /// The gallery's own window: its material and its cover, and nothing of
    /// the second window's. Every control here acts on the window you are
    /// reading this in.
    fn backdropCard(d: *Demo, c: *ui.Context, host_window: ?*nanoui.Window) void {
        if (comptime !windows) return;
        const th = c.theme;
        ui.card(c, .{ .width = .fill, .gap = 12 });
        defer ui.end(c);
        ui.text(c, "This window", .{ .weight = .semibold });
        ui.text(c, "The material behind the window you are reading this in. The card above is the second window's.", .{ .size = 12, .color = th.muted, .wrap = true });
        Demo.materialControls(c, .{
            .backdrop = &d.host_backdrop,
            .cover = &d.host_cover,
            .on_change = Demo.applyHost,
            .ctx = d,
            .host = host_window,
        });
        const has = d.host_backdrop.isMaterial();
        const can = nanoui.windows_backdrop.supported(if (has) d.host_backdrop else .mica);
        ui.text(c, if (has and can) "The material is on." else if (can) "This build can draw a material." else "This build draws no material.", .{ .size = 11.5, .color = th.muted });
    }

    /// The four material buttons and the cover slider, for whichever window a
    /// card is about. Shared so the two cards cannot drift apart.
    const Controls = struct {
        backdrop: *nanoui.Backdrop,
        cover: *f32,
        on_change: *const fn (*Demo, ?*nanoui.Window) void,
        ctx: *Demo,
        host: ?*nanoui.Window = null,
    };
    fn materialControls(c: *ui.Context, o: Controls) void {
        const th = c.theme;
        const Choice = struct { b: nanoui.Backdrop, label: []const u8 };
        {
            const r = ui.div(c).row().gap(8).itemsCenter();
            defer r.end();
            for ([_]Choice{
                .{ .b = .none, .label = "None" },
                .{ .b = .mica, .label = "Mica" },
                .{ .b = .acrylic, .label = "Acrylic" },
                .{ .b = .mica_alt, .label = "Tabbed" },
            }) |ch| {
                const on = o.backdrop.* == ch.b;
                if (ui.button(c, ch.label, .{ .variant = if (on) .primary else .secondary }).clicked) {
                    o.backdrop.* = ch.b;
                    o.on_change(o.ctx, o.host);
                }
            }
        }
        {
            const r = ui.div(c).row().wFull().gap(12).itemsCenter();
            defer r.end();
            ui.text(c, "Cover", .{ .size = 12, .color = th.muted });
            if (ui.slider(c, o.cover, .{ .min = 0, .max = 1, .width = .{ .px = 150 } })) o.on_change(o.ctx, o.host);
            ui.textf(c, .{ .size = 12, .mono = true, .color = th.muted }, "{d:.0}%", .{o.cover.* * 100});
        }
        ui.text(c, "Cover is how much of the theme's own background sits over the material: at 0 the material is the whole background, at 100% the window is an ordinary surface.", .{ .size = 11, .color = th.muted, .wrap = true });
    }

    /// What the three options become on Windows: the page says it, so the demo
    /// does not have to be read alongside the source to make sense.
    fn notesCard(c: *ui.Context) void {
        const th = c.theme;
        ui.card(c, .{ .width = .fill, .gap = 8 });
        defer ui.end(c);
        ui.text(c, "What each one asks Windows for", .{ .weight = .semibold });
        for ([_][]const u8{
            "decorations = false  ->  WS_POPUP: no title bar, no frame, no drag-to-resize",
            "title_bar = .hidden  ->  a WS_POPUP with WS_THICKFRAME: no caption, still resizes",
            "                      (with a material; without one it keeps its frame)",
            "skip_taskbar = true  ->  WS_EX_TOOLWINDOW: out of the taskbar and Alt-Tab",
            "a material           ->  WS_EX_NOREDIRECTIONBITMAP + a composition swap chain",
            "opacity < 1, no mat. ->  WS_EX_LAYERED + SetLayeredWindowAttributes",
        }) |line| ui.text(c, line, .{ .size = 12, .mono = true, .color = th.muted });
        ui.text(c, "Both windows on this page present through DirectComposition, because both can show a " ++
            "material: the second one is made ready for it and this one starts with it. A composition window " ++
            "has no redirection surface, so GDI cannot draw into it and the GPU never stands down.", .{ .size = 12, .color = th.muted, .wrap = true });
        // What `supported` can answer is the build, not the session: it is
        // false on anything older than Windows 11, where no material exists at
        // all. A modern build where DirectComposition itself cannot be made —
        // some RDP sessions, some VMs — is not something this can see, so the
        // line is scoped to what it knows rather than promising more.
        if (comptime windows) if (!nanoui.windows_backdrop.supported(.mica))
            ui.text(c, "This build of Windows has no system materials, so neither window will show one.", .{ .size = 11, .color = th.muted, .wrap = true });
        ui.text(c, "That is why `opacity` cannot reach either of them while a material is on: the system draws " ++
            "the material, and this window has no alpha of its own to give. Cover is the control that washes " ++
            "the material back, and it is the only continuous control over such a window.", .{ .size = 12, .color = th.muted, .wrap = true });
    }

    /// Makes the demo window with the current options, or remakes it: some
    /// of them (`WS_POPUP`, `WS_EX_LAYERED`) are fixed when a window is created
    /// and cannot be changed afterwards.
    fn toggle(d: *Demo, c: *ui.Context, app: ?*nanoui.App, host_window: ?*nanoui.Window) void {
        if (d.demo_window) |w| {
            w.close();
            d.demo_window = null;
        } else d.open(c, app, host_window);
    }

    fn open(d: *Demo, c: *ui.Context, maybe_app: ?*nanoui.App, host_window: ?*nanoui.Window) void {
        const app = maybe_app orelse return;
        // Beside the gallery, not over it. The point of the demo is to be
        // looked at while the page's controls change it, so it must not cover
        // them: it goes to the right of the window, and below it when there is
        // no room there.
        const at = placement(c, host_window);
        const opts = nanoui.WindowOptions{
            .title = "Borderless demo",
            .width = demo_w,
            .height = demo_h,
            .x = at[0],
            .y = at[1],
            .decorations = !d.demo_borderless,
            .skip_taskbar = d.demo_skip_taskbar,
            .title_bar = .hidden,
            // Above other windows so it stays visible while the gallery has
            // the keyboard: changing a slider must not hide what changes.
            .always_on_top = true,
            // Made from this card's own values: the second window's material
            // and cover, kept apart from the gallery's.
            //
            // `composition_ready` because the card switches materials while the
            // window is open, and a window's presentation cannot change after
            // creation: made `.none` it would exist without a composition
            // visual and its material buttons would do nothing.
            .composition_ready = true,
            .backdrop = d.demo_backdrop,
            .backdrop_tint = .{ .opacity = d.demo_cover },
            // Closed by the window's own close button, the demo is gone just as
            // surely as when the toggle closes it — and `demo_window` would go
            // on naming freed memory, which the backdrop controls below then
            // write through. The callback clears it, comparing first: a close
            // can be deferred, and by the time it runs the toggle may have
            // opened a replacement that must not be forgotten.
            .on_close = .{ .ctx = d, .func = Demo.closed },
            .content = .{ .view = .init(d, Demo.demoView) },
        };
        d.demo_window = app.newWindow(opts) catch null;
        c.changed = true;
    }

    /// The demo window closed itself: forget it, unless it is not the one we
    /// are holding. A deferred close can land after a replacement was opened,
    /// and clearing then would leave the new one untracked.
    /// Everything the second window was told to be, applied to it and to
    /// nothing else.
    fn applyDemo(d: *Demo, _: ?*nanoui.Window) void {
        const w = d.demo_window orelse return;
        if (comptime windows) {
            nanoui.windows_chrome.setBackdrop(w, d.demo_backdrop, .{ .opacity = d.demo_cover });
        }
        if (w.surface) |s| s.requestFrame();
    }

    /// The gallery's own window: its material and its cover. Never the second
    /// window's, and it never touches that window.
    fn applyHost(d: *Demo, host_window: ?*nanoui.Window) void {
        if (comptime !windows) return;
        const w = host_window orelse return;
        nanoui.windows_chrome.setBackdrop(w, d.host_backdrop, .{ .opacity = d.host_cover });
        if (w.surface) |s| s.requestFrame();
    }

    pub fn closed(ctx: *anyopaque, w: *nanoui.Window) void {
        const d: *Demo = @ptrCast(@alignCast(ctx));
        if (d.demo_window == w) d.demo_window = null;
    }

    /// Where the demo window goes: to the right of the gallery when there is
    /// room, else to its left, else below it. The gallery's own frame
    /// decides, so a window the user moved gets the demo beside it.
    fn placement(c: *ui.Context, host_window: ?*nanoui.Window) [2]f64 {
        const gap: f64 = 12;
        const win = host_window orelse return .{ c.size.w + gap, 80 };
        const f = win.frame();
        const m = win.monitorSize();
        const right = f.x + f.width + gap;
        if (right + demo_w <= m[0]) return .{ right, f.y };
        const left = f.x - demo_w - gap;
        if (left >= 0) return .{ left, f.y };
        return .{ f.x, f.y + f.height + gap };
    }

    fn reopen(d: *Demo, c: *ui.Context, app: ?*nanoui.App, host_window: ?*nanoui.Window) void {
        if (d.demo_window) |w| {
            w.close();
            d.demo_window = null;
        }
        d.open(c, app, host_window);
    }

    /// The demo window's own content: it says what it is.
    ///
    /// A borderless window cannot be moved by its title bar, so the header is
    /// a `window_drag` handle — only when borderless, because a decorated
    /// window already moves by its own title bar and would be moved twice.
    fn demoView(d: *Demo, c: *ui.Context) void {
        if (!d.demo_borderless) c.title_bar_height = 38;
        ui.column(c, .{ .padding = .all(16), .gap = 10, .width = .fill, .height = .fill });
        defer ui.end(c);
        const drag = ui.div(c).row().wFull().itemsCenter().h(24);
        defer drag.end();
        _ = c.leaf(.{ .grow = 1, .window_drag = d.demo_borderless }, .{ .text = .{
            .str = if (d.demo_borderless) "Drag here to move" else "",
            .style = .{ .size = 11 },
            .color = c.theme.muted,
        } }, null);

        ui.text(c, "This window", .{ .size = 18, .weight = .bold });
        ui.text(c, if (d.demo_borderless) "borderless: no title bar, no frame." else "decorated: drag the title bar.", .{});
        ui.text(c, if (d.demo_skip_taskbar) "Out of the taskbar and Alt-Tab." else "In the taskbar and Alt-Tab.", .{});
    }
};
