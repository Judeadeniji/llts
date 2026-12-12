//! Minimal test runner support for the generated `llts test` programs.
//!
//! `llts test` compiles every discovered test into one native program. The
//! harness (std/test) calls into here to run those tests in parallel: one
//! context per worker thread, an atomic failure flag, and a mutex around the
//! output so per-test lines never interleave.
const std = @import("std");
const context_mod = @import("context.zig");

pub const Context = context_mod.Context;

var failure: std.atomic.Value(bool) = .init(false);

var output_lock: std.atomic.Value(u32) = .init(0);

pub threadlocal var active_ctx: ?*Context = null;

pub fn activeContext() ?*Context {
    return active_ctx;
}

pub fn note_failure() void {
    failure.store(true, .release);
}

pub fn has_failure() bool {
    return failure.load(.acquire);
}

pub fn lock_output() void {
    while (output_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

pub fn unlock_output() void {
    output_lock.store(0, .release);
}

// C-ABI entry points for std/test (which cannot import the runtime module).
pub export fn llts_test_note_failure() void {
    note_failure();
}
pub export fn llts_test_has_failure() i64 {
    return if (has_failure()) 1 else 0;
}
pub export fn llts_test_lock_output() void {
    lock_output();
}
pub export fn llts_test_unlock_output() void {
    unlock_output();
}

pub fn cpuCount() i64 {
    const n = std.Thread.getCpuCount() catch 1;
    return @intCast(n);
}

pub fn runCases(total: i64, run_one: *const fn (i64) void, workers: i64) void {
    if (total <= 0) return;
    const w: usize = if (workers < 1) 1 else @intCast(workers);
    var next: std.atomic.Value(usize) = .init(0);
    const ThreadFn = struct {
        fn work(n: *std.atomic.Value(usize), tot: usize, cb: *const fn (i64) void) void {
            while (true) {
                const i = n.fetchAdd(1, .monotonic);
                if (i >= tot) return;
                var ctx = Context.init(.{}) catch return;
                active_ctx = &ctx;
                ctx.activate();
                cb(@intCast(i));
                ctx.deactivate();
                ctx.deinit();
                active_ctx = null;
            }
        }
    };
    var threads: [64]std.Thread = undefined;
    const nthreads = @min(w, 64);
    var spawned: usize = 0;
    for (0..nthreads) |_| {
        threads[spawned] = std.Thread.spawn(.{}, ThreadFn.work, .{ &next, @intCast(total), run_one }) catch break;
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    // Drain if thread creation failed.
    ThreadFn.work(&next, @intCast(total), run_one);
}
