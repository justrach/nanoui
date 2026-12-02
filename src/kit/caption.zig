//! The window's caption buttons — minimise, maximise or restore, close —
//! drawn by the app in its own title bar (`TitleBar.hidden`). On macOS the
//! traffic lights stay and this is not needed; on Windows `chrome.zig` takes
//! the system caption away, and the view draws these in its top band, as
//! Windows 11's own do.
//!
//! Windows 11's numbers, which these follow: a button 46 wide and 32 tall,
//! flush with the window's top edge; a glyph 10 points across, its stroke
//! evened out to about 1.1 points by `Glyph.weight`; the close one filled
//! `#C42B1C` with a white glyph under the pointer, the other two a 6%
//! text-colour wash, deeper while pressed. The maximise box answers
//! `HTMAXBUTTON`, so hovering it offers the snap layouts.
//!
//!     const bar = ui.div(c).row().fixed().offset(c.size.w - 3 * kit.caption.width, 0)
//!         .h(kit.caption.height).itemsStretch();
//!     defer bar.end();
//!     kit.captionButtons(c, win, .{});
//!
//! `win` is any `*Window` with `minimize`, `zoom`, `close` and
//! `isMaximized` (nanoui's on every platform, and a test's own).
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const Color = ui.Color;

/// A caption button's width, as Windows 11's.
pub const width: f32 = 46;
/// Its height. Windows 11's caption is 32 tall and sits against the window's
/// top edge; a bar of this height at `offset(…, 0)` is the same band.
pub const height: f32 = 32;

pub const Options = struct {
    /// Whether the window can be maximised: the button is drawn and `zoom`
    /// is called; without it only minimise and close.
    maximizable: bool = true,
    /// The buttons' width; 46 as Windows 11's, 40 to fit a narrow bar.
    width: f32 = width,
    /// Their height, 32 as Windows 11's caption.
    height: f32 = height,
    /// Named in tooltips, for a bar with room for them.
    tooltips: bool = false,
};

/// The three buttons, in a row at the end of the bar they're put in.
pub fn captionButtons(c: *ui.Context, win: anytype, opts: Options) void {
    const row = ui.div(c).row().h(opts.height).itemsStretch().justifyEnd();
    defer row.end();
    const tip: []const u8 = if (opts.tooltips) "Minimize" else "";
    if (caption(c, .minimize, .{ .width = opts.width, .tooltip = tip }).clicked) win.minimize();
    if (opts.maximizable) {
        const zoomed = win.isMaximized();
        const o = ButtonOptions{ .width = opts.width, .maximize = true, .tooltip = if (opts.tooltips) (if (zoomed) "Restore" else "Maximize") else "" };
        if (caption(c, if (zoomed) .restore else .maximize, o).clicked) win.zoom();
    }
    if (caption(c, .close, .{ .width = opts.width, .tooltip = if (opts.tooltips) "Close" else "" }).clicked) win.close();
}

/// Which of the four glyphs a button shows.
const Glyph = enum {
    minimize,
    maximize,
    restore,
    close,

    fn icon(g: Glyph) []const u8 {
        return switch (g) {
            .minimize => "minus",
            .maximize => "square",
            .restore => "square.on.square",
            .close => "xmark",
        };
    }

    /// The size to ask the atlas for so the glyph is `points` across: it
    /// draws on a 24-unit grid at `size * 1.2`, and each glyph fills a
    /// different part of that grid (`icons.zig`).
    fn size(g: Glyph, points: f32) f32 {
        return points * 24 / (g.units() * 1.2);
    }

    /// How much of the 24-unit grid the glyph spans, and where.
    fn units(g: Glyph) f32 {
        return switch (g) {
            .minimize, .maximize => 14, // x and y 5..19
            .restore => 16, // x 5..18.5, y 3..19.5
            .close => 12, // x and y 6..18
        };
    }

    /// The weight that evens the glyphs' strokes out. The atlas draws a stroke
    /// `1.6 + 0.35 * weight` grid units wide, and a smaller glyph's grid is
    /// scaled up more, so its stroke would come out thicker: this asks for the
    /// heavier bucket when that would pull it back towards the others. Two
    /// buckets cannot be exact — the three land within about a fifth of a
    /// point of each other.
    fn weight(g: Glyph) ui.Weight {
        const target: f32 = 1.6 * (g.units() / 14);
        const n = (target - 1.6) / 0.35;
        return if (n <= 0.05) .regular else .medium;
    }

    /// Windows 11's close button is always the red one, whatever the theme.
    fn fill(g: Glyph) ?Color {
        return if (g == .close) Color.hex(0xc42b1c) else null;
    }
};

/// One button's own options: `Options` is the bar's.
const ButtonOptions = struct {
    width: f32,
    tooltip: []const u8 = "",
    /// The maximise button: Windows hit-tests it as the system's own.
    maximize: bool = false,
};

/// The glyph's size, in the icon grid's terms: 10 points across, as Windows
/// 11's caption glyphs are.
const glyph_points: f32 = 10;
/// How strong the wash under the pointer is, and how much deeper a press
/// makes it: Windows 11's 6%, and its pressed step.
const wash: f32 = 0.06;
const press_step: f32 = 0.04;

/// One caption button: a box as wide as `width` and as tall as the bar, its
/// glyph in the theme's text colour, a wash under the pointer (the close one
/// red), a touch deeper while pressed.
fn caption(c: *ui.Context, g: Glyph, opts: ButtonOptions) ui.Interaction {
    const th = c.theme;
    var b = ui.div(c).row().w(opts.width).hFull().itemsCenter().justifyCenter().control();
    if (opts.maximize) b = b.windowMaximize();
    const it = b.interaction();
    defer b.end();
    // Windows 11's caption reacts at once; this is near enough to read as
    // instant while still easing, rather than a hard switch.
    const hover = c.animate(it.id, 0x43415054, if (it.hovered) 1 else 0, 40);
    const press = c.animate(it.id, 0x43415055, if (it.pressed) 1 else 0, 40);
    const n = c.node(b.index);
    if (g.fill()) |fill| {
        // Red under the pointer, deeper while pressed. The glyph is white.
        n.style.background = fill.mix(.black, press * 0.12).alpha(hover);
        ui.icon(c, g.icon(), .{ .size = g.size(glyph_points), .weight = g.weight(), .color = Color.white, .frame = opts.width });
    } else {
        n.style.background = th.text.alpha((wash + press_step * press) * hover);
        ui.icon(c, g.icon(), .{ .size = g.size(glyph_points), .weight = g.weight(), .color = th.text, .frame = opts.width });
    }
    if (opts.tooltip.len > 0) kit.tooltip(c, it, opts.tooltip, .{});
    if (it.clicked) c.changed = true;
    return it;
}

test {
    _ = @import("tests_caption.zig");
}
