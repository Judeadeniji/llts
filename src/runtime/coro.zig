//! Cooperative fibers (Phase 5 start): minimal M:N-free coroutine scheduler.
//! Targets x86_64/aarch64 Linux. Not yet integrated with the LLTS compiler or
//! the thread pool; usable from runtime tests and future netpoller work.
const std = @import("std");
const builtin = @import("builtin");

const FiberContext = std.Io.fiber.Context;
const FiberSwitch = std.Io.fiber.Switch;

const allocator = std.heap.c_allocator;
const netpoll_mod = @import("netpoll.zig");

fn nowNs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1_000_000_000 + @as(i64, ts.nsec);
}

pub const FiberFn = *const fn () void;

pub const Fiber = struct {
    stack: []u8,
    ctx: FiberContext,
    func: FiberFn,
    done: bool = false,
    wake_time: i64 = 0,
    wait_fd: i32 = -1,
};

var scheduler_ctx: FiberContext = undefined;
var current: ?*Fiber = null;
var fibers: std.ArrayList(*Fiber) = .empty;
var epoll_fd: i32 = -1;

fn trampoline() callconv(.naked) void {
    switch (builtin.cpu.arch) {
                .x86_64 => asm volatile (
            \\ movq %%rbp, %%rdi
            \\ xor %%ebp, %%ebp
            \\ jmp %[entry:P]
            :
            : [entry] "X" (&fiberEntry),
        ),
        .aarch64 => asm volatile (
            \\ mov x0, x29
            \\ mov x29, #0
            \\ b %[entry]
            :
            : [entry] "X" (&fiberEntry),
        ),
        else => @compileError("coro: unsupported architecture"),
    }
}

fn fiberEntry(f: *Fiber) callconv(.c) noreturn {
    f.func();
    f.done = true;
    const sw = FiberSwitch{ .old = &f.ctx, .new = &scheduler_ctx };
    _ = std.Io.fiber.contextSwitch(&sw);
    unreachable;
}

pub fn spawn(func: FiberFn) void {
    const f = allocator.create(Fiber) catch return;
    const stack_size: usize = 64 * 1024;
    const stack = allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(16), stack_size) catch {
        allocator.destroy(f);
        return;
    };
    f.* = .{ .stack = stack, .ctx = undefined, .func = func, .done = false };

    const stack_top: usize = @intFromPtr(stack.ptr) + stack.len;
    switch (builtin.cpu.arch) {
        .x86_64 => {
            f.ctx = .{ .rsp = stack_top - 8, .rbp = @intFromPtr(f), .rip = @intFromPtr(&trampoline) };
        },
        .aarch64 => {
            f.ctx = .{ .sp = stack_top, .fp = @intFromPtr(f), .pc = @intFromPtr(&trampoline) };
        },
        else => @compileError("coro: unsupported architecture"),
    }
    fibers.append(allocator, f) catch {
        allocator.free(stack);
        allocator.destroy(f);
    };
}

pub fn yield() void {
    if (current) |f| {
        const sw = FiberSwitch{ .old = &f.ctx, .new = &scheduler_ctx };
        _ = std.Io.fiber.contextSwitch(&sw);
    }
}

pub fn sleep(ms: i64) void {
    if (current) |f| {
        f.wake_time = nowNs() + ms * 1_000_000;
        const sw = FiberSwitch{ .old = &f.ctx, .new = &scheduler_ctx };
        _ = std.Io.fiber.contextSwitch(&sw);
    }
}

pub fn waitFd(fd: i32, mask: u32) void {
    if (current) |f| {
        if (epoll_fd < 0) epoll_fd = netpoll_mod.create();
        if (epoll_fd >= 0) {
            _ = netpoll_mod.add(epoll_fd, fd, mask);
        }
        f.wait_fd = fd;
        const sw = FiberSwitch{ .old = &f.ctx, .new = &scheduler_ctx };
        _ = std.Io.fiber.contextSwitch(&sw);
        // resumed: cleanup
        if (epoll_fd >= 0) {
            _ = netpoll_mod.del(epoll_fd, fd);
        }
        f.wait_fd = -1;
    }
}

pub fn run() void {
    while (true) {
        // Reap I/O readiness (non-blocking) and unblock waiting fibers.
        if (epoll_fd >= 0) {
            const n = netpoll_mod.wait(epoll_fd, 0);
            if (n > 0) {
                var ei: usize = 0;
                while (ei < @as(usize, @intCast(n))) : (ei += 1) {
                    const rfd = netpoll_mod.eventFd(ei);
                    for (fibers.items) |f| {
                        if (f.wait_fd == rfd) f.wait_fd = -1;
                    }
                }
            }
        }

        var progressed = false;
        var i: usize = 0;
        var earliest: i64 = 0;
        var have_blocked = false;
        var have_waiting = false;
        while (i < fibers.items.len) {
            const f = fibers.items[i];
            if (f.done) {
                allocator.free(f.stack);
                allocator.destroy(f);
                _ = fibers.orderedRemove(i);
                continue;
            }
            if (f.wait_fd >= 0) {
                have_waiting = true;
                i += 1;
                continue;
            }
            const now = nowNs();
            if (f.wake_time > now) {
                if (!have_blocked or f.wake_time < earliest) {
                    earliest = f.wake_time;
                    have_blocked = true;
                }
                i += 1;
                continue;
            }
            f.wake_time = 0;
            current = f;
            const sw = FiberSwitch{ .old = &scheduler_ctx, .new = &f.ctx };
            _ = std.Io.fiber.contextSwitch(&sw);
            current = null;
            progressed = true;
            i += 1;
        }
        if (fibers.items.len == 0) break;
        if (progressed) continue;
        if (have_blocked) {
            const now = nowNs();
            if (earliest > now) {
                var req = std.os.linux.timespec{ .sec = 0, .nsec = @intCast(earliest - now) };
                _ = std.os.linux.nanosleep(&req, null);
            }
            continue;
        }
        if (have_waiting and epoll_fd >= 0) {
            const n = netpoll_mod.wait(epoll_fd, 10);
            if (n > 0) {
                var ei: usize = 0;
                while (ei < @as(usize, @intCast(n))) : (ei += 1) {
                    const rfd = netpoll_mod.eventFd(ei);
                    for (fibers.items) |f| {
                        if (f.wait_fd == rfd) f.wait_fd = -1;
                    }
                }
            }
            continue;
        }
        break;
    }
    if (epoll_fd >= 0) {
        netpoll_mod.close(epoll_fd);
        epoll_fd = -1;
    }
}

pub export fn llts_coro_spawn(fn_ptr: usize) void {
    spawn(@ptrFromInt(fn_ptr));
}

pub export fn llts_coro_run() void {
    run();
}

pub export fn llts_coro_yield() void {
    yield();
}

pub export fn llts_coro_sleep(ms: i64) void {
    sleep(ms);
}

pub export fn llts_coro_wait_fd(fd: i32, mask: u32) void {
    waitFd(fd, mask);
}

var test_counter: usize = 0;

fn testFiberA() void {
    test_counter += 1;
    yield();
    test_counter += 1;
}

fn testFiberB() void {
    test_counter += 10;
    yield();
    test_counter += 10;
}

test "coro: spawn and run two fibers" {
    const stdt = @import("std");
    test_counter = 0;
    spawn(&testFiberA);
    spawn(&testFiberB);
    run();
    try stdt.testing.expectEqual(@as(usize, 22), test_counter);
}

var nested_counter: usize = 0;

fn nestedHelper() void {
    nested_counter += 1;
    yield();
    nested_counter += 1;
}

fn spawnDuringRun() void {
    spawn(&nestedHelper);
    yield();
}

test "coro: nested yield and spawn during run" {
    const stdt = @import("std");
    test_counter = 0;
    nested_counter = 0;
    spawn(&spawnDuringRun);
    run();
    try stdt.testing.expectEqual(@as(usize, 2), nested_counter);
}

var slept: bool = false;

fn sleeper() void {
    sleep(1);
    slept = true;
}

test "coro: sleep wakes fiber" {
    const stdt = @import("std");
    slept = false;
    spawn(&sleeper);
    run();
    try stdt.testing.expect(slept);
}

var io_done: bool = false;
var test_pipe_read: i32 = -1;

fn ioWaiterGlobal() void {
    waitFd(test_pipe_read, netpoll_mod.EPOLLIN);
    io_done = true;
}

fn pipeWriter() void {
    sleep(1);
    const msg = "x";
    _ = std.os.linux.write(test_pipe_write, msg.ptr, msg.len);
}

var test_pipe_write: i32 = -1;

test "coro: wait_fd wakes on pipe" {
    const stdt = @import("std");
    io_done = false;
    var fds: [2]std.os.linux.fd_t = undefined;
    _ = std.os.linux.pipe(&fds);
    test_pipe_read = fds[0];
    test_pipe_write = fds[1];
    spawn(&ioWaiterGlobal);
    spawn(&pipeWriter);
    run();
    try stdt.testing.expect(io_done);
    _ = std.os.linux.close(fds[0]);
    _ = std.os.linux.close(fds[1]);
}
