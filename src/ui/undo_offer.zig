//! The Edit menu's Undo and Redo for a view's own steps (moving a panel,
//! deleting an item): what a view offers when no text field has the
//! keyboard. The view says it each frame, as it says everything else
//! (`Context.offerUndo`); the menu reads the last frame's offer. A focused
//! text field keeps both items for its own history, as before.
//!
//! Choosing an offered item reaches the view as the key combination it
//! stands for (⌘Z, ⇧⌘Z; Ctrl on Linux, Windows and Android): the view
//! takes the step where it takes the keys, with `Context.shortcut` and
//! `undoShortcut`.
const std = @import("std");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

pub const UndoStep = enum { undo, redo };

/// What a view's own Undo and Redo would do this frame. A name titles the
/// item ("Move Panel": "Undo Move Panel"; "": plain "Undo"); null offers
/// nothing, and the item is disabled.
pub const UndoOffer = struct {
    undo: ?[]const u8 = null,
    redo: ?[]const u8 = null,
};

/// What the Edit menu's Undo or Redo shows after the last frame: whether
/// it can be chosen, and the step's name for its title ("" for none).
pub const UndoItem = struct {
    enabled: bool = false,
    name: []const u8 = "",
};

/// Offers the view's own Undo and Redo for this frame. Offers are per
/// frame: a frame that doesn't offer again disables the items. The names
/// are copied; they may be formatted in the frame.
pub fn offerUndo(c: *Context, offer: UndoOffer) void {
    const a = c.alloc();
    c.undo_offer = .{
        .undo = if (offer.undo) |n| a.dupe(u8, n) catch "" else null,
        .redo = if (offer.redo) |n| a.dupe(u8, n) catch "" else null,
    };
}

/// The Edit menu's Undo or Redo after the last frame, with the focused
/// text field's history first.
pub fn undoItem(c: *const Context, step: UndoStep) UndoItem {
    return undoItemFor(c, if (c.focused_text) |f| f.id else null, step);
}

/// `undoItem` with the field that has the keyboard (`field`), as the host
/// knows it: a text field there has both items, whatever the view offers.
pub fn undoItemFor(c: *const Context, field: ?u64, step: UndoStep) UndoItem {
    if (field) |id| {
        const e = c.edits.get(id) orelse return .{};
        const h = e.undo;
        return .{ .enabled = switch (step) {
            .undo => h.count > 0 and h.at > 0,
            .redo => h.at + 1 < h.count,
        } };
    }
    const name = switch (step) {
        .undo => c.undo_offer.undo,
        .redo => c.undo_offer.redo,
    } orelse return .{};
    return .{ .enabled = true, .name = name };
}

/// The key combination an item stands for: what the view takes when it's
/// chosen with no text field focused (Ctrl where there's no ⌘).
pub fn undoShortcut(step: UndoStep) ctx_mod.Shortcut {
    return .{ .key = 'z', .cmd = true, .shift = step == .redo };
}

/// The item's title: `base` ("Undo"), then the step's name if it has one.
/// Longer than `buf` keeps `base` alone.
pub fn title(buf: []u8, base: []const u8, name: []const u8) []const u8 {
    if (name.len == 0) return base;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ base, name }) catch base;
}

test "an item's title names the step, or is the plain word" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Undo Move Panel", title(&buf, "Undo", "Move Panel"));
    try std.testing.expectEqualStrings("Redo", title(&buf, "Redo", ""));
    var small: [6]u8 = undefined;
    try std.testing.expectEqualStrings("Undo", title(&small, "Undo", "Move Panel"));
}
