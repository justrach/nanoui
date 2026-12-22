//! The app's theme (`res/values/themes.xml`) and its launch colors. From
//! Android 12 a cold launch shows a splash screen on the window's
//! background, which stays until the app's first frame; without colors of
//! the app's, both are the system theme's (near black in dark mode, near
//! white in light).
const std = @import("std");

/// A full-screen theme of the system's, light or dark with it, which
/// AlertDialogs follow too; bars see-through over the app's view. With a
/// launch background, the window and the splash screen are the app's
/// colors; aapt2 puts the splash screen's (an Android 12 attribute) in a
/// v31 variant of the style.
pub fn themeXml(comptime launch_background: bool) []const u8 {
    return
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<resources>
    \\  <style name="NanoUI" parent="@android:style/Theme.DeviceDefault.DayNight">
    \\    <item name="android:windowActionBar">false</item>
    \\    <item name="android:windowNoTitle">true</item>
    \\    <item name="android:windowLayoutInDisplayCutoutMode">shortEdges</item>
    \\    <item name="android:statusBarColor">@android:color/transparent</item>
    \\    <item name="android:navigationBarColor">@android:color/transparent</item>
    \\
    ++ (if (launch_background)
        \\    <item name="android:windowBackground">@color/nanoui_launch_background</item>
        \\    <item name="android:windowSplashScreenBackground">@color/nanoui_launch_background</item>
        \\
    else
        "") ++
        \\  </style>
        \\</resources>
        \\
    ;
}

/// The launch background's color (0xRRGGBB): `res/values/` for light mode,
/// `res/values-night/` for dark.
pub fn launchColorXml(gpa: std.mem.Allocator, rgb: u24) []const u8 {
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<resources>
        \\  <color name="nanoui_launch_background">#{x:0>6}</color>
        \\</resources>
        \\
    , .{rgb}) catch @panic("OOM");
}

fn has(xml: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, xml, part) != null;
}

test "a launch background colors the window and the splash screen" {
    const plain = themeXml(false);
    const colored = themeXml(true);
    try std.testing.expect(!has(plain, "nanoui_launch_background"));
    try std.testing.expect(has(colored, "\"android:windowBackground\">@color/nanoui_launch_background<"));
    try std.testing.expect(has(colored, "\"android:windowSplashScreenBackground\">@color/nanoui_launch_background<"));
    for ([_][]const u8{ plain, colored }) |xml| {
        try std.testing.expect(has(xml, "\"android:windowNoTitle\">true<"));
        try std.testing.expect(has(xml, "</style>\n</resources>\n"));
    }
}

test "launch colors are written as six hex digits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    try std.testing.expect(has(launchColorXml(gpa, 0xfafaf8), "<color name=\"nanoui_launch_background\">#fafaf8</color>"));
    try std.testing.expect(has(launchColorXml(gpa, 0x00000f), ">#00000f<"));
}
