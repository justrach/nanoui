//! Dialogs' options and answers, the same on every platform.
const std = @import("std");

/// A named group of file name extensions an open or save panel offers
/// ("All Media", "Audio", "Images"): the user picks one, and the panel shows
/// the files it names. Omit the leading dot. On macOS, the open panel
/// also accepts compound suffixes such as "tsv.gz". No extensions means
/// every file.
pub const Filter = struct {
    name: []const u8,
    extensions: []const []const u8 = &.{},
};

pub const OpenOptions = struct {
    title: []const u8 = "",
    /// The button's label ("Open" by default).
    button: []const u8 = "",
    message: []const u8 = "",
    directory: []const u8 = "",
    files: bool = true,
    directories: bool = false,
    multiple: bool = false,
    /// File name extensions allowed, without the leading dot. See `Filter`.
    /// Ignored when `filters` names groups.
    extensions: []const []const u8 = &.{},
    /// Named groups the user picks between (a popup under the panel on
    /// macOS, the file type list on Windows); the first is shown first.
    filters: []const Filter = &.{},
    show_hidden: bool = false,
    /// Android copies the chosen file into the app's cache: the largest
    /// copy, in bytes, a larger file failing with `error.FileTooBig`.
    /// Elsewhere files are opened in place, or copied (iOS) unbounded.
    copy_limit: u64 = 256 << 20,
};

pub const SaveOptions = struct {
    title: []const u8 = "",
    button: []const u8 = "",
    message: []const u8 = "",
    directory: []const u8 = "",
    /// The file name the panel starts with.
    name: []const u8 = "",
    extensions: []const []const u8 = &.{},
    /// As `OpenOptions.filters`.
    filters: []const Filter = &.{},
    show_hidden: bool = false,
    create_directories: bool = true,
};

pub const MessageKind = enum { info, warning, critical };

pub const MessageOptions = struct {
    title: []const u8,
    detail: []const u8 = "",
    kind: MessageKind = .info,
    /// Button labels, the first the default; "OK" when empty.
    buttons: []const []const u8 = &.{},
    /// A checkbox under the detail ("Don't ask again"), off when empty.
    checkbox: []const u8 = "",
};

pub const MessageResult = struct {
    /// The index of the button pressed.
    button: usize,
    checked: bool = false,
};

pub const OpenResult = union(enum) {
    paths: []const []const u8,
    cancelled,
};

pub const SaveResult = union(enum) {
    path: []const u8,
    cancelled,
};

pub const PromptOptions = struct {
    title: []const u8,
    detail: []const u8 = "",
    placeholder: []const u8 = "",
    initial: []const u8 = "",
    ok: []const u8 = "OK",
    cancel: []const u8 = "Cancel",
    /// Masks entry, hides text from accessibility values, ignores `initial`,
    /// and zeros temporary secret storage after callback delivery.
    secure: bool = false,
};

pub const PromptResult = union(enum) {
    submitted: []const u8,
    cancelled,
};

/// A message sheet's answer: the button pressed and the checkbox, or
/// cancelled when its window closed or the sheet was taken down
/// (`cancelForWindow`) before a button was pressed.
pub const MessageSheetResult = union(enum) {
    answered: MessageResult,
    cancelled,
};

pub const OpenCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque, OpenResult) void,
};

pub const SaveCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque, SaveResult) void,
};

pub const PromptCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque, PromptResult) void,
};

pub const MessageCallback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (?*anyopaque, MessageSheetResult) void,
};

pub fn freePaths(gpa: std.mem.Allocator, paths: []const []u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

/// The groups a panel offers: `filters`, else the plain `extensions` as one
/// unnamed group (none when both are empty).
pub fn groups(filters: []const Filter, extensions: []const []const u8, one: *[1]Filter) []const Filter {
    if (filters.len > 0) return filters;
    if (extensions.len == 0) return &.{};
    one[0] = .{ .name = "", .extensions = extensions };
    return one;
}

/// The groups as `OPENFILENAMEW.lpstrFilter` wants them: each name, then its
/// patterns (`*.mov;*.mp4`, `*.*` for a group without extensions), each
/// NUL-terminated, the list ended by a second NUL. A group without a name is
/// named by its patterns. Null when they do not fit in `buf`.
pub fn windowsFilter(buf: []u16, list: []const Filter) ?[]u16 {
    var n: usize = 0;
    for (list) |f| {
        if (f.name.len > 0) {
            if (!put(buf, &n, f.name)) return null;
        } else if (!patterns(buf, &n, f.extensions)) return null;
        if (!nul(buf, &n) or !patterns(buf, &n, f.extensions) or !nul(buf, &n)) return null;
    }
    if (!nul(buf, &n)) return null;
    return buf[0..n];
}

fn put(b: []u16, at: *usize, s: []const u8) bool {
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        var pair: [2]u16 = undefined;
        var len: usize = 1;
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            pair = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3ff)) };
            len = 2;
        } else pair[0] = @intCast(cp);
        // One unit is always left for the NUL that follows.
        if (at.* + len >= b.len) return false;
        @memcpy(b[at.*..][0..len], pair[0..len]);
        at.* += len;
    }
    return true;
}

fn patterns(b: []u16, at: *usize, exts: []const []const u8) bool {
    if (exts.len == 0) return put(b, at, "*.*");
    for (exts, 0..) |e, i| {
        if (i > 0 and !put(b, at, ";")) return false;
        if (!put(b, at, "*.") or !put(b, at, e)) return false;
    }
    return true;
}

fn nul(b: []u16, at: *usize) bool {
    if (at.* >= b.len) return false;
    b[at.*] = 0;
    at.* += 1;
    return true;
}

/// True when `filename` ends with `.<ext>` (ASCII case-insensitive), supporting
/// single extensions (`jpg`) and compound suffixes (`tsv.gz`, `tar.gz`).
pub fn matchesExtension(filename: []const u8, ext: []const u8) bool {
    if (ext.len == 0 or filename.len <= ext.len + 1) return false;
    const dot = filename.len - ext.len - 1;
    if (filename[dot] != '.') return false;
    return std.ascii.eqlIgnoreCase(filename[dot + 1 ..], ext);
}

/// True when `filter` has no extensions (All Files) or any extension matches `filename`.
pub fn matchesFilter(filename: []const u8, filter: Filter) bool {
    if (filter.extensions.len == 0) return true;
    for (filter.extensions) |ext| if (matchesExtension(filename, ext)) return true;
    return false;
}

/// Formats `ext` into a case-insensitive GTK glob pattern (`*.[tT][sS][vV].[gG][zZ]`),
/// NUL-terminated. Returns null when `ext` is empty or `buf` is too small.
pub fn gtkCaseInsensitivePattern(buf: []u8, ext: []const u8) ?[:0]const u8 {
    if (ext.len == 0 or buf.len < 3) return null;
    buf[0] = '*';
    buf[1] = '.';
    var n: usize = 2;
    for (ext) |ch| {
        if (std.ascii.isAscii(ch) and std.ascii.isAlphabetic(ch)) {
            if (n + 4 >= buf.len) return null;
            buf[n] = '[';
            buf[n + 1] = std.ascii.toLower(ch);
            buf[n + 2] = std.ascii.toUpper(ch);
            buf[n + 3] = ']';
            n += 4;
        } else {
            if (n + 1 >= buf.len) return null;
            buf[n] = ch;
            n += 1;
        }
    }
    buf[n] = 0;
    return buf[0..n :0];
}

test "groups: named filters, else the extensions as one group" {
    var one: [1]Filter = undefined;
    const named = [_]Filter{ .{ .name = "Audio", .extensions = &.{"wav"} }, .{ .name = "All" } };
    try std.testing.expectEqual(@as(usize, 2), groups(&named, &.{"png"}, &one).len);
    const plain = groups(&.{}, &.{ "png", "jpg" }, &one);
    try std.testing.expectEqual(@as(usize, 1), plain.len);
    try std.testing.expectEqualStrings("jpg", plain[0].extensions[1]);
    try std.testing.expectEqual(@as(usize, 0), groups(&.{}, &.{}, &one).len);
}

test "windowsFilter: names, patterns and the double NUL" {
    var buf: [128]u16 = undefined;
    const list = [_]Filter{ .{ .name = "All Media", .extensions = &.{ "mov", "mp4" } }, .{ .name = "Everything" }, .{ .name = "", .extensions = &.{"wav"} } };
    const got = windowsFilter(&buf, &list).?;
    const want = std.unicode.utf8ToUtf16LeStringLiteral("All Media\x00*.mov;*.mp4\x00Everything\x00*.*\x00*.wav\x00*.wav\x00\x00");
    try std.testing.expectEqualSlices(u16, want, got);
    var small: [8]u16 = undefined;
    try std.testing.expect(windowsFilter(&small, &list) == null);

    var comp: [128]u16 = undefined;
    const comp_list = [_]Filter{.{ .name = "Compressed", .extensions = &.{ "tsv.gz", "tar.gz" } }};
    const comp_got = windowsFilter(&comp, &comp_list).?;
    const comp_want = std.unicode.utf8ToUtf16LeStringLiteral("Compressed\x00*.tsv.gz;*.tar.gz\x00\x00");
    try std.testing.expectEqualSlices(u16, comp_want, comp_got);
}

test "compound-extension filter matching and GTK case-insensitive patterns" {
    const datasets: Filter = .{ .name = "Compressed datasets", .extensions = &.{ "tsv.gz", "jpg" } };
    try std.testing.expect(matchesExtension("sample.tsv.gz", "tsv.gz"));
    try std.testing.expect(matchesExtension("DATA.TSV.GZ", "tsv.gz"));
    try std.testing.expect(!matchesExtension("notes.txt.gz", "tsv.gz"));
    try std.testing.expect(!matchesExtension("sample-tsv.gz", "tsv.gz"));
    try std.testing.expect(!matchesExtension("sample.tsv.gz.txt", "tsv.gz"));
    try std.testing.expect(!matchesExtension(".tsv.gz", "tsv.gz"));

    try std.testing.expect(matchesFilter("sample.tsv.gz", datasets));
    try std.testing.expect(matchesFilter("photo.JPG", datasets));
    try std.testing.expect(!matchesFilter("notes.txt.gz", datasets));
    try std.testing.expect(matchesFilter("anything.bin", .{ .name = "All Files" }));

    var gbuf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("*.[tT][sS][vV].[gG][zZ]", gtkCaseInsensitivePattern(&gbuf, "tsv.gz").?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), gtkCaseInsensitivePattern(&gbuf, ""));
    var tiny: [6]u8 = undefined;
    try std.testing.expectEqual(@as(?[:0]const u8, null), gtkCaseInsensitivePattern(&tiny, "tsv.gz"));
}
