//! The clipboard for a surface's text fields, through SDL's: Ctrl+C, X and
//! A as the field's own commands, Ctrl+V as text put in.
const std = @import("std");
const c = @import("c.zig");
const normalizePaste = @import("../ui/clipboard.zig").normalizePaste;
const ctx_mod = @import("../ui/context.zig");
const Surface = @import("surface.zig").Surface;

/// `Context.clipboard`'s write: a field's copy or cut.
pub fn copy(ptr: ?*anyopaque, text: []const u8) void {
    const s: *Surface = @ptrCast(@alignCast(ptr.?));
    const z = s.gpa.dupeSentinel(u8, text, 0) catch return;
    defer s.gpa.free(z);
    _ = c.api.SDL_SetClipboardText(z);
}

/// Ctrl+C, X and A in a text field: copy, cut, select all.
pub fn shortcut(s: *Surface, key: u21) bool {
    const op: ctx_mod.TextOp = switch (key) {
        'c' => .{ .command = .copy },
        'x' => .{ .command = .cut },
        'a' => .{ .command = .select_all },
        else => return false,
    };
    return send(s, op);
}

/// Ctrl+V: the clipboard's text into the field that has the focus.
pub fn paste(s: *Surface) bool {
    if (s.ctx.focused_text == null) return false;
    const raw = c.api.SDL_GetClipboardText() orelse return true;
    defer c.api.SDL_free(raw);
    const text = std.mem.span(raw);
    if (text.len == 0) return true;
    s.ctx.paste_op = true;
    var ops = [1]ctx_mod.TextOp{.{ .insert = normalizePaste(text, s.ctx.focused_multiline) }};
    s.ctx.input.ops = &ops;
    // A frame that had to wait pastes nothing later.
    if (!s.frame()) s.ctx.paste_op = false;
    s.ctx.input.ops = &.{};
    return true;
}

fn send(s: *Surface, op: ctx_mod.TextOp) bool {
    var ops = [1]ctx_mod.TextOp{op};
    s.ctx.input.ops = &ops;
    _ = s.frame();
    s.ctx.input.ops = &.{};
    return true;
}
