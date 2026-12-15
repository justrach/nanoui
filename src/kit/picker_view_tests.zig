//! Drawn picker: keyboard-only use, stale replies, Escape and focus
//! return, nested overlays, accessible roles, match spans, groups.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");
const picker = @import("picker.zig");
const testing = std.testing;
const Id = picker.Id;
const Item = picker.Item;
const Offer = picker.Offer;
const Match = picker.Match;

const Row = struct {
    id: Id,
    label: []const u8,
    subtitle: []const u8 = "",
    icon: []const u8 = "",
    group: []const u8 = "",
    enabled: bool = true,
};

const catalog = [_]Row{
    .{ .id = 11, .label = "Art history", .subtitle = "Survey", .icon = "book", .group = "Catalog" },
    .{ .id = 12, .label = "Café notebooks", .group = "Catalog" },
    .{ .id = 13, .label = "Design references", .enabled = false, .group = "Catalog" },
    .{ .id = 14, .label = "日本語の資料", .group = "Catalog" },
    .{ .id = 15, .label = "Music scores", .group = "Library" },
    .{ .id = 16, .label = "Notebook archive", .group = "Library" },
};

const inner_rows = [_]Item{
    .{ .id = 1, .label = "Inner one" },
    .{ .id = 2, .label = "Inner two" },
};

const Reply = struct {
    revision: u64,
    phase: picker.Phase = .ready,
    count: usize = 0,
    ids: [catalog.len]Id = undefined,
    error_message: []const u8 = "Could not load collections",
};

const InnerSrc = struct {
    pub fn poll(_: *InnerSrc, revision: u64, _: []const u8) Offer {
        return .{ .revision = revision, .phase = .ready, .items = &inner_rows };
    }
};

const Host = struct {
    session: picker.Session = .{},
    inner: picker.Session = .{},
    inner_src: InnerSrc = .{},
    trigger: u64 = 0,
    chosen: ?Id = null,
    inner_chosen: ?Id = null,
    deferred: bool = false,
    pending: ?Reply = null,
    stored: Reply = .{ .revision = 0, .phase = .loading },
    items: [catalog.len]Item = undefined,
    match_at: [catalog.len]Match = undefined,
    count: usize = 0,
    dialog: bool = false,

    fn deinit(h: *Host) void {
        h.session.deinit();
        h.inner.deinit();
    }

    fn fill(query: []const u8, revision: u64) Reply {
        var reply: Reply = .{ .revision = revision };
        for (catalog) |row| {
            if (query.len == 0 or std.mem.indexOf(u8, row.label, query) != null) {
                reply.ids[reply.count] = row.id;
                reply.count += 1;
            }
        }
        return reply;
    }

    fn rowOf(id: Id) Row {
        for (catalog) |row| if (row.id == id) return row;
        unreachable;
    }

    fn rebuild(h: *Host) void {
        const q = h.session.query.text();
        h.count = 0;
        if (h.stored.phase != .ready) return;
        for (h.stored.ids[0..h.stored.count]) |id| {
            const row = rowOf(id);
            var spans: []const Match = &.{};
            if (q.len > 0) if (std.ascii.findIgnoreCase(row.label, q)) |at| {
                h.match_at[h.count] = .{ .start = @intCast(at), .end = @intCast(at + q.len) };
                spans = h.match_at[h.count..][0..1];
            };
            h.items[h.count] = .{
                .id = row.id,
                .label = row.label,
                .subtitle = row.subtitle,
                .icon = row.icon,
                .group = row.group,
                .enabled = row.enabled,
                .matches = spans,
            };
            h.count += 1;
        }
    }

    fn offer(h: *Host, revision: u64) Offer {
        if (h.stored.revision != revision) return .{ .revision = revision, .phase = .loading };
        if (h.stored.phase != .ready) {
            return .{
                .revision = revision,
                .phase = h.stored.phase,
                .error_message = h.stored.error_message,
            };
        }
        h.rebuild();
        return .{ .revision = revision, .phase = .ready, .items = h.items[0..h.count] };
    }

    pub fn poll(h: *Host, revision: u64, query: []const u8) Offer {
        if (!h.deferred) {
            h.stored = fill(query, revision);
            return h.offer(revision);
        }
        if (h.pending == null or h.pending.?.revision != revision)
            h.pending = fill(query, revision);
        return h.offer(revision);
    }

    fn accept(h: *Host, reply: Reply) void {
        if (!h.session.open or reply.revision != h.session.asked) return;
        h.pending = null;
        h.stored = reply;
    }

    fn view(h: *Host, c: *ui.Context) void {
        if (c.shortcut(.{ .key = 'k', .cmd = true })) h.session.toggle(c);
        const root = ui.div(c).column().wFull().p(12).gap(8);
        defer root.end();
        ui.key(c, "trigger");
        const trigger = ui.div(c).row().p(6).control();
        h.trigger = c.node(trigger.index).id;
        ui.access.describe(c, trigger.index, .{ .label = "Choose collection" });
        if (c.interact(trigger.index, .{ .focusable = !h.session.open }).clicked and !h.session.open)
            h.session.show(c);
        ui.label(c, "Choose collection");
        trigger.end();

        switch (picker.draw(c, &h.inner, &h.inner_src, .{
            .id = "inner-picker",
            .placeholder = "Inner search",
            .list_label = "Inner results",
            .layer = 15,
            .footer = false,
        })) {
            .activate => |id| h.inner_chosen = id,
            else => {},
        }
        switch (picker.draw(c, &h.session, h, .{
            .placeholder = "Search collections",
            .list_label = "Collections",
            .empty_message = "No results",
            .loading_message = "Loading",
        })) {
            .activate => |id| h.chosen = id,
            else => {},
        }
        if (kit.dialog(c, "ask", &h.dialog, .{ .title = "Delete it?", .ok = "Delete" })) |d| {
            ui.text(c, "Dialog body", .{});
            _ = d.end();
        }
    }
};

fn accessible(t: *ui.Tester, label: []const u8) !ui.access.Element {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |el| if (std.mem.eql(u8, el.label, label)) return el;
    return error.MissingAccessibleElement;
}

fn setup(h: *Host, t: *ui.Tester) !void {
    h.* = .{};
    try t.init(testing.allocator, .init(h, Host.view), .{ .width = 420, .height = 520 });
    t.ctx.reduced_motion = true;
    t.frame();
}

test "keyboard only: open, filter, move, activate and return focus" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    t.key(.tab);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
    t.key(.enter);
    try testing.expect(h.session.open);
    try testing.expectEqual(ui.access.Role.listbox, (try accessible(&t, "Collections")).role);
    try testing.expectEqual(ui.access.Role.option, (try accessible(&t, "Art history")).role);
    try testing.expect((try accessible(&t, "Art history")).selected);
    t.typeText("o");
    t.frame();
    try testing.expectEqual(@as(?Id, 11), h.session.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?Id, 12), h.session.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?Id, 11), h.session.active);
    t.key(.up);
    try testing.expectEqual(@as(?Id, 16), h.session.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 16), h.chosen);
    try testing.expect(!h.session.open);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
}

test "shortcut opens the picker; filter, run and focus return stay on the keyboard" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    t.key(.tab);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
    try testing.expect(t.shortcut(.{ .key = 'k', .cmd = true }));
    try testing.expect(h.session.open);
    t.typeText("日本");
    t.frame();
    try testing.expectEqual(@as(?Id, 14), h.session.active);
    try testing.expectEqual(ui.access.Role.option, (try accessible(&t, "日本語の資料")).role);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 14), h.chosen);
    try testing.expect(!h.session.open);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
}

test "Escape dismisses, returns focus, and IME keys stay with the field" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    try t.clickText("Choose collection");
    t.frame();
    const asked = h.session.asked;
    t.textOps(&.{.{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(h.session.composition.active);
    try testing.expectEqual(asked, h.session.asked);
    _ = t.shortcut(.{ .key = ui.Shortcut.enter });
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    try testing.expect(h.session.open and h.chosen == null);
    t.textOps(&.{.{ .insert = "日本" }});
    try testing.expect(!h.session.composition.active);
    try testing.expectEqualStrings("日本", h.session.query.text());
    try testing.expectEqual(@as(?Id, 14), h.session.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!h.session.open and h.chosen == null);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
}

test "provider drops a stale reply; disabled rows do not run" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    h.deferred = true;
    try t.clickText("Choose collection");
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    h.accept(h.pending.?);
    t.frame();
    try testing.expectEqual(@as(?Id, 11), h.session.active);
    t.typeText("e");
    const older = h.pending.?;
    t.typeText("s");
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(h.session.open and h.chosen == null);
    h.accept(h.pending.?);
    h.accept(older);
    t.frame();
    try testing.expectEqual(@as(?Id, 13), h.session.active);
    try testing.expect(!(try accessible(&t, "Design references")).enabled);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(h.session.open and h.chosen == null);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 15), h.chosen);
}

test "empty, failed, Retry, and a reply after Escape is ignored" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    h.deferred = true;
    try t.clickText("Choose collection");
    var failure = h.pending.?;
    failure.phase = .failed;
    h.accept(failure);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Could not load collections")).role);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(h.pending.?.revision > failure.revision);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    failure = h.pending.?;
    failure.phase = .failed;
    h.accept(failure);
    t.frame();
    try t.clickText("Retry");
    try testing.expect(h.session.asked > failure.revision);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    t.typeText("zzzz");
    h.accept(h.pending.?);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "No results")).role);
    t.typeText("x");
    const closing = h.pending.?;
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!h.session.open);
    h.accept(closing);
    t.frame();
    try testing.expectEqual(h.trigger, t.ctx.focus);
    try t.clickText("Choose collection");
    h.accept(closing);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
}

test "Escape on a picker over a dialog leaves the dialog open" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    h.dialog = true;
    t.frame();
    try testing.expect(t.hasText("Delete it?"));
    h.session.show(&t.ctx);
    t.frame();
    try testing.expect(h.session.open);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!h.session.open);
    t.frame();
    try testing.expect(h.dialog);
    try testing.expect(t.hasText("Delete it?"));
}

test "nested picker: inner Escape restores the outer query field" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    try t.clickText("Choose collection");
    t.frame();
    h.inner.show(&t.ctx);
    t.frame();
    try testing.expect(h.inner.open and h.session.open);
    try testing.expect(t.hasText("Inner one"));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!h.inner.open);
    try testing.expect(h.session.open);
    t.frame();
    try testing.expectEqual(h.session.query.last_id, t.ctx.focus);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!h.session.open);
}

test "listbox names, groups, match spans and reduced motion settle idle" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    try t.clickText("Choose collection");
    t.frame();
    try testing.expectEqual(ui.access.Role.listbox, (try accessible(&t, "Collections")).role);
    const group = try accessible(&t, "Library");
    try testing.expectEqual(ui.access.Role.static_text, group.role);
    try testing.expect(group.header);
    t.typeText("note");
    t.frame();
    var found_span = false;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (tx.spans.len > 0) {
            found_span = true;
        },
        else => {},
    };
    try testing.expect(found_span);
    try testing.expect(!t.ctx.animating);
    const field = try accessible(&t, "Search collections");
    try testing.expectEqual(ui.access.Role.text_field, field.role);
    try testing.expect(field.controls != 0);
}

test "a press on a disabled row leaves the keyboard with the query field" {
    var h: Host = .{};
    var t: ui.Tester = undefined;
    try setup(&h, &t);
    defer {
        t.deinit();
        h.deinit();
    }
    try t.clickText("Choose collection");
    t.frame();
    try t.clickText("Design references");
    try testing.expect(h.session.open and h.chosen == null);
    try testing.expectEqual(h.session.query.last_id, t.ctx.focus);
    t.typeText("M");
    try testing.expectEqualStrings("M", h.session.query.text());
}

/// More rows than the list shows, filtered by the query.
const Long = struct {
    session: picker.Session = .{},
    items: [names.len]Item = undefined,
    chosen: ?Id = null,

    const names = blk: {
        @setEvalBranchQuota(20_000);
        var all: [30][]const u8 = undefined;
        for (&all, 0..) |*n, i| n.* = std.fmt.comptimePrint("Row {d:0>2}", .{i});
        break :blk all;
    };

    pub fn poll(l: *Long, revision: u64, query: []const u8) Offer {
        var n: usize = 0;
        for (names, 0..) |name, i| if (std.mem.indexOf(u8, name, query) != null) {
            l.items[n] = .{ .id = i, .label = name };
            n += 1;
        };
        return .{ .revision = revision, .items = l.items[0..n] };
    }

    fn view(l: *Long, c: *ui.Context) void {
        switch (picker.draw(c, &l.session, l, .{ .list_label = "Rows" })) {
            .activate => |id| l.chosen = id,
            else => {},
        }
    }

    fn start(l: *Long, t: *ui.Tester) !void {
        try t.init(testing.allocator, .init(l, Long.view), .{ .width = 420, .height = 520 });
        t.ctx.reduced_motion = true;
        l.open(t);
    }

    fn open(l: *Long, t: *ui.Tester) void {
        l.session.show(&t.ctx);
        t.settle(1);
    }
};

test "a pointer at rest on the list does not undo the keyboard" {
    var l: Long = .{};
    defer l.session.deinit();
    var t: ui.Tester = undefined;
    try l.start(&t);
    defer t.deinit();
    try testing.expectEqual(@as(?Id, 0), l.session.active);
    // A move takes the highlight, and the same frame shows it.
    try t.hoverText("Row 04");
    try testing.expectEqual(@as(?Id, 4), l.session.active);
    try testing.expect((try accessible(&t, "Row 04")).selected);
    try testing.expect(!(try accessible(&t, "Row 00")).selected);

    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    t.settle(1);
    try testing.expectEqual(@as(?Id, 5), l.session.active);
    // Moved within the row, which draws no frame of its own, before the key.
    t.ctx.input.mouse.x += 2;
    t.ctx.updateHot();
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    t.settle(1);
    try testing.expectEqual(@as(?Id, 6), l.session.active);

    // A query's rows come under the pointer: its first stays the choice.
    t.typeText("1");
    t.settle(1);
    try testing.expect(t.ctx.hot != 0);
    try testing.expectEqual(@as(?Id, 1), l.session.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 1), l.chosen);
    t.settle(1);

    // So does the first row of a picker opened under it.
    t.ctx.updateHot();
    l.open(&t);
    try testing.expectEqual(@as(?Id, 0), l.session.active);
}

fn expectInList(t: *ui.Tester, label: []const u8) !void {
    const list = (try accessible(t, "Rows")).rect;
    const r = t.findText(label) orelse return error.TextNotFound;
    try testing.expect(r.y >= list.y and r.y + r.h <= list.y + list.h);
}

test "the list scrolls to the row the keyboard highlights" {
    var l: Long = .{};
    defer l.session.deinit();
    var t: ui.Tester = undefined;
    try l.start(&t);
    defer t.deinit();
    const list = (try accessible(&t, "Rows")).rect;
    try testing.expect(t.findText("Row 29").?.y > list.y + list.h);
    for (1..Long.names.len) |i| {
        try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
        try testing.expectEqual(@as(?Id, i), l.session.active);
        try expectInList(&t, Long.names[i]);
    }
    // Round to the first row, and back to the last.
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try expectInList(&t, "Row 00");
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.up }));
    try expectInList(&t, "Row 29");
    for (0..12) |_| try testing.expect(t.shortcut(.{ .key = ui.Shortcut.up }));
    try expectInList(&t, "Row 17");
    // A query starts from its first row, and the list comes to rest.
    t.typeText("Row");
    t.settle(1);
    try testing.expectEqual(@as(?Id, 0), l.session.active);
    try expectInList(&t, "Row 00");
    try testing.expect(!t.ctx.animating);
}
