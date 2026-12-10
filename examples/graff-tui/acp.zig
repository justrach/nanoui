//! ACP v1 client state with no transport or rendering. Deliver frames in order;
//! the caller owns flushing writes and closing the transport on I/O errors.
const std = @import("std");
const content = @import("acp_content.zig");
const wire = @import("acp_wire.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = wire.Value;
const field = wire.field;
const eq = wire.eq;

/// Maximum NDJSON frame size in bytes including the LF delimiter.
pub const max_frame_bytes = wire.max_frame_bytes;
pub const Image = struct { data: []const u8, mime_type: []const u8 };
pub const Tool = content.Tool;
pub const Option = struct { label: []const u8 };

/// Slices are valid only during the synchronous callback. Do not reenter Session.
/// Callback errors are fatal to the exchange, as the frame cannot be replayed.
pub const Event = union(enum) {
    ready,
    running,
    done,
    assistant: []const u8,
    thought: []const u8,
    user_text: []const u8,
    tool: Tool,
    permission: []const Option,
    clear_permission,
    problem: []const u8,
};

const State = union(enum) {
    idle,
    initialize: i64,
    new: i64,
    load: i64,
    ready,
    prompt: i64,
    cancelling: i64,
    closed,

    fn pending(state: State) ?i64 {
        return switch (state) {
            .initialize, .new, .load, .prompt, .cancelling => |id| id,
            else => null,
        };
    }
};

const PendingPermission = struct {
    a: std.heap.ArenaAllocator,
    id: Value,
    options: [][]const u8,
};

pub const Session = struct {
    a: Allocator,
    cwd: []const u8,
    resume_id: ?[]const u8,
    session_id: ?[]u8 = null,
    state: State = .idle,
    next_id: i64 = 1,
    can_image: bool = false,
    running_reported: bool = false,
    permission: ?PendingPermission = null,
    // Keep the current turn's request IDs until the next prompt. A duplicate
    // must not answer the original request or reopen a completed approval.
    turn: std.heap.ArenaAllocator,
    peer_ids: std.ArrayList(Value) = .empty,

    /// Borrows cwd (already canonical and absolute) and resume until deinit.
    pub fn init(a: Allocator, cwd: []const u8, resume_id: ?[]const u8) Session {
        return .{ .a = a, .cwd = cwd, .resume_id = resume_id, .turn = .init(a) };
    }

    pub fn deinit(s: *Session) void {
        s.clearTurn();
        if (s.session_id) |id| s.a.free(id);
        s.* = undefined;
    }

    pub fn begin(s: *Session, out: *Writer) !void {
        if (s.state != .idle) return error.AlreadyStarted;
        if (s.cwd.len == 0) return error.InvalidDirectory;
        try wire.validateText(s.cwd);
        if (s.resume_id) |id| {
            if (id.len == 0) return error.InvalidSession;
            try wire.validateText(id);
        }
        const id = try s.nextId();
        try wire.request(s.a, out, id, "initialize", .{ .protocolVersion = 1, .clientCapabilities = @as(Value, .{ .object = .{} }) });
        s.state = .{ .initialize = id };
    }

    /// On success a prompt is already in flight. `running` is reported at its
    /// first recognized live update, not while replaying a loaded session.
    /// An unsupported image is rejected instead of silently dropping it.
    pub fn prompt(s: *Session, text: []const u8, image: ?Image, out: *Writer) !void {
        if (s.state != .ready) return error.SessionNotReady;
        try wire.validateText(text);
        const Block = struct {
            type: []const u8,
            text: ?[]const u8 = null,
            data: ?[]const u8 = null,
            mimeType: ?[]const u8 = null,
        };
        var blocks: [2]Block = .{ .{ .type = "text", .text = text }, undefined };
        var n: usize = 1;
        var encoded: ?[]u8 = null;
        defer if (encoded) |buf| s.a.free(buf);
        if (image) |img| {
            if (!s.can_image) return error.ImageNotSupported;
            if (!eq(img.mime_type, "image/png") or img.data.len == 0) return error.InvalidImage;
            if (img.data.len >= max_frame_bytes) return error.FrameTooLarge;
            const base64 = std.base64.standard.Encoder;
            const len = base64.calcSize(img.data.len);
            if (len + text.len >= max_frame_bytes) return error.FrameTooLarge;
            encoded = try s.a.alloc(u8, len);
            blocks[1] = .{ .type = "image", .data = base64.encode(encoded.?, img.data), .mimeType = img.mime_type };
            n = 2;
        }
        const id = try s.nextId();
        try wire.request(s.a, out, id, "session/prompt", .{ .sessionId = s.session_id.?, .prompt = blocks[0..n] });
        s.clearTurn();
        s.running_reported = false;
        s.state = .{ .prompt = id };
    }

    /// Invalidates the pending selection before writing anything. The caller
    /// clears its permission UI immediately; the prompt ends at its response.
    pub fn cancel(s: *Session, out: *Writer) !void {
        const id = switch (s.state) {
            .prompt => |id| id,
            .cancelling => return,
            else => return error.NoPrompt,
        };
        s.state = .{ .cancelling = id };
        if (s.permission != null) try s.answer(out, null);
        try wire.notify(s.a, out, "session/cancel", .{ .sessionId = s.session_id.? });
    }

    /// Null dismisses a permission. On any answer attempt except InvalidOption,
    /// the caller can clear its permission UI; an answer is never retried.
    pub fn reply(s: *Session, index: ?usize, out: *Writer) !void {
        if (s.state != .prompt) return error.NoPermission;
        try s.answer(out, index);
    }

    /// One NDJSON message, with or without its final LF. Overlong, unparsable
    /// frames and malformed responses are surfaced without guessing a request ID.
    pub fn receive(s: *Session, line: []const u8, out: *Writer, ctx: anytype, comptime onEvent: anytype) !void {
        if (s.state == .closed) return;
        const terminated = std.mem.endsWith(u8, line, "\n");
        if (line.len > max_frame_bytes or (!terminated and line.len == max_frame_bytes)) {
            return onEvent(ctx, .{ .problem = "ACP frame is too large" });
        }
        const body = if (terminated) line[0 .. line.len - 1] else line;
        const frame = if (std.mem.endsWith(u8, body, "\r")) body[0 .. body.len - 1] else body;
        if (std.mem.indexOfAny(u8, frame, "\r\n") != null) return onEvent(ctx, .{ .problem = "Expected one ACP message per line" });
        if (std.mem.trim(u8, frame, " \t").len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(s.a);
        defer arena.deinit();
        const a = arena.allocator();
        const msg = std.json.parseFromSliceLeaky(Value, a, frame, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return onEvent(ctx, .{ .problem = "Invalid ACP JSON" }),
        };
        if (msg != .object) return onEvent(ctx, .{ .problem = "Invalid ACP message" });
        const version_ok = eq(wire.text(field(msg, "jsonrpc")) orelse "", "2.0");
        const result = wire.get(msg, "result");
        const rpc_error = wire.get(msg, "error");
        const id = wire.get(msg, "id");
        if (wire.get(msg, "method")) |method| {
            const valid = version_ok and method == .string and result == null and rpc_error == null;
            if (id) |request_id| {
                return s.request(a, wire.requestId(request_id), valid, method, field(msg, "params"), out, ctx, onEvent);
            }
            if (valid and eq(method.string, "session/update")) {
                try s.update(a, field(msg, "params"), ctx, onEvent);
            }
            return;
        }
        const expected = s.state.pending() orelse return;
        if (!wire.integer(id orelse .null, expected)) return;
        if (!version_ok or (result == null) == (rpc_error == null)) {
            return s.failedResponse(out, "Malformed ACP response", ctx, onEvent);
        }
        if (rpc_error) |failure| {
            return s.failedResponse(out, wire.nonEmpty(field(failure, "message")) orelse "ACP request failed", ctx, onEvent);
        }
        try s.acceptResult(result.?, out, ctx, onEvent);
    }

    /// EOF/transport failure: drop pending approvals without sending on a dead
    /// stream. Idempotent; reports clear_permission, problem and done as needed.
    pub fn disconnected(s: *Session, ctx: anytype, comptime onEvent: anytype) !void {
        if (s.state == .closed) return;
        const in_prompt = s.state == .prompt or s.state == .cancelling;
        const had_permission = s.permission != null;
        s.clearTurn();
        s.state = .closed;
        s.can_image = false;
        if (had_permission) try onEvent(ctx, .clear_permission);
        try onEvent(ctx, .{ .problem = "ACP transport disconnected" });
        if (in_prompt) try onEvent(ctx, .done);
    }

    fn nextId(s: *Session) !i64 {
        const id = s.next_id;
        s.next_id = std.math.add(i64, id, 1) catch return error.RequestIdExhausted;
        return id;
    }

    fn acceptResult(s: *Session, response: Value, out: *Writer, ctx: anytype, comptime onEvent: anytype) !void {
        switch (s.state) {
            .initialize => {
                if (!wire.integer(field(response, "protocolVersion"), 1)) {
                    return s.failedResponse(out, "Agent does not speak ACP v1", ctx, onEvent);
                }
                const caps = field(response, "agentCapabilities");
                const can_image = wire.flag(field(field(caps, "promptCapabilities"), "image"));
                const id = try s.nextId();
                const mcp_servers: [0]struct {} = .{};
                if (s.resume_id) |resume_id| {
                    if (!wire.flag(field(caps, "loadSession"))) {
                        return s.failedResponse(out, "Agent does not support session/load", ctx, onEvent);
                    }
                    try wire.request(s.a, out, id, "session/load", .{ .cwd = s.cwd, .mcpServers = mcp_servers, .sessionId = resume_id });
                    s.state = .{ .load = id };
                } else {
                    try wire.request(s.a, out, id, "session/new", .{ .cwd = s.cwd, .mcpServers = mcp_servers });
                    s.state = .{ .new = id };
                }
                s.can_image = can_image;
            },
            .new, .load => {
                const id = if (s.state == .new)
                    wire.nonEmpty(field(response, "sessionId")) orelse return s.failedResponse(out, "Missing ACP session ID", ctx, onEvent)
                else
                    s.resume_id.?;
                if (s.state == .load) {
                    if (response != .object and response != .null) return s.failedResponse(out, "Malformed session/load result", ctx, onEvent);
                    if (wire.get(response, "sessionId")) |echo| {
                        if (!eq(wire.text(echo) orelse "", id)) return s.failedResponse(out, "Mismatched ACP session ID", ctx, onEvent);
                    }
                }
                s.session_id = try s.a.dupe(u8, id);
                s.state = .ready;
                try onEvent(ctx, .ready);
            },
            .prompt, .cancelling => {
                const problem: ?[]const u8 = if (wire.nonEmpty(field(response, "stopReason")) == null) "Malformed session/prompt result" else null;
                try s.finishPrompt(out, problem, ctx, onEvent);
            },
            else => unreachable,
        }
    }

    fn failedResponse(s: *Session, out: *Writer, message: []const u8, ctx: anytype, comptime onEvent: anytype) !void {
        if (s.state == .prompt or s.state == .cancelling) return s.finishPrompt(out, message, ctx, onEvent);
        s.state = .closed;
        s.can_image = false;
        try onEvent(ctx, .{ .problem = message });
    }

    fn finishPrompt(s: *Session, out: *Writer, problem: ?[]const u8, ctx: anytype, comptime onEvent: anytype) !void {
        const had_permission = s.permission != null;
        if (had_permission) {
            s.state = .{ .cancelling = s.state.pending().? };
            try s.answer(out, null);
        }
        s.state = .ready;
        if (had_permission) try onEvent(ctx, .clear_permission);
        if (problem) |msg| try onEvent(ctx, .{ .problem = msg });
        try onEvent(ctx, .done);
    }

    fn matchesSession(s: *const Session, params: Value) bool {
        const actual = wire.nonEmpty(field(params, "sessionId")) orelse return false;
        const expected = (if (s.state == .load) s.resume_id else s.session_id) orelse return false;
        return eq(actual, expected);
    }

    fn update(s: *Session, a: Allocator, params: Value, ctx: anytype, comptime onEvent: anytype) !void {
        if (s.state != .prompt and s.state != .load) return;
        if (!s.matchesSession(params)) return;
        const u = field(params, "update");
        const kind = wire.text(field(u, "sessionUpdate")) orelse return;
        const event: Event = if (eq(kind, "agent_message_chunk"))
            .{ .assistant = content.textBlock(field(u, "content")) orelse return }
        else if (eq(kind, "agent_thought_chunk"))
            .{ .thought = content.textBlock(field(u, "content")) orelse return }
        else if (eq(kind, "user_message_chunk") and s.state == .load)
            .{ .user_text = content.textBlock(field(u, "content")) orelse return }
        else if (eq(kind, "tool_call") or eq(kind, "tool_call_update"))
            .{ .tool = (try content.tool(a, u)) orelse return }
        else
            return;
        if (s.state == .prompt) try s.reportRunning(ctx, onEvent);
        try onEvent(ctx, event);
    }

    fn reportRunning(s: *Session, ctx: anytype, comptime onEvent: anytype) !void {
        if (s.running_reported) return;
        s.running_reported = true;
        try onEvent(ctx, .running);
    }

    fn request(s: *Session, a: Allocator, rpc_id: ?Value, valid: bool, method: Value, params: Value, out: *Writer, ctx: anytype, comptime onEvent: anytype) !void {
        var id = rpc_id orelse return wire.rpcError(a, out, .null, -32600, "Invalid request ID");
        for (s.peer_ids.items) |seen| if (wire.sameId(id, seen)) return;
        if (s.state == .prompt or s.state == .cancelling) {
            if (s.peer_ids.items.len >= 256) {
                s.state = .{ .cancelling = s.state.pending().? };
                return error.TooManyPeerRequests;
            }
            const turn = s.turn.allocator();
            id = try wire.copyId(turn, id);
            try s.peer_ids.append(turn, id);
        }
        if (!valid) return wire.rpcError(a, out, id, -32600, "Invalid request");
        if (!eq(method.string, "session/request_permission")) return wire.rpcError(a, out, id, -32601, "Method not found");
        try s.requestPermission(a, id, params, out, ctx, onEvent);
    }

    fn requestPermission(s: *Session, a: Allocator, id: Value, params: Value, out: *Writer, ctx: anytype, comptime onEvent: anytype) !void {
        const denied = "Invalid permission parameters";
        const call = field(params, "toolCall");
        const options = field(params, "options");
        if (wire.nonEmpty(field(params, "sessionId")) == null or wire.nonEmpty(field(call, "toolCallId")) == null or
            options != .array or options.array.items.len == 0 or options.array.items.len > 64)
        {
            return wire.rpcError(a, out, id, -32602, denied);
        }
        if ((s.state != .prompt and s.state != .cancelling) or !s.matchesSession(params)) {
            return wire.rpcError(a, out, id, -32602, "Permission request is not for the active prompt");
        }
        var labels: [64]Option = undefined;
        var ids: [64][]const u8 = undefined;
        const choices = options.array.items;
        for (choices, 0..) |item, i| {
            const name = wire.nonEmpty(field(item, "name")) orelse return wire.rpcError(a, out, id, -32602, denied);
            const option_id = wire.nonEmpty(field(item, "optionId")) orelse return wire.rpcError(a, out, id, -32602, denied);
            const kind = wire.text(field(item, "kind")) orelse return wire.rpcError(a, out, id, -32602, denied);
            if (std.meta.stringToEnum(OptionKind, kind) == null or option_id.len > wire.max_id_bytes) return wire.rpcError(a, out, id, -32602, denied);
            for (ids[0..i]) |prior| if (eq(prior, option_id)) return wire.rpcError(a, out, id, -32602, denied);
            ids[i] = option_id;
            labels[i] = .{ .label = name };
        }
        // Only one visible approval at a time, and none once cancelled.
        if (s.state == .cancelling or s.permission != null) return wire.permissionResult(a, out, id, null);
        try s.reportRunning(ctx, onEvent);
        if (try content.tool(a, call)) |tool| {
            if (tool.title != null or tool.status != null or tool.details != null) try onEvent(ctx, .{ .tool = tool });
        }
        var storage: std.heap.ArenaAllocator = .init(s.a);
        errdefer storage.deinit();
        const pool = storage.allocator();
        const saved = try pool.alloc([]const u8, choices.len);
        for (saved, ids[0..choices.len]) |*dest, src| dest.* = try pool.dupe(u8, src);
        try onEvent(ctx, .{ .permission = labels[0..choices.len] });
        s.permission = .{ .a = storage, .id = id, .options = saved };
    }

    fn answer(s: *Session, out: *Writer, index: ?usize) !void {
        var pending = s.permission orelse return error.NoPermission;
        const choice = if (index) |i| if (i < pending.options.len) pending.options[i] else return error.InvalidOption else null;
        s.permission = null;
        defer pending.a.deinit();
        try wire.permissionResult(s.a, out, pending.id, choice);
    }

    fn clearTurn(s: *Session) void {
        if (s.permission) |*pending| pending.a.deinit();
        s.permission = null;
        s.turn.deinit();
        s.turn = .init(s.a);
        s.peer_ids = .empty;
    }
};

const OptionKind = enum { allow_once, allow_always, reject_once, reject_always };

test {
    _ = @import("acp_tests.zig");
}
