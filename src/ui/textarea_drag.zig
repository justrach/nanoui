//! Selection drag/drop and edge autoscroll helpers for `textarea.zig`.
const std = @import("std");
const ctx_mod = @import("context.zig");
const tf = @import("textfield.zig");
const textedit = @import("textedit.zig");

const Context = ctx_mod.Context;
const EditState = ctx_mod.EditState;

/// Scrolls `e.scroll_y` toward the pointer when held past the top or bottom
/// edge of a scrollable `textArea`, scheduling animation frames while scrolling.
pub fn autoscroll(c: *Context, e: *EditState, top: f32, view_h: f32, max_scroll: f32, lh: f32) void {
    if ((!e.selecting and !e.drag_text.pending and !e.drag_text.dragging) or !c.input.down or max_scroll <= 0) return;
    if (c.input.mouse.y < top and e.scroll_y > 0) {
        const over = top - c.input.mouse.y;
        e.scroll_y = @max(0, e.scroll_y - @max(lh * 4.0, over * 8.0) * c.dt);
        if (e.scroll_y > 0) c.animationFrame();
    } else if (c.input.mouse.y > top + view_h and e.scroll_y < max_scroll) {
        const over = c.input.mouse.y - (top + view_h);
        e.scroll_y = @min(max_scroll, e.scroll_y + @max(lh * 4.0, over * 8.0) * c.dt);
        if (e.scroll_y < max_scroll) c.animationFrame();
    }
}

/// Arms selection drag-and-drop when single-clicking inside an existing
/// selection, or starts normal pointer selection otherwise.
pub fn armOrSelect(c: *Context, e: *EditState, text: []const u8, at: usize, in_selection: bool) void {
    const lo = @min(e.caret, e.anchor);
    const hi = @max(e.caret, e.anchor);
    if (c.input.click_count == 1 and !c.input.shift and hi > lo and in_selection) {
        e.drag_text = .{ .pending = true, .dragging = false, .origin = c.input.mouse, .drop_at = at };
        e.selecting = false;
        e.undo.group = false;
        e.marked = null;
        c.selection.blocked = true;
        return;
    }
    e.drag_text = .{};
    textedit.pointerSelect(c, e, text, at, true);
}

/// Advances, cancels, or commits an active text selection drag-and-drop.
/// Returns true if an armed/active drag handled this frame's pointer stream.
pub fn updateDrag(c: *Context, buffer: *tf.TextBuffer, e: *EditState, at: usize, result: *tf.Result) bool {
    if (c.input.pointer_cancelled) {
        e.drag_text = .{};
        e.selecting = false;
        return false;
    }
    if (!e.drag_text.pending and !e.drag_text.dragging) return false;

    if (c.input.down) {
        if (e.drag_text.pending) {
            if (@abs(c.input.mouse.x - e.drag_text.origin.x) >= 4 or @abs(c.input.mouse.y - e.drag_text.origin.y) >= 4) {
                e.drag_text.pending = false;
                e.drag_text.dragging = true;
            }
        }
        if (e.drag_text.dragging) {
            e.drag_text.drop_at = at;
            c.cursor_hand = true;
            c.cursor_text = false;
        }
        return true;
    }

    if (e.drag_text.pending) {
        const drop_at = @min(e.drag_text.drop_at, buffer.text().len);
        e.anchor = drop_at;
        e.caret = drop_at;
        e.marked = null;
        e.drag_text = .{};
        return true;
    }

    const s = buffer.text();
    const lo = @min(e.caret, e.anchor);
    const hi = @max(e.caret, e.anchor);
    const drop_at = @min(e.drag_text.drop_at, s.len);
    e.drag_text = .{};
    if (hi <= lo or (drop_at >= lo and drop_at <= hi)) return true;

    const slice = c.alloc().dupe(u8, s[lo..hi]) catch return true;
    e.undo.group = false;
    e.marked = null;
    if (c.input.alt) {
        const n = buffer.insert(drop_at, slice);
        e.anchor = drop_at;
        e.caret = drop_at + n;
        result.changed = n > 0;
        return true;
    }
    buffer.remove(lo, hi);
    const dst = if (drop_at > hi) drop_at - slice.len else drop_at;
    const n = buffer.insert(dst, slice);
    e.anchor = dst;
    e.caret = dst + n;
    result.changed = true;
    return true;
}

pub fn cancel(e: *EditState) void {
    e.drag_text = .{};
}
