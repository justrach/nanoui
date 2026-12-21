//! The native view's side of AppKit's text input (NSTextInputClient): key
//! events go through `interpretKeyEvents:`, which answers with text to
//! insert, an input method's composition, or editing commands from the
//! system's key bindings. They become `TextOp`s for the focused field.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("cf.zig");
const ctx_mod = @import("context.zig");
const textfield = @import("textfield.zig");
const textarea = @import("textarea.zig");
const text_services = @import("text_services.zig");
const services_mac = @import("text_services_mac.zig");
const undo_offer = @import("undo_offer.zig");
const undo_menu = @import("undo_menu_mac.zig");
const Surface = @import("surface.zig").Surface;

pub const NSRange = extern struct { location: usize, length: usize };
const not_found: usize = @as(usize, std.math.maxInt(isize));

extern "c" fn sel_getName(sel: objc.SEL) [*:0]const u8;

pub const methods = [_]objc.Method{
    .{ .name = "insertText:replacementRange:", .imp = &insertText, .types = "v@:@{_NSRange=QQ}" },
    .{ .name = "setMarkedText:selectedRange:replacementRange:", .imp = &setMarkedText, .types = "v@:@{_NSRange=QQ}{_NSRange=QQ}" },
    .{ .name = "unmarkText", .imp = &unmarkText, .types = "v@:" },
    .{ .name = "hasMarkedText", .imp = &hasMarkedText, .types = "c@:" },
    .{ .name = "markedRange", .imp = &markedRange, .types = "{_NSRange=QQ}@:" },
    .{ .name = "selectedRange", .imp = &selectedRange, .types = "{_NSRange=QQ}@:" },
    .{ .name = "validAttributesForMarkedText", .imp = &validAttributes, .types = "@@:" },
    // NSTextInputTraits: macOS 14's inline predictions (`setInlinePredictions`).
    .{ .name = "inlinePredictionType", .imp = &inlinePredictionType, .types = "q@:" },
    .{ .name = "attributedSubstringForProposedRange:actualRange:", .imp = &attributedSubstring, .types = "@@:{_NSRange=QQ}^{_NSRange=QQ}" },
    .{ .name = "firstRectForCharacterRange:actualRange:", .imp = &firstRect, .types = "{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}" },
    .{ .name = "characterIndexForPoint:", .imp = &characterIndex, .types = "Q@:{CGPoint=dd}" },
    .{ .name = "doCommandBySelector:", .imp = &doCommand, .types = "v@::" },
    .{ .name = "undo:", .imp = &undoAction, .types = "v@:@" },
    .{ .name = "redo:", .imp = &redoAction, .types = "v@:@" },
    .{ .name = "copy:", .imp = &copyAction, .types = "v@:@" },
    .{ .name = "cut:", .imp = &cutAction, .types = "v@:@" },
    .{ .name = "delete:", .imp = &deleteAction, .types = "v@:@" },
    .{ .name = "selectAll:", .imp = &selectAllAction, .types = "v@:@" },
    .{ .name = "validateMenuItem:", .imp = &validateMenuItem, .types = "c@:@" },
};

/// Operations of the event being interpreted, run as one frame after it.
pub const Queue = struct {
    ops: std.ArrayList(ctx_mod.TextOp) = .empty,
    arena: std.heap.ArenaAllocator,
    /// Inside `keyDown:`: operations wait for the end of the event.
    collecting: bool = false,
    /// True when AppKit actually handled the event (text/marked/known command).
    handled: bool = false,
    /// The focused field as the operations waiting leave it. An input
    /// method sets its text and asks about it in the same event (where the
    /// composition is, what is selected): the answers are this, not the
    /// last frame's, or it loses its place (Japanese's Space and ↓).
    pending: ?ctx_mod.FocusedText = null,
    text: textfield.TextBuffer = .{},
    edit: ctx_mod.EditState = .{},

    pub fn init(gpa: std.mem.Allocator) Queue {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(q: *Queue, gpa: std.mem.Allocator) void {
        q.ops.deinit(gpa);
        q.arena.deinit();
        q.text.deinit();
    }

    /// Applies `op` to a copy of the focused field as the frame will.
    pub fn preview(q: *Queue, c: *ctx_mod.Context, op: ctx_mod.TextOp) void {
        const f = q.pending orelse c.focused_text orelse return;
        if (q.pending == null) {
            if (q.text.replace(0, q.text.buf.items.len, f.text) != f.text.len) return;
            const live = c.edits.get(f.id);
            q.edit.wrap_end = if (live) |e| e.wrap_end else null;
            q.edit.vertical_goal = if (live) |e| e.vertical_goal else null;
        }
        q.edit.caret = f.caret;
        q.edit.anchor = f.anchor;
        q.edit.marked = f.marked;
        var r: textfield.Result = .{};
        const visual = if (f.area) |area|
            op == .command and textarea.visualCommand(c, &q.text, &q.edit, area.style, area.width, op.command, &r)
        else
            false;
        if (!visual) {
            if (f.area != null) textarea.resetForOp(&q.edit, op);
            textfield.apply(&q.text, &q.edit, op, .{ .multiline = c.focused_multiline, .password = c.focused_password }, .{ .write = ignoreCopy }, &r);
        }
        q.pending = .{
            .id = f.id,
            .text = q.text.text(),
            .caret = q.edit.caret,
            .anchor = q.edit.anchor,
            .marked = q.edit.marked,
            .caret_rect = f.caret_rect,
            .clause_rect = f.clause_rect,
            .ends = f.ends,
            .selection_viewport = f.selection_viewport,
            .selection_hit = f.selection_hit,
            .carry_selection = f.carry_selection,
            .area = f.area,
            .services = f.services,
        };
    }

    /// The focused field as the input method should see it now.
    pub fn focused(q: *const Queue, base: ?ctx_mod.FocusedText) ?ctx_mod.FocusedText {
        return q.pending orelse base;
    }
};

fn ignoreCopy(_: ?*anyopaque, _: []const u8) void {}

fn push(s: *Surface, op: ctx_mod.TextOp) void {
    logOp(op);
    s.text_queue.ops.append(s.gpa, op) catch return;
    if (!s.text_queue.collecting) return flush(s);
    s.text_queue.preview(&s.ctx, op);
}

pub fn pushReplacement(s: *Surface, rep: text_services.Replacement) void {
    const exp: ?[]const u8 = if (rep.expected_text) |e| dupe(s, e) else null;
    push(s, .{ .replace_range = .{
        .start = rep.start,
        .end = rep.end,
        .text = dupe(s, rep.text),
        .expected_revision = rep.expected_revision,
        .expected_text = exp,
        .source = rep.source,
    } });
}

pub fn pushSelect(s: *Surface, anchor: usize, caret: usize) void {
    push(s, .{ .select = .{ .anchor = anchor, .caret = caret } });
}

/// What a focused password asks of the input system, as NSSecureTextField
/// does: Roman input sources only, so no input method composes into it, and
/// secure event input while its window has the keys, so no other process
/// reads them.
pub const Secure = struct { password: bool = false, events: bool = false };

pub extern "c" var NSAllRomanInputSourcesLocaleIdentifier: objc.Object;
extern "c" fn EnableSecureEventInput() i32;
extern "c" fn DisableSecureEventInput() i32;

/// After a frame: `was_composing`, whether the field held a draft before it.
pub fn securePassword(s: *Surface, was_composing: bool) void {
    const pw = s.ctx.focused_password;
    const st = &s.secure;
    if (pw != st.password) if (objc.msg(?objc.Object, s.nsview, "inputContext", .{})) |ic| {
        st.password = pw;
        // The field dropped the draft; the input method drops it too.
        if (pw and was_composing) objc.msg(void, ic, "discardMarkedText", .{});
        const roman: ?objc.Object = if (pw) objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{NSAllRomanInputSourcesLocaleIdentifier}) else null;
        objc.msg(void, ic, "setAllowedInputSourceLocales:", .{roman});
    };
    secureEvents(st, pw and s.ctx.input.window_active);
}

/// Balanced: each enable is undone once, also when the surface goes.
pub fn secureEvents(st: *Secure, on: bool) void {
    if (on == st.events) return;
    st.events = on;
    _ = if (on) EnableSecureEventInput() else DisableSecureEventInput();
}

fn focusedOf(s: *Surface) ?ctx_mod.FocusedText {
    return s.text_queue.focused(s.ctx.focused_text);
}

/// An input method is composing in the focused field: keys are its first.
pub fn composing(s: *Surface) bool {
    const f = focusedOf(s) orelse return false;
    return f.marked != null;
}

fn dupe(s: *Surface, str: []const u8) []const u8 {
    return s.text_queue.arena.allocator().dupe(u8, str) catch "";
}

/// Runs a frame with the queued operations.
pub fn flush(s: *Surface) void {
    const tok = s.token();
    const q = &s.text_queue;
    if (q.ops.items.len == 0 and s.ctx.undo_op == .none) return;
    s.ctx.input.ops = q.ops.items;
    s.frame();
    if (!Surface.alive(tok)) return;
    s.ctx.input.ops = &.{};
    s.ctx.undo_op = .none;
    q.pending = null;
    q.ops.clearRetainingCapacity();
    _ = q.arena.reset(.retain_capacity);
}

/// Sends a key event through the input system; true if a text field
/// had the focus to receive it.
pub fn interpret(s: *Surface, event: objc.Object) bool {
    if (s.ctx.focused_text == null) return false;
    const tok = s.token();
    const was_composing = composing(s);
    s.text_queue.handled = false;
    s.text_queue.collecting = true;
    const arr = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{event});
    objc.msg(void, s.nsview, "interpretKeyEvents:", .{arr});
    if (!Surface.alive(tok)) return true;
    s.text_queue.collecting = false;
    const ok = s.text_queue.handled or was_composing or composing(s);
    flush(s);
    return if (Surface.alive(tok)) ok else true;
}

fn stringOf(obj: objc.Object) []const u8 {
    // An NSAttributedString or an NSString.
    if (objc.msg(objc.BOOL, obj, "isKindOfClass:", .{objc.class("NSAttributedString")}))
        return objc.fromNSString(objc.msg(?objc.Object, obj, "string", .{}));
    return objc.fromNSString(obj);
}

/// The text an input method replaces (the accent menu's held letter, a
/// reconversion), selected first: `replacement` is UTF-16, ignored when
/// NSNotFound or while composing (the marked text is what is replaced).
fn selectReplacement(s: *Surface, replacement: NSRange) void {
    if (replacement.location == not_found) return;
    const f = focusedOf(s) orelse return;
    if (f.marked != null) return;
    const b = clampRange(f.text, replacement) orelse return;
    push(s, .{ .select = .{ .anchor = b[0], .caret = b[1] } });
}

fn insertText(obj: objc.Object, _: objc.SEL, str: objc.Object, replacement: NSRange) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const t = stringOf(str);
    // Control characters arrive as commands, not text.
    if (t.len == 1 and (t[0] < 0x20 or t[0] == 0x7f)) return;
    s.text_queue.handled = true;
    selectReplacement(s, replacement);
    push(s, .{ .insert = dupe(s, t) });
}

fn setMarkedText(obj: objc.Object, _: objc.SEL, str: objc.Object, sel: NSRange, replacement: NSRange) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    s.text_queue.handled = true;
    selectReplacement(s, replacement);
    const t = dupe(s, stringOf(str));
    const loc: cf.CFIndex = if (sel.location == not_found) 0 else @intCast(@min(sel.location, t.len * 2));
    const len: cf.CFIndex = if (sel.location == not_found) 0 else @intCast(@min(sel.length, t.len * 2));
    const start = cf.byteOffset(t, loc);
    const end = cf.byteOffset(t, loc + len);
    push(s, .{ .set_marked = .{ .text = t, .sel_start = start, .sel_len = end - start } });
}

fn unmarkText(obj: objc.Object, _: objc.SEL) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    s.text_queue.handled = true;
    push(s, .unmark);
}

fn hasMarkedText(obj: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    const s = objc.getZig(Surface, obj) orelse return objc.NO;
    return composing(s);
}

fn range16(text: []const u8, lo: usize, hi: usize) NSRange {
    const a: usize = @intCast(cf.utf16Offset(text, lo));
    const b: usize = @intCast(cf.utf16Offset(text, hi));
    return .{ .location = a, .length = b - a };
}

fn markedRange(obj: objc.Object, _: objc.SEL) callconv(.c) NSRange {
    const s = objc.getZig(Surface, obj) orelse return .{ .location = not_found, .length = 0 };
    const f = focusedOf(s) orelse return .{ .location = not_found, .length = 0 };
    const m = f.marked orelse return .{ .location = not_found, .length = 0 };
    return range16(f.text, m[0], m[1]);
}

fn selectedRange(obj: objc.Object, _: objc.SEL) callconv(.c) NSRange {
    const s = objc.getZig(Surface, obj) orelse return .{ .location = not_found, .length = 0 };
    const f = focusedOf(s) orelse return .{ .location = not_found, .length = 0 };
    return range16(f.text, @min(f.caret, f.anchor), @max(f.caret, f.anchor));
}

/// Whether the system may offer inline predictions in text fields: its
/// completion arrives as marked text, so a letter just typed is held
/// uncommitted until the next one (`ui.setInlinePredictions`).
pub var inline_predictions: bool = true;

fn inlinePredictionType(_: objc.Object, _: objc.SEL) callconv(.c) objc.NSInteger {
    // NSTextInputTraitTypeDefault, NSTextInputTraitTypeNo.
    return if (inline_predictions) 0 else 1;
}

/// `NANOUI_TEXT_LOG=1`: every text operation the input system sends, on stderr.
var text_log: ?bool = null;

fn logOp(op: ctx_mod.TextOp) void {
    if (text_log == null) text_log = std.c.getenv("NANOUI_TEXT_LOG") != null;
    if (!text_log.?) return;
    switch (op) {
        .insert => |t| std.debug.print("text: insert \"{s}\"\n", .{t}),
        .set_marked => |m| std.debug.print("text: set_marked \"{s}\" sel {d}+{d}\n", .{ m.text, m.sel_start, m.sel_len }),
        else => std.debug.print("text: {s}\n", .{@tagName(op)}),
    }
}

fn validAttributes(_: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return objc.msg(objc.Object, objc.class("NSArray"), "array", .{});
}

/// The field's text in `r` (UTF-16), as input methods read around the
/// caret to reconvert or to pick the next candidate; `actual` gets the part
/// that exists.
fn attributedSubstring(obj: objc.Object, _: objc.SEL, r: NSRange, actual: ?*NSRange) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    const f = focusedOf(s) orelse return null;
    if (text_services.isPassword(f, s.ctx.focused_password)) return null;
    const b = clampRange(f.text, r) orelse return null;
    if (actual) |a| a.* = range16(f.text, b[0], b[1]);
    const str = objc.nsString(f.text[b[0]..b[1]]);
    const as = objc.msg(objc.Object, objc.class("NSAttributedString"), "alloc", .{});
    return objc.msg(objc.Object, objc.msg(objc.Object, as, "initWithString:", .{str}), "autorelease", .{});
}

/// A UTF-16 range in `text` as byte offsets, cut to the text; null when it
/// starts past the end.
pub fn clampRange(text: []const u8, r: NSRange) ?[2]usize {
    if (r.location == not_found) return null;
    const n: usize = @intCast(cf.utf16Offset(text, text.len));
    if (r.location > n) return null;
    const end = @min(n, r.location +| r.length);
    return .{ cf.byteOffset(text, @intCast(r.location)), cf.byteOffset(text, @intCast(end)) };
}

/// Where the input method or native text service asks for a character range
/// rectangle: queries `FocusedText.services.rect_for_range` first, then falls back
/// to clause, selection, or caret geometry in screen coordinates.
fn firstRect(obj: objc.Object, _: objc.SEL, range: NSRange, actual: ?*NSRange) callconv(.c) objc.CGRect {
    const s = objc.getZig(Surface, obj) orelse return .{};
    const f = focusedOf(s) orelse return .{};
    const byte_range: text_services.ByteRange = if (clampRange(f.text, range)) |b|
        .{ .start = b[0], .end = b[1] }
    else
        text_services.selectedRange(f);
    const rr = text_services.rectForRange(f, byte_range);
    if (actual) |a| a.* = if (range.location == not_found and rr.actual.start == 0 and rr.actual.end == 0)
        range
    else
        range16(f.text, rr.actual.start, rr.actual.end);
    const r: objc.CGRect = .{ .origin = .{ .x = rr.rect.x, .y = rr.rect.y }, .size = .{ .width = rr.rect.w, .height = rr.rect.h } };
    const in_window = objc.msg(objc.CGRect, obj, "convertRect:toView:", .{ r, @as(?objc.Object, null) });
    return objc.msg(objc.CGRect, s.window.nswindow, "convertRectToScreen:", .{in_window});
}

fn characterIndex(obj: objc.Object, _: objc.SEL, point: objc.CGPoint) callconv(.c) usize {
    const s = objc.getZig(Surface, obj) orelse return not_found;
    const f = focusedOf(s) orelse return not_found;
    const win_pt = objc.msg(objc.CGPoint, s.window.nswindow, "convertPointFromScreen:", .{point});
    const local = s.toView(win_pt);
    const idx = text_services.indexForPoint(f, .{ .x = local.x, .y = local.y }, s.ctx.focused_password) orelse return not_found;
    return @intCast(cf.utf16Offset(f.text, idx));
}

const commands = .{
    .{ "deleteBackward:", .delete_backward },
    .{ "deleteBackwardByDecomposingPreviousCharacter:", .delete_backward },
    .{ "deleteForward:", .delete_forward },
    .{ "deleteWordBackward:", .delete_word_backward },
    .{ "deleteToBeginningOfLine:", .delete_to_line_start },
    .{ "deleteToBeginningOfParagraph:", .delete_to_paragraph_start },
    .{ "deleteToEndOfLine:", .delete_to_line_end },
    .{ "deleteToEndOfParagraph:", .delete_to_paragraph_end },
    .{ "deleteWordForward:", .delete_word_forward },
    .{ "moveToBeginningOfParagraph:", .move_paragraph_start },
    .{ "moveToEndOfParagraph:", .move_paragraph_end },
    .{ "moveLeft:", .move_left },
    .{ "moveRight:", .move_right },
    .{ "moveBackward:", .move_left },
    .{ "moveForward:", .move_right },
    .{ "moveWordLeft:", .move_word_left },
    .{ "moveWordRight:", .move_word_right },
    .{ "moveToBeginningOfLine:", .move_line_start },
    .{ "moveToLeftEndOfLine:", .move_line_start },
    .{ "moveToBeginningOfDocument:", .move_doc_start },
    .{ "moveUp:", .move_up },
    .{ "moveToEndOfLine:", .move_line_end },
    .{ "moveToRightEndOfLine:", .move_line_end },
    .{ "moveToEndOfDocument:", .move_doc_end },
    .{ "moveDown:", .move_down },
    .{ "moveToBeginningOfParagraphAndModifySelection:", .select_paragraph_start },
    .{ "moveToEndOfParagraphAndModifySelection:", .select_paragraph_end },
    .{ "moveParagraphBackwardAndModifySelection:", .select_paragraph_backward },
    .{ "moveParagraphForwardAndModifySelection:", .select_paragraph_forward },
    .{ "moveToBeginningOfDocumentAndModifySelection:", .select_doc_start },
    .{ "moveToEndOfDocumentAndModifySelection:", .select_doc_end },
    .{ "moveLeftAndModifySelection:", .select_left },
    .{ "moveRightAndModifySelection:", .select_right },
    .{ "moveBackwardAndModifySelection:", .select_left },
    .{ "moveForwardAndModifySelection:", .select_right },
    .{ "moveWordLeftAndModifySelection:", .select_word_left },
    .{ "moveWordRightAndModifySelection:", .select_word_right },
    .{ "moveToBeginningOfLineAndModifySelection:", .select_line_start },
    .{ "moveToLeftEndOfLineAndModifySelection:", .select_line_start },
    .{ "moveUpAndModifySelection:", .select_up },
    .{ "moveToEndOfLineAndModifySelection:", .select_line_end },
    .{ "moveToRightEndOfLineAndModifySelection:", .select_line_end },
    .{ "moveDownAndModifySelection:", .select_down },
    .{ "selectAll:", .select_all },
    .{ "insertNewline:", .insert_newline },
    .{ "insertLineBreak:", .insert_line_break },
    .{ "insertNewlineIgnoringFieldEditor:", .insert_line_break },
    .{ "insertTab:", .insert_tab },
    .{ "insertBacktab:", .insert_backtab },
    .{ "cancelOperation:", .cancel },
};

pub fn commandFor(name: []const u8) ?ctx_mod.Command {
    inline for (commands) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

fn doCommand(obj: objc.Object, _: objc.SEL, sel: objc.SEL) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const name = std.mem.span(sel_getName(sel));
    s.text_queue.handled = true;
    if (std.mem.eql(u8, name, "undo:")) return undoAction(obj, sel, null);
    if (std.mem.eql(u8, name, "redo:")) return redoAction(obj, sel, null);
    if (commandFor(name)) |cmd| return push(s, .{ .command = cmd });
    s.text_queue.handled = false;
}

/// An Edit-menu action with no field focused is offered to the view as its
/// shortcut, as `paste:` is (surface_events.zig): the menu always takes
/// ⌘Z/⌘C/⌘X/⌘A before `keyDown:`, so an app's own (an editor's undo, copying
/// clips) would otherwise never see them. True if the view took it.
fn offerShortcut(s: *Surface, key: u21, shift: bool) bool {
    const tok = s.token();
    s.ctx.shortcut_taken = false;
    s.ctx.input.shortcut = .{ .key = key, .cmd = true, .shift = shift };
    s.frame();
    if (!Surface.alive(tok)) return true;
    s.ctx.input.shortcut = null;
    return s.ctx.shortcut_taken;
}

fn undoAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    if (undo_offer.route(&s.ctx, if (s.ctx.focused_text) |f| f.id else null) == .view) {
        _ = offerShortcut(s, 'z', false);
        return;
    }
    s.ctx.undo_op = .undo;
    if (!s.text_queue.collecting) flush(s);
}

fn redoAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    if (undo_offer.route(&s.ctx, if (s.ctx.focused_text) |f| f.id else null) == .view) {
        _ = offerShortcut(s, 'z', true);
        return;
    }
    s.ctx.undo_op = .redo;
    if (!s.text_queue.collecting) flush(s);
}

pub fn copy(s: *Surface) void {
    push(s, .{ .command = .copy });
}

pub fn cut(s: *Surface) void {
    if (s.ctx.focused_text != null) push(s, .{ .command = .cut });
}

pub fn selectAll(s: *Surface) void {
    if (s.ctx.focused_text != null) push(s, .{ .command = .select_all });
}

fn copyAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const f = s.ctx.focused_text;
    const pw = if (f) |ft| text_services.isPassword(ft, s.ctx.focused_password) else s.ctx.focused_password;
    if (pw) return;
    if (f == null and offerShortcut(s, 'c', false)) return;
    copy(s);
}

fn cutAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    const f = s.ctx.focused_text;
    const pw = if (f) |ft| text_services.isPassword(ft, s.ctx.focused_password) else s.ctx.focused_password;
    if (pw) return;
    if (f) |ft| if (!ft.services.capabilities.editable) return;
    if (f == null and offerShortcut(s, 'x', false)) return;
    cut(s);
}

fn deleteAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    if (s.ctx.focused_text) |ft| if (ft.services.capabilities.editable) push(s, .{ .command = .delete_backward });
}

fn selectAllAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    if (s.ctx.focused_text == null and offerShortcut(s, 'a', false)) return;
    selectAll(s);
}

pub fn validateMenuItem(obj: objc.Object, _: objc.SEL, item: objc.Object) callconv(.c) objc.BOOL {
    const s = objc.getZig(Surface, obj) orelse return objc.NO;
    const action = objc.msg(?objc.SEL, item, "action", .{}) orelse return objc.YES;
    const name = std.mem.span(sel_getName(action));
    const f = focusedOf(s);
    const pw = if (f) |ft| text_services.isPassword(ft, s.ctx.focused_password) else s.ctx.focused_password;
    if (std.mem.eql(u8, name, "cut:") or std.mem.eql(u8, name, "copy:")) {
        if (pw) return objc.NO;
        if (std.mem.eql(u8, name, "cut:")) {
            const ft = f orelse return objc.NO;
            return if (ft.services.capabilities.editable and ft.caret != ft.anchor) objc.YES else objc.NO;
        }
        if (f) |ft| if (ft.caret != ft.anchor) return objc.YES;
        return if (s.ctx.selection.text.items.len > 0) objc.YES else objc.NO;
    }
    if (std.mem.eql(u8, name, "paste:")) {
        if (f) |ft| return if (ft.services.capabilities.editable) objc.YES else objc.NO;
        return objc.YES;
    }
    if (std.mem.eql(u8, name, "selectAll:")) {
        return if (f != null) objc.YES else objc.NO;
    }
    if (std.mem.eql(u8, name, "delete:")) {
        const ft = f orelse return objc.NO;
        return if (ft.services.capabilities.editable) objc.YES else objc.NO;
    }
    if (std.mem.eql(u8, name, "lookUpSelection:")) {
        const spec = text_services.contextMenuSpec(f, s.ctx.focused_password, s.ctx.selection.text.items.len, null);
        return if (spec.can_lookup) objc.YES else objc.NO;
    }
    if (std.mem.eql(u8, name, "applySpellingSuggestion:")) {
        const ft = f orelse return objc.NO;
        return if (!pw and ft.services.capabilities.allowsSpelling()) objc.YES else objc.NO;
    }
    // The focused field's history, or the view's own steps (`offerUndo`).
    const field: ?u64 = if (f) |ft| ft.id else null;
    if (std.mem.eql(u8, name, "undo:")) return undo_menu.validate(item, undo_offer.undoItemFor(&s.ctx, field, .undo));
    if (std.mem.eql(u8, name, "redo:")) return undo_menu.validate(item, undo_offer.undoItemFor(&s.ctx, field, .redo));
    return objc.YES;
}

/// Pasted text, as if typed.
pub fn paste(s: *Surface, text: []const u8) void {
    s.ctx.paste_op = true;
    push(s, .{ .insert = dupe(s, text) });
}

/// Pops up the text context menu (suggestions, Look Up, Cut/Copy/Paste/Select All).
pub fn popMenu(s: *Surface) void {
    services_mac.popMenu(s);
}

test {
    _ = @import("tests_textinput.zig");
    _ = @import("tests_text_services_mac.zig");
    _ = @import("tests_undo_menu_mac.zig");
}
