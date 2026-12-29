//! Keys on Android: a hardware keyboard's, and the software keyboard's,
//! which comes up while a text field has the focus. NativeActivity's view
//! takes no text from input methods, so the software keyboard types as
//! key events, without composing (Latin letters, digits, symbols); Java's
//! KeyCharacterMap tells their characters. Combinations go to the menus'
//! accelerators and the view, as on Linux; Ctrl+C, X, V and A edit a
//! focused field. Back is the app's (`App.back`); the system's keys
//! (volume, power, media) stay the system's.
const std = @import("std");
const ndk = @import("ndk.zig");
const jni = @import("jni.zig");
const activity = @import("activity.zig");
const ime = @import("ime.zig");
const ime_sync_model = @import("ime_sync_model.zig");
const ImeMode = @import("ime_mode.zig").Mode;
const Event = @import("event.zig");
const ctx_mod = @import("../ui/context.zig");
const ui = @import("../ui/ui.zig");
const input = @import("../ui/input.zig");
const Key = input.Key;
const Surface = @import("surface.zig").Surface;

const max_deferred_keys = 16;
const DeferredKey = struct { event: Event.Key, field: u64 = 0 };

pub const State = struct {
    /// The text field the keyboard was brought up for (0: none).
    keyboard_for: u64 = 0,
    show_on_sync: bool = false,
    keyboard_mode: ImeMode = .single,

    /// The text last known to be in the EditText (mirrored there from the
    /// field, or read back from it): the base the IME composed on. C heap,
    /// as the field's text may be long. Its selection likewise.
    mirror: std.ArrayList(u8) = .empty,
    mirror_selection: ime.Selection = ime_sync_model.caretAt(0),
    have_mirror: bool = false,
    /// A tap while the first write is still waiting: treat the window as
    /// focused so `nextWriteKind` can open the keyboard.
    tap_opens: bool = false,
    write_in_flight: ?ime.WriteId = null,
    /// A read asked of the EditText but not yet taken, and the epoch it was
    /// asked at (a write bumps the epoch, so a read that ran before it is
    /// stale and dropped).
    read_in_flight: ?ime.ReadId = null,
    read_epoch: u32 = 0,
    sync: ime_sync_model.Model = .{},
    /// Ops to give the focused field next frame (the IME's text and
    /// selection), the text they insert (owned, kept alive until the frame
    /// runs), and the selection they leave.
    sync_field: u64 = 0,
    sync_ops: [3]ctx_mod.TextOp = undefined,
    sync_op_count: usize = 0,
    sync_text: std.ArrayList(u8) = .empty,
    sync_selection: ime.Selection = ime_sync_model.caretAt(0),

    /// Editing keys from a visible IME wait for a read requested after the key.
    deferred_keys: std.ArrayList(DeferredKey) = .empty,
    key_read: bool = false,
    key_ready: bool = false,
    replaying: bool = false,
    live_meta: i32 = 0,

    pub fn init(_: std.mem.Allocator) State {
        return .{};
    }

    pub fn deinit(s: *State, _: std.mem.Allocator) void {
        s.mirror.deinit(std.heap.c_allocator);
        s.sync_text.deinit(std.heap.c_allocator);
        s.deferred_keys.deinit(std.heap.c_allocator);
    }
};

const KEYCODE_BACK = 4;
const KEYCODE_UNKNOWN = 0;

/// The keys held, from an event's meta state. Control is the shortcuts'
/// key, as on Linux and Windows.
pub fn setModifiers(s: *Surface, meta: i32) void {
    s.keys.live_meta = meta;
    applyModifiers(s, meta);
}

fn applyModifiers(s: *Surface, meta: i32) void {
    const in = &s.ctx.input;
    in.shift = meta & ndk.META_SHIFT_ON != 0;
    in.ctrl = meta & ndk.META_CTRL_ON != 0;
    in.alt = meta & ndk.META_ALT_ON != 0;
    in.cmd = false;
}

/// Android's key codes of the keys that are not text.
fn keyOf(code: i32) ?Key {
    return switch (code) {
        67 => .backspace,
        112 => .delete,
        124 => .insert,
        21 => .left,
        22 => .right,
        19 => .up,
        20 => .down,
        122 => .home,
        123 => .end,
        66, 160, 23 => .enter,
        61 => .tab,
        111 => .escape,
        92 => .page_up,
        93 => .page_down,
        131...142 => @fromBackingInt(@intCast(@backingInt(Key.f1) + @as(u8, @intCast(code - 131)))),
        else => null,
    };
}

/// Keys the system acts on: never the app's.
fn system(code: i32) bool {
    return switch (code) {
        3, 5, 6, 24, 25, 26, 27, 79, 80, 82, 84, 85...91, 126, 127, 164, 187, 219, 220, 221, 223, 224, 231 => true,
        else => false,
    };
}

/// Whether nanoui takes a key: the system's (volume, power, media) stay
/// the system's; Back is the app's (`App.back`).
pub fn takes(k: Event.Key) bool {
    return k.code == KEYCODE_BACK or !(system(k.code) or k.code == KEYCODE_UNKNOWN);
}

/// A key event for the surface, taken.
pub fn handle(s: *Surface, k: Event.Key) void {
    _ = s.enter();
    defer s.leave();
    setModifiers(s, k.meta);
    if (k.action != ndk.KEY_EVENT_ACTION_DOWN) return;
    if (k.code == KEYCODE_BACK) {
        if (k.repeat == 0) s.app.back();
        return;
    }
    const field = editingField(s, k);
    if (s.keys.replaying or s.keys.deferred_keys.items.len != 0 or (field != 0 and activity.insets.keyboard > 0)) {
        const queue = &s.keys.deferred_keys;
        // A stopped UI thread may never answer. Keep existing key order even
        // when it is generating repeated events faster than we can drain.
        if (queue.items.len == max_deferred_keys) return;
        queue.append(std.heap.c_allocator, .{ .event = k, .field = field }) catch return;
        s.app.wantFrame();
        return;
    }
    _ = press(s, k.code, k.device, k.meta);
}

fn editingField(s: *const Surface, k: Event.Key) u64 {
    if (k.meta & (ndk.META_CTRL_MASK | ndk.META_ALT_MASK | ndk.META_META_MASK) != 0) return 0;
    return switch (keyOf(k.code) orelse return 0) {
        .enter, .backspace, .delete => s.keys.keyboard_for,
        else => 0,
    };
}

/// Deliver a ready key through the native path, ahead of the next frame.
pub fn replayPending(s: *Surface) bool {
    const st = &s.keys;
    if (s.dead or s.in_frame or !s.window.shown or s.app.screen == null or st.replaying) return false;
    if (st.deferred_keys.items.len == 0 or st.sync_field != 0) return false;
    if (!st.key_ready and st.keyboard_for != 0) return false;
    _ = s.enter();
    defer s.leave();
    st.key_ready = false;
    st.replaying = true;
    defer st.replaying = false;
    const event = st.deferred_keys.orderedRemove(0).event;
    applyModifiers(s, event.meta);
    const drew = press(s, event.code, event.device, event.meta);
    if (s.dead) return true;
    applyModifiers(s, st.live_meta);
    if (st.deferred_keys.items.len != 0) s.app.wantFrame();
    return drew;
}

fn press(s: *Surface, code: i32, device: i32, meta: i32) bool {
    const in = &s.ctx.input;
    const ctrl = in.ctrl;
    const alt = in.alt;
    const key = keyOf(code);
    var drew = false;
    // Combinations go to the menus' accelerators, then the view.
    const special: ?u21 = if (key) |k| switch (k) {
        .up => ui.Shortcut.up,
        .down => ui.Shortcut.down,
        .left => ui.Shortcut.left,
        .right => ui.Shortcut.right,
        .tab => ui.Shortcut.tab,
        .escape => ui.Shortcut.escape,
        .enter => ui.Shortcut.enter,
        else => null,
    } else null;
    // The character without Control, Alt or Meta (either side's): the
    // key's own, for shortcuts.
    const cp = character(device, code, meta & ~@as(i32, ndk.META_CTRL_MASK | ndk.META_ALT_MASK | ndk.META_META_MASK)) orelse 0;
    const base: u21 = special orelse if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
    if (base != 0 and (ctrl or alt or (special != null and (base == ui.Shortcut.up or base == ui.Shortcut.down or base == ui.Shortcut.tab or base == ui.Shortcut.escape)))) {
        const sc: ui.Shortcut = .{ .key = base, .ctrl = ctrl, .alt = alt, .shift = in.shift };
        if (s.app.accelerator(sc)) return drew;
        if (ctrl and s.ctx.focused_text != null and editShortcut(s, base, &drew)) return drew;
        s.ctx.shortcut_taken = false;
        in.shortcut = sc;
        s.frame();
        drew = true;
        if (s.dead) return true;
        in.shortcut = null;
        if (s.ctx.shortcut_taken) return true;
    }
    if (key) |k| {
        in.key = k;
        s.frame();
        return true;
    }
    if (ctrl or cp < 0x20 or cp == 0x7f) return drew;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return drew;
    in.chars = buf[0..n];
    s.frame();
    if (!s.dead) in.chars = "";
    return true;
}

/// Escape for the view (Back): true if something took it. The shortcut
/// first (a menu, a sheet, a page closes), then the key: a text field with
/// the focus lets go of it.
pub fn escape(s: *Surface) bool {
    const in = &s.ctx.input;
    s.ctx.shortcut_taken = false;
    in.shortcut = .{ .key = ui.Shortcut.escape };
    s.frame();
    if (s.dead) return true;
    in.shortcut = null;
    if (s.ctx.shortcut_taken) return true;
    if (s.ctx.focused_text == null) return false;
    in.key = .escape;
    s.frame();
    return true;
}

/// Ctrl+C, X, V and A in a text field: copy, cut, paste, select all.
fn editShortcut(s: *Surface, key: u21, drew: *bool) bool {
    const op: ctx_mod.TextOp = switch (key) {
        'c' => .{ .command = .copy },
        'x' => .{ .command = .cut },
        'a' => .{ .command = .select_all },
        'v' => {
            const pasted = @import("desktop.zig").clipboard.readText(s.gpa) catch return true;
            // No text: the view may take Ctrl+V for something else.
            const t = pasted orelse return false;
            defer s.gpa.free(t);
            for (t) |*ch| if (ch.* == '\n' or ch.* == '\r') {
                ch.* = ' ';
            };
            var ops = [1]ctx_mod.TextOp{.{ .insert = t }};
            s.ctx.input.ops = &ops;
            s.frame();
            drew.* = true;
            if (!s.dead) s.ctx.input.ops = &.{};
            return true;
        },
        else => return false,
    };
    var ops = [1]ctx_mod.TextOp{op};
    s.ctx.input.ops = &ops;
    s.frame();
    drew.* = true;
    if (!s.dead) s.ctx.input.ops = &.{};
    return true;
}

/// The character a key types with `meta`, from its device's key map
/// (Java's KeyCharacterMap); null for none, or a dead key's accent.
fn character(device: i32, code: i32, meta: i32) ?u21 {
    const env = activity.env orelse return null;
    const frame = jni.Frame.push(env, 8);
    defer frame.pop();
    const map = jni.callStatic(env, "android/view/KeyCharacterMap", "load", "(I)Landroid/view/KeyCharacterMap;", &.{jni.int(device)}) orelse return null;
    const c = jni.call(env, map, "get", "(II)I", &.{ jni.int(code), jni.int(meta) }) orelse return null;
    // COMBINING_ACCENT: a dead key, which composes; not taken.
    if (c <= 0 or c & @as(i32, @bitCast(@as(u32, 0x80000000))) != 0 or c > 0x10ffff) return null;
    return @intCast(c);
}

/// After a frame: a newly focused field brings up the software keyboard,
/// and it goes when no field has the focus.
pub fn syncFocus(s: *Surface) void {
    const want: u64 = if (s.ctx.focused_text) |f| f.id else 0;
    const mode: ImeMode = if (s.ctx.focused_password) .password else if (s.ctx.focused_multiline) .multiline else .single;
    if (want == s.keys.keyboard_for and mode == s.keys.keyboard_mode) return;
    const had = s.keys.keyboard_for != 0;
    s.keys.keyboard_for = want;
    s.keys.keyboard_mode = mode;
    s.keys.show_on_sync = want != 0 and (!had or s.keys.show_on_sync);
    discardFieldSync(&s.keys);
    if (want == 0) {
        _ = activity.onUiThread(null, ime.hide);
    }
}

/// Drops any composing read in flight and asks the IME to restart input so
/// long-press word selection or handle drags cannot be overwritten cleanly.
pub fn cancelComposition(s: *Surface) void {
    const st = &s.keys;
    if (st.keyboard_for == 0) return;
    st.sync_field = 0;
    st.read_in_flight = null;
    st.key_read = false;
    st.key_ready = false;
    st.sync.cancelComposition();
    s.app.wantFrame();
}

/// IME text and its editing key use separate frames so picker and editor
/// handlers see the committed bytes before they see Return or Delete. Ops
/// held back here are dropped by `syncText` once the field's text changes.
pub fn deliverPending(st: *State, in: *input.Input) void {
    if (in.hasKeyboardInput() or in.pressed or in.released or in.a11y_press != 0 or in.ops.len != 0) return;
    if (st.sync_field == 0) return;
    in.ops = st.sync_ops[0..st.sync_op_count];
    in.ops_field = st.sync_field;
    st.sync_field = 0;
    st.mirror.clearRetainingCapacity();
    st.mirror.appendSliceAssumeCapacity(st.sync_text.items);
    st.mirror_selection = st.sync_selection;
}

/// Keeps the hidden EditText and the focused nanoui field in step, so an
/// input method's composed text (Chinese, Japanese, Korean, emoji, voice)
/// reaches the field, and the field's own edits reach the IME. Runs on the
/// app's thread after a frame; the View reads and writes it posts run on
/// Java's. One direction a frame: read the IME's text, or push the field's.
pub fn syncText(s: *Surface) void {
    const c_alloc = std.heap.c_allocator;
    const st = &s.keys;
    if (st.keyboard_for == 0) return;
    const f = s.ctx.focused_text orelse return;
    // While a field has the keyboard, keep a frame coming: a candidate tap
    // touches the IME's own window, not this view, so without a tick the
    // app would sit idle and show the commit only on the next stray frame.
    s.app.wantFrameIn(0.033);

    if (st.write_in_flight) |id| {
        const applied = ime.takeWriteResult(id) orelse return;
        st.write_in_flight = null;
        st.have_mirror = applied;
        if (applied) {
            st.show_on_sync = false;
            st.tap_opens = false;
        }
    }

    // A field edit or composition cancel takes precedence over an older queued
    // read. Bump the epoch before considering anything the IME sent back.
    // A caret moved in the field (a tap) goes to the IME, which types there.
    const changed = !std.mem.eql(u8, f.text, st.mirror.items);
    const selection: ime.Selection = .{ .anchor = f.anchor, .caret = f.caret };
    const moved = ime_sync_model.selectionMoved(st.sync_field != 0, selection, st.mirror_selection);
    if (st.sync.nextWriteKind(st.show_on_sync, s.app.focused() or st.tap_opens, st.have_mirror, changed, moved)) |kind| {
        st.tap_opens = false;
        st.sync_field = 0;
        st.mirror.ensureTotalCapacity(c_alloc, f.text.len) catch return;
        st.write_in_flight = ime.postWrite(f.text, selection, kind, st.keyboard_mode) orelse return;
        st.mirror.clearRetainingCapacity();
        st.mirror.appendSliceAssumeCapacity(f.text);
        st.mirror_selection = selection;
        st.sync.markWritePosted();
        st.key_read = false;
        st.key_ready = false;
        return;
    }
    // Until the field's first write, the EditText holds no text of its own:
    // nothing to read (the keyboard waits for the window's focus).
    if (!st.have_mirror) return;

    // A key must wait for a fresh read, even if a background read was queued.
    // UI-thread jobs run in order, and only the newest ID is accepted.
    if (st.key_ready) return;
    if (st.deferred_keys.items.len != 0 and !st.key_read and st.sync_field == 0) {
        if (ime.requestRead()) |id| {
            st.read_in_flight = id;
            st.read_epoch = st.sync.epoch;
            st.key_read = true;
        }
        return;
    }

    // A read landed: the IME's text, if it changed the mirror.
    if (st.read_in_flight) |id| {
        if (ime.takeRead(id, st.mirror.items)) |read| {
            st.read_in_flight = null;
            const for_key = st.key_read;
            st.key_read = false;
            const text = read.text orelse return;
            defer c_alloc.free(text);
            if (!stageRead(st, f.id, text, read.selection)) return;
            if (for_key) st.key_ready = true;
            if (st.key_ready or st.sync_field != 0) {
                s.app.wantFrame();
                return;
            }
        } else {
            return; // not landed yet
        }
    }

    // Ask the EditText for its text, one read at a time. Every frame: a
    // commit becomes the field within a frame or two, no visible lag.
    if (st.read_in_flight == null and st.sync_field == 0 and !st.key_ready) {
        st.read_epoch = st.sync.epoch;
        st.read_in_flight = ime.requestRead();
    }
}

/// Stages a read for the field: the span of its text the IME changed, then
/// the IME's selection, where the insert would not leave it.
fn stageRead(st: *State, field: u64, text: []const u8, selection: ?ime.Selection) bool {
    if (!st.sync.acceptRead(st.read_epoch)) return false;
    const change = ime_sync_model.syncRead(st.mirror.items, st.mirror_selection, text, selection) orelse return true;
    const a = std.heap.c_allocator;
    st.mirror.ensureTotalCapacity(a, text.len) catch return false;
    st.sync_text.ensureTotalCapacity(a, text.len) catch return false;
    st.sync_text.clearRetainingCapacity();
    st.sync_text.appendSliceAssumeCapacity(text);
    st.sync_op_count = 0;
    if (change.text) |span| {
        st.sync_ops[0..2].* = ime_sync_model.replaceOps(span, st.sync_text.items);
        st.sync_op_count = 2;
        st.sync_selection = ime_sync_model.caretAt(span.new_end);
    }
    if (change.select) |sel| {
        st.sync_ops[st.sync_op_count] = .{ .select = sel };
        st.sync_op_count += 1;
        st.sync_selection = sel;
    }
    st.sync_field = field;
    return true;
}

/// A tap: on a focused field whose keyboard went (Back took it down), the
/// keyboard comes back, as Android's own fields do. If the first write is
/// still waiting because focus never arrived, the tap runs that write; if
/// it is on its way, the keyboard follows it (Java's thread keeps the order).
pub fn tapped(s: *Surface) void {
    switch (ime_sync_model.tapKind(s.ctx.focused_text != null, s.keys.have_mirror, activity.insets.keyboard > 0, s.keys.write_in_flight != null, s.keys.show_on_sync)) {
        .none => {},
        .show => _ = activity.onUiThread(null, ime.show),
        .write_and_show => {
            s.keys.show_on_sync = true;
            s.keys.tap_opens = true;
            s.app.wantFrame();
        },
        .show_after_write => {
            // Should that write fail, the next one opens the keyboard.
            s.keys.show_on_sync = true;
            _ = activity.onUiThread(null, ime.show);
        },
    }
}

fn discardFieldSync(st: *State) void {
    // Completions from the old field can still arrive on the UI thread.
    st.have_mirror = false;
    st.tap_opens = false;
    st.write_in_flight = null;
    st.read_in_flight = null;
    st.sync_field = 0;
    st.sync.resetField();
    if (st.replaying) {
        // Only ordinary keys may follow a replayed Return to the next field.
        var kept: usize = 0;
        for (st.deferred_keys.items) |key| {
            if (key.field != 0 and key.field != st.keyboard_for) continue;
            st.deferred_keys.items[kept] = key;
            kept += 1;
        }
        st.deferred_keys.shrinkRetainingCapacity(kept);
    } else st.deferred_keys.clearRetainingCapacity();
    st.key_read = false;
    st.key_ready = false;
}

/// The surface goes: its keyboard with it.
pub fn detach(s: *Surface) void {
    const had_keyboard = s.keys.keyboard_for != 0;
    s.keys.deferred_keys.clearRetainingCapacity();
    s.keys.key_read = false;
    s.keys.key_ready = false;
    if (!had_keyboard) return;
    s.keys.keyboard_for = 0;
    s.keys.show_on_sync = false;
    discardFieldSync(&s.keys);
    _ = activity.onUiThread(null, ime.hide);
}

test "Android IME holds a queued read through a newer edit and keeps its field ID" {
    const testing = std.testing;
    var state: State = .{};
    defer state.deinit(std.heap.c_allocator);
    try state.sync_text.appendSlice(std.heap.c_allocator, "IME text");
    try state.mirror.ensureTotalCapacity(std.heap.c_allocator, state.sync_text.items.len);
    state.sync_field = 7;
    state.sync_ops[0..2].* = .{ .{ .command = .select_all }, .{ .insert = state.sync_text.items } };
    state.sync_op_count = 2;

    const paste: []const input.TextOp = &.{.{ .insert = "paste" }};
    var event: input.Input = .{ .ops = paste };
    deliverPending(&state, &event);
    try testing.expectEqualStrings("paste", event.opsFor(7)[0].insert);
    try testing.expectEqual(@as(u64, 7), state.sync_field);

    event.clearEdges();
    deliverPending(&state, &event);
    try testing.expectEqual(@as(usize, 0), event.opsFor(8).len);
    try testing.expectEqualStrings("IME text", event.opsFor(7)[1].insert);
    try testing.expectEqual(@as(u64, 0), state.sync_field);
}

test "Android IME stages committed text before a deferred key can replay" {
    const testing = std.testing;
    var state: State = .{};
    defer state.deinit(std.heap.c_allocator);
    state.sync.epoch = 1;
    try testing.expect(!stageRead(&state, 7, "stale", null));
    state.read_epoch = state.sync.epoch;
    try testing.expect(stageRead(&state, 7, "cat", ime_sync_model.caretAt(3)));
    try testing.expectEqual(@as(u64, 7), state.sync_field);
    var in: input.Input = .{};
    deliverPending(&state, &in);
    try testing.expectEqual(@as(usize, 2), in.opsFor(7).len);
    try testing.expectEqualStrings("cat", in.opsFor(7)[1].insert);
    try testing.expectEqual(@as(?Key, null), in.key);
    try testing.expectEqual(@as(u64, 0), state.sync_field);
    try testing.expectEqualStrings("cat", state.mirror.items);
}

test "Android IME gives the field the IME's caret after its text" {
    const testing = std.testing;
    const a = std.heap.c_allocator;
    var state: State = .{};
    defer state.deinit(a);
    var in: input.Input = .{};

    // Mid-paragraph edit: type "x" in "ab|cd".
    try state.mirror.appendSlice(a, "abcd");
    state.mirror_selection = ime_sync_model.caretAt(2);
    try testing.expect(stageRead(&state, 7, "abxcd", ime_sync_model.caretAt(3)));
    deliverPending(&state, &in);
    try testing.expectEqual(@as(usize, 2), in.opsFor(7).len);
    try testing.expectEqualStrings("x", in.opsFor(7)[1].insert);
    try testing.expectEqual(ime_sync_model.Selection{ .anchor = 2, .caret = 2 }, in.opsFor(7)[0].select);

    // Gboard suggestion mid-paragraph: "fery" → "ferry", caret after the word.
    in.clearEdges();
    state.mirror.clearRetainingCapacity();
    try state.mirror.appendSlice(a, "harbor fery dock");
    state.mirror_selection = ime_sync_model.caretAt(11);
    try testing.expect(stageRead(&state, 7, "harbor ferry dock", ime_sync_model.caretAt(12)));
    deliverPending(&state, &in);
    try testing.expectEqual(@as(usize, 3), in.opsFor(7).len);
    try testing.expectEqual(@as(usize, 12), in.opsFor(7)[2].select.caret);

    // Return splits a paragraph: the caret starts the new one.
    in.clearEdges();
    state.mirror.clearRetainingCapacity();
    try state.mirror.appendSlice(a, "red ferry");
    state.mirror_selection = ime_sync_model.caretAt(3);
    try testing.expect(stageRead(&state, 7, "red\n ferry", ime_sync_model.caretAt(4)));
    deliverPending(&state, &in);
    try testing.expectEqual(@as(usize, 2), in.opsFor(7).len);
    try testing.expectEqualStrings("\n", in.opsFor(7)[1].insert);
    try testing.expectEqual(ime_sync_model.Selection{ .anchor = 3, .caret = 3 }, in.opsFor(7)[0].select);

    // Select-word: selection only, no text replace.
    in.clearEdges();
    state.mirror.clearRetainingCapacity();
    try state.mirror.appendSlice(a, "red ferry dock");
    state.mirror_selection = ime_sync_model.caretAt(4);
    try testing.expect(stageRead(&state, 7, "red ferry dock", .{ .anchor = 4, .caret = 9 }));
    deliverPending(&state, &in);
    try testing.expectEqual(@as(usize, 1), in.opsFor(7).len);
    try testing.expectEqual(@as(usize, 4), in.opsFor(7)[0].select.anchor);
    try testing.expectEqual(@as(usize, 9), in.opsFor(7)[0].select.caret);
}

test "Android IME discards that editor's queued Backspace when Return moves focus" {
    const testing = std.testing;
    var state: State = .{ .keyboard_for = 2, .replaying = true };
    defer state.deinit(std.heap.c_allocator);
    try state.deferred_keys.appendSlice(std.heap.c_allocator, &.{
        .{ .field = 1, .event = .{ .code = 67, .device = 0, .meta = 0, .action = 0, .repeat = 0 } },
        .{ .event = .{ .code = 29, .device = 0, .meta = 0, .action = 0, .repeat = 0 } },
    });
    discardFieldSync(&state);
    try testing.expectEqual(@as(usize, 1), state.deferred_keys.items.len);
    try testing.expectEqual(@as(i32, 29), state.deferred_keys.items[0].event.code);
}
