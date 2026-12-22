//! The file choosers' own tests, through the windows that own them. They
//! open a window of GTK's, so they need a display and to be asked for (CI
//! runs them under Xvfb), and skip otherwise.

const std = @import("std");
const testing = std.testing;
const ui = @import("../ui/ui.zig");
const gtk = @import("gtk.zig");
const dialog = @import("dialog.zig");
const Window = @import("window.zig").Window;
const makeApp = @import("tests_window.zig").makeApp;
const pumpUntil = @import("tests_app_hooks.zig").pumpUntil;

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "chooser", .{});
    }
};

/// The choosers a test has opened that GTK still has.
var choosers_left: usize = 0;

fn chooserGone(_: ?*anyopaque, _: *anyopaque) callconv(.c) void {
    choosers_left -= 1;
}

fn noChooserLeft(_: void) bool {
    return choosers_left == 0;
}

test "file choosers are modal for their owner and cancel when it closes" {
    // A native chooser opens a window of its own. Only run under Xvfb.
    if (std.c.getenv("NANOUI_TEST_NATIVE_FILE_CHOOSER") == null) return error.SkipZigTest;
    const app = try makeApp(testing.allocator);
    defer app.destroy();
    var page: Page = .{};
    const other = try app.newWindow(.{ .title = "Other", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
    const Probe = struct {
        owner: *Window,
        close_source: ?c_uint = null,
        deadline_source: ?c_uint = null,
        modal_to_owner: bool = false,
        refused_second: bool = false,

        fn start(probe: *@This()) void {
            probe.close_source = gtk.api.g_timeout_add(50, close, probe);
            probe.deadline_source = gtk.api.g_timeout_add(5000, deadline, null);
        }

        fn stop(probe: *@This()) void {
            if (probe.close_source) |id| _ = gtk.api.g_source_remove(id);
            if (probe.deadline_source) |id| _ = gtk.api.g_source_remove(id);
        }

        fn deadline(_: ?*anyopaque) callconv(.c) c_int {
            @panic("file chooser did not settle after its owner closed");
        }

        fn close(ctx: ?*anyopaque) callconv(.c) c_int {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            probe.close_source = null;
            if (probe.owner.file_chooser) |wait| {
                const native = wait.chooser;
                choosers_left += 1;
                gtk.api.g_object_weak_ref(native, chooserGone, null);
                probe.modal_to_owner = gtk.api.gtk_native_dialog_get_modal(native) != 0 and
                    gtk.api.gtk_native_dialog_get_transient_for(native) == probe.owner.gtkwindow;
                _ = dialog.saveForWindow(testing.allocator, probe.owner, .{}) catch |err| {
                    probe.refused_second = err == error.ChooserBusy;
                };
            }
            probe.owner.close();
            return 0;
        }
    };

    {
        const opener = try app.newWindow(.{ .title = "Open owner", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
        var opening: Probe = .{ .owner = opener };
        opening.start();
        defer opening.stop();
        try testing.expectEqual(null, try dialog.openForWindow(testing.allocator, opener, .{}));
        try testing.expect(opening.modal_to_owner and opening.refused_second);
    }
    {
        const saver = try app.newWindow(.{ .title = "Save owner", .visible = false, .content = .{ .view = .init(&page, Page.view) } });
        var saving: Probe = .{ .owner = saver };
        saving.start();
        defer saving.stop();
        try testing.expectEqual(null, try dialog.saveForWindow(testing.allocator, saver, .{}));
        try testing.expect(saving.modal_to_owner and saving.refused_second);
    }
    try testing.expect(!other.closed);
    // GTK 4's choosers go a while after they answer (`dialog.freeChooser`).
    // One closed while it still read its folder says it could not, in an
    // error box that opens whenever the reading ends, takes the focus, and
    // goes only with its chooser. Later tests ask which of the process's
    // windows has the focus: leave them neither.
    try testing.expect(pumpUntil(10_000, {}, noChooserLeft));
}
