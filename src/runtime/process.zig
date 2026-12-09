//! Process launch state: `argv`, captured once by the emitted entry thunk.
//!
//! Zig's start code fills `std.os.argv` before calling `main`, so the runtime
//! can snapshot it without changing the emitted entry signature. The snapshot
//! is stored in the immortal arena (program lifetime) and exposed to the
//! standard library through the `llts_args_*` C-ABI shims below. This keeps
//! process I/O out of the language core: `std/process` owns the user API.

const std = @import("std");
const context_mod = @import("context.zig");

/// Borrowed views into the C `argv` strings. Empty until `init` runs.
var saved_args: []const []const u8 = &.{};

/// Copy `init.minimal.args` into the immortal arena. Called once from `emitEntry`.
pub fn init(ctx: *context_mod.Context, process_args: std.process.Args) error{OutOfMemory}!void {
    var count: usize = 0;
    var count_it = process_args.iterate();
    while (count_it.next()) |_| count += 1;
    if (count == 0) {
        saved_args = &.{};
        return;
    }

    const raw = try ctx.allocImmortal(count * @sizeOf([]const u8), @alignOf([]const u8));
    const out: [][]const u8 = @as([*][]const u8, @ptrCast(@alignCast(raw.ptr)))[0..count];
    var it = process_args.iterate();
    var i: usize = 0;
    while (it.next()) |arg| : (i += 1) {
        out[i] = arg;
    }
    saved_args = out;
}

/// Argument vector including the program name (`argv[0]`).
pub fn args() []const []const u8 {
    return saved_args;
}

// Standard-library bridge. `std/process` declares these as `@extern "c"`
// functions. The pointer is to an array of `{ ptr, len }` pairs (LLTS
// `string`), which the LLTS side views as `[]string` with `@sliceOf` +
// `@fromBytes`.

pub export fn llts_args_ptr() ?[*]const u8 {
    if (saved_args.len == 0) return null;
    return @ptrCast(saved_args.ptr);
}

pub export fn llts_args_len() usize {
    return saved_args.len;
}

/// Total byte length of the `{ ptr, len }` records behind `llts_args_ptr`.
/// The LLTS side does not have to know the slice representation width.
pub export fn llts_args_bytes() usize {
    return saved_args.len * @sizeOf([]const u8);
}
