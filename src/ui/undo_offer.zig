//! The Edit menu's Undo and Redo for a view's own steps (moving a panel,
//! deleting an item). A view opts in each frame (`Context.offerUndo`); the
//! menu reads the last finished frame's offer:
//!
//! - a focused text field with nanoui's edit history keeps both items for
//!   that history, titled "Undo" and "Redo";
//! - otherwise, a view that offered this frame decides: a name titles and
//!   enables the item, "" enables the plain item, null disables it;
//! - a view that didn't offer gets what it always had: both items enabled
//!   with their plain titles, choosing one sending the view ⌘Z or ⇧⌘Z.
//!
//! Choosing an item the view governs reaches it as the key combination it
//! stands for (⌘Z, ⇧⌘Z; Ctrl on Linux, Windows and Android): the view
//! takes the step where it takes the keys, with `Context.shortcut` and
//! `undoShortcut`.
const std = @import("std");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

pub const UndoStep = enum { undo, redo };

/// What a view's own Undo and Redo would do this frame. A name titles the
/// item ("Move Panel": "Undo Move Panel"; "": plain "Undo"); null disables
/// it. Names longer than `max_name` bytes are cut short with "…".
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

pub const max_name = 120;

/// One step's name, kept in the Context: it outlives the frame's memory.
const Name = struct {
    offered: bool = false,
    len: u8 = 0,
    buf: [max_name]u8 = undefined,

    fn set(n: *Name, s: ?[]const u8) void {
        const v = s orelse {
            n.* = .{};
            return;
        };
        n.offered = true;
        const cut = cutAt(v, max_name);
        @memcpy(n.buf[0..cut.len], cut);
        n.len = @intCast(cut.len);
        if (cut.len < v.len) {
            const ell = "…";
            const keep = cutAt(cut, max_name - ell.len);
            @memcpy(n.buf[keep.len..][0..ell.len], ell);
            n.len = @intCast(keep.len + ell.len);
        }
    }

    fn get(n: *const Name) ?[]const u8 {
        return if (n.offered) n.buf[0..n.len] else null;
    }
};

/// `s` cut to at most `max` bytes, at the start of a UTF-8 sequence.
fn cutAt(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

const Offer = struct {
    made: bool = false,
    undo: Name = .{},
    redo: Name = .{},
};

/// The frame being built's offer, and the last finished frame's, which is
/// what the menu reads. The field that had the keyboard in that frame.
pub const State = struct {
    building: Offer = .{},
    last: Offer = .{},
    last_field: ?u64 = null,
};

/// Offers the view's own Undo and Redo for this frame, which then decide
/// the items (unless a text field has the keyboard). The names are copied.
pub fn offerUndo(c: *Context, offer: UndoOffer) void {
    c.undo_offers.building.made = true;
    c.undo_offers.building.undo.set(offer.undo);
    c.undo_offers.building.redo.set(offer.redo);
}

/// A frame starts (`Context.begin`): nothing offered yet.
pub fn beginFrame(c: *Context) void {
    c.undo_offers.building = .{};
}

/// A frame is done (`Context.finish`): its offer is the menu's.
pub fn finishFrame(c: *Context) void {
    c.undo_offers.last = c.undo_offers.building;
    c.undo_offers.last_field = if (c.focused_text) |f| f.id else null;
}

/// The Edit menu's Undo or Redo after the last finished frame.
pub fn undoItem(c: *const Context, step: UndoStep) UndoItem {
    return undoItemFor(c, c.undo_offers.last_field, step);
}

/// `undoItem` with the field that has the keyboard (`field`), as the host
/// knows it.
pub fn undoItemFor(c: *const Context, field: ?u64, step: UndoStep) UndoItem {
    if (field) |id| if (c.edits.get(id)) |e| {
        const h = e.undo;
        return .{ .enabled = switch (step) {
            .undo => h.count > 0 and h.at > 0,
            .redo => h.at + 1 < h.count,
        } };
    };
    const o = &c.undo_offers.last;
    // Not offered: as before offers, enabled and plain.
    if (!o.made) return .{ .enabled = true };
    const name = switch (step) {
        .undo => o.undo.get(),
        .redo => o.redo.get(),
    } orelse return .{};
    return .{ .enabled = true, .name = name };
}

/// Where choosing Undo or Redo goes: the field with the keyboard (as its
/// undo operation), or the view (as `undoShortcut`). A field without
/// nanoui's history (a custom editor) gets it as before, unless the view
/// offered steps of its own.
pub const Route = enum { field, view };

pub fn route(c: *const Context, field: ?u64) Route {
    const id = field orelse return .view;
    if (c.edits.contains(id)) return .field;
    return if (c.undo_offers.last.made) .view else .field;
}

/// The key combination an item stands for: what the view takes when it's
/// chosen (Ctrl where there's no ⌘).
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

test "an over-long step name is cut at a character, with an ellipsis" {
    var n: Name = .{};
    const units: [100][2]u8 = @splat(.{ 0xc3, 0xa9 }); // "é" 100 times
    n.set(std.mem.asBytes(&units));
    const got = n.get().?;
    try std.testing.expect(got.len <= max_name);
    try std.testing.expect(std.mem.endsWith(u8, got, "…"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    n.set("Move Panel");
    try std.testing.expectEqualStrings("Move Panel", n.get().?);
    n.set("");
    try std.testing.expectEqualStrings("", n.get().?);
    n.set(null);
    try std.testing.expect(n.get() == null);
}
