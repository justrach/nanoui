//! Exercises an in-place document picker and a bounded read on iOS.
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

const Probe = struct {
    window: ?*nano.Window = null,
    automatic: bool,
    started: bool = false,
    limit: u64 = 128 << 20,
    calls: usize = 0,
    bytes: u64 = 0,
    checksum: std.hash.Crc32 = .init(),
    observed_picker: bool = false,
    cancelled_on_main: bool = false,
    status: [160]u8 = undefined,
    status_len: usize = 0,

    fn view(self: *Probe, c: *ui.Context) void {
        const panel = ui.div(c).column().p(20).gap(12);
        defer panel.end();
        if (self.status_len != 0) {
            const status = self.status[0..self.status_len];
            const result = ui.div(c).column();
            ui.label(c, status);
            result.end();
            ui.access.describe(c, result.index, .{ .role = .static_text, .label = status });
        }
        if (self.automatic and !self.started) {
            self.started = true;
            nano.App.soon(self, select);
        }
        if (ui.button(c, "Read up to 128 MiB", .{}).clicked) {
            self.limit = 128 << 20;
            nano.App.soon(self, select);
        }
        if (ui.button(c, "Read with a 1 KiB limit", .{}).clicked) {
            self.limit = 1024;
            nano.App.soon(self, select);
        }
    }

    fn select(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const owner = self.window orelse return;
        nano.dialog.readDocumentForWindow(owner, .{
            .max_bytes = self.limit,
            .ctx = self,
            .on_chunk = chunk,
            .on_complete = complete,
        }) catch |err| {
            std.debug.print("Provider fixture could not open: {s}\n", .{@errorName(err)});
            if (self.automatic) std.process.exit(1);
            return;
        };
        if (self.automatic) nano.App.after(3000, self, closeOwner);
    }

    fn chunk(ctx: ?*anyopaque, bytes: []const u8) bool {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.bytes += bytes.len;
        self.checksum.update(bytes);
        return true;
    }

    fn closeOwner(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const owner = self.window orelse std.process.exit(1);
        const controller = owner.controller orelse std.process.exit(1);
        if (objc.msg(?objc.Object, controller, "presentedViewController", .{})) |picker|
            self.observed_picker = objc.msg(objc.BOOL, picker, "isKindOfClass:", .{objc.class("UIDocumentPickerViewController")});
        if (!self.observed_picker) {
            std.debug.print("Provider fixture never observed a native picker\n", .{});
            std.process.exit(1);
        }
        self.window = null;
        owner.close();
        nano.App.after(1000, self, report);
    }

    fn complete(ctx: ?*anyopaque, result: nano.dialog.ReadDocumentResult) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.cancelled_on_main = result == .cancelled and objc.isMainThread();
        std.debug.print("Provider fixture result: {s} (calls={d}, bytes={d}, crc32={x:0>8})\n", .{
            @tagName(result), self.calls, self.bytes, self.checksum.final(),
        });
        if (!self.automatic) {
            const status = std.fmt.bufPrint(&self.status, "{s}, {d} bytes, CRC32 {x:0>8}, {d} callback(s), main thread {s}", .{
                @tagName(result), self.bytes, self.checksum.final(), self.calls, if (objc.isMainThread()) "yes" else "no",
            }) catch unreachable;
            self.status_len = status.len;
            if (self.window) |window| window.redraw();
            self.bytes = 0;
            self.checksum = .init();
        }
    }

    fn report(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const pass = self.observed_picker and self.calls == 1 and self.bytes == 0 and self.cancelled_on_main;
        std.debug.print("Provider picker owner closure: {s}\n", .{if (pass) "PASS" else "FAIL"});
        std.process.exit(if (pass) 0 else 1);
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const automatic = for (args) |arg| {
        if (std.mem.eql(u8, arg, "--close-picker")) break true;
    } else false;
    const app = try nano.App.create(init, .{ .name = "Provider Acceptance", .quit_on_last_window_closed = false });
    defer app.destroy();
    var probe: Probe = .{ .automatic = automatic };
    probe.window = try app.newWindow(.{ .title = "Provider Acceptance", .content = .{ .view = .init(&probe, Probe.view) } });
    try app.run();
}
