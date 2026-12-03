const std = @import("std");
const ast = @import("../../ast/root.zig");
const emit = @import("../emit.zig");
const scope = @import("../scope.zig");
const state_mod = @import("../state.zig");
const literal = @import("literal.zig");
const binary = @import("binary.zig");
const assign = @import("assign.zig");
const call = @import("call.zig");
const aggregate = @import("aggregate.zig");
const path = @import("path.zig");
const control = @import("../stmt/control.zig");
const const_eval = @import("../const_eval.zig");
const compile_errors = @import("../../errors/compile.zig");
const types = @import("../typecheck/from_ast.zig");
const ir = @import("../typecheck/ir.zig");

const CompilerState = state_mod.CompilerState;

pub fn compileExpression(state: *CompilerState, node: *ast.Node) anyerror!void {
    const loc = node.loc();
    emit.noteLoc(state, loc.line, loc.column, loc.path);
    switch (node.*) {
        .literal => |*l| try literal.compileLiteral(state, l),
        .primary => |*p| try compilePrimary(state, p, node),
        .binary => |*b| try binary.compileBinary(state, b),
        .unary => |*u| try binary.compileUnary(state, u),
        .assignment => |*a| try assign.compileAssignment(state, a),
        .call => |*c| try call.compileCall(state, c, node),
        .member => |*m| try aggregate.compileMember(state, m, node),
        .index => |*i| try aggregate.compileIndex(state, i),
        .array_literal => |*a| try aggregate.compileArray(state, a),
        .struct_init => |*s| try aggregate.compileStructInit(state, node, s),
        .try_expr => |*t| try aggregate.compileTry(state, t),
        .unwrap_expr => |*u| try compileUnwrap(state, u),
        .error_expr => |*e| try aggregate.compileError(state, e),
        .if_expr => |*i| try control.compileIfValue(state, node, i),
        .switch_expr => |*s| try control.compileSwitchValue(state, s),
        .block => |*b| try control.compileBlockValue(state, b),
        .comptime_expr => |*ce| try compileComptime(state, ce),
        else => {},
    }
}

/// `x.?` — optional unwrap. The value is passed through `__unwrapNull`, which
/// faults when it is absent; typechecking has already rejected unwrapping a
/// non-optional value.
fn compileUnwrap(state: *CompilerState, u: *const ast.UnwrapExpr) !void {
    try emit.emitNameGet(state, .OP_GET_GLOBAL, "__unwrapNull");
    try compileExpression(state, u.expression);
    try emit.emitCall(state, 1);
}

fn compileComptime(state: *CompilerState, ce: *const ast.ComptimeExpr) !void {
    const cval = try const_eval.evalExpr(state, null, ce.expr);
    if (cval) |v| {
        try const_eval.emitConstValue(state, v);
        return;
    }
    if (ce.expr.* != .block) {
        // Not statically evaluable — fall back to ordinary runtime codegen.
        try compileExpression(state, ce.expr);
        return;
    }
    return compile_errors.compileFailFmt(state, "@comptime block could not be evaluated at compile time", .{});
}

fn compilePrimary(state: *CompilerState, prim: *const ast.Primary, node: *ast.Node) !void {
    if (try path.tryResolveStaticPath(state, node)) |static_path| {
        if (state.functions.contains(static_path)) {
            try emit.emitNameGet(state, .OP_GET_FUNCTION, static_path);
        } else if (std.mem.endsWith(u8, static_path, ".lls")) {
            try emit.emitNameGet(state, .OP_GET_MODULE, static_path);
        } else {
            try emit.emitNameGet(state, .OP_GET_GLOBAL, static_path);
        }
        return;
    }
    if (prim.kind != .identifier and prim.kind != .register) return;
    if (state.functions.contains(prim.name) or state.chunk.functions.contains(prim.name)) {
        try emit.emitNameGet(state, .OP_GET_FUNCTION, prim.name);
        return;
    }
    if (std.mem.indexOf(u8, prim.name, "::") != null and state.typedefs.contains(prim.name) and scope.resolveLocal(state, prim.name) == -1) {
        var arena = std.heap.ArenaAllocator.init(state.allocator);
        defer arena.deinit();
        const t = try types.parseDisplayType(state, .{ .allocator = arena.allocator() }, prim.name, null);
        try emit.emitString(state, try ir.displayTypeAlloc(arena.allocator(), t));
        return;
    }
    try scope.resolveVariable(state, prim.name);
}
