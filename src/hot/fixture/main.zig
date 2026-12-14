//! Hot reloading's own test (`zig build test`): a program that links newer
//! versions of its `app` module into itself, from the objects named on its
//! command line, and checks what the new code sees. One version (the last
//! named) it cannot take.
const std = @import("std");
const app = @import("app");
const hot = @import("hot");

const View = *const fn (u32) u32;
const Label = *const fn () []const u8;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;

    try expect(app.view(3) == 9 + 100 + 10_000, "the program's own code");

    var reloader: hot.Reloader = try .init(std.heap.c_allocator);
    try expect(reloader.remap(@intFromPtr(&app.view)) == null, "nothing newer before a load");
    load(&reloader, args[1], .loaded);
    try expect(reloader.diag.fresh == 1, "one variable the program did not have");
    try expect(reloader.diag.whole, "the first load is all of the object");
    const first_load = reloader.diag.atoms;
    const Stable = *const fn (u32) u32;
    const stable: Stable = @ptrFromInt(reloader.remap(@intFromPtr(&app.stable)) orelse return error.NoNewerStable);
    const Both = *const fn () [2][]const u8;
    const both: Both = @ptrFromInt(reloader.remap(@intFromPtr(&app.both)) orelse return error.NoNewerBoth);
    load(&reloader, args[1], .unchanged);

    // New code, new constants, the program's variables: `counter` and the
    // thread's `calls` go on from 1, `added` starts at its own 5.
    const second: View = @ptrFromInt(reloader.remap(@intFromPtr(&app.view)) orelse return error.NoNewerView);
    try expect(second(3) == 27 + 200 + 20_000 + 6_000_000, "the second version");
    try expect(second(3) == 27 + 300 + 30_000 + 7_000_000, "the second version again");
    try expect(app.counter == 3 and app.table[0] == 21, "what it did to the program's variables");
    const label: Label = @ptrFromInt(reloader.remap(@intFromPtr(&app.label)) orelse return error.NoNewerLabel);
    try expect(std.mem.eql(u8, label(), "two"), "a new constant");
    // The first version is still loaded and still right.
    try expect(app.view(3) == 9 + 400 + 40_000, "the program's own code after a load");
    try expect(std.mem.eql(u8, app.label(), "one"), "the program's own constant");

    const Only = *const fn () usize;
    const only: Only = @ptrFromInt(reloader.remap(@intFromPtr(&app.only)) orelse return error.NoNewerOnly);
    const cube = only();
    try expect(cube != 0 and !reloader.orphaned(cube), "the newest's own function is no orphan");

    // An object that needs what the program has not is refused, and says
    // what; its names are still there once the object's bytes are freed.
    // The same file again is not tried a second time.
    if (reloader.load(args[3])) |_| return error.LoadedTheImpossible else |e| try expect(e == error.HotLink, "an object with a symbol from nowhere");
    try expect(std.mem.indexOf(u8, reloader.diag.message(), "hot_fixture_nowhere") != null, "the missing symbol by name");
    try expect(reloader.diag.resized >= 1 and std.mem.indexOf(u8, reloader.diag.firstResized(), "table") != null, "the variable that grew by name");
    load(&reloader, args[3], .unchanged);
    try expect(reloader.generation() == 1 and second(3) == 27 + 500 + 50_000 + 8_000_000, "the code from before goes on");

    // A second load goes on with the variable the first one brought, and is
    // found from either version before it.
    load(&reloader, args[2], .loaded);
    try expect(reloader.diag.fresh == 0, "no variable new to the second load");
    const third: View = @ptrFromInt(reloader.remap(@intFromPtr(second)) orelse return error.NoNewerView);
    try expect(third(3) == 3 + 9_000_000, "the third version");
    try expect(reloader.remap(@intFromPtr(&app.view)) == @intFromPtr(third), "the newest from the program's");
    try expect(reloader.remap(@intFromPtr(third)) == null, "nothing newer than the newest");
    try expect(reloader.orphaned(cube), "a function the second load dropped is an orphan");
    // Only what changed since: what did not stays where the first load put
    // it, and the first load's copy of what did goes on to the new version.
    try expect(!reloader.diag.whole and reloader.diag.atoms < first_load / 4, "the second load is only what changed");
    try expect(reloader.remap(@intFromPtr(&app.stable)) == @intFromPtr(stable) and stable(1) == 2, "an unchanged function is not loaded again");
    const both3: Both = @ptrFromInt(reloader.remap(@intFromPtr(both)) orelse return error.NoNewerBoth);
    try expect(both3()[0].ptr == both()[0].ptr, "an unchanged constant is not loaded again");
    try expect(std.mem.eql(u8, both3()[1], "three") and std.mem.eql(u8, both()[1], "three"), "a changed one is, and an earlier copy runs the new version");
    try expect(reloader.diag.patched >= 2, "earlier copies are sent on");
    try expect(second(3) == 3 + 10_000_000, "an earlier copy of the view runs the newest version");
    try expect(!reloader.orphaned(@intFromPtr(second)) and !reloader.orphaned(@intFromPtr(&app.view)), "one it kept, or the program's own, is not");
    try expect(reloader.generation() == 2, "two loads");
}

fn load(reloader: *hot.Reloader, path: [:0]const u8, want: hot.Reloader.Outcome) void {
    const got = reloader.load(path) catch |e| {
        std.debug.print("hot fixture: {s}: {s}: {s}\n", .{ path, @errorName(e), reloader.diag.message() });
        std.process.exit(1);
    };
    if (got != want) {
        std.debug.print("hot fixture: {s}: {s}, not {s}\n", .{ path, @tagName(got), @tagName(want) });
        std.process.exit(1);
    }
}

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("hot fixture: wrong: {s}\n", .{what});
    return error.Wrong;
}
