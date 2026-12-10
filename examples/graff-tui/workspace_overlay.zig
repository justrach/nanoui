//! Keyboard overlays share one visual language and never emit actions.
const std = @import("std");
const tui = @import("nanoui_tui");
const canvas = @import("workspace_canvas.zig");
const workspace = @import("workspace.zig");
const text = @import("editor.zig");

const Rect = canvas.Rect;

fn centered(frame: *tui.Frame, width: usize, height: usize) Rect {
    const w = @min(width, frame.cols -| 4);
    const h = @min(height, frame.rows -| 2);
    return .{ .x = (frame.cols - w) / 2, .y = (frame.rows - h) / 2, .w = w, .h = h };
}

fn prepare(frame: *tui.Frame, r: Rect, title: []const u8) void {
    canvas.fill(frame, r, .normal);
    canvas.box(frame, r, .accent);
    canvas.clipped(frame, r.x + 2, r.y, r.w - 4, title, .accent);
}

pub fn permission(frame: *tui.Frame, a: std.mem.Allocator, p: anytype) !void {
    p.inline_width = 0;
    p.fully_shown = null;
    if (frame.cols < 26 or frame.rows < 9) {
        frame.clear();
        frame.put(0, 0, "Esc rejects request", .bad);
        if (frame.rows >= 2) frame.put(0, 1, "Resize to see choices", .muted);
        return;
    }
    const want_w = 72;
    const w = @min(want_w, frame.cols - 4);
    const label_w = w - 9;
    var detail = canvas.Text.init(a, w - 6);
    if (p.picked) |i| {
        const label = p.choices[i].label;
        if (text.columns(label) > label_w) try detail.literal(label, .strong, 0);
    }
    const slots = frame.rows - 8;
    const detail_want = @min(detail.count(), slots -| 1);
    const list_h = @min(@max(1, p.choices.len), @min(8, slots - detail_want));
    const detail_h = @min(detail.count(), slots - list_h);
    const r = centered(frame, w, list_h + detail_h + 6);
    prepare(frame, r, " Permission request ");
    canvas.clipped(frame, r.x + 3, r.y + 1, r.w - 6, "The agent has paused for your decision.", .strong);
    const i = p.picked orelse 0;
    const start = @min(i -| (list_h - 1), p.choices.len -| list_h);
    const list_y = r.y + 3;
    if (p.choices.len == 0) {
        frame.put(r.x + 3, list_y, "No choices offered.", .muted);
    } else {
        p.inline_width = label_w;
        p.inline_from = start;
        p.inline_until = start + list_h;
        for (p.choices[start .. start + list_h], start..) |choice, j| {
            const row = list_y + j - start;
            const selected = p.picked == j;
            const style: tui.Style = if (selected) .selected else if (choice.complete) .normal else .muted;
            if (selected) canvas.fill(frame, .{ .x = r.x + 2, .y = row, .w = r.w - 4, .h = 1 }, .selected);
            var buf: [8]u8 = undefined;
            const number = try std.fmt.bufPrint(&buf, "{d: >2}  ", .{j + 1});
            frame.put(r.x + 3, row, number, style);
            canvas.clipped(frame, r.x + 7, row, label_w, if (choice.label.len != 0) choice.label else "Unreadable option", style);
        }
    }
    if (detail_h > 0) {
        canvas.rows(frame, .{ .x = r.x + 3, .y = list_y + list_h, .w = r.w - 6, .h = detail_h }, &detail, 0);
        if (detail_h == detail.count()) p.fully_shown = p.picked;
    }
    if (p.choices.len > list_h) {
        var counter: [32]u8 = undefined;
        const progress = try std.fmt.bufPrint(&counter, "{d}–{d} / {d}", .{ start + 1, start + list_h, p.choices.len });
        canvas.right(frame, r.x + 3, r.y + 2, r.w - 6, progress, .muted);
    }
    if (p.answered) {
        canvas.clipped(frame, r.x + 3, r.y + r.h - 2, r.w - 6, "Decision sent", .muted);
    } else if (p.needs_pick and p.picked == null) {
        canvas.clipped(frame, r.x + 3, r.y + r.h - 2, r.w - 6, "Choose an option first · Esc rejects", .bad);
    } else if (p.picked != null and (!p.choices[i].complete or (detail.count() > detail_h))) {
        canvas.clipped(frame, r.x + 3, r.y + r.h - 2, r.w - 6, "Cannot confirm this label · Esc rejects", .bad);
    } else {
        canvas.clipped(frame, r.x + 3, r.y + r.h - 2, r.w - 6, "Esc reject  ·  ↑↓ or 1–9 choose  ·  Enter confirm", .strong);
    }
}

pub fn commands(frame: *tui.Frame, picked: ?usize) !void {
    const r = centered(frame, 76, 18);
    if (r.w < 20 or r.h < 5) return;
    prepare(frame, r, " Commands & shortcuts ");
    canvas.clipped(frame, r.x + 3, r.y + 1, r.w - 6, "↑↓ choose   Enter run   Esc close", .strong);
    const count = workspace.commands.len;
    const shown = @min(count, r.h - 4);
    const start = @min((picked orelse 0) -| (shown -| 1), count - shown);
    for (workspace.commands[start .. start + shown], start..) |command, i| {
        const selected = picked == i;
        const y = r.y + 3 + i - start;
        if (selected) canvas.fill(frame, .{ .x = r.x + 2, .y = y, .w = r.w - 4, .h = 1 }, .selected);
        var buf: [20]u8 = undefined;
        const input = try std.fmt.bufPrint(&buf, "{d}  {s}", .{ i + 1, command.syntax });
        canvas.clipped(frame, r.x + 3, y, @min(17, r.w - 6), input, if (selected) .selected else .accent);
        if (r.w > 38) canvas.clipped(frame, r.x + 21, y, r.w - 24, command.label, if (selected) .selected else .normal);
    }
    const hints = [_][]const u8{
        "Tab or Alt+1/2/3  Switch panes    PgUp/PgDn  Read history",
        "Ctrl+J / Alt+Enter  New line      Enter  Send draft",
        "Cmd+Backspace / Ctrl+U  Delete to line start",
        "Ctrl+V  Paste PNG or text         F5  Preview staged PNG",
        "Ctrl+C  Stop turn or exit        Ctrl+D  Exit empty draft",
        "/help, Ctrl+P, or F1  Show commands",
    };
    const top = r.y + 4 + shown;
    for (hints, 0..) |hint, index| {
        if (top + index >= r.y + r.h - 1) break;
        canvas.clipped(frame, r.x + 3, top + index, r.w - 6, hint, .muted);
    }
}

pub fn preview(frame: *tui.Frame, photo: anytype) !void {
    const r = centered(frame, 88, frame.rows -| 4);
    if (r.w < 18 or r.h < 6) return;
    prepare(frame, r, " Staged PNG ");
    var buf: [256]u8 = undefined;
    const metadata = try std.fmt.bufPrint(&buf, "{s}   {d}×{d}   ·   Not sent", .{ photo.name, photo.width, photo.height });
    canvas.clipped(frame, r.x + 3, r.y + 1, r.w - 6, metadata, .strong);
    photo.paint(frame, r.x + 2, r.y + 3, r.w - 4, r.h - 5);
    canvas.clipped(frame, r.x + 3, r.y + r.h - 2, r.w - 6, "Esc close  ·  /remove removes the staged PNG", .muted);
}
