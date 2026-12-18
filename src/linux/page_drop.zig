//! Linux GTK 3 & GTK 4 host file-drop interception for WebKitGTK `Page`,
//! sharing `page_drop.Session` routing, epoch cancellation, and URI filtering.
const std = @import("std");
const gtk = @import("gtk.zig");
const page_drop = @import("../page_drop.zig");

const Obj = *anyopaque;
const Widget = gtk.Widget;

const dnd = @import("drop_gtk.zig");

/// Host drop hook state embedded inside `page_webkitgtk.Page`.
pub fn State(comptime PageType: type) type {
    return struct {
        controller: ?Obj = null,
        view: ?*Widget = null,
        signals: [4]c_ulong = .{ 0, 0, 0, 0 },
        pending_epoch: ?u64 = null,
        pending_x: f64 = 0,
        pending_y: f64 = 0,

        pub fn attach(self: *@This(), page: *PageType, view: *Widget) void {
            if (!page.drop_session.isEnabled() or !dnd.ensureLoaded()) return;
            self.view = view;
            if (gtk.v4) {
                const target = dnd.newTarget4() orelse return;
                dnd.v4_api.gtk_drop_target_set_preload(target, 1);
                gtk.v4api.gtk_event_controller_set_propagation_phase(target, 1); // GTK_PHASE_CAPTURE
                self.signals[0] = gtk.api.g_signal_connect_data(target, "enter", @ptrCast(&onEnter4), page, null, 0);
                self.signals[1] = gtk.api.g_signal_connect_data(target, "motion", @ptrCast(&onMotion4), page, null, 0);
                self.signals[2] = gtk.api.g_signal_connect_data(target, "leave", @ptrCast(&onLeave4), page, null, 0);
                self.signals[3] = gtk.api.g_signal_connect_data(target, "drop", @ptrCast(&onDrop4), page, null, 0);
                gtk.v4api.gtk_widget_add_controller(view, target);
                self.controller = target;
            } else {
                if (dnd.v3_api.gtk_drag_dest_get_target_list(view) != null) {
                    dnd.v3_api.gtk_drag_dest_add_uri_targets(view);
                }
                self.signals[0] = gtk.api.g_signal_connect_data(view, "drag-motion", @ptrCast(&onMotion3), page, null, 0);
                self.signals[1] = gtk.api.g_signal_connect_data(view, "drag-leave", @ptrCast(&onLeave3), page, null, 0);
                self.signals[2] = gtk.api.g_signal_connect_data(view, "drag-drop", @ptrCast(&onDrop3), page, null, 0);
                self.signals[3] = gtk.api.g_signal_connect_data(view, "drag-data-received", @ptrCast(&onData3), page, null, 0);
            }
        }

        pub fn detach(self: *@This()) void {
            const target: ?Obj = if (gtk.v4) self.controller else if (self.view) |w| @ptrCast(w) else null;
            if (target) |inst| {
                for (&self.signals) |*id| {
                    if (id.* != 0) gtk.api.g_signal_handler_disconnect(inst, id.*);
                    id.* = 0;
                }
            }
            if (gtk.v4) {
                if (self.controller) |ctl| if (self.view) |w| gtk.v4api.gtk_widget_remove_controller(w, ctl);
            }
            self.controller = null;
            self.view = null;
            self.pending_epoch = null;
        }

        fn handleOffer4(target: Obj, x: f64, y: f64, page: *PageType, phase: page_drop.Phase) c_uint {
            if (page.queue.dead or !page.drop_session.isEnabled()) return 0;
            var arena: std.heap.ArenaAllocator = .init(page.queue.gpa);
            defer arena.deinit();
            const urls = dnd.extractUrls4(arena.allocator(), dnd.v4_api.gtk_drop_target_get_value(target));
            page.enterDrop();
            defer page.leaveDrop();
            const dec = page.drop_session.onOffer(phase, x, y, urls, true);
            if (page.queue.dead) return 0;
            return switch (dec) {
                .host => 1, // GDK_ACTION_COPY
                .reject => 0,
                .webview => blk: {
                    dnd.v4_api.gtk_drop_target_reject(target);
                    break :blk 0;
                },
            };
        }

        fn onEnter4(target: Obj, x: f64, y: f64, data: ?*anyopaque) callconv(.c) c_uint {
            return handleOffer4(target, x, y, @ptrCast(@alignCast(data)), .enter);
        }

        fn onMotion4(target: Obj, x: f64, y: f64, data: ?*anyopaque) callconv(.c) c_uint {
            return handleOffer4(target, x, y, @ptrCast(@alignCast(data)), .update);
        }

        fn onLeave4(_: Obj, data: ?*anyopaque) callconv(.c) void {
            const page: *PageType = @ptrCast(@alignCast(data));
            if (page.queue.dead) return;
            page.enterDrop();
            defer page.leaveDrop();
            page.drop_session.onExit();
        }

        fn onDrop4(_: Obj, value: ?*const anyopaque, x: f64, y: f64, data: ?*anyopaque) callconv(.c) c_int {
            const page: *PageType = @ptrCast(@alignCast(data));
            if (page.queue.dead or !page.drop_session.isEnabled()) return 0;
            if (page.drop_session.decision != .host) {
                page.enterDrop();
                defer page.leaveDrop();
                if (page.drop_session.decision == .webview) page.drop_session.finishWebviewDrop() else page.drop_session.onExit();
                return 0;
            }
            var arena: std.heap.ArenaAllocator = .init(page.queue.gpa);
            defer arena.deinit();
            const urls = dnd.extractUrls4(arena.allocator(), value);
            page.enterDrop();
            defer page.leaveDrop();
            return if (page.drop_session.deliverDrop(null, x, y, urls)) 1 else 0;
        }

        fn onMotion3(widget: *Widget, ctx: Obj, x: c_int, y: c_int, time: u32, data: ?*anyopaque) callconv(.c) c_int {
            const page: *PageType = @ptrCast(@alignCast(data));
            if (page.queue.dead or !page.drop_session.isEnabled()) return 0;
            const phase: page_drop.Phase = if (page.drop_session.active) .update else .enter;
            page.enterDrop();
            defer page.leaveDrop();
            const has_files = dnd.v3_api.gtk_drag_dest_find_target(widget, ctx, null) != null;
            const dec = page.drop_session.onOffer(phase, @floatFromInt(x), @floatFromInt(y), &.{}, has_files);
            if (page.queue.dead) return 1;
            switch (dec) {
                .webview => return 0,
                .host => {
                    dnd.v3_api.gdk_drag_status(ctx, 2, time); // GDK_ACTION_COPY (GTK 3)
                    dnd.common.g_signal_stop_emission_by_name(widget, "drag-motion");
                    return 1;
                },
                .reject => {
                    dnd.v3_api.gdk_drag_status(ctx, 0, time);
                    dnd.common.g_signal_stop_emission_by_name(widget, "drag-motion");
                    return 1;
                },
            }
        }

        fn onLeave3(widget: *Widget, _: Obj, _: u32, data: ?*anyopaque) callconv(.c) void {
            const page: *PageType = @ptrCast(@alignCast(data));
            if (page.queue.dead or !page.drop_session.active) return;
            if (page.drop_session.decision != .webview) dnd.common.g_signal_stop_emission_by_name(widget, "drag-leave");
            // GTK 3 also emits drag-leave just before drag-drop. Keep the
            // chosen route until onDrop3 handles that same event.
            if (gtk.v3.gtk_get_current_event()) |event| {
                defer gtk.v3.gdk_event_free(event);
                if (gtk.api.gdk_event_get_event_type(event) == gtk.drop_start) return;
            }
            page.enterDrop();
            defer page.leaveDrop();
            page.drop_session.onExit();
        }

        fn onDrop3(widget: *Widget, ctx: Obj, x: c_int, y: c_int, time: u32, data: ?*anyopaque) callconv(.c) c_int {
            const page: *PageType = @ptrCast(@alignCast(data));
            if (page.queue.dead or !page.drop_session.isEnabled()) return 0;
            if (!page.drop_session.active) {
                page.drop_session.active_epoch = 0;
                dnd.v3_api.gtk_drag_finish(ctx, 0, 0, time);
                dnd.common.g_signal_stop_emission_by_name(widget, "drag-drop");
                return 1;
            }
            if (page.drop_session.decision == .webview) {
                page.drop_session.finishWebviewDrop();
                return 0;
            }
            const target = dnd.v3_api.gtk_drag_dest_find_target(widget, ctx, null);
            if (page.drop_session.decision == .reject or target == null) {
                page.enterDrop();
                defer page.leaveDrop();
                page.drop_session.onExit();
                dnd.v3_api.gtk_drag_finish(ctx, 0, 0, time);
                dnd.common.g_signal_stop_emission_by_name(widget, "drag-drop");
                return 1;
            }
            const tok = page.drop_session.beginAsyncDrop() orelse {
                dnd.v3_api.gtk_drag_finish(ctx, 0, 0, time);
                dnd.common.g_signal_stop_emission_by_name(widget, "drag-drop");
                return 1;
            };
            page.drop_gtk.pending_epoch = tok;
            page.drop_gtk.pending_x = @floatFromInt(x);
            page.drop_gtk.pending_y = @floatFromInt(y);
            dnd.common.g_signal_stop_emission_by_name(widget, "drag-drop");
            dnd.v3_api.gtk_drag_get_data(widget, ctx, target, time);
            return 1;
        }

        fn onData3(widget: *Widget, ctx: Obj, _: c_int, _: c_int, sel_data: Obj, _: c_uint, time: u32, data: ?*anyopaque) callconv(.c) void {
            const page: *PageType = @ptrCast(@alignCast(data));
            const tok = page.drop_gtk.pending_epoch orelse return;
            const px = page.drop_gtk.pending_x;
            const py = page.drop_gtk.pending_y;
            page.drop_gtk.pending_epoch = null;
            dnd.common.g_signal_stop_emission_by_name(widget, "drag-data-received");
            if (page.queue.dead) {
                dnd.v3_api.gtk_drag_finish(ctx, 0, 0, time);
                return;
            }
            var arena: std.heap.ArenaAllocator = .init(page.queue.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const urls = dnd.readUrls3(a, sel_data);
            page.enterDrop();
            defer page.leaveDrop();
            const ok = page.drop_session.deliverDrop(tok, px, py, urls);
            dnd.v3_api.gtk_drag_finish(ctx, if (ok) 1 else 0, 0, time);
        }
    };
}
