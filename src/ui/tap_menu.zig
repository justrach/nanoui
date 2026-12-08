//! What a tap does to the edit menu on a touch screen, as iOS's own text views
//! do: a tap on the selection keeps it and shows or hides its menu, a tap
//! where the caret already is shows the menu for it (Paste, Select All), and
//! a tap that selects words (a double tap's second) shows theirs.
//! Any other tap presses as before. Platform-free; a host asks it as a finger
//! lands and lifts (`ios/selecting.zig`, `android/edit_menu.zig`).
const types = @import("types.zig");
const handles = @import("handles.zig");
const Context = @import("context.zig").Context;

/// The focused field's caret: which field, and its two ends.
pub const Caret = struct { id: u64, caret: usize, anchor: usize };

/// What the host does with the menu after a tap.
pub const Menu = enum { none, show };

/// Further than this from where it landed, points, the finger did not tap.
pub const drift: f32 = 10;

pub fn distance(a: types.Point, b: types.Point) f32 {
    return @max(@abs(a.x - b.x), @abs(a.y - b.y));
}

/// How far a finger went from where it landed: the furthest any point of
/// its path took it, a handle's drag and the point it lifted at included.
pub const Travel = struct {
    from: types.Point = .{},
    far: f32 = 0,

    pub fn begin(p: types.Point) Travel {
        return .{ .from = p };
    }

    pub fn to(t: *Travel, p: types.Point) void {
        t.far = @max(t.far, distance(t.from, p));
    }
};

pub fn within(rects: []const types.Rect, p: types.Point) bool {
    for (rects) |r| if (r.contains(p)) return true;
    return false;
}

pub fn nearCaret(r: types.Rect, p: types.Point) bool {
    return @abs(p.x - r.x) <= drift and p.y >= r.y - drift and p.y <= r.y + r.h + drift;
}

pub const Tap = struct {
    /// The finger landed on the selection: it presses nothing.
    on_selection: bool = false,
    /// The menu was up when the finger landed.
    menu_was_up: bool = false,
    /// The caret before the finger landed, when the field had no selection.
    before: ?Caret = null,

    /// A finger landed at `p`. True when it lands on the selection and must
    /// not press: the selection stays.
    pub fn landed(t: *Tap, e: ?handles.Ends, p: types.Point, menu_up: bool, caret: ?Caret) bool {
        const on = if (e) |ends| inside(ends, p) else false;
        // With a selection on screen, the field's caret is not the page's.
        const collapsed = e == null and if (caret) |k| k.caret == k.anchor else false;
        t.* = .{ .on_selection = on, .menu_was_up = menu_up, .before = if (collapsed) caret else null };
        return on;
    }

    /// The finger lifted, having moved `moved` points at most from where it
    /// landed; `caret` is the field's caret after the tap's frame.
    pub fn lifted(t: *Tap, moved: f32, caret: ?Caret) Menu {
        const tap = t.*;
        t.* = .{};
        if (moved > drift) return .none;
        // From a caret to words selected (a double tap's second tap): their
        // menu, as iOS shows one after the word it selects.
        if (tap.before != null) if (caret) |a| if (a.caret != a.anchor) return .show;
        // A tap shows what was hidden; one on the menu's own target hides it.
        if (tap.menu_was_up) return .none;
        if (tap.on_selection) return .show;
        const b = tap.before orelse return .none;
        const a = caret orelse return .none;
        return if (a.id == b.id and a.caret == b.caret and a.anchor == b.anchor) .show else .none;
    }

    /// The finger lifted from a handle it took, having moved `moved` points.
    /// A drag shows the menu over the new selection; a tap on it shows or
    /// hides it, as one on the selection does.
    pub fn handleLifted(t: *Tap, moved: f32) Menu {
        const up = t.menu_was_up;
        t.* = .{};
        return if (moved <= drift and up) .none else .show;
    }
};

/// A finger landed at `p`, before it takes a handle: the pointer goes there
/// and `t` learns what it landed on. True when it is on the selection and
/// must not press. A field's selection and caret count only with the
/// finger on the field, its selection hit target, or the focused control: beside a selection
/// over lines, a button is pressed, as is one under the caret's reach.
/// Without a field, the page's selected spans, over nothing interactive.
pub fn landedOn(t: *Tap, c: *Context, p: types.Point, menu_up: bool) bool {
    c.input.mouse = p;
    c.updateHot();
    if (c.focused_text) |f| {
        // The raw ends: the hit target keeps the tap inside the visible editor.
        const in_field = f.ownsHit(c.hot) or (c.hot != 0 and c.hot == c.focus);
        const ends: ?handles.Ends = if (f.ends) |e| .{ .start = e[0], .end = e[1] } else null;
        const caret: ?Caret = if (in_field and ends == null and nearCaret(f.caret_rect, p))
            .{ .id = f.id, .caret = f.caret, .anchor = f.anchor }
        else
            null;
        return t.landed(if (in_field) ends else null, p, menu_up, caret);
    }
    const on = c.hot == 0 and within(c.selection.selected_lines.items, p);
    t.* = .{ .on_selection = on, .menu_was_up = menu_up };
    return on;
}

/// Whether `p` is on the selection between its two ends: on the first line
/// after its start, on the last before its end, any line between.
pub fn inside(e: handles.Ends, p: types.Point) bool {
    const s = e.start orelse return false;
    const n = e.end orelse return false;
    if (p.y < s.y or p.y > n.y + n.h) return false;
    if (s.y == n.y) return p.x >= @min(s.x, n.x) and p.x <= @max(s.x, n.x);
    if (p.y < s.y + s.h and p.x < s.x) return false;
    if (p.y >= n.y and p.x > n.x) return false;
    return true;
}

/// What the menu points at, so it sits above or below and not over it: the
/// selection's lines from its start to its end, or else the caret.
pub fn target(e: ?handles.Ends, caret: ?types.Rect) ?types.Rect {
    const ends = e orelse return caret;
    const a = ends.start orelse return ends.end orelse caret;
    const b = ends.end orelse return a;
    const x0 = @min(a.x, b.x);
    const x1 = @max(a.x, b.x);
    return .{ .x = x0, .y = a.y, .w = x1 - x0, .h = b.y + b.h - a.y };
}

/// What the edit menu offers, as iOS's `canPerformAction:` decides it: a
/// host that draws its own menu's items asks it (`android/edit_menu.zig`).
pub const Items = struct {
    cut: bool = false,
    copy: bool = false,
    paste: bool = false,
    select_all: bool = false,

    pub fn none(i: Items) bool {
        return !(i.cut or i.copy or i.paste or i.select_all);
    }
};

/// The focused field, for its menu. `selected`: it has a selection, its own
/// or, in a document editor, its ends over paragraphs.
pub const Field = struct { selected: bool, password: bool, has_text: bool };

/// Cut and Copy over a field's selection, not a password's; Paste with text
/// to paste; Select All with text to select. No field: Copy, over the page's.
pub fn items(field: ?Field, page_selected: bool, clip_has_text: bool) Items {
    const f = field orelse return .{ .copy = page_selected };
    const out = f.selected and !f.password;
    return .{ .cut = out, .copy = out, .paste = clip_has_text, .select_all = f.has_text };
}

/// A menu the system shows and takes down on its own thread: each one shown
/// has a serial, so word of an older one going leaves the newer one up.
pub const Shown = struct {
    serial: u32 = 0,
    /// What the menu up points at; null when none is up.
    at: ?types.Rect = null,

    pub fn up(m: Shown) bool {
        return m.at != null;
    }

    /// A menu goes up pointing at `at`: its serial.
    pub fn show(m: *Shown, at: types.Rect) u32 {
        m.serial +%= 1;
        m.at = at;
        return m.serial;
    }

    /// The host takes it down.
    pub fn hide(m: *Shown) void {
        m.at = null;
    }

    /// The system says the menu with `serial` went.
    pub fn gone(m: *Shown, serial: u32) void {
        if (serial == m.serial) m.at = null;
    }

    /// Whether what the menu up points at moved (new text, a scroll, the
    /// keyboard): it goes then, as iOS's host takes its menu down.
    pub fn moved(m: Shown, now: ?types.Rect) bool {
        const was = m.at orelse return false;
        const r = now orelse return true;
        return r.x != was.x or r.y != was.y;
    }
};

const testing = @import("std").testing;

const line_h: f32 = 20;
fn rect(x: f32, y: f32) types.Rect {
    return .{ .x = x, .y = y, .w = 2, .h = line_h };
}
/// "milk" selected on one line, from x 50 to 90, y 100 to 120.
const word: handles.Ends = .{ .start = rect(50, 100), .end = rect(90, 100) };
/// From x 50 on the line at y 100 to x 30 on the line at y 140.
const lines: handles.Ends = .{ .start = rect(50, 100), .end = rect(30, 140) };

test "tap menu: a point is on a selection between its ends" {
    try testing.expect(inside(word, .{ .x = 70, .y = 110 }));
    try testing.expect(!inside(word, .{ .x = 40, .y = 110 }));
    try testing.expect(!inside(word, .{ .x = 100, .y = 110 }));
    try testing.expect(!inside(word, .{ .x = 70, .y = 95 }));
    try testing.expect(!inside(word, .{ .x = 70, .y = 125 }));
    // Over lines: past the start on the first, anywhere between, before the end on the last.
    try testing.expect(inside(lines, .{ .x = 200, .y = 110 }));
    try testing.expect(!inside(lines, .{ .x = 40, .y = 110 }));
    try testing.expect(inside(lines, .{ .x = 5, .y = 130 }));
    try testing.expect(inside(lines, .{ .x = 20, .y = 150 }));
    try testing.expect(!inside(lines, .{ .x = 40, .y = 150 }));
    // An end out of view: not known to be on it.
    try testing.expect(!inside(.{ .start = rect(50, 100) }, .{ .x = 70, .y = 110 }));
}

test "tap menu: a tap on the selection keeps it and shows its menu, again hides it" {
    var t: Tap = .{};
    try testing.expect(t.landed(word, .{ .x = 70, .y = 110 }, false, null));
    try testing.expectEqual(Menu.show, t.lifted(0, null));
    // The menu is up: the next tap on the selection hides it, still keeping it.
    try testing.expect(t.landed(word, .{ .x = 70, .y = 110 }, true, null));
    try testing.expectEqual(Menu.none, t.lifted(0, null));
}

test "tap menu: a tap off the selection presses and shows nothing" {
    var t: Tap = .{};
    try testing.expect(!t.landed(word, .{ .x = 200, .y = 110 }, false, null));
    try testing.expectEqual(Menu.none, t.lifted(0, null));
    try testing.expect(!t.landed(null, .{ .x = 70, .y = 110 }, false, null));
    try testing.expectEqual(Menu.none, t.lifted(0, null));
}

test "tap menu: a finger that moves off its spot is no tap" {
    var t: Tap = .{};
    _ = t.landed(word, .{ .x = 70, .y = 110 }, false, null);
    try testing.expectEqual(Menu.none, t.lifted(drift + 1, null));
}

test "tap menu: a tap where the caret already is shows the menu" {
    var t: Tap = .{};
    const at: Caret = .{ .id = 7, .caret = 4, .anchor = 4 };
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, at);
    try testing.expectEqual(Menu.show, t.lifted(0, at));
    // The caret moved, or went to another field: no menu.
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, at);
    try testing.expectEqual(Menu.none, t.lifted(0, .{ .id = 7, .caret = 9, .anchor = 9 }));
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, at);
    try testing.expectEqual(Menu.none, t.lifted(0, .{ .id = 8, .caret = 4, .anchor = 4 }));
    // No field focused before: the tap focuses it, no menu.
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, null);
    try testing.expectEqual(Menu.none, t.lifted(0, at));
    // With the menu up, the tap hides it.
    _ = t.landed(null, .{ .x = 70, .y = 110 }, true, at);
    try testing.expectEqual(Menu.none, t.lifted(0, at));
}

test "tap menu: a tap that selects words, as a double tap's second does, shows the menu" {
    var t: Tap = .{};
    const at: Caret = .{ .id = 7, .caret = 4, .anchor = 4 };
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, at);
    try testing.expectEqual(Menu.show, t.lifted(0, .{ .id = 7, .caret = 9, .anchor = 2 }));
    // The second tap landing as the menu of the first goes: still shown.
    _ = t.landed(null, .{ .x = 70, .y = 110 }, true, at);
    try testing.expectEqual(Menu.show, t.lifted(0, .{ .id = 7, .caret = 9, .anchor = 2 }));
    // A drag that selects is no tap.
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, at);
    try testing.expectEqual(Menu.none, t.lifted(30, .{ .id = 7, .caret = 9, .anchor = 2 }));
}

test "tap menu: a field's selection is not a caret to tap on" {
    var t: Tap = .{};
    const sel: Caret = .{ .id = 7, .caret = 4, .anchor = 9 };
    _ = t.landed(null, .{ .x = 70, .y = 110 }, false, sel);
    try testing.expectEqual(Menu.none, t.lifted(0, sel));
}

test "tap menu: the menu points at the whole selection, or the caret" {
    // One line: from its start to its end.
    try testing.expectEqual(types.Rect{ .x = 50, .y = 100, .w = 40, .h = line_h }, target(word, null).?);
    // Lines: from the top of the first to the bottom of the last, across both ends.
    try testing.expectEqual(types.Rect{ .x = 30, .y = 100, .w = 20, .h = 60 }, target(lines, null).?);
    // An end out of view: the one in view.
    try testing.expectEqual(rect(50, 100), target(.{ .start = rect(50, 100) }, null).?);
    // No selection: the caret, or nothing.
    try testing.expectEqual(rect(7, 8), target(null, rect(7, 8)).?);
    try testing.expect(target(null, null) == null);
}

test "tap menu: a handle dragged shows the menu; tapped, it shows or hides it" {
    var t: Tap = .{};
    // On a short word the handles' reach covers it: a tap there takes one.
    _ = t.landed(word, .{ .x = 70, .y = 110 }, true, null);
    try testing.expectEqual(Menu.none, t.handleLifted(0));
    _ = t.landed(word, .{ .x = 70, .y = 110 }, false, null);
    try testing.expectEqual(Menu.show, t.handleLifted(0));
    _ = t.landed(word, .{ .x = 70, .y = 110 }, true, null);
    try testing.expectEqual(Menu.show, t.handleLifted(drift + 1));
}

test "tap menu: a handle dragged away and back still shows the menu" {
    var t: Tap = .{};
    var went = Travel.begin(.{ .x = 50, .y = 110 });
    _ = t.landed(word, .{ .x = 50, .y = 110 }, true, null);
    went.to(.{ .x = 90, .y = 150 });
    went.to(.{ .x = 52, .y = 111 });
    try testing.expectEqual(@as(f32, 40), went.far);
    try testing.expectEqual(Menu.show, t.handleLifted(went.far));
    // Lifted far from where it landed, with no move heard between.
    var lift = Travel.begin(.{ .x = 50, .y = 110 });
    lift.to(.{ .x = 50, .y = 140 });
    _ = t.landed(word, .{ .x = 50, .y = 110 }, true, null);
    try testing.expectEqual(Menu.show, t.handleLifted(lift.far));
    // A handle only tapped with the menu up: the menu stays hidden.
    var still = Travel.begin(.{ .x = 50, .y = 110 });
    still.to(.{ .x = 53, .y = 112 });
    _ = t.landed(word, .{ .x = 50, .y = 110 }, true, null);
    try testing.expectEqual(Menu.none, t.handleLifted(still.far));
}

test "tap menu: under a selection over paragraphs the field's own caret is no caret" {
    var t: Tap = .{};
    // A document editor mirrors one paragraph: its caret and anchor can meet
    // while the selection runs over others.
    const at: Caret = .{ .id = 7, .caret = 4, .anchor = 4 };
    _ = t.landed(lines, .{ .x = 300, .y = 150 }, false, at);
    try testing.expectEqual(Menu.none, t.lifted(0, at));
}

test "tap menu: what the menu offers a field's selection, its caret, the page's" {
    const sel: Field = .{ .selected = true, .password = false, .has_text = true };
    try testing.expectEqual(Items{ .cut = true, .copy = true, .paste = true, .select_all = true }, items(sel, false, true));
    try testing.expectEqual(Items{ .cut = true, .copy = true, .select_all = true }, items(sel, false, false));
    // A caret: Paste and Select All.
    const at: Field = .{ .selected = false, .password = false, .has_text = true };
    try testing.expectEqual(Items{ .paste = true, .select_all = true }, items(at, false, true));
    // A password's selection is not copied out.
    const secret: Field = .{ .selected = true, .password = true, .has_text = true };
    try testing.expectEqual(Items{ .paste = true, .select_all = true }, items(secret, false, true));
    // An empty field with nothing to paste: no menu.
    const empty: Field = .{ .selected = false, .password = false, .has_text = false };
    try testing.expect(items(empty, false, false).none());
    // No field: the page's selection is copied.
    try testing.expectEqual(Items{ .copy = true }, items(null, true, true));
    try testing.expect(items(null, false, true).none());
}

test "tap menu: a dismissal heard late is no dismissal of the menu shown since" {
    var m: Shown = .{};
    try testing.expect(!m.up());
    const first = m.show(rect(50, 100));
    try testing.expect(m.up());
    m.hide();
    const second = m.show(rect(50, 100));
    // The first menu's going is heard after the second came: it stays up.
    m.gone(first);
    try testing.expect(m.up());
    m.gone(second);
    try testing.expect(!m.up());
}

test "tap menu: a shown menu goes when what it points at moves" {
    var m: Shown = .{};
    try testing.expect(!m.moved(rect(50, 100)));
    _ = m.show(rect(50, 100));
    try testing.expect(!m.moved(rect(50, 100)));
    try testing.expect(m.moved(rect(50, 140)));
    try testing.expect(m.moved(null));
}

test "tap menu: a caret tap stays close to the visible caret" {
    const caret = rect(50, 100);
    try testing.expect(nearCaret(caret, .{ .x = 55, .y = 110 }));
    try testing.expect(!nearCaret(caret, .{ .x = 70, .y = 110 }));
    try testing.expect(!nearCaret(caret, .{ .x = 50, .y = 140 }));
}

test "tap menu: page taps require a visible selected span" {
    const visible: []const types.Rect = &.{.{ .x = 30, .y = 140, .w = 80, .h = 20 }};
    try testing.expect(within(visible, .{ .x = 70, .y = 150 }));
    try testing.expect(!within(visible, .{ .x = 250, .y = 150 }));
    try testing.expect(!within(visible, .{ .x = 70, .y = 120 }));
}
