//! A terminal-only Markdown subset. Unknown syntax is literal text: there is
//! no HTML, link opening, command expansion, or ANSI interpretation.
const std = @import("std");
const text = @import("editor.zig");

/// A frame-local list of styled, wrapped rows that borrow their input strings.
/// All inputs must already be normalized by editor.appendSafe.
pub fn Layout(comptime Style: type) type {
    return struct {
        const Self = @This();
        pub const Run = struct { x: usize, source: []const u8, style: Style };
        const Row = struct { start: usize, stop: usize };

        a: std.mem.Allocator,
        width: usize,
        rows: std.ArrayList(Row) = .empty,
        runs: std.ArrayList(Run) = .empty,

        pub fn init(a: std.mem.Allocator, width: usize) Self {
            return .{ .a = a, .width = @max(2, width) };
        }

        pub fn row(self: *const Self, n: usize) []const Run {
            const r = self.rows.items[n];
            return self.runs.items[r.start..r.stop];
        }

        pub fn count(self: *const Self) usize {
            return self.rows.items.len;
        }

        pub fn begin(self: *Self, indent: usize, following: usize) Flow {
            const max_indent = self.width - 2;
            const origin = @min(indent, max_indent);
            return .{
                .layout = self,
                .origin = origin,
                .following = @min(following, max_indent),
                .x = origin,
                .first = self.runs.items.len,
            };
        }

        pub fn blank(self: *Self) !void {
            var line = self.begin(0, 0);
            try line.finish();
        }

        pub fn plain(self: *Self, s: []const u8, style: Style, indent: usize) !void {
            var lines = std.mem.splitScalar(u8, s, '\n');
            while (lines.next()) |part| {
                var line = self.begin(indent, indent);
                try line.prose(part, style);
                try line.finish();
            }
        }

        pub fn literal(self: *Self, s: []const u8, style: Style, indent: usize) !void {
            var lines = std.mem.splitScalar(u8, s, '\n');
            while (lines.next()) |part| {
                var line = self.begin(indent, indent);
                try line.raw(part, style);
                try line.finish();
            }
        }

        pub const Flow = struct {
            layout: *Self,
            origin: usize,
            following: usize,
            x: usize,
            first: usize,
            gap: usize = 0,

            pub fn finish(self: *Flow) !void {
                const stop = self.layout.runs.items.len;
                try self.layout.rows.append(self.layout.a, .{ .start = self.first, .stop = stop });
                self.first = stop;
                self.origin = self.following;
                self.x = self.following;
                self.gap = 0;
            }

            fn run(self: *Flow, s: []const u8, style: Style) !void {
                if (s.len == 0) return;
                try self.layout.runs.append(self.layout.a, .{ .x = self.x, .source = s, .style = style });
                self.x += text.columns(s);
            }

            /// Exact spacing for headings/prefixes and code. A wide character
            /// is moved to the next row rather than split across the margin.
            pub fn raw(self: *Flow, s: []const u8, style: Style) !void {
                var left = s;
                while (left.len != 0) {
                    if (self.x + self.gap >= self.layout.width) try self.finish();
                    self.x += self.gap;
                    self.gap = 0;
                    const len = text.fit(left, self.layout.width - self.x);
                    try self.run(left[0..len], style);
                    left = left[len..];
                    if (left.len != 0) try self.finish();
                }
            }

            /// Prefer whole words, with exact clipping for a word wider than a
            /// fresh row. A space at a wrap doesn't indent the following row.
            pub fn prose(self: *Flow, s: []const u8, style: Style) !void {
                var rest = s;
                while (rest.len != 0) {
                    const leading = rest.len - std.mem.trimStart(u8, rest, " ").len;
                    if (leading != 0) {
                        if (self.x != self.origin) self.gap = 1;
                        rest = rest[leading..];
                        continue;
                    }
                    const available = self.layout.width -| (self.x + self.gap);
                    const fit_at = text.fit(rest, available);
                    const boundary = if (fit_at == rest.len or rest[fit_at] == ' ')
                        fit_at
                    else if (std.mem.lastIndexOfScalar(u8, rest[0..fit_at], ' ')) |at|
                        at
                    else
                        0;
                    if (boundary != 0) {
                        const visible = std.mem.trimEnd(u8, rest[0..boundary], " ");
                        self.x += self.gap;
                        self.gap = @intFromBool(visible.len != boundary);
                        try self.run(visible, style);
                        rest = rest[boundary..];
                        if (rest.len != 0) try self.finish();
                    } else if (self.x != self.origin) {
                        try self.finish();
                    } else {
                        // Fresh rows always have room for at least one wide rune.
                        try self.run(rest[0..fit_at], style);
                        rest = rest[fit_at..];
                        if (rest.len != 0) try self.finish();
                    }
                }
            }
        };
    };
}

pub fn format(out: anytype, input: []const u8, base: anytype, indent: usize) !void {
    var lines = std.mem.splitScalar(u8, input, '\n');
    var fence: ?Fence = null;
    while (lines.next()) |source| {
        const content = std.mem.trimStart(u8, source, " ");
        if (fence) |open| {
            if (Fence.read(content)) |close| {
                if (open.marker == close.marker and close.len >= open.len and close.info.len == 0) {
                    fence = null;
                    continue;
                }
            }
            try out.literal(source, .code, indent + 2);
            continue;
        }
        if (Fence.read(content)) |open| {
            fence = open;
            var line = out.begin(indent + 2, indent + 2);
            try line.raw("CODE", .muted);
            if (open.info.len != 0) {
                try line.raw("  ", .muted);
                try line.prose(open.info, .muted);
            }
            try line.finish();
            continue;
        }
        const heading_len = std.mem.indexOfNone(u8, content, "#") orelse content.len;
        if (heading_len > 0 and heading_len <= 6 and heading_len < content.len and content[heading_len] == ' ') {
            var line = out.begin(indent, indent);
            try inlineFormat(&line, std.mem.trim(u8, content[heading_len + 1 ..], " "), .strong);
            try line.finish();
        } else if (listItem(content)) |item| {
            const depth = @min(6, source.len - content.len);
            const x = indent + depth;
            var line = out.begin(x, x + text.columns(item.marker) + 1);
            try line.raw(item.marker, .accent);
            try line.raw(" ", .accent);
            try inlineFormat(&line, item.body, base);
            try line.finish();
        } else {
            var line = out.begin(indent, indent);
            try inlineFormat(&line, content, base);
            try line.finish();
        }
    }
}

const Fence = struct {
    marker: u8,
    len: usize,
    info: []const u8,

    fn read(s: []const u8) ?Fence {
        if (s.len < 3 or (s[0] != '`' and s[0] != '~')) return null;
        var len: usize = 1;
        while (len < s.len and s[len] == s[0]) len += 1;
        if (len < 3) return null;
        const info = std.mem.trim(u8, s[len..], " ");
        if (std.mem.indexOfScalar(u8, info, s[0]) != null) return null;
        return .{ .marker = s[0], .len = len, .info = info };
    }
};

const Item = struct { marker: []const u8, body: []const u8 };

fn listItem(s: []const u8) ?Item {
    if (s.len >= 2 and s[1] == ' ' and (s[0] == '-' or s[0] == '*' or s[0] == '+')) {
        return .{ .marker = "•", .body = s[2..] };
    }
    var i: usize = 0;
    while (i < s.len and i < 9 and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0 or i + 1 >= s.len or (s[i] != '.' and s[i] != ')') or s[i + 1] != ' ') return null;
    return .{ .marker = s[0 .. i + 1], .body = s[i + 2 ..] };
}

fn inlineFormat(line: anytype, s: []const u8, base: anytype) std.mem.Allocator.Error!void {
    var run_start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and isPunctuation(s[i + 1])) {
            try line.prose(s[run_start..i], base);
            try line.prose(s[i + 1 .. i + 2], base);
            i += 2;
            run_start = i;
            continue;
        }
        const delim: usize = switch (s[i]) {
            '`' => countPrefix(s[i..], '`'),
            '*', '_' => if (countPrefix(s[i..], s[i]) == 2) 2 else 0,
            else => 0,
        };
        if (delim != 0 and delim <= 16) {
            const body_start = i + delim;
            if (matching(s, s[i], delim, body_start)) |close| {
                if (close > body_start) {
                    try line.prose(s[run_start..i], base);
                    // Inline code preserves internal spaces. Bold and code are
                    // deliberately nonrecursive, with bounded lookahead.
                    if (s[i] == '`') try line.raw(s[body_start..close], .code) else try line.prose(s[body_start..close], .strong);
                    i = close + delim;
                    run_start = i;
                    continue;
                }
            }
        }
        i += if (s[i] == '`' or s[i] == '*' or s[i] == '_') countPrefix(s[i..], s[i]) else 1;
    }
    try line.prose(s[run_start..], base);
}

fn isPunctuation(b: u8) bool {
    return b >= '!' and b <= '~' and !std.ascii.isAlphanumeric(b);
}

fn countPrefix(s: []const u8, b: u8) usize {
    var i: usize = 0;
    while (i < s.len and s[i] == b) i += 1;
    return i;
}

fn matching(s: []const u8, b: u8, len: usize, from: usize) ?usize {
    // Markers farther away than a short reading line are rendered literally.
    // This also bounds work on pathological runs of unmatched delimiters.
    const max_end = @min(s.len, from + 1024);
    var at = from;
    while (at < max_end) {
        if (s[at] == '\\' and b != '`' and at + 1 < max_end) {
            at += 2;
            continue;
        }
        if (s[at] != b) {
            at += 1;
            continue;
        }
        const count = countPrefix(s[at..], b);
        if (count == len) return at;
        at += count;
    }
    return null;
}

const TestStyle = enum { normal, muted, strong, accent, code };

test "safe Markdown styles the supported subset without interpreting HTML" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Layout(TestStyle).init(arena.allocator(), 60);
    try format(&out, "## Sample\n- **bold** and `a  b`\n```zig\n  <script>\n```\n<plain>", @as(TestStyle, .normal), 0);
    try std.testing.expectEqual(@as(usize, 5), out.count());
    try std.testing.expectEqual(.strong, out.row(0)[0].style);
    try std.testing.expectEqualStrings("•", out.row(1)[0].source);
    try std.testing.expectEqual(.strong, out.row(1)[2].style);
    try std.testing.expectEqual(.code, out.row(1)[out.row(1).len - 1].style);
    try std.testing.expectEqualStrings("a  b", out.row(1)[out.row(1).len - 1].source);
    try std.testing.expectEqualStrings("  <script>", out.row(3)[0].source);
    try std.testing.expectEqualStrings("<plain>", out.row(4)[0].source);
}

test "prose wraps on words and code wraps on cell boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Layout(TestStyle).init(arena.allocator(), 7);
    try out.plain("one two three", .normal, 0);
    try out.literal("界界界界", .code, 0);
    try std.testing.expectEqual(@as(usize, 4), out.count());
    try std.testing.expectEqualStrings("one two", out.row(0)[0].source);
    try std.testing.expectEqualStrings("three", out.row(1)[0].source);
    try std.testing.expectEqualStrings("界界界", out.row(2)[0].source);
    try std.testing.expectEqualStrings("界", out.row(3)[0].source);
}
