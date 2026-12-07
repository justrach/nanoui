const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const weights: [3]ui.Weight = .{ .bold, .regular, .light };

const Texts = struct {
    fn view(_: *Texts, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().itemsCenter().justifyCenter().gap(6);
        defer root.end();
        // Chinese
        lang(c, "你好，世界");
        // Japanese
        lang(c, "こんにちは、世界");
        // Korean
        lang(c, "안녕하세요, 세계");
    }

    fn lang(c: *ui.Context, text: []const u8) void {
        const col = ui.div(c).column();
        defer col.end();
        for (weights) |weight| {
            ui.textf(c, .{ .weight = weight, .size = 16 }, "{s} ({t})", .{ text, weight });
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Hello CJK" });
    defer app.destroy();
    var state: Texts = .{};
    _ = try app.newWindow(.{
        .title = "你好，世界",
        .width = 320,
        .height = 300,
        .theme = ui.Theme.light,
        .content = .{ .view = .init(&state, Texts.view) },
    });
    try app.run();
}
