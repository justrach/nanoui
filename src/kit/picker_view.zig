//! A drawn picker on top of `picker.zig`: the gallery palette's overlay,
//! driven by a provider. The app ranks, searches and runs the chosen
//! action; this view owns the query (with IME), keyboard motion, empty /
//! loading / error / disabled states, Escape and focus return, and the
//! listbox semantics.
//!
//!     const ev = kit.picker.draw(c, &s, &provider, .{ .list_label = "Commands" });
//!     // provider.poll(revision, query) Offer — a mismatched revision is dropped.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const picker = @import("picker.zig");
const motion = ui.motion;

pub const Id = picker.Id;

/// Byte range in an item's `label` to highlight (a query match).
pub const Match = struct {
    start: u32,
    end: u32,
};

/// One result row. `id` is stable across filtering; `group` starts a
/// heading when it differs from the previous row.
pub const Item = struct {
    id: Id,
    label: []const u8,
    subtitle: []const u8 = "",
    icon: []const u8 = "",
    shortcut: []const u8 = "",
    group: []const u8 = "",
    matches: []const Match = &.{},
    enabled: bool = true,
};

pub const Phase = enum { loading, ready, failed };

/// What `provider.poll` returns this frame. `items` must live until `draw`
/// returns. A `revision` other than the session's current request is dropped.
pub const Offer = struct {
    revision: u64,
    phase: Phase = .ready,
    items: []const Item = &.{},
    error_message: []const u8 = "Could not load results",
};

pub const Options = struct {
    /// Motion and row-key salt; unique when two pickers share a window.
    id: []const u8 = "picker",
    placeholder: []const u8 = "Search",
    list_label: []const u8 = "Results",
    empty_message: []const u8 = "No results",
    loading_message: []const u8 = "Loading",
    retry_label: []const u8 = "Retry",
    width: f32 = 480,
    max_list_height: f32 = 280,
    /// Card layer; the scrim sits one below. Above `kit.dialog` (11).
    layer: u8 = 13,
    footer: bool = true,
    close_on_activate: bool = true,
};

pub const Event = union(enum) {
    none,
    /// A new request: `poll` this `revision` for `text` (and drop older).
    query: struct { revision: u64, text: []const u8 },
    activate: Id,
    dismiss,
};

/// Persistent state the app holds for one picker.
pub const Session = struct {
    open: bool = false,
    query: ui.TextBuffer = .{},
    composition: picker.Composition = .{},
    active: ?Id = null,
    return_focus: u64 = 0,
    /// The in-flight request; `poll` replies for another value are dropped.
    asked: u64 = 0,
    /// Last `asked` reported as `Event.query`.
    emitted: u64 = 0,
    opens: u32 = 0,
    /// Where the pointer was as `draw` last ran: only a move of it takes
    /// the highlight, not rows coming under one at rest.
    pointer: ui.Point = .{},
    /// The highlight moved other than by the pointer: the list scrolls to it
    /// once its row has been laid out.
    reveal: bool = false,

    pub fn deinit(s: *Session) void {
        s.query.deinit();
    }

    pub fn show(s: *Session, c: *ui.Context) void {
        if (s.open) return;
        s.open = true;
        s.opens +%= 1;
        s.return_focus = c.focus;
        s.query.clear();
        s.active = null;
        s.composition = .{};
        s.pointer = c.input.mouse;
        s.reveal = false;
        s.asked +%= 1;
        s.query.focus();
        c.changed = true;
    }

    pub fn toggle(s: *Session, c: *ui.Context) void {
        if (s.open) s.close(c) else s.show(c);
    }

    pub fn close(s: *Session, c: *ui.Context) void {
        if (!s.open) return;
        s.open = false;
        c.focus = s.return_focus;
        c.changed = true;
    }
};

/// Keys, query field, rows and states. Call before overlays that also
/// bind Escape (`kit.dialog`): layers put the card on top of them.
/// `provider.poll(revision, query)` is the app's search.
pub fn draw(c: *ui.Context, s: *Session, provider: anytype, opts: Options) Event {
    var ev: Event = .none;
    const was_open = s.open;
    // The pointer takes the highlight when it moves, but not in a frame of
    // the keyboard's: it may have moved within a row since the last frame.
    const pointing = !c.keyboard_modality and !std.meta.eql(s.pointer, c.input.mouse);
    s.pointer = c.input.mouse;
    if (s.open) {
        const first = take(s, provider.poll(s.asked, s.query.text()));
        ev = intents(c, s, first, opts);
    }
    const card = chrome(c, s, opts);
    if (was_open and !s.open and ev == .none) ev = .dismiss;
    const panel = card orelse return ev;
    defer panel.end();
    if (!s.open) return ev;

    const quiet = s.composition.begin(c).quiet();
    {
        const top = ui.div(c).row().wFull().px(14).py(10).gap(10).itemsCenter();
        defer top.end();
        ui.icon(c, "magnifyingglass", .{ .size = 14, .color = c.theme.muted });
        const tf = ui.textField(c, &s.query, .{
            .placeholder = opts.placeholder,
            .bare = true,
            .width = .fill,
            .size = 15,
        });
        const change = s.composition.end(c, &s.query);
        if (!s.composition.active and (change == .ended or tf.changed)) {
            s.asked +%= 1;
            s.active = null;
            ev = .{ .query = .{ .revision = s.asked, .text = s.query.text() } };
        }
        if (quiet and tf.submitted and !tf.changed and ev == .none) {
            ev = activate(c, s, take(s, provider.poll(s.asked, s.query.text())), opts);
        }
        if (kit.button(c, "Esc", .{ .variant = .ghost, .size = .xs }).clicked) {
            s.close(c);
            return .dismiss;
        }
    }
    if (!s.open) return ev;

    kit.separator(c, .{});
    const offer = take(s, provider.poll(s.asked, s.query.text()));
    body(c, s, offer, opts, pointing, &ev);
    if (opts.footer) footer(c);
    // A press on the card off the field (a row that stays, the footer) leaves
    // the keyboard with the field.
    if (s.open and c.input.pressed and c.focus == 0 and
        std.mem.findScalar(u64, c.hot_path.items, c.node(panel.index).id) != null)
    {
        s.query.focus();
        c.changed = true;
    }
    if (s.emitted != s.asked) {
        s.emitted = s.asked;
        if (ev == .none) ev = .{ .query = .{ .revision = s.asked, .text = s.query.text() } };
    }
    return ev;
}

fn take(s: *const Session, offer: Offer) Offer {
    if (offer.revision == s.asked) return offer;
    return .{ .revision = s.asked, .phase = .loading };
}

fn ready(s: *const Session, offer: Offer) []const Item {
    if (offer.revision != s.asked or offer.phase != .ready) return &.{};
    return offer.items;
}

fn intents(c: *ui.Context, s: *Session, offer: Offer, opts: Options) Event {
    if (!s.composition.begin(c).quiet()) return .none;
    const intent = picker.keys(c, .{ .consume = true }) orelse return .none;
    const items = ready(s, offer);
    const ids = idList(c, items);
    switch (intent) {
        .dismiss => {
            s.close(c);
            return .dismiss;
        },
        .next => {
            _ = picker.step(&s.active, ids, .next, .wrap);
            s.reveal = true;
            c.changed = true;
        },
        .previous => {
            _ = picker.step(&s.active, ids, .previous, .wrap);
            s.reveal = true;
            c.changed = true;
        },
        .activate => {
            if (offer.revision == s.asked and offer.phase == .failed) {
                s.asked +%= 1;
                return .{ .query = .{ .revision = s.asked, .text = s.query.text() } };
            }
            return activate(c, s, offer, opts);
        },
    }
    return .none;
}

fn activate(c: *ui.Context, s: *Session, offer: Offer, opts: Options) Event {
    const id = s.active orelse return .none;
    const item = find(ready(s, offer), id) orelse return .none;
    if (!item.enabled) return .none;
    ui.access.announce(c, item.label);
    if (opts.close_on_activate) s.close(c);
    return .{ .activate = id };
}

fn find(items: []const Item, id: Id) ?Item {
    for (items) |item| if (item.id == id) return item;
    return null;
}

fn idList(c: *ui.Context, items: []const Item) []const Id {
    if (items.len == 0) return &.{};
    const ids = c.alloc().alloc(Id, items.len) catch return &.{};
    for (items, 0..) |item, i| ids[i] = item.id;
    return ids;
}

fn chrome(c: *ui.Context, s: *Session, opts: Options) ?ui.Div {
    const tk = kit.tokens(c);
    const leave: motion.Transition = .{ .tween = .{ .duration = 0.14 } };
    const scrim_key = c.print("{s}-scrim", .{opts.id});
    if (motion.present(c, scrim_key, s.open, .{
        .initial = .{ .opacity = 0 },
        .exit = .{ .opacity = 0 },
        .transition = if (s.open) .{ .tween = .{ .duration = 0.14 } } else leave,
    })) |sf| {
        const bd = ui.div(c).fixed().offset(0, 0).w(c.size.w).h(c.size.h)
            .layer(opts.layer -| 1).bg(tk.overlay).occlude().motion(sf);
        const bit = bd.interaction();
        bd.end();
        if (bit.clicked and s.open) s.close(c);
    }
    const f = motion.present(c, opts.id, s.open, .{
        .initial = .{ .opacity = 0, .scale = 0.97, .y = -8 },
        .exit = .{ .opacity = 0, .scale = 0.97, .y = -8 },
        .transition = if (s.open) .{ .spring = motion.Spring.snappy } else leave,
    }) orelse return null;
    const th = c.theme;
    const w = @min(opts.width, @max(280, c.size.w - 32));
    const x = (c.size.w - w) / 2;
    const y = @max(44, c.size.h * 0.13);
    return ui.div(c).fixed().offset(x, y).w(w).layer(opts.layer).column().rounded(12)
        .bg(th.surface).border(th.border)
        .shadow(.{ .color = .{ .a = if (th.dark) 0.48 else 0.18 }, .blur = 28, .y = 10 })
        .clip().occlude().motion(f);
}

fn body(c: *ui.Context, s: *Session, offer: Offer, opts: Options, pointing: bool, ev: *Event) void {
    const th = c.theme;
    if (offer.phase == .failed) {
        message(c, offer.error_message);
        if (kit.button(c, opts.retry_label, .{ .variant = .secondary, .size = .sm }).clicked) {
            s.asked +%= 1;
            s.query.focus();
            ev.* = .{ .query = .{ .revision = s.asked, .text = s.query.text() } };
            c.changed = true;
        }
        return;
    }
    if (offer.phase == .loading) {
        message(c, opts.loading_message);
        return;
    }
    const items = offer.items;
    if (items.len == 0) {
        message(c, opts.empty_message);
        return;
    }

    // A new query's first row may be above where the list is scrolled to.
    if (picker.reconcile(&s.active, idList(c, items), .first)) s.reveal = true;
    ui.key(c, c.print("{s}-list-{d}", .{ opts.id, s.opens }));
    const list = ui.div(c).column().wFull().maxH(opts.max_list_height).scrollY().p(list_pad).gap(2);
    defer list.end();
    ui.access.describe(c, list.index, .{ .role = .listbox, .label = opts.list_label });
    ui.access.controls(c, s.query.last_id, c.node(list.index).id);

    var spot: ?Spot = null;
    var prev_group: []const u8 = "";
    for (items, 0..) |item, i| {
        var top: ?u64 = null;
        if (item.group.len > 0 and !std.mem.eql(u8, item.group, prev_group)) {
            top = heading(c, item.group);
            prev_group = item.group;
        }
        picker.rowKey(c, offer.revision, item.id);
        const hot = s.active == item.id;
        var row = ui.div(c).row().wFull().px(10).py(8).gap(10).rounded(8).itemsCenter().control();
        row = if (hot) row.bg(th.accent.alpha(0.14)) else row.hover(th.surface_hover);
        defer row.end();
        const row_id = c.node(row.index).id;
        if (hot) spot = .{ .top = top orelse row_id, .row = row_id };
        ui.access.describe(c, row.index, .{
            .role = .option,
            .label = item.label,
            .value = item.subtitle,
            .selected = hot,
            .enabled = item.enabled,
            .position = @intCast(i + 1),
            .set_size = @intCast(items.len),
        });
        const it = row.interaction();
        if (pointing and it.hovered and !hot) {
            s.active = item.id;
            // Drawn in this frame: no other need follow.
            c.changed = true;
        }
        if (row.clicked() and item.enabled) {
            ui.access.announce(c, item.label);
            ev.* = .{ .activate = item.id };
            if (opts.close_on_activate) s.close(c);
        }
        if (item.icon.len > 0)
            ui.icon(c, item.icon, .{ .size = 14, .frame = 18, .color = if (hot) th.accent else th.muted });
        {
            const col = ui.div(c).column().grow().gap(1);
            defer col.end();
            labelText(c, item, th);
            if (item.subtitle.len > 0)
                ui.text(c, item.subtitle, .{ .size = 11.5, .color = th.muted, .truncate = .ellipsis });
        }
        if (item.shortcut.len > 0) kit.kbd(c, item.shortcut);
        if (!item.enabled) c.node(row.index).style.opacity = 0.5;
    }
    if (s.reveal) if (spot) |at| {
        if (scrollTo(c, c.node(list.index).id, c.node(list.index + 1).id, at)) s.reveal = false else c.animationFrame();
    };
}

/// The space round the rows in the list.
const list_pad = 6;

/// The highlighted row, and the box its view starts at: its group's heading
/// when it is the first of one.
const Spot = struct { top: u64, row: u64 };

/// Scrolls `list` the least that shows `at` whole. Places are from the
/// list's first box, so they hold wherever it was scrolled to as last laid
/// out. False when a box hasn't been laid out yet.
fn scrollTo(c: *ui.Context, list: u64, first: u64, at: Spot) bool {
    const view = c.rects.get(list) orelse return false;
    const origin = c.rects.get(first) orelse return false;
    const top = c.rects.get(at.top) orelse return false;
    const row = c.rects.get(at.row) orelse return false;
    const from = top.y - origin.y;
    const to = row.y + row.h - origin.y + 2 * list_pad;
    const now = ui.scrollOffset(c, list, .y);
    if (from < now) {
        ui.setScrollOffset(c, list, .y, from);
    } else if (to > now + view.h) ui.setScrollOffset(c, list, .y, to - view.h);
    return true;
}

/// A group's heading; its box's id.
fn heading(c: *ui.Context, name: []const u8) u64 {
    const head = ui.div(c).row().wFull().px(10).pt(8).pb(2);
    defer head.end();
    ui.access.describe(c, head.index, .{ .role = .static_text, .label = name, .header = true, .level = 3 });
    ui.text(c, name, .{ .size = 11, .weight = .semibold, .color = c.theme.muted });
    return c.node(head.index).id;
}

fn message(c: *ui.Context, text: []const u8) void {
    const box = ui.div(c).wFull().p(16).itemsCenter().justifyCenter();
    defer box.end();
    ui.access.describe(c, box.index, .{ .role = .static_text, .label = text });
    ui.text(c, text, .{ .size = 13, .color = c.theme.muted });
}

fn labelText(c: *ui.Context, item: Item, th: ui.Theme) void {
    const style: ui.TextStyle = .{ .size = 13.5, .weight = .medium, .color = th.text };
    if (item.matches.len == 0) {
        ui.text(c, item.label, style);
        return;
    }
    const spans = c.alloc().alloc(ui.Span, item.matches.len) catch {
        ui.text(c, item.label, style);
        return;
    };
    const n: u32 = @intCast(item.label.len);
    for (item.matches, 0..) |m, i| {
        const start = @min(m.start, n);
        spans[i] = .{
            .start = start,
            .end = @max(start, @min(m.end, n)),
            .color = th.accent,
            .weight = .semibold,
        };
    }
    ui.richText(c, item.label, spans, style);
}

fn footer(c: *ui.Context) void {
    const th = c.theme;
    kit.separator(c, .{});
    const foot = ui.div(c).row().wFull().px(12).py(8).gap(12).itemsCenter().bg(th.background.alpha(0.55));
    defer foot.end();
    kit.kbd(c, "↑↓");
    ui.text(c, "Navigate", .{ .size = 11.5, .color = th.muted });
    kit.kbd(c, "↵");
    ui.text(c, "Run", .{ .size = 11.5, .color = th.muted });
    ui.spacer(c);
    kit.kbd(c, "Esc");
    ui.text(c, "Close", .{ .size = 11.5, .color = th.muted });
}

test {
    _ = @import("picker_view_tests.zig");
}
