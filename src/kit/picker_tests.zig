//! End-to-end picker fixtures using deterministic provider replies.
const std = @import("std");
const ui = @import("../ui/ui.zig");
const picker = @import("picker.zig");
const testing = std.testing;
const Id = picker.Id;

/// A whole picker on the helpers: fixture rows filtered by substring, a
/// provider that answers late, a disabled row, and a trigger focus returns to.
const Fixture = struct {
    const Row = struct { id: Id, label: []const u8, enabled: bool = true };
    const rows = [_]Row{
        .{ .id = 11, .label = "Art history" },
        .{ .id = 12, .label = "Café notebooks" },
        .{ .id = 13, .label = "Design references", .enabled = false },
        .{ .id = 14, .label = "日本語の資料" },
        .{ .id = 15, .label = "Music scores" },
        .{ .id = 16, .label = "Notebook archive" },
    };

    const Phase = enum { loading, failed, ready };
    const Reply = struct {
        revision: u64,
        ids: [rows.len]Id = undefined,
        count: usize = 0,
        failed: bool = false,
    };

    open: bool = false,
    trigger: u64 = 0,
    query: ui.TextBuffer = .{},
    composition: picker.Composition = .{},
    active: ?Id = null,
    chosen: ?Id = null,
    asked: u64 = 0,
    deferred: bool = false,
    pending: ?Reply = null,
    phase: Phase = .loading,
    ids: [rows.len]Id = undefined,
    count: usize = 0,

    fn deinit(f: *Fixture) void {
        f.query.deinit();
    }

    fn row(id: Id) Row {
        for (rows) |r| if (r.id == id) return r;
        unreachable;
    }

    fn ask(f: *Fixture) void {
        f.asked += 1;
        f.phase = .loading;
        f.count = 0;
        // The in-memory provider computes from the query as submitted. Tests
        // hold independent reply values and choose their delivery order.
        var reply: Reply = .{ .revision = f.asked };
        for (rows) |r| if (std.mem.indexOf(u8, r.label, f.query.text()) != null) {
            reply.ids[reply.count] = r.id;
            reply.count += 1;
        };
        if (f.deferred) f.pending = reply else f.accept(reply);
    }

    fn accept(f: *Fixture, reply: Reply) void {
        if (!f.open or reply.revision != f.asked) return;
        f.pending = null;
        f.phase = if (reply.failed) .failed else .ready;
        if (reply.failed) return;
        f.ids = reply.ids;
        f.count = reply.count;
    }

    fn close(f: *Fixture, c: *ui.Context) void {
        f.open = false;
        f.pending = null;
        c.focus = f.trigger;
        c.changed = true;
    }

    fn view(f: *Fixture, c: *ui.Context) void {
        const column = ui.div(c).column().wFull().p(12).gap(6);
        defer column.end();
        ui.key(c, "trigger");
        const trigger = ui.div(c).row().p(6).control();
        f.trigger = c.node(trigger.index).id;
        ui.access.describe(c, trigger.index, .{ .label = "Choose collection" });
        if (c.interact(trigger.index, .{ .focusable = !f.open }).clicked and !f.open) {
            f.open = true;
            f.query.clear();
            f.query.focus();
            f.active = null;
            f.ask();
        }
        ui.label(c, "Choose collection");
        trigger.end();
        if (!f.open) return;
        const ids = f.ids[0..f.count];
        const frame = f.composition.begin(c);
        if (frame.quiet()) if (picker.keys(c, .{ .consume = true })) |intent| switch (intent) {
            .next => _ = picker.step(&f.active, ids, .next, .wrap),
            .previous => _ = picker.step(&f.active, ids, .previous, .wrap),
            .activate => {
                if (f.phase == .failed) f.ask();
                if (f.phase == .ready) if (f.active) |id| if (row(id).enabled) {
                    f.chosen = id;
                    return f.close(c);
                };
            },
            .dismiss => return f.close(c),
        };
        const field = ui.textField(c, &f.query, .{ .placeholder = "Search collections", .width = .fill });
        const composition_change = f.composition.end(c, &f.query);
        if (!f.composition.active and (composition_change == .ended or field.changed)) f.ask();

        const available = f.phase == .ready and f.count != 0;
        if (!available) {
            const message = switch (f.phase) {
                .loading => "Loading",
                .failed => "Could not load collections",
                .ready => "No results",
            };
            const label = ui.div(c).row();
            ui.access.describe(c, label.index, .{ .role = .static_text, .label = message });
            ui.label(c, message);
            label.end();
            if (f.phase == .failed and ui.button(c, "Retry", .{}).clicked) {
                f.ask();
                f.query.focus();
                c.changed = true;
            }
            return;
        }
        const list = ui.div(c).column().wFull();
        defer list.end();
        ui.access.describe(c, list.index, .{ .role = .listbox, .label = "Collections" });
        ui.access.controls(c, f.query.last_id, c.node(list.index).id);
        _ = picker.reconcile(&f.active, f.ids[0..f.count], .first);
        for (f.ids[0..f.count]) |id| {
            const r = row(id);
            picker.rowKey(c, f.asked, id);
            const box = ui.div(c).row().p(6).wFull().control();
            defer box.end();
            ui.access.describe(c, box.index, .{ .role = .option, .label = r.label, .selected = f.active == id, .enabled = r.enabled });
            ui.label(c, r.label);
        }
    }
};

const Seen = struct { role: ui.access.Role, selected: bool, enabled: bool };

fn accessible(t: *ui.Tester, label: []const u8) !Seen {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |item| if (std.mem.eql(u8, item.label, label))
        return .{ .role = item.role, .selected = item.selected, .enabled = item.enabled };
    return error.MissingAccessibleElement;
}

test "keyboard only: open, filter, move, activate and return focus" {
    var f: Fixture = .{};
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    t.typeText("o");
    try testing.expectEqual(@as(usize, 4), f.count);
    try testing.expectEqual(@as(?Id, 11), f.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?Id, 12), f.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?Id, 11), f.active);
    const art = try accessible(&t, "Art history");
    try testing.expect(art.selected and art.role == .option);
    try testing.expect(!(try accessible(&t, "Music scores")).selected);
    try testing.expectEqual(t.ctx.focus, t.ctx.focused_text.?.id);
    t.key(.up);
    try testing.expectEqual(@as(?Id, 16), f.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 16), f.chosen);
    try testing.expect(!f.open);
    t.frame();
    try testing.expectEqual(f.trigger, t.ctx.focus);
}

test "a composed query waits for its commit; Escape dismisses and returns focus" {
    var f: Fixture = .{};
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    const before = f.asked;
    t.textOps(&.{.{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(f.composition.active);
    try testing.expectEqual(before, f.asked);
    // The keys that drive the input method are not picker keys.
    _ = t.shortcut(.{ .key = ui.Shortcut.enter });
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    try testing.expect(f.open and f.chosen == null);
    t.textOps(&.{.{ .insert = "日本" }});
    try testing.expect(!f.composition.active);
    try testing.expectEqualStrings("日本", f.query.text());
    try testing.expectEqual(@as(?Id, 14), f.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!f.open and f.chosen == null);
    t.frame();
    try testing.expectEqual(f.trigger, t.ctx.focus);
}

test "provider picker ignores a delivered stale reply and disabled results" {
    var f: Fixture = .{ .deferred = true };
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    f.accept(f.pending.?);
    t.frame();
    try testing.expectEqual(@as(usize, 6), f.count);
    t.typeText("e");
    const older = f.pending.?;
    t.typeText("s");
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(f.open and f.chosen == null);
    f.accept(f.pending.?);
    f.accept(older);
    t.frame();
    try testing.expectEqual(@as(usize, 2), f.count);
    try testing.expectEqual(@as(?Id, 13), f.active);
    try testing.expect(!(try accessible(&t, "Design references")).enabled);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(f.open and f.chosen == null);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expectEqual(@as(?Id, 15), f.chosen);
}

test "provider picker reports empty and failed queries and ignores a reply after Escape" {
    var f: Fixture = .{ .deferred = true };
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    var failure = f.pending.?;
    failure.failed = true;
    f.accept(failure);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Could not load collections")).role);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(f.pending.?.revision > failure.revision);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    failure = f.pending.?;
    failure.failed = true;
    f.accept(failure);
    t.frame();
    try t.clickText("Retry");
    try testing.expect(f.pending.?.revision > failure.revision);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
    t.typeText("zzzz");
    f.accept(f.pending.?);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "No results")).role);
    t.typeText("x");
    const closing = f.pending.?;
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!f.open);
    f.accept(closing);
    t.frame();
    try testing.expectEqual(f.trigger, t.ctx.focus);
    try testing.expectEqual(Fixture.Phase.loading, f.phase);
    try t.clickText("Choose collection");
    f.accept(closing);
    t.frame();
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading")).role);
}

test "picker applies plain characters before a same-frame activation" {
    var f: Fixture = .{};
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    t.typeText("o");
    try testing.expect(f.phase == .ready and f.active != null);
    t.ctx.input.chars = "e";
    try testing.expect(!t.shortcut(.{ .key = ui.Shortcut.enter }));
    try testing.expect(f.open and f.chosen == null);
    try testing.expectEqualStrings("oe", f.query.text());
}

test "picker applies deletion before a same-frame activation" {
    var f: Fixture = .{};
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, Fixture.view), .{ .width = 360, .height = 420 });
    defer t.deinit();
    try t.clickText("Choose collection");
    t.typeText("o");
    try testing.expect(f.phase == .ready and f.active != null);
    t.ctx.input.ops = &.{.{ .command = .delete_backward }};
    const consumed = t.shortcut(.{ .key = ui.Shortcut.enter });
    t.ctx.input.ops = &.{};
    try testing.expect(!consumed);
    try testing.expect(f.open and f.chosen == null);
    try testing.expectEqualStrings("", f.query.text());
}
