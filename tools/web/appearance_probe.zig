//! A fixed light canvas whose view asks for dark, for browser parity checks.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
var translucent = false;

export fn appearance_translucent() void {
    translucent = true;
}

fn view(_: *u8, c: *ui.Context) void {
    c.theme_chosen = ui.Theme.dark_theme;
    c.node(0).style.background = ui.Color.hex(if (c.theme.dark) 0x112233 else 0x224466);
    if (translucent) c.node(0).style.background = ui.Color.black.alpha(0.5);
}

pub fn main(_: std.process.Init) !void {
    var state: u8 = 0;
    _ = try nanoui.web.mount(.init(&state, view), .{ .theme = ui.Theme.light });
    nanoui.web.run();
}
