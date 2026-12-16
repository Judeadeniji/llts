//! Allocation facts: for every function, record whether it can add bytes to
//! the frame or immortal arena.
//!
//! The emitter uses this to decide whether a loop body needs a per-iteration
//! watermark. A call is not itself an allocation: every emitted LLTS function
//! takes its own frame mark and rewinds it on return, so a callee that never
//! allocates cannot need the caller's loop to rewind anything.
//!
//! The analysis is deliberately conservative. Anything it cannot resolve — an
//! indirect call, a native helper, a closure call, an aggregate value, an
//! address-taken local — marks the function as allocating. A false positive
//! costs one cheap watermark; a false negative would let allocations
//! accumulate across iterations.
//!
//! `CompilerState.alloc_facts` is the result: function name → may allocate.

const std = @import("std");
const ast = @import("../../ast/root.zig");
const state_mod = @import("../state.zig");
const ir = @import("../typecheck/ir.zig");

const CompilerState = state_mod.CompilerState;

const Scan = struct {
    state: *CompilerState,
    /// Set when the body (not a callee) can allocate.
    allocates: bool = false,
    /// Resolved LLTS callees; the fixpoint propagates their facts here.
    callees: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Scan) void {
        self.callees.deinit(self.state.allocator);
    }
};

/// Fill `state.alloc_facts`. Must run after typecheck (needs `call_targets`)
/// and before emission.
pub fn analyze(state: *CompilerState) !void {
    var scans = std.StringHashMap(Scan).init(state.allocator);
    defer {
        var it = scans.valueIterator();
        while (it.next()) |scan| scan.deinit();
        scans.deinit();
    }

    var fit = state.functions.iterator();
    while (fit.next()) |entry| {
        var scan = Scan{ .state = state };
        const node = entry.value_ptr.node;
        if (node.* == .function_decl) {
            scan.allocates = directAllocates(state, node.function_decl.body, &scan.callees);
        } else {
            // Externs and other non-emitted entries: stay conservative.
            scan.allocates = true;
        }
        try scans.put(state.declName(entry.key_ptr.*), scan);
    }

    // Start with direct facts, then raise any function that reaches an
    // allocating callee. The lattice only moves false → true, so recursion
    // terminates.
    var facts = std.StringHashMap(bool).init(state.allocator);
    defer facts.deinit();
    var sit = scans.iterator();
    while (sit.next()) |entry| try facts.put(entry.key_ptr.*, entry.value_ptr.allocates);

    var changed = true;
    while (changed) {
        changed = false;
        var eit = scans.iterator();
        while (eit.next()) |entry| {
            if (facts.get(entry.key_ptr.*).?) continue;
            for (entry.value_ptr.callees.items) |callee| {
                if (facts.get(callee) orelse true) {
                    try facts.put(entry.key_ptr.*, true);
                    changed = true;
                    break;
                }
            }
        }
    }

    var vit = facts.iterator();
    while (vit.next()) |entry| {
        try state.alloc_facts.put(entry.key_ptr.*, entry.value_ptr.*);
    }
}

fn recordedType(state: *CompilerState, node: *ast.Node) ?ir.Type {
    const t = state.type_ir_of_results.get(node) orelse return null;
    if (t == .unknown) return null;
    return t;
}

/// A value slot allocates when its type is not frame-free. Missing type
/// information is conservative.
fn valueAllocates(state: *CompilerState, node: *ast.Node, callees: *std.ArrayList([]const u8)) bool {
    const t = recordedType(state, node) orelse return true;
    if (!ir.isFrameFree(t)) return true;
    return directAllocates(state, node, callees);
}

/// True when `node` allocates on its own. Resolved LLTS calls only append an
/// edge; the fixpoint decides whether that callee allocates. Unresolved calls
/// are allocating now.
fn directAllocates(state: *CompilerState, node: *ast.Node, callees: *std.ArrayList([]const u8)) bool {
    // Match the emitter: any node whose recorded result is an aggregate,
    // slice, pointer, or closure occupies a frame slot.
    switch (node.*) {
        .literal, .primary => {},
        else => if (recordedType(state, node)) |t| {
            if (!ir.isFrameFree(t)) return true;
        },
    }

    switch (node.*) {
        .literal, .primary => return false,
        .error_expr => return false,
        .call => |c| {
            const target = state.call_targets.get(node) orelse state.call_targets.get(c.callee);
            if (target) |t| {
                if (!state.hasFuncExact(t.key)) return true;
                callees.append(state.allocator, t.key) catch return true;
            } else {
                // Native helper, extern, closure value, or unresolved target.
                return true;
            }
            if (directAllocates(state, c.callee, callees)) return true;
            for (c.args) |arg| if (directAllocates(state, arg, callees)) return true;
            return false;
        },
        .function_decl, .struct_init, .array_literal => return true,
        .unary => |u| {
            // Address-of needs a frame cell or an immortal box.
            if (std.mem.eql(u8, u.operator, "&")) return true;
            return directAllocates(state, u.arg, callees);
        },
        .declaration => |d| return valueAllocates(state, d.value, callees),
        .assignment => |a| {
            if (valueAllocates(state, a.right, callees)) return true;
            return directAllocates(state, a.left, callees);
        },
        .return_expr => |r| {
            if (r.return_value) |v| return valueAllocates(state, v, callees);
            return false;
        },
        .break_expr => |b| {
            if (b.value) |v| return valueAllocates(state, v, callees);
            return false;
        },
        .continue_expr => |c| {
            if (c.value) |v| return valueAllocates(state, v, callees);
            return false;
        },
        .binary => |b| return directAllocates(state, b.left, callees) or
            directAllocates(state, b.right, callees),
        .member => |m| return directAllocates(state, m.object, callees),
        .index => |ix| {
            if (directAllocates(state, ix.object, callees)) return true;
            if (ix.index) |v| if (directAllocates(state, v, callees)) return true;
            if (ix.end) |v| if (directAllocates(state, v, callees)) return true;
            return false;
        },
        .block => |b| {
            for (b.statements) |st| if (directAllocates(state, st, callees)) return true;
            return false;
        },
        .if_expr => |i| {
            if (directAllocates(state, i.condition, callees)) return true;
            if (i.pipe_value) |v| if (directAllocates(state, v, callees)) return true;
            if (directAllocates(state, i.body, callees)) return true;
            if (i.else_body) |e| return directAllocates(state, e, callees);
            return false;
        },
        .switch_expr => |sw| {
            if (directAllocates(state, sw.condition, callees)) return true;
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| if (directAllocates(state, pat, callees)) return true;
                if (directAllocates(state, prong.body, callees)) return true;
            }
            return false;
        },
        .for_expr => |f| {
            if (directAllocates(state, f.expr, callees)) return true;
            return directAllocates(state, f.body, callees);
        },
        .defer_stmt => |d| return directAllocates(state, d.body, callees),
        .try_expr => |t| return directAllocates(state, t.expression, callees),
        .unwrap_expr => |u| return directAllocates(state, u.expression, callees),
        .comptime_expr => |ce| return directAllocates(state, ce.expr, callees),
        // Unknown shape: assume it can allocate.
        else => return true,
    }
}
