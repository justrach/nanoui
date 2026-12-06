const std = @import("std");
const nano = @import("nanoui");

pub const std_options: std.Options = nano.std_options;

fn ownedHandler(_: std.posix.SIG) callconv(.c) void {}

fn expectHandler(preserve: bool) !void {
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(.SEGV, null, &current);
    if ((current.handler.handler == &ownedHandler) != preserve) {
        return error.UnexpectedSegfaultHandler;
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const variant = args[args.len - 1];
    const full = std.mem.eql(u8, variant, "full");
    const use_default = std.mem.eql(u8, variant, "default");
    const own: std.posix.Sigaction = .{
        .handler = .{ .handler = &ownedHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.SEGV, &own, &previous);
    defer std.posix.sigaction(.SEGV, &previous, null);
    try expectHandler(true);

    var opts: nano.AppOptions = .{
        .name = "Runtime signal policy",
        .activation = .accessory,
    };
    if (!use_default) opts.runtime_segfault_handler = false;
    const app = if (full) try nano.App.create(init, opts) else try nano.App.create(init.minimal, opts);
    defer app.destroy();
    try expectHandler(!use_default or !std.debug.default_enable_segfault_handler);
}
