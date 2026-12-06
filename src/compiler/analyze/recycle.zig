//! Owned-slot facts for loop-carried slice bindings.
//!
//! A loop body is normally rewound per iteration (see `runtime-memory.md`).
//! When iteration storage is stored in an outer binding (`keep = b`), the
//! emitter must not rewind: the binding would point into the rewind region and
//! be overwritten by the next iteration's clone. That leaves every iteration's
//! allocation alive until the function returns, even though only the last
//! value is reachable.
//!
//! This pass finds the cases where the value can instead be *owned* by the
//! binding: the emitter deep-copies into a binding-owned block and frees the
//! previous block on the next assignment, so memory tracks the live set rather
//! than the iteration count.
//!
//! A binding qualifies only when all of the following hold:
//!
//!   - its declared type is a slice (including `string`), and it is declared
//!     outside every loop in its function;
//!   - it is reassigned inside a loop;
//!   - its address is never taken (`addressed`/`addr_taken`), and it is never
//!     captured by a closure;
//!   - no read of it is *published*: stored into another binding, field, or
//!     array/struct literal, returned, or passed to a call that may retain it.
//!
//! Reads consumed in place (`keep[i]`, `len(keep)`, `print(keep[0..])`, and
//! arguments to known non-retaining functions) do not publish. This mirrors the
//! existing "pass downward" call rule.
//!
//! The analysis is deliberately conservative: a binding it skips keeps today's
//! behavior (no rewind, retained allocations). It never makes a published
//! binding owned, because freeing its previous value would invalidate an alias.

const std = @import("std");
const ast = @import("../../ast/root.zig");
const state_mod = @import("../state.zig");
const ir = @import("../typecheck/ir.zig");
const from_ast = @import("../typecheck/from_ast.zig");

const Decl = struct {
    node: ?*const ast.Node,
    value: ?*const ast.Node,
    name: []const u8,
    slice: bool,
    loop_depth: usize,
    scope_level: usize,
    reassigned_in_loop: bool = false,
    published: bool = false,
};

const Ctx = struct {
    state: *state_mod.CompilerState,
    allocator: std.mem.Allocator,
    scopes: std.ArrayList(std.StringHashMap(*Decl)) = .empty,
    decls: std.ArrayList(*Decl) = .empty,
    closure_bases: std.ArrayList(usize) = .empty,
    visited: std.AutoHashMap(*const ast.Node, void),

    fn init(state: *state_mod.CompilerState) Ctx {
        return .{
            .state = state,
            .allocator = state.allocator,
            .visited = std.AutoHashMap(*const ast.Node, void).init(state.allocator),
        };
    }

    fn deinit(self: *Ctx) void {
        for (self.scopes.items) |*scope| scope.deinit();
        self.scopes.deinit(self.allocator);
        for (self.decls.items) |decl| self.allocator.destroy(decl);
        self.decls.deinit(self.allocator);
        self.closure_bases.deinit(self.allocator);
        self.visited.deinit();
    }

    fn pushScope(self: *Ctx) !void {
        try self.scopes.append(self.allocator, std.StringHashMap(*Decl).init(self.allocator));
    }

    fn popScope(self: *Ctx) void {
        if (self.scopes.items.len == 0) return;
        var scope = self.scopes.pop().?;
        scope.deinit();
    }

    fn newDecl(self: *Ctx, name: []const u8, node: ?*const ast.Node, value: ?*const ast.Node, slice: bool) !*Decl {
        const decl = try self.allocator.create(Decl);
        decl.* = .{
            .node = node,
            .value = value,
            .name = name,
            .slice = slice,
            .loop_depth = 0,
            .scope_level = self.scopes.items.len,
        };
        try self.decls.append(self.allocator, decl);
        return decl;
    }

    /// The declared type of a local, preferring an explicit annotation over the
    /// inferred type of the initializer.
    fn declaredType(self: *Ctx, d: *const ast.Declaration) ?ir.Type {
        if (d.type_annotation) |ann| {
            return from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
        }
        return self.state.type_ir_of_results.get(d.value);
    }

    fn put(self: *Ctx, name: []const u8, decl: *Decl) !void {
        if (self.scopes.items.len == 0) return;
        try self.scopes.items[self.scopes.items.len - 1].put(normalize(name), decl);
    }

    fn lookup(self: *Ctx, name: []const u8) ?*Decl {
        const key = normalize(name);
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(key)) |decl| return decl;
        }
        return null;
    }

    fn inCapturedScope(self: *Ctx, decl: *Decl) bool {
        for (self.closure_bases.items) |base| {
            if (decl.scope_level <= base) return true;
        }
        return false;
    }

    // --- statements -------------------------------------------------------

    fn walkStmt(self: *Ctx, node: *const ast.Node, loop_depth: usize) anyerror!void {
        switch (node.*) {
            .declaration => |d| {
                try self.walkExpr(d.value, loop_depth);
                // The initializer is stored into the new binding; any owned
                // binding it reads becomes an alias and cannot be recycled.
                try self.publishExpr(d.value, loop_depth);
                const ty = self.declaredType(&d);
                const decl = try self.newDecl(d.name, node, d.value, byteSlice(ty));
                decl.loop_depth = loop_depth;
                try self.put(d.name, decl);
            },
            .block => |b| {
                try self.pushScope();
                defer self.popScope();
                for (b.statements) |st| try self.walkStmt(st, loop_depth);
            },
            .if_expr => |i| {
                try self.walkExpr(i.condition, loop_depth);
                if (i.pipe_value) |v| try self.walkExpr(v, loop_depth);
                try self.walkStmt(i.body, loop_depth);
                if (i.else_body) |e| try self.walkStmt(e, loop_depth);
            },
            .switch_expr => |sw| {
                try self.walkExpr(sw.condition, loop_depth);
                for (sw.prongs) |prong| {
                    for (prong.patterns) |p| try self.walkExpr(p, loop_depth);
                    try self.walkStmt(prong.body, loop_depth);
                }
            },
            .for_expr => |f| {
                try self.walkExpr(f.expr, loop_depth);
                try self.pushScope();
                defer self.popScope();
                for (f.captures) |cap| {
                    const dummy = try self.newDecl(cap.name, null, null, false);
                    try self.put(cap.name, dummy);
                }
                try self.walkStmt(f.body, loop_depth + 1);
            },
            .assignment => |a| try self.walkAssignment(&a, loop_depth),
            .return_expr => |r| {
                if (r.return_value) |v| {
                    try self.walkExpr(v, loop_depth);
                    try self.publishExpr(v, loop_depth);
                }
            },
            .break_expr => |b| {
                if (b.value) |v| {
                    try self.walkExpr(v, loop_depth);
                    try self.publishExpr(v, loop_depth);
                }
            },
            .continue_expr => |c| {
                if (c.value) |v| {
                    try self.walkExpr(v, loop_depth);
                    try self.publishExpr(v, loop_depth);
                }
            },
            .defer_stmt => |d| try self.walkStmt(d.body, loop_depth),
            .function_decl => try self.walkClosure(node),
            .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => {},
            else => try self.walkExpr(node, loop_depth),
        }
    }

    fn walkAssignment(self: *Ctx, a: *const ast.Assignment, loop_depth: usize) anyerror!void {
        if (a.left.* == .primary) {
            const p = a.left.primary;
            if (p.kind == .identifier or p.kind == .register) {
                if (self.lookup(p.name)) |decl| {
                    if (decl.slice) {
                        if (std.mem.eql(u8, a.operator, "=")) {
                            if (loop_depth > decl.loop_depth) decl.reassigned_in_loop = true;
                        } else {
                            // Compound assignment reads the old value while
                            // writing it; the owned-slot sequence cannot lower
                            // it, so leave the binding alone.
                            decl.published = true;
                        }
                    }
                }
            }
        } else {
            try self.walkPlace(a.left, loop_depth);
        }
        try self.walkExpr(a.right, loop_depth);
        try self.publishExpr(a.right, loop_depth);
    }

    /// Walk a write target's subexpressions without treating the base name as a
    /// published read: `keep[i] = x` reads the slice to find the element but
    /// does not let the view escape.
    fn walkPlace(self: *Ctx, node: *const ast.Node, loop_depth: usize) anyerror!void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind != .identifier and p.kind != .register) return;
                if (self.lookup(p.name)) |decl| {
                    if (self.inCapturedScope(decl)) decl.published = true;
                }
            },
            .member => |m| {
                try self.walkPlace(m.object, loop_depth);
                if (m.property.* != .primary) try self.walkExpr(m.property, loop_depth);
            },
            .index => |ix| {
                try self.walkPlace(ix.object, loop_depth);
                if (ix.index) |v| try self.walkExpr(v, loop_depth);
                if (ix.end) |v| try self.walkExpr(v, loop_depth);
            },
            else => try self.walkExpr(node, loop_depth),
        }
    }

    // --- expressions ------------------------------------------------------

    fn walkExpr(self: *Ctx, node: *const ast.Node, loop_depth: usize) anyerror!void {
        switch (node.*) {
            .literal => {},
            .primary => |p| {
                if (p.kind != .identifier and p.kind != .register) return;
                if (self.lookup(p.name)) |decl| {
                    if (self.inCapturedScope(decl)) decl.published = true;
                }
            },
            .binary => |b| {
                try self.walkExpr(b.left, loop_depth);
                try self.walkExpr(b.right, loop_depth);
            },
            .unary => |u| try self.walkExpr(u.arg, loop_depth),
            .assignment => |a| try self.walkAssignment(&a, loop_depth),
            .call => |c| try self.walkCall(&c, loop_depth),
            .member => |m| {
                try self.walkExpr(m.object, loop_depth);
                if (m.property.* != .primary) try self.walkExpr(m.property, loop_depth);
            },
            .index => |ix| {
                try self.walkExpr(ix.object, loop_depth);
                if (ix.index) |v| try self.walkExpr(v, loop_depth);
                if (ix.end) |v| try self.walkExpr(v, loop_depth);
            },
            .array_literal => |al| {
                for (al.elements) |e| try self.walkExpr(e, loop_depth);
            },
            .struct_init => |si| {
                if (si.type_expr) |t| try self.walkExpr(t, loop_depth);
                for (si.fields) |field| try self.walkExpr(field.value, loop_depth);
            },
            .try_expr => |t| try self.walkExpr(t.expression, loop_depth),
            .unwrap_expr => |u| try self.walkExpr(u.expression, loop_depth),
            .comptime_expr => |ce| try self.walkExpr(ce.expr, loop_depth),
            .error_expr => |e| {
                for (e.args) |arg| try self.walkExpr(arg, loop_depth);
            },
            .function_decl => try self.walkClosure(node),
            .block, .if_expr, .switch_expr, .for_expr, .return_expr, .defer_stmt, .break_expr, .continue_expr, .declaration => {
                try self.walkStmt(node, loop_depth);
            },
            else => {},
        }
    }

    fn walkCall(self: *Ctx, c: *const ast.Call, loop_depth: usize) anyerror!void {
        if (c.inline_asm != null) {
            for (c.args) |arg| try self.walkExpr(arg, loop_depth);
            return;
        }
        if (valuePreserving(c)) {
            try self.walkExpr(c.callee, loop_depth);
            for (c.args) |arg| try self.walkExpr(arg, loop_depth);
            return;
        }
        try self.walkExpr(c.callee, loop_depth);
        if (self.callMayRetain(c)) {
            for (c.args) |arg| try self.publishExpr(arg, loop_depth);
        } else {
            for (c.args) |arg| try self.walkExpr(arg, loop_depth);
        }
    }

    /// Record that `node` flows into storage that outlives the next assignment
    /// to an owned binding: another binding, a field/index, an aggregate
    /// literal, a return value, or a call that may retain it.
    fn publishExpr(self: *Ctx, node: *const ast.Node, loop_depth: usize) anyerror!void {
        switch (node.*) {
            .literal => {},
            .primary => |p| {
                if (p.kind != .identifier and p.kind != .register) return;
                if (self.lookup(p.name)) |decl| decl.published = true;
            },
            .call => |c| {
                if (c.inline_asm != null) {
                    for (c.args) |arg| try self.walkExpr(arg, loop_depth);
                    return;
                }
                if (valuePreserving(&c)) {
                    // `@as(string, keep)` is a value-preserving view of the
                    // same storage, so the operand is published too.
                    try self.walkExpr(c.callee, loop_depth);
                    for (c.args) |arg| try self.publishExpr(arg, loop_depth);
                    return;
                }
                if (self.callMayRetain(&c)) {
                    try self.walkExpr(c.callee, loop_depth);
                    for (c.args) |arg| try self.publishExpr(arg, loop_depth);
                } else {
                    try self.walkCall(&c, loop_depth);
                }
            },
            .binary => |b| {
                try self.publishExpr(b.left, loop_depth);
                try self.publishExpr(b.right, loop_depth);
            },
            .unary => |u| try self.publishExpr(u.arg, loop_depth),
            .member => |m| {
                try self.publishExpr(m.object, loop_depth);
                if (m.property.* != .primary) try self.walkExpr(m.property, loop_depth);
            },
            .index => |ix| {
                try self.publishExpr(ix.object, loop_depth);
                if (ix.index) |v| try self.walkExpr(v, loop_depth);
                if (ix.end) |v| try self.walkExpr(v, loop_depth);
            },
            .array_literal => |al| {
                for (al.elements) |e| try self.publishExpr(e, loop_depth);
            },
            .struct_init => |si| {
                if (si.type_expr) |t| try self.walkExpr(t, loop_depth);
                for (si.fields) |field| try self.publishExpr(field.value, loop_depth);
            },
            .try_expr => |t| try self.publishExpr(t.expression, loop_depth),
            .unwrap_expr => |u| try self.publishExpr(u.expression, loop_depth),
            .comptime_expr => |ce| try self.publishExpr(ce.expr, loop_depth),
            .error_expr => |e| {
                for (e.args) |arg| try self.publishExpr(arg, loop_depth);
            },
            .function_decl => try self.walkClosure(node),
            .assignment => |a| try self.walkAssignment(&a, loop_depth),
            .block, .if_expr, .switch_expr, .for_expr, .return_expr, .defer_stmt, .break_expr, .continue_expr, .declaration => {
                // A branch/block used as a value publishes whatever its arms
                // reference; walking it as a statement marks those reads.
                try self.walkStmt(node, loop_depth);
            },
            else => {},
        }
    }

    fn callMayRetain(self: *Ctx, c: *const ast.Call) bool {
        if (valuePreserving(c)) return false;
        if (builtinNonRetaining(c)) return false;
        // A resolved LLTS callee borrows its arguments ("pass downward").
        if (self.state.call_targets.get(@constCast(c.callee)) != null) return false;
        if (c.callee.* == .primary) {
            const p = c.callee.primary;
            if ((p.kind == .identifier or p.kind == .register) and self.state.functions.contains(p.name)) return false;
        }
        return true;
    }

    // --- closures ---------------------------------------------------------

    fn walkClosure(self: *Ctx, node: *const ast.Node) anyerror!void {
        if (node.* != .function_decl) return;
        if (self.visited.contains(node)) return;
        try self.visited.put(node, {});
        const f = node.function_decl;

        const base = self.scopes.items.len;
        try self.closure_bases.append(self.allocator, base);
        defer _ = self.closure_bases.pop();

        try self.pushScope();
        defer self.popScope();
        if (f.params.* == .params) {
            for (f.params.params.params) |param| {
                const dummy = try self.newDecl(param.name, null, null, false);
                try self.put(param.name, dummy);
            }
        }
        try self.walkStmt(f.body, 0);
    }

    // --- entry point ------------------------------------------------------

    fn analyzeFunction(self: *Ctx, f: *const ast.FunctionDecl) !void {
        if (self.visited.contains(f.body)) return;
        try self.visited.put(f.body, {});
        try self.pushScope();
        defer self.popScope();
        if (f.params.* == .params) {
            for (f.params.params.params) |param| {
                const dummy = try self.newDecl(param.name, null, null, false);
                try self.put(param.name, dummy);
            }
        }
        try self.walkStmt(f.body, 0);
    }

    fn finish(self: *Ctx) !void {
        for (self.decls.items) |decl| {
            const node = decl.node orelse continue;
            const value = decl.value orelse continue;
            if (!decl.slice or !decl.reassigned_in_loop or decl.published) continue;
            if (self.state.addressed_decls.contains(value)) continue;
            if (self.state.addr_taken_decls.contains(value)) continue;
            try self.state.owned_decls.put(node, {});
        }
    }
};

fn normalize(name: []const u8) []const u8 {
    if (name.len > 0 and name[0] == '$') return name[1..];
    return name;
}

fn byteSlice(ty: ?ir.Type) bool {
    const t = ty orelse return false;
    return switch (ir.peelDefined(t)) {
        .array => |a| a.length == null and switch (ir.peelDefined(a.elem.*)) {
            .u8 => true,
            else => false,
        },
        else => false,
    };
}

fn builtinNonRetaining(c: *const ast.Call) bool {
    if (c.callee.* != .primary) return false;
    const p = c.callee.primary;
    if (p.kind != .identifier and p.kind != .register) return false;
    const name = p.name;
    // `print`/`len` consume their arguments for the duration of the call.
    return std.mem.eql(u8, name, "print") or std.mem.eql(u8, name, "len");
}

fn valuePreserving(c: *const ast.Call) bool {
    if (c.callee.* != .primary) return false;
    const p = c.callee.primary;
    if (p.kind != .identifier and p.kind != .register) return false;
    const name = p.name;
    return std.mem.eql(u8, name, "@as") or
        std.mem.eql(u8, name, "@constCast") or
        std.mem.eql(u8, name, "@alignCast") or
        std.mem.eql(u8, name, "@ptrCast");
}

pub fn analyze(state: *state_mod.CompilerState, doc: *ast.Document) !void {
    _ = doc;
    var ctx = Ctx.init(state);
    defer ctx.deinit();

    try ctx.pushScope();
    defer ctx.popScope();

    var it = state.functions.valueIterator();
    while (it.next()) |def| {
        if (def.node.* != .function_decl) continue;
        try ctx.analyzeFunction(&def.node.function_decl);
    }
    var cit = state.closures.valueIterator();
    while (cit.next()) |info| {
        if (info.node.* != .function_decl) continue;
        try ctx.analyzeFunction(&info.node.function_decl);
    }

    try ctx.finish();
}
