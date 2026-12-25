//! DirectWrite otherwise uses the regional format for fallback, even
//! when the reader has listed another language for Han characters.
const std = @import("std");
const win = @import("../windows/win32.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

extern "kernel32" fn GetUserDefaultLocaleName([*]u16, i32) callconv(.winapi) i32;
extern "kernel32" fn GetUserPreferredUILanguages(u32, *u32, [*]u16, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetStringTypeW(u32, [*]const u16, i32, [*]u16) callconv(.winapi) i32;

pub fn isHan(cp: u21) bool {
    return switch (cp) {
        0x2e80...0x2fff, 0x3000...0x303f, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0xff00...0xffef, 0x20000...0x2fa1f, 0x30000...0x3347f => true,
        else => false,
    };
}

pub fn rtl(wide: []const u16) bool {
    var kinds: [128]u16 = undefined;
    var at: usize = 0;
    while (at < wide.len) {
        const n = @min(wide.len - at, kinds.len);
        // CT_CTYPE2, first strongly directional character.
        if (GetStringTypeW(2, wide[at..].ptr, @intCast(n), &kinds) == 0) break;
        for (kinds[0..n]) |kind| switch (kind) {
            1 => return false,
            2 => return true,
            else => {},
        };
        at += n;
    }
    return false;
}

const Name = [85]u16;
pub const Languages = struct {
    locale: Name = @splat(0),
    han: Name = @splat(0),
    checked: bool = false,

    pub fn regional(self: *Languages) [*:0]const u16 {
        if (self.locale[0] == 0 and GetUserDefaultLocaleName(&self.locale, self.locale.len) <= 0) return L("en-US");
        return @ptrCast(&self.locale);
    }

    pub fn preference(self: *Languages) ?[*:0]const u16 {
        if (!self.checked) {
            self.checked = true;
            self.lookup();
        }
        return if (self.han[0] != 0) @ptrCast(&self.han) else null;
    }

    fn lookup(self: *Languages) void {
        if (self.take(&self.locale)) return;
        var buf: [4096]u16 = undefined;
        var count: u32 = 0;
        var units: u32 = buf.len;
        if (GetUserPreferredUILanguages(8, &count, &buf, &units) != 0 and self.take(buf[0..units])) return;
        var bytes: u32 = @sizeOf(@TypeOf(buf));
        if (win.RegGetValueW(win.HKEY_CURRENT_USER, L("Control Panel\\International\\User Profile"), L("Languages"), 0x20, null, &buf, &bytes) == 0)
            _ = self.take(buf[0 .. bytes / 2]);
    }

    /// A locale name or a MULTI_SZ list. Preserve the whole BCP 47 tag.
    pub fn take(self: *Languages, list: []const u16) bool {
        var it = std.mem.tokenizeScalar(u16, list, 0);
        while (it.next()) |name| {
            if (name.len >= self.han.len) continue;
            const base = std.mem.sliceTo(name, '-');
            for ([_][]const u8{ "zh", "ja", "ko", "yue", "cmn", "wuu", "hak", "nan" }) |lang| {
                if (lang.len != base.len) continue;
                for (base, lang) |u, c| {
                    if (u > 127 or std.ascii.toLower(@intCast(u)) != c) break;
                } else {
                    @memcpy(self.han[0..name.len], name);
                    self.han[name.len] = 0;
                    self.checked = true;
                    return true;
                }
            }
        }
        return false;
    }
};
