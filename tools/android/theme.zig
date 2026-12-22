//! The app's theme (`res/values/themes.xml`) and its launch background.
//! From Android 12 a cold launch shows a splash screen on the window's
//! background, which stays until the app's first frame; without colors of
//! the app's, both are the system theme's (near black in dark mode, near
//! white in light).
const std = @import("std");

/// A full-screen theme of the system's, light or dark with it, which
/// AlertDialogs follow too; bars see-through over the app's view. With a
/// launch background, the window and the splash screen are the app's
/// colors (the splash screen's attribute is Android 12's; older Androids
/// ignore it).
pub fn themeXml(launch_background: bool) []const u8 {
    return if (launch_background) theme_head ++ launch_items ++ theme_tail else theme_head ++ theme_tail;
}

/// The launch background's color (0xrrggbb): `res/values/` for light mode,
/// `res/values-night/` for dark.
pub fn launchBackgroundXml(gpa: std.mem.Allocator, rgb: u24) []const u8 {
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<resources>
        \\  <color name="nanoui_launch_background">#{x:0>6}</color>
        \\</resources>
        \\
    , .{rgb}) catch @panic("OOM");
}

const theme_head =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<resources>
    \\  <style name="NanoUI" parent="@android:style/Theme.DeviceDefault.DayNight">
    \\    <item name="android:windowActionBar">false</item>
    \\    <item name="android:windowNoTitle">true</item>
    \\    <item name="android:windowLayoutInDisplayCutoutMode">shortEdges</item>
    \\    <item name="android:statusBarColor">@android:color/transparent</item>
    \\    <item name="android:navigationBarColor">@android:color/transparent</item>
    \\
;
const launch_items =
    \\    <item name="android:windowBackground">@color/nanoui_launch_background</item>
    \\    <item name="android:windowSplashScreenBackground">@color/nanoui_launch_background</item>
    \\
;
const theme_tail =
    \\  </style>
    \\</resources>
    \\
;

test "a launch background colors the window and the splash screen" {
    const plain = themeXml(false);
    const colored = themeXml(true);
    try std.testing.expect(std.mem.indexOf(u8, plain, "nanoui_launch_background") == null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\"android:windowBackground\">@color/nanoui_launch_background<") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\"android:windowSplashScreenBackground\">@color/nanoui_launch_background<") != null);
    for ([_][]const u8{ plain, colored }) |xml| {
        try std.testing.expect(std.mem.indexOf(u8, xml, "\"android:windowNoTitle\">true<") != null);
        try std.testing.expect(std.mem.endsWith(u8, xml, "  </style>\n</resources>\n"));
    }
}

test "launch background colors are written as six hex digits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expect(std.mem.indexOf(u8, launchBackgroundXml(gpa, 0xfafaf8), "<color name=\"nanoui_launch_background\">#fafaf8</color>") != null);
    try std.testing.expect(std.mem.indexOf(u8, launchBackgroundXml(gpa, 0x00000f), ">#00000f<") != null);
}
