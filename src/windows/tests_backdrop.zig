//! What a backdrop becomes on a given Windows build. The DWM calls themselves
//! need a real window and are checked by running the gallery; these check the
//! decisions around them.
const std = @import("std");
const testing = std.testing;
const backdrop = @import("backdrop.zig");
const types = @import("../window_types.zig");

test "Backdrop: each material has the value Windows' DWMWA_SYSTEMBACKDROP_TYPE gives it" {
    try testing.expectEqual(@as(?u32, null), types.Backdrop.none.dwmSystemBackdropType());
    try testing.expectEqual(@as(?u32, 2), types.Backdrop.mica.dwmSystemBackdropType());
    try testing.expectEqual(@as(?u32, 3), types.Backdrop.acrylic.dwmSystemBackdropType());
    // Tabbed is Mica Alt's other name, and the same attribute value.
    try testing.expectEqual(@as(?u32, 4), types.Backdrop.mica_alt.dwmSystemBackdropType());
    try testing.expectEqual(@as(?u32, 4), types.Backdrop.tabbed.dwmSystemBackdropType());
    try testing.expectEqual(types.Backdrop.mica_alt.dwmSystemBackdropType(), types.Backdrop.tabbed.dwmSystemBackdropType());
}

test "Backdrop: only a material is one" {
    try testing.expect(!types.Backdrop.none.isMaterial());
    for ([_]types.Backdrop{ .mica, .acrylic, .mica_alt, .tabbed }) |b| try testing.expect(b.isMaterial());
}

test "effective: what a build can draw, and what it falls back to" {
    // The decisions, as `effective` makes them for a build number, without
    // asking this machine's (the helper is the same switch `supported` uses).
    const Case = struct { build: u32, want: types.Backdrop, got: types.Backdrop };
    const cases = [_]Case{
        // Windows 10 and earlier: no material at all.
        .{ .build = 19045, .want = .mica, .got = .none },
        .{ .build = 19045, .want = .acrylic, .got = .none },
        // Windows 11 21H2: Mica only; the rest fall back to it.
        .{ .build = 22000, .want = .mica, .got = .mica },
        .{ .build = 22000, .want = .acrylic, .got = .mica },
        .{ .build = 22000, .want = .tabbed, .got = .mica },
        // 22H2 and later: all of them.
        .{ .build = 22621, .want = .mica, .got = .mica },
        .{ .build = 22621, .want = .acrylic, .got = .acrylic },
        .{ .build = 22621, .want = .mica_alt, .got = .mica_alt },
        .{ .build = 26100, .want = .tabbed, .got = .tabbed },
        // Nothing asked for, nothing drawn.
        .{ .build = 26100, .want = .none, .got = .none },
    };
    for (cases) |c| try testing.expectEqual(c.got, backdrop.effectiveAt(c.build, c.want));
}
