//! Window-owned dialog completion lifecycle: single-flight guard, monotonic
//! generation tokens against stale OS callbacks, exactly-once cancellation when
//! the owner closes, and zeroing temporary buffers for secure prompts.
const std = @import("std");
const dialog_types = @import("dialog_types.zig");

pub const Error = error{ DialogBusy, OwnerClosed };

pub fn wipe(buf: []u8) void {
    std.crypto.secureZero(u8, buf);
}

const Active = union(enum) {
    none,
    open: dialog_types.OpenCallback,
    save: dialog_types.SaveCallback,
    prompt: dialog_types.PromptCallback,
    message: dialog_types.MessageCallback,
};

pub const Session = struct {
    owner_closed: bool = false,
    token: u64 = 0,
    active: Active = .none,
    secure: bool = false,

    pub fn isOpen(self: *const Session) bool {
        return self.active != .none;
    }

    pub fn beginOpen(self: *Session, cb: dialog_types.OpenCallback) Error!u64 {
        return self.begin(.{ .open = cb }, false);
    }

    pub fn beginSave(self: *Session, cb: dialog_types.SaveCallback) Error!u64 {
        return self.begin(.{ .save = cb }, false);
    }

    pub fn beginPrompt(self: *Session, cb: dialog_types.PromptCallback, secure: bool) Error!u64 {
        return self.begin(.{ .prompt = cb }, secure);
    }

    pub fn beginMessage(self: *Session, cb: dialog_types.MessageCallback) Error!u64 {
        return self.begin(.{ .message = cb }, false);
    }

    fn begin(self: *Session, next: Active, secure: bool) Error!u64 {
        if (self.owner_closed) return error.OwnerClosed;
        if (self.active != .none) return error.DialogBusy;
        self.token += 1;
        self.active = next;
        self.secure = secure;
        return self.token;
    }

    pub fn finishOpen(self: *Session, token: u64, paths: ?[]const []const u8) bool {
        if (self.owner_closed or self.token != token) return false;
        const cb = switch (self.active) {
            .open => |c| c,
            else => return false,
        };
        self.clearActive();
        cb.func(cb.ctx, if (paths) |p| .{ .paths = p } else .cancelled);
        return true;
    }

    pub fn finishSave(self: *Session, token: u64, path: ?[]const u8) bool {
        if (self.owner_closed or self.token != token) return false;
        const cb = switch (self.active) {
            .save => |c| c,
            else => return false,
        };
        self.clearActive();
        cb.func(cb.ctx, if (path) |p| .{ .path = p } else .cancelled);
        return true;
    }

    pub fn finishMessage(self: *Session, token: u64, answer: ?dialog_types.MessageResult) bool {
        if (self.owner_closed or self.token != token) return false;
        const cb = switch (self.active) {
            .message => |c| c,
            else => return false,
        };
        self.clearActive();
        cb.func(cb.ctx, if (answer) |a| .{ .answered = a } else .cancelled);
        return true;
    }

    pub fn finishPrompt(self: *Session, gpa: std.mem.Allocator, token: u64, raw: ?[]const u8) bool {
        if (self.owner_closed or self.token != token) return false;
        const cb = switch (self.active) {
            .prompt => |c| c,
            else => return false,
        };
        const is_secure = self.secure;
        self.clearActive();
        const text = raw orelse {
            cb.func(cb.ctx, .cancelled);
            return true;
        };
        if (is_secure) {
            const copy = gpa.dupe(u8, text) catch {
                cb.func(cb.ctx, .{ .submitted = text });
                return true;
            };
            defer {
                wipe(copy);
                gpa.free(copy);
            }
            cb.func(cb.ctx, .{ .submitted = copy });
            return true;
        }
        cb.func(cb.ctx, .{ .submitted = text });
        return true;
    }

    /// Delivers a mutable prompt buffer and wipes it in place afterwards when `secure`.
    pub fn finishPromptWiped(self: *Session, token: u64, raw: ?[]u8) bool {
        if (self.owner_closed or self.token != token) return false;
        const cb = switch (self.active) {
            .prompt => |c| c,
            else => return false,
        };
        const is_secure = self.secure;
        self.clearActive();
        const text = raw orelse {
            cb.func(cb.ctx, .cancelled);
            return true;
        };
        defer if (is_secure) wipe(text);
        cb.func(cb.ctx, .{ .submitted = text });
        return true;
    }

    pub fn cancel(self: *Session, token: ?u64) bool {
        if (self.active == .none) return false;
        if (token) |t| if (t != self.token) return false;
        const act = self.active;
        self.clearActive();
        switch (act) {
            .none => return false,
            .open => |cb| cb.func(cb.ctx, .cancelled),
            .save => |cb| cb.func(cb.ctx, .cancelled),
            .prompt => |cb| cb.func(cb.ctx, .cancelled),
            .message => |cb| cb.func(cb.ctx, .cancelled),
        }
        return true;
    }

    pub fn ownerClosed(self: *Session) void {
        self.owner_closed = true;
        _ = self.cancel(null);
    }

    pub fn abort(self: *Session) void {
        self.clearActive();
    }

    fn clearActive(self: *Session) void {
        self.active = .none;
        self.secure = false;
    }
};

test "dialog Session enforces single-flight, stale token rejection, and exactly-once close cancel" {
    const testing = std.testing;
    const Rec = struct {
        opens: usize = 0,
        open_cancels: usize = 0,
        prompts: usize = 0,
        prompt_cancels: usize = 0,
        last_len: usize = 0,
        reopen_on_cancel: ?*Session = null,
        reopen_err: ?Error = null,

        fn onOpen(ctx: ?*anyopaque, res: dialog_types.OpenResult) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            r.opens += 1;
            switch (res) {
                .paths => |p| r.last_len = p.len,
                .cancelled => {
                    r.open_cancels += 1;
                    if (r.reopen_on_cancel) |s| {
                        _ = s.beginOpen(.{ .ctx = ctx, .func = onOpen }) catch |e| {
                            r.reopen_err = e;
                        };
                    }
                },
            }
        }
        fn onPrompt(ctx: ?*anyopaque, res: dialog_types.PromptResult) void {
            const r: *@This() = @ptrCast(@alignCast(ctx.?));
            r.prompts += 1;
            switch (res) {
                .submitted => |v| r.last_len = v.len,
                .cancelled => r.prompt_cancels += 1,
            }
        }
    };

    var rec: Rec = .{};
    var sess: Session = .{};
    const tok1 = try sess.beginOpen(.{ .ctx = &rec, .func = Rec.onOpen });
    try testing.expectError(error.DialogBusy, sess.beginSave(.{ .ctx = &rec, .func = struct {
        fn f(_: ?*anyopaque, _: dialog_types.SaveResult) void {}
    }.f }));
    try testing.expect(!sess.finishOpen(tok1 + 1, &.{"/tmp/stale"}));
    try testing.expect(sess.isOpen());
    try testing.expect(sess.finishOpen(tok1, &.{"/tmp/ok.tsv.gz"}));
    try testing.expectEqual(@as(usize, 1), rec.opens);
    try testing.expectEqual(@as(usize, 1), rec.last_len);
    try testing.expect(!sess.isOpen());

    // Reentrant owner close cancels active dialog once and refuses reopen.
    const tok2 = try sess.beginOpen(.{ .ctx = &rec, .func = Rec.onOpen });
    rec.reopen_on_cancel = &sess;
    sess.ownerClosed();
    sess.ownerClosed();
    try testing.expect(!sess.finishOpen(tok2, &.{"/tmp/late"}));
    try testing.expectEqual(@as(usize, 1), rec.open_cancels);
    try testing.expectEqual(@as(?Error, error.OwnerClosed), rec.reopen_err);

    // Secure prompt submission wipes mutable buffer immediately after delivery.
    var p_sess: Session = .{};
    const ptok = try p_sess.beginPrompt(.{ .ctx = &rec, .func = Rec.onPrompt }, true);
    var secret = "s3cr3t-token".*;
    try testing.expect(p_sess.finishPromptWiped(ptok, &secret));
    try testing.expectEqual(@as(usize, 1), rec.prompts);
    try testing.expectEqual(@as(usize, 0), rec.prompt_cancels);
    try testing.expectEqual(@as(usize, 12), rec.last_len);
    try testing.expect(std.mem.allEqual(u8, &secret, 0));
}
