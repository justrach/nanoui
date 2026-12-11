//! Gallery dialog recipes: native open/save/multi-select/filter patterns,
//! compound-extension suffix validation, and a window-owned secure prompt.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const page = @import("page.zig");

const is_macos = builtin.os.tag == .macos;
const dt = nanoui.dialog_types;
const ds = nanoui.dialog_session;

pub const dataset_filter: dt.Filter = .{
    .name = "Compressed datasets",
    .extensions = &.{ "tsv.gz", "jpg" },
};

pub const compound_samples = [_][]const u8{
    "sample.tsv.gz",
    "DATA.TSV.GZ",
    "photo.jpg",
    "notes.txt.gz",
    "sample-tsv.gz",
    "sample.tsv.gz.txt",
};

pub const State = struct {
    status: [128]u8 = @splat(0),
    status_len: usize = 0,
    cancels: usize = 0,
    submits: usize = 0,
    last_len: usize = 0,
    prompt_open: bool = false,
    prompt_buf: ui.TextBuffer = .{},
    prompt_session: ds.Session = .{},
    prompt_token: u64 = 0,
    file_session: ds.Session = .{},
    file_token: u64 = 0,

    pub fn deinit(d: *State) void {
        d.wipePrompt();
        d.prompt_buf.deinit();
    }

    pub fn setStatus(d: *State, msg: []const u8) void {
        const n = @min(msg.len, d.status.len);
        @memcpy(d.status[0..n], msg[0..n]);
        d.status_len = n;
    }

    pub fn statusText(d: *const State) []const u8 {
        return d.status[0..d.status_len];
    }

    fn wipePrompt(d: *State) void {
        if (d.prompt_buf.buf.items.len > 0) ds.wipe(d.prompt_buf.buf.items);
        d.prompt_buf.clear();
    }

    fn onOpen(ctx: ?*anyopaque, res: dt.OpenResult) void {
        const d: *State = @ptrCast(@alignCast(ctx.?));
        switch (res) {
            .paths => |paths| {
                var buf: [96]u8 = undefined;
                d.setStatus(std.fmt.bufPrint(&buf, "Opened {d} item(s)", .{paths.len}) catch "Opened");
            },
            .cancelled => {
                d.cancels += 1;
                d.setStatus("Cancelled file dialog");
            },
        }
    }

    fn onSave(ctx: ?*anyopaque, res: dt.SaveResult) void {
        const d: *State = @ptrCast(@alignCast(ctx.?));
        switch (res) {
            .path => d.setStatus("Saved path selected"),
            .cancelled => {
                d.cancels += 1;
                d.setStatus("Cancelled save dialog");
            },
        }
    }

    fn onPrompt(ctx: ?*anyopaque, res: dt.PromptResult) void {
        const d: *State = @ptrCast(@alignCast(ctx.?));
        switch (res) {
            .submitted => |val| {
                d.submits += 1;
                d.last_len = val.len;
                var buf: [96]u8 = undefined;
                d.setStatus(std.fmt.bufPrint(&buf, "Submitted ({d} bytes, redacted)", .{val.len}) catch "Submitted (redacted)");
            },
            .cancelled => {
                d.cancels += 1;
                d.setStatus("Cancelled");
            },
        }
    }
};

fn startOpenRecipe(d: *State, host_window: anytype, opts: dt.OpenOptions) void {
    if (comptime is_macos and @TypeOf(host_window) != ?*void) {
        if (host_window) |win| {
            nanoui.dialog.openSheet(win, opts, .{ .ctx = d, .func = State.onOpen }) catch |e| switch (e) {
                error.DialogBusy => d.setStatus("Sheet already open"),
                error.OwnerClosed => d.setStatus("Window closed"),
                else => d.setStatus("Open unavailable"),
            };
            return;
        }
    }
    d.file_token = d.file_session.beginOpen(.{ .ctx = d, .func = State.onOpen }) catch {
        d.setStatus("Dialog already active");
        return;
    };
    d.setStatus(if (opts.multiple) "Multi-select recipe ready" else "Open recipe ready");
}

fn startSaveRecipe(d: *State, host_window: anytype, opts: dt.SaveOptions) void {
    if (comptime is_macos and @TypeOf(host_window) != ?*void) {
        if (host_window) |win| {
            nanoui.dialog.saveSheet(win, opts, .{ .ctx = d, .func = State.onSave }) catch |e| switch (e) {
                error.DialogBusy => d.setStatus("Sheet already open"),
                error.OwnerClosed => d.setStatus("Window closed"),
                else => d.setStatus("Save unavailable"),
            };
            return;
        }
    }
    d.file_token = d.file_session.beginSave(.{ .ctx = d, .func = State.onSave }) catch {
        d.setStatus("Dialog already active");
        return;
    };
    d.setStatus("Save recipe ready");
}

fn cancelActive(d: *State, host_window: anytype) void {
    if (comptime is_macos and @TypeOf(host_window) != ?*void) {
        if (host_window) |win| nanoui.dialog.cancelForWindow(win);
    }
    _ = d.file_session.cancel(d.file_token);
}

pub fn view(d: *State, c: *ui.Context, host_window: anytype) void {
    const th = c.theme;
    const filter_groups = [_]dt.Filter{ dataset_filter, .{ .name = "All Files" } };
    {
        const sec = page.section(c, "Native file dialogs (open, save, multi-select, filters, cancel)");
        defer sec.end();
        const r = page.row(c);
        defer r.end();
        if (kit.button(c, "Open file", .{}).clicked)
            startOpenRecipe(d, host_window, .{ .title = "Open file" });
        if (kit.button(c, "Open multiple", .{}).clicked)
            startOpenRecipe(d, host_window, .{ .title = "Open files", .multiple = true });
        if (kit.button(c, "Open .tsv.gz", .{}).clicked)
            startOpenRecipe(d, host_window, .{ .title = "Open dataset", .filters = &filter_groups });
        if (kit.button(c, "Save file", .{}).clicked)
            startSaveRecipe(d, host_window, .{ .title = "Save dataset", .name = "sample.tsv.gz", .filters = &filter_groups });
        if (kit.button(c, "Cancel pending", .{}).clicked)
            cancelActive(d, host_window);
    }
    {
        const sec = page.section(c, "Window-owned secure prompt");
        defer sec.end();
        const r = page.row(c);
        defer r.end();
        if (kit.button(c, "Secure prompt…", .{}).clicked and !d.prompt_open) {
            d.wipePrompt();
            d.prompt_token = d.prompt_session.beginPrompt(.{ .ctx = d, .func = State.onPrompt }, true) catch d.prompt_token;
            d.prompt_open = true;
            d.prompt_buf.focus();
        }
        if (d.status_len > 0) page.note(c, d.statusText());
    }
    {
        const sec = page.section(c, "Compound-extension filter check");
        defer sec.end();
        ui.text(c, "Filter: tsv.gz, jpg  ·  dialog_types.matchesFilter", .{ .size = 12, .color = th.muted });
        const box = ui.div(c).column().wFull().maxW(460).gap(6);
        defer box.end();
        for (compound_samples) |sample| {
            ui.key(c, sample);
            const matched = dt.matchesFilter(sample, dataset_filter);
            const row = ui.div(c).row().wFull().itemsCenter().gap(10);
            defer row.end();
            ui.text(c, sample, .{ .mono = true, .size = 12.5 });
            ui.spacer(c);
            kit.tag(c, if (matched) "Match" else "No match", .{ .status = if (matched) .success else .neutral, .size = .xs });
        }
    }
    if (kit.dialog(c, "secure-prompt", &d.prompt_open, .{
        .title = "API token",
        .description = "Masked entry, excluded from accessibility values, wiped after submit or cancel.",
        .ok = "Submit",
        .cancel = "Cancel",
    })) |dlg| {
        _ = ui.textField(c, &d.prompt_buf, .{ .placeholder = "API token", .password = true, .width = .fill });
        switch (dlg.end()) {
            .ok => {
                _ = d.prompt_session.finishPromptWiped(d.prompt_token, d.prompt_buf.buf.items);
                d.prompt_buf.clear();
            },
            .cancel => {
                _ = d.prompt_session.cancel(d.prompt_token);
                d.wipePrompt();
            },
            .none => {},
        }
    }
    if (!d.prompt_open and d.prompt_session.isOpen()) {
        _ = d.prompt_session.cancel(d.prompt_token);
        d.wipePrompt();
    }
}
