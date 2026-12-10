//! A document composition fixture using public text input and accessibility APIs.
const std = @import("std");
const nano = @import("nanoui");
const ui = nano.ui;

const Document = struct {
    first: ui.TextBuffer = .{},
    second: ui.TextBuffer = .{},
    reviewed: bool = false,

    fn init() Document {
        var document: Document = .{};
        document.first.set("Plan the release. 🧪");
        document.second.set("Publish the notes. 日本語");
        return document;
    }

    fn deinit(document: *Document) void {
        document.first.deinit();
        document.second.deinit();
    }

    fn view(document: *Document, c: *ui.Context) void {
        const column = ui.div(c).column().wFull().p(20).gap(12);
        defer column.end();

        ui.key(c, "first");
        _ = ui.textArea(c, &document.first, .{ .placeholder = "First paragraph", .width = .fill });
        {
            ui.key(c, "reviewed");
            const reviewed = ui.div(c).row().gap(8).p(4).control();
            defer reviewed.end();
            if (c.interact(reviewed.index, .{ .focusable = true }).clicked) document.reviewed = !document.reviewed;
            ui.access.describe(c, reviewed.index, .{ .role = .checkbox, .label = "Reviewed", .selected = document.reviewed });
            ui.label(c, if (document.reviewed) "☑ Reviewed" else "☐ Reviewed");
        }
        ui.key(c, "second");
        _ = ui.textArea(c, &document.second, .{ .placeholder = "Second paragraph", .width = .fill });
    }
};

pub fn main(init: std.process.Init) !void {
    var document = Document.init();
    defer document.deinit();
    const app = try nano.App.create(init, .{ .name = "Document Input" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "Document Input",
        .width = 400,
        .height = 300,
        .content = .{ .view = .init(&document, Document.view) },
    });
    try app.run();
}

test "document paragraphs retain their own selection, focus and composition" {
    const testing = std.testing;
    var document = Document.init();
    defer document.deinit();
    var tester: ui.Tester = undefined;
    try tester.init(testing.allocator, .init(&document, Document.view), .{ .width = 340, .height = 260 });
    defer tester.deinit();

    document.first.focus();
    document.first.want_selection = .{ 18, 22 };
    tester.settle(0.1);
    const first = tester.ctx.focused_text.?;
    try testing.expectEqualStrings("🧪", first.text[first.anchor..first.caret]);
    try testing.expect(first.ends != null and first.caret_rect.h > 0);
    tester.textOps(&.{.{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(tester.ctx.focused_text.?.marked != null);
    tester.textOps(&.{.{ .set_marked = .{ .text = "", .sel_start = 0, .sel_len = 0 } }});
    try testing.expect(tester.ctx.focused_text.?.marked == null);
    try testing.expectEqualStrings("Plan the release. ", document.first.text());

    tester.textOps(&.{.{ .set_marked = .{ .text = "に", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(tester.ctx.focused_text.?.marked != null);
    tester.textOps(&.{.{ .insert = "日本" }});
    try testing.expectEqualStrings("Plan the release. 日本", document.first.text());
    try testing.expect(tester.ctx.focused_text.?.marked == null);

    tester.key(.tab);
    tester.settle(0.1);
    const checkbox = tester.ctx.focus;
    try testing.expect(checkbox != first.id and tester.ctx.focused_text == null);
    tester.key(.tab);
    try testing.expectEqual(document.second.last_id, tester.ctx.focus);
    tester.settle(0.1);
    tester.key(.right);
    const before_nav_x = tester.ctx.focused_text.?.caret_rect.x;
    tester.ctx.input.shift = true;
    tester.key(.left);
    tester.ctx.input.shift = false;
    const after_nav = tester.ctx.focused_text.?;
    try testing.expectEqualStrings("語", after_nav.text[after_nav.caret..after_nav.anchor]);
    try testing.expect(after_nav.caret_rect.x < before_nav_x);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&tester.ctx, arena.allocator(), &tree);
    try testing.expectEqual(@as(usize, 3), tree.items.len);
    try testing.expectEqualStrings("First paragraph", tree.items[0].label);
    try testing.expectEqual(ui.access.Role.checkbox, tree.items[1].role);
    try testing.expectEqualStrings("Second paragraph", tree.items[2].label);
    try testing.expectEqual(checkbox, tree.items[1].id);
    tester.ctx.a11yPress(checkbox);
    tester.frame();
    try testing.expect(document.reviewed);
    tester.frame();
    try testing.expect(document.reviewed);
}
