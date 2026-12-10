//! Focused single-threaded wasm32-wasi view for testing explicit browser
//! capabilities (file drop, gesture-gated clipboard, bounded persistence).
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

const alloc = std.heap.wasm_allocator;

const ProbeState = struct {
    count: i32 = 0,
    drop_hover: bool = false,
    drop_count: u32 = 0,
    drop_bytes: u32 = 0,
    drop_name: [64]u8 = undefined,
    drop_name_len: usize = 0,
    drop_err: [32]u8 = undefined,
    drop_err_len: usize = 0,
    clip_writes: u32 = 0,
    clip_reads: u32 = 0,
    clip_text: [128]u8 = undefined,
    clip_text_len: usize = 0,
    clip_err: [32]u8 = undefined,
    clip_err_len: usize = 0,
    storage_err: [32]u8 = undefined,
    storage_err_len: usize = 0,

    fn setBuf(dst: []u8, len_out: *usize, ptr: usize, len: usize) void {
        if (ptr == 0 or len == 0) {
            len_out.* = 0;
            return;
        }
        const src: [*]const u8 = @ptrFromInt(ptr);
        const n = @min(dst.len, len);
        @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }

    fn text(buf: []const u8, len: usize) []const u8 {
        return buf[0..len];
    }
};

var state: ProbeState = .{};

fn redraw() void {
    if (nanoui.web.active) |s| s.requestFrame();
}

export fn cap_alloc(len: usize) usize {
    if (len == 0) return 0;
    const slice = alloc.alloc(u8, len) catch return 0;
    return @intFromPtr(slice.ptr);
}

export fn cap_free(ptr: usize, len: usize) void {
    if (ptr == 0 or len == 0) return;
    const slice: [*]u8 = @ptrFromInt(ptr);
    alloc.free(slice[0..len]);
}

export fn cap_on_drop_hover(active: u32) void {
    state.drop_hover = active != 0;
    redraw();
}

export fn cap_on_drop_result(ok: u32, err_ptr: usize, err_len: usize, name_ptr: usize, name_len: usize, byte_len: u32) void {
    state.drop_hover = false;
    if (ok != 0) {
        state.drop_count += 1;
        state.drop_bytes = byte_len;
        state.drop_err_len = 0;
        ProbeState.setBuf(&state.drop_name, &state.drop_name_len, name_ptr, name_len);
    } else {
        ProbeState.setBuf(&state.drop_err, &state.drop_err_len, err_ptr, err_len);
    }
    redraw();
}

export fn cap_on_clipboard(is_write: u32, ok: u32, err_ptr: usize, err_len: usize, text_ptr: usize, text_len: usize) void {
    if (ok != 0) {
        state.clip_err_len = 0;
        if (is_write != 0) {
            state.clip_writes += 1;
        } else {
            state.clip_reads += 1;
            ProbeState.setBuf(&state.clip_text, &state.clip_text_len, text_ptr, text_len);
        }
    } else {
        ProbeState.setBuf(&state.clip_err, &state.clip_err_len, err_ptr, err_len);
    }
    redraw();
}

export fn cap_on_storage(count: i32, has_count: u32, err_ptr: usize, err_len: usize) void {
    if (has_count != 0) state.count = count;
    ProbeState.setBuf(&state.storage_err, &state.storage_err_len, err_ptr, err_len);
    redraw();
}

export fn cap_count() i32 {
    return state.count;
}

export fn cap_drop_hover() u32 {
    return @intFromBool(state.drop_hover);
}

export fn cap_drop_count() u32 {
    return state.drop_count;
}

export fn cap_drop_bytes() u32 {
    return state.drop_bytes;
}

export fn cap_drop_err_len() u32 {
    return @intCast(state.drop_err_len);
}

export fn cap_clip_writes() u32 {
    return state.clip_writes;
}

export fn cap_clip_reads() u32 {
    return state.clip_reads;
}

export fn cap_clip_text_len() u32 {
    return @intCast(state.clip_text_len);
}

export fn cap_clip_err_len() u32 {
    return @intCast(state.clip_err_len);
}

export fn cap_storage_err_len() u32 {
    return @intCast(state.storage_err_len);
}

fn view(s: *ProbeState, c: *ui.Context) void {
    ui.column(c, .{ .width = .fill, .height = .fill, .padding = .all(16), .gap = 10 });
    defer ui.end(c);
    ui.textf(c, .{ .size = 18, .weight = .bold }, "Count: {d}", .{s.count});
    if (ui.button(c, "Increment", .{ .variant = .primary }).clicked) {
        s.count += 1;
        c.changed = true;
    }
    ui.textf(c, .{ .size = 13 }, "Drops:{d} bytes:{d} hover:{}", .{ s.drop_count, s.drop_bytes, s.drop_hover });
    ui.textf(c, .{ .size = 13 }, "DropFile:{s} DropErr:{s}", .{
        ProbeState.text(&s.drop_name, s.drop_name_len),
        ProbeState.text(&s.drop_err, s.drop_err_len),
    });
    ui.textf(c, .{ .size = 13 }, "ClipR:{d} ClipW:{d} ClipText:{s} ClipErr:{s}", .{
        s.clip_reads,
        s.clip_writes,
        ProbeState.text(&s.clip_text, s.clip_text_len),
        ProbeState.text(&s.clip_err, s.clip_err_len),
    });
    ui.textf(c, .{ .size = 13 }, "StorageErr:{s}", .{
        ProbeState.text(&s.storage_err, s.storage_err_len),
    });
}

pub fn main(_: std.process.Init) !void {
    _ = nanoui.web.registerBundledFonts();
    _ = try nanoui.web.mount(.init(&state, view), .{});
    nanoui.web.run();
}
