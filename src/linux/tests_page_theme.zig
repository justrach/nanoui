//! A page follows its window's theme: what `prefers-color-scheme` says in
//! WebKitGTK, which reads GtkSettings by itself.
const std = @import("std");
const testing = std.testing;
const nanoui = @import("../nanoui.zig");
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const clock = @import("../ui/clock.zig");
const runFor = @import("../platform.zig").runFor;
const shared = @import("../tests_page_request.zig");

const Scheme = struct {
    dark: ?bool = null,

    pub fn seen(self: *Scheme, dark: bool) void {
        self.dark = dark;
    }

    fn expect(self: *Scheme, want: bool) !void {
        const end = clock.now() + 15;
        while (self.dark != want and clock.now() < end) runFor(0.01);
        try testing.expectEqual(@as(?bool, want), self.dark);
    }
};

const assets = [_]nanoui.Asset{.{ .path = "/index.html", .data =
    \\<!doctype html><script>
    \\const q = matchMedia("(prefers-color-scheme: dark)");
    \\const say = () => nanoui.call("Scheme.seen", q.matches);
    \\q.addEventListener("change", say); say();
    \\</script>
}};

test "a page's prefers-color-scheme is its window's fixed theme" {
    const app = try shared.makeHiddenApp(testing.allocator);
    defer shared.freeApp(app);
    var scheme: Scheme = .{};
    try app.bind(&scheme);
    for ([_]ui.Theme{ ui.Theme.dark_theme, ui.Theme.light }) |theme| {
        scheme.dark = null;
        const win = try app.newWindow(.{
            .visible = false,
            .theme = theme,
            .content = .{ .page = .{ .url = "/", .assets = &assets } },
        });
        defer win.close();
        try scheme.expect(theme.dark);
    }
}
