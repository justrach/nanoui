//! Asynchronous `kit.picker` provider example: a deterministic in-memory
//! provider models loading, empty, error/retry, disabled rows, stale-revision
//! filtering, IME composition safety, and focus restoration back to the trigger.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const picker = nanoui.kit.picker;

const Entry = struct { id: picker.Id, key: []const u8, label: []const u8, disabled: bool = false };
const entries = [_]Entry{
    .{ .id = 10, .key = "art", .label = "Art history" },
    .{ .id = 11, .key = "coffee", .label = "Café notebooks" },
    .{ .id = 12, .key = "design", .label = "Design archive (locked)", .disabled = true },
    .{ .id = 13, .key = "japan", .label = "日本語の資料" },
    .{ .id = 14, .key = "music", .label = "Music scores" },
};

fn matches(label: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    if (query.len > label.len) return false;
    var i: usize = 0;
    while (i + query.len <= label.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(label[i..][0..query.len], query)) return true;
    }
    return false;
}

fn indexById(id: picker.Id) ?usize {
    for (entries, 0..) |entry, i| if (entry.id == id) return i;
    return null;
}

const Delivery = struct {
    picker: ?*AsyncPicker = null,
    revision: u64 = 0,

    fn fire(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Delivery = @ptrCast(@alignCast(ctx.?));
        const s = self.picker orelse {
            std.heap.c_allocator.destroy(self);
            return;
        };
        s.unlinkJob(self);
        s.deliver(self.revision, s.shouldAutoFail());
        if (s.window) |win| win.redraw();
        std.heap.c_allocator.destroy(self);
    }
};

const AsyncPicker = struct {
    const Phase = enum { idle, loading, ready, empty, failed };

    allocator: std.mem.Allocator,
    window: ?*nanoui.Window = null,
    auto_schedule: bool = true,
    open: bool = false,
    phase: Phase = .idle,
    retried: bool = false,
    revision: u64 = 0,
    result_revision: u64 = 0,
    pending_query: []u8 = &.{},
    error_message: []const u8 = "",
    query: ui.TextBuffer = .{},
    composition: picker.Composition = .{},
    trigger: u64 = 0,
    selected: ?picker.Id = null,
    chosen: ?picker.Id = null,
    results: [entries.len]picker.Id = undefined,
    count: usize = 0,
    jobs: std.ArrayList(*Delivery) = .empty,

    fn deinit(s: *AsyncPicker) void {
        for (s.jobs.items) |job| job.picker = null;
        s.jobs.deinit(s.allocator);
        s.allocator.free(s.pending_query);
        s.query.deinit();
    }

    fn unlinkJob(s: *AsyncPicker, target: *Delivery) void {
        for (s.jobs.items, 0..) |job, i| if (job == target) {
            _ = s.jobs.swapRemove(i);
            return;
        };
    }

    fn shouldAutoFail(s: *const AsyncPicker) bool {
        return std.ascii.eqlIgnoreCase(s.pending_query, "err") and !s.retried;
    }

    fn request(s: *AsyncPicker, text: []const u8) void {
        const copy = s.allocator.dupe(u8, text) catch return;
        s.allocator.free(s.pending_query);
        s.pending_query = copy;
        s.revision +%= 1;
        s.phase = .loading;
        s.error_message = "";
        s.count = 0;
        s.selected = null;
        if (!s.auto_schedule or s.window == null) return;
        const job = std.heap.c_allocator.create(Delivery) catch return;
        job.* = .{ .picker = s, .revision = s.revision };
        s.jobs.append(s.allocator, job) catch {
            std.heap.c_allocator.destroy(job);
            return;
        };
        nanoui.App.after(45, job, Delivery.fire);
    }

    fn deliver(s: *AsyncPicker, rev: u64, force_fail: bool) void {
        if (!s.open or rev != s.revision) return;
        s.result_revision = rev;
        s.count = 0;
        if (force_fail) {
            s.selected = null;
            s.phase = .failed;
            s.error_message = "Could not load catalog results";
            return;
        }
        for (entries) |entry| if (matches(entry.label, s.pending_query)) {
            s.results[s.count] = entry.id;
            s.count += 1;
        };
        s.phase = if (s.count == 0) .empty else .ready;
        _ = picker.reconcile(&s.selected, s.results[0..s.count], .first);
    }

    fn retry(s: *AsyncPicker) void {
        s.retried = true;
        s.request(s.query.text());
    }

    fn show(s: *AsyncPicker, c: *ui.Context) void {
        s.open = true;
        s.retried = false;
        s.query.clear();
        s.selected = null;
        s.composition = .{};
        s.query.focus();
        s.request("");
        c.changed = true;
    }

    fn close(s: *AsyncPicker, c: *ui.Context) void {
        s.open = false;
        s.revision +%= 1;
        s.phase = .idle;
        s.count = 0;
        s.selected = null;
        c.focus = s.trigger;
        c.changed = true;
    }

    fn choose(s: *AsyncPicker, c: *ui.Context, id: picker.Id) void {
        const idx = indexById(id) orelse return;
        if (entries[idx].disabled) return;
        s.chosen = id;
        ui.access.announce(c, entries[idx].label);
        s.close(c);
    }

    fn closed(ctx: *anyopaque, _: *nanoui.Window) void {
        const s: *AsyncPicker = @ptrCast(@alignCast(ctx));
        for (s.jobs.items) |job| job.picker = null;
        s.window = null;
    }

    fn view(s: *AsyncPicker, c: *ui.Context) void {
        c.focus_ring = .{ .color = c.theme.accent };
        const column = ui.div(c).column().wFull().p(18).gap(10);
        defer column.end();
        ui.label(c, "Async Catalog");
        {
            ui.key(c, "open async catalog");
            const trigger = ui.div(c).row().p(14).rounded(6).bg(c.theme.surface).control();
            defer trigger.end();
            s.trigger = c.node(trigger.index).id;
            if (s.open) ui.access.hide(c, trigger.index) else ui.access.describe(c, trigger.index, .{ .label = "Browse catalog" });
            if (c.interact(trigger.index, .{ .focusable = !s.open }).clicked and !s.open) s.show(c);
            ui.label(c, "Browse catalog");
        }
        if (s.chosen) |id| if (indexById(id)) |idx| ui.label(c, entries[idx].label);
        if (!s.open) {
            if (c.shortcut(.{ .key = 'k', .cmd = true })) s.show(c);
            return;
        }

        const frame = s.composition.begin(c);
        const query_focused = c.focus != 0 and c.focus == s.query.last_id;
        if (frame.quiet()) if (picker.keys(c, .{ .activate = query_focused, .consume = true })) |intent| switch (intent) {
            .dismiss => return s.close(c),
            .activate => switch (s.phase) {
                .failed => return s.retry(),
                .ready => if (s.selected) |id| if (indexById(id)) |idx| if (!entries[idx].disabled) return s.choose(c, id),
                else => {},
            },
            .next => if (s.phase == .ready) {
                _ = picker.step(&s.selected, s.results[0..s.count], .next, .wrap);
            },
            .previous => if (s.phase == .ready) {
                _ = picker.step(&s.selected, s.results[0..s.count], .previous, .wrap);
            },
        };

        const result = ui.textField(c, &s.query, .{ .placeholder = "Filter catalog (try \"zzz\" or \"err\")", .width = .fill });
        const field = s.query.last_id;
        const comp = s.composition.end(c, &s.query);
        if ((result.changed or comp == .ended) and !s.composition.active and !std.mem.eql(u8, s.query.text(), s.pending_query)) {
            s.retried = false;
            s.request(s.query.text());
        }

        switch (s.phase) {
            .idle => {},
            .loading => ui.label(c, "Loading results..."),
            .empty => ui.label(c, "No matching items"),
            .failed => {
                ui.label(c, s.error_message);
                ui.key(c, "retry");
                const retry_btn = ui.div(c).row().p(12).rounded(6).bg(c.theme.surface).control();
                defer retry_btn.end();
                ui.access.describe(c, retry_btn.index, .{ .label = "Retry" });
                if (c.interact(retry_btn.index, .{ .focusable = true }).clicked) s.retry();
                ui.label(c, "Retry");
            },
            .ready => {
                const results = ui.div(c).column().wFull().gap(8);
                defer results.end();
                ui.access.describe(c, results.index, .{ .role = .listbox, .label = "Catalog results" });
                ui.access.controls(c, field, c.node(results.index).id);
                for (s.results[0..s.count]) |id| {
                    const idx = indexById(id) orelse continue;
                    const entry = entries[idx];
                    picker.rowKey(c, s.result_revision, id);
                    const row = ui.div(c).row().p(12).wFull().rounded(6)
                        .bg(if (id == s.selected) c.theme.accent.alpha(0.18) else c.theme.surface).control();
                    defer row.end();
                    ui.access.describe(c, row.index, .{
                        .role = .option,
                        .label = entry.label,
                        .selected = id == s.selected,
                        .enabled = !entry.disabled,
                    });
                    if (c.interact(row.index, .{ .focusable = !entry.disabled }).clicked and !entry.disabled) {
                        s.choose(c, id);
                    }
                    ui.label(c, entry.label);
                }
            },
        }

        ui.key(c, "cancel");
        const cancel = ui.div(c).row().p(12).rounded(6).bg(c.theme.surface).control();
        defer cancel.end();
        ui.access.describe(c, cancel.index, .{ .label = "Cancel" });
        if (c.interact(cancel.index, .{ .focusable = true }).clicked) s.close(c);
        ui.label(c, "Cancel");
    }
};

pub fn main(init: std.process.Init) !void {
    var state: AsyncPicker = .{ .allocator = init.gpa };
    defer state.deinit();
    const app = try nanoui.App.create(init, .{ .name = "Async Picker" });
    defer app.destroy();
    state.window = try app.newWindow(.{
        .title = "Async Picker",
        .width = 520,
        .height = 460,
        .content = .{ .view = .init(&state, AsyncPicker.view) },
        .on_close = .{ .ctx = &state, .func = AsyncPicker.closed },
    });
    try app.run();
}

const testing = std.testing;

fn accessible(t: *ui.Tester, label: []const u8) !ui.access.Element {
    var tree: std.ArrayList(ui.access.Element) = .empty;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |item| if (std.mem.eql(u8, item.label, label)) return item;
    return error.MissingAccessibleElement;
}

test "async picker loads results, ignores disabled activation and restores focus on choice" {
    var s: AsyncPicker = .{ .allocator = testing.allocator, .auto_schedule = false };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, AsyncPicker.view), .{ .width = 400, .height = 460 });
    defer t.deinit();

    try t.clickText("Browse catalog");
    try testing.expect(s.open and s.phase == .loading);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Loading results...")).role);

    s.deliver(s.revision, false);
    t.settle(0.1);
    try testing.expect(s.phase == .ready);
    try testing.expectEqual(@as(usize, 5), s.count);
    try testing.expectEqual(@as(?picker.Id, 10), s.selected);
    const locked = try accessible(&t, "Design archive (locked)");
    try testing.expectEqual(ui.access.Role.option, locked.role);
    try testing.expect(!locked.enabled);

    // Move onto the disabled row (12): Enter must keep the picker open.
    t.key(.down);
    t.key(.down);
    try testing.expectEqual(@as(?picker.Id, 12), s.selected);
    t.key(.enter);
    t.settle(0.1);
    try testing.expect(s.open and s.chosen == null);

    // Move onto enabled row 13 (日本語の資料) and activate: focus returns to trigger.
    t.key(.down);
    try testing.expectEqual(@as(?picker.Id, 13), s.selected);
    t.key(.enter);
    t.settle(0.1);
    try testing.expect(!s.open);
    try testing.expectEqual(@as(?picker.Id, 13), s.chosen);
    try testing.expectEqual(s.trigger, t.ctx.focus);
}

test "async picker ignores stale reply revisions" {
    var s: AsyncPicker = .{ .allocator = testing.allocator, .auto_schedule = false };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, AsyncPicker.view), .{ .width = 400, .height = 460 });
    defer t.deinit();

    try t.clickText("Browse catalog");
    const first_rev = s.revision;
    t.typeText("music");
    const second_rev = s.revision;
    try testing.expect(second_rev > first_rev and s.phase == .loading);

    // Late first reply cannot replace the newer request.
    s.deliver(first_rev, false);
    t.frame();
    try testing.expect(s.phase == .loading);
    try testing.expectEqual(@as(usize, 0), s.count);

    s.deliver(second_rev, false);
    t.frame();
    try testing.expect(s.phase == .ready);
    try testing.expectEqual(@as(usize, 1), s.count);
    try testing.expectEqual(@as(?picker.Id, 14), s.selected);
    s.deliver(first_rev, true);
    t.frame();
    try testing.expect(s.phase == .ready);
}

test "async picker shows empty and failed states and recovers via Retry" {
    var s: AsyncPicker = .{ .allocator = testing.allocator, .auto_schedule = false };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, AsyncPicker.view), .{ .width = 400, .height = 460 });
    defer t.deinit();

    try t.clickText("Browse catalog");
    t.typeText("zzz");
    s.deliver(s.revision, false);
    t.frame();
    try testing.expect(s.phase == .empty);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "No matching items")).role);

    t.key(.backspace);
    t.key(.backspace);
    t.key(.backspace);
    t.typeText("art");
    const fail_rev = s.revision;
    s.deliver(fail_rev, true);
    t.frame();
    try testing.expect(s.phase == .failed);
    try testing.expectEqual(ui.access.Role.static_text, (try accessible(&t, "Could not load catalog results")).role);

    try t.clickText("Retry");
    try testing.expect(s.revision > fail_rev and s.phase == .loading);
    s.deliver(s.revision, false);
    t.frame();
    try testing.expect(s.phase == .ready);
    try testing.expectEqual(@as(usize, 1), s.count);
    try testing.expectEqual(@as(?picker.Id, 10), s.selected);
}

test "async picker Escape invalidates pending replies and restores focus" {
    var s: AsyncPicker = .{ .allocator = testing.allocator, .auto_schedule = false };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, AsyncPicker.view), .{ .width = 400, .height = 460 });
    defer t.deinit();

    try t.clickText("Browse catalog");
    const pending_rev = s.revision;
    t.key(.escape);
    t.settle(0.1);
    try testing.expect(!s.open);
    try testing.expectEqual(s.trigger, t.ctx.focus);
    s.deliver(pending_rev, false);
    t.frame();
    try testing.expect(!s.open and s.chosen == null);
    try testing.expectEqual(@as(usize, 0), s.count);
}

test "async picker suppresses navigation, activation and Escape during IME composition" {
    var s: AsyncPicker = .{ .allocator = testing.allocator, .auto_schedule = false };
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, AsyncPicker.view), .{ .width = 400, .height = 460 });
    defer t.deinit();

    try t.clickText("Browse catalog");
    s.deliver(s.revision, false);
    t.frame();
    const initial = s.selected;

    t.textOps(&.{.{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(s.composition.active);
    t.key(.down);
    _ = t.shortcut(.{ .key = ui.Shortcut.enter });
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    t.frame();
    try testing.expect(s.open and s.chosen == null);
    try testing.expectEqual(initial, s.selected);
    try testing.expect(s.composition.active);

    t.textOps(&.{.{ .insert = "日本" }});
    try testing.expect(!s.composition.active);
    try testing.expectEqualStrings("日本", s.query.text());
    s.deliver(s.revision, false);
    t.frame();
    try testing.expectEqual(@as(usize, 1), s.count);
    t.key(.enter);
    t.settle(0.1);
    try testing.expect(!s.open);
    try testing.expectEqual(@as(?picker.Id, 13), s.chosen);
    try testing.expectEqual(s.trigger, t.ctx.focus);
}
