//! Sendability analysis (Phase 2 of the CSP concurrency design).
//!
//! A value is *sendable* when it can safely cross a task or channel boundary
//! without dangling pointers into a caller's frame arena. LLTS has no tracing
//! GC, so:
//!   - primitives, flat scalar structs, enums, error sets are sendable;
//!   - immutable/program-lifetime data (string literals, @const globals) is sendable;
//!   - pointers (`*T`) and slices (`[]T`) are not sendable: their provenance is
//!     not part of the type, so they may borrow a frame arena;
//!   - closures are sendable only when their captures are sendable.
//!
//! This module exposes pure predicates over `ir.Type` and compiler state so the
//! front end (spawn / Chan(T).send) can reject non-sendable values at compile
//! time.

const ast = @import("../../ast/root.zig");
const path = @import("../path.zig");
const state_mod = @import("../state.zig");
const ir = @import("../typecheck/ir.zig");

const CompilerState = state_mod.CompilerState;

/// Returns true when `t` is safe to send across a task/channel boundary.
pub fn isSendable(state: *CompilerState, t: ir.Type, depth: u8) bool {
    if (depth > 8) return false;
    return switch (ir.peelDefined(t)) {
        .u1, .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64, .isize, .usize, .f32, .f64, .fsize, .bool_lit, .void, .null, .int_lit, .untyped_int, .untyped_float, .str_lit, .enum_, .enum_lit, .error_, .error_set, .error_lit, .type_ => true,
        // A pointer's provenance is not part of its type. It may point into a
        // caller's frame arena, so it cannot cross a task boundary on the
        // strength of the pointee type alone.
        .ptr => false,
        // `Shared` is the language's runtime-owned handle: its provenance is
        // the runtime by construction, so copying it is always safe. Any
        // package may use it; no declaration needs to be recognized.
        .shared => true,
        .array => |a| blk: {
            // Fixed arrays of sendable elements are sendable (copied by value).
            if (a.length) |_| {
                break :blk isSendable(state, a.elem.*, depth + 1);
            }
            // Slices (`[]T`) borrow backing storage; there is no type-level
            // proof that it is immortal/heap rather than frame-local.
            break :blk false;
        },
        .struct_ => |id| structSendable(state, id, depth + 1),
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

/// Sendability of an expression node. A string *literal* is backed by
/// program-lifetime rodata, so it is sendable even though `inferExpr`
/// materializes it to the `TString` slice type (whose provenance — frame
/// arena vs. immortal — the type does not encode). The same applies to a
/// reference to a module-level `@const` string, whose initializer is a
/// string literal recorded in `const_values`; `shadowed` reports that a
/// local binding hides that name, in which case the type check decides.
/// Runtime string values (variables, parameters, computed slices) stay
/// non-sendable.
/// Root binding name of a (possibly qualified) name path: walks member
/// objects down to the primary. Callers use this to report local shadowing
/// of the root binding for both bare and `mod.member` references.
pub fn rootBindingName(node: *const ast.Node) ?[]const u8 {
    var cur = node;
    while (cur.* == .member) cur = cur.member.object;
    if (cur.* == .primary and
        (cur.primary.kind == .identifier or cur.primary.kind == .register))
    {
        return cur.primary.name;
    }
    return null;
}

pub fn isSendableNode(state: *CompilerState, node: *const ast.Node, t: ir.Type, depth: u8, shadowed: bool) bool {
    if (node.* == .literal and node.literal.literal_type == .string) return true;
    if (!shadowed and node.* == .primary) {
        const p = node.primary;
        if (p.kind == .identifier or p.kind == .register) {
            if (state.const_values.get(p.name)) |cv| {
                if (cv == .string) return true;
            }
        }
    }
    // Module-qualified const (`B.s`): the reference stays a member node, so
    // resolve it through the same static-path resolver constant evaluation
    // uses and accept a recorded string constant under the qualified key.
    // `shadowed` (root binding is a local) keeps ordinary field accesses on
    // values excluded.
    if (!shadowed and node.* == .member) {
        if (path.tryResolveStaticPath(state, @constCast(node)) catch null) |q| {
            if (state.const_values.get(q)) |cv| {
                if (cv == .string) return true;
            }
        }
    }
    return isSendable(state, t, depth);
}

/// Returns true when `node` denotes a task closure whose captures can safely
/// cross into a worker thread. A closure value is a fat pointer to an
/// environment; the type alone does not name the capture types, so inspect the
/// registered closure literal when we have one.
pub fn isSpawnArgSendable(state: *CompilerState, node: *const ast.Node, t: ir.Type, depth: u8) bool {
    const peeled = ir.peelDefined(t);
    if (peeled != .func and peeled != .union_) return false;
    if (node.* != .function_decl) {
        // A closure held in a variable could carry arbitrary captures. Without
        // a resolved literal we cannot prove the environment is sendable.
        return false;
    }
    return enclosureSendable(state, node, depth);
}

fn enclosureSendable(state: *CompilerState, node: *const ast.Node, depth: u8) bool {
    if (depth > 8) return false;
    const info = state.closures.get(@constCast(node)) orelse return true;
    for (info.captures) |cap| {
        // A still-generic capture is checked again after instantiation.
        if (ir.involvesUnknown(cap.ir_type)) continue;
        if (!isSendable(state, cap.ir_type, depth + 1)) return false;
    }
    return true;
}

fn structSendable(state: *CompilerState, id: state_mod.DeclId, depth: u8) bool {
    if (depth > 8) return false;
    const sd = state.structDefById(id) orelse return false;
    if (sd.field_irs.count() == 0) return true;
    var it = sd.field_irs.iterator();
    while (it.next()) |entry| {
        if (!isSendable(state, entry.value_ptr.*, depth + 1)) return false;
    }
    return true;
}
