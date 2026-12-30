//! Layout and the basic widgets: boxes, text, buttons, checkboxes, toggles,
//! sliders, progress bars, segmented controls. Every widget is made of
//! boxes, styled from the theme and animated toward its state.
const std = @import("std");
const types = @import("types.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const Interaction = ctx_mod.Interaction;
const Color = types.Color;
const Style = types.Style;

/// Gives the next box a key, so its id (and its animations, scroll, caret)
/// follow it when boxes before it come and go: items of lists.
pub fn key(c: *Context, k: []const u8) void {
    c.next_key = k;
}

/// The same, for a list of numbered items: no formatted string.
pub fn keyInt(c: *Context, n: u64) void {
    c.next_key_int = n;
}

pub fn column(c: *Context, style: Style) void {
    var s = style;
    s.direction = .column;
    _ = c.open(s, null);
}

pub fn row(c: *Context, style: Style) void {
    var s = style;
    s.direction = .row;
    _ = c.open(s, null);
}

/// Closes the box `column`, `row`, `card`, `scroll` or `pressable` opened.
pub fn end(c: *Context) void {
    c.end();
}

/// A box that reports the pointer: open it, read the interaction, add
/// children, then `end`. `hover` replaces the background while hovered.
pub fn pressable(c: *Context, style: Style, hover: ?Color) Interaction {
    const i = c.open(style, null);
    const it = c.interact(i, .{});
    if (hover) |h| {
        const t = c.animate(it.id, 0, if (it.hovered) 1 else 0, 18);
        const base = style.background orelse h.alpha(0);
        c.node(i).style.background = base.mix(h, t);
    }
    return it;
}

/// A surface for grouping: background, rounded corners, a soft shadow.
pub fn card(c: *Context, style: Style) void {
    var s = style;
    if (s.background == null) s.background = c.theme.surface;
    if (s.radius == 0) s.radius = 12;
    if (s.shadow == null) s.shadow = .{ .color = c.theme.shadow, .blur = 16, .y = 4 };
    if (std.meta.eql(s.padding, types.Edges{})) s.padding = .all(16);
    _ = c.open(s, null);
}

/// A box whose children scroll vertically.
pub fn scroll(c: *Context, style: Style) void {
    var s = style;
    s.scroll = true;
    s.direction = .column;
    _ = c.open(s, null);
}

/// Takes the free room along its parent's main axis.
pub fn spacer(c: *Context) void {
    _ = c.leaf(.{ .grow = 1 }, .none, null);
}

pub fn divider(c: *Context) void {
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = c.theme.border }, .none, null);
}

/// `str` is copied into the frame, which lays it out after the view
/// function returns: it may be a buffer that goes with the call (a
/// `bufPrint` into the stack).
pub fn text(c: *Context, str: []const u8, style: types.TextStyle) void {
    textNode(c, c.alloc().dupe(u8, str) catch str, &.{}, style);
}

/// Text whose byte ranges `spans` have colors of their own (ANSI output,
/// syntax highlighting, a search's match).
///
/// `str` and `spans` are copied into the frame, as `text`'s string is (a
/// span's `family` is not: it names fonts, and is kept as given).
pub fn richText(c: *Context, str: []const u8, spans: []const types.Span, style: types.TextStyle) void {
    const a = c.alloc();
    textNode(c, a.dupe(u8, str) catch str, a.dupe(types.Span, spans) catch spans, style);
}

pub fn textf(c: *Context, style: types.TextStyle, comptime fmt: []const u8, args: anytype) void {
    // Formatted into the frame already.
    textNode(c, c.print(fmt, args), &.{}, style);
}

fn textNode(c: *Context, str: []const u8, spans: []const types.Span, style: types.TextStyle) void {
    const color = style.color orelse c.theme.text;
    const width: types.Length = if (style.wrap) .fill else .auto;
    _ = c.leaf(.{ .width = width }, .{ .text = .{ .str = str, .style = style, .color = color, .spans = spans } }, null);
}

pub const IconOptions = struct {
    size: f32 = 16,
    /// A square box the symbol is centered in, so symbols of different
    /// widths line up; the symbol's own size when null.
    frame: ?f32 = null,
    weight: types.Weight = .regular,
    color: ?Color = null,
    /// Turned clockwise about its centre, in radians (SwiftUI's
    /// `rotationEffect`); laid out as if it were not.
    rotation: f32 = 0,
};

/// An SF Symbol: `ui.icon(c, "star.fill", .{ .color = c.theme.accent })`;
/// where there are none, nanoui's line icon of that name (`icons.zig`). An
/// app's own icons (`ui.registerIcons`) are drawn by name everywhere.
pub fn icon(c: *Context, name: []const u8, opts: IconOptions) void {
    const style: Style = if (opts.frame) |f| .{ .width = .{ .px = f }, .height = .{ .px = f }, .rotation = opts.rotation } else .{ .rotation = opts.rotation };
    _ = c.leaf(style, .{ .icon = .{ .name = name, .size = opts.size, .weight = opts.weight, .color = opts.color orelse c.theme.text } }, null);
}

pub const ImageOptions = struct {
    /// Names the picture: its source is read once for each size, so new content
    /// needs a new key.
    key: []const u8,
    /// Encoded bytes, or caller-held premultiplied BGRA pixels. Kept by the
    /// caller while the picture is shown.
    source: @import("images.zig").Source = .{ .encoded = "" },
    /// Shorthand for `source = .{ .encoded = bytes }`.
    bytes: ?[]const u8 = null,
    /// The most room it takes, in points; it keeps its proportions and is
    /// never drawn larger than its pixels at `scale`.
    max_width: f32 = 480,
    max_height: f32 = 360,
    radius: f32 = 8,
    opacity: f32 = 1,
    /// Pixels a point the picture was made at: 2 for a Retina screenshot,
    /// 1 for most pictures on the web (a badge).
    scale: f32 = 2,
    /// Draws only the picture's shape, in this color: a monochrome mark (a
    /// logo) that follows the theme.
    tint: ?types.Color = null,
    /// Exactly this box in points, whatever the picture's proportions: for
    /// a size decided elsewhere (a page's `<img width>`). `max_width`,
    /// `max_height` and `scale` then mean nothing.
    box: ?types.Size = null,
    /// The part of the picture shown, 0 to 1: left, top, right, bottom. With
    /// `box`, a picture that covers its box and is cut to fit.
    part: [4]f32 = .{ 0, 0, 1, 1 },
};

/// What pictures may cost in this view's window (`images.Limits`): an app that
/// shows large ones asks here, before drawing them.
pub fn imageLimits(c: *Context, limits: @import("images.zig").Limits) void {
    c.text.images.limits = limits;
}

/// Whether pictures of a MIME type can be decoded on this system.
pub fn imageTypeDecodes(mime: []const u8) bool {
    return @import("images.zig").decodes(mime);
}

/// A picture's own size in pixels, from its header; null if it can't be
/// read. Same key as `image`: read once.
pub fn imageSize(c: *Context, key_name: []const u8, bytes: []const u8) ?types.Size {
    const e = c.text.images.info(@import("images.zig").Images.key(key_name), .{ .encoded = bytes }) orelse return null;
    return .{ .w = @floatFromInt(e.width), .h = @floatFromInt(e.height) };
}

/// A picture; false (and nothing drawn) if its source can't be read.
pub fn image(c: *Context, opts: ImageOptions) bool {
    const src: @import("images.zig").Source = if (opts.bytes) |b| .{ .encoded = b } else opts.source;
    const k = @import("images.zig").Images.key(opts.key);
    // Sized from the picture's header; decoded at device size and packed only when drawn.
    const e = c.text.images.info(k, src) orelse return false;
    if (opts.box) |b| {
        _ = c.leaf(.{ .width = .{ .px = b.w }, .height = .{ .px = b.h }, .radius = opts.radius }, .{ .image = .{ .key = k, .source = src, .opacity = opts.opacity, .tint = opts.tint, .part = opts.part } }, null);
        return true;
    }
    const w: f32 = @as(f32, @floatFromInt(e.width)) / @max(opts.scale, 0.5);
    const h: f32 = @as(f32, @floatFromInt(e.height)) / @max(opts.scale, 0.5);
    const s = @min(1, @min(opts.max_width / @max(w, 1), opts.max_height / @max(h, 1)));
    _ = c.leaf(.{ .width = .{ .px = @round(w * s) }, .height = .{ .px = @round(h * s) }, .radius = opts.radius }, .{ .image = .{ .key = k, .source = src, .opacity = opts.opacity, .tint = opts.tint, .part = opts.part } }, null);
    return true;
}

pub const SvgOptions = struct {
    /// Names the document: the same key, size and color are drawn once.
    key: []const u8,
    /// The SVG source, kept by the caller while it is shown (an
    /// `@embedFile`, say).
    bytes: []const u8,
    /// The box's side in points: the document's viewBox is fitted in it.
    size: f32 = 16,
    /// A box of another shape, instead of `size` square.
    width: ?f32 = null,
    height: ?f32 = null,
    /// Draws the document's shape in this one color (an icon that follows
    /// the theme). Null draws its own colors, `currentColor` as the
    /// theme's text.
    color: ?Color = null,
    /// `currentColor` when it isn't the theme's text (a page's picture, whose
    /// documents start from black).
    current: ?Color = null,
    opacity: f32 = 1,
};

/// An SVG document drawn at the screen's pixel density: an icon, a mark.
/// False (and nothing drawn) if it can't be read.
pub fn svg(c: *Context, opts: SvgOptions) bool {
    const w = opts.width orelse opts.size;
    const h = opts.height orelse opts.size;
    const pw: u32 = @intFromFloat(@max(1, @round(w * c.scale)));
    const ph: u32 = @intFromFloat(@max(1, @round(h * c.scale)));
    // Tinted, it's drawn white and filled with the color as it's painted;
    // otherwise currentColor is the theme's text, part of what it's kept by.
    const cur = if (opts.color != null) Color{ .r = 1, .g = 1, .b = 1 } else opts.current orelse c.theme.text;
    var hasher = std.hash.Wyhash.init(0x5c6);
    hasher.update(opts.key);
    var base_hasher = hasher;
    const base_hash = base_hasher.final();
    hasher.update(std.mem.asBytes(&[2]u32{ pw, ph }));
    hasher.update(std.mem.asBytes(&[4]f32{ cur.r, cur.g, cur.b, cur.a }));
    const k = hasher.final();
    _ = c.text.images.infoSvg(k, opts.bytes, .{ .width = pw, .height = ph, .current = .{ cur.r, cur.g, cur.b, cur.a }, .base_hash = base_hash }) orelse return false;
    _ = c.leaf(.{ .width = .{ .px = w }, .height = .{ .px = h } }, .{ .image = .{ .key = k, .source = .{ .encoded = opts.bytes }, .opacity = opts.opacity, .tint = opts.color, .snap = true } }, null);
    return true;
}

/// A texture the app gives this frame (`gpu.Texture`: a video's frame, as
/// often as it changes), in a box of `style` (which sizes and places it),
/// the part `uv` (0 to 1) of it shown, its corners rounded by the style.
pub fn texture(c: *Context, style: types.Style, source: @import("gpu.zig").Texture, uv: [4]f32, opacity: f32) void {
    const slot: u32 = @intCast(c.textures.items.len);
    c.textures.append(c.gpa, source) catch return;
    _ = c.leaf(style, .{ .texture = .{ .slot = slot, .uv = uv, .opacity = opacity } }, null);
}

/// `texture`, its box mapped by `m`, a 2×2 matrix (row major: x' = m[0]·x
/// + m[1]·y, y' = m[2]·x + m[3]·y) about the style's rotation anchor (its
/// middle unless the style says), after the style's rotation: a shear, a
/// non-uniform scale or a mirror on top of a turn — a compositor's layer
/// transform, drawn by the GPU as any texture is (and by the CPU renderer
/// the same). Its rounded corners and its uv go with it; the clip does not.
pub fn textureAffine(c: *Context, style: types.Style, source: @import("gpu.zig").Texture, uv: [4]f32, opacity: f32, m: [4]f32) void {
    const slot: u32 = @intCast(c.textures.items.len);
    c.textures.append(c.gpa, source) catch return;
    // The identity is no map at all: zero says so to the shaders.
    const none = m[0] == 1 and m[1] == 0 and m[2] == 0 and m[3] == 1;
    _ = c.leaf(style, .{ .texture = .{ .slot = slot, .uv = uv, .opacity = opacity, .affine = if (none) .{ 0, 0, 0, 0 } else m } }, null);
}

/// A see-through box filling its parent, its corners rounded by `radius`:
/// what's under the frame (a native view: `nanoui.map`) shows there, and
/// takes the touches that land on it. Returns its id.
pub fn hole(c: *Context, name: []const u8, radius: f32) u64 {
    const i = c.leaf(.{ .width = .fill, .height = .fill }, .{ .hole = radius }, name);
    c.node(i).interactive = true;
    return c.node(i).id;
}

pub fn heading(c: *Context, str: []const u8) void {
    text(c, str, .{ .size = 22, .weight = .bold });
}

pub fn label(c: *Context, str: []const u8) void {
    text(c, str, .{ .size = 13, .color = c.theme.muted });
}

pub const ButtonVariant = enum { primary, secondary, ghost, danger };

pub const ButtonOptions = struct {
    variant: ButtonVariant = .secondary,
    width: types.Length = .auto,
    size: f32 = 14,
    disabled: bool = false,
    /// An SF Symbol shown before the title (alone if the title is empty).
    icon: []const u8 = "",
    /// Enabled buttons can take Tab focus and activate with Return or Space.
    /// Visible keyboard focus uses the configured `Context.focus_ring`.
    focusable: bool = false,
};

pub fn button(c: *Context, title: []const u8, opts: ButtonOptions) Interaction {
    if (@import("../rt.zig").enabled) {
        const Ext = struct {
            extern fn nanoui_rt_widget_button(c: *Context, lbl_ptr: [*]const u8, lbl_len: usize, opts_ptr: *const ButtonOptions, out: *Interaction) callconv(.c) void;
        };
        var out: Interaction = undefined;
        Ext.nanoui_rt_widget_button(c, title.ptr, title.len, &opts, &out);
        return out;
    }
    return buttonImpl(c, title, opts);
}

pub fn buttonImpl(c: *Context, title: []const u8, opts: ButtonOptions) Interaction {
    const th = c.theme;
    const i = c.open(.{
        .direction = .row,
        .width = opts.width,
        .padding = .xy(opts.size, opts.size * 0.5),
        .radius = 8,
        .align_items = .center,
        .justify = .center,
        .opacity = if (opts.disabled) 0.45 else 1,
        .control = true,
    }, null);
    defer c.end();
    var it = c.interact(i, .{ .focusable = opts.focusable and !opts.disabled });
    c.addA11y(i, .button, if (title.len > 0) title else opts.icon, "", false, !opts.disabled);
    if (opts.disabled) {
        it.clicked = false;
        it.hovered = false;
        it.pressed = false;
    }
    const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, 20);
    const press = c.animate(it.id, 1, if (it.pressed) 1 else 0, 30);
    const n = c.node(i);
    var fg = th.text;
    switch (opts.variant) {
        .primary, .danger => {
            const base = if (opts.variant == .primary) th.accent else th.danger;
            n.style.background = base.mix(th.accent_hover, hover * 0.6).mix(Color.black, press * 0.15);
            fg = if (opts.variant == .danger) th.danger_text orelse th.accent_text else th.accent_text;
        },
        .secondary => {
            n.style.background = th.surface.mix(th.surface_hover, hover).mix(th.border, press * 0.5);
            if (!it.focus_visible or c.focus_ring == null) n.style.border = th.border;
            n.style.shadow = .{ .color = th.shadow.alpha(0.5), .blur = 2, .y = 1 };
        },
        .ghost => {
            n.style.background = th.surface_hover.alpha(hover).mix(th.border, press * 0.5);
        },
    }
    n.style.offset.y = press * 0.5;
    n.style.gap = opts.size * 0.4;
    if (it.clicked) c.changed = true;
    if (opts.icon.len > 0) icon(c, opts.icon, .{ .size = opts.size, .weight = .medium, .color = fg });
    if (title.len > 0) text(c, title, .{ .size = opts.size, .weight = .medium, .color = fg });
    return it;
}

/// A checkbox and its label; returns true when toggled. Tab reaches it, and
/// Return or Space toggles it.
pub fn checkbox(c: *Context, title: []const u8, value: *bool) bool {
    const th = c.theme;
    const i = c.open(.{ .direction = .row, .gap = 8, .align_items = .center, .control = true }, null);
    defer c.end();
    const it = c.interact(i, .{ .focusable = true });
    c.addA11y(i, .checkbox, title, "", value.*, true);
    if (it.clicked) {
        value.* = !value.*;
        c.changed = true;
    }
    const t = c.animate(it.id, 0, if (value.*) 1 else 0, 22);
    const hover = c.animate(it.id, 1, if (it.hovered) 1 else 0, 20);
    _ = c.open(.{
        .width = .{ .px = 18 },
        .height = .{ .px = 18 },
        .radius = 5,
        .background = th.surface.mix(th.surface_hover, hover * (1 - t)).mix(th.accent, t),
        .border = th.border.mix(th.accent, t),
        .align_items = .center,
        .justify = .center,
    }, null);
    if (t > 0.01) _ = c.leaf(.{ .opacity = t, .offset = .{ .y = -0.5 } }, .{ .text = .{
        .str = "✓",
        .style = .{ .size = 12, .weight = .bold },
        .color = th.accent_text,
    } }, null);
    c.end();
    text(c, title, .{});
    focusRingOutside(c, i, it, 5);
    return it.clicked;
}

/// A switch and its label; returns true when toggled. Tab reaches it, and
/// Return or Space toggles it.
pub fn toggle(c: *Context, title: []const u8, value: *bool) bool {
    const th = c.theme;
    const i = c.open(.{ .direction = .row, .gap = 10, .align_items = .center, .control = true }, null);
    defer c.end();
    const it = c.interact(i, .{ .focusable = true });
    c.addA11y(i, .switch_toggle, title, "", value.*, true);
    if (it.clicked) {
        value.* = !value.*;
        c.changed = true;
    }
    const t = c.animate(it.id, 0, if (value.*) 1 else 0, 16);
    _ = c.open(.{
        .direction = .row,
        .width = .{ .px = 40 },
        .height = .{ .px = 24 },
        .radius = 12,
        .padding = .{ .left = 2 + t * 16, .top = 2 },
        .background = th.track.mix(th.success, t),
    }, null);
    _ = c.leaf(.{
        .width = .{ .px = 20 },
        .height = .{ .px = 20 },
        .radius = 10,
        .background = th.knob,
        .shadow = .{ .color = .{ .a = 0.25 }, .blur = 3, .y = 1 },
    }, .none, null);
    c.end();
    text(c, title, .{});
    focusRingOutside(c, i, it, 12);
    return it.clicked;
}

/// Visible keyboard focus drawn just outside box `i`, whose children reach
/// its edges and would cover a border: `Context.focus_ring` with corners
/// of `radius`, the layout unmoved.
fn focusRingOutside(c: *Context, i: u32, it: Interaction, radius: f32) void {
    if (!it.focus_visible) return;
    const ring = c.focus_ring orelse return;
    const r = it.rect orelse return;
    c.node(i).style.border = null;
    const out = ring.width + 1;
    _ = c.leaf(.{
        .absolute = true,
        .offset = .{ .x = -out, .y = -out },
        .width = .{ .px = r.w + 2 * out },
        .height = .{ .px = r.h + 2 * out },
        .radius = radius + out,
        .border = ring.color,
        .border_width = ring.width,
    }, .none, null);
}

pub const SliderOptions = struct {
    min: f32 = 0,
    max: f32 = 1,
    width: types.Length = .{ .px = 200 },
    /// What VoiceOver calls it ("Volume"); the text left of it otherwise.
    label: []const u8 = "",
    /// How many steps the arrow keys and VoiceOver's swipes take from `min`
    /// to `max`: 20 moves a volume of 0 to 100 in fives.
    steps: u32 = 10,
    /// Keep the value on those steps, while dragging too: one of a list's
    /// items with `.max` and `.steps` its last index.
    snap: bool = false,
    /// How many steps Shift with an arrow, Page Up and Page Down take from
    /// `min` to `max`; 0: one of `steps`.
    coarse_steps: u32 = 0,
    /// What VoiceOver reads as its value ("Medium"); the number otherwise.
    value_text: []const u8 = "",
};

/// A slider over `value`; returns true while it changes it. Tab reaches
/// it, the arrow keys step it by `opts.steps`, as VoiceOver's swipes do,
/// and Home and End move it to its ends.
pub fn slider(c: *Context, value: *f32, opts: SliderOptions) bool {
    const th = c.theme;
    const knob: f32 = 18;
    const i = c.open(.{ .direction = .row, .width = opts.width, .height = .{ .px = 22 }, .align_items = .center, .control = true }, null);
    defer c.end();
    const it = c.interact(i, .{ .focusable = true });
    std.debug.assert(opts.steps > 0);
    const range = opts.max - opts.min;
    const step = range / @as(f32, @floatFromInt(opts.steps));
    const shown = if (opts.value_text.len > 0) opts.value_text else if (opts.min == 0 and opts.max == 1) c.print("{d:.0}%", .{value.* * 100}) else c.print("{d:.1}", .{value.*});
    c.adjustable(i, .{ .label = opts.label, .value = shown });
    var target: ?f32 = null;
    if (it.a11y_step != 0) target = value.* + @as(f32, @floatFromInt(it.a11y_step)) * step;
    const coarse = if (opts.coarse_steps > 0) range / @as(f32, @floatFromInt(opts.coarse_steps)) else step;
    if (it.focused) if (sliderKey(c, value.*, step, coarse, opts)) |v| {
        target = v;
    };
    if (it.pressed) if (it.rect) |r| {
        target = opts.min + std.math.clamp((c.input.mouse.x - r.x - knob / 2) / @max(1, r.w - knob), 0, 1) * range;
    };
    var changed = false;
    if (target) |want| {
        const free = std.math.clamp(want, opts.min, opts.max);
        const v = if (opts.snap) std.math.clamp(onStep(free, opts.min, step), opts.min, opts.max) else free;
        if (v != value.*) {
            value.* = v;
            changed = true;
            c.changed = true;
        }
    }
    const t = std.math.clamp((value.* - opts.min) / (opts.max - opts.min), 0, 1);
    const hover = c.animate(it.id, 0, if (it.hovered or it.pressed) 1 else 0, 20);
    _ = c.leaf(.{ .grow = t, .height = .{ .px = 4 }, .radius = 2, .background = th.accent }, .none, null);
    _ = c.leaf(.{
        .width = .{ .px = knob },
        .height = .{ .px = knob },
        .radius = knob / 2,
        .background = th.knob,
        .border = th.border.mix(th.accent, hover),
        .shadow = .{ .color = .{ .a = 0.2 + 0.1 * hover }, .blur = 3 + 2 * hover, .y = 1 },
    }, .none, null);
    _ = c.leaf(.{ .grow = 1 - t, .height = .{ .px = 4 }, .radius = 2, .background = th.track }, .none, null);
    focusRingOutside(c, i, it, 11);
    return changed;
}

/// The step nearest `value`, counting from `min`.
fn onStep(value: f32, min: f32, step: f32) f32 {
    if (step == 0) return value;
    return min + @round((value - min) / step) * step;
}

/// The value an arrow, Page Up or Down, Home or End asks a focused slider
/// for; Shift makes an arrow's step `coarse`. It takes the key, at an end
/// too, so nothing after it moves as well.
fn sliderKey(c: *Context, value: f32, step: f32, coarse: f32, opts: SliderOptions) ?f32 {
    if (c.input.cmd or c.input.ctrl or c.input.alt) return null;
    const arrow = if (c.input.shift) coarse else step;
    const v = switch (c.input.key orelse return null) {
        .right, .up => value + arrow,
        .left, .down => value - arrow,
        .page_up => value + coarse,
        .page_down => value - coarse,
        .home => opts.min,
        .end => opts.max,
        else => return null,
    };
    c.input.key = null;
    return v;
}

/// A bar filled to `value`, between 0 and 1, easing toward it.
pub fn progress(c: *Context, value: f32, width: types.Length) void {
    const th = c.theme;
    const id = c.peekId(null);
    const t = c.animate(id, 0, std.math.clamp(value, 0, 1), 10);
    _ = c.open(.{ .direction = .row, .width = width, .height = .{ .px = 6 }, .radius = 3, .background = th.track }, null);
    defer c.end();
    _ = c.leaf(.{ .grow = t, .radius = 3, .height = .fill, .background = th.accent }, .none, null);
    _ = c.leaf(.{ .grow = 1 - t }, .none, null);
}

/// One choice out of `options`; returns true when the choice changes.
pub fn segmented(c: *Context, options: []const []const u8, selected: *usize) bool {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .padding = .all(2), .radius = 9, .background = th.track, .gap = 2 }, null);
    defer c.end();
    var changed = false;
    for (options, 0..) |opt, idx| {
        const it = pressable(c, .{ .padding = .xy(14, 5), .radius = 7, .align_items = .center, .control = true }, null);
        defer c.end();
        c.addA11y(c.stack.items[c.stack.items.len - 1], .radio_button, opt, "", selected.* == idx, true);
        if (it.clicked and selected.* != idx) {
            selected.* = idx;
            changed = true;
            c.changed = true;
        }
        const t = c.animate(it.id, 0, if (selected.* == idx) 1 else 0, 20);
        const hover = c.animate(it.id, 1, if (it.hovered) 1 else 0, 20);
        const n = c.node(c.stack.items[c.stack.items.len - 1]);
        n.style.background = th.surface.alpha(t + hover * 0.35 * (1 - t));
        if (t > 0.01) n.style.shadow = .{ .color = th.shadow.alpha(t), .blur = 3, .y = 1 };
        text(c, opt, .{ .size = 13, .weight = if (selected.* == idx) .semibold else .regular });
    }
    return changed;
}

/// A key combination drawn as a key cap: `ui.kbd(c, ui.keys.label("⌘P"))`.
pub fn kbd(c: *Context, str: []const u8) void {
    const th = c.theme;
    _ = c.open(.{ .padding = .xy(5, 1), .radius = 4, .background = th.text.alpha(0.06), .border = th.text.alpha(0.12), .min_width = 18, .align_items = .center }, null);
    defer c.end();
    text(c, str, .{ .size = 10.5, .weight = .medium, .color = th.muted });
}

/// A small rounded label.
pub fn badge(c: *Context, str: []const u8, color: Color) void {
    _ = c.open(.{ .padding = .xy(8, 2), .radius = 10, .background = color.alpha(0.15) }, null);
    defer c.end();
    text(c, str, .{ .size = 11, .weight = .semibold, .color = color });
}
