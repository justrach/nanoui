//! Share-sheet acceptance in a disposable iOS Simulator.
const std = @import("std");
const nano = @import("nanoui");
const objc = nano.objc;
const ui = nano.ui;

pub const std_options: std.Options = nano.std_options;

const Probe = struct {
    window: ?*nano.Window = null,
    automatic: bool,
    detach_scene: bool,
    started: bool = false,
    calls: usize = 0,
    result: ?nano.shell.ShareTextResult = null,
    on_main: bool = false,
    observed_sheet: bool = false,

    fn view(self: *Probe, c: *ui.Context) void {
        const panel = ui.div(c).column().p(20).gap(12);
        defer panel.end();
        if (self.automatic and !self.started) {
            self.started = true;
            nano.App.soon(self, share);
        }
        if (ui.button(c, "Share sample text", .{}).clicked) nano.App.soon(self, share);
        if (ui.button(c, "Share and close the owner", .{}).clicked) {
            self.automatic = true;
            nano.App.soon(self, share);
        }
        ui.label(c, "Check selection or dismiss the share sheet.");
    }

    fn share(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const owner = self.window orelse return;
        nano.shell.shareTextForWindow(owner, "NanoUI share fixture — å漢字", self, complete) catch |err| {
            std.debug.print("Share fixture could not present: {s}\n", .{@errorName(err)});
            if (self.automatic) std.process.exit(1);
            return;
        };
        if (self.automatic) nano.App.after(2000, self, closeOwner);
    }

    fn closeOwner(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const owner = self.window orelse std.process.exit(1);
        const controller = owner.controller orelse std.process.exit(1);
        if (objc.msg(?objc.Object, controller, "presentedViewController", .{})) |sheet|
            self.observed_sheet = objc.msg(objc.BOOL, sheet, "isKindOfClass:", .{objc.class("UIActivityViewController")});
        if (!self.observed_sheet) {
            std.debug.print("Share fixture never observed a native sheet\n", .{});
            std.process.exit(1);
        }
        if (self.detach_scene) {
            owner.app.detach();
            if (owner.text_share != null) std.process.exit(1);
        } else {
            self.window = null;
            owner.close();
        }
        // Drain late UIKit completions before checking the final count.
        nano.App.after(1000, self, report);
    }

    fn complete(ctx: ?*anyopaque, result: nano.shell.ShareTextResult) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.result = result;
        self.on_main = objc.isMainThread();
        std.debug.print("Share fixture result: {s} (calls={d}, main={})\n", .{ @tagName(result), self.calls, self.on_main });
    }

    fn report(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        const pass = self.observed_sheet and self.calls == 1 and self.result == .owner_closed and self.on_main;
        std.debug.print("Share owner closure: {s}\n", .{if (pass) "PASS" else "FAIL"});
        std.process.exit(if (pass) 0 else 1);
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var automatic = false;
    var detach_scene = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--owner-close")) automatic = true;
        if (std.mem.eql(u8, arg, "--detach-scene")) {
            automatic = true;
            detach_scene = true;
        }
    }
    const app = try nano.App.create(init, .{ .name = "Share Acceptance", .quit_on_last_window_closed = false });
    defer app.destroy();
    var probe: Probe = .{ .automatic = automatic, .detach_scene = detach_scene };
    probe.window = try app.newWindow(.{ .title = "Share Acceptance", .content = .{ .view = .init(&probe, Probe.view) } });
    try app.run();
}
