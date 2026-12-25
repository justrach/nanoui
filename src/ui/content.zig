//! What a box draws inside it: text, an icon, a picture, a texture, a
//! canvas, or a hole that a native view shows through.
const types = @import("types.zig");
const text = @import("text.zig");

pub const Content = union(enum) {
    none,
    text: Text,
    icon: Icon,
    image: Image,
    texture: Texture,
    /// A see-through cut in the frame, its corners rounded by this
    /// radius: a native view under the UI (a map) shows through it.
    hole: f32,
    /// What a canvas draws (`ui.canvas`), at points within its box.
    canvas: *const @import("draw.zig").Canvas,

    /// One of this frame's textures (`Context.textures`), the part `uv`
    /// (0 to 1) of it shown.
    pub const Texture = struct {
        slot: u32,
        uv: [4]f32 = .{ 0, 0, 1, 1 },
        opacity: f32 = 1,
        /// A 2×2 linear map (row major) of the box about its rotation
        /// anchor, after its rotation (`ui.textureAffine`); zero for none.
        affine: [4]f32 = .{ 0, 0, 0, 0 },
    };

    /// A picture: its key in the image atlas, and where its pixels come from
    /// the first time it is drawn.
    pub const Image = struct {
        key: u64,
        source: @import("images.zig").Source,
        opacity: f32 = 1,
        /// Its shape (alpha) filled with this color: a monochrome mark.
        tint: ?types.Color = null,
        /// Drawn on whole pixels: a picture made at the screen's own
        /// size (an icon from SVG), so nothing blurs it.
        snap: bool = false,
        /// The part of it shown, 0 to 1: left, top, right, bottom.
        part: [4]f32 = .{ 0, 0, 1, 1 },
    };

    pub const Icon = struct {
        /// An SF Symbol's name.
        name: []const u8,
        size: f32,
        weight: types.Weight,
        color: types.Color,
    };

    pub const Text = struct {
        str: []const u8,
        style: types.TextStyle,
        color: types.Color,
        lines: []const text.Line = &.{},
        /// Colored byte ranges, sorted; the rest is drawn in `color`.
        spans: []const types.Span = &.{},
        cut_lay: text.LayoutRef = .{},
        /// The whole string when layout cut `str` to fit its box
        /// (`TextStyle.truncate`, `max_lines`); empty when it fits.
        whole: []const u8 = "",

        /// What the text says: its whole string, though it may be drawn
        /// cut. Screen readers hear this (`access.zig`).
        pub fn says(t: Text) []const u8 {
            return if (t.whole.len > 0) t.whole else t.str;
        }
    };
};
