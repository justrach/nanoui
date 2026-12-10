//! An immediate-mode terminal workspace. A paint owns its scratch layout and
//! recomputes the reading column, composer, and overlays from the present grid.
const std = @import("std");
const tui = @import("nanoui_tui");
const canvas = @import("workspace_canvas.zig");
const workspace = @import("workspace.zig");
const overlays = @import("workspace_overlay.zig");
const reading = @import("transcript_view.zig");
const text = @import("editor.zig");
const Rect = canvas.Rect;

pub fn paint(model: anytype, frame: *tui.Frame) !void {
    frame.clear();
    var scratch: std.heap.ArenaAllocator = .init(model.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (frame.cols < 18 or frame.rows < 8) {
        if (model.permission) |*p| return overlays.permission(frame, a, p);
        frame.put(0, 0, "Graff · Resize", .strong);
        return;
    }
    const margin: usize = if (frame.cols >= 52) 2 else 1;
    const width = @min(96, frame.cols - 2 * margin);
    const x = (frame.cols - width) / 2;
    const shell: Rect = .{ .x = x, .y = 0, .w = width, .h = frame.rows };
    try header(model, frame, shell, a);

    const is_chat = model.pane == .chat;
    const footer_y = shell.h - 1;
    const composer_rows: usize = if (shell.h >= 28) 5 else if (shell.h >= 20) 4 else if (shell.h >= 12) 2 else 1;
    const composer_h = composer_rows + 2;
    const composer_y = footer_y - composer_h;
    const status_y = if (is_chat) composer_y - 1 else footer_y - 1;
    const body_y = @min(4, status_y);
    const body: Rect = .{ .x = x + 2, .y = body_y, .w = width - 4, .h = status_y - body_y };
    var lines = canvas.Text.init(a, body.w);
    switch (model.pane) {
        .chat => try reading.chat(&lines, &model.history),
        .review => try reading.review(&lines, &model.history),
        .session => try reading.session(&lines, model),
    }
    const scroll = model.scroll();
    const top = scroll.place(lines.count(), body.h);
    canvas.rows(frame, body, &lines, top);
    if (status_y > 2) try status(model, frame, .{ .x = body.x, .y = status_y, .w = body.w, .h = 1 }, scroll);
    if (is_chat) {
        const editor_rect: Rect = .{ .x = x, .y = composer_y, .w = width, .h = composer_h };
        composer(model, frame, editor_rect);
    }
    footer(frame, shell, footer_y, is_chat);

    if (model.permission) |*p| {
        try overlays.permission(frame, a, p);
    } else switch (model.overlay) {
        .none => {},
        .commands => try overlays.commands(frame, model.command_pick),
        .preview => if (model.photo) |p| try overlays.preview(frame, p),
    }
}

fn header(model: anytype, frame: *tui.Frame, r: Rect, a: std.mem.Allocator) !void {
    frame.put(r.x, 0, "◆", .accent);
    frame.put(r.x + 2, 0, "Graff", .strong);
    if (r.w >= 24) {
        const path = try text.safeCopy(a, model.workspace, 1024, false);
        canvas.right(frame, r.x + 10, 0, r.w - 10, path, .muted);
    }

    const tabs = [_]struct { pane: workspace.Pane, wide: []const u8, tight: []const u8 }{
        .{ .pane = .chat, .wide = " Chat ", .tight = "Chat" },
        .{ .pane = .review, .wide = " Review ", .tight = "Review" },
        .{ .pane = .session, .wide = " Session ", .tight = "Session" },
    };
    var tab_x = r.x;
    for (tabs) |tab| {
        const label = if (r.w >= 31) tab.wide else tab.tight;
        canvas.clipped(frame, tab_x, 1, r.x + r.w -| tab_x, label, if (tab.pane == model.pane) .selected else .muted);
        tab_x += label.len + 1;
    }
    const state = if (model.phase == .disconnected)
        model.phase.label()
    else if (model.permission != null)
        "Permission needed"
    else if (model.problem)
        "Attention needed"
    else
        model.phase.label();
    const style: tui.Style = if (model.problem) .bad else if (model.permission != null) .accent else switch (model.phase) {
        .ready, .done => .good,
        .running, .cancelling => .accent,
        .connecting => .muted,
        .disconnected => .bad,
    };
    if (r.x + r.w > tab_x + 1) canvas.right(frame, tab_x + 1, 1, r.x + r.w - tab_x - 1, state, style);
    canvas.rule(frame, r.x, 2, r.w, .muted);
}

fn status(model: anytype, frame: *tui.Frame, r: Rect, scroll: *const workspace.Scroll) !void {
    var left_w = r.w;
    if (scroll.total > scroll.visible and r.w > 24 and scroll.visible != 0) {
        var buf: [40]u8 = undefined;
        const position = try std.fmt.bufPrint(&buf, "Lines {d}–{d} / {d}", .{ scroll.top + 1, scroll.top + scroll.visible, scroll.total });
        canvas.right(frame, r.x, r.y, r.w, position, .muted);
        left_w -|= text.columns(position) + 2;
    }
    if (model.notice.len != 0) {
        canvas.clipped(frame, r.x, r.y, left_w, model.notice, if (model.problem) .bad else .strong);
    } else if (model.disconnect_reason.len != 0 and model.pane != .session) {
        canvas.clipped(frame, r.x, r.y, left_w, model.disconnect_reason, .bad);
    } else if (model.pane != .chat and (model.draft().len > 0 or model.photo != null)) {
        canvas.clipped(frame, r.x, r.y, left_w, "Draft kept in Chat", .muted);
    }
}

fn composer(model: anytype, frame: *tui.Frame, r: Rect) void {
    const focus = model.overlay == .none and model.permission == null;
    const edge: tui.Style = if (focus) .accent else .muted;
    canvas.box(frame, r, edge);
    const title = if (model.phase == .running or model.phase == .cancelling) " Compose next " else " Message ";
    canvas.clipped(frame, r.x + 2, r.y, r.w - 4, title, edge);
    const hint = switch (model.phase) {
        .ready, .done => " Enter send ",
        .running => " Ctrl+C stop ",
        .connecting => " Waiting for agent ",
        .cancelling => " Stopping turn ",
        .disconnected => " Cannot send ",
    };
    canvas.right(frame, r.x + 2, r.y + r.h - 1, r.w - 4, hint, .muted);

    const inner = r.h - 2;
    const start_x = r.x + 2;
    var editor_end = r.x + r.w - 1;
    if (model.photo) |photo| {
        if (r.w >= 28) {
            const photo_w = @min(25, r.w / 3);
            const divider = editor_end - photo_w - 1;
            editor_end = divider;
            for (0..inner) |i| frame.put(divider, r.y + 1 + i, "│", .muted);
            if (inner > 1) {
                canvas.clipped(frame, divider + 1, r.y + 1, photo_w, photo.name, .strong);
                photo.paint(frame, divider + 1, r.y + 2, photo_w, inner - 1);
            } else {
                photo.paint(frame, divider + 1, r.y + 1, photo_w, inner);
            }
        } else if (inner > 1) {
            canvas.clipped(frame, start_x, r.y + r.h - 2, r.w - 4, "PNG staged · F5", .strong);
        }
    }
    const narrow_photo = model.photo != null and r.w < 28 and inner > 1;
    const editor_h = inner - @intFromBool(narrow_photo);
    const width = @max(2, editor_end - start_x - 1); // Leave a cell for the cursor at EOL.
    model.editor_width = width;
    const draft = model.draft();
    if (draft.len == 0) {
        if (focus) frame.put(start_x, r.y + 1, "▏", .accent);
        const prompt = if (model.photo != null) "Optional caption…" else "Write a message…";
        canvas.clipped(frame, start_x + 2, r.y + 1, width -| 2, prompt, .muted);
        return;
    }
    const caret = model.editor.position(width);
    const top = caret.row + 1 -| editor_h;
    var rows: text.Rows = .{ .s = draft, .width = width };
    var i: usize = 0;
    while (rows.pop()) |row| : (i += 1) {
        if (i < top) continue;
        if (i >= top + editor_h) break;
        const y = r.y + 1 + i - top;
        if (focus and i == caret.row) {
            // Split the run at the caret so repainting it cannot erase a wide
            // glyph or the following character on the normal editor row.
            const at = model.editor.at;
            const end = if (at < row.end) text.next(draft, at) else at;
            frame.put(start_x, y, draft[row.start..at], .normal);
            frame.put(start_x + caret.col, y, if (at == end) "▏" else draft[at..end], .selected);
            if (end < row.end) frame.put(start_x + caret.col + text.columns(draft[at..end]), y, draft[end..row.end], .normal);
        } else frame.put(start_x, y, draft[row.start..row.end], .normal);
    }
}

fn footer(frame: *tui.Frame, r: Rect, y: usize, chat: bool) void {
    const hints = if (!chat)
        "Ctrl+P commands  ·  PgUp/PgDn scroll  ·  Tab switch pane  ·  Esc Chat"
    else if (r.w >= 71)
        "Ctrl+P commands  ·  Ctrl+J newline  ·  PgUp/PgDn history  ·  Ctrl+V paste"
    else if (r.w >= 48)
        "Ctrl+P commands  ·  Ctrl+J newline  ·  PgUp history"
    else
        "Ctrl+P commands  ·  Tab panes";
    canvas.clipped(frame, r.x + 1, y, r.w - 2, hints, .muted);
}

test "same paint path keeps the demo, tool result, and draft visible at both widths" {
    const Model = @import("model.zig").Model;
    const a = std.testing.allocator;
    var model: Model = .init(a, "sample-workspace");
    defer model.deinit();
    try model.demo();
    for ([_]struct { cols: usize, rows: usize }{ .{ .cols = 80, .rows = 24 }, .{ .cols = 120, .rows = 32 } }) |size| {
        var frame: tui.Frame = try .init(a, size.cols, size.rows);
        defer frame.deinit();
        try model.paint(&frame);
        var plain: std.Io.Writer.Allocating = .init(a);
        defer plain.deinit();
        try frame.writePlain(&plain.writer);
        const snapshot = plain.written();
        for ([_][]const u8{ "Chat", "Review", "Session", "You", "Assistant", "Read sample notes", "completed", "Workspace brief", "status: ready", "What should we look at next?", "Ctrl+P commands" }) |label| {
            try std.testing.expect(std.mem.indexOf(u8, snapshot, label) != null);
        }
    }
}

// One synthetic opaque blue pixel.
const sample_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52" ++
    "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
    "\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\x60\x48\x3b\xf3\x1f\x00\x03" ++
    "\xce\x02\x32\xba\x9a\x83\x5f\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

test "staging a PNG paints image cells, keeps the caption, and permits an image-only prompt" {
    const Model = @import("model.zig").Model;
    const photos = @import("photos.zig");
    const a = std.testing.allocator;
    var model: Model = .init(a, "sample-workspace");
    defer model.deinit();
    try model.apply(.ready);
    _ = try model.key(.{ .paste = "sample caption\n/attach tile.png" });
    try std.testing.expectEqualStrings("tile.png", (try model.key(.enter)).attach);
    model.setPhoto(try photos.fromBytes(a, "tile.png", sample_png));
    try std.testing.expectEqualStrings("sample caption", model.draft());
    _ = try model.key(.delete_line);
    try std.testing.expectEqualStrings("", model.draft());

    var frame: tui.Frame = try .init(a, 80, 24);
    defer frame.deinit();
    try model.paint(&frame);
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    try frame.writePlain(&plain.writer);
    for ([_][]const u8{ "Optional caption", "tile.png", "▀" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, plain.written(), label) != null);
    }
    try std.testing.expect((try model.key(.enter)) == .submit);
    try model.submitted();
    try std.testing.expect(model.photo == null);
    try std.testing.expectEqualStrings("tile.png", model.history.entries.items[0].attachment);
}

test "disconnect blocks sending and retains local work without treating a turn error as fatal" {
    const Model = @import("model.zig").Model;
    const photos = @import("photos.zig");
    const a = std.testing.allocator;
    var model: Model = .init(a, "sample-workspace");
    defer model.deinit();
    try model.apply(.ready);
    try model.apply(.running);
    try model.apply(.{ .assistant = "Earlier sample reply" });
    _ = try model.key(.{ .paste = "Unsent sample caption" });
    model.setPhoto(try photos.fromBytes(a, "tile.png", sample_png));
    try model.apply(.{ .problem = "Sample turn failed" });
    try model.apply(.done);
    try std.testing.expect((try model.key(.enter)) == .submit);

    try model.apply(.running);
    const permission: @import("acp.zig").Event = .{ .permission = &.{.{ .label = "Allow this sample" }} };
    try model.apply(permission);
    try model.disconnect("Sample connection closed");
    try model.apply(.done);
    try model.apply(.ready);
    try model.apply(permission);
    try std.testing.expect(model.permission == null);
    try std.testing.expect((try model.key(.enter)) == .none);
    try std.testing.expectEqualStrings("Unsent sample caption", model.draft());
    try std.testing.expectEqualStrings("tile.png", model.photo.?.name);
    try std.testing.expectEqual(@as(usize, 1), model.history.entries.items.len);

    var frame: tui.Frame = try .init(a, 80, 24);
    defer frame.deinit();
    var buffer: [8192]u8 = undefined;
    var plain: std.Io.Writer = .fixed(&buffer);
    try model.paint(&frame);
    try frame.writePlain(&plain);
    for ([_][]const u8{ "Disconnected", "Earlier sample reply", "Not sent: agent disconnected.", "Cannot send" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, plain.buffered(), label) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, plain.buffered(), "Attention needed") == null);

    _ = try model.key(.session);
    try model.paint(&frame);
    plain = .fixed(&buffer);
    try frame.writePlain(&plain);
    try std.testing.expect(std.mem.indexOf(u8, plain.buffered(), "Session state") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.buffered(), "Sample connection closed") != null);
}

test "permission options render verbatim and a tiny frame only allows rejection" {
    const Model = @import("model.zig").Model;
    const a = std.testing.allocator;
    var model: Model = .init(a, "sample-workspace");
    defer model.deinit();
    try model.apply(.{ .permission = &.{ .{ .label = "Allow for this turn" }, .{ .label = "Reject request" } } });
    var frame: tui.Frame = try .init(a, 80, 24);
    defer frame.deinit();
    try model.paint(&frame);
    var plain: std.Io.Writer.Allocating = .init(a);
    defer plain.deinit();
    try frame.writePlain(&plain.writer);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "Allow for this turn") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "Reject request") != null);
    var tiny: tui.Frame = try .init(a, 20, 7);
    defer tiny.deinit();
    try model.paint(&tiny);
    _ = try model.key(.down);
    try std.testing.expect((try model.key(.enter)) == .none);
    try std.testing.expectEqual(@as(?usize, null), (try model.key(.esc)).permission);
}
