//! Hidden-window macOS tests for custom text view AppKit integration:
//! firstRectForCharacterRange / characterIndexForPoint, NSSpellChecker, context
//! menu + Look Up + NSServicesMenuRequestor (unique pasteboard), NSWritingToolsCoordinator,
//! and strict password-field exclusions.
const std = @import("std");
const testing = std.testing;
const objc = @import("../objc.zig");
const ui = @import("ui.zig");
const cf = @import("cf.zig");
const ts = @import("text_services.zig");
const textinput = @import("textinput.zig");
const services_mac = @import("text_services_mac.zig");
const App = @import("../app.zig").App;

const NSRange = textinput.NSRange;
const not_found: usize = @as(usize, std.math.maxInt(isize));

const Editor = struct {
    buf: std.ArrayList(u8) = .empty,
    revision: u64 = 1,
    anchor: usize = 0,
    caret: usize = 0,
    marked: ?[2]usize = null,
    focus_id: u64 = 0,
    use_password_field: bool = false,
    pw_buf: ui.TextBuffer = .{},
    caps: ts.Capabilities = .{ .autocorrect = true },
    origin: ui.Point = .{ .x = 24, .y = 40 },
    cell_w: f32 = 10,
    line_h: f32 = 20,

    fn deinit(ed: *Editor) void {
        ed.buf.deinit(testing.allocator);
        ed.pw_buf.deinit();
    }

    fn rectForRange(ctx: ?*anyopaque, range: ts.ByteRange) ?ts.RangeRect {
        const ed: *Editor = @ptrCast(@alignCast(ctx.?));
        const cl = range.clampIn(ed.buf.items);
        const u16_start: f32 = @floatFromInt(cf.utf16Offset(ed.buf.items, cl.start));
        const u16_end: f32 = @floatFromInt(cf.utf16Offset(ed.buf.items, cl.end));
        const w = @max(1.5, (u16_end - u16_start) * ed.cell_w);
        return .{
            .rect = .{ .x = ed.origin.x + u16_start * ed.cell_w, .y = ed.origin.y, .w = w, .h = ed.line_h },
            .actual = cl,
        };
    }

    fn indexForPoint(ctx: ?*anyopaque, pt: ui.Point) ?usize {
        const ed: *Editor = @ptrCast(@alignCast(ctx.?));
        if (pt.y < ed.origin.y or pt.y > ed.origin.y + ed.line_h) return null;
        if (pt.x <= ed.origin.x) return 0;
        const u16_off: cf.CFIndex = @intFromFloat(@floor((pt.x - ed.origin.x) / ed.cell_w));
        return cf.byteOffset(ed.buf.items, u16_off);
    }

    fn view(ed: *Editor, c: *ui.Context) void {
        const col = ui.div(c).column().p(16).gap(10);
        defer col.end();
        const box = ui.div(c).w(300).h(44);
        const it = c.interact(box.index, .{ .focusable = true, .text = true });
        ed.focus_id = it.id;
        if (!ed.use_password_field) {
            if (c.focus == 0) c.focus = it.id;
            if (c.focus == it.id) {
                for (c.input.opsFor(it.id)) |op| switch (op) {
                    .replace_range => |rep| {
                        _ = ts.applyToList(testing.allocator, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, rep);
                        c.changed = true;
                    },
                    .select => |sel| {
                        ed.anchor = @min(sel.anchor, ed.buf.items.len);
                        ed.caret = @min(sel.caret, ed.buf.items.len);
                        c.changed = true;
                    },
                    .insert => |txt| {
                        _ = ts.applyToList(testing.allocator, &ed.buf, &ed.revision, &ed.caret, &ed.anchor, &ed.marked, ed.caps, .{
                            .start = @min(ed.anchor, ed.caret),
                            .end = @max(ed.anchor, ed.caret),
                            .text = txt,
                        });
                        c.changed = true;
                    },
                    else => {},
                };
                c.focused_text = .{
                    .id = it.id,
                    .text = ed.buf.items,
                    .caret = ed.caret,
                    .anchor = ed.anchor,
                    .marked = ed.marked,
                    .caret_rect = .{ .x = ed.origin.x, .y = ed.origin.y, .w = 2, .h = ed.line_h },
                    .services = .{
                        .ctx = ed,
                        .rect_for_range = Editor.rectForRange,
                        .index_for_point = Editor.indexForPoint,
                        .revision = ed.revision,
                        .capabilities = ed.caps,
                    },
                };
            }
        }
        box.end();
        ui.key(c, "pw");
        _ = ui.textField(c, &ed.pw_buf, .{ .password = true });
    }
};

fn hiddenApp(arena: *std.heap.ArenaAllocator, env: *std.process.Environ.Map) !*App {
    return App.create(@as(std.process.Init, .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{ "text-services-test", "--nanoui-hidden" } } },
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = env,
        .preopens = .empty,
    }), .{ .quit_on_last_window_closed = false });
}

test "AppKit custom view point/range callbacks and password exclusions work headlessly" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const app = try hiddenApp(&arena, &env);
    defer app.destroy();

    var ed: Editor = .{};
    defer ed.deinit();
    try ed.buf.appendSlice(testing.allocator, "Hi 👋 teh");
    ed.pw_buf.set("s3cr3t");

    const win = try app.newWindow(.{
        .title = "TextServicesTest",
        .width = 400,
        .height = 240,
        .visible = false,
        .content = .{ .view = .init(&ed, Editor.view) },
    });
    const s = win.surface.?;
    s.frame();

    // UTF-16 range "teh" after "Hi 👋 " ("Hi " = 3 UTF-16 units, "👋" = 2, " " = 1 => location 6, len 3).
    var actual: NSRange = .{ .location = 0, .length = 0 };
    const screen_rect = objc.msg(
        objc.CGRect,
        s.nsview,
        "firstRectForCharacterRange:actualRange:",
        .{ NSRange{ .location = 6, .length = 3 }, &actual },
    );
    try testing.expectEqual(@as(usize, 6), actual.location);
    try testing.expectEqual(@as(usize, 3), actual.length);
    try testing.expect(screen_rect.size.width > 20);

    // Round-trip screen point near start of "teh" back to UTF-16 index 6.
    const idx = objc.msg(usize, s.nsview, "characterIndexForPoint:", .{objc.CGPoint{
        .x = screen_rect.origin.x + 2,
        .y = screen_rect.origin.y + screen_rect.size.height / 2,
    }});
    try testing.expectEqual(@as(usize, 6), idx);

    // Switch to password field: attributedSubstring & characterIndexForPoint refuse access.
    ed.use_password_field = true;
    ed.pw_buf.focus();
    s.frame();
    try testing.expect(s.ctx.focused_password);
    try testing.expect(objc.msg(?objc.Object, s.nsview, "attributedSubstringForProposedRange:actualRange:", .{ NSRange{ .location = 0, .length = 3 }, &actual }) == null);
    try testing.expectEqual(not_found, objc.msg(usize, s.nsview, "characterIndexForPoint:", .{objc.CGPoint{
        .x = screen_rect.origin.x + 2,
        .y = screen_rect.origin.y + screen_rect.size.height / 2,
    }}));
}

test "macOS Slice 1 & 2: NSSpellChecker suggestions, context menu Look Up, Services pasteboard, and password guard" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const app = try hiddenApp(&arena, &env);
    defer app.destroy();

    var ed: Editor = .{};
    defer ed.deinit();
    try ed.buf.appendSlice(testing.allocator, "teh fox");
    ed.anchor = 0;
    ed.caret = 3;
    ed.pw_buf.set("topsecret");

    const win = try app.newWindow(.{
        .title = "ServicesAndMenuTest",
        .width = 400,
        .height = 240,
        .visible = false,
        .content = .{ .view = .init(&ed, Editor.view) },
    });
    const s = win.surface.?;
    s.frame();

    // Slice 1: NSSpellChecker finds "teh", context menu offers a suggestion, applying updates buffer once.
    const f = s.ctx.focused_text.?;
    const miss = services_mac.checkSpelling(s, f, 0, "en") orelse return error.ExpectedMisspelling;
    try testing.expectEqual(@as(usize, 0), miss.start);
    try testing.expectEqual(@as(usize, 3), miss.end);

    s.ctx.input.mouse = .{ .x = ed.origin.x + 5, .y = ed.origin.y + 5 };
    const menu = services_mac.buildMenu(s, "en");
    defer objc.release(menu);
    const n_items = objc.msg(objc.NSInteger, menu, "numberOfItems", .{});
    var saw_lookup = false;
    var first_sug: ?objc.Object = null;
    for (0..@as(usize, @intCast(n_items))) |i| {
        const item = objc.msg(objc.Object, menu, "itemAtIndex:", .{@as(objc.NSInteger, @intCast(i))});
        const title = objc.fromNSString(objc.msg(?objc.Object, item, "title", .{}));
        if (std.mem.startsWith(u8, title, "Look Up ")) saw_lookup = true;
        if (first_sug == null) {
            if (objc.msg(?objc.SEL, item, "action", .{})) |sel_ptr| {
                _ = sel_ptr;
                if (objc.msg(objc.NSInteger, item, "tag", .{}) == 0 and !std.mem.eql(u8, title, "Cut") and !std.mem.eql(u8, title, "Copy") and !std.mem.eql(u8, title, "Paste") and !std.mem.eql(u8, title, "Select All") and !std.mem.startsWith(u8, title, "Look Up ")) {
                    first_sug = item;
                }
            }
        }
    }
    try testing.expect(saw_lookup);
    const sugg_item = first_sug orelse return error.MissingSpellingSuggestion;
    const chosen_word = try arena.allocator().dupe(u8, objc.fromNSString(objc.msg(?objc.Object, sugg_item, "title", .{})));
    objc.msg(void, s.nsview, "applySpellingSuggestion:", .{sugg_item});
    try testing.expect(std.mem.startsWith(u8, ed.buf.items, chosen_word));
    try testing.expectEqual(@as(u64, 2), ed.revision);

    // Repeating stale suggestion does nothing.
    objc.msg(void, s.nsview, "applySpellingSuggestion:", .{sugg_item});
    try testing.expectEqual(@as(u64, 2), ed.revision);

    // Look Up target resolves safely without showing UI.
    ed.anchor = 0;
    ed.caret = chosen_word.len;
    s.frame();
    const lt = services_mac.lookupTarget(s).?;
    try testing.expectEqualStrings(chosen_word, lt.text);

    // Slice 2: NSServicesMenuRequestor using an isolated unique pasteboard.
    const pb_type = objc.nsString("public.utf8-plain-text");
    try testing.expect(objc.msg(?objc.Object, s.nsview, "validRequestorForSendType:returnType:", .{ pb_type, pb_type }) != null);
    const pb = objc.msg(objc.Object, objc.class("NSPasteboard"), "pasteboardWithUniqueName", .{});
    defer objc.msg(void, pb, "releaseGlobally", .{});
    const type_arr = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{pb_type});
    try testing.expect(objc.msg(objc.BOOL, s.nsview, "writeSelectionToPasteboard:types:", .{ pb, type_arr }));
    try testing.expectEqualStrings(chosen_word, objc.fromNSString(objc.msg(?objc.Object, pb, "stringForType:", .{pb_type})));

    _ = objc.msg(objc.NSInteger, pb, "clearContents", .{});
    _ = objc.msg(objc.NSInteger, pb, "declareTypes:owner:", .{ type_arr, @as(?objc.Object, null) });
    _ = objc.msg(objc.BOOL, pb, "setString:forType:", .{ objc.nsString("A"), pb_type });
    try testing.expect(objc.msg(objc.BOOL, s.nsview, "readSelectionFromPasteboard:", .{pb}));
    try testing.expectEqualStrings("A fox", ed.buf.items);

    // Switch to password field: menu omits Look Up & suggestions, Services refuses requestor/read/write.
    ed.use_password_field = true;
    ed.pw_buf.focus();
    ed.pw_buf.want_selection = .{ 0, 4 };
    s.frame();
    const pw_menu = services_mac.buildMenu(s, "en");
    defer objc.release(pw_menu);
    const pw_items = objc.msg(objc.NSInteger, pw_menu, "numberOfItems", .{});
    for (0..@as(usize, @intCast(pw_items))) |i| {
        const item = objc.msg(objc.Object, pw_menu, "itemAtIndex:", .{@as(objc.NSInteger, @intCast(i))});
        const title = objc.fromNSString(objc.msg(?objc.Object, item, "title", .{}));
        try testing.expect(!std.mem.startsWith(u8, title, "Look Up "));
    }
    try testing.expect(objc.msg(?objc.Object, s.nsview, "validRequestorForSendType:returnType:", .{ pb_type, @as(?objc.Object, null) }) == null);
    try testing.expect(objc.msg(?objc.Object, s.nsview, "validRequestorForSendType:returnType:", .{ @as(?objc.Object, null), pb_type }) == null);
    try testing.expect(!objc.msg(objc.BOOL, s.nsview, "writeSelectionToPasteboard:types:", .{ pb, type_arr }));
    try testing.expect(!objc.msg(objc.BOOL, s.nsview, "readSelectionFromPasteboard:", .{pb}));
}

test "macOS Slice 3: NSWritingToolsCoordinator attaches, switches on password focus, and validates delegate edits" {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (objc.classOpt("NSWritingToolsCoordinator") == null) return error.SkipZigTest;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const app = try hiddenApp(&arena, &env);
    defer app.destroy();

    var ed: Editor = .{};
    defer ed.deinit();
    try ed.buf.appendSlice(testing.allocator, "draft note");
    ed.pw_buf.set("secret");

    const win = try app.newWindow(.{
        .title = "WritingToolsTest",
        .width = 400,
        .height = 240,
        .visible = false,
        .content = .{ .view = .init(&ed, Editor.view) },
    });
    const s = win.surface.?;
    s.frame();

    const coord = s.text_services.wt.coordinator orelse return error.MissingCoordinator;
    const del = s.text_services.wt.delegate orelse return error.MissingDelegate;
    try testing.expectEqual(@as(objc.NSInteger, 0), objc.msg(objc.NSInteger, coord, "preferredBehavior", .{}));

    const CtxCap = struct {
        ctx_obj: ?objc.Object = null,
        count: usize = 0,
        fn cb(cap: *@This(), arr_opt: ?objc.Object) void {
            const arr = arr_opt orelse return;
            cap.count = objc.msg(objc.NSUInteger, arr, "count", .{});
            if (cap.count > 0) {
                cap.ctx_obj = objc.retain(objc.msg(objc.Object, arr, "objectAtIndex:", .{@as(objc.NSUInteger, 0)}));
            }
        }
    };
    const CtxBlock = objc.Block(CtxCap, &.{?objc.Object});
    var ctx_cap: CtxCap = .{};
    defer if (ctx_cap.ctx_obj) |o| objc.release(o);
    var ctx_blk = CtxBlock.init(&ctx_cap, CtxCap.cb);
    objc.msg(void, del, "writingToolsCoordinator:requestsContextsForScope:completion:", .{
        coord,
        @as(objc.NSInteger, 1),
        @as(*anyopaque, @ptrCast(&ctx_blk)),
    });
    try testing.expectEqual(@as(usize, 1), ctx_cap.count);
    const wt_ctx = ctx_cap.ctx_obj orelse return error.MissingWTContext;

    const RepCap = struct {
        accepted: bool = false,
        fn cb(cap: *@This(), res: ?objc.Object) void {
            cap.accepted = res != null;
        }
    };
    const RepBlock = objc.Block(RepCap, &.{?objc.Object});
    const proposed = objc.msg(objc.Object, objc.msg(objc.Object, objc.class("NSAttributedString"), "alloc", .{}), "initWithString:", .{objc.nsString("polished note")});
    defer objc.release(proposed);

    var rep_cap: RepCap = .{};
    var rep_blk = RepBlock.init(&rep_cap, RepCap.cb);
    objc.msg(void, del, "writingToolsCoordinator:replaceRange:inContext:proposedText:reason:animationParameters:completion:", .{
        coord,
        NSRange{ .location = 0, .length = 10 },
        wt_ctx,
        proposed,
        @as(objc.NSInteger, 1),
        @as(?objc.Object, null),
        @as(*anyopaque, @ptrCast(&rep_blk)),
    });
    try testing.expect(rep_cap.accepted);
    try testing.expectEqualStrings("polished note", ed.buf.items);

    // Mutate document externally: stale context replacement must be rejected.
    ed.revision += 1;
    s.frame();
    var stale_cap: RepCap = .{};
    var stale_blk = RepBlock.init(&stale_cap, RepCap.cb);
    objc.msg(void, del, "writingToolsCoordinator:replaceRange:inContext:proposedText:reason:animationParameters:completion:", .{
        coord,
        NSRange{ .location = 0, .length = 8 },
        wt_ctx,
        proposed,
        @as(objc.NSInteger, 1),
        @as(?objc.Object, null),
        @as(*anyopaque, @ptrCast(&stale_blk)),
    });
    try testing.expect(!stale_cap.accepted);

    // Switch focus to password field -> preferredBehavior becomes .none (-1) & context request returns 0 items.
    ed.use_password_field = true;
    ed.pw_buf.focus();
    s.frame();
    try testing.expectEqual(@as(objc.NSInteger, -1), objc.msg(objc.NSInteger, coord, "preferredBehavior", .{}));

    var pw_cap: CtxCap = .{};
    var pw_blk = CtxBlock.init(&pw_cap, CtxCap.cb);
    objc.msg(void, del, "writingToolsCoordinator:requestsContextsForScope:completion:", .{
        coord,
        @as(objc.NSInteger, 1),
        @as(*anyopaque, @ptrCast(&pw_blk)),
    });
    try testing.expectEqual(@as(usize, 0), pw_cap.count);
}

test "macOS spelling: every misspelled word of a field that asks, after an emoji too, checked once for each text" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const app = try hiddenApp(&arena, &env);
    defer app.destroy();

    const Field = struct {
        buf: ui.TextBuffer = .{},
        spelling: bool = false,
        fn view(f: *@This(), c: *ui.Context) void {
            _ = ui.textField(c, &f.buf, .{ .spelling = f.spelling });
        }
    };
    var field: Field = .{};
    defer field.buf.deinit();
    const text = "teh 👋 fox speling";
    field.buf.set(text);
    field.buf.focus();
    const win = try app.newWindow(.{ .title = "SpellingTest", .width = 400, .height = 100, .visible = false, .content = .{ .view = .init(&field, Field.view) } });
    const s = win.surface.?;
    s.frame();

    // Not asked: not checked.
    try testing.expect(!s.ctx.spellings.set);
    try testing.expectEqual(@as(usize, 0), s.ctx.focused_text.?.misspellings.len);

    var found: [4]ts.ByteRange = undefined;
    const n = services_mac.misspelled(s, s.ctx.focused_text.?, "en", &found);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("teh", text[found[0].start..found[0].end]);
    try testing.expectEqualStrings("speling", text[found[1].start..found[1].end]);

    // Asked: checked after the frame, in the person's own language.
    field.spelling = true;
    s.frame();
    try testing.expect(s.ctx.spellings.has(s.ctx.focused_text.?.id, text));
    const count = s.ctx.spellings.count;
    if (count > 0) try testing.expectEqual(@as(?f32, 0), s.ctx.frame_in);
    s.frame();
    try testing.expectEqual(count, s.ctx.focused_text.?.misspellings.len);
}
