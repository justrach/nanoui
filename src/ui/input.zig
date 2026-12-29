//! What one event brings, and what text editing keeps: keys, key
//! combinations offered to the view, text operations (typing, the input
//! method, selection, clipboard), the focused field as the input method
//! asks about it, where copied text goes, a field's editing state, and the
//! pointer and keys of this event.
const std = @import("std");
pub const Pen = @import("pen.zig").Pen;
const pen_samples = @import("pen_samples.zig");
const types = @import("types.zig");

pub const Key = enum { backspace, delete, insert, left, right, up, down, home, end, enter, tab, escape, page_up, page_down, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12 };

/// A key with modifiers, offered to the view before text editing sees it:
/// characters lowercase, other keys as `Shortcut.up` and the like.
pub const Shortcut = struct {
    key: u21,
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    /// The digit printed on the key, where its layout types something else
    /// there (AZERTY's `&` on the 1 key); 0 otherwise. `Context.shortcut`
    /// takes a binding for either, so Option+1 and Command+- both work.
    digit: u21 = 0,

    pub const up: u21 = 0xF700;
    pub const down: u21 = 0xF701;
    pub const left: u21 = 0xF702;
    pub const right: u21 = 0xF703;
    pub const escape: u21 = 0x1b;
    pub const tab: u21 = '\t';
    pub const enter: u21 = '\r';
    /// The Delete key above Return (backspace), and the forward delete.
    pub const backspace: u21 = 0x7f;
    pub const insert: u21 = 0xF727;
    pub const forward_delete: u21 = 0xF728;
    pub const home: u21 = 0xF729;
    pub const end: u21 = 0xF72B;
    pub const page_up: u21 = 0xF72C;
    pub const page_down: u21 = 0xF72D;

    /// Function key `n` (F1 is 1), as AppKit's code points have them.
    pub fn f(n: u8) u21 {
        return 0xF704 + @as(u21, n) - 1;
    }

    /// The shortcut key for a typed character, ignoring modifiers:
    /// ASCII lowered, and ⇧Tab's backtab (0x19) offered as Tab (Shift is set).
    pub fn keyOf(cp: u21) u21 {
        if (cp == 0x19) return tab;
        return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
    }

    /// The shortcut key for a named key (`up`, `home`, `enter` and the like);
    /// null for the keys that edit text and the function keys.
    pub fn forKey(k: Key) ?u21 {
        return switch (k) {
            .up => up,
            .down => down,
            .left => left,
            .right => right,
            .tab => tab,
            .escape => escape,
            .enter => enter,
            .page_up => page_up,
            .page_down => page_down,
            .home => home,
            .end => end,
            else => null,
        };
    }

    /// A combination as scripts write it: `cmd+shift+n`, `cmd+enter`,
    /// `escape`, `ctrl+tab`, `cmd+1`, `alt+up`.
    pub fn parse(text: []const u8) ?Shortcut {
        var s: Shortcut = .{ .key = 0 };
        var parts = std.mem.splitScalar(u8, text, '+');
        while (parts.next()) |p| {
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(p, "cmd")) s.cmd = true else if (eq(p, "ctrl")) s.ctrl = true else if (eq(p, "alt") or eq(p, "opt")) s.alt = true else if (eq(p, "shift")) s.shift = true else {
                const named = [_]struct { []const u8, u21 }{
                    .{ "enter", enter },        .{ "return", enter },  .{ "escape", escape },                .{ "esc", escape },
                    .{ "tab", tab },            .{ "up", up },         .{ "down", down },                    .{ "left", left },
                    .{ "right", right },        .{ "space", ' ' },     .{ "backspace", 0x7f },               .{ "delete", 0x7f },
                    .{ "plus", '+' },           .{ "home", home },     .{ "end", end },                      .{ "pageup", page_up },
                    .{ "pagedown", page_down }, .{ "insert", insert }, .{ "forwarddelete", forward_delete },
                };
                s.key = for (named) |n| {
                    if (eq(p, n[0])) break n[1];
                } else if (p.len >= 2 and (p[0] == 'f' or p[0] == 'F') and std.ascii.isDigit(p[1])) fkey: {
                    const n = std.fmt.parseInt(u8, p[1..], 10) catch return null;
                    if (n < 1 or n > 20) return null;
                    break :fkey f(n);
                } else blk: {
                    // One character, whole.
                    const len = std.unicode.utf8ByteSequenceLength(if (p.len > 0) p[0] else return null) catch return null;
                    if (len != p.len) return null;
                    break :blk std.unicode.utf8Decode(p) catch return null;
                };
                if (s.key < 128) s.key = std.ascii.toLower(@intCast(s.key));
            }
        }
        return if (s.key == 0) null else s;
    }

    /// As this platform has it: Command is Control off Apple's systems.
    pub fn native(s: Shortcut) Shortcut {
        if (@import("keys.zig").mac or !s.cmd) return s;
        var n = s;
        n.cmd = false;
        n.ctrl = true;
        return n;
    }
};

/// Origin of a ranged replacement so widgets and custom editors can filter or audit edits.
pub const Source = enum { edit, spelling, autocorrect, service, writing_tools };

/// Replace UTF-8 bytes `[start, end)` with `text`, guarded by optional stale-state checks.
pub const Replacement = struct {
    start: usize,
    end: usize,
    text: []const u8,
    expected_revision: ?u64 = null,
    expected_text: ?[]const u8 = null,
    source: Source = .edit,
};

/// A screen reader set the selection in a published document.
pub const A11ySelect = struct {
    id: u64,
    anchor_paragraph: u64,
    anchor: usize,
    caret_paragraph: u64,
    caret: usize,
};

/// What text input does to the focused text, in AppKit's terms: typed or
/// pasted text, an input method's composition, and editing commands.
pub const TextOp = union(enum) {
    insert: []const u8,
    /// Text being composed (underlined). The selection is in UTF-8 bytes
    /// relative to the start of this text.
    set_marked: struct { text: []const u8, sel_start: usize, sel_len: usize },
    unmark,
    /// A selection set from outside (iOS's text input): byte offsets.
    select: struct { anchor: usize, caret: usize },
    /// A ranged replacement from spelling, autocorrect, Services, or Writing Tools.
    replace_range: Replacement,
    command: Command,
};

pub const Command = enum {
    delete_backward,
    delete_forward,
    delete_word_backward,
    delete_to_line_start,
    delete_word_forward,
    delete_to_line_end,
    move_left,
    move_right,
    move_word_left,
    move_word_right,
    move_line_start,
    move_line_end,
    select_left,
    select_right,
    select_word_left,
    select_word_right,
    select_line_start,
    select_line_end,
    select_all,
    /// A line up or down: a multiline field's; a single line's start or end.
    move_up,
    move_down,
    select_up,
    select_down,
    insert_newline,
    /// Option-Return, Shift-Return: a new line in a multiline field.
    insert_line_break,
    insert_tab,
    insert_backtab,
    cancel,
    copy,
    cut,
    move_paragraph_start,
    move_paragraph_end,
    move_paragraph_backward,
    move_paragraph_forward,
    select_paragraph_start,
    select_paragraph_end,
    select_paragraph_backward,
    select_paragraph_forward,
    delete_to_paragraph_start,
    delete_to_paragraph_end,
    move_doc_start,
    move_doc_end,
    select_doc_start,
    select_doc_end,
};

/// The focused text field as the last frame left it, for the input
/// method's questions between frames. Offsets are bytes.
pub const FocusedText = struct {
    id: u64,
    text: []const u8,
    caret: usize,
    anchor: usize,
    marked: ?[2]usize,
    /// The wrapping geometry used by the text area for visual commands.
    area: ?struct { style: types.TextStyle, width: f32 } = null,
    /// Where the caret is drawn, in view points.
    caret_rect: types.Rect,
    /// While composing: where the input method's selected clause (or the
    /// marked text) starts, in view points, for its candidate window.
    clause_rect: ?types.Rect = null,
    /// The selection's two ends in order, line-tall, when it has one.
    ends: ?[2]types.Rect = null,
    /// A viewport that can hide selection handles without losing their geometry.
    selection_viewport: ?types.Rect = null,
    /// Optional hit target for a document editor that exposes a separate
    /// focused text ID to the input method.
    selection_hit: ?u64 = null,
    /// The editor handles a touch hold and drag on its existing selection.
    carry_selection: bool = false,
    /// Platform text services contract (range geometry, hit testing, revision, capabilities).
    services: @import("text_services.zig").Callbacks = .{},
    /// The style the text is drawn in (its color set), and the built-in
    /// field's visual lines in it: for range geometry and text attributes
    /// (`access_range`). A password field and a custom editor may publish a
    /// style without lines.
    style: ?types.TextStyle = null,
    lines: ?TextLines = null,
    /// Misspelled UTF-8 ranges in `text`, sorted and bounded. Empty for passwords.
    misspellings: []const @import("text_services.zig").ByteRange = &.{},

    /// Whether this hit belongs to the field or its separate selection surface.
    pub fn ownsHit(f: FocusedText, hit: u64) bool {
        return hit != 0 and (hit == f.id or hit == f.selection_hit);
    }
};

/// Bytes `range` of box `id`'s text, to scroll into its text view at the
/// view's `edge` (UI Automation's ScrollIntoView). A range already in view
/// stays where it is; one taller than the view keeps its start in view.
pub const TextReveal = struct {
    id: u64,
    range: @import("text_services.zig").ByteRange,
    edge: enum { top, bottom } = .top,
};

/// A field's visual lines as the frame laid them out: each line's bytes,
/// drawn `line_height` below the one before, from `origin` (in view points,
/// the field's scroll taken off). `lines` is the frame's memory: it lasts
/// until the next frame.
pub const TextLines = struct {
    lines: []const @import("textfield_lines.zig").Line,
    origin: types.Point,
    line_height: f32,
    /// The line the caret is drawn on: where two lines share its byte, the
    /// first after End (a text area's `wrap_end`), else the second.
    caret_line: usize = 0,
};

/// Where copied text goes: the system's clipboard, or the Tester's own.
pub const Clipboard = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (ctx: ?*anyopaque, text: []const u8) void = systemWrite,

    fn systemWrite(_: ?*anyopaque, s: []const u8) void {
        @import("../platform.zig").clipboardWrite(s);
    }
};

pub const TextDrag = struct {
    pending: bool = false,
    dragging: bool = false,
    origin: types.Point = .{},
    drop_at: usize = 0,
};

/// A text field's editing state, kept across frames.
pub const EditState = struct {
    caret: usize = 0,
    anchor: usize = 0,
    marked: ?[2]usize = null,
    scroll_x: f32 = 0,
    /// A text area's vertical scroll.
    scroll_y: f32 = 0,
    /// Had the focus in the last frame: gaining it may select all.
    had_focus: bool = false,
    blink: @import("caret.zig").Blink = .{},
    /// Pressed in the field: dragging extends the selection.
    selecting: bool = false,
    drag_text: TextDrag = .{},
    /// The horizontal goal for consecutive vertical moves in a text area.
    vertical_goal: ?f32 = null,
    /// The cursor is at the previous row's end when two rows share this byte.
    wrap_end: ?usize = null,
    /// Emacs's and Vim's keys (keymap.zig) and the undo history.
    keys: KeyState = .{},
    undo: @import("undo.zig").History = .{},

    /// Without what only a focused field has: a draft, a drag, a selection
    /// under way. A field that left the view kept them, so one the view
    /// gives the focus starts from here too.
    pub fn unfocus(e: *EditState) void {
        e.marked = null;
        e.selecting = false;
        e.had_focus = false;
        e.drag_text = .{};
        e.vertical_goal = null;
        e.wrap_end = null;
    }
};

/// What Emacs's and Vim's keys remember between events.
pub const KeyState = struct {
    /// What was killed or yanked, newest first: ^Y and p put back the
    /// first, M-y the ones before it.
    ring: [4][256]u8 = undefined,
    ring_len: [4]u16 = @splat(0),
    ring_count: u8 = 0,
    /// The last command killed (the next kill joins it), or put back
    /// [from, to) from ring entry `yank_at` (M-y swaps it for an older one).
    last_kill: bool = false,
    yanked: ?[2]usize = null,
    yank_at: u8 = 0,
    /// Emacs's mark (C-Space): the region is from it to the caret.
    mark: ?usize = null,
    /// Vim: normal or visual mode (where visual began); a count, an
    /// operator (d c y) and its count, a key waiting for the next one
    /// (f F t T r g, i a after an operator); the last f F t T and its char.
    vim_normal: bool = false,
    vim_visual: bool = false,
    vim_anchor: usize = 0,
    vim_count: u16 = 0,
    vim_op: u8 = 0,
    vim_op_count: u16 = 0,
    vim_prefix: u8 = 0,
    vim_find: [2]u8 = .{ 0, 0 },
};

/// The pointer button of a press: clicks, presses and double clicks are
/// the left one's; `right_clicked` and `middle_clicked` the others'.
pub const Button = enum { left, right, middle };

/// Where a scroll gesture is: a trackpad's fingers, then its momentum.
pub const ScrollPhase = enum { none, began, changed, ended, momentum };

/// What a drag and drop delivered, valid during the frame it arrives in.
pub const Drop = struct {
    point: types.Point,
    urls: []const []const u8 = &.{},
    text: []const u8 = "",
};

pub const Swipe = struct { owner: u64, at: types.Point, dx: f32 };

pub const Input = struct {
    /// Persistent host activation, not an event edge. Inactive windows sleep.
    window_active: bool = true,
    mouse: types.Point = .{ .x = -1e6, .y = -1e6 },
    down: bool = false,
    /// The button went down / up in this event.
    pressed: bool = false,
    released: bool = false,
    /// The pointer stream ended without a release (for example, a drag
    /// replaced by a pinch). A pending edit can roll back instead of landing.
    pointer_cancelled: bool = false,
    /// Which button the last press was.
    button: Button = .left,
    /// The pointer is a pen (a tablet's, a pen display's, an Apple
    /// Pencil): its pressure, tilt and buttons at `mouse`. Null for a
    /// mouse, a trackpad or a finger. State, not an edge: it holds until
    /// the next pointer event says otherwise. Filled on macOS, Windows and
    /// iOS.
    pen: ?Pen = null,
    /// Host state: the pen in proximity is its eraser end (macOS reports
    /// it once, as the pen comes near).
    pen_eraser_near: bool = false,
    /// Every point the pen passed since the last frame, oldest first, the
    /// latest at `mouse`: on iOS each touch's coalesced samples (an Apple
    /// Pencil's 240 a second), on macOS and Windows a sample per event.
    /// Stroke through them rather than from frame to frame. An edge.
    pen_samples: pen_samples.Trail = .{},
    /// Where the system expects the pen next (iOS's predicted touches):
    /// draw them ahead of the stroke to hide latency, and drop them when
    /// the next frame comes. An edge.
    pen_predicted: pen_samples.Predicted = .{},
    /// Samples already reported whose estimated force or angles came in
    /// (iOS), matched by `Sample.estimate`. An edge.
    pen_revised: pen_samples.Revised = .{},
    /// An Apple Pencil's double-tap or squeeze in this event.
    pen_gesture: ?pen_samples.Gesture = null,
    /// The user's "Only Draw with Apple Pencil" (iOS): a canvas then leaves
    /// fingers to scroll and select. State.
    pen_only_drawing: bool = false,
    /// The secondary button went down in this event: the right one, or a
    /// Control-click on the Mac. It isn't a press (`pressed` stays false):
    /// it asks for a box's context menu (`Div.secondaryClicked`).
    secondary: bool = false,
    click_count: u32 = 0,
    scroll: types.Point = .{},
    scroll_phase: ScrollPhase = .none,
    /// The wheel's deltas are a trackpad's points, not a mouse's lines.
    precise: bool = false,
    /// The modifier keys alone changed in this event.
    mods_changed: bool = false,
    /// Where a drag from another app (links, files, text) is over the view.
    drag_over: ?types.Point = null,
    /// What was dropped in this event (`Context.dropAt`).
    drop: ?Drop = null,
    /// VoiceOver's AXIncrement (+1) / AXDecrement (−1) on box `id`.
    a11y_step: ?struct { id: u64, dir: i8 } = null,
    /// VoiceOver activated box `id` (a double tap): its `interact` reports
    /// a click wherever the pointer is.
    a11y_press: u64 = 0,
    /// An assistive client asked to show a range of a text (`TextReveal`).
    a11y_reveal: ?TextReveal = null,
    /// A screen reader set the selection in a published document (`access.document`).
    a11y_select: ?A11ySelect = null,
    /// A pinch in this event (two fingers on a touch screen, a trackpad's
    /// magnify): how much it scaled by (1: none), about `mouse`.
    zoom: f32 = 1,
    /// How far two fingers moved together in this event.
    pan: types.Point = .{},
    swipe: ?Swipe = null,
    key: ?Key = null,
    /// Text typed or pasted in this event.
    chars: []const u8 = "",
    /// Text input operations of this event, for the focused text field.
    ops: []const TextOp = &.{},
    /// A deferred edit belongs to this field. Zero uses the ordinary focus routing.
    ops_field: u64 = 0,
    /// The text field that took this event's keyboard input (`takeKeys`).
    keys_taken_by: u64 = 0,
    /// A key combination offered in this event (`Context.shortcut`).
    shortcut: ?Shortcut = null,
    /// A key let go in this event, named as `shortcut` names keys
    /// (characters lowered, `Shortcut.left`, `Shortcut.f(n)`), with the
    /// modifiers held then. Only where `Context.key_up_supported` says
    /// the host reports them (macOS, Windows); the modifier keys alone
    /// come as `mods_changed`. A key let go while the window doesn't have
    /// the keyboard is not seen: `keys_released` says so instead.
    key_up: ?Shortcut = null,
    /// Native releases wait here until a real view build consumes them.
    /// A nested message loop must not overwrite the current frame's edge.
    pending_key_ups: std.ArrayList(Shortcut) = .empty,
    /// Every key held has gone somewhere else: the window lost the
    /// keyboard (another window or app became key, a menu or a modal
    /// loop took the keys), so their key-ups will not come here. A view
    /// that tracks held keys from `key_up` lets them all go; the
    /// modifiers read up. Hosts ask for it with `releaseKeys`.
    keys_released: bool = false,
    /// Set by `releaseKeys`: the next frame begins with `keys_released`
    /// (one being built is built again), whenever the host asked.
    keys_release_pending: bool = false,
    /// This event's key press (`key`, `shortcut`, `chars`) is the system's
    /// auto-repeat of a held key.
    repeat: bool = false,
    shift: bool = false,
    cmd: bool = false,
    ctrl: bool = false,
    /// Option on the Mac, Alt elsewhere: held with this event's key.
    alt: bool = false,

    /// The key that adds to a selection with a click: Command on the
    /// Mac, Control elsewhere.
    pub fn adding(i: Input) bool {
        return if (comptime @import("keys.zig").mac) i.cmd else i.ctrl;
    }

    /// The host lost the keyboard: the next frame's `keys_released`.
    pub fn releaseKeys(i: *Input) void {
        i.pending_key_ups.clearRetainingCapacity();
        i.shift = false;
        i.cmd = false;
        i.ctrl = false;
        i.alt = false;
        i.keys_release_pending = true;
    }

    pub fn queueKeyUp(i: *Input, gpa: std.mem.Allocator, key_up: Shortcut) void {
        // If an edge cannot be kept, reset held keys rather than latch one.
        i.pending_key_ups.append(gpa, key_up) catch i.releaseKeys();
    }

    pub fn pendingKeys(i: *const Input) bool {
        return i.pending_key_ups.items.len > 0 or i.keys_release_pending;
    }

    /// Only a build, not the native callback, spends a queued release.
    pub fn beginKeys(i: *Input) void {
        i.keys_released = i.keys_released or i.keys_release_pending;
        i.keys_release_pending = false;
        if (i.pending_key_ups.items.len > 0) i.key_up = i.pending_key_ups.orderedRemove(0);
    }

    /// Keyboard activity, including IME text operations and offered shortcuts.
    pub fn hasKeyboardInput(i: Input) bool {
        return i.key != null or i.chars.len > 0 or i.ops.len > 0 or i.shortcut != null;
    }

    pub fn opsFor(i: *const Input, field: u64) []const TextOp {
        return if (i.ops_field == 0 or i.ops_field == field) i.ops else &.{};
    }

    /// What the pen said since the last frame waits for one the view builds.
    pub fn pendingPen(i: *const Input) bool {
        return i.pen_samples.len > 0 or i.pen_revised.len > 0 or i.pen_gesture != null;
    }

    /// The pen's points are no stroke's: its touch scrolled, or stopped a fling.
    pub fn dropPenPath(i: *Input) void {
        i.pen_samples.clear();
        i.pen_predicted.clear();
    }

    /// The focused text field `field` takes this event's key, typed text and
    /// operations, before it reads them. Where another field took them
    /// earlier in this build and the focus has moved here since, they are
    /// spent, as in `Context.focusId`. Operations sent to one field
    /// (`ops_field`) stay that field's.
    pub fn takeKeys(i: *Input, field: u64) void {
        if (i.keys_taken_by != 0 and i.keys_taken_by != field) {
            i.key = null;
            i.chars = "";
            if (i.ops_field == 0) i.ops = &.{};
        } else if (i.key != null or i.chars.len > 0 or i.opsFor(field).len > 0) {
            i.keys_taken_by = field;
        }
    }

    pub fn clearEdges(i: *Input) void {
        i.pressed = false;
        i.released = false;
        i.pointer_cancelled = false;
        i.secondary = false;
        i.pen_samples.clear();
        i.pen_predicted.clear();
        i.pen_revised.clear();
        i.pen_gesture = null;
        i.scroll = .{};
        i.scroll_phase = .none;
        i.mods_changed = false;
        i.drop = null;
        i.a11y_step = null;
        i.a11y_press = 0;
        i.a11y_reveal = null;
        i.a11y_select = null;
        i.zoom = 1;
        i.pan = .{};
        i.swipe = null;
        i.key = null;
        i.chars = "";
        i.ops = &.{};
        i.ops_field = 0;
        i.keys_taken_by = 0;
        i.shortcut = null;
        i.key_up = null;
        i.keys_released = false;
        i.repeat = false;
    }
};

test "Shortcut.parse handles insert key" {
    const s = Shortcut.parse("insert").?;
    try std.testing.expectEqual(Shortcut.insert, s.key);
    try std.testing.expect(!s.ctrl and !s.shift);
}

test "Input.takeKeys spends what another field took" {
    var i: Input = .{ .key = .backspace, .chars = "a", .ops = &.{.unmark} };
    // The field that took them may read them again; the next one gets none.
    i.takeKeys(7);
    i.takeKeys(7);
    try std.testing.expect(i.key == .backspace and i.chars.len == 1 and i.opsFor(7).len == 1);
    i.takeKeys(8);
    try std.testing.expect(i.key == null and i.chars.len == 0 and i.opsFor(8).len == 0);

    // The next event is anyone's, and an empty one is nobody's.
    i.clearEdges();
    i.takeKeys(7);
    i.chars = "b";
    i.takeKeys(8);
    try std.testing.expectEqualStrings("b", i.chars);

    // Operations sent to field 8 are not field 7's to take, nor to spend.
    i.clearEdges();
    i.key = .left;
    i.ops = &.{.unmark};
    i.ops_field = 8;
    i.takeKeys(7);
    i.takeKeys(8);
    try std.testing.expect(i.key == null and i.opsFor(8).len == 1);
}
