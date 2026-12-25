//! A font per text: family lists, faces from bytes with their weights and ranges,
//! weights by number, and text in fonts that aren't installed. The fonts are made
//! here, so where a text lands says which of them drew it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const ui = @import("ui.zig");
const text_mod = @import("text.zig");
const testfont = @import("tt/testfont.zig");
const wrap = @import("tt/testfont_wrap.zig");
const registry = @import("font_registry.zig");

const Blank = struct {
    fn view(_: *Blank, _: *ui.Context) void {}
};

fn tester(s: *Blank) !ui.Tester {
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(s, Blank.view), .{});
    return t;
}

fn add(family: []const u8, advance: u16, o: ui.FontFaceOptions) !void {
    const gpa = testing.allocator;
    var opts = o;
    const bytes = try testfont.build(gpa, .{ .family = "Made Here", .advance = advance, .ranges = &.{ .{ 0x20, 0x7e }, .{ 0x410, 0x44f } } });
    defer gpa.free(bytes);
    opts.family = family;
    opts.bytes = bytes;
    try ui.registerFontFace(gpa, opts);
}

test "CJK glyphs keep their weight when the same text is shaped repeatedly" {
    const fontdb = @import("tt/fontdb.zig");
    const gpa = testing.allocator;
    const bold_bytes = try testfont.build(gpa, .{
        .family = "Noto Sans CJK SC",
        .weight = 700,
        .ranges = &.{.{ 0x4f60, 0x4f60 }},
    });
    defer gpa.free(bold_bytes);
    const light_bytes = try testfont.build(gpa, .{
        .family = "Noto Sans CJK SC",
        .weight = 300,
        .ranges = &.{.{ 0x4f60, 0x4f60 }},
    });
    defer gpa.free(light_bytes);

    var db = fontdb.Db.init(gpa, testing.io);
    defer db.deinit();
    db.scanned = true;
    db.bundled = registry.registered().len;
    db.addMemory(bold_bytes);
    db.addMemory(light_bytes);

    const bold = db.fallback(0x4f60, 700) orelse return error.MissingFallback;
    try testing.expectEqual(@as(u16, 700), db.faces.items[bold].style.weight);
    try testing.expectEqual(@as(usize, 1), db.found.count());

    const light = db.fallback(0x4f60, 300) orelse return error.MissingFallback;
    try testing.expect(bold != light);
    try testing.expectEqual(@as(u16, 300), db.faces.items[light].style.weight);
    try testing.expectEqual(@as(usize, 2), db.found.count());

    try testing.expectEqual(@as(?u32, bold), db.fallback(0x4f60, 700));
    try testing.expectEqual(@as(usize, 2), db.found.count());
}

test "a text is in the first family of its list that exists" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-a");
    try add("family-a", 500, .{ .family = "" });
    t.text.syncFonts();
    // 20px at half an em each.
    try testing.expectApproxEqAbs(@as(f32, 40), t.text.width("abcd", .{ .size = 20, .family = "family-a" }), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 40), t.text.width("abcd", .{ .size = 20, .family = "No Such Font, FAMILY-A, Another" }), 0.01);
    const fallback = t.text.width("abcd", .{ .size = 20, .family = "No Such Font" });
    const plain = t.text.width("abcd", .{ .size = 20 });
    try testing.expectApproxEqAbs(plain, fallback, 0.01);
    try testing.expect(t.text.hasFamily("family-a"));
    try testing.expect(!t.text.hasFamily("No Such Font"));
    try testing.expect(t.text.hasFamily("system-ui"));
}

test "a null family is the theme's font as it was" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    const style: ui.TextStyle = .{ .size = 14, .weight = .semibold };
    const a = t.text.width("Keep the theme's font", style);
    var with = style;
    with.family = null;
    with.css_weight = 600;
    try testing.expectEqual(a, t.text.width("Keep the theme's font", with));
    try testing.expectEqual(t.text.font(style).ascent, t.text.font(with).ascent);
}

test "Pango serif selects the system serif without overriding named or mono text" {
    if (!@import("text_system.zig").supports_pango) return error.SkipZigTest;
    const family = "test-serif-theme";
    try add(family, 900, .{ .family = "" });
    defer ui.unregisterFontFamilies(family);
    var ts = text_mod.TextSystem.init(testing.allocator, .{ .pango = null });
    defer ts.deinit();
    ts.setFamilies(family, family);

    const sample = "Welcome";
    const serif: ui.TextStyle = .{ .serif = true };
    const named: ui.TextStyle = .{ .family = "ui-serif" };
    const plain = ts.font(.{}).id;
    _ = ts.layout(sample, .{});
    _ = ts.wrap(sample, .{}, 500);
    try testing.expect(plain != ts.font(named).id);
    try testing.expectEqual(ts.font(named).id, ts.font(serif).id);
    try testing.expectEqual(ts.layout(sample, named).glyphs[0].font, ts.layout(sample, serif).glyphs[0].font);
    try testing.expectEqual(ts.wrap(sample, named, 500)[0].width, ts.wrap(sample, serif, 500)[0].width);
    try testing.expectEqual(plain, ts.font(.{ .serif = true, .family = family }).id);
    try testing.expectEqual(plain, ts.font(.{ .serif = true, .mono = true }).id);
}

test "Pango local prefers a face's full name when it is also a family name" {
    if (!@import("text_system.zig").supports_pango) return error.SkipZigTest;
    var ts = text_mod.TextSystem.init(testing.allocator, .{ .pango = null });
    defer ts.deinit();
    const family = "Noto Sans CJK SC";
    if (!ts.hasFamily(family)) return error.SkipZigTest;
    // Both names refer to the same regular face, even when the app uses it for bold.
    const full = "test-local-full";
    const ps = "test-local-ps";
    try registry.registerFace(testing.allocator, .{ .family = full, .local = family, .weight = .{ 700, 700 } });
    defer registry.unregisterFamilies(full);
    try registry.registerFace(testing.allocator, .{ .family = ps, .local = "NotoSansCJKsc-Regular", .weight = .{ 700, 700 } });
    defer registry.unregisterFamilies(ps);
    ts.syncFonts();
    try testing.expect(ts.familyHasChar(full, '界'));
    try testing.expect(ts.familyHasChar(ps, '界'));
    const sample = "Welcome iii WWW";
    const regular = ts.width(sample, .{ .family = ps, .weight = .bold, .size = 20 });
    try testing.expectApproxEqAbs(regular, ts.width(sample, .{ .family = full, .weight = .bold, .size = 20 }), 0.01);
}

test "Pango passes exact font stretch when variations are available" {
    if (!@import("text_system.zig").supports_pango) return error.SkipZigTest;
    const p = @import("../linux/pango.zig");
    var ts = text_mod.TextSystem.init(testing.allocator, .{ .pango = null });
    defer ts.deinit();
    // Check the requested axis even on machines without a variable font.
    const Probe = struct {
        var exact = false;
        fn set(_: p.P, axes: p.Str) callconv(.c) void {
            exact = std.mem.eql(u8, std.mem.span(axes), "wdth=87");
        }
    };
    const original = p.optional.pango_font_description_set_variations;
    defer p.optional.pango_font_description_set_variations = original;
    p.optional.pango_font_description_set_variations = Probe.set;
    _ = ts.layout("Width", .{ .stretch = 87 });
    try testing.expect(Probe.exact);
    p.optional.pango_font_description_set_variations = null;
    try testing.expect(ts.width("Width", .{ .stretch = 88 }) > 0);
}

test "metrics of a family come from the font that draws it" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-m");
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "Metrics", .ascent = 900, .descent = 300, .gap = 100 });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "family-m", .bytes = bytes });
    t.text.syncFonts();
    const f = t.text.font(.{ .size = 10, .family = "family-m" });
    try testing.expectApproxEqAbs(@as(f32, 9), f.ascent, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 3), f.descent, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1), f.leading, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 5), f.zero_width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 4.5), f.x_height, 0.01);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Metrics", t.text.familyName(.{ .size = 10, .family = "family-m" }, &buf));
}

test "a font that gives no family name has an empty one" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-nameless");
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "" });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "family-nameless", .bytes = bytes });
    t.text.syncFonts();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", t.text.familyName(.{ .size = 10, .family = "family-nameless" }, &buf));
}

test "a family name cut to a short buffer keeps whole characters" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-cut");
    const gpa = testing.allocator;
    // One UTF-16 unit a byte: 0xc5 is "\u{00c5}", two bytes in UTF-8.
    const bytes = try testfont.build(gpa, .{ .family = "Font \xc5" });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "family-cut", .bytes = bytes });
    t.text.syncFonts();
    const style: ui.TextStyle = .{ .size = 10, .family = "family-cut" };
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Font \u{00c5}", t.text.familyName(style, &buf));
    // Room for half of the last character: none of it, or no name.
    const cut = t.text.familyName(style, buf[0..6]);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    try testing.expect(std.mem.startsWith(u8, "Font ", cut));
}

test "each character goes to the face of its range, per CSS's unicode-range" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-r");
    try add("family-r", 500, .{ .family = "", .ranges = &.{.{ 0, 0x7f }} });
    try add("family-r", 1000, .{ .family = "", .ranges = &.{.{ 0x400, 0x4ff }} });
    t.text.syncFonts();
    const style: ui.TextStyle = .{ .size = 10, .family = "family-r" };
    // Both faces have both alphabets; the ranges decide.
    try testing.expectApproxEqAbs(@as(f32, 5), t.text.width("a", style), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 10), t.text.width("\u{430}", style), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 25), t.text.width("a\u{430}\u{431}", style), 0.01);
    // A range only some characters are in: the rest falls to the next family.
    defer ui.unregisterFontFamilies("family-q");
    try add("family-q", 2000, .{ .family = "", .ranges = &.{.{ '&', '&' }} });
    t.text.syncFonts();
    const q: ui.TextStyle = .{ .size = 10, .family = "family-q, family-r" };
    try testing.expectApproxEqAbs(@as(f32, 20 + 5), t.text.width("&a", q), 0.01);
    // A line takes its metrics from the first face with a space.
    try testing.expectApproxEqAbs(t.text.font(.{ .size = 10, .family = "family-r" }).ascent, t.text.font(q).ascent, 0.01);
}

test "a family gets its nearest weight, and fonts go away again" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    errdefer ui.unregisterFontFamilies("family-w");
    try add("family-w", 400, .{ .family = "", .weight = .{ 100, 300 } });
    try add("family-w", 700, .{ .family = "", .weight = .{ 400, 400 } });
    try add("family-w", 900, .{ .family = "", .weight = .{ 900, 900 } });
    t.text.syncFonts();
    const at = struct {
        fn f(tt: *ui.Tester, w: u16) f32 {
            return tt.text.width("a", .{ .size = 10, .family = "family-w", .css_weight = w });
        }
    }.f;
    try testing.expectApproxEqAbs(@as(f32, 4), at(&t, 200), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 7), at(&t, 400), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 7), at(&t, 500), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 9), at(&t, 800), 0.01);
    // The enum's names mean the same numbers.
    try testing.expectEqual(@as(u16, 900), ui.Weight.black.css());
    try testing.expectEqual(ui.Weight.light, ui.Weight.of(280));
    try testing.expectApproxEqAbs(@as(f32, 4), t.text.width("a", .{ .size = 10, .family = "family-w", .weight = .thin }), 0.01);
    const with = t.text.width("a", .{ .size = 10, .family = "family-w, Zzz" });
    try testing.expectApproxEqAbs(@as(f32, 7), with, 0.01);
    ui.unregisterFontFamilies("family-w");
    t.text.syncFonts();
    try testing.expect(!t.text.hasFamily("family-w"));
    const plain = t.text.width("a", .{ .size = 10 });
    try testing.expectApproxEqAbs(plain, t.text.width("a", .{ .size = 10, .family = "family-w, Zzz" }), 0.01);
}

test "a font arriving in WOFF and in WOFF2 draws" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-web");
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "Web", .advance = 800 });
    defer gpa.free(bytes);
    const w1 = try wrap.woff(gpa, bytes, true);
    defer gpa.free(w1);
    const w2 = try wrap.woff2(gpa, bytes, true);
    defer gpa.free(w2);
    try ui.registerFontFace(gpa, .{ .family = "family-web-1", .bytes = w1 });
    try ui.registerFontFace(gpa, .{ .family = "family-web-2", .bytes = w2 });
    try ui.registerFontFace(gpa, .{ .family = "family-web-3", .bytes = @embedFile("tt/data/lato-subset.woff2") });
    try testing.expectError(error.NotAFont, ui.registerFontFace(gpa, .{ .family = "family-web-4", .bytes = "not a font" }));
    t.text.syncFonts();
    try testing.expectApproxEqAbs(@as(f32, 16), t.text.width("ab", .{ .size = 10, .family = "family-web-1" }), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 16), t.text.width("ab", .{ .size = 10, .family = "family-web-2" }), 0.01);
    // A real font's glyphs, placed and rasterized.
    const lay = t.text.layout("Hamburg", .{ .size = 20, .family = "family-web-3" });
    try testing.expectEqual(@as(usize, 7), lay.glyphs.len);
    try testing.expect(lay.width > 40 and lay.width < 110);
    var drawn: usize = 0;
    for (lay.glyphs) |g| if (t.text.glyph(g, 0, 0) != null) {
        drawn += 1;
    };
    try testing.expectEqual(@as(usize, 7), drawn);
}

test "an OpenType font with CFF outlines draws" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-otf");
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "OtfTest", .advance = 700, .cff = true });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "family-otf", .bytes = bytes });
    t.text.syncFonts();
    const style: ui.TextStyle = .{ .size = 20, .family = "family-otf" };
    const lay = t.text.layout("ab", style);
    try testing.expectApproxEqAbs(@as(f32, 28), lay.width, 0.01);
    try testing.expect(t.text.glyph(lay.glyphs[0], 0, 0) != null);
}

test "zoom scales a family's text, and rich text carries families" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-z");
    try add("family-z", 500, .{ .family = "" });
    try add("family-zz", 1000, .{ .family = "" });
    t.text.syncFonts();
    const style: ui.TextStyle = .{ .size = 10, .family = "family-z" };
    try testing.expectApproxEqAbs(@as(f32, 10), t.text.width("ab", style), 0.01);
    t.text.setZoom(2);
    try testing.expectApproxEqAbs(@as(f32, 20), t.text.width("ab", style), 0.01);
    t.text.setZoom(1);
    const rich = text_mod.rich;
    const spans = [_]ui.Span{.{ .start = 1, .end = 2, .family = "family-zz" }};
    try testing.expect(rich.styled(&spans));
    try testing.expectApproxEqAbs(@as(f32, 15), rich.layout(t.text, "ab", style, &spans, 0).width, 0.01);
}

test "a font made bold and italic where it has no such face still draws, and its advance stays" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    defer ui.unregisterFontFamilies("family-s");
    try add("family-s", 500, .{ .family = "" });
    t.text.syncFonts();
    const lay = t.text.layout("ab", .{ .size = 20, .family = "family-s", .css_weight = 700, .italic = true });
    try testing.expectEqual(@as(usize, 2), lay.glyphs.len);
    const plain = t.text.glyph(t.text.layout("a", .{ .size = 20, .family = "family-s" }).glyphs[0], 0, 0).?;
    const bold = t.text.glyph(lay.glyphs[0], 0, 0).?;
    try testing.expect(bold.w > plain.w);
    if (!text_mod.portable) try testing.expectApproxEqAbs(@as(f32, 20), lay.width, 0.01);
}

test "an icon font's ligature turns a word into its glyph, and spaced letters don't" {
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    if (text_mod.portable and t.text.backend == .truetype and !@import("dwrite.zig").enabled) return error.SkipZigTest;
    defer ui.unregisterFontFamilies("family-icons");
    const gpa = testing.allocator;
    const bytes = try testfont.build(gpa, .{ .family = "Icons", .ligature = "home", .ligature_advance = 1400 });
    defer gpa.free(bytes);
    try ui.registerFontFace(gpa, .{ .family = "family-icons", .bytes = bytes });
    t.text.syncFonts();
    const style: ui.TextStyle = .{ .size = 10, .family = "family-icons" };
    const icon = t.text.layout("home", style);
    try testing.expectEqual(@as(usize, 1), icon.glyphs.len);
    try testing.expectApproxEqAbs(@as(f32, 14), icon.width, 0.01);
    // Other words stay letters.
    try testing.expectEqual(@as(usize, 4), t.text.layout("hope", style).glyphs.len);
    var plain = style;
    plain.ligatures = false;
    const letters = t.text.layout("home", plain);
    try testing.expectEqual(@as(usize, 4), letters.glyphs.len);
    try testing.expectApproxEqAbs(@as(f32, 20), letters.width, 0.01);
}

test "an installed family and the generic names find fonts on a Mac" {
    if (text_mod.portable or builtin.os.tag != .macos) return error.SkipZigTest;
    var s: Blank = .{};
    var t = try tester(&s);
    defer t.deinit();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Helvetica", t.text.familyName(.{ .size = 16, .family = "helvetica" }, &buf));
    try testing.expectEqualStrings("Times", t.text.familyName(.{ .size = 16, .family = "Nope, Times" }, &buf));
    const regular = t.text.width("Weight matters", .{ .size = 16, .family = "Helvetica" });
    const bold = t.text.width("Weight matters", .{ .size = 16, .family = "Helvetica", .css_weight = 700 });
    try testing.expect(bold > regular);
    // A PostScript name finds its face.
    try testing.expectApproxEqAbs(bold, t.text.width("Weight matters", .{ .size = 16, .family = "Helvetica-Bold" }), 0.01);
    // Tabular digits in a named family.
    const d: ui.TextStyle = .{ .size = 13, .family = "Helvetica Neue", .tabular = true };
    try testing.expectApproxEqAbs(t.text.width("111", d), t.text.width("888", d), 0.01);
    // The fast path and CoreText agree on a family's text.
    const st: ui.TextStyle = .{ .size = 13, .family = "Arial" };
    try testing.expect(t.text.stackOf(st).?.fast);
    const attr = t.text.attributedOf("AVATAR Typography", st);
    defer @import("cf.zig").CFRelease(attr);
    const ln = @import("cf.zig").CTLineCreateWithAttributedString(attr).?;
    defer @import("cf.zig").CFRelease(ln);
    const w: f32 = @floatCast(@import("cf.zig").CTLineGetTypographicBounds(ln, null, null, null));
    try testing.expectApproxEqAbs(w, t.text.width("AVATAR Typography", st), 0.01);
}

test {
    _ = registry;
}

test "wrapped text aligns each line within its assigned width" {
    const Scene = struct {
        text_align: ui.TextAlign = .start,
        fn view(s: *@This(), c: *ui.Context) void {
            ui.text(c, "WWWW\nI", .{ .wrap = true, .text_align = s.text_align });
        }
        fn starts(t: *const ui.Tester) [2]f32 {
            const glyph = @import("gpu.zig").Kind.text;
            var out: [2]f32 = @splat(std.math.inf(f32));
            var first_y: ?f32 = null;
            for (t.instances.items) |i| {
                if (i.kind != glyph) continue;
                if (first_y == null) first_y = i.rect[1];
                const line: usize = if (i.rect[1] > first_y.? + 5) 1 else 0;
                out[line] = @min(out[line], i.rect[0]);
            }
            return out;
        }
    };
    var scene: Scene = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&scene, Scene.view), .{ .width = 125, .height = 80, .scale = 1 });
    defer t.deinit();
    const start = Scene.starts(&t);
    scene.text_align = .center;
    t.frame();
    const center = Scene.starts(&t);
    scene.text_align = .end;
    t.frame();
    const end = Scene.starts(&t);
    for (0..2) |line| {
        try testing.expect(end[line] > center[line] and center[line] > start[line]);
        try testing.expectApproxEqAbs((end[line] - start[line]) / 2, center[line] - start[line], 1.0);
    }
    try testing.expect(end[1] - start[1] > end[0] - start[0]);
}

test "rich ellipsis fits the displayed fonts and moves suffix spans on cached cuts" {
    const narrow = "cut-narrow";
    const wide = "cut-wide";
    try add(narrow, 300, .{ .family = "" });
    defer ui.unregisterFontFamilies(narrow);
    try add(wide, 800, .{ .family = "" });
    defer ui.unregisterFontFamilies(wide);
    var scene: Blank = .{};
    var t = try tester(&scene);
    defer t.deinit();
    const c = &t.ctx;
    const s = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const spans = [_]ui.Span{
        .{ .start = 0, .end = 2, .family = wide },
        .{ .start = s.len - 1, .end = s.len, .family = wide, .underline = true },
    };
    for ([_]ui.Truncate{ .ellipsis, .middle }) |mode| {
        const st: ui.TextStyle = .{ .size = 20, .family = narrow, .truncate = mode };
        const room = t.text.width("aaaaaaaaaaaa…", st) + 0.25;
        for ([_][]const ui.Span{ &.{}, &spans, &spans }) |runs| {
            c.begin();
            const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .spans = runs, .color = c.theme.text } }, null);
            text_mod.fit(c, i, room);
            const line = c.node(i).content.text;
            try testing.expectEqualStrings(s, line.says());
            try testing.expect(std.mem.indexOf(u8, line.str, "…") != null);
            if (runs.len == 0) continue;
            const lay = text_mod.rich.layout(t.text, line.str, st, line.spans, 0);
            try testing.expect(lay.width <= room);
            try testing.expect(line.spans[0].end == 2);
            if (mode == .middle) {
                try testing.expectEqual(2, line.spans.len);
                try testing.expect(line.spans[1].underline);
                try testing.expectEqual(line.str.len - 1, line.spans[1].start);
                try testing.expectEqual(line.str.len, line.spans[1].end);
            }
        }
    }
}

test "rich max_lines measures the last visible row at its paragraph offset" {
    const family = "cut-last-row";
    try add(family, 1000, .{ .family = "" });
    defer ui.unregisterFontFamilies(family);
    var scene: Blank = .{};
    var t = try tester(&scene);
    defer t.deinit();
    const c = &t.ctx;
    const s = "ab\niiiiii\nhidden";
    const spans = [_]ui.Span{.{ .start = 3, .end = 9, .family = family }};
    const st: ui.TextStyle = .{ .size = 20, .wrap = true, .max_lines = 2 };
    const room = t.text.width("iiiiii", .{ .family = family, .size = 20 }) + 0.25;
    const rows = t.text.wrapAttributed(s, st, &spans, room);
    for (0..2) |_| {
        c.begin();
        const i = c.leaf(.{}, .{ .text = .{ .str = s, .style = st, .spans = &spans, .lines = rows[0..2], .color = c.theme.text } }, null);
        text_mod.fitLines(c, i, room);
        const tx = c.node(i).content.text;
        const last = tx.lines[1];
        const lay = text_mod.rich.layout(t.text, tx.str[last.start..last.end], st, tx.spans, last.start);
        try testing.expect(std.mem.endsWith(u8, tx.str, "…"));
        try testing.expect(lay.width <= room);
        try testing.expectApproxEqAbs(lay.width, last.width, 0.01);
    }
}

test "the painted width aligns a rich ellipsized line" {
    const Scene = struct {
        align_end: bool = false,
        fn view(s: *@This(), c: *ui.Context) void {
            ui.richText(c, "Variable width\nThe next line", &.{.{ .start = 0, .end = 14, .mono = true }}, .{
                .wrap = true,
                .max_lines = 1,
                .text_align = if (s.align_end) .end else .start,
            });
        }
        fn left(t: *const ui.Tester) f32 {
            const glyph = @import("gpu.zig").Kind.text;
            var x = std.math.inf(f32);
            for (t.instances.items) |i| if (i.kind == glyph) {
                x = @min(x, i.rect[0]);
            };
            return x;
        }
    };
    var scene: Scene = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&scene, Scene.view), .{ .width = 210, .height = 70, .scale = 1 });
    defer t.deinit();
    const start = Scene.left(&t);
    scene.align_end = true;
    t.frame();
    const n = for (t.ctx.nodes.items) |node| {
        if (node.content == .text) break node;
    } else return error.MissingText;
    const painted = n.content.text;
    const line = painted.lines[0];
    const shaped = text_mod.rich.layout(t.text, painted.str[line.start..line.end], painted.style, painted.spans, line.start);
    try testing.expectApproxEqAbs(n.rect.w - shaped.width, Scene.left(&t) - start, 1.0);
}

test "view font defaults survive a live palette change" {
    var s: Blank = .{};
    var t: ui.Tester = undefined;
    const configured = ui.View.init(&s, Blank.view).withFontDefaults(.{
        .proportional = "default-serif",
        .monospace = "default-mono",
    });
    defer ui.unregisterFontFamilies("default-serif");
    defer ui.unregisterFontFamilies("default-mono");
    defer ui.unregisterFontFamilies("default-override");
    try add("default-serif", 500, .{ .family = "" });
    try add("default-mono", 800, .{ .family = "" });
    try add("default-override", 1000, .{ .family = "" });
    try t.init(testing.allocator, configured, .{ .theme = ui.Theme.light });
    defer t.deinit();

    for ([_]ui.Theme{ ui.Theme.light, ui.Theme.dark_theme }) |theme| {
        t.theme = theme;
        t.frame();
        try testing.expectEqual(theme.dark, t.ctx.theme.dark);
        try testing.expectApproxEqAbs(@as(f32, 10), t.text.width("ab", .{ .size = 10 }), 0.01);
        try testing.expectApproxEqAbs(@as(f32, 16), t.text.width("ab", .{ .size = 10, .mono = true }), 0.01);
        try testing.expectApproxEqAbs(@as(f32, 20), t.text.width("ab", .{ .size = 10, .family = "default-override" }), 0.01);
        try testing.expectApproxEqAbs(@as(f32, 10), t.text.width("ab", .{ .size = 10, .family = "Missing view font fixture" }), 0.01);
        try testing.expect(!t.text.hasFamily("Missing view font fixture"));
    }

    t.theme.font = "default-override";
    t.frame();
    try testing.expectApproxEqAbs(@as(f32, 20), t.text.width("ab", .{ .size = 10 }), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 16), t.text.width("ab", .{ .size = 10, .mono = true }), 0.01);

    t.theme.font = "Missing view font fixture";
    t.frame();
    const fallback = t.text.width("ab", .{ .size = 10 });
    const system = t.text.width("ab", .{ .size = 10, .system_font = true });
    try testing.expectApproxEqAbs(system, fallback, 0.01);
}
