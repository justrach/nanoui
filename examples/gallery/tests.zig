//! Offscreen `ui.Tester` tests for the gallery: every page at desktop and
//! phone sizes (and idle quiescence), the `⌘K` command palette, the Studio
//! dock + folded tool timeline + composer, and captioned password field
//! accessibility redaction.
const std = @import("std");
const testing = std.testing;
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const main_mod = @import("main.zig");
const phone = @import("phone.zig");
const catalog = @import("catalog.zig");
const Gallery = main_mod.Gallery;

fn initGallery(g: *Gallery) void {
    g.add("Write a UI toolkit in Zig");
    g.add("Draw it with Metal");
    g.add("Ship it");
    g.items[1].done = true;
}

test "every gallery page builds and settles at desktop and phone sizes" {
    var g: Gallery = .{};
    defer g.deinit();
    initGallery(&g);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 640 });
    defer t.deinit();

    for (0..catalog.page_count) |i| {
        g.page = i;
        t.settle(2);
        try testing.expect(t.ctx.nodes.items.len > 4);
        // The desktop shows the Kit demo as its components' pages.
        if (i == catalog.kit_demo) try testing.expectEqual(@as(usize, catalog.first_component), g.page);
        // Glass, Motion and the components that move on their own (a
        // spinner, a skeleton's breath, an indeterminate bar) keep drawing.
        const id = if (catalog.component(g.page)) |comp| comp.id else "";
        const moving = i == 4 or i == 5 or std.mem.eql(u8, id, "spinner") or std.mem.eql(u8, id, "skeleton") or std.mem.eql(u8, id, "progress");
        if (!moving) {
            try testing.expect(!t.ctx.animating);
            try testing.expect(t.ctx.frame_in == null);
        }
    }

    t.resize(390, 844);
    t.settle(2);
    try testing.expect(t.hasText("Studio"));
    try t.clickText("Studio");
    t.settle(2);
    try testing.expect(g.open);
    try testing.expectEqual(@as(usize, 7), g.page);
    try testing.expect(t.hasText("Transcript"));

    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    t.settle(2);
    try testing.expect(!g.open);
}

test "command palette opens on shortcut, filters, navigates, and closes on escape" {
    var g: Gallery = .{};
    defer g.deinit();
    initGallery(&g);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 640 });
    defer t.deinit();
    t.settle(1);

    try testing.expect(t.shortcut(.{ .key = 'k', .cmd = true }));
    t.settle(1);
    try testing.expect(g.palette.open);
    try testing.expect(t.hasText("Jump to a page or run an action…"));

    const page_before_typing = g.page;
    t.ctx.input.key = .enter;
    t.typeText("studio");
    try testing.expect(g.palette.open);
    try testing.expectEqual(page_before_typing, g.page);
    try testing.expectEqualStrings("studio", g.palette.query.text());
    t.frame();
    _ = t.shortcut(.{ .key = ui.Shortcut.enter });
    t.settle(1);
    try testing.expect(!g.palette.open);
    try testing.expectEqual(@as(usize, 7), g.page);

    try testing.expect(t.shortcut(.{ .key = 'k', .cmd = true }));
    t.settle(1);
    try testing.expect(g.palette.open);
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    t.settle(1);
    try testing.expect(!g.palette.open);
}

fn paletteSelected(t: *ui.Tester) !?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |item| if (item.selected) for (phone.pages) |page| {
        if (std.mem.eql(u8, page[0], item.label)) return page[0];
    };
    return null;
}

test "command palette: keyboard only, wrapping highlight, input-method keys stay with the field, focus returns" {
    var g: Gallery = .{ .page = 1 };
    defer g.deinit();
    initGallery(&g);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 640 });
    defer t.deinit();
    t.settle(1);
    try t.clickText("Something to do");
    t.frame();
    const field = t.ctx.focus;
    try testing.expect(field != 0);

    try testing.expect(t.shortcut(.{ .key = 'k', .cmd = true }));
    t.settle(1);
    try testing.expectEqual(@as(?kit.picker.Id, 0), g.palette.active);
    try testing.expectEqualStrings("Controls", (try paletteSelected(&t)).?);
    // Up from the first entry wraps to the last; Down comes back.
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.up }));
    try testing.expectEqual(@as(?kit.picker.Id, phone.pages.len + 4), g.palette.active);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?kit.picker.Id, 0), g.palette.active);

    // While the input method composes, Escape is its own, not the palette's.
    t.textOps(&.{.{ .set_marked = .{ .text = "stu", .sel_start = 3, .sel_len = 0 } }});
    try testing.expect(g.palette.composition.active);
    try testing.expect(!t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(g.palette.open);
    t.textOps(&.{.{ .insert = "stu" }});
    t.frame();
    try testing.expectEqualStrings("stu", g.palette.query.text());
    try testing.expectEqual(@as(?kit.picker.Id, 7), g.palette.active);
    try testing.expectEqualStrings("Studio", (try paletteSelected(&t)).?);
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.up }));
    try testing.expectEqual(@as(?kit.picker.Id, 7), g.palette.active);

    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.escape }));
    t.settle(1);
    try testing.expect(!g.palette.open);
    try testing.expectEqual(@as(usize, 1), g.page);
    try testing.expectEqual(field, t.ctx.focus);

    try testing.expect(t.shortcut(.{ .key = 'k', .cmd = true }));
    t.settle(1);
    t.typeText("studio");
    t.frame();
    try testing.expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    t.settle(1);
    try testing.expect(!g.palette.open);
    try testing.expectEqual(@as(usize, 7), g.page);
}

test "studio folded tool timeline expands and composer appends note" {
    var g: Gallery = .{ .page = 7 };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 640 });
    defer t.deinit();
    t.settle(2);

    try testing.expect(t.hasText("Ran 3 checks"));
    try testing.expect(!t.hasText("access.tree · verified 0 unlabeled controls"));
    try testing.expect(!t.ctx.animating);
    try testing.expect(t.ctx.frame_in == null);

    try t.clickText("Ran 3 checks");
    t.settle(1);
    try testing.expect(t.hasText("access.tree · verified 0 unlabeled controls"));

    try t.clickText("Append a note to transcript…");
    t.typeText("ship it");
    try t.clickText("Send");
    t.settle(1);
    try testing.expect(t.hasText("Queued note: ship it"));
}

/// Scrolls the page until the text `s` is in the window: how far down the
/// page it sits depends on the fonts, which differ by platform. The wheel
/// goes to the page's right margin, which no card covers.
fn scrollIntoView(t: *ui.Tester, s: []const u8) !void {
    const x = t.size.w - 8;
    const y = t.size.h / 2;
    for (0..20) |_| {
        const r = t.findText(s) orelse return error.TextNotFound;
        // Room below for the row the text heads, a text field included.
        if (r.y >= 0 and r.y + r.h + 64 <= t.size.h) return;
        t.scroll(x, y, y - r.y);
        t.settle(1);
        const moved = t.findText(s) orelse return error.TextNotFound;
        // At the end of the page: enough if the text itself is shown.
        if (moved.y == r.y) break;
    }
    const r = t.findText(s) orelse return error.TextNotFound;
    if (r.y < 0 or r.y + r.h > t.size.h) return error.NotInView;
}

test "controls password field has caption label and redacts value in accessibility tree" {
    var g: Gallery = .{ .page = 0 };
    defer g.deinit();
    g.secret.set("s3cr3t");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 960 });
    defer t.deinit();
    t.settle(1);
    try scrollIntoView(&t, "Password");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var els: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &els);

    var found_password = false;
    for (els.items) |el| {
        if (el.role == .text_field and std.mem.eql(u8, el.label, "Password")) {
            found_password = true;
            try testing.expectEqualStrings("", el.value);
        }
        try testing.expect(std.mem.indexOf(u8, el.value, "s3cr3t") == null);
    }
    try testing.expect(found_password);
}

test "controls notes label counts UTF-8 bytes and lines" {
    var g: Gallery = .{};
    defer g.deinit();
    g.notes.set("e\u{301}\u{1f469}\u{200d}\u{1f4bb}\n\u{65e5}");
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 1200 });
    defer t.deinit();
    try testing.expect(t.hasText("18 UTF-8 bytes, 2 lines."));
}

test "controls scroll probe reports received and consumed deltas" {
    var g: Gallery = .{};
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 1200 });
    defer t.deinit();
    t.settle(1);

    try scrollIntoView(&t, "Mouse wheel or two-finger trackpad.");
    const prompt = t.findText("Mouse wheel or two-finger trackpad.").?;
    const x = prompt.x + prompt.w / 2;
    const y = prompt.y + prompt.h / 2;
    t.moveTo(x, y);
    t.ctx.input.precise = true;
    t.ctx.input.scroll_phase = .began;
    t.scroll(x, y, -32);
    try testing.expectEqual(@as(f32, -32), g.scroll_received_y);
    try testing.expectEqual(@as(f32, 32), g.scroll_consumed_y);
    try testing.expect(g.scroll_precise);
    try testing.expectEqualStrings("began", g.scroll_phase);
    try testing.expect(t.hasText("Input x 0.0 y -32.0"));
    try testing.expect(t.hasText("Mode precise | phase began"));

    t.scroll(x, y, -300);
    try testing.expectEqual(@as(f32, -300), g.scroll_received_y);
    try testing.expectEqual(@as(f32, 148), g.scroll_consumed_y);
    try testing.expectEqual(@as(f32, 180), g.scroll_probe_y);
    t.scroll(x, y, -40);
    try testing.expectEqual(@as(f32, -40), g.scroll_received_y);
    try testing.expectEqual(@as(f32, 0), g.scroll_consumed_y);

    t.hscroll(x, y, -18);
    try testing.expectEqual(@as(f32, -18), g.scroll_received_x);
    try testing.expectEqual(@as(f32, 18), g.scroll_consumed_x);
    try testing.expectEqual(@as(f32, 18), g.scroll_probe_x);

    t.ctx.input.precise = false;
    t.ctx.input.scroll_phase = .none;
    t.scroll(x, y, 15);
    try testing.expectEqual(@as(f32, 15), g.scroll_received_y);
    try testing.expectEqual(@as(f32, -15), g.scroll_consumed_y);
    try testing.expectEqual(@as(f32, 165), g.scroll_probe_y);
    try testing.expect(!g.scroll_precise);
    try testing.expectEqualStrings("none", g.scroll_phase);

    g.page = 0;
    g.open = true;
    t.resize(390, 844);
    t.settle(2);
    try testing.expect(t.hasText("Scroll input"));
}

test "the sidebar files components in groups that open, and a jump opens the group it lands in" {
    var g: Gallery = .{};
    defer g.deinit();
    initGallery(&g);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 1040, .height = 760 });
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("FOUNDATIONS") and t.hasText("COMPONENTS") and t.hasText("DEMOS"));
    // Shut, a group's members are not drawn.
    try testing.expect(!t.hasText("Icon button"));
    try t.clickText("Buttons");
    t.settle(30);
    try t.clickText("Icon button");
    t.settle(2);
    try testing.expectEqual(catalog.find("icon-button"), g.page);
    try testing.expect(t.containsText("src/kit/button.zig"));
    // A page reached another way (the palette, the command line) opens its group.
    g.page = catalog.find("dialog").?;
    t.settle(30);
    try testing.expect(t.hasText("Sheet"));
}

test "the foundations list the theme's colors and filter the icons" {
    var g: Gallery = .{ .page = catalog.colors };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 1040, .height = 760 });
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("accent") and t.hasText("#0a84ff"));
    g.page = catalog.icons;
    t.settle(2);
    try testing.expect(t.containsText(c_count(&g)));
    g.foundations.icon_search.set("chevron");
    t.settle(2);
    try testing.expect(t.hasText("chevron.down"));
    try testing.expect(!t.hasText("trash"));
}

const Captioned = struct {
    g: *Gallery,
    fn view(self: *@This(), c: *ui.Context) void {
        c.title_bar_insets = .{ .right = 3 * kit.caption.width, .top = kit.caption.height };
        Gallery.view(self.g, c);
    }
};

test "Gallery uses the full width below the caption buttons for icon search" {
    var g: Gallery = .{ .page = catalog.icons };
    defer g.deinit();
    var host: Captioned = .{ .g = &g };
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&host, Captioned.view), .{ .width = 1040, .height = 700 });
    defer t.deinit();
    for ([_]f32{ 1040, 600 }) |width| {
        g.foundations.icon_search.clear();
        t.resize(width, 700);
        t.settle(2);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var tree: std.ArrayList(ui.access.Element) = .empty;
        try ui.access.tree(&t.ctx, arena.allocator(), &tree);
        const field = for (tree.items) |el| {
            if (el.role == .text_field and std.mem.eql(u8, el.label, "Search icons")) break el.rect;
        } else return error.MissingIconSearch;
        try testing.expect(field.y >= t.ctx.title_bar_height);
        try testing.expect(field.x + field.w > width - t.ctx.title_bar_insets.right);
        t.click(field.x + field.w - 2, field.y + 1);
        t.typeText("chevron");
        try testing.expectEqualStrings("chevron", g.foundations.icon_search.text());
    }
}

fn c_count(_: *Gallery) []const u8 {
    const S = struct {
        var buf: [32]u8 = undefined;
    };
    return std.fmt.bufPrint(&S.buf, "{d} icons", .{ui.icons.all.len}) catch "";
}

test {
    _ = catalog;
}

test "Backdrop: gallery material buttons keep the demo and host choices independent" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .ios or builtin.abi.isAndroid()) return error.SkipZigTest;
    var g: Gallery = .{ .page = 8 };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 1040, .height = 900 });
    defer t.deinit();
    t.settle(2);
    const original = g.windows.host_backdrop;
    for ([_]nanoui.Backdrop{ .auto, .blur, .none }, [_][]const u8{ "Auto", "Blur", "None" }) |mode, label| {
        try t.clickText(label);
        t.settle(2);
        try testing.expectEqual(mode, g.windows.demo_backdrop);
        try testing.expectEqual(original, g.windows.host_backdrop);
    }
}

test "a closed demo window clears the pointer only if it is the one held" {
    // What the review asked for: closing the demo through *its own* window
    // must clear `demo_window`, not just the page's Toggle. The identity check
    // is what makes a deferred close safe — by the time it runs, the toggle may
    // already have opened a replacement, and clearing then would lose it.
    const windows = @import("windows.zig");
    var d: windows.Demo = .{};

    // Two addresses that are never dereferenced: the callback only compares
    // them, so this needs no live window and no app.
    const first: *nanoui.Window = @ptrFromInt(@alignOf(nanoui.Window) * 8);
    const second: *nanoui.Window = @ptrFromInt(@alignOf(nanoui.Window) * 16);

    d.demo_window = first;
    windows.Demo.closed(@ptrCast(&d), first);
    try testing.expectEqual(@as(?*nanoui.Window, null), d.demo_window);

    // A deferred close for a window that is no longer the one held must leave
    // the replacement alone.
    d.demo_window = second;
    windows.Demo.closed(@ptrCast(&d), first);
    try testing.expectEqual(second, d.demo_window.?);
}

test "gallery dialog page shows compound-extension recipes and settles cleanly" {
    var g: Gallery = .{ .page = catalog.find("dialog").? };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 760 });
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("sample.tsv.gz"));
    try testing.expect(t.hasText("DATA.TSV.GZ"));
    try testing.expect(t.hasText("notes.txt.gz"));
    try testing.expect(!t.ctx.animating);
    try testing.expect(t.ctx.frame_in == null);
}

fn expectNoSecretLeak(t: *ui.Tester, secret: []const u8) !void {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| try testing.expect(std.mem.indexOf(u8, tx.str, secret) == null),
        else => {},
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    for (tree.items) |el| {
        try testing.expect(std.mem.indexOf(u8, el.label, secret) == null);
        try testing.expect(std.mem.indexOf(u8, el.value, secret) == null);
    }
}

test "gallery secure prompt hides secret from accessibility, cancels once, and wipes buffer" {
    var g: Gallery = .{ .page = catalog.find("dialog").? };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 760 });
    defer t.deinit();
    t.settle(1);

    try t.clickText("Secure prompt…");
    t.settle(1);
    try testing.expect(g.components.dialogs.prompt_open);
    t.typeText("s3cr3t-tok3n");
    t.frame();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    const pw = for (tree.items) |el| {
        if (el.role == .text_field and std.mem.eql(u8, el.label, "API token")) break el;
    } else return error.MissingPromptField;
    try testing.expect(pw.password);
    try testing.expectEqualStrings("", pw.value);
    try expectNoSecretLeak(&t, "s3cr3t-tok3n");

    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    t.settle(1);
    try testing.expect(!g.components.dialogs.prompt_open);
    try testing.expect(!g.components.dialogs.prompt_session.isOpen());
    try testing.expectEqual(@as(usize, 1), g.components.dialogs.cancels);
    try testing.expectEqual(@as(usize, 0), g.components.dialogs.submits);
    try testing.expectEqual(@as(usize, 0), g.components.dialogs.prompt_buf.text().len);

    try t.clickText("Secure prompt…");
    t.settle(1);
    t.typeText("my-api-key");
    t.frame();
    try t.clickText("Submit");
    t.settle(1);
    try testing.expect(!g.components.dialogs.prompt_open);
    try testing.expectEqual(@as(usize, 1), g.components.dialogs.submits);
    try testing.expectEqual(@as(usize, 1), g.components.dialogs.cancels);
    try testing.expectEqual(@as(usize, 10), g.components.dialogs.last_len);
    try testing.expectEqual(@as(usize, 0), g.components.dialogs.prompt_buf.text().len);
    try expectNoSecretLeak(&t, "my-api-key");
    try testing.expect(t.hasText("Submitted (10 bytes, redacted)"));
}

test "Tasks: Edit ▸ Undo Remove Task brings a removed task back, and Redo removes it again" {
    var g: Gallery = .{ .page = 1 };
    defer g.deinit();
    initGallery(&g);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 960, .height = 640 });
    defer t.deinit();
    t.settle(1);
    try testing.expect(!t.ctx.undoItem(.undo).enabled);

    try t.clickText("Remove");
    t.settle(1);
    try testing.expectEqual(@as(usize, 2), g.count);
    const it = t.ctx.undoItem(.undo);
    try testing.expect(it.enabled);
    try testing.expectEqualStrings("Remove Task", it.name);

    try testing.expect(t.chooseUndo(.undo));
    try testing.expectEqual(@as(usize, 3), g.count);
    try testing.expectEqualStrings("Write a UI toolkit in Zig", g.items[0].title[0..g.items[0].len]);
    try testing.expect(!t.ctx.undoItem(.undo).enabled);
    try testing.expectEqualStrings("Remove Task", t.ctx.undoItem(.redo).name);

    try testing.expect(t.chooseUndo(.redo));
    try testing.expectEqual(@as(usize, 2), g.count);
    try testing.expectEqualStrings("Draw it with Metal", g.items[0].title[0..g.items[0].len]);
}

test "Typography previews the edited sample and resets its font controls" {
    var g: Gallery = .{ .page = catalog.typography, .open = true };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 1040, .height = 760 });
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("Font rendering") and t.containsText("pt unwrapped"));
    const mixed = "World · 世界 · せかい · 세계 🌏";
    try testing.expect(t.hasText(mixed));
    try testing.expectEqual(@as(f32, 32), g.typography.size);
    try t.clickText("Emoji");
    try testing.expect(t.hasText("👋🏽 👩‍✈️ ✈️ 🌈 🐼 🚀"));
    try t.clickText("CJK");
    try testing.expectEqualStrings("中文 · 日本語 · 한국어", g.typography.sample.text());
    try testing.expect(!t.hasText(mixed));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree: std.ArrayList(ui.access.Element) = .empty;
    try ui.access.tree(&t.ctx, arena.allocator(), &tree);
    const field = for (tree.items) |el| {
        if (el.role == .text_field and std.mem.eql(u8, el.label, "Edit the sample text")) break el.rect;
    } else return error.MissingSampleField;
    const size = for (tree.items) |el| {
        if (el.role == .slider and std.mem.eql(u8, el.label, "Size")) break el.rect;
    } else return error.MissingSizeSlider;
    t.click(size.x + size.w / 2, size.y + size.h / 2);
    t.click(field.x + 8, field.y + field.h / 2);
    t.textOps(&.{.{ .select = .{ .anchor = 0, .caret = g.typography.sample.text().len } }});
    const sample = "office · שלום · 123";
    t.typeText(sample);
    try testing.expectEqualStrings(sample, g.typography.sample.text());
    try t.clickText("Mono");
    try t.clickText("Bold");
    try t.clickText("Ligatures");
    t.settle(1);
    const preview = for (t.ctx.nodes.items) |n| {
        if (n.content != .text) continue;
        const tx = n.content.text;
        if (tx.style.wrap and std.mem.eql(u8, tx.str, sample)) break tx;
    } else return error.MissingPreview;
    try testing.expectEqual(@as(f32, 42), preview.style.size);
    try testing.expect(preview.style.mono and preview.style.weight == .bold and !preview.style.ligatures);
    try t.clickText("Reset");
    try testing.expectEqual(@as(f32, 32), g.typography.size);
    try testing.expectEqual(@as(usize, 0), g.typography.family);
    try testing.expect(g.typography.ligatures and t.hasText(mixed));

    t.resize(390, 844);
    t.moveTo(0, 0);
    t.settle(2);
    const slider = t.findText("Tracking") orelse return error.MissingSlider;
    try testing.expect(slider.x >= 0 and slider.x + slider.w <= t.size.w);
    try testing.expect(!t.ctx.animating and t.ctx.frame_in == null);
}
