const std = @import("std");
const tui = @import("nanoui_tui");
const cli = @import("cli.zig");
const runtime = @import("runtime.zig");
const Model = @import("model.zig").Model;

pub fn main(init: std.process.Init) u8 {
    const argv = init.minimal.args.toSlice(init.arena.allocator()) catch |err| {
        std.debug.print("graff-tui: could not read arguments ({t})\n", .{err});
        return 1;
    };
    const opt = cli.parse(argv[@min(argv.len, 1)..]) catch |err| {
        std.debug.print("graff-tui: {s}; see --help\n", .{cli.diagnostic(err)});
        return 2;
    };
    run(init, opt) catch |err| {
        if (err == error.NotATerminal) {
            std.debug.print("graff-tui: interactive mode requires a terminal; use --demo for a preview\n", .{});
        } else std.debug.print("graff-tui: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, opt: cli.Options) !void {
    if (opt.mode == .interactive) {
        const dir = std.Io.Dir.cwd().openDir(init.io, opt.cwd orelse ".", .{}) catch |err| {
            std.debug.print("graff-tui: could not open workspace directory\n", .{});
            return err;
        };
        defer dir.close(init.io);
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = path[0..try dir.realPath(init.io, &path)];
        if (!std.Io.Dir.path.isAbsolute(cwd) or !std.unicode.utf8ValidateSlice(cwd)) return error.InvalidWorkspacePath;
        if (opt.resume_id) |id| if (!std.unicode.utf8ValidateSlice(id)) return error.InvalidSessionId;
        return runtime.run(init.gpa, init.io, dir, cwd, opt.resume_id);
    }

    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    switch (opt.mode) {
        .help => try stdout.interface.writeAll(cli.usage),
        .version => try stdout.interface.writeAll("graff-tui " ++ cli.version ++ "\n"),
        .demo => try demo(init.gpa, opt.plain, &stdout.interface),
        .interactive => unreachable,
    }
    try stdout.interface.flush();
}

fn demo(a: std.mem.Allocator, plain: bool, out: *std.Io.Writer) !void {
    var model: Model = .init(a, "sample-workspace");
    defer model.deinit();
    try model.demo();
    var frame: tui.Frame = try .init(a, 100, 30);
    defer frame.deinit();
    try model.paint(&frame);
    if (plain) {
        try frame.writePlain(out);
    } else {
        try frame.renderAnsi(null, out);
        try out.writeByte('\n');
    }
}

test {
    _ = cli;
    _ = runtime;
    _ = @import("model.zig");
    _ = @import("photos.zig");
    _ = @import("acp.zig");
}
