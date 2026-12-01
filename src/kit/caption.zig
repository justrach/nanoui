//! The window's caption buttons — minimise, maximise or restore, close —
//! drawn by the app in its own title bar (`TitleBar.hidden`). On macOS the
//! traffic lights stay and this is not needed; on Windows `chrome.zig` takes
//! the system caption away, and the view draws these in its top band, as
//! Windows 11's own do: 46 wide and the bar's height each, the close one red
//! under the pointer, the maximise one answering `HTMAXBUTTON` so hovering
//! it offers the snap layouts.
//!
//!     const head = ui.div(c).row().wFull().h(c.title_bar_height).itemsCenter();
//!     defer head.end();
//!     ui.text(c, "My app", .{ .weight = .semibold });
//!     ui.spacer(c);
//!     kit.captionButtons(c, win, .{});
//!
//! `win` is any `*Window` with `minimize`, `zoom`, `close` and
//! `isMaximized` (nanoui's on every platform, and a test's own).
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const Color = ui.Color;

/// A caption button's width, as Windows 11's.
pub const width: f32 = 46;
/// A caption button's height, as Windows 11's caption: the buttons do not
/// grow to a taller heading they're put over, they sit on its line.
pub const height: f32 = 32;

pub const Options = struct {
    /// Whether the window can be maximised: the button is drawn and `zoom`
    /// is called; without it only minimise and close.
    maximizable: bool = true,
    /// The buttons' width; 46 as Windows 11's, 40 to fit a narrow bar.
    width: f32 = width,
    /// Named in tooltips, for a bar with room for them.
    tooltips: bool = false,
};

/// The three buttons, in a row at the end of the bar they're put in; the
/// bar's own height (`c.title_bar_height`) is theirs.
pub fn captionButtons(c: *ui.Context, win: anytype, opts: Options) void {
    const row = ui.div(c).row().itemsStretch().justifyEnd();
    defer row.end();
    const tip: []const u8 = if (opts.tooltips) "Minimize" else "";
    if (caption(c, "minus", .{ .width = opts.width, .tooltip = tip }).clicked) win.minimize();
    if (opts.maximizable) {
        const zoomed = win.isMaximized();
        const o = CaptionOptions{ .width = opts.width, .maximize = true, .tooltip = if (opts.tooltips) (if (zoomed) "Restore" else "Maximize") else "" };
        if (caption(c, if (zoomed) "arrow.up.left.and.arrow.down.right" else "square", o).clicked) win.zoom();
    }
    if (caption(c, "xmark", .{ .width = opts.width, .tooltip = if (opts.tooltips) "Close" else "", .close = true }).clicked) win.close();
}

const CaptionOptions = struct {
    width: f32,
    tooltip: []const u8 = "",
    /// The maximise button: Windows hit-tests it as the system's own.
    maximize: bool = false,
    /// The close button: red under the pointer.
    close: bool = false,
};

/// One caption button: a box as wide as `width` and as tall as the bar,
/// its glyph in the theme's text colour, a hover fill (red for close).
fn caption(c: *ui.Context, glyph: []const u8, opts: CaptionOptions) ui.Interaction {
    const th = c.theme;
    var b = ui.div(c).row().w(opts.width).hFull().itemsCenter().justifyCenter().control();
    if (opts.maximize) b = b.windowMaximize();
    const it = b.interaction();
    defer b.end();
    const hover = c.animate(it.id, 0x43415054, if (it.hovered) 1 else 0, 14);
    const n = c.node(b.index);
    if (opts.close) {
        n.style.background = (Color.hex(0xc42b1c)).alpha(hover);
        ui.icon(c, glyph, .{ .size = 10, .weight = .medium, .color = Color.white.mix(th.text, 1 - hover), .frame = opts.width });
    } else {
        n.style.background = th.text.alpha(0.06 * hover);
        ui.icon(c, glyph, .{ .size = 10, .weight = .medium, .color = th.text, .frame = opts.width });
    }
    if (opts.tooltip.len > 0) kit.tooltip(c, it, opts.tooltip, .{});
    const out = it;
    if (out.clicked) c.changed = true;
    return out;
}

test {
    _ = @import("tests_caption.zig");
}
