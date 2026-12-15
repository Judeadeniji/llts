//! LLTS Runtime — native support library for emitted Zig code.
//!
//! Typed Zig API only: no dynamic `Value`, no dispatch tables. The width table
//! (`widths.zig`, re-exported by `src/compiler/widths.zig`) is shared with the
//! front end so numeric semantics cannot drift.
//!
//! Substrates:
//!   * `context` — two-buffer bump heap (frame + immortal) with fixed
//!     capacity and stable pointers, plus the LLTS shadow call stack.
//!   * `mem`     — allocation/clone/join primitives.
//!   * `arith`   — arithmetic/bitwise/comparison ops with exact traps.
//!   * `err`     — LLTS error values (`error(code)`).
//!   * `print`   — value formatting and `print(...)`.
//!   * `io`      — minimal fd writes + trap reporting + process exit.
//!   * `trace`   — shadow-stack frames and trace formatting.
//!
//! Native traps are LLTS-owned: the runtime prints the diagnostic and the
//! shadow call stack, then the emitted `main` glue exits 1. Zig never panics
//! or reports an LLTS failure.
const std = @import("std");

const context_mod = @import("context.zig");
const io_mod = @import("io.zig");
const mem_mod = @import("mem.zig");
const arith_mod = @import("arith.zig");
const err_mod = @import("err.zig");
const print_mod = @import("print.zig");
const process_mod = @import("process.zig");
const widths_mod = @import("widths.zig");
const trace_mod = @import("trace.zig");
const test_mod = @import("test.zig");
const chan_mod = @import("chan.zig");
const pool_mod = @import("pool.zig");
const coro_mod = @import("coro.zig");
const netpoll_mod = @import("netpoll.zig");

pub const Context = context_mod.Context;
pub const FrameMark = context_mod.Context.FrameMark;
pub const FunctionMark = context_mod.Context.FunctionMark;
pub const Owned = context_mod.Owned;
pub const context = context_mod;
pub const io = io_mod;
pub const mem = mem_mod;
pub const arith = arith_mod;
pub const err = err_mod;
pub const print = print_mod;
pub const process = process_mod;
pub const widths = widths_mod;
pub const trace = trace_mod;
pub const test_runner = test_mod;
pub const chan = chan_mod;
pub const pool = pool_mod;
pub const coro = coro_mod;
pub const netpoll = netpoll_mod;

// Retain concurrency runtime exports even when generated code only calls them
// via `extern fn` (which does not reference the `rt` module's fields).
comptime {
    _ = chan_mod.llts_chan_create;
    _ = chan_mod.llts_chan_is_closed;
    _ = chan_mod.llts_chan_len;
    _ = chan_mod.llts_chan_cap;
    _ = chan_mod.llts_chan_select_recv;
    _ = chan_mod.llts_chan_select_recv_try;
    _ = pool_mod.llts_pool_spawn;
    _ = pool_mod.llts_scope_begin;
    _ = pool_mod.llts_scope_end;
    _ = coro_mod.llts_coro_spawn;
    _ = netpoll_mod.llts_netpoll_create;
}

pub const Width = widths_mod.Width;

// Error values.
pub const Error = err_mod.Error;

// Shadow-stack diagnostics.
pub const ShadowStack = trace_mod.ShadowStack;
pub const Frame = trace_mod.Frame;
pub const Site = trace_mod.Site;

// Trap reporting (message + shadow stack), shared by all runtime primitives.
pub const fail = io_mod.fail;
pub const failMsg = io_mod.failMsg;
pub const panicMsg = io_mod.panicMsg;
pub const exitProcess = io_mod.exitProcess;

/// First-class function and dynamic closure representation (16-byte fat pointer).
pub fn Closure(comptime CallFn: type) type {
    return struct {
        env: ?*anyopaque,
        call: CallFn,
    };
}

test {
    // Keep the whole runtime tree compiling (and its tests discovered).
    std.testing.refAllDecls(@This());
    _ = @import("context.zig");
    _ = @import("io.zig");
    _ = @import("mem.zig");
    _ = @import("arith.zig");
    _ = @import("err.zig");
    _ = @import("print.zig");
    _ = @import("widths.zig");
    _ = @import("trace.zig");
    _ = @import("test.zig");
    _ = @import("chan.zig");
    _ = @import("pool.zig");
    _ = @import("coro.zig");
    _ = @import("netpoll.zig");
}
