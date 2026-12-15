//! A text field, edited through AppKit's text input: typing, accents and
//! input methods (composition shown underlined), the system's key bindings,
//! selection with the keyboard and the mouse, the clipboard. One line that
//! scrolls sideways to keep the caret in view, or (`multiline`) lines that
//! wrap and grow, then scroll (textfield_lines.zig).
const std = @import("std");
const keymap = @import("keymap.zig");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const ctx_mod = @import("context.zig");
const lines_mod = @import("textfield_lines.zig");
const keys = @import("textfield_keys.zig");
/// The command a key with its modifiers means (`textfield_keys.zig`).
pub const commandOf = keys.commandOf;
pub const Caret = lines_mod.Caret;
const Context = ctx_mod.Context;
const EditState = ctx_mod.EditState;

/// The text a field edits, kept by the app. Its bytes are on the C heap,
/// as long as they grow: `deinit` frees them.
pub const TextBuffer = struct {
    buf: std.ArrayList(u8) = .empty,
    /// UTF-8 byte offset for the next frame, clamped to a scalar boundary.
    want_caret: ?usize = null,
    /// The next selection (anchor, caret), both byte offsets as in `want_caret`.
    want_selection: ?[2]usize = null,
    /// The box id this buffer was last built under, so focus, caret and undo
    /// survive when a parent container is added or removed around the field.
    last_id: u64 = 0,
    /// Asked to take the keyboard (`focus`): its field does, next frame.
    want_focus: bool = false,
    const gpa = std.heap.c_allocator;

    pub fn deinit(b: *TextBuffer) void {
        b.buf.deinit(gpa);
        b.* = .{};
    }

    /// Gives its field the keyboard, as clicking into it would: ⌘L to the
    /// composer, a new tab's prompt.
    pub fn focus(b: *TextBuffer) void {
        b.want_focus = true;
    }

    pub fn text(b: *const TextBuffer) []const u8 {
        return b.buf.items;
    }

    /// Replaces the text; the caret goes to its end.
    pub fn set(b: *TextBuffer, s: []const u8) void {
        const items = b.buf.items;
        // A part of its own text (trimmed): moved to the front, in place.
        if (s.len > 0 and @intFromPtr(s.ptr) >= @intFromPtr(items.ptr) and @intFromPtr(s.ptr) < @intFromPtr(items.ptr) + items.len) {
            std.mem.copyForwards(u8, items[0..s.len], s);
            b.buf.shrinkRetainingCapacity(s.len);
        } else _ = b.replace(0, items.len, s);
        b.want_caret = b.buf.items.len;
    }

    pub fn clear(b: *TextBuffer) void {
        b.buf.clearRetainingCapacity();
        b.want_caret = 0;
    }

    /// Inserts `s` at byte `at`; returns how many bytes went in.
    pub fn insert(b: *TextBuffer, at: usize, s: []const u8) usize {
        return b.replace(at, at, s);
    }

    pub fn remove(b: *TextBuffer, from: usize, to: usize) void {
        _ = b.replace(from, to, "");
    }

    /// Replaces bytes [from, to) with `s`; returns the bytes inserted:
    /// all of them, or none (and nothing changes) when memory runs out.
    pub fn replace(b: *TextBuffer, from: usize, to: usize, s: []const u8) usize {
        b.buf.replaceRange(gpa, from, to - from, s) catch return 0;
        return s.len;
    }
};

const graphemeRange = @import("text_selection.zig").graphemeRange;
const backspaceStart = @import("text_selection.zig").backspaceStart;

pub fn prevBoundary(s: []const u8, i: usize) usize {
    const at = @min(s.len, i);
    return if (at == 0) 0 else graphemeRange(s, at - 1)[0];
}

pub fn nextBoundary(s: []const u8, i: usize) usize {
    return graphemeRange(s, i)[1];
}

const textedit = @import("textedit.zig");
const prevWord = textedit.prevWord;
const nextWord = textedit.nextWord;

pub const Options = struct {
    placeholder: []const u8 = "",
    width: types.Length = .{ .px = 240 },
    size: f32 = 14,
    weight: types.Weight = .regular,
    mono: bool = false,
    /// Shows bullets instead of the text, and keeps it off the clipboard.
    password: bool = false,
    /// Text that would follow what is typed, drawn faintly after it, as a
    /// shell's autosuggestion: → (or End) at the end of the text takes it.
    suggestion: []const u8 = "",
    /// No box of its own (border, fill, focus ring): for a field inside a
    /// larger frame, as a chat composer.
    bare: bool = false,
    /// The editing keys: the system's, Emacs's or Vim's (keymap.zig).
    keys: keymap.Keymap = .system,
    /// The selection's fill (the accent at .28 when null) and the caret's
    /// color (the accent).
    selection_color: ?types.Color = null,
    caret_color: ?types.Color = null,
    /// The caret's shape; the default is a 1.5-point hairline.
    caret: Caret = .{},
    /// The typed text's color (the theme's text when null).
    color: ?types.Color = null,
    /// Gaining the focus selects all the text, as an address field.
    select_all_on_focus: bool = false,
    /// Wraps, and grows to `max_lines` before it scrolls; Shift-Return
    /// (or Option-Return) starts a new line, Return still submits.
    multiline: bool = false,
    max_lines: u16 = 8,
    /// Its lines' height in points (`TextStyle.line_height`); 0 is the font's.
    line_height: f32 = 0,
    /// The placeholder's color; the theme's muted text if null.
    placeholder_color: ?types.Color = null,
    /// What typed, pasted or composed-and-committed text keeps: each code
    /// point mapped (a full-width digit to ASCII) or dropped (null), before
    /// it reaches the text or the undo history. A key it drops entirely
    /// leaves the selection alone; a dropped composition is still taken
    /// out. A timecode field's digits, a number field's.
    filter: ?*const fn (cp: u21) ?u21 = null,
};

/// `t` through `filter`, into `out` (truncated to it).
pub fn filtered(filter: *const fn (u21) ?u21, t: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(t) catch return "").iterator();
    while (it.nextCodepoint()) |cp| {
        const kept = filter(cp) orelse continue;
        var enc: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(kept, &enc) catch continue;
        if (n + len > out.len) break;
        @memcpy(out[n .. n + len], enc[0..len]);
        n += len;
    }
    return out[0..n];
}

pub const Result = struct {
    changed: bool = false,
    /// Return was pressed.
    submitted: bool = false,
    focused: bool = false,
    /// The suggestion was taken into the text.
    accepted: bool = false,
    /// The caret's byte offset after this frame's edits.
    caret: usize = 0,
    /// Vim's normal mode is on, and visual mode in it (for a mode indicator).
    vim_normal: bool = false,
    vim_visual: bool = false,
    /// Vim's j and k in normal mode: -1 back through history, 1 forward.
    history: i8 = 0,
    /// The caret's line as drawn, of how many (one, unless multiline): an
    /// app's ↑ on the first or ↓ on the last goes to its history.
    line: usize = 0,
    lines: usize = 1,
};

/// Applies one text input operation to the buffer and its editing state.
pub fn apply(buffer: *TextBuffer, e: *EditState, op: ctx_mod.TextOp, opts: Options, clip: ctx_mod.Clipboard, result: *Result) void {
    const password = opts.password;
    const s = buffer.text();
    // → or End at the end of the text takes the suggestion.
    if (op == .command and (op.command == .move_right or op.command == .move_line_end) and opts.suggestion.len > 0 and
        e.caret == s.len and e.anchor == s.len and e.marked == null and !result.accepted)
    {
        const n = buffer.insert(s.len, opts.suggestion);
        e.caret = buffer.text().len;
        e.anchor = e.caret;
        result.changed = n > 0;
        result.accepted = n > 0;
        return;
    }
    const lo = @min(e.caret, e.anchor);
    const hi = @max(e.caret, e.anchor);
    // A line's start and end: the text's, or in a multiline field the
    // caret's line's (between newlines).
    const line_start = if (opts.multiline) keymap.lineStart(s, e.caret) else 0;
    const line_end = if (opts.multiline) keymap.lineEnd(s, e.caret) else s.len;
    switch (op) {
        .insert => |t_in| {
            var fbuf: [1024]u8 = undefined;
            const t = if (opts.filter) |f| filtered(f, t_in, &fbuf) else t_in;
            if (t.len == 0 and t_in.len > 0 and e.marked == null) return;
            const range = e.marked orelse .{ lo, hi };
            const n = buffer.replace(range[0], range[1], t);
            e.caret = range[0] + n;
            e.anchor = e.caret;
            e.marked = null;
            result.changed = true;
        },
        .set_marked => |m| {
            const range = e.marked orelse .{ lo, hi };
            const n = buffer.replace(range[0], range[1], m.text);
            e.marked = if (n == 0) null else .{ range[0], range[0] + n };
            const marked = buffer.text()[range[0]..][0..n];
            e.caret = range[0] + utf8.floorBoundary(marked, m.sel_start +| m.sel_len);
            e.anchor = range[0] + utf8.floorBoundary(marked, m.sel_start);
            result.changed = true;
        },
        .unmark => e.marked = null,
        .select => |r| {
            e.anchor = utf8.floorBoundary(s, r.anchor);
            e.caret = utf8.floorBoundary(s, r.caret);
            e.marked = null;
        },
        .replace_range => |rep| @import("text_services.zig").applyReplacement(buffer, e, rep, opts.filter, password, result),
        .command => |cmd| {
            const collapse = struct {
                fn to(st: *EditState, at: usize) void {
                    st.caret = at;
                    st.anchor = at;
                }
            }.to;
            switch (cmd) {
                .delete_word_backward, .delete_word_forward => {
                    const lower = graphemeRange(s, lo)[0];
                    const upper_cluster = graphemeRange(s, hi);
                    const upper = if (hi == upper_cluster[0]) hi else upper_cluster[1];
                    const range = if (hi > lo)
                        [2]usize{ lower, upper }
                    else if (cmd == .delete_word_backward)
                        [2]usize{ prevWord(s, upper), upper }
                    else
                        [2]usize{ lower, nextWord(s, lower) };
                    if (range[0] == range[1]) return;
                    buffer.remove(range[0], range[1]);
                    collapse(e, range[0]);
                    result.changed = true;
                },
                .delete_backward, .delete_to_line_start => {
                    if (hi > lo) {
                        buffer.remove(lo, hi);
                        collapse(e, lo);
                    } else if (e.caret > 0) {
                        const from = switch (cmd) {
                            .delete_to_line_start => if (line_start == e.caret) e.caret - 1 else line_start,
                            else => backspaceStart(s, e.caret),
                        };
                        buffer.remove(from, e.caret);
                        collapse(e, from);
                    } else return;
                    result.changed = true;
                },
                .delete_to_paragraph_start => {
                    if (hi > lo) {
                        buffer.remove(lo, hi);
                        collapse(e, lo);
                    } else {
                        const start = keymap.lineStart(s, e.caret);
                        if (start < e.caret) {
                            buffer.remove(start, e.caret);
                            collapse(e, start);
                        } else return;
                    }
                    result.changed = true;
                },
                .delete_to_line_end, .delete_to_paragraph_end => {
                    if (hi > lo) {
                        buffer.remove(lo, hi);
                        collapse(e, lo);
                    } else if (e.caret < s.len) {
                        const end = if (cmd == .delete_to_paragraph_end) keymap.lineEnd(s, e.caret) else line_end;
                        const to = if (end == e.caret) e.caret + 1 else end;
                        buffer.remove(e.caret, to);
                    } else return;
                    result.changed = true;
                },
                .delete_forward => {
                    if (hi > lo) {
                        buffer.remove(lo, hi);
                        collapse(e, lo);
                    } else if (e.caret < s.len) {
                        // From the caret to the end of its cluster.
                        buffer.remove(e.caret, graphemeRange(s, e.caret)[1]);
                        collapse(e, e.caret);
                    } else return;
                    result.changed = true;
                },
                .move_left => collapse(e, if (hi > lo) lo else prevBoundary(s, e.caret)),
                .move_right => collapse(e, if (hi > lo) hi else nextBoundary(s, e.caret)),
                .move_word_left => collapse(e, prevWord(s, e.caret)),
                .move_word_right => collapse(e, nextWord(s, e.caret)),
                .move_line_start => collapse(e, line_start),
                .move_line_end => collapse(e, line_end),
                // A multiline field moves between lines itself (textField).
                .move_up => collapse(e, 0),
                .move_down => collapse(e, s.len),
                .select_up => e.caret = 0,
                .select_down => e.caret = s.len,
                .select_left => e.caret = prevBoundary(s, e.caret),
                .select_right => e.caret = nextBoundary(s, e.caret),
                .select_word_left => e.caret = prevWord(s, e.caret),
                .select_word_right => e.caret = nextWord(s, e.caret),
                .select_line_start => e.caret = line_start,
                .select_line_end => e.caret = line_end,
                .move_paragraph_start => collapse(e, keymap.lineStart(s, lo)),
                .move_paragraph_end => collapse(e, keymap.lineEnd(s, hi)),
                .move_paragraph_backward => collapse(e, if (hi > lo) keymap.lineStart(s, lo) else textedit.paragraphBackward(s, e.caret)),
                .move_paragraph_forward => collapse(e, if (hi > lo) keymap.lineEnd(s, hi) else textedit.paragraphForward(s, e.caret)),
                .select_paragraph_start => e.caret = keymap.lineStart(s, e.caret),
                .select_paragraph_end => e.caret = keymap.lineEnd(s, e.caret),
                .select_paragraph_backward => e.caret = textedit.paragraphBackward(s, e.caret),
                .select_paragraph_forward => e.caret = textedit.paragraphForward(s, e.caret),
                .move_doc_start => collapse(e, 0),
                .move_doc_end => collapse(e, s.len),
                .select_doc_start => e.caret = 0,
                .select_doc_end => e.caret = s.len,
                .select_all => {
                    e.anchor = 0;
                    e.caret = s.len;
                },
                .insert_newline => result.submitted = true,
                .insert_line_break => if (opts.multiline) {
                    const n = buffer.replace(lo, hi, "\n");
                    collapse(e, lo + n);
                    result.changed = n > 0;
                } else {
                    result.submitted = true;
                },
                .insert_tab, .insert_backtab, .cancel => {},
                .copy, .cut => {
                    if (hi == lo or password) return;
                    clip.write(clip.ctx, s[lo..hi]);
                    if (cmd == .cut) {
                        buffer.remove(lo, hi);
                        collapse(e, lo);
                        result.changed = true;
                    }
                },
            }
        },
    }
}

const bullets = "••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••";

pub fn textField(c: *Context, buffer: *TextBuffer, opts: Options) Result {
    const th = c.theme;
    const style: types.TextStyle = .{ .size = opts.size, .weight = opts.weight, .line_height = opts.line_height, .mono = opts.mono };
    const pad_x: f32 = if (opts.bare) 0 else 10;
    const pad_y: f32 = if (opts.bare) 2 else 7;
    const multi = opts.multiline and !opts.password;
    const i = c.open(.{
        .direction = if (multi) .column else .row,
        .width = opts.width,
        .padding = .xy(pad_x, pad_y),
        // A bare field sits in its app's frame: with no box of its own, a
        // rounded clip would only cut the caret at its first and last line.
        .radius = if (opts.bare) 0 else 8,
        .background = if (opts.bare) null else th.surface,
        .border = if (opts.bare) null else th.border,
        .align_items = if (multi) .start else .center,
        .clip = true,
    }, null);
    defer c.end();
    rehome(c, buffer, c.node(i).id);
    var it = c.interact(i, .{ .focusable = true, .text = true });
    // A password is drawn as bullets; a screen reader isn't told it either.
    const a11y_index = c.a11y_items.items.len;
    c.addA11y(i, .text_field, opts.placeholder, if (opts.password) "" else buffer.text(), it.focused, true);
    if (c.a11y_items.items.len > a11y_index) c.a11y_items.items[a11y_index].password = opts.password;
    if (buffer.want_focus) {
        buffer.want_focus = false;
        c.focus = it.id;
        it.focused = true;
        c.changed = true;
    }
    if (it.hovered) {
        c.cursor_hand = false;
        c.cursor_text = true;
    }
    const n = c.node(i);
    n.layout_dependent = multi and buffer.text().len > 0;
    if (!opts.bare) {
        const focus_t = c.animate(it.id, 0, if (it.focused) 1 else 0, 20);
        n.style.border = th.border.mix(th.accent, focus_t);
        n.style.border_width = 1 + focus_t;
        if (focus_t > 0.01) n.style.shadow = .{ .color = th.accent.alpha(0.25 * focus_t), .blur = 6, .y = 0 };
    }
    var result: Result = .{ .focused = it.focused };
    const requested = buffer.want_caret != null or buffer.want_selection != null;
    const e = editState(c, it.id, buffer) orelse return result;
    const wrap_w: f32 = if (it.rect) |r| @max(1, r.w - 2 * pad_x) else 1e6;
    const lh_ = c.text.lineHeight(style);
    if (multi) if (c.scroll.get(it.id)) |v| {
        e.scroll_y = v;
    };
    const caret_before = .{ e.caret, e.anchor, buffer.text().len };

    // What is drawn: bullets for passwords, one per character.
    const shownOf = struct {
        fn f(s: []const u8, password: bool, buf: []const u8) []const u8 {
            if (!password) return s;
            const count = std.unicode.utf8CountCodepoints(s) catch s.len;
            return buf[0..@min(count * 3, buf.len)];
        }
    }.f;
    const shownIndex = lines_mod.shownIndex;

    if (it.right_clicked) c.text_menu = true;
    if (it.focused) {
        const prev_caret = e.caret;
        const was_focused = e.had_focus;
        if (it.rect) |r| {
            const local_x = c.input.mouse.x - r.x - pad_x + if (multi) 0 else e.scroll_x;
            const local_y = c.input.mouse.y - r.y - pad_y + e.scroll_y;
            const pressed = c.input.pressed and c.input.button == .left and !c.input.ctrl and it.hovered;
            if (pressed or (e.selecting and c.input.down)) {
                const word = if (pressed) c.input.click_count == 2 else c.select_granularity == .word;
                const at = if (multi)
                    lines_mod.indexAtPoint(c, buffer.text(), style, lines_mod.layout(c, buffer.text(), style, wrap_w), local_x, local_y, lh_, word)
                else blk: {
                    const idx = textedit.pointerIndex(c, shownOf(buffer.text(), opts.password, bullets), style, local_x, word);
                    break :blk if (opts.password) lines_mod.byteOfCodepoint(buffer.text(), idx / 3) else idx;
                };
                if (pressed) textedit.pointerSelect(c, e, buffer.text(), at, multi) else textedit.pointerDrag(c, e, buffer.text(), at, multi);
            }
            if (!c.input.down) e.selecting = false;
        }
        focusSelect(c, e, opts.select_all_on_focus, buffer.text().len);
        e.undo.begin(c.gpa, buffer.text(), e.caret);
        var took: keymap.Took = if (opts.keys != .system) keymap.handle(c, buffer, e, opts, &result) else .{};
        if (!took.key and textedit.handleUndoShortcuts(c, buffer, e, &result)) took.key = true;
        for (c.input.opsFor(it.id)) |op_in| {
            if (took.text and op_in == .insert) continue;
            var op = op_in;
            if (multi and op == .command) switch (op.command) {
                // Shift-Return: a new line; ↑ and ↓ between the lines.
                .insert_newline => if (c.input.shift) {
                    op = .{ .command = .insert_line_break };
                },
                .move_up, .move_down, .select_up, .select_down => {
                    const cmd = op.command;
                    const at = lines_mod.vertical(c, buffer.text(), style, lines_mod.layout(c, buffer.text(), style, wrap_w), e.caret, if (cmd == .move_up or cmd == .select_up) -1 else 1);
                    e.caret = at;
                    if (cmd == .move_up or cmd == .move_down) e.anchor = at;
                    e.marked = null;
                    continue;
                },
                else => {},
            };
            if (op == .command and op.command == .cancel) c.focus = 0;
            if (op == .command and (op.command == .insert_tab or op.command == .insert_backtab)) {
                c.focusCycle(c.input.shift or op.command == .insert_backtab);
                continue;
            }
            // Copy with a selection here is the field's; else the page's.
            if (op == .command and (op.command == .copy or op.command == .cut) and e.caret != e.anchor) c.copy_done = true;
            apply(buffer, e, op, opts, c.clipboard, &result);
        }
        // Without an input method (tests, synthetic input): keys and chars,
        // a word at a time with Control (`textfield_keys.zig`).
        keys.handle(c, .{
            .buffer = buffer,
            .edit = e,
            .opts = opts,
            .result = &result,
            .multi = multi,
            .style = style,
            .wrap_w = wrap_w,
            .text_taken = took.text,
            .key_taken = took.key,
        });
        textedit.commitUndo(c, buffer, e, &result, took.text, took.key);
        textedit.updateCaretBlink(c, was_focused, result.changed, e.caret != prev_caret);
        if (result.changed or result.submitted) c.changed = true;
        // Escape gave the focus up during this build.
        if (c.focus != it.id) {
            c.changed = true;
            e.marked = null;
        }
    } else {
        e.marked = null;
        e.selecting = false;
        e.had_focus = false;
    }

    const focused = it.focused and c.focus == it.id;
    result.focused = focused;
    result.caret = e.caret;
    result.vim_normal = opts.keys == .vim and e.keys.vim_normal;
    result.vim_visual = result.vim_normal and e.keys.vim_visual;
    const edited = requested or result.changed or e.caret != caret_before[0] or e.anchor != caret_before[1] or c.input.pressed;
    const caret_shown = textedit.caretShown(c, e, focused, edited, result.vim_normal);
    // Copy before the app can move the buffer or the input method asks.
    const s = c.alloc().dupe(u8, buffer.text()) catch buffer.text();
    if (multi) {
        const lines = lines_mod.layout(c, s, style, wrap_w);
        const rows: f32 = @floatFromInt(@max(1, @min(lines.len, opts.max_lines)));
        const view_h = rows * lh_;
        c.node(i).style.height = .{ .px = view_h + 2 * pad_y };
        // Past its most lines it scrolls: the wheel's, and a scrollbar.
        c.node(i).style.scroll = lines.len > opts.max_lines;
        const follow = result.changed or e.caret != caret_before[0] or e.anchor != caret_before[1] or s.len != caret_before[2];
        const d = lines_mod.draw(c, it.id, s, e, style, lines, view_h, focused, follow, result.vim_normal, caret_shown, opts.placeholder, opts.placeholder_color orelse th.muted, opts.suggestion, opts.caret, opts.caret_color orelse th.accent);
        c.scroll.put(c.gpa, it.id, e.scroll_y) catch {};
        result.line = d.line;
        result.lines = d.lines;
        if (focused) {
            c.focused_multiline = true;
            const r = it.rect orelse types.Rect{};
            c.focused_text = .{
                .id = it.id,
                .text = s,
                .caret = e.caret,
                .anchor = e.anchor,
                .marked = e.marked,
                .caret_rect = .{ .x = r.x + pad_x + d.caret.x, .y = r.y + pad_y + d.caret.y, .w = opts.caret.width, .h = lh_ },
                .ends = if (e.caret != e.anchor) lines_mod.ends(c, s, style, lines, @min(e.caret, e.anchor), @max(e.caret, e.anchor), r.x + pad_x, r.y + pad_y - e.scroll_y, lh_) else null,
                .style = lines_mod.drawn(style, opts.color orelse th.text),
                .lines = .{ .lines = lines, .origin = .{ .x = r.x + pad_x, .y = r.y + pad_y - e.scroll_y }, .line_height = lh_, .caret_line = d.line },
            };
        }
        return result;
    }
    const shown = shownOf(s, opts.password, bullets);
    const lh = c.text.lineHeight(style);
    const caret_x = c.text.caretX(shown, style, shownIndex(s, opts.password, e.caret));
    // Keep the caret in view.
    const view_w = if (it.rect) |r| @max(0, r.w - 2 * pad_x) else 0;
    if (focused and view_w > 0) {
        if (caret_x - e.scroll_x > view_w - 2) e.scroll_x = caret_x - view_w + 2;
        if (caret_x - e.scroll_x < 0) e.scroll_x = caret_x;
    }
    e.scroll_x = @max(0, @min(e.scroll_x, @max(0, c.text.width(shown, style) - view_w + 2)));

    const lo = @min(e.caret, e.anchor);
    const hi = @max(e.caret, e.anchor);
    if (focused and hi > lo) {
        const x0 = c.text.caretX(shown, style, shownIndex(s, opts.password, lo));
        const x1 = c.text.caretX(shown, style, shownIndex(s, opts.password, hi));
        _ = c.leaf(.{ .absolute = true, .width = .{ .px = x1 - x0 }, .height = .{ .px = lh }, .radius = 2, .background = opts.selection_color orelse th.accent.alpha(0.28), .offset = .{ .x = x0 - e.scroll_x } }, .none, null);
    }
    if (s.len == 0) {
        _ = c.leaf(.{ .offset = .{ .x = -e.scroll_x } }, .{ .text = .{ .str = opts.placeholder, .style = style, .color = opts.placeholder_color orelse th.muted } }, null);
    } else {
        _ = c.leaf(.{ .offset = .{ .x = -e.scroll_x } }, .{ .text = .{ .str = shown, .style = style, .color = opts.color orelse th.text } }, null);
        if (opts.suggestion.len > 0 and !opts.password and focused and e.caret == s.len)
            _ = c.leaf(.{ .offset = .{ .x = -e.scroll_x } }, .{ .text = .{ .str = opts.suggestion, .style = style, .color = th.muted.alpha(0.8) } }, null);
    }
    if (focused) if (e.marked) |m| {
        const x0 = c.text.caretX(shown, style, shownIndex(s, opts.password, m[0]));
        const x1 = c.text.caretX(shown, style, shownIndex(s, opts.password, m[1]));
        _ = c.leaf(.{ .absolute = true, .width = .{ .px = x1 - x0 }, .height = .{ .px = 1.5 }, .background = opts.color orelse th.text, .offset = .{ .x = x0 - e.scroll_x, .y = lh - 1 } }, .none, null);
    };
    if (caret_shown) {
        // Vim's normal mode: a block over the character under the caret.
        const block = result.vim_normal;
        const w: f32 = if (!block) opts.caret.width else if (e.caret < s.len) @max(4, c.text.caretX(shown, style, shownIndex(s, opts.password, @min(s.len, e.caret + 1))) - caret_x) else c.text.width("m", style);
        const inset: f32 = if (block) 0 else opts.caret.inset;
        _ = c.leaf(.{ .absolute = true, .width = .{ .px = w }, .height = .{ .px = @max(1, lh - 2 * inset) }, .radius = if (block) 0 else opts.caret.radius, .background = if (block) th.accent.alpha(0.45) else opts.caret_color orelse th.accent, .offset = .{ .x = caret_x - e.scroll_x, .y = inset } }, .none, null);
    }
    if (focused) {
        c.focused_password = opts.password;
        c.focused_multiline = false;
        const r = it.rect orelse types.Rect{};
        // The clause the input method converts: the selection inside the
        // composition, else the composition's start.
        const clause: ?types.Rect = if (e.marked) |m| blk: {
            const at = std.math.clamp(@min(e.caret, e.anchor), m[0], m[1]);
            const x = c.text.caretX(shown, style, shownIndex(s, opts.password, if (e.caret == e.anchor) m[0] else at));
            break :blk .{ .x = r.x + pad_x + x - e.scroll_x, .y = r.y + (r.h - lh) / 2, .w = opts.caret.width, .h = lh };
        } else null;
        c.focused_text = .{
            .id = it.id,
            .text = s,
            .caret = e.caret,
            .anchor = e.anchor,
            .marked = e.marked,
            .caret_rect = .{ .x = r.x + pad_x + caret_x - e.scroll_x, .y = r.y + (r.h - lh) / 2, .w = opts.caret.width, .h = lh },
            .clause_rect = clause,
            .style = lines_mod.drawn(style, opts.color orelse th.text),
            .lines = if (opts.password) null else lines_mod.single(c, s, .{ .x = r.x + pad_x - e.scroll_x, .y = r.y + (r.h - lh) / 2 }, lh),
            // As `access_range` measures the published line.
            .ends = if (hi > lo) lines_mod.ends(c, shown, style, &.{.{ .start = 0, .end = shown.len, .stop = shown.len }}, shownIndex(s, opts.password, lo), shownIndex(s, opts.password, hi), r.x + pad_x - e.scroll_x, r.y + (r.h - lh) / 2, lh) else null,
        };
    }
    return result;
}

pub const rehome = textedit.rehome;
pub const editState = textedit.editState;
pub const focusSelect = textedit.focusSelect;
