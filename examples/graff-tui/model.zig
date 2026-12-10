//! Input/event state for the terminal workspace. Only returned actions can
//! cause protocol writes, file reads, or a native clipboard request.
const std = @import("std");
const tui = @import("nanoui_tui");
const acp = @import("acp.zig");
const photos = @import("photos.zig");
const edit = @import("editor.zig");
const Transcript = @import("transcript.zig").Transcript;
const workspace_ui = @import("workspace.zig");
const view = @import("view.zig");

pub const Action = union(enum) {
    none,
    quit,
    submit,
    cancel,
    permission: ?usize,
    /// Borrows the draft until the next key, note, or successful attachment.
    attach: []const u8,
    paste_image,
};

pub const Choice = struct { label: []const u8, complete: bool };
pub const Permission = struct {
    choices: []Choice,
    picked: ?usize = null,
    answered: bool = false,
    needs_pick: bool = false,
    /// A long choice must be shown in full before it can be confirmed.
    inline_width: usize = 56,
    inline_from: usize = 0,
    inline_until: usize = 64,
    fully_shown: ?usize = null,

    fn deinit(self: Permission, a: std.mem.Allocator) void {
        for (self.choices) |choice| a.free(choice.label);
        a.free(self.choices);
    }
};

pub const Model = struct {
    a: std.mem.Allocator,
    workspace: []const u8,
    editor: edit.Editor = .{},
    photo: ?photos.Photo = null,
    history: Transcript = .{},
    phase: workspace_ui.Phase = .connecting,
    pane: workspace_ui.Pane = .chat,
    overlay: workspace_ui.Overlay = .none,
    command_pick: ?usize = null,
    permission: ?Permission = null,
    notice: []const u8 = &.{},
    problem: bool = false,
    disconnect_reason: []const u8 = &.{},
    chat_scroll: workspace_ui.Scroll = .{},
    review_scroll: workspace_ui.Scroll = .{ .anchor = 0 },
    session_scroll: workspace_ui.Scroll = .{ .anchor = 0 },
    editor_width: usize = 64,
    pending_attach: ?usize = null,

    /// Borrows `workspace` until deinit. All event and key payloads are copied
    /// if they must outlive the call.
    pub fn init(a: std.mem.Allocator, workspace: []const u8) Model {
        return .{ .a = a, .workspace = workspace };
    }

    pub fn deinit(self: *Model) void {
        self.editor.deinit(self.a);
        if (self.photo) |p| p.deinit();
        self.history.deinit(self.a);
        self.clearPermission();
        self.a.free(self.notice);
        self.a.free(self.disconnect_reason);
    }

    pub fn key(self: *Model, k: tui.Key) !Action {
        self.pending_attach = null;
        if (self.permission) |*p| return permissionKey(p, k);
        if (self.overlay != .none) return self.overlayKey(k);
        switch (k) {
            .help, .ctrl_p => self.showCommands(),
            .preview => try self.showPreview(),
            .chat => self.pane = .chat,
            .review => self.pane = .review,
            .session => self.pane = .session,
            .tab => self.pane = self.pane.next(),
            .esc => self.pane = .chat,
            .page_up, .page_down => self.scroll().move(k == .page_down, true, self.pane == .chat),
            .ctrl_c => switch (self.phase) {
                .running => {
                    self.phase = .cancelling;
                    return .cancel;
                },
                .cancelling => {},
                else => return .quit,
            },
            .ctrl_d => if (self.draft().len == 0 and self.photo == null) return .quit,
            .ctrl_v => {
                self.pane = .chat;
                return .paste_image;
            },
            .text, .paste => |s| {
                self.pane = .chat;
                try self.insert(s);
            },
            else => if (self.pane == .chat) return self.editKey(k) else switch (k) {
                .up, .down => self.scroll().move(k == .down, false, false),
                .home => self.scroll().anchor = 0,
                .end => self.scroll().anchor = self.scroll().total,
                else => {},
            },
        }
        return .none;
    }

    pub fn apply(self: *Model, e: acp.Event) !void {
        if (self.phase == .disconnected) return;
        switch (e) {
            .ready => {
                self.phase = .ready;
                self.history.endStream();
                self.clearNotice();
            },
            .running => {
                if (self.phase != .running and self.phase != .cancelling) {
                    self.phase = .running;
                    self.history.endStream();
                }
            },
            .done => {
                self.phase = .done;
                self.history.endStream();
                self.clearPermission();
            },
            .assistant => |chunk| try self.history.stream(self.a, .assistant, chunk),
            .thought => |chunk| try self.history.stream(self.a, .thought, chunk),
            .user_text => |chunk| try self.history.stream(self.a, .user, chunk),
            .tool => |tool| try self.history.tool(self.a, tool.id, tool.title, tool.status, tool.details),
            .permission => |choices| try self.offer(choices),
            .clear_permission => self.clearPermission(),
            .problem => |msg| try self.setNotice(msg, true),
        }
    }

    /// Close this connection permanently without discarding local work.
    pub fn disconnect(self: *Model, msg: []const u8) !void {
        self.phase = .disconnected;
        self.history.endStream();
        self.clearPermission();
        self.pending_attach = null;
        const reason = try edit.safeCopy(self.a, msg, 1024, false);
        self.a.free(self.disconnect_reason);
        self.disconnect_reason = reason;
        self.clearNotice();
    }

    pub fn paint(self: *Model, frame: *tui.Frame) !void {
        try view.paint(self, frame);
    }

    pub fn note(self: *Model, msg: []const u8) !void {
        self.pending_attach = null;
        try self.setNotice(msg, false);
    }

    pub fn draft(self: *const Model) []const u8 {
        return self.editor.bytes();
    }

    /// Call after the caller successfully sends the prompt. Even a history
    /// allocation failure must not leave a sent prompt ready to be sent again.
    pub fn submitted(self: *Model) !void {
        if (self.phase == .disconnected) return;
        defer {
            self.editor.truncate(0);
            if (self.photo) |p| p.deinit();
            self.photo = null;
            self.pending_attach = null;
            self.chat_scroll.anchor = null;
            self.phase = .running;
            self.clearNotice();
        }
        try self.history.user(self.a, self.draft(), if (self.photo) |p| p.name else null);
    }

    /// The caller passes a successfully loaded Photo and transfers ownership.
    /// A failed load calls note instead, preserving both caption and old photo.
    pub fn setPhoto(self: *Model, p: photos.Photo) void {
        if (self.photo) |old| old.deinit();
        self.photo = p;
        if (self.pending_attach) |keep| self.editor.truncate(keep);
        self.pending_attach = null;
        self.pane = .chat;
        self.clearNotice();
    }

    pub fn demo(self: *Model) !void {
        self.workspace = "sample-workspace";
        try self.apply(.ready);
        try self.apply(.{ .user_text = "Can you summarize the sample workspace?" });
        try self.apply(.running);
        try self.apply(.{ .tool = .{ .id = "sample-read", .title = "Read sample notes", .status = "pending", .details = null } });
        try self.apply(.{ .tool = .{ .id = "sample-read", .title = null, .status = "completed", .details = "Opened notes.txt in the sample workspace." } });
        try self.apply(.{ .assistant =
            \\## Workspace brief
            \\The fixture is **ready to review**. Nothing has been changed.
            \\- Start with `notes.txt`.
            \\```text
            \\status: ready
            \\```
        });
        try self.apply(.done);
        try self.insert("What should we look at next?");
    }

    pub fn scroll(self: *Model) *workspace_ui.Scroll {
        return switch (self.pane) {
            .chat => &self.chat_scroll,
            .review => &self.review_scroll,
            .session => &self.session_scroll,
        };
    }

    fn insert(self: *Model, s: []const u8) !void {
        if (try self.editor.insert(self.a, s)) {
            try self.setNotice("Draft limit reached; extra text was not inserted.", true);
        }
    }

    fn editKey(self: *Model, k: tui.Key) !Action {
        switch (k) {
            .enter => return self.enter(),
            .newline => try self.insert("\n"),
            .left => self.editor.left(),
            .right => self.editor.right(),
            .up, .down => self.editor.vertical(self.editor_width, k == .down),
            .home => self.editor.home(),
            .end => self.editor.end(),
            .word_left => self.editor.wordLeft(),
            .word_right => self.editor.wordRight(),
            .backspace => self.editor.backspace(),
            .delete => self.editor.delete(),
            .delete_word => self.editor.deleteWord(),
            .delete_line, .ctrl_u => self.editor.deleteLine(),
            else => {},
        }
        return .none;
    }

    fn enter(self: *Model) !Action {
        const s = self.draft();
        const trimmed = std.mem.trim(u8, s, " \n");
        const eq = workspace_ui.eq;
        if (eq(trimmed, "/help")) {
            self.editor.truncate(0);
            self.showCommands();
            return .none;
        }
        for (workspace_ui.commands) |command| {
            if (command.id != .attach and eq(trimmed, command.syntax)) {
                self.editor.truncate(0);
                try self.runCommand(command.id);
                return .none;
            }
        }
        if (attachment(s)) |att| {
            if (att.path.len == 0) {
                try self.setNotice("Use /attach followed by a PNG path.", true);
                return .none;
            }
            self.pending_attach = att.keep;
            return .{ .attach = att.path };
        }
        return switch (self.phase) {
            .ready, .done => if (trimmed.len != 0 or self.photo != null) .submit else .none,
            .running, .cancelling, .connecting => .none,
            .disconnected => blk: {
                try self.setNotice("Not sent: agent disconnected.", true);
                break :blk .none;
            },
        };
    }

    fn showCommands(self: *Model) void {
        self.overlay = .commands;
        self.command_pick = null;
    }

    fn showPreview(self: *Model) !void {
        if (self.photo != null) {
            self.overlay = .preview;
        } else {
            try self.setNotice("No PNG staged. Use /attach PATH or Ctrl+V.", false);
        }
    }

    fn overlayKey(self: *Model, k: tui.Key) !Action {
        if (self.overlay == .preview) {
            switch (k) {
                .esc, .preview => self.overlay = .none,
                .help, .ctrl_p => self.showCommands(),
                else => {},
            }
            return .none;
        }
        const count = workspace_ui.commands.len;
        switch (k) {
            .esc, .ctrl_p, .help => self.overlay = .none,
            .up, .down, .tab => self.command_pick = workspace_ui.select(self.command_pick, count, k != .up, 1),
            .home => self.command_pick = 0,
            .end => self.command_pick = count - 1,
            .text => |s| if (workspace_ui.digit(s, count)) |i| {
                self.command_pick = i;
            },
            .enter => if (self.command_pick) |i| {
                self.overlay = .none;
                try self.runCommand(workspace_ui.commands[i].id);
            },
            else => {},
        }
        return .none;
    }

    fn runCommand(self: *Model, command: workspace_ui.Command) !void {
        switch (command) {
            .chat => self.pane = .chat,
            .review => self.pane = .review,
            .session => self.pane = .session,
            .preview => try self.showPreview(),
            .remove => {
                if (self.photo) |p| p.deinit();
                self.photo = null;
                self.pane = .chat;
                self.clearNotice();
            },
            .attach => {
                self.pane = .chat;
                const s = self.draft();
                self.editor.move(s.len);
                if (attachment(s) != null) return;
                const prefix = if (s.len == 0 or s[s.len - 1] == '\n') "/attach " else "\n/attach ";
                if (s.len + prefix.len <= edit.draft_limit) {
                    try self.insert(prefix);
                } else {
                    try self.setNotice("The draft is full. Shorten it or use Ctrl+V to stage a PNG.", true);
                }
            },
        }
    }

    fn offer(self: *Model, options: []const acp.Option) !void {
        if (self.permission != null) return;
        if (options.len > 64) return error.TooManyPermissionOptions;
        const choices = try self.a.alloc(Choice, options.len);
        errdefer self.a.free(choices);
        var used: usize = 0;
        errdefer for (choices[0..used]) |choice| self.a.free(choice.label);
        for (options, choices) |opt, *choice| {
            var clean: std.ArrayList(u8) = .empty;
            errdefer clean.deinit(self.a);
            const clipped = try edit.appendSafe(&clean, self.a, opt.label, 640, false);
            const label = try clean.toOwnedSlice(self.a);
            choice.* = .{
                .label = label,
                .complete = !clipped and workspace_ui.eq(opt.label, label) and std.mem.trim(u8, label, " ").len != 0,
            };
            used += 1;
        }
        self.permission = .{ .choices = choices };
    }

    fn clearPermission(self: *Model) void {
        if (self.permission) |p| p.deinit(self.a);
        self.permission = null;
    }

    fn permissionKey(p: *Permission, k: tui.Key) Action {
        if (p.answered) return .none;
        const count = p.choices.len;
        const before = p.picked;
        switch (k) {
            .esc => {
                p.answered = true;
                return .{ .permission = null };
            },
            .enter => {
                if (p.picked) |i| {
                    const choice = p.choices[i];
                    const inline_fits = i >= p.inline_from and i < p.inline_until and edit.columns(choice.label) <= p.inline_width;
                    if (choice.complete and (inline_fits or p.fully_shown == i)) {
                        p.answered = true;
                        return .{ .permission = i };
                    }
                }
                p.needs_pick = true;
            },
            .up, .down, .tab => p.picked = workspace_ui.select(p.picked, count, k != .up, 1),
            .page_up, .page_down => p.picked = workspace_ui.select(p.picked, count, k == .page_down, 5),
            .home => p.picked = if (count == 0) null else 0,
            .end => p.picked = if (count == 0) null else count - 1,
            .text => |s| if (workspace_ui.digit(s, count)) |i| {
                p.picked = i;
            },
            // No paste, clipboard, cancel, or command shortcut can approve.
            else => {},
        }
        if (p.picked != before) p.needs_pick = false;
        return .none;
    }

    fn clearNotice(self: *Model) void {
        self.a.free(self.notice);
        self.notice = &.{};
        self.problem = false;
    }

    fn setNotice(self: *Model, msg: []const u8, problem: bool) !void {
        const n = try edit.safeCopy(self.a, msg, 1024, false);
        self.clearNotice();
        self.notice = n;
        self.problem = problem and n.len != 0;
    }
};

const Attachment = struct { path: []const u8, keep: usize };

fn attachment(s: []const u8) ?Attachment {
    const break_at = std.mem.lastIndexOfScalar(u8, s, '\n');
    const line = std.mem.trim(u8, if (break_at) |i| s[i + 1 ..] else s, " ");
    const prefix = "/attach";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    if (line.len > prefix.len and line[prefix.len] != ' ') return null;
    var path = std.mem.trim(u8, line[prefix.len..], " ");
    if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') path = path[1 .. path.len - 1];
    return .{ .path = path, .keep = break_at orelse 0 };
}

test "bracketed paste is inert until explicit enter; multiline and Cmd-Backspace edit locally" {
    var m = Model.init(std.testing.allocator, "sample-workspace");
    defer m.deinit();
    try m.apply(.ready);
    try std.testing.expect((try m.key(.{ .paste = "first\r\nsecond" })) == .none);
    try std.testing.expectEqualStrings("first\nsecond", m.draft());
    _ = try m.key(.delete_line);
    _ = try m.key(.{ .text = "revised" });
    try std.testing.expect((try m.key(.enter)) == .submit);
    try std.testing.expectEqualStrings("first\nrevised", m.draft());
    try m.submitted();
    try std.testing.expectEqualStrings("", m.draft());
    try std.testing.expectEqualStrings("first\nrevised", m.history.entries.items[0].text.items);
}

test "permission choices are copied, frozen, and require an explicit pick" {
    var m = Model.init(std.testing.allocator, "sample-workspace");
    defer m.deinit();
    _ = try m.key(.{ .text = "draft caption" });
    var label = "Allow once".*;
    try m.apply(.{ .permission = &.{ .{ .label = &label }, .{ .label = "Reject once" } } });
    label[0] = 'X';
    try m.apply(.{ .permission = &.{.{ .label = "Different option" }} });
    try std.testing.expectEqualStrings("Allow once", m.permission.?.choices[0].label);
    try std.testing.expect((try m.key(.enter)) == .none);
    try std.testing.expect((try m.key(.{ .paste = "1\n" })) == .none);
    try std.testing.expect((try m.key(.ctrl_v)) == .none);
    try std.testing.expect((try m.key(.enter)) == .none);
    try std.testing.expect((try m.key(.{ .text = "2" })) == .none);
    try std.testing.expectEqual(@as(?usize, 1), (try m.key(.enter)).permission);
    try std.testing.expect((try m.key(.esc)) == .none);
    try m.apply(.clear_permission);
    try m.apply(.{ .permission = &.{.{ .label = "Allow once" }} });
    try std.testing.expectEqual(@as(?usize, null), (try m.key(.esc)).permission);
    try std.testing.expectEqualStrings("draft caption", m.draft());
}

test "attachment path is local action and a failed load preserves the caption" {
    var m = Model.init(std.testing.allocator, "sample-workspace");
    defer m.deinit();
    try m.apply(.ready);
    _ = try m.key(.{ .paste = "sample caption\n/attach \"sample image.png\"" });
    try std.testing.expectEqualStrings("sample image.png", (try m.key(.enter)).attach);
    try m.note("Could not load PNG");
    try std.testing.expectEqualStrings("sample caption\n/attach \"sample image.png\"", m.draft());
    try std.testing.expect((try m.key(.ctrl_v)) == .paste_image);
    try std.testing.expect(m.photo == null);
}

test {
    _ = workspace_ui;
    _ = @import("transcript.zig");
    _ = @import("markdown.zig");
    _ = view;
}
