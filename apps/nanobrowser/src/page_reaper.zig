//! Persistent background reaper for retired `Page`s whose main-thread GPU,
//! font, timer, and JIT/TLS resources have already been detached.
const std = @import("std");
const Page = @import("page.zig").Page;

pub const PageReaper = struct {
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    head: ?*Page = null,
    stopping: bool = false,
    thread: ?std.Thread = null,

    /// Enqueues an already-detached `Page` for off-thread destruction.
    /// Must only be called from the browser's main thread.
    pub fn submit(r: *PageReaper, page: *Page) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        r.mu.lockUncancelable(io);
        page.reap_next = r.head;
        r.head = page;
        if (r.thread == null and !r.stopping) {
            r.thread = std.Thread.spawn(.{}, workerMain, .{r}) catch null;
            if (r.thread == null) {
                const batch = r.head;
                r.head = null;
                r.mu.unlock(io);
                drainList(batch);
                return;
            }
        }
        r.cv.signal(io);
        r.mu.unlock(io);
    }

    fn workerMain(r: *PageReaper) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        r.mu.lockUncancelable(io);
        while (true) {
            if (r.head) |batch| {
                r.head = null;
                r.mu.unlock(io);
                drainList(batch);
                r.mu.lockUncancelable(io);
                continue;
            }
            if (r.stopping) break;
            r.cv.waitUncancelable(io, &r.mu);
        }
        r.mu.unlock(io);
    }

    fn drainList(head: ?*Page) void {
        var it = head;
        while (it) |p| {
            const next = p.reap_next;
            p.reap_next = null;
            p.finishFreeOffThread();
            it = next;
        }
    }

    /// Signals the persistent reaper worker to exit, joins it, and drains any remaining pages.
    pub fn deinit(r: *PageReaper) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        r.mu.lockUncancelable(io);
        r.stopping = true;
        r.cv.broadcast(io);
        const t = r.thread;
        r.thread = null;
        r.mu.unlock(io);
        if (t) |th| th.join();
        r.mu.lockUncancelable(io);
        const rem = r.head;
        r.head = null;
        r.mu.unlock(io);
        drainList(rem);
    }
};
