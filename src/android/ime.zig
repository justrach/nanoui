//! The software keyboard. Android shows one only for a view that edits
//! text, which NativeActivity's isn't: a hidden EditText added to the
//! activity takes the focus while a nanoui field has it, and asks for the
//! keyboard. It is a real editor (`TYPE_CLASS_TEXT`), so input methods
//! compose into it — Chinese, Japanese, Korean, emoji, voice. Its text is
//! mirrored into the focused nanoui field, and the field's into it, from
//! `keys.syncText` each frame; the View calls it makes run on Java's
//! thread (`activity.onUiThread`), the compare and the ops on the app's.
const std = @import("std");
const jni = @import("jni.zig");
const activity = @import("activity.zig");
const ime_mode = @import("ime_mode.zig");
const ime_sync_model = @import("ime_sync_model.zig");

/// The EditText, a global reference, made once for the activity (and let
/// go with it, `release`).
var edit: jni.Object = null;

const c_alloc = std.heap.c_allocator;

// Java-thread state for the current activity's EditText.
var edit_mode: ?ime_mode.Mode = null;

/// The read request identifies the caller even across focus changes.
pub const ReadId = usize;
pub const Selection = ime_sync_model.Selection;
/// The EditText's text, the bytes of it the IME is composing, and its
/// selection in that text (null: none, or a failed read). `takeRead`
/// settles it against the field (`ime_sync_model.settleRead`), so the read
/// it returns has no `run`.
const Read = struct { id: ReadId, text: ?[]u8, run: ?[2]usize = null, selection: ?Selection = null };
var next_read: ReadId = 0; // app thread only
var result_mutex: std.c.pthread_mutex_t = .{};
var read_slot: ?Read = null;

/// A write of the app's field into the EditText, posted to Java's thread.
pub const SyncKind = ime_sync_model.WriteKind;
pub const WriteId = usize;
const Write = struct { id: WriteId, text: []u8, selection: Selection, kind: SyncKind, mode: ime_mode.Mode };
const WriteResult = struct { id: WriteId, applied: bool };
var next_write: WriteId = 0; // app thread only
var write_result: ?WriteResult = null; // protected by result_mutex

fn inputMethods(env: jni.Env, act: jni.Object) jni.Object {
    const name = jni.string(env, "input_method");
    return jni.call(env, act, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", &.{jni.ref(name)}) orelse null;
}

/// Create the editor once for this activity, with the caller's JNI frame.
fn ensureEdit(env: jni.Env, owner: jni.Object) bool {
    if (edit == null) {
        const e = jni.new(env, "android/widget/EditText", "(Landroid/content/Context;)V", &.{jni.ref(owner)});
        if (e == null) return false;
        // Keep the proxy's buffer multiline, even when the IME is offered
        // Done. Changing the full input type after focus restarts the IME.
        _ = jni.call(env, e, "setInputType", "(I)V", &.{jni.int(ime_mode.forField(.multiline).input_type)}) orelse return false;
        _ = jni.call(env, e, "setFocusableInTouchMode", "(Z)V", &.{jni.boolean(true)});
        const params = jni.new(env, "android/view/ViewGroup$LayoutParams", "(II)V", &.{ jni.int(1), jni.int(1) });
        if (jni.call(env, owner, "addContentView", "(Landroid/view/View;Landroid/view/ViewGroup$LayoutParams;)V", &.{ jni.ref(e), jni.ref(params) }) == null) return false;
        edit = jni.newGlobal(env, e);
    }
    return edit != null;
}

pub fn show(_: ?*anyopaque, env: jni.Env) void {
    const a = activity.activity orelse return;
    const frame = jni.Frame.push(env, 16);
    defer frame.pop();
    if (edit == null or edit_mode == null) return;
    _ = jni.call(env, edit, "requestFocus", "()Z", &.{});
    _ = jni.call(env, inputMethods(env, a.clazz), "showSoftInput", "(Landroid/view/View;I)Z", &.{ jni.ref(edit), jni.int(0) });
}

/// The keyboard down; the activity's own view has the focus again.
pub fn hide(_: ?*anyopaque, env: jni.Env) void {
    const a = activity.activity orelse return;
    if (edit == null) return;
    const frame = jni.Frame.push(env, 8);
    defer frame.pop();
    const token = jni.call(env, edit, "getWindowToken", "()Landroid/os/IBinder;", &.{}) orelse return;
    _ = jni.call(env, inputMethods(env, a.clazz), "hideSoftInputFromWindow", "(Landroid/os/IBinder;I)Z", &.{ jni.ref(token), jni.int(0) });
    _ = jni.call(env, edit, "clearFocus", "()V", &.{});
}

/// The activity goes, with its view: the EditText is let go.
pub fn release(env: jni.Env) void {
    if (edit != null) jni.deleteGlobal(env, edit);
    edit = null;
    edit_mode = null;
    discardRead(exchangeRead(null));
    _ = exchangeWriteResult(null);
}

/// One request from the app thread. A queued read always publishes an
/// answer, including a failed read, so its caller can try again.
pub fn requestRead() ?ReadId {
    next_read +%= 1;
    if (!activity.onUiThread(@ptrFromInt(next_read), readJob)) return null;
    return next_read;
}

fn readJob(ctx: ?*anyopaque, env: jni.Env) void {
    var read: Read = .{ .id = @intFromPtr(ctx), .text = null };
    readEdit(env, &read);
    discardRead(exchangeRead(read));
}

fn readEdit(env: jni.Env, read: *Read) void {
    if (edit == null) return;
    const frame = jni.Frame.push(env, 16);
    defer frame.pop();
    const editable = jni.call(env, edit, "getText", "()Landroid/text/Editable;", &.{}) orelse return;
    const run = composing(env, editable);
    const text = (jni.toString(env, c_alloc, editable) catch return) orelse return;
    read.text = text;
    read.run = ime_sync_model.runBytes(text, run);
    const anchor = jni.call(env, edit, "getSelectionStart", "()I", &.{}) orelse return;
    const caret = jni.call(env, edit, "getSelectionEnd", "()I", &.{}) orelse return;
    read.selection = ime_sync_model.readSelection(text, anchor, caret);
}

fn exchangeRead(replacement: ?Read) ?Read {
    _ = std.c.pthread_mutex_lock(&result_mutex);
    defer _ = std.c.pthread_mutex_unlock(&result_mutex);
    const previous = read_slot;
    read_slot = replacement;
    return previous;
}

fn discardRead(answer: ?Read) void {
    if (answer) |read| if (read.text) |text| c_alloc.free(text);
}

/// The run the IME is still composing in `editable` (the pinyin letters),
/// in the Editable's own units; null when nothing is composing.
fn composing(env: jni.Env, editable: jni.Object) ?[2]i32 {
    const len = jni.call(env, editable, "length", "()I", &.{}) orelse 0;
    const cs = composingEdge(env, editable, "getComposingSpanStart");
    const ce = composingEdge(env, editable, "getComposingSpanEnd");
    if (cs < 0 or ce <= cs or ce > len) return null;
    return .{ cs, ce };
}

/// The IME's composing span on `editable`: a start or end offset (in the
/// Editable's own units), -1 when nothing is composing.
fn composingEdge(env: jni.Env, editable: jni.Object, name: [*:0]const u8) i32 {
    return jni.callStatic(env, "android/view/inputmethod/BaseInputConnection", name, "(Landroid/text/Spannable;)I", &.{jni.ref(editable)}) orelse -1;
}

/// Only the caller with the matching request takes ownership of the text,
/// settled against the field's text (`mirror`, `ime_sync_model.settleRead`):
/// new letters the IME composes stay out until they are committed.
pub fn takeRead(id: ReadId, mirror: []const u8) ?Read {
    const read = exchangeRead(null) orelse return null;
    if (read.id != id) {
        discardRead(read);
        return null;
    }
    const full = read.text orelse return read;
    defer c_alloc.free(full);
    // Out of memory reads as a failed read: the caller asks again.
    const settled = ime_sync_model.settleRead(c_alloc, mirror, full, read.run, read.selection) catch
        return .{ .id = id, .text = null };
    return .{ .id = id, .text = settled.text, .selection = settled.selection };
}

/// Has Java's thread put `text` into the EditText, with `selection` (UTF-8
/// bytes). Runs on Java's thread, so a View is only touched there.
pub fn postWrite(text: []const u8, selection: Selection, kind: SyncKind, mode: ime_mode.Mode) ?WriteId {
    const w = c_alloc.create(Write) catch return null;
    next_write +%= 1;
    w.* = .{ .id = next_write, .text = c_alloc.dupe(u8, text) catch {
        c_alloc.destroy(w);
        return null;
    }, .selection = selection, .kind = kind, .mode = mode };
    if (!activity.onUiThreadOwned(w, writeJob, freeWrite)) {
        freeWrite(w);
        return null;
    }
    return next_write;
}

fn freeWrite(ctx: ?*anyopaque) void {
    const w: *Write = @ptrCast(@alignCast(ctx.?));
    c_alloc.free(w.text);
    c_alloc.destroy(w);
}

fn writeJob(ctx: ?*anyopaque, env: jni.Env) void {
    const w: *Write = @ptrCast(@alignCast(ctx.?));
    defer freeWrite(ctx);
    _ = exchangeWriteResult(.{ .id = w.id, .applied = applyWrite(w, env) });
}

pub fn takeWriteResult(id: WriteId) ?bool {
    const result = exchangeWriteResult(null) orelse return null;
    return if (result.id == id) result.applied else null;
}

fn exchangeWriteResult(replacement: ?WriteResult) ?WriteResult {
    _ = std.c.pthread_mutex_lock(&result_mutex);
    defer _ = std.c.pthread_mutex_unlock(&result_mutex);
    const previous = write_result;
    write_result = replacement;
    return previous;
}

fn applyWrite(w: *const Write, env: jni.Env) bool {
    const frame = jni.Frame.push(env, 16);
    defer frame.pop();
    if (w.kind == .open_keyboard) {
        const owner = activity.activity orelse return false;
        if (!ensureEdit(env, owner.clazz)) return false;
    } else if (edit == null) return false;
    const anchor = selectionOffset(w.text, w.selection.anchor) orelse return false;
    const caret = selectionOffset(w.text, w.selection.caret) orelse return false;
    const s = jni.string(env, w.text) orelse return false;
    defer jni.deleteLocal(env, s);
    // A new mode goes in before the text: the keyboard must not see a password
    // while the EditText still asks for suggestions and learning.
    const mode_changed = edit_mode != w.mode;
    if (mode_changed) {
        edit_mode = null;
        const config = ime_mode.forField(w.mode);
        _ = jni.call(env, edit, "setImeOptions", "(I)V", &.{jni.int(config.ime_options)}) orelse return false;
        _ = jni.call(env, edit, "setRawInputType", "(I)V", &.{jni.int(config.input_type)}) orelse return false;
    }
    const current = jni.call(env, edit, "getText", "()Landroid/text/Editable;", &.{}) orelse return false;
    defer jni.deleteLocal(env, current);
    if (w.kind == .move_selection and !mode_changed) return moveSelection(w, env, current);
    const same = jni.callStatic(env, "android/text/TextUtils", "equals", "(Ljava/lang/CharSequence;Ljava/lang/CharSequence;)Z", &.{ jni.ref(current), jni.ref(s) }) orelse return false;
    // Composition belongs to the old field even when both hold the same text.
    if (w.kind != .same_field or !same)
        _ = jni.callStatic(env, "android/view/inputmethod/BaseInputConnection", "removeComposingSpans", "(Landroid/text/Spannable;)V", &.{jni.ref(current)}) orelse return false;
    if (!same) {
        // Keep the Editable and its input connection alive. Replacing the
        // TextView buffer can drop keys Gboard is still committing to it.
        const len = jni.call(env, current, "length", "()I", &.{}) orelse return false;
        _ = jni.call(env, current, "replace", "(IILjava/lang/CharSequence;)Landroid/text/Editable;", &.{ jni.int(0), jni.int(len), jni.ref(s) }) orelse return false;
    }
    _ = jni.call(env, edit, "setSelection", "(II)V", &.{ jni.int(anchor), jni.int(caret) }) orelse return false;
    if (mode_changed or w.kind == .cancel_composition) {
        const owner = activity.activity orelse return false;
        _ = jni.call(env, inputMethods(env, owner.clazz), "restartInput", "(Landroid/view/View;)V", &.{jni.ref(edit)}) orelse return false;
    }
    edit_mode = w.mode;
    // Install the base and selection before starting the keyboard's connection.
    if (w.kind == .open_keyboard) show(null, env);
    return true;
}

/// The field moved its selection over the text the EditText holds: the
/// EditText's selection follows. A run the IME is composing is committed
/// where it is first, as Android's own fields do when a tap moves the
/// caret, and the next read brings it to the field. Text the IME holds
/// that the field does not (a run of new letters, or text typed since the
/// field last read it) stays, and the selection is moved onto it
/// (`rebase`): a caret at a run's start goes after the run.
fn moveSelection(w: *const Write, env: jni.Env, current: jni.Object) bool {
    const run = composing(env, current);
    const text = (jni.toString(env, c_alloc, current) catch return false) orelse return false;
    defer c_alloc.free(text);
    // Not a boundary (never, from `rebase`): skip, rather than fail and have
    // the field's whole text written over the IME's.
    const anchor = selectionOffset(text, ime_sync_model.rebase(w.text, text, w.selection.anchor)) orelse return true;
    const caret = selectionOffset(text, ime_sync_model.rebase(w.text, text, w.selection.caret)) orelse return true;
    if (run != null)
        _ = jni.callStatic(env, "android/view/inputmethod/BaseInputConnection", "removeComposingSpans", "(Landroid/text/Spannable;)V", &.{jni.ref(current)}) orelse return false;
    _ = jni.call(env, edit, "setSelection", "(II)V", &.{ jni.int(anchor), jni.int(caret) }) orelse return false;
    // The IME's own idea of what it composes goes with the run.
    if (run == null) return true;
    const owner = activity.activity orelse return false;
    _ = jni.call(env, inputMethods(env, owner.clazz), "restartInput", "(Landroid/view/View;)V", &.{jni.ref(edit)}) orelse return false;
    return true;
}

/// Convert the app's UTF-8 byte position to the UTF-16 units expected
/// by EditText. The app supplies a scalar boundary.
fn selectionOffset(text: []const u8, caret: usize) ?i32 {
    const prefix = text[0..@min(caret, text.len)];
    if (!std.unicode.utf8ValidateSlice(prefix)) return null;
    const units = std.unicode.calcUtf16LeLen(prefix) catch unreachable;
    return std.math.cast(i32, units);
}

test "Android selection uses UTF-16 offsets for CJK and emoji" {
    const text = "a日本😀b";
    try std.testing.expectEqual(@as(?i32, 0), selectionOffset(text, 0));
    try std.testing.expectEqual(@as(?i32, 1), selectionOffset(text, 1));
    try std.testing.expectEqual(@as(?i32, 3), selectionOffset(text, 7));
    try std.testing.expectEqual(@as(?i32, 5), selectionOffset(text, 11));
    try std.testing.expectEqual(@as(?i32, 6), selectionOffset(text, 99));
    try std.testing.expectEqual(@as(?i32, null), selectionOffset(text, 8));
}

test "Android IME discards retired focus reads and reports failed reads" {
    const testing = std.testing;
    discardRead(exchangeRead(.{ .id = 1, .text = try c_alloc.dupe(u8, "old field") }));
    try testing.expect(takeRead(2, "") == null);
    discardRead(exchangeRead(.{ .id = 2, .text = null }));
    const failed = takeRead(2, "") orelse return error.TestUnexpectedResult;
    try testing.expect(failed.text == null);
    discardRead(exchangeRead(.{ .id = 3, .text = try c_alloc.dupe(u8, "current field") }));
    const current = takeRead(3, "") orelse return error.TestUnexpectedResult;
    defer discardRead(current);
    try testing.expectEqualStrings("current field", current.text.?);
}

test "Android IME read keeps the field's text under a run marked over it" {
    const testing = std.testing;
    discardRead(exchangeRead(.{
        .id = 4,
        .text = try c_alloc.dupe(u8, "absentfixture"),
        .run = .{ 0, 1 },
        .selection = ime_sync_model.caretAt(13),
    }));
    const read = takeRead(4, "absentfixture") orelse return error.TestUnexpectedResult;
    defer discardRead(read);
    try testing.expectEqualStrings("absentfixture", read.text.?);
    try testing.expectEqual(@as(?Selection, ime_sync_model.caretAt(13)), read.selection);
}

test "Android IME distinguishes failed writes from retired focus results" {
    const testing = std.testing;
    _ = exchangeWriteResult(.{ .id = 1, .applied = true });
    try testing.expectEqual(@as(?bool, null), takeWriteResult(2));
    _ = exchangeWriteResult(.{ .id = 2, .applied = false });
    try testing.expectEqual(@as(?bool, false), takeWriteResult(2));
    _ = exchangeWriteResult(.{ .id = 3, .applied = true });
    try testing.expectEqual(@as(?bool, true), takeWriteResult(3));
}
