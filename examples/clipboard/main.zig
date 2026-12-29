//! zig build run-clipboard
//! Read on demand. Ctrl/Cmd+V previews files and images even in the editor,
//! but leaves ordinary text paste to the editor's selection and undo stack.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const clipboard = if (builtin.is_test) @import("tests.zig").clipboard else nanoui.clipboard;
const paste_key: ui.Shortcut = .{ .cmd = true, .key = 'v' };
const paste_label = if (builtin.os.tag == .macos) "Cmd+V" else "Ctrl+V";

const Preview = union(enum) {
    empty,
    text: []u8,
    image: []u8,
    files: [][]u8,
    notice: []const u8,

    fn free(self: Preview, gpa: std.mem.Allocator) void {
        switch (self) {
            .text, .image => |bytes| gpa.free(bytes),
            .files => |paths| nanoui.dialog.freePaths(gpa, paths),
            else => {},
        }
    }
};

pub const Demo = struct {
    gpa: std.mem.Allocator,
    draft: ui.TextBuffer = .{},
    preview: Preview = .empty,
    revision: usize = 0,
    generation: isize,
    status: []const u8 = "Ready",

    pub fn init(gpa: std.mem.Allocator) Demo {
        var s: Demo = .{ .gpa = gpa, .generation = clipboard.changeCount() };
        s.draft.set("Hello from nanoui!\nTry copying both lines.");
        return s;
    }

    pub fn deinit(s: *Demo) void {
        s.draft.deinit();
        s.preview.free(s.gpa);
    }

    fn show(s: *Demo, preview: Preview) void {
        s.preview.free(s.gpa);
        s.preview = preview;
        s.revision +%= 1;
        s.generation = clipboard.changeCount();
        s.status = switch (preview) {
            .text => "Text",
            .image => "PNG image",
            .files => "Files",
            .empty => "Ready",
            .notice => "Unavailable",
        };
    }

    fn read(s: *Demo, kind: enum { text, image, files }) !void {
        switch (kind) {
            .text => if (try clipboard.readText(s.gpa)) |text| s.show(.{ .text = text }) else s.show(.{ .notice = "No text on the clipboard" }),
            .image => if (try clipboard.readImage(s.gpa)) |bytes| s.show(.{ .image = bytes }) else s.show(.{ .notice = "No image on the clipboard" }),
            .files => if (try clipboard.readFiles(s.gpa)) |paths| s.show(.{ .files = paths }) else s.show(.{ .notice = "No files on the clipboard" }),
        }
    }

    fn paste(s: *Demo, c: *ui.Context) !void {
        const pressed = c.input.shortcut orelse return;
        if (!std.meta.eql(pressed.native(), paste_key.native())) return;
        // Some programs offer both a file list and a text representation.
        if (try clipboard.readFiles(s.gpa)) |paths| {
            s.show(.{ .files = paths });
        } else if (try clipboard.readImage(s.gpa)) |bytes| {
            s.show(.{ .image = bytes });
        } else if (c.focus_is_text) {
            return;
        } else try s.read(.text);
        _ = c.shortcut(paste_key);
    }

    /// What the preview shows, as content to write; null when it shows none.
    fn shown(s: *const Demo) ?clipboard.Content {
        return switch (s.preview) {
            .text => |text| .{ .text = text },
            .image => |bytes| .{ .png = bytes },
            .files => |paths| .{ .files = paths },
            .empty, .notice => null,
        };
    }

    /// Puts what the preview shows back on the clipboard, as one write.
    fn copyBack(s: *Demo) void {
        const content = s.shown() orelse return;
        clipboard.write(s.gpa, content) catch |err| {
            s.status = switch (err) {
                error.Unsupported => "Not supported here",
                else => "Could not copy",
            };
            return;
        };
        s.generation = clipboard.changeCount();
        s.status = "Copied back";
    }

    fn failed(s: *Demo) void {
        s.show(.{ .notice = "Could not read the clipboard" });
    }

    pub fn view(s: *Demo, c: *ui.Context) void {
        s.paste(c) catch s.failed();
        const compact = c.size.w < 500;
        const th = c.theme;
        const page = ui.div(c).column().sizeFull().p(if (compact) 14 else 24).gap(16).bg(th.background);
        defer page.end();
        {
            const header = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer header.end();
            if (!compact) {
                const mark = ui.div(c).size(38, 38).center().bg(th.accent).rounded(10);
                defer mark.end();
                ui.icon(c, "doc.on.doc", .{ .size = 23, .color = th.accent_text });
            }
            ui.text(c, "Clipboard", .{ .size = 24, .weight = .bold });
            ui.spacer(c);
            if (ui.button(c, "Check changes", .{ .icon = "arrow.clockwise", .size = 13, .focusable = true }).clicked) {
                const now = clipboard.changeCount();
                s.status = if (s.generation == now) "Unchanged" else "Clipboard changed";
                s.generation = now;
            }
        }
        {
            const card = ui.div(c).column().wFull().bg(th.surface).rounded(14).p(16).gap(10);
            defer card.end();
            {
                const bar = ui.div(c).row().wFull().itemsCenter();
                defer bar.end();
                ui.text(c, "Text editor", .{ .size = 16, .weight = .semibold });
                ui.spacer(c);
                if (ui.button(c, "Copy text", .{ .variant = .primary, .icon = "square.on.square", .size = 13, .focusable = true, .disabled = s.draft.text().len == 0 }).clicked) {
                    clipboard.writeText(s.draft.text());
                    s.generation = clipboard.changeCount();
                    s.status = "Copy requested";
                }
            }
            _ = ui.textArea(c, &s.draft, .{ .placeholder = "Type or paste text here", .min_lines = 4, .max_lines = 4, .submit_on_return = false, .bare = false, .size = 15 });
        }
        {
            const panel = ui.div(c).column().wFull().grow().bg(th.surface).rounded(14).p(16).gap(12);
            defer panel.end();
            {
                const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
                defer bar.end();
                if (!compact) {
                    ui.text(c, "Preview", .{ .size = 16, .weight = .semibold });
                    ui.spacer(c);
                }
                if (ui.button(c, "Text", .{ .icon = "doc.text", .size = 13, .focusable = true }).clicked) s.read(.text) catch s.failed();
                if (ui.button(c, "Image", .{ .icon = "photo", .size = 13, .focusable = true }).clicked) s.read(.image) catch s.failed();
                if (ui.button(c, "Files", .{ .icon = "folder", .size = 13, .focusable = true }).clicked) s.read(.files) catch s.failed();
            }
            ui.divider(c);
            s.drawPreview(c);
            {
                const bar = ui.div(c).row().wFull().itemsCenter();
                defer bar.end();
                ui.spacer(c);
                const copy = ui.button(c, "Copy back", .{
                    .icon = "square.on.square",
                    .size = 13,
                    .focusable = true,
                    .disabled = s.shown() == null,
                });
                if (copy.clicked) s.copyBack();
            }
        }
        {
            const footer = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer footer.end();
            ui.text(c, s.status, .{ .size = 13, .weight = .medium });
            ui.spacer(c);
            ui.textf(c, .{ .color = th.muted, .size = 13 }, "Change ID   {d}", .{s.generation});
        }
    }

    fn drawPreview(s: *Demo, c: *ui.Context) void {
        const th = c.theme;
        const box = ui.div(c).column().wFull().grow().gap(8).scrollY();
        defer box.end();
        switch (s.preview) {
            .empty, .notice => {
                _ = box.center();
                ui.icon(c, "doc.on.doc", .{ .size = 32, .color = th.accent });
                ui.text(c, if (s.preview == .notice) s.preview.notice else "Choose a format above", .{ .weight = .medium });
                ui.text(c, "Or press " ++ paste_label ++ " to preview a paste", .{ .color = th.muted, .size = 13 });
            },
            .text => |text| {
                ui.text(c, if (text.len == 0) "(Empty text)" else text, .{ .wrap = true, .size = 15 });
            },
            .image => |bytes| {
                // Refit the picture after a resize, leaving room for its caption.
                _ = box.center();
                c.node(box.index).layout_dependent = true;
                const bounds = c.rects.get(box.id()) orelse return;
                if (!ui.image(c, .{
                    .key = c.print("clipboard-{d}", .{s.revision}),
                    .bytes = bytes,
                    .scale = 1,
                    .max_width = @max(1, bounds.w),
                    .max_height = @max(1, bounds.h - 28),
                })) ui.text(c, "Could not display this image", .{ .color = th.muted });
                ui.textf(c, .{ .color = th.muted, .size = 12 }, "PNG   {d} bytes", .{bytes.len});
            },
            .files => |paths| {
                ui.textf(c, .{ .color = th.muted, .size = 12 }, "{d} selected", .{paths.len});
                for (paths) |path| ui.text(c, path, .{ .wrap = true });
            },
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "Clipboard" });
    defer app.destroy();
    var state = Demo.init(std.heap.c_allocator);
    defer state.deinit();
    _ = try app.newWindow(.{
        .title = "nanoui clipboard",
        .width = 680,
        .height = 560,
        .min_width = 360,
        .min_height = 460,
        .content = .{ .view = .init(&state, Demo.view) },
    });
    try app.run();
}

test {
    _ = @import("tests.zig");
}
