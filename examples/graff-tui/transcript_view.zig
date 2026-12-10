//! Immediate-mode reading rows. Layout is rebuilt for the current width and
//! only the visible slice is painted into the frame.
const std = @import("std");
const tui = @import("nanoui_tui");
const markdown = @import("markdown.zig");
const transcript = @import("transcript.zig");
const canvas = @import("workspace_canvas.zig");
const editor = @import("editor.zig");
const eq = @import("workspace.zig").eq;

pub fn chat(out: *canvas.Text, history: *const transcript.Transcript) !void {
    if (history.entries.items.len == 0) {
        try out.blank();
        try out.plain("Start a conversation", .strong, 0);
        try out.plain("Write a message below. Use Ctrl+P to see commands and keyboard shortcuts.", .muted, 0);
        return;
    }
    if (history.evicted != 0) {
        try out.plain("Earlier entries were trimmed from this view.", .muted, 0);
        try out.blank();
    }
    for (history.entries.items, 0..) |entry, i| {
        if (i > 0) try out.blank();
        switch (entry.kind) {
            .user => {
                try out.plain("You", .accent, 0);
                if (entry.text.items.len != 0) try out.literal(entry.text.items, .normal, 2);
                if (entry.attachment.len != 0) {
                    var line = out.begin(2, 2);
                    try line.raw("PNG  ", .muted);
                    try line.prose(entry.attachment, .strong);
                    try line.finish();
                }
            },
            .assistant => {
                try out.plain("Assistant", .strong, 0);
                try markdown.format(out, entry.text.items, @as(tui.Style, .normal), 2);
            },
            .thought => {
                try out.plain("Thought", .muted, 0);
                try out.plain(entry.text.items, .muted, 2);
            },
            .tool => try tool(out, entry),
        }
        if (entry.clipped) try out.plain("… entry truncated", .muted, 2);
    }
}

pub fn review(out: *canvas.Text, history: *const transcript.Transcript) !void {
    try out.plain("Tool activity", .strong, 0);
    try out.plain("Calls and output from the retained conversation.", .muted, 0);
    var count: usize = 0;
    for (history.entries.items) |entry| {
        if (entry.kind != .tool) continue;
        count += 1;
        try out.blank();
        try tool(out, entry);
        if (entry.clipped) try out.plain("… output truncated", .muted, 2);
    }
    if (count == 0) {
        try out.blank();
        try out.plain("No tool calls retained.", .muted, 0);
    }
}

pub fn session(out: *canvas.Text, model: anytype) !void {
    try out.plain("Workspace", .strong, 0);
    const workspace = try editor.safeCopy(out.a, model.workspace, 4096, false);
    try out.plain(if (workspace.len != 0) workspace else "No workspace path", .normal, 2);
    try out.blank();
    try out.plain("Session state", .strong, 0);
    try out.plain(model.phase.label(), if (model.phase == .disconnected) .bad else .normal, 2);
    if (model.disconnect_reason.len != 0) try out.plain(model.disconnect_reason, .bad, 2);
    if (model.notice.len != 0) try out.plain(model.notice, if (model.problem) .bad else .normal, 2);
    try out.blank();
    try out.plain("Conversation", .strong, 0);
    var buf: [96]u8 = undefined;
    const count = try std.fmt.bufPrint(&buf, "{d} retained entries · {d} trimmed", .{
        model.history.entries.items.len,
        model.history.evicted,
    });
    try out.plain(try out.a.dupe(u8, count), .normal, 2);
    if (model.draft().len != 0) try out.plain("Draft kept in Chat", .normal, 2);
    if (model.photo) |p| {
        var line = out.begin(2, 2);
        try line.raw("Staged PNG: ", .muted);
        try line.prose(p.name, .normal);
        try line.finish();
    }
}

fn tool(out: *canvas.Text, entry: transcript.Entry) !void {
    var line = out.begin(0, 2);
    try line.raw("◇ ", .muted);
    try line.prose(if (entry.title.len == 0) "Tool call" else entry.title, .strong);
    if (entry.status.len != 0) {
        try line.raw("  · ", .muted);
        try line.prose(entry.status, statusStyle(entry.status));
    }
    try line.finish();
    if (entry.text.items.len != 0) try out.literal(entry.text.items, .muted, 2);
}

fn statusStyle(s: []const u8) tui.Style {
    if (eq(s, "completed")) return .good;
    if (eq(s, "failed")) return .bad;
    if (eq(s, "in_progress")) return .accent;
    return .muted;
}
