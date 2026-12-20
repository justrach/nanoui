//! Platform-free listbox selection transition tracking for screen readers.
//! Detects when a listbox's active option changes across accessibility frames
//! while suppressing duplicate announcements when filtering rebuilds row keys
//! or redraws idle frames.
const std = @import("std");
const access = @import("access.zig");
const ui = @import("ui.zig");
const picker = @import("../kit/picker.zig");

pub const Change = struct {
    container: u64,
    option: u64,
    label: []const u8,
    position: u32,
    set_size: u32,
    enabled: bool,
};

pub const Tracker = struct {
    const max_containers = 8;

    const Entry = struct {
        container: u64 = 0,
        option: u64 = 0,
        label_hash: u64 = 0,
    };

    entries: [max_containers]Entry = @splat(.{}),
    len: usize = 0,

    pub fn reset(t: *Tracker) void {
        t.len = 0;
    }

    /// Updates tracked listboxes from `elements` and returns at most one
    /// selection transition to announce or publish to platform UIA/AX.
    pub fn update(t: *Tracker, elements: []const access.Element) ?Change {
        var next: [max_containers]Entry = @splat(.{});
        var next_len: usize = 0;
        var reported: ?Change = null;

        for (elements) |box| {
            if (box.role != .listbox) continue;
            if (next_len >= max_containers) break;
            const chosen = selectedOption(elements, box.id);
            const opt_id: u64 = if (chosen) |opt| opt.id else 0;
            const lh: u64 = if (chosen) |opt| labelHash(opt.label) else 0;

            if (reported == null) if (chosen) |opt| {
                if (t.find(box.id)) |prev| {
                    if (prev.option != 0 and prev.label_hash != lh) {
                        reported = .{
                            .container = box.id,
                            .option = opt.id,
                            .label = opt.label,
                            .position = opt.position,
                            .set_size = opt.set_size,
                            .enabled = opt.enabled,
                        };
                    }
                }
            };

            next[next_len] = .{
                .container = box.id,
                .option = opt_id,
                .label_hash = lh,
            };
            next_len += 1;
        }

        @memcpy(t.entries[0..next_len], next[0..next_len]);
        t.len = next_len;
        return reported;
    }

    fn find(t: *const Tracker, container: u64) ?Entry {
        for (t.entries[0..t.len]) |entry| if (entry.container == container) return entry;
        return null;
    }
};

fn selectedOption(elements: []const access.Element, listbox_id: u64) ?access.Element {
    for (elements) |e| {
        if (e.role == .option and e.container == listbox_id and e.selected) return e;
    }
    return null;
}

fn labelHash(label: []const u8) u64 {
    return std.hash.Wyhash.hash(0, label);
}

/// Formats a spoken screen-reader announcement for `change` into `buf`.
pub fn formatAnnouncement(buf: []u8, change: Change) []const u8 {
    if (buf.len == 0) return "";
    const suffix: []const u8 = if (!change.enabled) ", dimmed" else "";
    if (change.set_size > 0 and change.position > 0) {
        return std.fmt.bufPrint(buf, "{s}, {d} of {d}{s}", .{
            change.label,
            change.position,
            change.set_size,
            suffix,
        }) catch blk: {
            var meta_buf: [64]u8 = undefined;
            const meta = std.fmt.bufPrint(&meta_buf, ", {d} of {d}{s}", .{
                change.position,
                change.set_size,
                suffix,
            }) catch "";
            break :blk copyTruncated(buf, change.label, meta);
        };
    }
    return std.fmt.bufPrint(buf, "{s}{s}", .{ change.label, suffix }) catch
        copyTruncated(buf, change.label, suffix);
}

/// What a host speaks after a frame, copied into `buf`: the view's own
/// announcement (`access.announce`), taken so a redraw does not repeat it,
/// else the picker's moved highlight. Empty when there is nothing to say.
pub fn takeAnnouncement(a: *access.Access, change: ?Change, buf: []u8) []const u8 {
    if (a.announcement_len > 0) {
        const n = utf8Floor(a.announcement[0..a.announcement_len], buf.len);
        @memcpy(buf[0..n], a.announcement[0..n]);
        a.announcement_len = 0;
        return buf[0..n];
    }
    return if (change) |sc| formatAnnouncement(buf, sc) else "";
}

fn copyTruncated(buf: []u8, label: []const u8, suffix: []const u8) []const u8 {
    if (suffix.len >= buf.len) {
        const n = @min(label.len, buf.len);
        @memcpy(buf[0..n], label[0..n]);
        return buf[0..n];
    }
    const max_label = buf.len - suffix.len;
    const n = utf8Floor(label, max_label);
    @memcpy(buf[0..n], label[0..n]);
    @memcpy(buf[n .. n + suffix.len], suffix);
    return buf[0 .. n + suffix.len];
}

fn utf8Floor(s: []const u8, max_bytes: usize) usize {
    if (s.len <= max_bytes) return s.len;
    var i = max_bytes;
    while (i > 0 and (s[i] & 0xc0) == 0x80) : (i -= 1) {}
    return i;
}

const testing = std.testing;

const PickerFixture = struct {
    const Row = struct { id: picker.Id, label: []const u8, enabled: bool = true };
    const all_rows = [_]Row{
        .{ .id = 1, .label = "Art history" },
        .{ .id = 2, .label = "Cafe notes" },
        .{ .id = 3, .label = "Design systems", .enabled = false },
        .{ .id = 4, .label = "Note archive" },
    };

    open: bool = false,
    trigger: u64 = 0,
    query: ui.TextBuffer = .{},
    revision: u64 = 1,
    active: ?picker.Id = null,
    tracker: Tracker = .{},
    spoken: [8][128]u8 = undefined,
    spoken_lens: [8]usize = @splat(0),
    spoken_count: usize = 0,

    fn deinit(f: *PickerFixture) void {
        f.query.deinit();
    }

    fn record(f: *PickerFixture, c: *ui.Context) void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var list: std.ArrayList(access.Element) = .empty;
        access.tree(c, arena.allocator(), &list) catch return;
        if (f.tracker.update(list.items)) |change| {
            var buf: [128]u8 = undefined;
            const msg = formatAnnouncement(&buf, change);
            if (f.spoken_count < f.spoken.len) {
                @memcpy(f.spoken[f.spoken_count][0..msg.len], msg);
                f.spoken_lens[f.spoken_count] = msg.len;
                f.spoken_count += 1;
            }
        }
    }

    fn clearSpoken(f: *PickerFixture) void {
        f.spoken_count = 0;
    }

    fn lastSpoken(f: *const PickerFixture) []const u8 {
        if (f.spoken_count == 0) return "";
        const idx = f.spoken_count - 1;
        return f.spoken[idx][0..f.spoken_lens[idx]];
    }

    fn view(f: *PickerFixture, c: *ui.Context) void {
        const root = ui.div(c).column().wFull().p(10).gap(6);
        defer root.end();

        ui.key(c, "trigger");
        const trig = ui.div(c).row().p(6).control();
        f.trigger = c.node(trig.index).id;
        access.describe(c, trig.index, .{ .label = "Open picker" });
        if (c.interact(trig.index, .{ .focusable = !f.open }).clicked and !f.open) {
            f.open = true;
            f.query.clear();
            f.query.focus();
            f.active = null;
        }
        ui.label(c, "Open picker");
        trig.end();
        if (!f.open) return;

        var ids: [all_rows.len]picker.Id = undefined;
        var count: usize = 0;
        for (all_rows) |r| {
            if (std.mem.indexOf(u8, r.label, f.query.text()) != null) {
                ids[count] = r.id;
                count += 1;
            }
        }
        const visible = ids[0..count];
        if (picker.keys(c, .{ .consume = true })) |intent| switch (intent) {
            .next => _ = picker.step(&f.active, visible, .next, .wrap),
            .previous => _ = picker.step(&f.active, visible, .previous, .wrap),
            .dismiss => {
                f.open = false;
                c.focus = f.trigger;
                c.changed = true;
                return;
            },
            .activate => {},
        };
        const field = ui.textField(c, &f.query, .{ .placeholder = "Filter", .width = .fill });
        if (field.changed) f.revision += 1;
        _ = picker.reconcile(&f.active, visible, .first);

        const list = ui.div(c).column().wFull();
        defer list.end();
        access.describe(c, list.index, .{ .role = .listbox, .label = "Results" });
        access.controls(c, f.query.last_id, c.node(list.index).id);
        for (visible) |id| {
            const row = for (all_rows) |r| {
                if (r.id == id) break r;
            } else unreachable;
            picker.rowKey(c, f.revision, id);
            const box = ui.div(c).row().p(6).wFull().control();
            defer box.end();
            access.describe(c, box.index, .{ .role = .option, .label = row.label, .selected = f.active == id, .enabled = row.enabled });
            ui.label(c, row.label);
        }
    }
};

test "selection tracker announces each active move once without duplicates across filter revisions" {
    var f: PickerFixture = .{};
    defer f.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&f, PickerFixture.view), .{ .width = 320, .height = 360 });
    defer t.deinit();

    // Opening establishes the initial baseline without speaking a move.
    try t.clickText("Open picker");
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 0), f.spoken_count);

    // Arrow Down moves once to row 2.
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 1), f.spoken_count);
    try testing.expectEqualStrings("Cafe notes, 2 of 4", f.lastSpoken());

    // An idle redraw speaks nothing.
    t.frame();
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 1), f.spoken_count);

    // Arrow Down onto disabled row 3 includes ", dimmed".
    f.clearSpoken();
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 1), f.spoken_count);
    try testing.expectEqualStrings("Design systems, 3 of 4, dimmed", f.lastSpoken());

    // Filtering that removes the active disabled row falls back once to the surviving first row.
    f.clearSpoken();
    t.typeText("note");
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 1), f.spoken_count);
    try testing.expectEqualStrings("Cafe notes, 1 of 1", f.lastSpoken());

    // Clearing query bumps revision and widens results while "Cafe notes" remains active: 0 duplicates.
    f.clearSpoken();
    t.textOps(&.{ .{ .command = .select_all }, .{ .command = .delete_backward } });
    f.record(&t.ctx);
    try testing.expectEqual(@as(usize, 0), f.spoken_count);

    // Arrow Up wraps from first row (idx 0) to last row ("Note archive", 4 of 4) once.
    f.clearSpoken();
    _ = f.tracker.find(0); // keep compiler check happy if unused
    var wide_f: PickerFixture = .{};
    defer wide_f.deinit();
    var wt: ui.Tester = undefined;
    try wt.init(testing.allocator, .init(&wide_f, PickerFixture.view), .{ .width = 320, .height = 360 });
    defer wt.deinit();
    try wt.clickText("Open picker");
    wide_f.record(&wt.ctx);
    try testing.expect(wt.shortcut(.{ .key = ui.Shortcut.up }));
    wide_f.record(&wt.ctx);
    try testing.expectEqual(@as(usize, 1), wide_f.spoken_count);
    try testing.expectEqualStrings("Note archive, 4 of 4", wide_f.lastSpoken());

    // Format helper clamps gracefully without cutting a UTF-8 sequence mid-rune.
    var small: [24]u8 = undefined;
    const clipped = formatAnnouncement(&small, .{
        .container = 1,
        .option = 2,
        .label = "Café notebooks collection",
        .position = 2,
        .set_size = 10,
        .enabled = true,
    });
    try testing.expect(clipped.len <= small.len);
    try testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try testing.expect(std.mem.endsWith(u8, clipped, ", 2 of 10"));

    // Escape closes the picker, restores trigger focus, and resets listbox tracking.
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    t.frame();
    f.record(&t.ctx);
    try testing.expectEqual(f.trigger, t.ctx.focus);
    try testing.expectEqual(@as(usize, 0), f.tracker.len);
}

test "a frame's announcement is the view's own, said once, else the picker's move" {
    var a: access.Access = .{};
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", takeAnnouncement(&a, null, &buf));

    const move: Change = .{ .container = 1, .option = 2, .label = "Beta", .position = 2, .set_size = 2, .enabled = true };
    try testing.expectEqualStrings("Beta, 2 of 2", takeAnnouncement(&a, move, &buf));

    // The view's own wins over a move in the same frame; a redraw repeats neither.
    @memcpy(a.announcement[0..12], "Stop starred");
    a.announcement_len = 12;
    try testing.expectEqualStrings("Stop starred", takeAnnouncement(&a, move, &buf));
    try testing.expectEqual(@as(usize, 0), a.announcement_len);
    try testing.expectEqualStrings("", takeAnnouncement(&a, null, &buf));
}
