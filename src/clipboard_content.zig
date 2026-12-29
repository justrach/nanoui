//! What `clipboard.write` puts on the clipboard: text, a PNG image and
//! files, in any mix, offered together so that each paste takes the kind
//! it wants (a photo app the image, a file manager the files, a text
//! field the text).
const std = @import("std");
const isAbsoluteUtf8Path = @import("page_file_drag.zig").isAbsoluteUtf8Path;
const png_decode = @import("ui/png_decode.zig");

pub const Content = struct {
    /// UTF-8 text.
    text: ?[]const u8 = null,
    /// A PNG image, with alpha when it has any.
    png: ?[]const u8 = null,
    /// Absolute UTF-8 paths of local files, in order. No cap, unlike a
    /// drag's 64: copying a folder's worth of files is ordinary, and the
    /// lists a write makes grow with the paths the caller already holds.
    files: []const []const u8 = &.{},

    /// Whether there is something to write and every part is well formed:
    /// the text valid UTF-8 with no NUL (some hosts' text types end there),
    /// the image a PNG with a sound header (as
    /// `png_decode.validHeader` reads one), each path absolute and free of
    /// NUL. A write checks this before it clears the clipboard, so content
    /// it refuses leaves what was there.
    pub fn valid(self: Content) bool {
        if (self.text == null and self.png == null and self.files.len == 0) return false;
        if (self.text) |t| if (!std.unicode.utf8ValidateSlice(t) or std.mem.indexOfScalar(u8, t, 0) != null) return false;
        if (self.png) |p| if (!png_decode.validHeader(p)) return false;
        for (self.files) |path| if (!isAbsoluteUtf8Path(path)) return false;
        return true;
    }
};

/// Why `clipboard.write` wrote nothing, or not everything.
pub const WriteError = error{
    /// The content is not `valid`, or (on Windows, which converts it) the
    /// image does not decode: the clipboard is left as it was.
    InvalidContent,
    /// This host does not write a part the content has (pictures and
    /// files on Android): the clipboard is left as it was.
    Unsupported,
    /// The system refused the write. A refusal after the clipboard was
    /// emptied can leave it holding only some parts.
    Refused,
    OutOfMemory,
};

const signature = "\x89PNG\r\n\x1a\n";

/// A 1x1 opaque red PNG.
const sample_png = signature ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90\x77\x53\xde" ++
    "\x00\x00\x00\x0cIDAT\x08\xd7\x63\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\x18\xdd\x8d\xb0" ++
    "\x00\x00\x00\x00IEND\xae\x42\x60\x82";

const absolute = if (@import("builtin").os.tag == .windows) "C:\\tmp\\a b.txt" else "/tmp/a b.txt";

test "Clipboard content needs something to write" {
    try std.testing.expect(!(Content{}).valid());
    try std.testing.expect((Content{ .text = "" }).valid());
    try std.testing.expect((Content{ .png = sample_png }).valid());
    try std.testing.expect((Content{ .files = &.{absolute} }).valid());
}

test "Clipboard content refuses malformed parts" {
    try std.testing.expect(!(Content{ .text = "\xff" }).valid());
    try std.testing.expect(!(Content{ .text = "a\x00b" }).valid());
    try std.testing.expect(!(Content{ .png = "GIF89a" }).valid());
    try std.testing.expect(!(Content{ .png = sample_png[0..12] }).valid());
    try std.testing.expect(!(Content{ .files = &.{"relative/path"} }).valid());
    try std.testing.expect(!(Content{ .files = &.{ absolute, absolute ++ "\x00b" } }).valid());
    // A header whose checksum does not match.
    var corrupt = sample_png.*;
    corrupt[29] ^= 1;
    try std.testing.expect(!(Content{ .png = &corrupt }).valid());
    try std.testing.expect(!(Content{ .text = "ok", .png = "not a png" }).valid());
}
