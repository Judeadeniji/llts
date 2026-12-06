//! Memory primitives for emitted native code.
//!
//! Allocation sites are chosen by the emitter's copy classification: `[]byte`
//! assignment deep-copies, strings share immutable views, and arrays deep-copy
//! via Zig value semantics or emitter-driven recursion.

const std = @import("std");
const Context = @import("context.zig").Context;
const Owned = @import("context.zig").Owned;

/// Deep copy of a byte span into the frame buffer — `[]byte` value semantics
/// on assignment.
pub fn cloneBytes(ctx: *Context, src: []const u8) error{OutOfMemory}![]u8 {
    const dst = try ctx.allocFrame(src.len, 1);
    @memcpy(dst, src);
    return dst;
}

/// Copy a byte span into the immortal buffer — string literals materialised
/// at runtime (concat operands, `@as(string, …)` conversions).
pub fn cloneBytesImmortal(ctx: *Context, src: []const u8) error{OutOfMemory}![]u8 {
    const dst = try ctx.allocImmortal(src.len, 1);
    @memcpy(dst, src);
    return dst;
}

/// Shallow-copy an array's backing bytes into the frame buffer. The emitter
/// recurses for nested arrays/structs so the overall copy is deep.
pub fn cloneArrayBytes(ctx: *Context, src: []const u8) error{OutOfMemory}![]u8 {
    const dst = try ctx.allocFrame(src.len, 1);
    @memcpy(dst, src);
    return dst;
}

/// Allocate backing storage for a runtime-sized array of `count` elements of
/// `elem_size` bytes (aligned to `elem_align`). No header: the length lives in
/// the slice the emitter builds around this buffer.
pub fn allocArray(
    ctx: *Context,
    count: usize,
    elem_size: usize,
    elem_align: usize,
) error{OutOfMemory}![]u8 {
    const len = std.math.mul(usize, count, elem_size) catch return error.OutOfMemory;
    return ctx.allocFrame(len, elem_align);
}

/// Concatenate two string views into the **frame** buffer. Results do not
/// survive `leaveFrame`; returning them needs an explicit immortalize /
/// caller-owned buffer. Prefer `@concat(allocator, a, b)` or
/// `@concat(buf, a, b)`.
pub fn concat(ctx: *Context, a: []const u8, b: []const u8) error{OutOfMemory}![]const u8 {
    const total = std.math.add(usize, a.len, b.len) catch return error.OutOfMemory;
    const dst = try ctx.allocFrame(total, 1);
    @memcpy(dst[0..a.len], a);
    @memcpy(dst[a.len..], b);
    return dst;
}

/// Write `a ++ b` into a caller-provided mutable buffer. `buf.len` is the
/// capacity; returns the written prefix. Errors if `a.len + b.len > buf.len`.
pub fn concatInto(buf: []u8, a: []const u8, b: []const u8) error{OutOfMemory}![]u8 {
    const total = std.math.add(usize, a.len, b.len) catch return error.OutOfMemory;
    if (total > buf.len) return error.OutOfMemory;
    @memcpy(buf[0..a.len], a);
    @memcpy(buf[a.len..total], b);
    return buf[0..total];
}

/// Allocate and NUL-terminate an LLTS string slice in the frame buffer as a C string.
pub fn stringToCStr(ctx: *Context, src: []const u8) error{OutOfMemory}![*:0]const u8 {
    const dst = try ctx.allocFrame(src.len + 1, 1);
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    return dst[0..src.len :0].ptr;
}

/// Convert a NUL-terminated C string pointer to an LLTS string slice.
pub fn cstrToString(ptr: [*:0]const u8) []const u8 {
    return std.mem.span(ptr);
}

/// Deep-copy `src` into a binding-owned block. The token owns the storage;
/// `view` is aligned for `T` and has exactly `src.len` elements. Used for
/// loop-carried outer slices (`keep = b`), where the old value is freed by
/// `freeOwned` on the next assignment.
pub fn cloneOwned(comptime T: type, ctx: *Context, src: []const T) error{OutOfMemory}!Owned {
    const bytes = std.math.mul(usize, src.len, @sizeOf(T)) catch return error.OutOfMemory;
    const owned = try ctx.allocOwnedBytes(bytes, @alignOf(T));
    if (bytes > 0) {
        const dst: [*]T = @ptrCast(@alignCast(owned.view.ptr));
        @memcpy(dst[0..src.len], src);
    }
    return owned;
}

/// Free the value currently held by an owned binding slot. Safe to call when
/// the slot is empty; used by the emitted scope-exit defer.
pub fn freeOwned(ctx: *Context, slot: *?Owned) void {
    if (slot.*) |owned| {
        ctx.freeOwnedBytes(owned);
        slot.* = null;
    }
}
