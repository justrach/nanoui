//! A theme's own warning, info and text on danger: `kit.tokens` keeps the
//! kit's colors when the theme sets none, and passes on the theme's when it
//! does, to the buttons, tags and badges drawn with them.
const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const kit = @import("kit.zig");

const Fixture = struct {
    fn view(_: *Fixture, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().p(16).gap(10).bg(c.theme.background);
        defer root.end();
        _ = kit.button(c, "Delete", .{ .variant = .danger });
        _ = kit.button(c, "Careful", .{ .variant = .warning });
        kit.tag(c, "Heads up", .{ .status = .info });
        _ = ui.button(c, "Remove", .{ .variant = .danger });
        {
            const r = ui.div(c).row().gap(24);
            defer r.end();
            ui.div(c).w(24).h(24).end();
            kit.badge(c, 3, .{});
            ui.div(c).w(24).h(24).end();
            kit.badge(c, 7, .{ .color = .hex(0x0a84ff) });
        }
    }
};

fn open(f: *Fixture, t: *ui.Tester, theme: ui.Theme) !void {
    f.* = .{};
    try t.init(testing.allocator, .init(f, Fixture.view), .{ .theme = theme });
}

/// The color the text `label` is drawn in.
fn textColor(t: *ui.Tester, label: []const u8) !ui.Color {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, label)) return tx.color,
        else => {},
    };
    return error.TextNotFound;
}

/// The background of the box around the text `label`.
fn background(t: *ui.Tester, label: []const u8) !?ui.Color {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, label)) return t.ctx.nodes.items[n.parent].style.background,
        else => {},
    };
    return error.TextNotFound;
}

test "kit.tokens keeps its own warning and info when the theme sets none" {
    var f: Fixture = undefined;
    var t: ui.Tester = undefined;
    try open(&f, &t, .light);
    const light = kit.tokens(&t.ctx);
    try testing.expectEqual(ui.Color.hex(0xc27c0e), light.warning);
    try testing.expectEqual(ui.Color.hex(0x2f78c4), light.info);
    try testing.expectEqual(ui.Color.white, light.danger_foreground);
    t.deinit();
    try open(&f, &t, .dark_theme);
    defer t.deinit();
    const dark = kit.tokens(&t.ctx);
    try testing.expectEqual(ui.Color.hex(0xe0a33a), dark.warning);
    try testing.expectEqual(ui.Color.hex(0x5aa8f0), dark.info);
    try testing.expectEqual(ui.Color.white, dark.danger_foreground);
}

test "a theme's warning and info reach kit.tokens and what is drawn with them" {
    var theme = ui.Theme.dark_theme;
    theme.warning = .hex(0xf0c060);
    theme.info = .hex(0x80c0ff);
    var f: Fixture = undefined;
    var t: ui.Tester = undefined;
    try open(&f, &t, theme);
    defer t.deinit();
    const k = kit.tokens(&t.ctx);
    try testing.expectEqual(ui.Color.hex(0xf0c060), k.warning);
    try testing.expectEqual(ui.Color.hex(0x80c0ff), k.info);
    try testing.expectEqual(@as(?ui.Color, .hex(0xf0c060)), try background(&t, "Careful"));
    try testing.expectEqual(ui.Color.hex(0x80c0ff), try textColor(&t, "Heads up"));
}

test "text on danger is white unless the theme sets danger_text" {
    var f: Fixture = undefined;
    var t: ui.Tester = undefined;
    try open(&f, &t, .light);
    try testing.expectEqual(ui.Color.white, try textColor(&t, "Delete"));
    try testing.expectEqual(ui.Color.white, try textColor(&t, "3"));
    try testing.expectEqual(ui.Theme.light.accent_text, try textColor(&t, "Remove"));
    try testing.expectEqual(ui.Color.white, try textColor(&t, "7"));
    t.deinit();

    var theme = ui.Theme.dark_theme;
    theme.danger = .hex(0xff8a80);
    theme.danger_text = .hex(0x2a0503);
    try open(&f, &t, theme);
    defer t.deinit();
    try testing.expectEqual(ui.Color.hex(0x2a0503), kit.tokens(&t.ctx).danger_foreground);
    try testing.expectEqual(ui.Color.hex(0x2a0503), try textColor(&t, "Delete"));
    try testing.expectEqual(ui.Color.hex(0x2a0503), try textColor(&t, "3"));
    try testing.expectEqual(ui.Color.hex(0x2a0503), try textColor(&t, "Remove"));
    // A badge in a color of its own keeps white.
    try testing.expectEqual(ui.Color.white, try textColor(&t, "7"));
}

test "a kit.Tokens literal that names no danger_foreground has white" {
    const k: kit.Tokens = .{ .background = .white, .foreground = .black, .muted = .black, .border = .black, .surface = .white, .surface_hover = .white, .primary = .black, .primary_hover = .black, .primary_foreground = .white, .danger = .black, .success = .black, .warning = .black, .info = .black, .popover = .white, .overlay = .black, .shadow = .black };
    try testing.expectEqual(ui.Color.white, k.danger_foreground);
}
