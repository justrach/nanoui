//! iOS's text input (UITextInput) on the hidden view the software keyboard
//! types into (`keys.zig`). Input methods compose in marked text (pinyin,
//! kana, Hangul), autocorrect and dictation replace ranges of the field's
//! text, and the edit menu copies, cuts and pastes. Positions are UTF-16
//! offsets into the focused field's text, as the last frame left it
//! (`Context.focused_text`); edits become the field's `TextOp`s.
const std = @import("std");
const objc = @import("../objc.zig");
const cf = @import("../ui/cf.zig");
const Surface = @import("surface.zig").Surface;
const input = @import("../ui/input.zig");
const backspaceStart = @import("../ui/text_selection.zig").backspaceStart;

const NSRange = extern struct { location: usize, length: usize };
const not_found: usize = @as(usize, std.math.maxInt(isize));

pub const State = struct {
    delegate: ?objc.Object = null,
    tokenizer: ?objc.Object = null,
    /// The field as UIKit last knew it: anything else changed it.
    told: Snapshot = .{},
    /// Inside an edit UIKit made (or the keyboard's keys): not news to it.
    editing: bool = false,
    pending_selection: ?PendingSelection = null,
    selection_flush_scheduled: bool = false,
    /// A native selection gesture is between its delegate callbacks.
    selecting: bool = false,

    pub fn deinit(st: *State) void {
        if (st.tokenizer) |t| objc.release(t);
        st.tokenizer = null;
    }
};

const Snapshot = struct { id: u64 = 0, len: usize = 0, hash: u64 = 0, caret: usize = 0, anchor: usize = 0 };
const PendingSelection = struct {
    before: Snapshot,
    bytes: [2]usize,

    fn from(f: input.FocusedText, bytes: [2]usize) ?PendingSelection {
        if (f.marked != null or f.caret != f.anchor or bytes[1] != f.caret or bytes[0] == bytes[1]) return null;
        if (bytes[0] != backspaceStart(f.text, f.caret)) return null;
        return .{ .before = snapshotOf(f), .bytes = bytes };
    }

    fn current(p: PendingSelection, f: input.FocusedText) bool {
        return f.marked == null and std.meta.eql(p.before, snapshotOf(f));
    }
};

const P = "@@:";
const rect_t = "{CGRect={CGPoint=dd}{CGSize=dd}}";
pub const methods = [_]objc.Method{
    .{ .name = "textInRange:", .imp = &textInRange, .types = "@@:@" },
    .{ .name = "replaceRange:withText:", .imp = &replaceRange, .types = "v@:@@" },
    .{ .name = "selectedTextRange", .imp = &selectedTextRange, .types = P },
    .{ .name = "setSelectedTextRange:", .imp = &setSelectedTextRange, .types = "v@:@" },
    .{ .name = "markedTextRange", .imp = &markedTextRange, .types = P },
    .{ .name = "markedTextStyle", .imp = &nothing, .types = P },
    .{ .name = "setMarkedTextStyle:", .imp = &ignore, .types = "v@:@" },
    .{ .name = "setMarkedText:selectedRange:", .imp = &setMarkedText, .types = "v@:@{_NSRange=QQ}" },
    .{ .name = "unmarkText", .imp = &unmarkText, .types = "v@:" },
    .{ .name = "beginningOfDocument", .imp = &beginning, .types = P },
    .{ .name = "endOfDocument", .imp = &endOfDocument, .types = P },
    .{ .name = "textRangeFromPosition:toPosition:", .imp = &rangeFrom, .types = "@@:@@" },
    .{ .name = "positionFromPosition:offset:", .imp = &positionOffset, .types = "@@:@q" },
    .{ .name = "positionFromPosition:inDirection:offset:", .imp = &positionDirection, .types = "@@:@qq" },
    .{ .name = "comparePosition:toPosition:", .imp = &compare, .types = "q@:@@" },
    .{ .name = "offsetFromPosition:toPosition:", .imp = &offsetFrom, .types = "q@:@@" },
    .{ .name = "inputDelegate", .imp = &inputDelegate, .types = P },
    .{ .name = "setInputDelegate:", .imp = &setInputDelegate, .types = "v@:@" },
    .{ .name = "tokenizer", .imp = &tokenizer, .types = P },
    .{ .name = "positionWithinRange:farthestInDirection:", .imp = &farthest, .types = "@@:@q" },
    .{ .name = "characterRangeByExtendingPosition:inDirection:", .imp = &extending, .types = "@@:@q" },
    .{ .name = "baseWritingDirectionForPosition:inDirection:", .imp = &writingDirection, .types = "q@:@q" },
    .{ .name = "setBaseWritingDirection:forRange:", .imp = &setWritingDirection, .types = "v@:q@" },
    .{ .name = "firstRectForRange:", .imp = &firstRect, .types = rect_t ++ "@:@" },
    .{ .name = "caretRectForPosition:", .imp = &firstRect, .types = rect_t ++ "@:@" },
    .{ .name = "selectionRectsForRange:", .imp = &selectionRects, .types = "@@:@" },
    .{ .name = "closestPositionToPoint:", .imp = &closest, .types = "@@:{CGPoint=dd}" },
    .{ .name = "closestPositionToPoint:withinRange:", .imp = &closestWithin, .types = "@@:{CGPoint=dd}@" },
    .{ .name = "characterRangeAtPoint:", .imp = &nothingAt, .types = "@@:{CGPoint=dd}" },
    // The edit menu's and a keyboard's shortcuts bar's commands.
    .{ .name = "canPerformAction:withSender:", .imp = &canPerform, .types = "B@::@" },
    .{ .name = "copy:", .imp = &copyAction, .types = "v@:@" },
    .{ .name = "cut:", .imp = &cutAction, .types = "v@:@" },
    .{ .name = "paste:", .imp = &pasteAction, .types = "v@:@" },
    .{ .name = "selectAll:", .imp = &selectAllAction, .types = "v@:@" },
};

// Positions and ranges: UITextPosition and UITextRange subclasses whose one
// pointer-sized slot holds their offsets (bit 63 set, so never null).
const tag: usize = 1 << 63;

fn position(at: usize) objc.Object {
    const cls = objc.defineClass(.{ .name = "NanoUITextPosition", .superclass = "UITextPosition", .methods = &.{} });
    const p = objc.msg(objc.Object, objc.msg(objc.Object, cls, "alloc", .{}), "init", .{});
    objc.setZig(p, @ptrFromInt(tag | at));
    objc.autorelease(p);
    return p;
}

fn offsetOf(p: ?objc.Object) ?usize {
    const o = p orelse return null;
    const v: usize = @intFromPtr(objc.getZig(u8, o) orelse return null);
    return v & ~tag;
}

const range_methods = [_]objc.Method{
    .{ .name = "start", .imp = &rangeStart, .types = P },
    .{ .name = "end", .imp = &rangeEnd, .types = P },
    .{ .name = "isEmpty", .imp = &rangeEmpty, .types = "B@:" },
};

fn range(a: usize, b: usize) objc.Object {
    const cls = objc.defineClass(.{ .name = "NanoUITextRange", .superclass = "UITextRange", .methods = &range_methods });
    const r = objc.msg(objc.Object, objc.msg(objc.Object, cls, "alloc", .{}), "init", .{});
    const lo = @min(a, b) & 0x7fff_ffff;
    const hi = @max(a, b) & 0x7fff_ffff;
    objc.setZig(r, @ptrFromInt(tag | (lo << 31) | hi));
    objc.autorelease(r);
    return r;
}

fn bounds(r: ?objc.Object) ?[2]usize {
    const o = r orelse return null;
    const v: usize = @intFromPtr(objc.getZig(u8, o) orelse return null);
    return .{ (v >> 31) & 0x7fff_ffff, v & 0x7fff_ffff };
}

fn rangeStart(obj: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return position((bounds(obj) orelse [2]usize{ 0, 0 })[0]);
}

fn rangeEnd(obj: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return position((bounds(obj) orelse [2]usize{ 0, 0 })[1]);
}

fn rangeEmpty(obj: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    const b = bounds(obj) orelse return objc.YES;
    return b[0] == b[1];
}

// The field's text, and offsets in UTF-16 and bytes.
fn text(obj: objc.Object) []const u8 {
    const s = objc.getZig(Surface, obj) orelse return "";
    if (s.dead) return "";
    const f = s.ctx.focused_text orelse return "";
    return f.text;
}

fn u16Of(t: []const u8, byte: usize) usize {
    return @intCast(cf.utf16Offset(t, byte));
}

fn byteOf(t: []const u8, u: usize) usize {
    return cf.byteOffset(t, @intCast(u));
}

fn len16(obj: objc.Object) usize {
    const t = text(obj);
    return u16Of(t, t.len);
}

/// Runs the operations as one frame, including a selection UIKit just set.
pub fn apply(s: *Surface, ops: []const input.TextOp) void {
    const st = &s.keys;
    const queued = pendingSelection(s);
    st.text.pending_selection = null;
    if (queued == null and ops.len == 0) return;
    st.ops.ensureUnusedCapacity(s.gpa, ops.len + @intFromBool(queued != null)) catch return;
    if (queued) |bytes| st.ops.appendAssumeCapacity(.{ .select = .{ .anchor = bytes[0], .caret = bytes[1] } });
    st.ops.appendSliceAssumeCapacity(ops);
    if (st.ops.items.len == 0) return;
    s.ctx.input.ops = st.ops.items;
    st.text.editing = true;
    s.frame();
    if (s.dead) return;
    st.text.editing = false;
    s.ctx.input.ops = &.{};
    st.ops.clearRetainingCapacity();
    _ = st.arena.reset(.retain_capacity);
}

fn run(obj: objc.Object, ops: []const input.TextOp) void {
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    apply(s, ops);
}

fn pendingSelection(s: *Surface) ?[2]usize {
    const pending = s.keys.text.pending_selection orelse return null;
    const f = s.ctx.focused_text orelse return null;
    return if (pending.current(f)) pending.bytes else null;
}

fn flushSelection(context: ?*anyopaque) callconv(.c) void {
    const view: objc.Object = @ptrCast(context.?);
    defer objc.release(view);
    const s = Surface.enter(view) orelse return;
    defer s.leave();
    s.keys.text.selection_flush_scheduled = false;
    apply(s, &.{});
}

fn dupe(obj: objc.Object, str: []const u8) []const u8 {
    const s = objc.getZig(Surface, obj) orelse return "";
    return s.keys.arena.allocator().dupe(u8, str) catch "";
}

fn textInRange(obj: objc.Object, _: objc.SEL, r: ?objc.Object) callconv(.c) ?objc.Object {
    const b = bounds(r) orelse return null;
    const t = text(obj);
    return objc.nsString(t[byteOf(t, b[0])..byteOf(t, b[1])]);
}

fn replaceRange(obj: objc.Object, _: objc.SEL, r: ?objc.Object, str: ?objc.Object) callconv(.c) void {
    const b = bounds(r) orelse return;
    const t = text(obj);
    const new = dupe(obj, objc.fromNSString(str));
    run(obj, &.{ .{ .select = .{ .anchor = byteOf(t, b[0]), .caret = byteOf(t, b[1]) } }, .{ .insert = new } });
}

fn selectedTextRange(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    const f = s.ctx.focused_text orelse return null;
    const bytes = pendingSelection(s) orelse [2]usize{ f.anchor, f.caret };
    return range(u16Of(f.text, bytes[0]), u16Of(f.text, bytes[1]));
}

fn setSelectedTextRange(obj: objc.Object, _: objc.SEL, r: ?objc.Object) callconv(.c) void {
    const b = bounds(r) orelse return;
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    const f = s.ctx.focused_text orelse return;
    const bytes = [2]usize{ byteOf(f.text, b[0]), byteOf(f.text, b[1]) };
    if (PendingSelection.from(f, bytes)) |selection| {
        // The software keyboard can select the previous character and then
        // delete it within the same event. Keep the range visible to UIKit
        // immediately, but wait a turn before drawing it if no edit follows.
        const state = &s.keys.text;
        state.pending_selection = selection;
        if (!state.selection_flush_scheduled) {
            state.selection_flush_scheduled = true;
            objc.dispatchMain(objc.retain(obj), flushSelection);
        }
        return;
    }
    s.keys.text.pending_selection = null;
    apply(s, &.{.{ .select = .{ .anchor = bytes[0], .caret = bytes[1] } }});
}

fn markedTextRange(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    const f = s.ctx.focused_text orelse return null;
    const m = f.marked orelse return null;
    return range(u16Of(f.text, m[0]), u16Of(f.text, m[1]));
}

fn setMarkedText(obj: objc.Object, _: objc.SEL, str: ?objc.Object, sel: NSRange) callconv(.c) void {
    const t = dupe(obj, objc.fromNSString(str));
    const n16: usize = u16Of(t, t.len);
    const loc = if (sel.location == not_found) n16 else @min(sel.location, n16);
    const end = @min(loc + sel.length, n16);
    const a = byteOf(t, loc);
    run(obj, &.{.{ .set_marked = .{ .text = t, .sel_start = a, .sel_len = byteOf(t, end) - a } }});
}

fn unmarkText(obj: objc.Object, _: objc.SEL) callconv(.c) void {
    run(obj, &.{.unmark});
}

fn beginning(_: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return position(0);
}

fn endOfDocument(obj: objc.Object, _: objc.SEL) callconv(.c) objc.Object {
    return position(len16(obj));
}

fn rangeFrom(_: objc.Object, _: objc.SEL, a: ?objc.Object, b: ?objc.Object) callconv(.c) ?objc.Object {
    return range(offsetOf(a) orelse return null, offsetOf(b) orelse return null);
}

fn moved(obj: objc.Object, p: ?objc.Object, by: objc.NSInteger) ?objc.Object {
    const at: isize = @intCast(offsetOf(p) orelse return null);
    const to = at + by;
    if (to < 0 or to > len16(obj)) return null;
    return position(@intCast(to));
}

fn positionOffset(obj: objc.Object, _: objc.SEL, p: ?objc.Object, by: objc.NSInteger) callconv(.c) ?objc.Object {
    return moved(obj, p, by);
}

/// UITextLayoutDirection: right 2, left 3, up 4, down 5. A line up or down
/// in one line is its start or end.
fn positionDirection(obj: objc.Object, _: objc.SEL, p: ?objc.Object, dir: objc.NSInteger, by: objc.NSInteger) callconv(.c) ?objc.Object {
    return switch (dir) {
        3 => moved(obj, p, -by),
        4 => position(0),
        5 => position(len16(obj)),
        else => moved(obj, p, by),
    };
}

fn compare(_: objc.Object, _: objc.SEL, a: ?objc.Object, b: ?objc.Object) callconv(.c) objc.NSInteger {
    const x = offsetOf(a) orelse 0;
    const y = offsetOf(b) orelse 0;
    return if (x < y) -1 else if (x > y) 1 else 0;
}

fn offsetFrom(_: objc.Object, _: objc.SEL, a: ?objc.Object, b: ?objc.Object) callconv(.c) objc.NSInteger {
    const x: isize = @intCast(offsetOf(a) orelse 0);
    const y: isize = @intCast(offsetOf(b) orelse 0);
    return y - x;
}

fn inputDelegate(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    return s.keys.text.delegate;
}

fn setInputDelegate(obj: objc.Object, _: objc.SEL, d: ?objc.Object) callconv(.c) void {
    const s = objc.getZig(Surface, obj) orelse return;
    // Weak, as UIKit's own views keep it.
    s.keys.text.delegate = d;
}

fn tokenizer(obj: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    if (s.keys.text.tokenizer == null) {
        const t = objc.alloc("UITextInputStringTokenizer");
        s.keys.text.tokenizer = objc.msg(objc.Object, t, "initWithTextInput:", .{obj});
    }
    return s.keys.text.tokenizer;
}

fn farthest(_: objc.Object, _: objc.SEL, r: ?objc.Object, dir: objc.NSInteger) callconv(.c) ?objc.Object {
    const b = bounds(r) orelse return null;
    return position(if (dir == 3 or dir == 4) b[0] else b[1]);
}

fn extending(obj: objc.Object, _: objc.SEL, p: ?objc.Object, dir: objc.NSInteger) callconv(.c) ?objc.Object {
    const at = offsetOf(p) orelse return null;
    if (dir == 3 or dir == 4) return range(at -| 1, at);
    return range(at, @min(at + 1, len16(obj)));
}

fn writingDirection(_: objc.Object, _: objc.SEL, _: ?objc.Object, _: objc.NSInteger) callconv(.c) objc.NSInteger {
    return 0; // NSWritingDirectionLeftToRight
}

fn setWritingDirection(_: objc.Object, _: objc.SEL, _: objc.NSInteger, _: ?objc.Object) callconv(.c) void {}

/// The caret, in the hidden view's space (it sits at the view's origin):
/// where the candidate bar and the dictation glow go.
fn firstRect(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) objc.CGRect {
    const s = objc.getZig(Surface, obj) orelse return .{};
    const f = s.ctx.focused_text orelse return .{};
    const r = f.caret_rect;
    return .{ .origin = .{ .x = r.x, .y = r.y }, .size = .{ .width = r.w, .height = r.h } };
}

fn selectionRects(_: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) objc.Object {
    return objc.msg(objc.Object, objc.class("NSArray"), "array", .{});
}

fn closest(obj: objc.Object, _: objc.SEL, _: objc.CGPoint) callconv(.c) ?objc.Object {
    const s = objc.getZig(Surface, obj) orelse return null;
    const f = s.ctx.focused_text orelse return null;
    return position(u16Of(f.text, f.caret));
}

fn closestWithin(_: objc.Object, _: objc.SEL, _: objc.CGPoint, r: ?objc.Object) callconv(.c) ?objc.Object {
    return position((bounds(r) orelse return null)[0]);
}

fn nothingAt(_: objc.Object, _: objc.SEL, _: objc.CGPoint) callconv(.c) ?objc.Object {
    return null;
}

fn nothing(_: objc.Object, _: objc.SEL) callconv(.c) ?objc.Object {
    return null;
}

fn ignore(_: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {}

fn canPerform(obj: objc.Object, _: objc.SEL, action: objc.SEL, _: ?objc.Object) callconv(.c) objc.BOOL {
    const s = objc.getZig(Surface, obj) orelse return objc.NO;
    const f = s.ctx.focused_text orelse return objc.NO;
    // A document editor mirrors one paragraph: a selection over several shows
    // as its ends, with the paragraph's own caret and anchor maybe together.
    const selected = (f.caret != f.anchor or f.ends != null) and !s.ctx.focused_password;
    if (action == objc.sel("copy:") or action == objc.sel("cut:")) return selected;
    if (action == objc.sel("selectAll:")) return f.text.len > 0;
    if (action == objc.sel("paste:")) {
        const pb = objc.msg(objc.Object, objc.class("UIPasteboard"), "generalPasteboard", .{});
        return objc.msg(objc.BOOL, pb, "hasStrings", .{});
    }
    return objc.NO;
}

fn copyAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    run(obj, &.{.{ .command = .copy }});
}

fn cutAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    run(obj, &.{.{ .command = .cut }});
}

fn selectAllAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    run(obj, &.{.{ .command = .select_all }});
    // As iOS's own fields do: the menu comes back over what it selected.
    const s = Surface.enter(obj) orelse return;
    defer s.leave();
    if (!s.dead) @import("selecting.zig").showMenu(s);
}

fn pasteAction(obj: objc.Object, _: objc.SEL, _: ?objc.Object) callconv(.c) void {
    const pb = objc.msg(objc.Object, objc.class("UIPasteboard"), "generalPasteboard", .{});
    run(obj, &.{.{ .insert = dupe(obj, objc.fromNSString(objc.msg(?objc.Object, pb, "string", .{}))) }});
}

fn snapshot(s: *Surface) Snapshot {
    return snapshotOf(s.ctx.focused_text orelse return .{});
}

fn snapshotOf(f: input.FocusedText) Snapshot {
    return .{ .id = f.id, .len = f.text.len, .hash = std.hash.Wyhash.hash(0, f.text), .caret = f.caret, .anchor = f.anchor };
}

pub const SelectionChange = struct {
    delegate: objc.Object,
    input_view: objc.Object,

    /// UIKit can synchronously ask for the old range in selectionWillChange.
    pub fn begin(s: *Surface) ?SelectionChange {
        const st = &s.keys.text;
        if (st.editing or st.selecting or s.ctx.focused_text == null) return null;
        const d = st.delegate orelse return null;
        const v = s.keys.input orelse return null;
        const change: SelectionChange = .{ .delegate = objc.retain(d), .input_view = objc.retain(v) };
        st.selecting = true;
        objc.msg(void, d, "selectionWillChange:", .{v});
        return change;
    }

    pub fn end(change: SelectionChange, s: *Surface) void {
        defer objc.release(change.delegate);
        defer objc.release(change.input_view);
        const st = &s.keys.text;
        st.selecting = false;
        if (!s.dead and st.delegate == change.delegate and s.keys.input == change.input_view)
            objc.msg(void, change.delegate, "selectionDidChange:", .{change.input_view});
    }
};

/// After a frame: text or a selection the field changed itself (the app
/// set it, a tap moved the caret) is news to the keyboard, which would
/// otherwise correct or compose against old text.
pub fn afterFrame(s: *Surface) void {
    const now = snapshot(s);
    const was = s.keys.text.told;
    if (std.meta.eql(now, was)) return;
    s.keys.text.told = now;
    if (s.keys.text.editing) return;
    const d = s.keys.text.delegate orelse return;
    const v = s.keys.input orelse return;
    if (now.hash != was.hash or now.id != was.id) {
        objc.msg(void, d, "textWillChange:", .{v});
        objc.msg(void, d, "textDidChange:", .{v});
    } else if (!s.keys.text.selecting) {
        objc.msg(void, d, "selectionWillChange:", .{v});
        objc.msg(void, d, "selectionDidChange:", .{v});
    }
}

test "UIKit selection delegate sees the old and new ranges around a gesture" {
    const Probe = struct {
        surface: *Surface,
        before: ?usize = null,
        after: ?usize = null,
        calls: usize = 0,

        fn will(obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const p = objc.getZig(@This(), obj).?;
            p.before = snapshot(p.surface).caret;
            p.calls += 1;
        }

        fn did(obj: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
            const p = objc.getZig(@This(), obj).?;
            p.after = snapshot(p.surface).caret;
            p.calls += 1;
        }
    };
    const pool = objc.Pool.push();
    defer pool.pop();
    const cls = objc.defineClass(.{ .name = "NanoUISelectionOrderProbe", .superclass = "NSObject", .methods = &.{
        .{ .name = "selectionWillChange:", .imp = &Probe.will, .types = "v@:@" },
        .{ .name = "selectionDidChange:", .imp = &Probe.did, .types = "v@:@" },
    } });
    const delegate = objc.msg(objc.Object, cls, "new", .{});
    defer objc.release(delegate);
    const input_view = objc.msg(objc.Object, objc.class("NSObject"), "new", .{});
    defer objc.release(input_view);

    var s: Surface = undefined;
    s.dead = false;
    s.keys.input = input_view;
    s.keys.text = .{ .delegate = delegate };
    s.ctx.focused_text = .{ .id = 1, .text = "alpha beta", .caret = 6, .anchor = 6, .marked = null, .caret_rect = .{} };
    s.keys.text.told = snapshot(&s);
    var p: Probe = .{ .surface = &s };
    objc.setZig(delegate, &p);

    const change = SelectionChange.begin(&s) orelse return error.ExpectedSelectionNotification;
    const calls_before = p.calls;
    s.ctx.focused_text.?.caret = 10;
    afterFrame(&s);
    change.end(&s);
    try std.testing.expectEqual(@as(?usize, 6), p.before);
    try std.testing.expectEqual(@as(usize, 1), calls_before);
    try std.testing.expectEqual(@as(?usize, 10), p.after);
    try std.testing.expectEqual(@as(usize, 2), p.calls);
}

test "defer just the collapsed field's preceding grapheme and discard stale selections" {
    const text_value = "a👩🏽‍💻";
    var field: input.FocusedText = .{
        .id = 4,
        .text = text_value,
        .caret = text_value.len,
        .anchor = text_value.len,
        .marked = null,
        .caret_rect = .{},
    };
    const pending = PendingSelection.from(field, .{ 1, text_value.len }) orelse return error.ExpectedDeferredSelection;
    try std.testing.expect(pending.current(field));
    try std.testing.expect(PendingSelection.from(field, .{ 0, text_value.len }) == null);
    field.marked = .{ 1, text_value.len };
    try std.testing.expect(!pending.current(field));
    try std.testing.expect(PendingSelection.from(field, .{ 1, text_value.len }) == null);
    field.marked = null;
    field.id = 5;
    try std.testing.expect(!pending.current(field));
    field.id = 4;
    field.caret = 1;
    try std.testing.expect(!pending.current(field));
    try std.testing.expect(PendingSelection.from(field, .{ 1, text_value.len }) == null);
}
