//! Public custom text editor fixture built solely on `nanoui` APIs, showing
//! `FocusedText`, `FocusedText.services` (range geometry, point hit testing,
//! revision tracking, capabilities), ranged replacements across slices 1–3, and
//! password-field exclusions alongside a stock `ui.textField(.password = true)`.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;
const ts = ui.text_services;

const CustomEditor = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    revision: u64 = 1,
    anchor: usize = 0,
    caret: usize = 0,
    marked: ?[2]usize = null,
    origin: ui.Point = .{},
    size: ui.Size = .{},
    pad: f32 = 12,
    style: ui.TextStyle = .{ .size = 14, .mono = true },
    line_h: f32 = 20,
    char_w: f32 = 8.4,
    id: u64 = 0,
    caps: ts.Capabilities = .{ .autocorrect = true },
    last_source: ?ts.ReplacementSource = null,
    rejected_edits: usize = 0,

    fn init(gpa: std.mem.Allocator, initial: []const u8) !CustomEditor {
        var ed: CustomEditor = .{ .gpa = gpa };
        try ed.buf.appendSlice(gpa, initial);
        ed.anchor = initial.len;
        ed.caret = initial.len;
        return ed;
    }

    fn deinit(ed: *CustomEditor) void {
        ed.buf.deinit(ed.gpa);
    }

    fn utf8ColsBefore(slice: []const u8, byte_at: usize) usize {
        var i: usize = 0;
        var cols: usize = 0;
        const limit = @min(byte_at, slice.len);
        while (i < limit) : (cols += 1) {
            const len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
            i = @min(limit, i + len);
        }
        return cols;
    }

    fn byteAtCol(slice: []const u8, target_col: usize) usize {
        var i: usize = 0;
        var cols: usize = 0;
        while (i < slice.len and cols < target_col) : (cols += 1) {
            const len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
            i = @min(slice.len, i + len);
        }
        return i;
    }

    fn rectForRange(ctx: ?*anyopaque, range: ts.ByteRange) ?ts.RangeRect {
        const ed: *CustomEditor = @ptrCast(@alignCast(ctx.?));
        const cl = range.clampIn(ed.buf.items);
        const c0: f32 = @floatFromInt(utf8ColsBefore(ed.buf.items, cl.start));
        const c1: f32 = @floatFromInt(utf8ColsBefore(ed.buf.items, cl.end));
        return .{
            .rect = .{
                .x = ed.origin.x + ed.pad + c0 * ed.char_w,
                .y = ed.origin.y + ed.pad,
                .w = @max(2, (c1 - c0) * ed.char_w),
                .h = ed.line_h,
            },
            .actual = cl,
        };
    }

    fn indexForPoint(ctx: ?*anyopaque, pt: ui.Point) ?usize {
        const ed: *CustomEditor = @ptrCast(@alignCast(ctx.?));
        if (pt.x < ed.origin.x or pt.y < ed.origin.y or pt.x > ed.origin.x + ed.size.w or pt.y > ed.origin.y + ed.size.h) return null;
        const rel_x = @max(0, pt.x - (ed.origin.x + ed.pad));
        const col: usize = @intFromFloat(@round(rel_x / ed.char_w));
        return byteAtCol(ed.buf.items, col);
    }

    fn applyOp(ed: *CustomEditor, op: ui.TextOp) bool {
        switch (op) {
            .insert => |txt| {
                const lo = @min(ed.anchor, ed.caret);
                const hi = @max(ed.anchor, ed.caret);
                const res = ts.applyToList(ed.gpa, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, .{
                    .start = lo,
                    .end = hi,
                    .text = txt,
                    .source = .edit,
                });
                if (res == .ok) {
                    ed.last_source = .edit;
                    return true;
                }
                ed.rejected_edits += 1;
            },
            .replace_range => |rep| {
                const res = ts.applyToList(ed.gpa, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, rep);
                if (res == .ok) {
                    ed.last_source = rep.source;
                    return true;
                }
                ed.rejected_edits += 1;
            },
            .select => |sel| {
                ed.anchor = (ts.ByteRange{ .start = sel.anchor, .end = sel.anchor }).clampIn(ed.buf.items).start;
                ed.caret = (ts.ByteRange{ .start = sel.caret, .end = sel.caret }).clampIn(ed.buf.items).start;
                ed.marked = null;
                return true;
            },
            .set_marked => |m| {
                const lo = @min(ed.anchor, ed.caret);
                const hi = @max(ed.anchor, ed.caret);
                const span = ed.marked orelse [2]usize{ lo, hi };
                ed.buf.replaceRange(ed.gpa, span[0], span[1] - span[0], m.text) catch return false;
                ed.marked = if (m.text.len == 0) null else .{ span[0], span[0] + m.text.len };
                ed.anchor = span[0] + @min(m.sel_start, m.text.len);
                ed.caret = span[0] + @min(m.sel_start + m.sel_len, m.text.len);
                ed.revision += 1;
                return true;
            },
            .unmark => {
                ed.marked = null;
                return true;
            },
            .command => |cmd| switch (cmd) {
                .select_all => {
                    ed.anchor = 0;
                    ed.caret = ed.buf.items.len;
                    return true;
                },
                .delete_backward => {
                    const lo = @min(ed.anchor, ed.caret);
                    const hi = @max(ed.anchor, ed.caret);
                    if (hi > lo) {
                        _ = ts.applyToList(ed.gpa, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, .{
                            .start = lo,
                            .end = hi,
                            .text = "",
                        });
                        return true;
                    } else if (ed.caret > 0) {
                        var prev = ed.caret - 1;
                        while (prev > 0 and (ed.buf.items[prev] & 0xc0) == 0x80) prev -= 1;
                        _ = ts.applyToList(ed.gpa, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, .{
                            .start = prev,
                            .end = ed.caret,
                            .text = "",
                        });
                        return true;
                    }
                },
                else => {},
            },
        }
        return false;
    }

    fn build(ed: *CustomEditor, c: *ui.Context) void {
        const th = c.theme;
        const box = ui.div(c).wFull().h(46).px(ed.pad).py(10).rounded(8).bg(th.surface).border(th.border);
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
        ed.id = it.id;
        if (it.rect) |r| {
            ed.origin = .{ .x = r.x, .y = r.y };
            ed.size = .{ .w = r.w, .h = r.h };
        }
        ed.line_h = c.text.lineHeight(ed.style);
        ed.char_w = @max(1, c.text.width("m", ed.style));
        if (it.clicked) {
            if (indexForPoint(ed, c.input.mouse)) |idx| {
                ed.anchor = idx;
                ed.caret = idx;
            }
        }
        if (it.focused) {
            if (c.input.chars.len > 0) {
                _ = ed.applyOp(.{ .insert = c.input.chars });
                c.changed = true;
            }
            for (c.input.opsFor(it.id)) |op| {
                if (ed.applyOp(op)) c.changed = true;
            }
        }
        const snap = c.alloc().dupe(u8, ed.buf.items) catch ed.buf.items;
        ed.anchor = (ts.ByteRange{ .start = ed.anchor, .end = ed.anchor }).clampIn(snap).start;
        ed.caret = (ts.ByteRange{ .start = ed.caret, .end = ed.caret }).clampIn(snap).start;
        ui.text(c, snap, ed.style);
        box.end();

        if (it.focused) {
            const rr = rectForRange(ed, .{ .start = ed.caret, .end = ed.caret }).?;
            const lo = @min(ed.anchor, ed.caret);
            const hi = @max(ed.anchor, ed.caret);
            const ends: ?[2]ui.Rect = if (hi > lo) blk: {
                const sel_rr = rectForRange(ed, .{ .start = lo, .end = hi }).?;
                break :blk .{
                    .{ .x = sel_rr.rect.x, .y = sel_rr.rect.y, .w = 0, .h = ed.line_h },
                    .{ .x = sel_rr.rect.x + sel_rr.rect.w, .y = sel_rr.rect.y, .w = 0, .h = ed.line_h },
                };
            } else null;
            c.focused_password = ed.caps.password;
            c.focused_text = .{
                .id = it.id,
                .text = snap,
                .caret = ed.caret,
                .anchor = ed.anchor,
                .marked = ed.marked,
                .caret_rect = .{ .x = rr.rect.x, .y = rr.rect.y, .w = 1.5, .h = ed.line_h },
                .ends = ends,
                .services = .{
                    .ctx = ed,
                    .rect_for_range = CustomEditor.rectForRange,
                    .index_for_point = CustomEditor.indexForPoint,
                    .revision = ed.revision,
                    .capabilities = ed.caps,
                },
            };
        }
    }
};

const AppState = struct {
    editor: CustomEditor,
    secret: ui.TextBuffer = .{},

    fn init(gpa: std.mem.Allocator) !AppState {
        var s: AppState = .{ .editor = try CustomEditor.init(gpa, "teh café draft") };
        s.secret.set("token-123");
        return s;
    }

    fn deinit(s: *AppState) void {
        s.editor.deinit();
        s.secret.deinit();
    }

    fn view(s: *AppState, c: *ui.Context) void {
        const col = ui.div(c).column().wFull().p(20).gap(12);
        defer col.end();
        ui.heading(c, "Custom Text Editor & Services Fixture");
        ui.key(c, "custom-editor");
        s.editor.build(c);
        ui.key(c, "secret-field");
        _ = ui.textField(c, &s.secret, .{ .placeholder = "API Token", .password = true, .width = .fill });
    }
};

pub fn main(init: std.process.Init) !void {
    var st = try AppState.init(init.gpa);
    defer st.deinit();
    const app = try nano.App.create(init, .{ .name = "Custom Editor" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "Custom Editor",
        .width = 480,
        .height = 240,
        .content = .{ .view = .init(&st, AppState.view) },
    });
    try app.run();
}

test "public custom editor exposes callbacks, accepts valid replacements, rejects stale edits, and isolates passwords" {
    const testing = std.testing;
    var st = try AppState.init(testing.allocator);
    defer st.deinit();

    var tester: ui.Tester = undefined;
    try tester.init(testing.allocator, .init(&st, AppState.view), .{ .width = 480, .height = 240 });
    defer tester.deinit();
    tester.settle(0.1);

    // Focus custom editor via click inside its box.
    tester.click(80, 72);
    tester.settle(0.1);
    const f = tester.ctx.focused_text.?;
    try testing.expectEqual(st.editor.id, f.id);
    try testing.expectEqual(@as(u64, 1), f.services.revision);

    // Query public rectForRange and indexForPoint callbacks through text_services contract.
    const rr = ts.rectForRange(f, .{ .start = 4, .end = 9 });
    try testing.expect(rr.rect.w > 0);
    const hit_idx = ts.indexForPoint(f, .{ .x = rr.rect.x + 2, .y = rr.rect.y + 4 }, tester.ctx.focused_password).?;
    try testing.expect(hit_idx >= 4 and hit_idx <= 5);

    // Slice 1 & 2: Apply spelling replacement guarded by revision 1.
    tester.textOps(&.{.{ .replace_range = .{
        .start = 0,
        .end = 3,
        .text = "the",
        .expected_revision = 1,
        .expected_text = "teh",
        .source = .spelling,
    } }});
    try testing.expectEqualStrings("the café draft", st.editor.buf.items);
    try testing.expectEqual(@as(u64, 2), st.editor.revision);
    try testing.expectEqual(ts.ReplacementSource.spelling, st.editor.last_source.?);

    // Stale revision 1 must be rejected.
    tester.textOps(&.{.{ .replace_range = .{
        .start = 0,
        .end = 3,
        .text = "bad",
        .expected_revision = 1,
        .source = .writing_tools,
    } }});
    try testing.expectEqualStrings("the café draft", st.editor.buf.items);
    try testing.expectEqual(@as(usize, 1), st.editor.rejected_edits);

    // Slice 3: WritingToolsSession against custom editor succeeds then rejects stale revision.
    var wt: ts.WritingToolsSession = .{};
    const f2 = tester.ctx.focused_text.?;
    const snap = wt.begin(f2, false, true).?;
    const rep = wt.planReplacement(f2, false, snap.context_id, .{ .start = 10, .end = 15 }, "note").?;
    tester.textOps(&.{.{ .replace_range = rep }});
    try testing.expectEqualStrings("the café note", st.editor.buf.items);
    try testing.expect(wt.sync(tester.ctx.focused_text, false));

    // Focus password field: all text service menu actions and Writing Tools stay excluded.
    st.secret.focus();
    tester.settle(0.1);
    try testing.expect(tester.ctx.focused_password);
    const pw_menu = ts.contextMenuSpec(tester.ctx.focused_text, tester.ctx.focused_password, 0, null);
    try testing.expect(!pw_menu.can_lookup);
    try testing.expect(!pw_menu.can_spelling);
    try testing.expect(!pw_menu.can_services);
    tester.textOps(&.{.{ .replace_range = .{ .start = 0, .end = 9, .text = "hack", .source = .service } }});
    try testing.expectEqualStrings("token-123", st.secret.text());
}
