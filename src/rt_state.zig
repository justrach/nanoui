//! State a macOS app and the runtime library (`rt.zig`) must have in
//! common. The app is compiled with nanoui's code, and `libnanoui-rt.a`,
//! which makes its windows, with the same code again: a global is then two
//! variables, and what one copy writes the other never sees. An app's
//! `Window.redrawFromAnyThread` looked for the window in its own copy's
//! list, which was always empty. Anything one copy may write and the other
//! read goes through `Shared`; caches, which may differ, needn't.
//!
//! Tests are one copy and can't tell: `tools/fixtures/runtime_state.zig` is
//! linked as an app is, and `zig build test` runs it on a Mac.
const rt = @import("rt.zig");

/// The one `T` called `name`, `init` until something changes it: the
/// runtime library's where there is one, and this copy's own elsewhere.
/// `T` holds nothing that differs between the copies: no functions' own
/// statics, and memory only from an allocator kept with it, or from libc.
pub fn Shared(comptime T: type, comptime name: []const u8, comptime init: T) type {
    return struct {
        const symbol = "nanoui_rt_state_" ++ name;

        var value: T = init;

        fn address() callconv(.c) *anyopaque {
            return &value;
        }

        comptime {
            if (rt.desktop and @import("build_options").in_rt) @export(&address, .{ .name = symbol });
        }

        pub fn get() *T {
            if (comptime !rt.enabled) return &value;
            const runtimes = @extern(*const fn () callconv(.c) *anyopaque, .{ .name = symbol });
            return @ptrCast(@alignCast(runtimes()));
        }
    };
}
