//! A custom editor that draws a long document publishes it for screen
//! readers: paragraphs with stable ids, a selection that may span them,
//! and traversal by character, word, line and paragraph.
//!
//! Identifiers are stable across edits (inserting a paragraph above does
//! not renumber the rest). Document order is the slice order.
const std = @import("std");
const types = @import("types.zig");
const utf8 = @import("utf8.zig");
const text_services = @import("text_services.zig");
const textedit = @import("textedit.zig");
const text_selection = @import("text_selection.zig");
const ctx_mod = @import("context.zig");
const Context = ctx_mod.Context;

pub const Paragraph = struct {
    id: u64,
    text: []const u8,
    rect: types.Rect = .{},
};

pub const Position = struct {
    paragraph: u64,
    offset: usize,

    pub fn eql(a: Position, b: Position) bool {
        return a.paragraph == b.paragraph and a.offset == b.offset;
    }
};

pub const Selection = struct {
    anchor: Position,
    caret: Position,
};

pub const Spec = struct {
    paragraphs: []const Paragraph,
    selection: Selection,
    services: text_services.Callbacks = .{},
};

pub const Document = struct {
    element_id: u64,
    paragraphs: []const Paragraph,
    selection: Selection,
    services: text_services.Callbacks = .{},
};

pub const Unit = enum { character, word, line, paragraph };

pub const Span = struct {
    id: u64,
    range: text_services.ByteRange,
};

/// Box `index` as a published document: every paragraph, its text copied
/// into the frame's memory. A password editor's is published empty, however
/// it says so and in whatever order (`seal`).
pub fn publish(c: *Context, index: u32, spec: Spec) void {
    if (index >= c.nodes.items.len) return;
    const id = c.nodes.items[index].id;
    // Known secret already: not even copied.
    if (isSecret(c, id, index, spec.services)) return append(c, redacted(id));
    const paras = c.alloc().alloc(Paragraph, spec.paragraphs.len) catch return;
    for (spec.paragraphs, paras) |src, *dst| {
        dst.* = .{
            .id = src.id,
            .text = c.alloc().dupe(u8, src.text) catch return,
            .rect = src.rect,
        };
    }
    var doc: Document = .{
        .element_id = id,
        .paragraphs = paras,
        .selection = spec.selection,
        .services = spec.services,
    };
    doc.selection = .{ .anchor = clamp(doc, spec.selection.anchor), .caret = clamp(doc, spec.selection.caret) };
    append(c, doc);
}

/// The frame's documents once its view is built (`Context.finish`), when
/// every box is described and the focused text is known: a password
/// editor's is emptied and its element marked, and an editor the view
/// described nowhere gets an element of its own. Before that, a later
/// `describe` could still name the box or call it a password.
pub fn seal(c: *Context) void {
    if (c.access.documents.len == 0) return;
    const docs = c.alloc().dupe(Document, c.access.documents) catch {
        c.access.documents = &.{};
        return;
    };
    for (docs) |*doc| {
        const id = doc.element_id;
        const index = nodeOf(c, id) orelse continue;
        const secret = isSecret(c, id, index, doc.services);
        if (secret) doc.* = redacted(id);
        if (!described(c, id)) c.addA11y(index, .text_field, "", "", false, true);
        if (secret) for (c.a11y_items.items) |*it| if (it.id == id) {
            it.password = true;
            it.value = "";
        };
    }
    c.access.documents = docs;
}

pub fn of(c: *const Context, element_id: u64) ?Document {
    var found: ?Document = null;
    for (c.access.documents) |d| {
        if (d.element_id == element_id) found = d;
    }
    return found;
}

pub fn indexOf(doc: Document, paragraph_id: u64) ?usize {
    for (doc.paragraphs, 0..) |p, i| if (p.id == paragraph_id) return i;
    return null;
}

pub fn paragraph(doc: Document, paragraph_id: u64) ?Paragraph {
    return if (indexOf(doc, paragraph_id)) |i| doc.paragraphs[i] else null;
}

/// Clamps `pos` onto a paragraph that exists and a UTF-8 scalar boundary.
pub fn clamp(doc: Document, pos: Position) Position {
    if (doc.paragraphs.len == 0) return .{ .paragraph = pos.paragraph, .offset = 0 };
    const p = paragraph(doc, pos.paragraph) orelse doc.paragraphs[doc.paragraphs.len - 1];
    return .{ .paragraph = p.id, .offset = utf8.floorBoundary(p.text, @min(pos.offset, p.text.len)) };
}

pub fn ordered(doc: Document, sel: Selection) struct { start: Position, end: Position } {
    const a = clamp(doc, sel.anchor);
    const b = clamp(doc, sel.caret);
    const ia = indexOf(doc, a.paragraph) orelse 0;
    const ib = indexOf(doc, b.paragraph) orelse 0;
    if (ia < ib or (ia == ib and a.offset <= b.offset)) return .{ .start = a, .end = b };
    return .{ .start = b, .end = a };
}

/// Writes the UTF-8 spans `sel` covers, in document order. Returns how many
/// were written: when that is `out.len`, there may be more.
pub fn spans(doc: Document, sel: Selection, out: []Span) usize {
    if (doc.paragraphs.len == 0 or out.len == 0) return 0;
    const o = ordered(doc, sel);
    const ia = indexOf(doc, o.start.paragraph) orelse return 0;
    const ib = indexOf(doc, o.end.paragraph) orelse return 0;
    var n: usize = 0;
    for (doc.paragraphs[ia .. ib + 1], ia..) |p, i| {
        if (n == out.len) break;
        const start: usize = if (i == ia) o.start.offset else 0;
        const end: usize = if (i == ib) o.end.offset else p.text.len;
        out[n] = .{ .id = p.id, .range = .{ .start = start, .end = @max(start, end) } };
        n += 1;
    }
    return n;
}

/// The range of `unit` that contains `pos`.
pub fn unitRange(doc: Document, pos: Position, unit: Unit) struct { start: Position, end: Position } {
    const at = clamp(doc, pos);
    const p = paragraph(doc, at.paragraph) orelse return .{ .start = at, .end = at };
    return switch (unit) {
        .character => blk: {
            if (at.offset >= p.text.len) break :blk .{ .start = at, .end = at };
            break :blk .{ .start = at, .end = .{ .paragraph = p.id, .offset = charEnd(p.text, at.offset) } };
        },
        .word => blk: {
            if (p.text.len == 0) break :blk .{ .start = at, .end = at };
            const r = text_selection.wordRange(p.text, at.offset);
            break :blk .{
                .start = .{ .paragraph = p.id, .offset = r[0] },
                .end = .{ .paragraph = p.id, .offset = r[1] },
            };
        },
        .line => .{
            .start = .{ .paragraph = p.id, .offset = textedit.lineStart(p.text, at.offset) },
            .end = .{ .paragraph = p.id, .offset = textedit.lineEnd(p.text, at.offset) },
        },
        .paragraph => .{
            .start = .{ .paragraph = p.id, .offset = 0 },
            .end = .{ .paragraph = p.id, .offset = p.text.len },
        },
    };
}

/// Moves `pos` by `delta` steps of `unit`. Stops at the document's ends.
pub fn move(doc: Document, pos: Position, unit: Unit, delta: i32) Position {
    var at = clamp(doc, pos);
    var n: i32 = delta;
    while (n != 0) {
        const next = if (n > 0) step(doc, at, unit, 1) else step(doc, at, unit, -1);
        if (Position.eql(next, at)) break;
        at = next;
        n += if (n > 0) @as(i32, -1) else 1;
    }
    return at;
}

/// Byte offsets in one paragraph become a caret-and-anchor selection.
/// `paragraph_id` 0 is the first paragraph. Null when the document is empty
/// or the id is unknown.
pub fn selectionIn(doc: Document, paragraph_id: u64, start: usize, end: usize) ?Selection {
    if (doc.paragraphs.len == 0) return null;
    const p = if (paragraph_id == 0) doc.paragraphs[0] else paragraph(doc, paragraph_id) orelse return null;
    const a = utf8.floorBoundary(p.text, @min(start, p.text.len));
    const b = utf8.floorBoundary(p.text, @min(end, p.text.len));
    return .{
        .anchor = .{ .paragraph = p.id, .offset = a },
        .caret = .{ .paragraph = p.id, .offset = b },
    };
}

/// A screen reader set the selection: stored as this frame's `a11y_select`.
pub fn requestSelect(c: *Context, element_id: u64, sel: Selection) void {
    c.input.a11y_select = .{
        .id = element_id,
        .anchor_paragraph = sel.anchor.paragraph,
        .anchor = sel.anchor.offset,
        .caret_paragraph = sel.caret.paragraph,
        .caret = sel.caret.offset,
    };
}

/// Applies a UTF-8 set-selection. `paragraph_id` 0 uses the focused field's
/// single buffer. A nonzero id is a published paragraph.
pub fn applySelect(c: *Context, element_id: u64, paragraph_id: u64, start: usize, end: usize) bool {
    if (paragraph_id == 0) {
        const focused = c.focused_text orelse return false;
        if (focused.id != element_id) return false;
        requestSelect(c, element_id, .{
            .anchor = .{ .paragraph = 0, .offset = utf8.floorBoundary(focused.text, @min(start, focused.text.len)) },
            .caret = .{ .paragraph = 0, .offset = utf8.floorBoundary(focused.text, @min(end, focused.text.len)) },
        });
        return true;
    }
    const doc = of(c, element_id) orelse return false;
    const sel = selectionIn(doc, paragraph_id, start, end) orelse return false;
    requestSelect(c, element_id, sel);
    return true;
}

fn step(doc: Document, pos: Position, unit: Unit, dir: i2) Position {
    const p = paragraph(doc, pos.paragraph) orelse return pos;
    const i = indexOf(doc, pos.paragraph) orelse return pos;
    return switch (unit) {
        .character => stepChar(doc, p, i, pos.offset, dir),
        .word => stepWord(doc, p, i, pos.offset, dir),
        .line => stepLine(doc, p, i, pos.offset, dir),
        .paragraph => stepParagraph(doc, i, dir),
    };
}

/// Where the character at `offset` ends: the text's end for one cut short.
fn charEnd(text: []const u8, offset: usize) usize {
    return @min(text.len, offset + utf8.seqLen(text[offset]));
}

fn stepChar(doc: Document, p: Paragraph, i: usize, offset: usize, dir: i2) Position {
    if (dir > 0) {
        if (offset < p.text.len) return .{ .paragraph = p.id, .offset = charEnd(p.text, offset) };
        if (i + 1 < doc.paragraphs.len) return .{ .paragraph = doc.paragraphs[i + 1].id, .offset = 0 };
        return .{ .paragraph = p.id, .offset = p.text.len };
    }
    if (offset > 0) return .{ .paragraph = p.id, .offset = utf8.floorBoundary(p.text, offset - 1) };
    if (i > 0) {
        const prev = doc.paragraphs[i - 1];
        return .{ .paragraph = prev.id, .offset = prev.text.len };
    }
    return .{ .paragraph = p.id, .offset = 0 };
}

fn stepWord(doc: Document, p: Paragraph, i: usize, offset: usize, dir: i2) Position {
    if (dir > 0) {
        const next = text_selection.nextWord(p.text, offset);
        if (next > offset) return .{ .paragraph = p.id, .offset = next };
        if (i + 1 < doc.paragraphs.len) return .{ .paragraph = doc.paragraphs[i + 1].id, .offset = 0 };
        return .{ .paragraph = p.id, .offset = p.text.len };
    }
    const prev = text_selection.previousWord(p.text, offset);
    if (prev < offset) return .{ .paragraph = p.id, .offset = prev };
    if (i > 0) {
        const before = doc.paragraphs[i - 1];
        return .{ .paragraph = before.id, .offset = text_selection.previousWord(before.text, before.text.len) };
    }
    return .{ .paragraph = p.id, .offset = 0 };
}

fn stepLine(doc: Document, p: Paragraph, i: usize, offset: usize, dir: i2) Position {
    if (dir > 0) {
        const end = textedit.lineEnd(p.text, offset);
        if (end < p.text.len) return .{ .paragraph = p.id, .offset = end + 1 };
        if (i + 1 < doc.paragraphs.len) return .{ .paragraph = doc.paragraphs[i + 1].id, .offset = 0 };
        return .{ .paragraph = p.id, .offset = p.text.len };
    }
    const start = textedit.lineStart(p.text, offset);
    if (start < offset) return .{ .paragraph = p.id, .offset = start };
    if (start > 0) return .{ .paragraph = p.id, .offset = textedit.lineStart(p.text, start - 1) };
    if (i > 0) {
        const prev = doc.paragraphs[i - 1];
        return .{ .paragraph = prev.id, .offset = textedit.lineStart(prev.text, prev.text.len) };
    }
    return .{ .paragraph = p.id, .offset = 0 };
}

fn stepParagraph(doc: Document, i: usize, dir: i2) Position {
    if (dir > 0) {
        if (i + 1 < doc.paragraphs.len) return .{ .paragraph = doc.paragraphs[i + 1].id, .offset = 0 };
        const last = doc.paragraphs[i];
        return .{ .paragraph = last.id, .offset = last.text.len };
    }
    if (i > 0) return .{ .paragraph = doc.paragraphs[i - 1].id, .offset = 0 };
    return .{ .paragraph = doc.paragraphs[0].id, .offset = 0 };
}

fn described(c: *const Context, id: u64) bool {
    for (c.a11y_items.items) |it| {
        if (it.id == id and !it.hidden) return true;
    }
    return false;
}

/// Whether box `index` holds a secret, by any of the ways a view says so:
/// the document's own capabilities, the focused text's, `focused_password`
/// while it has the keyboard, or a password element on it or around it.
fn isSecret(c: *const Context, id: u64, index: u32, services: text_services.Callbacks) bool {
    if (services.capabilities.password) return true;
    if (c.focused_text) |f| {
        if (f.id == id and text_services.isPassword(f, c.focused_password)) return true;
    } else if (c.focused_password and c.focus == id) return true;
    for (c.a11y_items.items) |it| if (it.password and within(c, index, it.node_index)) return true;
    return false;
}

/// Whether box `index` is box `outer` or inside it.
fn within(c: *const Context, index: u32, outer: u32) bool {
    var at = index;
    while (at != ctx_mod.none and at < c.nodes.items.len) : (at = c.nodes.items[at].parent) if (at == outer) return true;
    return false;
}

fn nodeOf(c: *const Context, id: u64) ?u32 {
    for (c.nodes.items, 0..) |n, i| if (n.id == id) return @intCast(i);
    return null;
}

/// A password editor's document: that it is there, and nothing of its text,
/// selection or geometry.
fn redacted(id: u64) Document {
    const start: Position = .{ .paragraph = 0, .offset = 0 };
    return .{
        .element_id = id,
        .paragraphs = &.{},
        .selection = .{ .anchor = start, .caret = start },
        .services = .{ .capabilities = .{ .password = true } },
    };
}

fn append(c: *Context, doc: Document) void {
    const old = c.access.documents;
    const next = c.alloc().alloc(Document, old.len + 1) catch return;
    @memcpy(next[0..old.len], old);
    next[old.len] = doc;
    c.access.documents = next;
}

test {
    _ = @import("tests_access_document.zig");
}
