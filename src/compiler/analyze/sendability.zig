//! Sendability analysis (Phase 2 of the CSP concurrency design).
//!
//! A value is *sendable* when it can safely cross a task or channel boundary
//! without dangling pointers into a caller's frame arena. LLTS has no tracing
//! GC, so:
//!   - primitives, flat scalar structs, enums, error sets are sendable;
//!   - immutable/program-lifetime data (string literals, @const globals) is sendable;
//!   - pointers (`*T`) and slices (`[]T`) are sendable only when they do not
//!     borrow from a frame arena (i.e. they point at immortal/heap/foreign storage);
//!   - closures are sendable only when their captures are sendable.
//!
//! This module exposes pure predicates over `ir.Type` and compiler state so the
//! front end (spawn / Chan(T).send) can reject non-sendable values at compile
//! time. No syntax depends on it yet.

const std = @import("std");
const state_mod = @import("../state.zig");
const ir = @import("../typecheck/ir.zig");

const CompilerState = state_mod.CompilerState;

/// Returns true when `t` is safe to send across a task/channel boundary.
pub fn isSendable(state: *CompilerState, t: ir.Type, depth: u8) bool {
    if (depth > 8) return false;
    return switch (ir.peelDefined(t)) {
        .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64, .isize, .usize,
        .f32, .f64, .fsize, .bool, .bool_lit, .void, .null,
        .int_lit, .untyped_int, .untyped_float, .str_lit, .enum_, .enum_lit,
        .error_, .error_set, .error_lit, .type_ => true,
        .ptr => |p| blk: {
            // A pointer is sendable only if its pointee is sendable and does
            // not borrow frame storage. We cannot prove frame-independence
            // from the type alone, so pointers are conservatively non-sendable
            // unless the pointee is a primitive/immortal-eligible type.
            break :blk isSendable(state, p.*, depth + 1) and !pointsIntoFrame(p.*);
        },
        .array => |a| blk: {
            // Fixed arrays of sendable elements are sendable (copied by value).
            if (a.length != null) {
                break :blk isSendable(state, a.elem.*, depth + 1);
            }
            // Slices (`[]T`) borrow backing storage; conservatively non-sendable
            // unless the element type is a primitive (immortal string slices).
            break :blk isPrimitive(ir.peelDefined(a.elem.*));
        },
        .struct_ => |name| structSendable(state, name, depth + 1),
        .tuple => |items| blk: {
            for (items) |it| if (!isSendable(state, it, depth + 1)) break :blk false;
            break :blk true;
        },
        .shape => |fields| blk: {
            for (fields) |f| if (!isSendable(state, f.ty, depth + 1)) break :blk false;
            break :blk true;
        },
        .union_ => |arms| blk: {
            for (arms) |arm| if (!isSendable(state, arm, depth + 1)) break :blk false;
            break :blk true;
        },
        .func => false, // function values are not sendable across tasks
        .c_str => true,
        else => false,
    };
}

fn isPrimitive(t: ir.Type) bool {
    return switch (t) {
        .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64, .isize, .usize,
        .f32, .f64, .fsize, .bool, .bool_lit, .void, .null,
        .int_lit, .untyped_int, .untyped_float, .str_lit, .enum_, .enum_lit,
        .error_, .error_set, .error_lit, .type_, .c_str => true,
        else => false,
    };
}

fn pointsIntoFrame(t: ir.Type) bool {
    // Conservative: slices and pointers are assumed frame-backed unless proven
    // otherwise. Primitive slices (strings) are handled by isSendable's array
    // branch before reaching here.
    return switch (ir.peelDefined(t)) {
        .array => |a| a.length == null,
        .ptr => true,
        else => false,
    };
}

fn structSendable(state: *CompilerState, name: []const u8, depth: u8) bool {
    if (depth > 8) return false;
    const sd = state.structs.get(name) orelse return false;
    if (sd.field_irs.count() == 0) return true;
    var it = sd.field_irs.iterator();
    while (it.next()) |entry| {
        if (!isSendable(state, entry.value_ptr.*, depth + 1)) return false;
    }
    return true;
}
EOF
echo written