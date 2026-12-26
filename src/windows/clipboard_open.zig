//! Opening the clipboard, apart from `clipboard.zig`, whose declarations are
//! the app's `nanoui.clipboard`.
const w = @import("win32.zig");

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// One program at a time has the clipboard open. A clipboard history or a
/// browser looks at each change as it is made, for a moment: waited out, up to
/// a fifth of a second, or a copy would be lost, and what a cut removed with it.
pub fn open(owner: ?w.HWND) bool {
    for (0..20) |attempt| {
        if (attempt > 0) Sleep(10);
        if (w.OpenClipboard(owner) != 0) return true;
    }
    return false;
}
