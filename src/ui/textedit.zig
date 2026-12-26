//! Shared text-editing helpers for `textField` and `textArea`: word and
//! line selection by click count and drag granularity, `.system` undo/redo
//! shortcuts, and caret blink timing.
const std = @import("std");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;
const EditState = ctx_mod.EditState;
const tf = @import("textfield.zig");
const keymap = @import("keymap.zig");
const utf8 = @import("utf8.zig");

pub const Granularity = enum { char, word, line };
pub const UndoOp = enum { none, undo, redo };

pub const prevWord = @import("text_selection.zig").previousWord;
pub const nextWord = @import("text_selection.zig").nextWord;

pub fn lineStart(s: []const u8, i: usize) usize {
    var j = @min(i, s.len);
    while (j > 0 and s[j - 1] != '\n') j -= 1;
    return j;
}

pub fn lineEnd(s: []const u8, i: usize) usize {
    var j = @min(i, s.len);
    while (j < s.len and s[j] != '\n') j += 1;
    return j;
}

/// Start of the current paragraph, or of the preceding paragraph when already at a paragraph start.
pub fn paragraphBackward(s: []const u8, pos: usize) usize {
    const start = lineStart(s, pos);
    if (start < pos or pos == 0) return start;
    return lineStart(s, pos - 1);
}

/// End of the current paragraph, or of the following paragraph when already at a paragraph end.
pub fn paragraphForward(s: []const u8, pos: usize) usize {
    const end = lineEnd(s, pos);
    if (end > pos or pos >= s.len) return end;
    return lineEnd(s, pos + 1);
}

/// Use the clicked glyph for a word gesture, the nearest caret otherwise.
pub fn pointerIndex(c: *Context, s: []const u8, style: @import("types.zig").TextStyle, x: f32, word: bool) usize {
    if (!word) return c.text.indexAt(s, style, x);
    const layout = c.text.layout(s, style);
    return @import("text_selection.zig").glyphClusterAt(layout.glyphs, layout.width, x);
}

pub fn pointerSelect(c: *Context, e: *EditState, s: []const u8, at: usize, multiline: bool) void {
    e.undo.group = false;
    c.caret_moved_at = c.time;
    if (c.input.click_count >= 3) {
        c.select_granularity = .line;
        const lo: usize = if (multiline) lineStart(s, at) else 0;
        const hi: usize = if (multiline) lineEnd(s, at) else s.len;
        e.anchor = lo;
        e.caret = hi;
        c.select_origin = .{ lo, hi };
    } else if (c.input.click_count == 2) {
        c.select_granularity = .word;
        const lo, const hi = @import("text_selection.zig").wordRange(s, at);
        e.anchor = lo;
        e.caret = hi;
        c.select_origin = .{ lo, hi };
    } else {
        c.select_granularity = .char;
        e.caret = at;
        if (!c.input.shift) e.anchor = at;
        c.select_origin = .{ e.anchor, e.anchor };
    }
    e.marked = null;
    c.selection.blocked = true;
    e.selecting = true;
}

pub fn pointerDrag(c: *Context, e: *EditState, s: []const u8, at: usize, multiline: bool) void {
    const orig0 = @min(c.select_origin[0], s.len);
    const orig1 = @min(c.select_origin[1], s.len);
    switch (c.select_granularity) {
        .char => e.caret = at,
        .word => if (at >= orig0) {
            e.anchor = orig0;
            e.caret = @max(orig1, @import("text_selection.zig").wordRange(s, at)[1]);
        } else {
            e.anchor = orig1;
            e.caret = @import("text_selection.zig").wordRange(s, at)[0];
        },
        .line => if (!multiline) {
            e.anchor = 0;
            e.caret = s.len;
        } else if (at >= orig0) {
            e.anchor = orig0;
            e.caret = @max(orig1, lineEnd(s, at));
        } else {
            e.anchor = orig1;
            e.caret = lineStart(s, at);
        },
    }
    c.caret_moved_at = c.time;
}

pub fn handleUndoShortcuts(c: *Context, b: *tf.TextBuffer, e: *EditState, r: *tf.Result) bool {
    if (c.undo_op != .none) {
        const redo = c.undo_op == .redo;
        c.undo_op = .none;
        keymap.undoStep(b, e, r, redo);
        c.changed = true;
        return true;
    }
    if (c.shortcut(.{ .key = 'z', .cmd = true, .shift = true }) or c.shortcut(.{ .key = 'y', .cmd = true })) {
        keymap.undoStep(b, e, r, true);
        return true;
    }
    if (c.shortcut(.{ .key = 'z', .cmd = true })) {
        keymap.undoStep(b, e, r, false);
        return true;
    }
    return false;
}

/// One filtered edit. Keep short results on the stack, even for an IME
/// commit. Build the entire result before touching the live buffer.
pub const Filtered = struct {
    scratch: [1024]u8 = undefined,
    spill: std.ArrayList(u8) = .empty,

    pub fn deinit(out: *Filtered) void {
        out.spill.deinit(std.heap.c_allocator);
    }

    /// Map each scalar once. Selection offsets are relative to the input
    /// (then output) so dropping or widening a scalar moves both ends.
    pub inline fn map(out: *Filtered, filter: *const fn (u21) ?u21, input: []const u8, selection: ?*[2]usize) ![]const u8 {
        var it = (try std.unicode.Utf8View.init(input)).iterator();
        var ends = [2]usize{ 0, 0 };
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
            const kept = filter(cp) orelse continue;
            var bytes: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(kept, &bytes) catch continue;
            if (n + len <= out.scratch.len) {
                @memcpy(out.scratch[n..][0..len], bytes[0..len]);
            } else {
                if (out.spill.items.len == 0) try out.spill.appendSlice(std.heap.c_allocator, out.scratch[0..n]);
                try out.spill.appendSlice(std.heap.c_allocator, bytes[0..len]);
            }
            n += len;
            if (selection) |sel| {
                if (it.i <= sel[0]) ends[0] = n;
                if (it.i <= sel[1]) ends[1] = n;
            }
        }
        if (selection) |sel| sel.* = ends;
        return if (n <= out.scratch.len) out.scratch[0..n] else out.spill.items;
    }
};

/// Commit the draft in place, preserving the IME's selection.
pub fn unmark(b: *tf.TextBuffer, e: *EditState, opts: tf.Options, r: *tf.Result) void {
    const mark = e.marked orelse return;
    const range: @import("text_services.zig").ByteRange = .{ .start = mark[0], .end = mark[1] };
    if (opts.filter == null or !range.validIn(b.text())) {
        e.marked = null;
        return;
    }
    const draft = b.text()[range.start..range.end];
    var selection = [2]usize{ e.anchor -| range.start, e.caret -| range.start };
    var mapped: Filtered = .{};
    defer mapped.deinit();
    const text = mapped.map(opts.filter.?, draft, &selection) catch return;
    if (!std.mem.eql(u8, draft, text)) {
        if (b.replace(range.start, range.end, text) != text.len) return;
        r.changed = true;
    }
    e.anchor = range.start + selection[0];
    e.caret = range.start + selection[1];
    e.marked = null;
}

pub fn commitUndo(c: *Context, b: *tf.TextBuffer, e: *EditState, r: *const tf.Result, took_text: bool, took_key: bool) void {
    if (c.paste_op) e.undo.group = false;
    const ops = c.input.opsFor(c.focus);
    var typing = !c.paste_op and !took_text and !took_key and c.input.key == null and (c.input.chars.len > 0 or ops.len > 0);
    // An input method's composition is typing too: each update of the
    // marked text joins the run, so undo after 日本 does not bring back
    // the kana it was composed from (NSTextView: one step).
    for (ops) |op| typing = typing and (op == .insert or op == .set_marked or op == .unmark);
    e.undo.commit(c.gpa, b.text(), e.caret, r.changed, typing);
}

pub fn updateCaretBlink(c: *Context, was_focused: bool, changed: bool, moved: bool) void {
    if (!was_focused or changed or moved or c.input.pressed) c.caret_moved_at = c.time;
}

pub fn caretShown(c: *Context, e: *EditState, focused: bool, edited: bool, solid: bool) bool {
    const f = e.blink.step(c.time, focused and c.input.window_active and c.window_focused, e.caret != e.anchor, solid or e.marked != null, edited);
    if (f.next) |wait| c.frameIn(wait);
    return f.visible;
}

pub fn caretVisible(c: *Context) bool {
    const e = c.edits.getPtr(c.focus) orelse return false;
    return caretShown(c, e, true, c.caret_moved_at == c.time, false);
}

pub fn rehome(c: *Context, buffer: *tf.TextBuffer, id: u64) void {
    if (buffer.last_id != 0 and buffer.last_id != id and c.focus == buffer.last_id) {
        c.focus = id;
        if (c.edits.fetchRemove(buffer.last_id)) |kv| {
            const replaced = c.edits.fetchPut(c.gpa, id, kv.value) catch kv;
            if (replaced) |value| {
                var history = value.value.undo;
                history.deinit(c.gpa);
            }
        }
    }
    buffer.last_id = id;
}

pub fn editState(c: *Context, id: u64, buffer: *tf.TextBuffer) ?*EditState {
    const text = buffer.text();
    const len = text.len;
    const entry = c.edits.getOrPut(c.gpa, id) catch return null;
    if (!entry.found_existing) entry.value_ptr.* = .{ .caret = len, .anchor = len };
    const e = entry.value_ptr;
    if (c.focus != id or !c.input.window_active or !c.window_focused or e.caret != e.anchor) e.blink = .{};
    if (buffer.want_caret) |at| {
        e.caret = at;
        e.anchor = at;
        e.marked = null;
        buffer.want_caret = null;
    }
    if (buffer.want_selection) |sel| {
        e.anchor = sel[0];
        e.caret = sel[1];
        e.marked = null;
        buffer.want_selection = null;
    }
    e.caret = utf8.floorBoundary(text, e.caret);
    e.anchor = utf8.floorBoundary(text, e.anchor);
    return e;
}

pub fn focusSelect(c: *Context, e: *EditState, on_focus: bool, len: usize) void {
    if ((on_focus and !e.had_focus) or c.focus_select_all) {
        e.anchor = 0;
        e.caret = len;
        e.selecting = false;
        c.focus_select_all = false;
    }
    e.had_focus = true;
}
