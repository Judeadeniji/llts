//! Thread pool for Go-style `spawn` (Phase 3, Path A: OS thread pool).
//!
//! Task accounting is per scope, not global. Every task runs inside its own
//! child scope: a task that spawns and then waits only waits for the tasks it
//! started, never for itself. An explicit `scope { … }` nests another counter,
//! so inner scopes can join without touching work owned by an outer scope.
const std = @import("std");

const context_mod = @import("context.zig");
const io_mod = @import("io.zig");
const test_mod = @import("test.zig");

const Context = context_mod.Context;

const allocator = std.heap.c_allocator;

pub const JobFn = *const fn () callconv(.c) void;

const Job = struct {
    fn_ptr: JobFn,
    scope: *Scope,
};

/// A structured task group. `pending` counts tasks started in this scope that
/// have not completed (including any work those tasks started themselves).
pub const Scope = struct {
    pending: std.atomic.Value(usize) = .init(0),
    parent: ?*Scope = null,
};

/// The implicit scope of the current thread (usually `main`, or a standalone
/// caller of the runtime API). Workers replace this with a stack scope while
/// they execute one job.
///
/// Heap-allocated on first use and intentionally never destroyed: a job
/// retains a pointer to its producer's implicit scope, and a detached
/// producer may exit before that job completes — `completeJob` must never
/// dereference thread-local storage whose owner thread is gone (the TLS
/// block may be unmapped or reused by an unrelated thread). One small
/// allocation per thread that ever spawns is the price of that guarantee.
threadlocal var root_scope: ?*Scope = null;
threadlocal var current_scope: ?*Scope = null;

/// Fallback implicit scope if the heap allocation fails (OOM only): shared
/// and process-lifetime, so detached completions stay memory-safe; joins
/// may then also observe other threads' implicit work.
var fallback_root_scope: Scope = .{};

fn activeScope() *Scope {
    if (current_scope) |scope| return scope;
    if (root_scope) |s| return s;
    const s = allocator.create(Scope) catch return &fallback_root_scope;
    s.* = .{};
    root_scope = s;
    return s;
}

fn waitScope(scope: *Scope) void {
    while (scope.pending.load(.acquire) != 0) {
        // Help run queued work instead of only spinning. If every worker is
        // waiting for children, a pure yield loop deadlocks: the children are
        // sitting in the queue with no free worker. Helping is restricted to
        // this scope's own (descendant) jobs: taking an unrelated job could
        // park the joining thread inside foreign work that blocks on
        // something only this thread can produce, deadlocking the join it
        // was trying to help — and it would violate the scope confinement
        // `runJob` relies on. `runJob` restores this thread's scope.
        if (takeJobForScope(scope)) |job| {
            runJob(job);
            continue;
        }
        std.Thread.yield() catch {};
    }
}

/// True when a job queued under `job_scope` belongs to `target` — its
/// scope, or a descendant scope contained (transitively) by waiting on it.
fn scopeOwnsJob(target: *Scope, job_scope: *Scope) bool {
    var s: ?*Scope = job_scope;
    while (s) |cur| {
        if (cur == target) return true;
        s = cur.parent;
    }
    return false;
}

/// Remove the oldest queued job belonging to `scope` (walking scope
/// parents), or null when none is queued. Workers use plain FIFO
/// `takeJob`; only scope joins restrict themselves this way.
fn takeJobForScope(scope: *Scope) ?Job {
    acquire();
    defer release();
    var i = queue_head;
    while (i < queue.items.len) : (i += 1) {
        if (scopeOwnsJob(scope, queue.items[i].scope)) {
            const job = queue.items[i];
            _ = queue.orderedRemove(i);
            if (queue_head >= queue.items.len) {
                queue.clearRetainingCapacity();
                queue_head = 0;
            }
            return job;
        }
    }
    return null;
}

/// Drop the consumed prefix `[0, queue_head)` so the backing array tracks
/// outstanding work rather than total traffic. Called under the lock once
/// the consumed prefix is large.
fn compactQueueLocked() void {
    if (queue_head == 0) return;
    const remaining = queue.items.len - queue_head;
    std.mem.copyForwards(Job, queue.items[0..remaining], queue.items[queue_head..]);
    queue.shrinkRetainingCapacity(remaining);
    queue_head = 0;
}

/// Remove the next job. With `block`, wait until one is available or the pool
/// shuts down; without it, return null immediately when the queue is empty.
fn takeJob(block: bool) ?Job {
    acquire();
    while (queueLen() == 0) {
        if (!block or shutdown) {
            release();
            return null;
        }
        release();
        std.Thread.yield() catch {};
        acquire();
    }
    const job = queue.items[queue_head];
    queue_head += 1;
    if (queue_head == queue.items.len) {
        queue.clearRetainingCapacity();
        queue_head = 0;
    } else if (queue_head >= 1024) {
        // Sustained backlog: without compaction the array grows with total
        // traffic even though only the tail is outstanding.
        compactQueueLocked();
    }
    release();
    return job;
}

fn runJob(job: Job) void {
    // A task gets a fresh child scope. Work it starts belongs to the task, so
    // an inner scope_wait cannot observe the task itself as pending.
    var task_scope = Scope{ .parent = job.scope };
    const prev_scope = current_scope;
    current_scope = &task_scope;
    job.fn_ptr();
    // Keep the parent scope pending until children started by this task have
    // finished too. Structured joins therefore include descendants.
    waitScope(&task_scope);
    current_scope = prev_scope;
    completeJob(job.scope);
}

fn completeJob(scope: *Scope) void {
    // Drop the global statistic first: a waiter that observes `pending == 0`
    // must not then see a stale nonzero global count.
    _ = global_pending.fetchSub(1, .release);
    _ = scope.pending.fetchSub(1, .release);
}

var mutex: std.atomic.Value(u32) = .init(0);
var queue: std.ArrayList(Job) = .empty;
var queue_head: usize = 0;
var global_pending: std.atomic.Value(usize) = .init(0);
var workers: [64]std.Thread = undefined;
var worker_count: usize = 0;
var shutdown: bool = false;

fn queueLen() usize {
    return queue.items.len - queue_head;
}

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
        const job = takeJob(true) orelse return;
        runJob(job);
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
    acquire();
    queue.clearRetainingCapacity();
    queue_head = 0;
    worker_count = 0;
    shutdown = false;
    release();
}

pub fn spawnJob(fn_ptr: JobFn) void {
    const scope = activeScope();
    acquire();
    if (worker_count == 0) {
        release();
        init(4);
        acquire();
    }
    _ = global_pending.fetchAdd(1, .monotonic);
    _ = scope.pending.fetchAdd(1, .monotonic);
    queue.append(allocator, .{ .fn_ptr = fn_ptr, .scope = scope }) catch {
        // Do not leave the scope waiting forever for a job that was never
        // queued.
        completeJob(scope);
        release();
        return;
    };
    release();
}

pub fn scopeWait() void {
    waitScope(activeScope());
}

/// Push a nested task group. Paired with `scopeEnd`, which joins it.
pub fn scopeBegin() void {
    // Parent is the *explicit* scope we are nested in, if any. The implicit
    // root scope is never installed as `current_scope`, so an outermost
    // explicit scope pops back to `null`.
    const parent = current_scope;
    const scope = allocator.create(Scope) catch {
        io_mod.failMsg("scope alloc failed") catch {};
        io_mod.exitProcess(1);
        unreachable;
    };
    scope.* = .{ .parent = parent };
    current_scope = scope;
}

/// Join every task belonging to the innermost explicit scope, then pop it.
pub fn scopeEnd() void {
    const scope = current_scope orelse return;
    waitScope(scope);
    current_scope = scope.parent;
    allocator.destroy(scope);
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

pub export fn llts_scope_begin() void {
    scopeBegin();
}

pub export fn llts_scope_end() void {
    scopeEnd();
}

pub export fn llts_pool_pending() usize {
    return global_pending.load(.acquire);
}
