//! The gallery's Typography page: live font rendering, type scale and wrapping,
//! Unicode 17 UAX #29 double-click selection (graphemes, emoji, scripts), and
//! rich spans with live `.ellipsis`, `.middle`, and `.fade` truncation.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const phone = @import("phone.zig");
const page = @import("page.zig");

const samples = [_][2][]const u8{
    .{ "Mixed", "World · 世界 · せかい · 세계 🌏" },
    .{ "Latin", "Office coffee · fi fl ffi · café cafe\u{301}" },
    .{ "CJK", "中文 · 日本語 · 한국어" },
    .{ "RTL", "Hello שלום · مرحبا بالعالم · 123" },
    .{ "Emoji", "👋🏽 👩‍✈️ ✈️ 🌈 🐼 🚀" },
    .{ "Digits", "1111.00   8888.00   12:34:56" },
};

const s_pre = "Build native interfaces with ";
const s_bold = "semibold emphasis";
const s_mid = ", ";
const s_italic = "italic rhythm";
const s_and = ", ";
const s_mono = "ui.richText";
const s_in = " spans, and ";
const s_link = "accented highlights";
const s_end = " inside one shaped paragraph.";
const rich_line = s_pre ++ s_bold ++ s_mid ++ s_italic ++ s_and ++ s_mono ++ s_in ++ s_link ++ s_end;

const generic = [_][]const u8{ "System", "Serif", "Mono" };

const Fonts = struct {
    session: kit.picker.Session = .{},
    arena: ?std.heap.ArenaAllocator = null,
    names: []const []const u8 = &.{},
    matches: []kit.picker.Item = &.{},

    fn deinit(f: *Fonts) void {
        f.session.deinit();
        if (f.arena) |a| a.deinit();
    }

    fn load(f: *Fonts, c: *ui.Context) !void {
        if (f.arena != null) return;
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        errdefer arena.deinit();
        const names = try ui.fontFamilies(c, arena.allocator());
        f.matches = try arena.allocator().alloc(kit.picker.Item, @min(names.len, kit.picker.max_rows));
        f.names = names;
        f.arena = arena;
    }

    pub fn poll(f: *Fonts, revision: u64, query: []const u8) kit.picker.Offer {
        const q = std.mem.trim(u8, query, " \t\n");
        var n: usize = 0;
        for (f.names, 0..) |name, i| {
            if (q.len != 0 and std.ascii.findIgnoreCase(name, q) == null) continue;
            f.matches[n] = .{ .id = i, .label = name };
            n += 1;
            if (n == f.matches.len) break;
        }
        return .{ .revision = revision, .items = f.matches[0..n] };
    }
};

pub const Demo = struct {
    box_width: f32 = 300,
    sample: ui.TextBuffer = .{},
    fonts: Fonts = .{},
    initialized: bool = false,
    // The three quick choices, followed by the installed families.
    family: usize = 0,
    weight: usize = 0,
    size: f32 = 32,
    tracking: f32 = 0,
    italic: bool = false,
    ligatures: bool = true,
    tabular: bool = false,

    pub fn deinit(d: *Demo) void {
        d.sample.deinit();
        d.fonts.deinit();
    }

    fn reset(d: *Demo) void {
        d.* = .{ .box_width = d.box_width, .sample = d.sample, .fonts = d.fonts, .initialized = true };
        d.sample.set(samples[0][1]);
    }

    fn style(d: *const Demo) ui.TextStyle {
        const weights = [_]ui.Weight{ .regular, .medium, .bold };
        return .{
            .size = @round(d.size),
            .weight = weights[d.weight],
            .family = switch (d.family) {
                // GTK can expand system-ui to a concrete desktop font. Keep
                // the generic fallback so fonts.conf can target System alone.
                0 => "system-ui, sans-serif",
                1 => "ui-serif",
                2 => null,
                else => d.fonts.names[d.family - generic.len],
            },
            .mono = d.family == 2,
            .italic = d.italic,
            .tracking = @round(d.tracking * 10) / 10,
            .ligatures = d.ligatures,
            .tabular = d.tabular,
            .wrap = true,
            .leading = 1.15,
        };
    }

    pub fn fontPicker(d: *Demo, c: *ui.Context) void {
        const f = &d.fonts;
        const event = kit.picker.draw(c, &f.session, f, .{
            .id = "font-picker",
            .placeholder = "Search fonts",
            .list_label = "Installed fonts",
            .empty_message = if (f.arena == null) "Could not load fonts" else if (f.names.len == 0) "No system fonts available" else "No matching fonts",
            .max_list_height = @min(280, @max(80, c.size.h - 164)),
            .footer = !phone.compact(c),
        });
        if (event == .activate) d.family = generic.len + @as(usize, @intCast(event.activate));
    }

    fn rendering(d: *Demo, c: *ui.Context) void {
        if (!d.initialized) d.reset();
        const th = c.theme;
        const margin: f32 = if (phone.compact(c)) 24 else page.pad;
        const width = @max(1, @min(640, page.bodySize(c).w - 2 * margin) - 32);
        ui.card(c, .{ .width = .fill, .gap = 14, .max_width = 640 });
        defer ui.end(c);
        {
            const header = ui.div(c).row().wFull().itemsCenter();
            defer header.end();
            ui.text(c, "Font rendering", .{ .weight = .semibold });
            ui.spacer(c);
            if (ui.button(c, "Reset", .{ .variant = .ghost, .size = 13, .focusable = true }).clicked) {
                d.reset();
                c.changed = true;
            }
        }
        {
            const presets = ui.div(c).row().wFull().wrapRows(6).gap(6);
            defer presets.end();
            for (samples) |sample| {
                const selected = std.mem.eql(u8, d.sample.text(), sample[1]);
                if (ui.button(c, sample[0], .{ .variant = if (selected) .primary else .secondary, .size = 12, .focusable = true }).clicked) {
                    d.sample.set(sample[1]);
                    c.changed = true;
                }
            }
        }
        ui.key(c, "font-sample");
        _ = ui.textArea(c, &d.sample, .{
            .placeholder = "Edit the sample text",
            .size = 15,
            .max_lines = 3,
            .submit_on_return = false,
            .bare = false,
        });
        {
            const st = d.style();
            const str = d.sample.text();
            ui.column(c, .{ .width = .fill, .padding = .all(16), .gap = 10, .radius = 9, .background = th.background, .clip = true, .selectable = true });
            defer ui.end(c);
            {
                const row = ui.div(c).row().wFull().itemsCenter().gap(8);
                defer row.end();
                const label = ui.div(c).grow();
                var buf: [256]u8 = undefined;
                const name = c.text.familyName(st, &buf);
                ui.text(c, if (name.len > 0) name else "System font", .{ .size = 12, .weight = .medium, .color = th.muted, .truncate = .ellipsis });
                label.end();
                if (ui.button(c, "Choose font…", .{ .size = 12, .focusable = true }).clicked) {
                    const f = &d.fonts;
                    f.load(c) catch |err| std.log.warn("Could not list fonts: {s}", .{@errorName(err)});
                    f.session.show(c);
                    if (d.family >= generic.len) {
                        f.session.active = d.family - generic.len;
                        f.session.reveal = true;
                    }
                }
            }
            ui.text(c, str, st);
            // Keep explicit line breaks when measuring the unwrapped width.
            var lines = std.mem.splitScalar(u8, str, '\n');
            var glyphs: usize = 0;
            var widest: f32 = 0;
            while (lines.next()) |s| {
                const line = c.text.layout(s, st);
                glyphs += line.glyphs.len;
                widest = @max(widest, line.width);
            }
            const measured = ui.measureText(c, str, st, @max(1, width - 32));
            ui.textf(c, .{ .size = 12, .tabular = true, .wrap = true, .color = th.muted }, "{d} {s}   ·   {d:.1} pt unwrapped   ·   {d} {s}", .{
                glyphs, if (glyphs == 1) "glyph" else "glyphs", widest, measured.lines, if (measured.lines == 1) "line" else "lines",
            });
        }
        {
            const choices = ui.div(c).row().wFull().wrapRows(10).gap(16);
            defer choices.end();
            _ = ui.segmented(c, &generic, &d.family);
            _ = ui.segmented(c, &.{ "Regular", "Medium", "Bold" }, &d.weight);
        }
        {
            const sliders = ui.div(c).row().wFull().wrapRows(10).gap(24);
            defer sliders.end();
            const w = if (width >= 460) (width - 24) / 2 else width;
            adjustment(c, "Size", &d.size, 12, 72, w, c.print("{d:.0} pt", .{d.size}));
            adjustment(c, "Tracking", &d.tracking, -1, 5, w, c.print("{d:.1} pt", .{d.tracking}));
        }
        {
            const features = ui.div(c).row().wFull().wrapRows(10).gap(20);
            defer features.end();
            _ = ui.checkbox(c, "Italic", &d.italic);
            _ = ui.checkbox(c, "Ligatures", &d.ligatures);
            _ = ui.checkbox(c, "Tabular digits", &d.tabular);
        }
    }

    fn adjustment(c: *ui.Context, label: []const u8, value: *f32, min: f32, max: f32, width: f32, shown: []const u8) void {
        const group = ui.div(c).column().w(width).gap(4);
        defer group.end();
        const row = ui.div(c).row().wFull().itemsCenter();
        ui.text(c, label, .{ .size = 13, .weight = .medium });
        ui.spacer(c);
        ui.text(c, shown, .{ .size = 12, .tabular = true, .color = c.theme.muted });
        row.end();
        _ = ui.slider(c, value, .{ .label = label, .min = min, .max = max, .width = .fill });
    }

    pub fn view(d: *Demo, c: *ui.Context) void {
        const th = c.theme;
        page.demoTitle(c, "Typography");
        d.rendering(c);

        ui.card(c, .{ .width = .fill, .gap = 10, .max_width = 640, .selectable = true });
        {
            defer ui.end(c);
            ui.text(c, "Large Title", .{ .size = 30, .weight = .bold });
            ui.text(c, "Title, semibold", .{ .size = 20, .weight = .semibold });
            ui.text(c, "Body text in the system font, at 14 points.", .{});
            ui.text(c, "const mono = \"monospaced, for code\";", .{ .mono = true, .size = 13 });
            ui.text(c, "Unicode: naïve café — 日本語 — Ελληνικά — ✓ ★ →", .{});
            ui.divider(c);
            ui.text(c, "Text wraps to the width its box gets. Resize the window to watch these lines break " ++
                "again. The text engine positions the glyphs and the renderer reuses their images from an atlas " ++
                "at the display's scale.", .{ .wrap = true, .color = th.muted });
        }

        ui.card(c, .{ .width = .fill, .gap = 10, .max_width = 640, .selectable = true });
        {
            defer ui.end(c);
            const hdr = ui.div(c).row().wFull().gap(8).itemsCenter();
            ui.text(c, "Selection · Unicode 17", .{ .weight = .semibold });
            ui.spacer(c);
            kit.kbd(c, "Double-click");
            kit.kbd(c, ui.keys.label("⌘C"));
            hdr.end();
            ui.text(c, "Double-clicking a word or symbol stops at UAX #29 extended grapheme and word boundaries.", .{ .size = 12.5, .wrap = true, .color = th.muted });
            ui.text(c, "Emoji clusters: \u{1f469}\u{200d}\u{1f4bb}  \u{1f680}  \u{1f1ef}\u{1f1f5}  \u{1f44d}\u{1f3fd}  \u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{200d}\u{1f466}", .{});
            ui.text(c, "Scripts & words: naïve café · 日本語の単語 · Ελληνικά · 1️⃣", .{});
            ui.text(c, "Code & numbers: std.mem.eql(a, b) · don't · 1,024.50", .{ .mono = true, .size = 13 });
        }

        ui.card(c, .{ .width = .fill, .gap = 12, .max_width = 640 });
        {
            defer ui.end(c);
            ui.text(c, "Rich spans & truncation", .{ .weight = .semibold });
            const p0: u32 = s_pre.len;
            const p1: u32 = p0 + s_bold.len;
            const p2: u32 = p1 + s_mid.len;
            const p3: u32 = p2 + s_italic.len;
            const p4: u32 = p3 + s_and.len;
            const p5: u32 = p4 + s_mono.len;
            const p6: u32 = p5 + s_in.len;
            const p7: u32 = p6 + s_link.len;
            const spans = c.alloc().dupe(ui.Span, &.{
                .{ .start = p0, .end = p1, .weight = .semibold },
                .{ .start = p2, .end = p3, .italic = true, .color = th.muted },
                .{ .start = p4, .end = p5, .mono = true, .background = th.surface_hover },
                .{ .start = p6, .end = p7, .color = th.accent, .underline = true },
            }) catch &.{};
            ui.richText(c, rich_line, spans, .{ .wrap = true });

            ui.divider(c);
            const max_w: f32 = if (phone.compact(c)) 280 else 520;
            const min_w: f32 = 180;
            d.box_width = std.math.clamp(d.box_width, min_w, max_w);
            {
                const ctrl = ui.div(c).row().wFull().gap(10).itemsCenter();
                defer ctrl.end();
                ui.text(c, "Preview width", .{ .size = 12.5, .color = th.muted });
                _ = ui.slider(c, &d.box_width, .{
                    .label = "Preview width",
                    .min = min_w,
                    .max = max_w,
                    .width = .{ .px = if (phone.compact(c)) 140 else 220 },
                });
                ui.textf(c, .{ .size = 12, .mono = true, .color = th.muted }, "{d:.0} pt", .{d.box_width});
            }

            const sample = "/Users/ada/Projects/nanoui/src/ui/text_selection_breaks_smp.zig";
            const modes = [_]struct { label: []const u8, mode: ui.Truncate }{
                .{ .label = ".ellipsis", .mode = .ellipsis },
                .{ .label = ".middle", .mode = .middle },
                .{ .label = ".fade", .mode = .fade },
            };
            for (modes) |m| {
                ui.key(c, m.label);
                const r = ui.div(c).row().gap(10).itemsCenter();
                defer r.end();
                const tag = ui.div(c).w(66);
                ui.text(c, m.label, .{ .size = 12, .mono = true, .color = th.muted });
                tag.end();
                const box = ui.div(c).row().w(d.box_width).px(10).py(6).rounded(6).bg(th.background).border(th.border).clip();
                defer box.end();
                ui.text(c, sample, .{ .size = 13, .mono = true, .truncate = m.mode });
            }
        }
    }
};

test "Typography searches installed families and keeps the selection on Escape" {
    const testing = std.testing;
    const Gallery = @import("main.zig").Gallery;
    var g: Gallery = .{ .page = @import("catalog.zig").typography, .open = true };
    defer g.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&g, Gallery.view), .{ .width = 1040, .height = 760 });
    defer t.deinit();
    t.settle(1);
    const d = &g.typography;
    const f = &d.fonts;
    try testing.expect(f.arena == null);
    try t.clickText("Choose font…");
    t.settle(1);
    try testing.expect(f.session.open and f.arena != null);
    if (f.names.len == 0) return testing.expect(t.hasText("No system fonts available"));
    for (f.names, 0..) |name, i| {
        try testing.expect(name.len > 0);
        if (i > 0) try testing.expect(std.ascii.orderIgnoreCase(f.names[i - 1], name) == .lt);
    }
    const name = for (f.names) |family| {
        if (std.mem.eql(u8, family, "Noto Sans CJK SC")) break family;
    } else f.names[0];
    t.typeText(name);
    _ = t.shortcut(.{ .key = ui.Shortcut.enter });
    t.settle(1);
    try testing.expect(!f.session.open);
    try testing.expectEqualStrings(name, d.style().family.?);

    t.resize(390, 844);
    t.settle(1);
    try t.clickText("Choose font…");
    t.settle(1);
    t.typeText("no-such-font-57e4");
    try testing.expect(t.hasText("No matching fonts"));
    _ = t.shortcut(.{ .key = ui.Shortcut.escape });
    t.settle(1);
    try testing.expect(g.open and !f.session.open);
    try testing.expectEqualStrings(name, d.style().family.?);
    try t.clickText("System");
    try testing.expectEqualStrings("system-ui, sans-serif", d.style().family.?);
}
