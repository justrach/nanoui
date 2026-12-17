//! The open dialog without showing it: what it was asked for, read back from
//! the dialog itself, and the paths out of a shell item array; the save
//! dialog's request, owned by the window it is for.
const std = @import("std");
const testing = std.testing;
const w = @import("win32.zig");
const dialog = @import("dialog.zig");
const Com = @import("webview2.zig").Com;
const ui = @import("../ui/ui.zig");
const App = @import("app.zig").App;

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, flags: u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "shell32" fn SHCreateShellItemArrayFromShellItem(item: *Com, iid: *const w.Guid, out: *?*anyopaque) callconv(.winapi) i32;

const iid_shell_item_array: w.Guid = .{ .a = 0xb63ea76d, .b = 0x1f85, .c = 0x456f, .d = .{ 0xa1, 0x9c, 0x48, 0x15, 0x9e, 0xfa, 0x85, 0x8b } };

test "an open dialog asked for folders picks folders, several when asked" {
    // The main thread's apartment, as the app makes it.
    if (CoInitializeEx(null, 0x2) < 0) return error.SkipZigTest;
    defer CoUninitialize();
    var texts: dialog.Texts = .{};
    const folders = try dialog.make(.{ .files = false, .directories = true, .multiple = true, .title = "Sources", .button = "Add", .directory = "C:\\Windows" }, &texts);
    defer folders.release();
    const f = dialog.options(folders);
    try testing.expect(f & dialog.fos.pick_folders != 0);
    try testing.expect(f & dialog.fos.allow_multiselect != 0);
    try testing.expect(f & dialog.fos.force_file_system != 0);

    // Files, one at a time: the default.
    var file_texts: dialog.Texts = .{};
    const files = try dialog.make(.{ .extensions = &.{ "png", "jpg" } }, &file_texts);
    defer files.release();
    try testing.expectEqual(@as(u32, 0), dialog.options(files) & (dialog.fos.pick_folders | dialog.fos.allow_multiselect));
    // Files and folders both: files, as on Linux.
    var both_texts: dialog.Texts = .{};
    const both = try dialog.make(.{ .files = true, .directories = true }, &both_texts);
    defer both.release();
    try testing.expectEqual(@as(u32, 0), dialog.options(both) & dialog.fos.pick_folders);
}

test "a shell item array's paths come back as WTF-8" {
    if (CoInitializeEx(null, 0x2) < 0) return error.SkipZigTest;
    defer CoUninitialize();
    var raw: ?*anyopaque = null;
    if (dialog.SHCreateItemFromParsingName(std.unicode.utf8ToUtf16LeStringLiteral("C:\\Windows"), null, &dialog.iid_shell_item, &raw) < 0) return error.SkipZigTest;
    const item: *Com = @ptrCast(@alignCast(raw.?));
    defer item.release();
    var array_raw: ?*anyopaque = null;
    try testing.expect(SHCreateShellItemArrayFromShellItem(item, &iid_shell_item_array, &array_raw) >= 0);
    const items: *Com = @ptrCast(@alignCast(array_raw.?));
    defer items.release();
    const got = try dialog.paths(testing.allocator, items);
    defer dialog.freePaths(testing.allocator, got);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expect(std.ascii.eqlIgnoreCase(got[0], "C:\\Windows"));
}

const Page = struct {
    fn view(_: *Page, c: *ui.Context) void {
        ui.text(c, "owner", .{});
    }
};

test "a save dialog is owned by the window it is for, with the name, title and types asked" {
    const gpa = testing.allocator;
    const app = try gpa.create(App);
    app.* = .{
        .gpa = gpa,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .options = .{ .quit_on_last_window_closed = false },
        .flags = .{ .hidden = true },
        .gui = true,
    };
    defer app.destroy();
    var p: Page = .{};
    const win = try app.newWindow(.{ .title = "owner", .width = 200, .height = 120, .visible = false, .content = .{ .view = .init(&p, Page.view) } });
    const owner = win.hwnd orelse return error.SkipZigTest;

    var texts: dialog.SaveTexts = .{};
    const ofn = dialog.saveRequest(.{ .name = "notes.txt", .title = "Export", .extensions = &.{"txt"} }, owner, &texts);
    try testing.expectEqual(@as(?w.HWND, owner), ofn.hwndOwner);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("notes.txt"), std.mem.sliceTo(ofn.lpstrFile[0..ofn.nMaxFile], 0));
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Export"), std.mem.span(ofn.lpstrTitle.?));
    try testing.expect(ofn.lpstrFilter != null);
    try testing.expectEqual(@as(u32, 1), ofn.nFilterIndex);
    try testing.expect(ofn.Flags & w.OFN_OVERWRITEPROMPT != 0);
}
