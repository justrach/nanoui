//! Build one IDWriteTextLayout and keep its UTF-16 to byte mapping.
const std = @import("std");
const dw = @import("dwrite.zig");
const geo = @import("dwrite_geometry.zig");
const types = @import("types.zig");
const System = @import("text_system.zig").TextSystem;
const Style = types.TextStyle;
const Com = dw.Com;
const lang = @import("dwrite_language.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const Range = extern struct { start: u32, length: u32 };

fn family(ts: *System, id: u16, buf: *[256]u16) ![*:0]const u16 {
    const name = ts.backend.truetype.run_fonts.items[id].font.style.name();
    if (name.len == 0) return error.MissingFamily;
    const count = try std.unicode.utf8ToUtf16Le(buf[0..255], name);
    buf[count] = 0;
    return buf[0..count :0].ptr;
}

fn stretch(percent: u16) u32 {
    for ([_]u16{ 56, 68, 81, 93, 106, 118, 137, 175 }, 1..) |limit, i| if (percent <= limit) return @intCast(i);
    return 9;
}

fn set(l: *Com, comptime slot: usize, value: u32) !void {
    if (l.method(slot, *const fn (*Com, u32) callconv(.winapi) i32)(l, value) < 0) return error.TextFormat;
}

fn attributes(l: *Com, comptime slot: usize, value: anytype, range: Range) !void {
    if (l.method(slot, *const fn (*Com, @TypeOf(value), Range) callconv(.winapi) i32)(l, value, range) < 0) return error.TextAttributes;
}

pub fn create(ts: *System, wide: []const u16, s: []const u8, st: Style, spans: []const types.Span, offset: usize, width: ?f32) !*geo.Paragraph {
    const gpa = ts.gpa;
    const bytes = try gpa.alloc(u32, wide.len + 1);
    errdefer gpa.free(bytes);
    var unit: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = @import("utf8.zig").seqLen(s[i]);
        bytes[unit] = @intCast(i);
        unit += 1;
        if (len == 4) {
            bytes[unit] = @intCast(i);
            unit += 1;
        }
        i += len;
    }
    bytes[unit] = @intCast(s.len);
    const f = ts.atlas.native.factory.?;
    const engine = &ts.direct.?;
    var fmt: ?*Com = null;
    const size = st.size * ts.zoom;
    if (f.method(15, *const fn (*Com, [*:0]const u16, ?*Com, u32, u32, u32, f32, [*:0]const u16, *?*Com) callconv(.winapi) i32)(f, if (st.mono) L("Consolas") else L("Segoe UI"), null, st.weightValue(), if (st.italic) 2 else 0, stretch(st.stretch), size, engine.languages.regional(), &fmt) < 0) return error.TextFormat;
    defer fmt.?.release();
    try set(fmt.?, 5, @intFromBool(width == null));
    if (lang.rtl(wide)) {
        try set(fmt.?, 6, 1); // right-to-left reading order
        try set(fmt.?, 3, 1); // keep line coordinates relative to the left
    }
    var layout: ?*Com = null;
    const w = if (width) |v| v + 0.001 else 1e7;
    const len: u32 = @intCast(wide.len);
    // Choose the measuring mode before breaking lines. Subsequent drawing
    // must not substitute the portable engine's grid advances.
    const hr = if (size * ts.scale <= 16 or ts.atlas.native.aliased)
        f.method(19, *const fn (*Com, [*]const u16, u32, *Com, f32, f32, f32, ?*const anyopaque, i32, *?*Com) callconv(.winapi) i32)(f, wide.ptr, len, fmt.?, w, 1e7, ts.scale, null, 0, &layout)
    else
        f.method(18, *const fn (*Com, [*]const u16, u32, *Com, f32, f32, *?*Com) callconv(.winapi) i32)(f, wide.ptr, len, fmt.?, w, 1e7, &layout);
    if (hr < 0) return error.TextLayout;
    const l = layout.?;
    errdefer l.release();
    const p = try gpa.create(geo.Paragraph);
    errdefer gpa.destroy(p);
    p.* = .{ .bytes = bytes, .native = l };
    try applyRuns(ts, p, s, st, spans, offset);
    const full: Range = .{ .start = 0, .length = len };
    if (st.tracking != 0) {
        const iid: dw.Guid = .{ .a = 0x9064d822, .b = 0x80a7, .c = 0x465c, .d = .{ 0xa9, 0x86, 0xdf, 0x65, 0xf7, 0x8b, 0x8f, 0xeb } };
        var ext: ?*Com = null;
        if (l.method(0, *const fn (*Com, *const dw.Guid, *?*Com) callconv(.winapi) i32)(l, &iid, &ext) < 0) return error.TextLayout;
        defer ext.?.release();
        if (ext.?.method(69, *const fn (*Com, f32, f32, f32, Range) callconv(.winapi) i32)(ext.?, 0, st.tracking, 0, full) < 0) return error.Spacing;
    }
    if (st.tabular or !st.ligatures or st.tracking != 0) {
        var typography: ?*Com = null;
        if (f.method(16, *const fn (*Com, *?*Com) callconv(.winapi) i32)(f, &typography) < 0) return error.Typography;
        const ty = typography.?;
        defer ty.release();
        const Feature = extern struct { tag: u32, value: u32 };
        const add = ty.method(3, *const fn (*Com, Feature) callconv(.winapi) i32);
        if (st.tabular and add(ty, .{ .tag = 0x6d756e74, .value = 1 }) < 0) return error.Typography; // tnum
        if (!st.ligatures or st.tracking != 0) for ([_]u32{ 0x6167696c, 0x67696c63 }) |tag| {
            if (add(ty, .{ .tag = tag, .value = 0 }) < 0) return error.Typography; // liga, clig
        };
        try attributes(l, 40, ty, full);
    }
    return p;
}

/// Apply one contiguous style/face range at a time. Never set a family on
/// half a surrogate pair or split a combining sequence to pick its marks.
fn applyRuns(ts: *System, p: *geo.Paragraph, s: []const u8, base: Style, spans: []const types.Span, offset: usize) !void {
    const tt = &ts.backend.truetype;
    const engine = &ts.direct.?;
    const l = p.native;
    var at: usize = 0;
    while (at < s.len) {
        const run = @import("spans.zig").runAt(base, spans, offset, at, s.len);
        const st = run.style;
        const stack = tt.stackOf(ts, st);
        const limit = run.end;
        const primary = ts.font(st).id;
        const fonts = tt.run_fonts.items;
        var first = at;
        while (first < limit) {
            var next = first;
            var face: ?u16 = null;
            var han = false;
            while (next < limit) {
                const len = @import("utf8.zig").seqLen(s[next]);
                const cp = try std.unicode.utf8Decode(s[next..][0..len]);
                const pick = if (stack) |stacks| stacks.pick(fonts, cp) else null;
                const id: ?u16 = if (pick) |chosen| chosen.id else if (stack == null and primary < fonts.len) primary else null;
                if (next != first and (id != face or han != lang.isHan(cp))) break;
                face = id;
                han = lang.isHan(cp);
                next = @import("text_selection.zig").graphemeEnd(s, next);
            }
            const u = p.unit(first);
            const r: Range = .{ .start = u, .length = p.unit(next) - u };
            var weight: u32 = st.weightValue();
            if (face) |id| {
                var buf: [256]u16 = undefined;
                if (try engine.collections.get(ts, id)) |coll| {
                    try attributes(l, 30, coll, r);
                    // The CSS stack already selected this private file.
                    // Request its own weight unless the stack asked for
                    // synthetic bold, which changes the glyph advances.
                    if (fonts[id].embolden == 0) weight = fonts[id].font.style.weight;
                }
                try attributes(l, 31, try family(ts, id, &buf), r);
            }
            if (weight != base.weightValue()) try attributes(l, 32, weight, r);
            if (han) if (engine.languages.preference()) |name| try attributes(l, 41, name, r);
            first = next;
        }
        if (spans.len > 0) {
            const u = p.unit(at);
            const r: Range = .{ .start = u, .length = p.unit(first) - u };
            try attributes(l, 33, @as(u32, if (st.italic) 2 else 0), r);
            try attributes(l, 35, st.size * ts.zoom, r);
        }
        at = first;
    }
}
