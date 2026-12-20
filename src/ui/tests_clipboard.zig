//! The same editor receives each desktop backend's native shortcuts.
const ui = @import("ui.zig");

pub const Editor = struct {
    buf: ui.TextBuffer = .{},
    claim: bool = true,
    taken: usize = 0,
    multiline: bool = false,
    password: bool = false,

    pub fn view(self: *Editor, c: *ui.Context) void {
        if (self.claim and c.shortcut(.{ .key = 'v', .cmd = true })) self.taken += 1;
        if (self.multiline) {
            _ = ui.textArea(c, &self.buf, .{});
        } else {
            _ = ui.textField(c, &self.buf, .{ .password = self.password });
        }
    }
};
