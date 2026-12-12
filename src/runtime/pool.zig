//! Thread pool for Go-style `spawn` (Phase 3, Path A: OS thread pool).
const std = @import("std");

const context_mod = @import("context.zig");
const test_mod = @import("test.zig");

const Context = context_mod.Context;

const allocator = std.heap.c_allocator;

pub const JobFn = *const fn () callconv(.c) void;

const Job = struct { fn_ptr: JobFn };

var mutex: std.atomic.Value(u32) = .init(0);
var queue: std.ArrayList(Job) = .empty;
var pending: usize = 0;
var workers: [64]std.Thread = undefined;
var worker_count: usize = 0;
var shutdown: bool = false;

fn acquire() void {
    while (mutex.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.Thread.yield() catch {};
    }
}

fn release() void {
    mutex.store(0, .release);
}

fn workerLoop() void {
    var ctx = Context.init(.{ .allocator = std.heap.c_allocator }) catch return;
    test_mod.active_ctx = &ctx;
    ctx.activate();
    defer {
        ctx.deactivate();
        ctx.deinit();
        test_mod.active_ctx = null;
    }
    while (true) {
        acquire();
        while (queue.items.len == 0 and !shutdown) {
            release();
            std.Thread.yield() catch {};
            acquire();
        }
        if (shutdown and queue.items.len == 0) {
            release();
            return;
        }
        const job = queue.orderedRemove(0);
        release();
        job.fn_ptr();
        acquire();
        if (pending > 0) pending -= 1;
        release();
    }
}

pub fn init(n: usize) void {
    acquire();
    if (worker_count > 0) {
        release();
        return;
    }
    const w = @min(n, 64);
    var i: usize = 0;
    while (i < w) : (i += 1) {
        workers[i] = std.Thread.spawn(.{}, workerLoop, .{}) catch break;
        worker_count += 1;
    }
    release();
}

pub fn deinit() void {
    acquire();
    shutdown = true;
    release();
    var i: usize = 0;
    while (i < worker_count) : (i += 1) {
        workers[i].join();
    }
    worker_count = 0;
    shutdown = false;
}

pub fn spawnJob(fn_ptr: JobFn) void {
    acquire();
    if (worker_count == 0) {
        release();
        init(4);
        acquire();
    }
    queue.append(allocator, .{ .fn_ptr = fn_ptr }) catch {
        release();
        return;
    };
    pending += 1;
    release();
}

pub fn scopeWait() void {
    while (true) {
        acquire();
        const busy = pending > 0 or queue.items.len > 0;
        release();
        if (!busy) return;
        std.Thread.yield() catch {};
    }
}

pub export fn llts_pool_init(n: usize) void {
    init(n);
}

pub export fn llts_pool_deinit() void {
    deinit();
}

pub export fn llts_pool_spawn(fn_ptr: usize) void {
    spawnJob(@ptrFromInt(fn_ptr));
}

pub export fn spawn(fn_ptr: usize) void {
    spawnJob(@ptrFromInt(fn_ptr));
}

pub export fn llts_pool_scope_wait() void {
    scopeWait();
}

pub export fn scope_wait() void {
    scopeWait();
}

pub export fn llts_pool_pending() usize {
    acquire();
    defer release();
    return pending + queue.items.len;
}