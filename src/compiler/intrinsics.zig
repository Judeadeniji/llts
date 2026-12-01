const std = @import("std");
const ast = @import("../ast/root.zig");
const state_mod = @import("state.zig");
const CompilerState = state_mod.CompilerState;

const typecheck_root = @import("typecheck/root.zig");
const ir = @import("typecheck/ir.zig");
const from_ast = @import("typecheck/from_ast.zig");

const emit = @import("emit.zig");
const expr = @import("expr/root.zig");
const aggregate = @import("expr/aggregate.zig");
const path = @import("expr/path.zig");
const modules = @import("modules.zig");
const compile_errors = @import("../errors/compile.zig");
const scope = @import("scope.zig");

const layout = @import("layout.zig");
const widths = @import("widths.zig");

pub const Intrinsic = enum {
    import,
    @"asm",
    typeOf,
    isError,
    sizeOf,
    alignOf,
    zeroed,
    nameOf,
    fieldCount,
    fieldName,
    fieldType,
    fieldOffset,
    as,
    new,
    addrOf,
    concat,
    sliceOf,
    bytesOf,
    fromBytes,
    ptrFromInt,
    memcpy,
    memset,
};

const intrinsics = std.StaticStringMap(Intrinsic).initComptime(.{
    .{ "@import", .import },
    .{ "@asm", .@"asm" },
    .{ "@typeOf", .typeOf },
    .{ "@isError", .isError },
    .{ "@sizeOf", .sizeOf },
    .{ "@alignOf", .alignOf },
    .{ "@zeroed", .zeroed },
    .{ "@nameOf", .nameOf },
    .{ "@fieldCount", .fieldCount },
    .{ "@fieldName", .fieldName },
    .{ "@fieldType", .fieldType },
    .{ "@fieldOffset", .fieldOffset },
    .{ "@as", .as },
    // Legacy bytecode/VM compatibility only. The native emitter rejects
    // `@new`; allocation will return as an ordinary standard-library facility.
    .{ "@new", .new },
    .{ "@addrOf", .addrOf },
    .{ "@concat", .concat },
    .{ "@sliceOf", .sliceOf },
    .{ "@bytesOf", .bytesOf },
    .{ "@fromBytes", .fromBytes },
    .{ "@ptrFromInt", .ptrFromInt },
    .{ "@memcpy", .memcpy },
    .{ "@memset", .memset },
});

pub fn match(callee: []const u8) ?Intrinsic {
    return intrinsics.get(callee);
}

pub const Arity = union(enum) {
    exact: u8,
    range: struct { min: u8, max: u8 },
};

pub fn arity(intr: Intrinsic) Arity {
    return switch (intr) {
        .import => .{ .exact = 1 },
        .@"asm" => .{ .exact = 1 },
        .typeOf => .{ .exact = 1 },
        .isError => .{ .exact = 1 },
        .sizeOf => .{ .exact = 1 },
        .alignOf => .{ .exact = 1 },
        .zeroed => .{ .exact = 1 },
        .nameOf => .{ .exact = 1 },
        .fieldCount => .{ .exact = 1 },
        .fieldName => .{ .exact = 2 },
        .fieldType => .{ .exact = 2 },
        .fieldOffset => .{ .exact = 2 },
        .as => .{ .exact = 2 },
        .new => .{ .range = .{ .min = 2, .max = 3 } },
        .addrOf => .{ .exact = 1 },
        .concat => .{ .exact = 3 },
        .sliceOf => .{ .exact = 2 },
        .bytesOf => .{ .exact = 1 },
        .fromBytes => .{ .exact = 2 },
        .ptrFromInt => .{ .exact = 2 },
        .memcpy => .{ .exact = 2 },
        .memset => .{ .exact = 2 },
    };
}

pub fn checkArity(state: *CompilerState, intr: Intrinsic, name: []const u8, got: usize) !void {
    const a = arity(intr);
    switch (a) {
        .exact => |e| {
            if (got != e) {
                return compile_errors.compileFailFmt(state, "{s} expects exactly {d} argument(s)", .{ name, e });
            }
        },
        .range => |r| {
            if (got < r.min or got > r.max) {
                return compile_errors.compileFailFmt(state, "{s} expects between {d} and {d} arguments", .{ name, r.min, r.max });
            }
        },
    }
}

pub fn typecheck(state: *CompilerState, env: *typecheck_root.Env, ta: ir.TypeAlloc, intr: Intrinsic, call_node: *ast.Node, c: *const ast.Call) !ir.Type {
    const name = c.callee.primary.name;
    if (intr == .@"asm" and c.inline_asm != null) {
        return typecheckExtendedAsm(state, env, ta, call_node, c);
    }
    try checkArity(state, intr, name, c.args.len);

    switch (intr) {
        .import => {
            const arg = c.args[0];
            const arg_type = try typecheck_root.inferExpr(state, env, ta, arg);
            try typecheck_root.requireAssign(state, arg_type, ir.TString, "@import path");
            if (arg.* != .literal or arg.literal.literal_type != .string) return ir.TUnknown;
            const from = if (state.diag_path.len > 0) state.diag_path else state.chunk.file;
            const key = modules.resolveImportKey(state, from, arg.literal.value) catch return ir.TUnknown;
            const mod_val = try std.fmt.allocPrint(state.allocator, "module:{s}", .{key});
            try state.owned.append(state.allocator, mod_val);
            return .{ .struct_ = mod_val };
        },
        .@"asm" => {
            const template = c.args[0];
            if (template.* != .literal or template.literal.literal_type != .string) {
                return compile_errors.compileFailFmt(state, "@asm expects a string literal template", .{});
            }
            return ir.TVoid;
        },
        .isError => {
            _ = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            return ir.TBool;
        },
        .typeOf => {
            const arg = c.args[0];
            const denoted: ir.Type = if (isTypeValueNode(state, env, arg)) blk: {
                _ = try denotedType(state, env, ta, arg);
                break :blk ir.TType;
            } else blk: {
                const t = try typecheck_root.inferExpr(state, env, ta, arg);
                if (t == .unknown) try requireKnownIdentifier(state, env, arg);
                break :blk t;
            };
            try state.type_of_results.put(call_node, try typecheck_root.ownDisplay(state, denoted));
            try state.type_ir_of_results.put(call_node, denoted);
            try recordTypeValue(state, call_node, denoted);
            return ir.TType;
        },
        .sizeOf => {
            const arg = c.args[0];
            if (isTypeValueNode(state, env, arg)) {
                const t = try denotedType(state, env, ta, arg);
                const size = (try layout.sizeOfType(state, t)) orelse {
                    const d = try typecheck_root.ownDisplay(state, t);
                    return compile_errors.compileFailFmt(state, "@sizeOf: type '{s}' has no static size", .{d});
                };
                try state.size_of_results.put(call_node, size);
            } else {
                const t = try typecheck_root.inferExpr(state, env, ta, arg);
                if (try layout.sizeOfType(state, t)) |size| {
                    try state.size_of_results.put(call_node, size);
                } else if (try staticTypeArgSize(state, arg)) |size| {
                    try state.size_of_results.put(call_node, size);
                }
            }
            return ir.TInt;
        },
        .alignOf => {
            const arg = c.args[0];
            if (isTypeValueNode(state, env, arg)) {
                const t = try denotedType(state, env, ta, arg);
                const al = try layout.alignOfType(state, t);
                try state.align_of_results.put(call_node, al);
            } else {
                const t = try typecheck_root.inferExpr(state, env, ta, arg);
                const al = try layout.alignOfType(state, t);
                try state.align_of_results.put(call_node, al);
            }
            return ir.TInt;
        },
        .zeroed => {
            const arg = c.args[0];
            if (!isTypeValueNode(state, env, arg)) {
                // Evaluate the operand so an undefined name reports itself rather
                // than a misleading "expects a type" error.
                _ = try typecheck_root.inferExpr(state, env, ta, arg);
                return compile_errors.compileFailFmt(state, "@zeroed expects a type argument", .{});
            }
            const t = try denotedType(state, env, ta, arg);
            try checkZeroable(state, t);
            try ensureZeroLayout(state, t);
            try state.zeroed_results.put(call_node, t);
            return t;
        },
        .fieldCount, .fieldName, .fieldType, .fieldOffset => {
            return try typecheckFieldIntrinsic(state, env, ta, intr, call_node, c);
        },
        .nameOf => {
            const arg_type = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const peeled = ir.peelDefined(arg_type);
            const plan: state_mod.NameOfPlan = switch (peeled) {
                .enum_lit => |e| .{ .fold = e.variant },
                .enum_ => |ename| blk: {
                    // `@nameOf(Color)` — bare enum type used as argument: fold to its name.
                    // `@nameOf(someVar)` — runtime enum value: emit a dispatch table.
                    if (isBareName(c.args[0], ename)) break :blk .{ .decl_name = ename };
                    break :blk .{ .enum_type = ename };
                },
                .error_lit => |e| .{ .fold = e.variant },
                .error_set => |ename| blk: {
                    // `@nameOf(IoError)` — bare error set type: fold to its name.
                    // `@nameOf(err)` — runtime error value: emit OP_ERROR_NAME.
                    if (isBareName(c.args[0], ename)) break :blk .{ .decl_name = ename };
                    break :blk .error_code;
                },
                .error_ => .error_code,
                else => blk: {
                    // For any other type, try to extract a static declaration name
                    // from the argument AST node itself.
                    if (tryResolveNameOfDecl(state, c.args[0])) |decl_name| {
                        break :blk .{ .decl_name = decl_name };
                    }
                    const disp = try typecheck_root.ownDisplay(state, arg_type);
                    return compile_errors.compileFailFmt(state, "@nameOf expects an enum, error, or named declaration, got '{s}'", .{disp});
                },
            };
            try state.name_of_plans.put(call_node, plan);
            return ir.TString;
        },
        .as => {
            return try typecheckCast(state, env, ta, c.args[0], c.args[1]);
        },
        .concat => {
            // `@concat(dest, a, b)` — `dest` is an allocator placeholder (like
            // `@new`) or a `*[]byte` buffer. Operands are stringified like the
            // old VM `+` (ints/bools/etc. render, then join). Result is `[]byte`.
            _ = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const a_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            const b_t = try typecheck_root.inferExpr(state, env, ta, c.args[2]);
            if (a_t == .void or a_t == .type_ or a_t == .never) {
                const d = try typecheck_root.ownDisplay(state, a_t);
                return compile_errors.compileFailFmt(state, "@concat cannot stringify '{s}'", .{d});
            }
            if (b_t == .void or b_t == .type_ or b_t == .never) {
                const d = try typecheck_root.ownDisplay(state, b_t);
                return compile_errors.compileFailFmt(state, "@concat cannot stringify '{s}'", .{d});
            }
            return ir.TString;
        },
        .sliceOf => {
            const ptr_t = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const count_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            if (ir.isUntypedNumeric(count_t)) {
                try typecheck_root.requireAssignFrom(state, count_t, ir.TInt, "@sliceOf count", c.args[1]);
            } else if (!ir.isInteger(ir.peelDefined(count_t))) {
                const d = try typecheck_root.ownDisplay(state, count_t);
                return compile_errors.compileFailFmt(state, "@sliceOf count must be an integer, got '{s}'", .{d});
            }
            const pointee = slicePointee(ptr_t) orelse {
                const d = try typecheck_root.ownDisplay(state, ptr_t);
                return compile_errors.compileFailFmt(state, "@sliceOf expects a pointer, got '{s}'", .{d});
            };
            return try ta.arrayType(pointee, null, false);
        },
        .bytesOf => {
            const src_t = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const p = ir.peelDefined(src_t);
            if (p != .array) {
                const d = try typecheck_root.ownDisplay(state, src_t);
                return compile_errors.compileFailFmt(state, "@bytesOf expects a slice or array, got '{s}'", .{d});
            }
            // A byte slice is already the answer; everything else (including a
            // fixed `[N]T` array, whose bytes are borrowed in place) becomes
            // `[]u8` over the same storage.
            if (p.array.elem.* == .u8 and p.array.length == null) return src_t;
            return try ta.arrayType(ir.TByte, null, p.array.is_const);
        },
        .fromBytes => {
            const arg = c.args[0];
            if (!isTypeValueNode(state, env, arg)) {
                _ = try typecheck_root.inferExpr(state, env, ta, arg);
                return compile_errors.compileFailFmt(state, "@fromBytes expects a type argument", .{});
            }
            const t = try denotedType(state, env, ta, arg);
            const src_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            const p = ir.peelDefined(src_t);
            if (p != .array or p.array.length != null or p.array.elem.* != .u8) {
                const d = try typecheck_root.ownDisplay(state, src_t);
                return compile_errors.compileFailFmt(state, "@fromBytes expects a byte slice, got '{s}'", .{d});
            }
            const size = (try layout.sizeOfType(state, t)) orelse {
                const d = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@fromBytes: type '{s}' has no static size", .{d});
            };
            if (size == 0) {
                const d = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@fromBytes: type '{s}' has zero size", .{d});
            }
            return try ta.arrayType(t, null, p.array.is_const);
        },
        .ptrFromInt => {
            const arg = c.args[0];
            if (!isTypeValueNode(state, env, arg)) {
                _ = try typecheck_root.inferExpr(state, env, ta, arg);
                return compile_errors.compileFailFmt(state, "@ptrFromInt expects a type argument", .{});
            }
            const t = try denotedType(state, env, ta, arg);
            if (slicePointee(t) == null) {
                const d = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@ptrFromInt expects a pointer type, got '{s}'", .{d});
            }
            const addr_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            if (ir.isUntypedNumeric(addr_t)) {
                try typecheck_root.requireAssignFrom(state, addr_t, ir.TInt, "@ptrFromInt address", c.args[1]);
            } else if (!ir.isInteger(ir.peelDefined(addr_t))) {
                const d = try typecheck_root.ownDisplay(state, addr_t);
                return compile_errors.compileFailFmt(state, "@ptrFromInt address must be an integer, got '{s}'", .{d});
            }
            return t;
        },
        .memcpy => {
            const dst_t = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const src_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            const dst = try bufferForWrite(state, dst_t, "@memcpy destination");
            const src_p = ir.peelDefined(src_t);
            if (src_p != .array) {
                const d = try typecheck_root.ownDisplay(state, src_t);
                return compile_errors.compileFailFmt(state, "@memcpy expects a slice or array source, got '{s}'", .{d});
            }
            if (dst.array.length != null and src_p.array.length != null and
                dst.array.length.? != src_p.array.length.?)
            {
                const dd = try typecheck_root.ownDisplay(state, dst_t);
                const sd = try typecheck_root.ownDisplay(state, src_t);
                return compile_errors.compileFailFmt(state, "@memcpy needs matching lengths, got '{s}' and '{s}'", .{ dd, sd });
            }
            if (!ir.typeEquals(dst.array.elem.*, src_p.array.elem.*)) {
                const de = try typecheck_root.ownDisplay(state, dst.array.elem.*);
                const se = try typecheck_root.ownDisplay(state, src_p.array.elem.*);
                return compile_errors.compileFailFmt(state, "@memcpy needs identical element types, got '{s}' and '{s}'", .{ de, se });
            }
            return ir.TVoid;
        },
        .memset => {
            const dst_t = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const dst = try bufferForWrite(state, dst_t, "@memset destination");
            const val_t = try typecheck_root.inferExpr(state, env, ta, c.args[1]);
            try typecheck_root.requireAssignFrom(state, val_t, dst.array.elem.*, "@memset value", c.args[1]);
            return ir.TVoid;
        },
        .new => {
            _ = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            const v = c.args[1];
            if (c.args.len == 3) _ = try typecheck_root.inferExpr(state, env, ta, c.args[2]);
            const base: ir.Type = switch (v.*) {
                .array_type, .union_type, .intersection_type, .pointer_type, .func_type, .tuple_type, .shape_type => blk: {
                    try resolveTypeExprs(state, env, ta, v);
                    break :blk try from_ast.typeFromAst(v, state, ta);
                },
                .call => blk: {
                    if (!from_ast.isTypeCall(state, v)) break :blk try typecheck_root.inferExpr(state, env, ta, v);
                    try resolveTypeExprs(state, env, ta, v);
                    break :blk try from_ast.typeFromAst(v, state, ta);
                },
                .primary => |p| blk: {
                    if (p.kind == .identifier) {
                        if (std.mem.eql(u8, p.name, "string") or std.mem.eql(u8, p.name, "[]byte")) {
                            break :blk ir.TString;
                        }
                        if (state.structs.contains(p.name) or state.enums.contains(p.name) or state.typedefs.contains(p.name)) {
                            break :blk try from_ast.typeFromAst(v, state, ta);
                        }
                        const named = ir.namedType(p.name);
                        if (named != .struct_) break :blk named;
                    }
                    break :blk try typecheck_root.inferExpr(state, env, ta, v);
                },
                .member => blk: {
                    // Qualified struct type (`mod.Type`).
                    if (from_ast.resolveStructName(state, v)) |sn| {
                        if (state.structs.contains(sn) or state.typedefs.contains(sn)) {
                            break :blk ir.namedType(sn);
                        }
                    }
                    break :blk try typecheck_root.inferExpr(state, env, ta, v);
                },
                else => try typecheck_root.inferExpr(state, env, ta, v),
            };
            // Arena/heap allocation always yields a pointer handle (`*T`), matching
            // `@new(a, Point)` → `*Point`. Arrays / `[]T` / `[]byte` / shapes too.
            if (base == .struct_ or base == .defined or base == .array or base == .tuple or base == .shape)
                return try ta.ptrType(base);
            if (base == .ptr) return base;
            return base;
        },
        .addrOf => {
            const t = try typecheck_root.inferExpr(state, env, ta, c.args[0]);
            if (ir.involvesUnknown(t)) return ir.TInt;
            if (ir.optionalPayload(t) != null) {
                return compile_errors.compileFailFmt(state, "@addrOf does not accept optionals; unwrap first", .{});
            }
            // Any pointer binding already denotes storage, so its address is
            // the address it holds — including `*scalar` from `&local`.
            if (t == .ptr) return ir.TInt;
            const pointee = t;
            // `@addrOf` on a non-pointer value yields the byte address of the
            // aggregate's storage; it is not how `**T` out-pointers are formed.
            if (!ir.isAggregateBacked(pointee)) {
                const d = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@addrOf requires an aggregate or *T, got '{s}'", .{d});
            }
            return ir.TInt;
        },
    }
}

pub fn compile(state: *CompilerState, intr: Intrinsic, node: *ast.Node, c: *const ast.Call) !void {
    const name = c.callee.primary.name;
    if (intr == .@"asm" and c.inline_asm != null) {
        return compile_errors.compileFailFmt(state, "Extended @asm is only supported by the native backend", .{});
    }
    // We assume arity was checked in typecheck, but we can assert or just check again.
    // In debug builds we could assert. For now let's just do it.
    try checkArity(state, intr, name, c.args.len);

    switch (intr) {
        .import => {
            // side-effect import or bound import; in Phase 1 this might not be called directly
            // since parser still splits @import, but for uniformity we add it.
            // Do nothing if it's just a call, or we could compile the arg.
            try expr.compileExpression(state, c.args[0]);
            try emit.emitOp(state, .OP_POP);
        },
        .@"asm" => {
            return compile_errors.compileFailFmt(state, "@asm is only supported by the native backend", .{});
        },
        .sliceOf, .bytesOf, .fromBytes, .ptrFromInt, .memcpy, .memset => {
            return compile_errors.compileFailFmt(state, "{s} is only supported by the native backend", .{name});
        },
        .isError => {
            try expr.compileExpression(state, c.args[0]);
            try emit.emitOp(state, .OP_IS_ERROR);
        },
        .typeOf => {
            // Purely static: the operand is never evaluated.
            try emit.emitString(state, state.type_of_results.get(node) orelse "unknown");
        },
        .sizeOf => {
            if (state.size_of_results.get(node)) |size| {
                try emit.emitConstant(state, .{ .i64 = size });
                return;
            }
            if (try staticTypeArgSize(state, c.args[0])) |size| {
                try emit.emitConstant(state, .{ .i64 = size });
                return;
            }

            if (from_ast.resolveType(state, c.args[0])) |type_name| {
                if (from_ast.lookupStruct(state, type_name)) |sd| {
                    try expr.compileExpression(state, c.args[0]);
                    try emit.emitOp(state, .OP_POP);
                    try emit.emitConstant(state, .{ .i64 = sd.size });
                    return;
                }
            }

            try expr.compileExpression(state, c.args[0]);
            try emit.emitOp(state, .OP_SIZEOF);
        },
        .alignOf => {
            if (state.align_of_results.get(node)) |al| {
                try emit.emitConstant(state, .{ .i64 = al });
                return;
            }
            if (from_ast.resolveType(state, c.args[0])) |type_name| {
                if (from_ast.lookupStruct(state, type_name)) |sd| {
                    try expr.compileExpression(state, c.args[0]);
                    try emit.emitOp(state, .OP_POP);
                    try emit.emitConstant(state, .{ .i64 = sd.alignment });
                    return;
                }
            }
            try emit.emitConstant(state, .{ .i64 = 8 });
        },
        .zeroed => {
            const t = state.zeroed_results.get(node) orelse {
                return compile_errors.compileFailFmt(state, "Internal error: @zeroed missing type", .{});
            };
            try emitZeroValue(state, t);
        },
        .fieldCount => {
            const n = state.field_count_results.get(node) orelse 0;
            try emit.emitConstant(state, .{ .i64 = n });
        },
        .fieldName => {
            const field_name = state.field_name_results.get(node) orelse "";
            try emit.emitString(state, field_name);
        },
        .fieldType => {
            const disp = state.type_call_results.get(node) orelse "unknown";
            try emit.emitString(state, disp);
        },
        .fieldOffset => {
            const off = state.field_offset_results.get(node) orelse 0;
            try emit.emitConstant(state, .{ .i64 = off });
        },
        .nameOf => {
            const plan = state.name_of_plans.get(node) orelse {
                return compile_errors.compileFailFmt(state, "Internal error: @nameOf missing type plan", .{});
            };
            switch (plan) {
                .fold => |spelling| {
                    try expr.compileExpression(state, c.args[0]);
                    try emit.emitOp(state, .OP_POP);
                    try emit.emitString(state, spelling);
                },
                .enum_type => |ename| try compileNameOfEnum(state, ename, c.args[0]),
                .error_code => {
                    try expr.compileExpression(state, c.args[0]);
                    try emit.emitOp(state, .OP_ERROR_NAME);
                },
                .decl_name => |spelling| {
                    // Pure type names (enum, struct, typedef, error_set) have no runtime
                    // representation — skip evaluation and emit the name directly.
                    // For actual runtime declarations (vars, functions) evaluate-and-pop
                    // to preserve any side-effects in the expression.
                    const arg = c.args[0];
                    const is_type_name = arg.* == .primary and
                        arg.primary.kind == .identifier and
                        (state.enums.contains(arg.primary.name) or
                            state.structs.contains(arg.primary.name) or
                            state.typedefs.contains(arg.primary.name) or
                            state.error_sets.contains(arg.primary.name));
                    if (!is_type_name) {
                        try expr.compileExpression(state, arg);
                        try emit.emitOp(state, .OP_POP);
                    }
                    try emit.emitString(state, spelling);
                },
            }
        },
        .as => {
            try compileCast(state, c.args[0], c.args[1]);
        },
        .concat => {
            // Bytecode: evaluate dest for effect (allocator / buffer), then
            // string-add the two operands. Native emits a real frame/buffer path.
            try expr.compileExpression(state, c.args[0]);
            try emit.emitOp(state, .OP_POP);
            try expr.compileExpression(state, c.args[1]);
            try expr.compileExpression(state, c.args[2]);
            try emit.emitOp(state, .OP_STRING_ADD);
        },
        .new => {
            try aggregate.compileNew(state, c);
        },
        .addrOf => {
            try expr.compileExpression(state, c.args[0]);
            try emit.emitOp(state, .OP_ADDR_OF);
        },
    }
}

fn typecheckExtendedAsm(
    state: *CompilerState,
    env: *typecheck_root.Env,
    ta: ir.TypeAlloc,
    call_node: *ast.Node,
    c: *const ast.Call,
) !ir.Type {
    const spec = c.inline_asm.?;
    if (c.args.len == 0) {
        return compile_errors.compileFailFmt(state, "Extended @asm requires a result type", .{});
    }
    try resolveTypeExprs(state, env, ta, c.args[0]);
    const result_type = try from_ast.typeFromAst(c.args[0], state, ta);
    if (result_type == .unknown or result_type == .type_ or result_type == .never) {
        return compile_errors.compileFailFmt(
            state,
            "@asm result must be a concrete runtime type",
            .{},
        );
    }
    try validateAsmOperandSize(state, result_type, "<result>");

    var return_outputs: usize = 0;
    for (spec.outputs) |output| {
        if (output.return_type) |return_display| {
            return_outputs += 1;
            const declared = try from_ast.parseDisplayType(state, ta, return_display, null);
            if (!ir.typeEquals(ir.peelDefined(declared), ir.peelDefined(result_type))) {
                return compile_errors.compileFailFmt(
                    state,
                    "@asm return output type '{s}' does not match declared result type '{s}'",
                    .{ return_display, try typecheck_root.ownDisplay(state, result_type) },
                );
            }
            continue;
        }
        const index = output.arg_index orelse {
            return compile_errors.compileFailFmt(state, "Invalid @asm output operand", .{});
        };
        const target = c.args[index];
        if (!isAsmOutputPlace(target)) {
            return compile_errors.compileFailFmt(state, "@asm output must target a mutable place", .{});
        }
        if (env.anyConstPlaceRoot(target)) |name| {
            return compile_errors.compileFailFmt(state, "@asm cannot write to constant '{s}'", .{name});
        }
        const target_type = try typecheck_root.inferExpr(state, env, ta, target);
        try validateAsmOperandSize(state, target_type, output.name);
    }
    for (spec.inputs) |input| {
        const input_type = try typecheck_root.inferExpr(state, env, ta, c.args[input.arg_index]);
        try validateAsmOperandSize(state, input_type, input.name);
    }

    if (result_type == .void) {
        if (return_outputs != 0) {
            return compile_errors.compileFailFmt(state, "void @asm cannot declare a return output", .{});
        }
    } else if (return_outputs != 1) {
        return compile_errors.compileFailFmt(
            state,
            "non-void @asm requires exactly one '(-> Type)' output",
            .{},
        );
    }
    _ = call_node;
    return result_type;
}

fn isAsmOutputPlace(node: *ast.Node) bool {
    return switch (node.*) {
        .primary => |p| p.kind == .identifier or p.kind == .register,
        .member, .index => true,
        else => false,
    };
}

/// Validate that an `@asm` operand or result fits within machine register constraints.
/// On 64-bit architectures, general-purpose register operands are at most 8 bytes.
/// Aggregates (e.g. slices `[]byte` which are 16-byte ptr+len structs, or multi-field structs)
/// cannot be passed by value in a register constraint and must be referenced via a pointer `*T` using `&`.
fn validateAsmOperandSize(state: *CompilerState, t: ir.Type, name: []const u8) !void {
    const size = (try asmOperandSize(state, t)) orelse return;
    if (size <= 8) return;
    const d = try typecheck_root.ownDisplay(state, t);
    return compile_errors.compileFailFmt(
        state,
        "operand '{s}' has type '{s}' ({d} bytes); register operands must be at most 8 bytes; pass a pointer with '&'",
        .{ name, d, size },
    );
}

/// Static byte size for an `@asm` operand. Slices/strings are pointer + length
/// (16 bytes); the layout helper reports these as scalar handles, so handle
/// aggregate widths here before falling back to it.
fn asmOperandSize(state: *CompilerState, t: ir.Type) !?i64 {
    return switch (ir.peelDefined(t)) {
        .u1, .bool_lit => 1,
        .i8, .u8 => 1,
        .i16, .u16 => 2,
        .i32, .u32, .f32 => 4,
        .i64, .u64, .f64, .isize, .usize, .fsize, .int_lit, .untyped_int, .untyped_float, .enum_, .enum_lit, .error_, .error_set, .error_lit, .ptr, .func, .str_lit => 8,
        .null, .void => 0,
        .array => |a| blk: {
            const len = a.length orelse break :blk 16;
            const elem_size = (try asmOperandSize(state, a.elem.*)) orelse break :blk null;
            break :blk @as(i64, @intCast(len)) * elem_size;
        },
        .tuple => |elems| blk: {
            var total: i64 = 0;
            for (elems) |e| {
                const elem_size = (try asmOperandSize(state, e)) orelse break :blk null;
                total += elem_size;
            }
            break :blk total;
        },
        .struct_ => |name| blk: {
            if (state.enums.contains(name)) break :blk 8;
            if (from_ast.lookupStruct(state, name)) |sd| break :blk @as(i64, @intCast(sd.size));
            break :blk 8;
        },
        else => blk: {
            const size = try layout.sizeOfType(state, t);
            break :blk if (size) |s| @as(i64, s) else null;
        },
    };
}

/// Emit-time `@sizeOf` for a bare type argument the typechecker did not visit.
pub fn staticTypeArgSize(state: *CompilerState, node: *ast.Node) !?i32 {
    const is_type = switch (node.*) {
        .pointer_type, .array_type, .union_type, .intersection_type, .func_type, .tuple_type, .shape_type => true,
        .primary => |p| p.kind == .identifier and scope.resolveLocal(state, p.name) == -1 and
            !state.global_vars.contains(p.name) and isTypeName(state, p.name),
        .member => (try path.tryResolveStaticPath(state, node)) != null and !isEnumOrErrorMember(state, node),
        else => false,
    };
    if (!is_type) return null;
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const t = from_ast.typeFromAst(node, state, ta) catch return null;
    return try layout.sizeOfType(state, t);
}

/// `Enum.Variant` / `ErrorSet.Member` in expression position is a value, not a type.
fn isEnumOrErrorMember(state: *CompilerState, node: *ast.Node) bool {
    if (node.* != .member or node.member.property.* != .primary) return false;
    const prop = node.member.property.primary.name;
    if (from_ast.resolveEnumName(state, node.member.object)) |ename| {
        if (state.enums.get(ename)) |ed| return ed.variants.contains(prop);
    }
    if (from_ast.resolveErrorSetName(state, node.member.object)) |esname| {
        if (state.error_sets.get(esname)) |ed| return ed.variants.contains(prop);
    }
    return false;
}

/// A node used as a `type` value: a type-returning call or a bare type expression.
pub fn isTypeValueNode(state: *CompilerState, env: *typecheck_root.Env, node: *ast.Node) bool {
    return from_ast.isTypeCall(state, node) or isBareTypeNode(state, env, node);
}

/// Record the type a type-valued node denotes (read back by `typeFromAst`).
pub fn recordTypeValue(state: *CompilerState, node: *ast.Node, t: ir.Type) !void {
    try state.type_call_results.put(node, try typecheck_root.ownDisplayQualified(state, t));
    try state.type_call_ir_results.put(node, t);
}

/// One declared field of a struct or shape, resolved for the field-reflection
/// intrinsics. `offset` is byte offset from the start of the aggregate.
const FieldDesc = struct {
    name: []const u8,
    ty: ir.Type,
    offset: i32,
};

/// Declared fields of `t` in source order, or null when `t` is not a struct or
/// shape. `allocator` owns only the returned slice, not the names or types.
fn collectFieldDescs(state: *CompilerState, allocator: std.mem.Allocator, t: ir.Type) !?[]FieldDesc {
    switch (ir.peelDefined(t)) {
        .struct_ => |name| {
            const sd = from_ast.lookupStruct(state, name) orelse return null;
            var list: std.ArrayList(FieldDesc) = .empty;
            defer list.deinit(allocator);
            for (sd.field_names) |field_name| {
                const field_ty = sd.field_irs.get(field_name) orelse ir.TUnknown;
                try list.append(allocator, .{
                    .name = field_name,
                    .ty = field_ty,
                    .offset = sd.offsets.get(field_name) orelse 0,
                });
            }
            return try list.toOwnedSlice(allocator);
        },
        .shape => |shape_fields| {
            var list: std.ArrayList(FieldDesc) = .empty;
            defer list.deinit(allocator);
            var offset: i32 = 0;
            for (shape_fields) |field| {
                const size = (try layout.sizeOfType(state, field.ty)) orelse 0;
                if (size == 0) {
                    try list.append(allocator, .{ .name = field.name, .ty = field.ty, .offset = offset });
                    continue;
                }
                offset = layout.alignUp(offset, try layout.alignOfType(state, field.ty));
                try list.append(allocator, .{ .name = field.name, .ty = field.ty, .offset = offset });
                offset += size;
            }
            return try list.toOwnedSlice(allocator);
        },
        else => return null,
    }
}

/// Integer value of a numeric literal node, including hex/octal/binary forms.
fn literalIntValue(node: *ast.Node) ?i64 {
    if (node.* != .literal) return null;
    const lit = node.literal;
    return switch (lit.literal_type) {
        .number => std.fmt.parseInt(i64, lit.value, 10) catch null,
        .hex => std.fmt.parseInt(i64, lit.value[2..], 16) catch null,
        .octal => std.fmt.parseInt(i64, lit.value[2..], 8) catch null,
        .binary => std.fmt.parseInt(i64, lit.value[2..], 2) catch null,
        else => null,
    };
}

fn findField(fields: []const FieldDesc, name: []const u8) ?FieldDesc {
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
}

fn typecheckFieldIntrinsic(
    state: *CompilerState,
    env: *typecheck_root.Env,
    ta: ir.TypeAlloc,
    intr: Intrinsic,
    call_node: *ast.Node,
    c: *const ast.Call,
) !ir.Type {
    const name = c.callee.primary.name;
    const arg = c.args[0];
    if (!isTypeValueNode(state, env, arg)) {
        // Report an undefined identifier instead of a misleading "expects a type".
        _ = try typecheck_root.inferExpr(state, env, ta, arg);
        return compile_errors.compileFailFmt(state, "{s} expects a struct or shape type", .{name});
    }
    const t = try denotedType(state, env, ta, arg);
    // A generic still being resolved is checked again on its instance.
    if (ir.involvesUnknown(t)) {
        return switch (intr) {
            .fieldCount, .fieldOffset => ir.TInt,
            .fieldName => ir.TString,
            .fieldType => ir.TType,
            else => unreachable,
        };
    }

    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const fields = (try collectFieldDescs(state, arena.allocator(), t)) orelse {
        const disp = try typecheck_root.ownDisplay(state, t);
        return compile_errors.compileFailFmt(state, "{s} expects a struct or shape type, got '{s}'", .{ name, disp });
    };

    switch (intr) {
        .fieldCount => {
            try state.field_count_results.put(call_node, @intCast(fields.len));
            return ir.TInt;
        },
        .fieldName => {
            const index = literalIntValue(c.args[1]) orelse
                return compile_errors.compileFailFmt(state, "@fieldName expects an integer literal field index", .{});
            if (index < 0 or index >= @as(i64, @intCast(fields.len))) {
                const disp = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(
                    state,
                    "@fieldName index {d} is out of range for '{s}' ({d} fields)",
                    .{ index, disp, fields.len },
                );
            }
            try state.field_name_results.put(call_node, fields[@intCast(index)].name);
            return ir.TString;
        },
        .fieldType => {
            const field_name = stringLiteralValue(c.args[1]) orelse
                return compile_errors.compileFailFmt(state, "@fieldType expects a string literal field name", .{});
            const field = findField(fields, field_name) orelse {
                const disp = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@fieldType: '{s}' has no field '{s}'", .{ disp, field_name });
            };
            try recordTypeValue(state, call_node, field.ty);
            return ir.TType;
        },
        .fieldOffset => {
            const field_name = stringLiteralValue(c.args[1]) orelse
                return compile_errors.compileFailFmt(state, "@fieldOffset expects a string literal field name", .{});
            const field = findField(fields, field_name) orelse {
                const disp = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "@fieldOffset: '{s}' has no field '{s}'", .{ disp, field_name });
            };
            try state.field_offset_results.put(call_node, field.offset);
            return ir.TInt;
        },
        else => unreachable,
    }
}

fn stringLiteralValue(node: *ast.Node) ?[]const u8 {
    if (node.* != .literal or node.literal.literal_type != .string) return null;
    return node.literal.value;
}

/// The type denoted by a type-valued node (see `isTypeValueNode`).
pub fn denotedType(state: *CompilerState, env: *typecheck_root.Env, ta: ir.TypeAlloc, node: *ast.Node) !ir.Type {
    if (from_ast.isTypeCall(state, node)) {
        _ = try typecheck_root.inferExpr(state, env, ta, node);
        return state.type_call_ir_results.get(node) orelse ir.TUnknown;
    }
    try resolveTypeExprs(state, env, ta, node);
    const t = try from_ast.typeFromAst(node, state, ta);
    try recordTypeValue(state, node, t);
    return t;
}

/// Resolve every call inside a type AST (`$x: ?@typeOf(y)`) in `env`. Each call
/// must produce a `type`; its denoted type is recorded for `typeFromAst`.
pub fn resolveTypeExprs(state: *CompilerState, env: *typecheck_root.Env, ta: ir.TypeAlloc, node: ?*ast.Node) !void {
    const n = node orelse return;
    switch (n.*) {
        .call => {
            const t = try typecheck_root.inferExpr(state, env, ta, n);
            if (t != .type_) {
                const d = try typecheck_root.ownDisplay(state, t);
                return compile_errors.compileFailFmt(state, "Expected a type, found a value of type '{s}'", .{d});
            }
        },
        .array_type => |a| try resolveTypeExprs(state, env, ta, a.elem),
        .tuple_type => |t| for (t.elems) |e| try resolveTypeExprs(state, env, ta, e),
        .pointer_type => |p| try resolveTypeExprs(state, env, ta, p.elem),
        .func_type => |f| {
            for (f.params) |p| try resolveTypeExprs(state, env, ta, p);
            try resolveTypeExprs(state, env, ta, f.return_type);
        },
        .shape_type => |s| for (s.fields) |f| try resolveTypeExprs(state, env, ta, f.type_annotation),
        .union_type => |u| {
            try resolveTypeExprs(state, env, ta, u.left);
            try resolveTypeExprs(state, env, ta, u.right);
        },
        .intersection_type => |ix| {
            try resolveTypeExprs(state, env, ta, ix.left);
            try resolveTypeExprs(state, env, ta, ix.right);
        },
        .binary => |b| {
            try resolveTypeExprs(state, env, ta, b.left);
            try resolveTypeExprs(state, env, ta, b.right);
        },
        else => {},
    }
}

/// `@typeOf(name)` never evaluates its operand, so an undefined bare name must be
/// rejected here rather than by codegen.
fn requireKnownIdentifier(state: *CompilerState, env: *typecheck_root.Env, node: *ast.Node) !void {
    if (node.* != .primary or node.primary.kind != .identifier) return;
    const name = node.primary.name;
    if (env.lookup(name) != null) return;
    if (state.externs.get(name)) |ext| {
        if (ext.kind == .data) return;
        return compile_errors.compileFailFmt(state, "extern function '{s}' can only be called directly", .{ir.cleanTypeName(name)});
    }
    if (state.global_vars.contains(name) or state.global_consts.contains(name) or
        state.global_types.contains(name) or state.functions.contains(name) or
        state.native_globals.contains(name)) return;
    return compile_errors.compileFailFmt(state, "Unknown identifier '{s}'", .{name});
}

fn isBareTypeNode(state: *CompilerState, env: *typecheck_root.Env, node: *ast.Node) bool {
    switch (node.*) {
        .pointer_type, .array_type, .union_type, .intersection_type, .func_type, .tuple_type, .shape_type => return true,
        .primary => |p| {
            if (p.kind != .identifier) return false;
            const name = p.name;
            if (env.lookup(name) != null) return false;
            if (state.global_vars.contains(name)) return false;
            if (state.global_consts.contains(name)) return false;
            if (state.functions.contains(name)) return false;
            if (state.native_globals.contains(name)) return false;
            if (state.externs.contains(name)) return false;

            if (widths.fromName(name) != null) return true;
            if (ir.isBuiltinTypeName(name)) return true;
            if (std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "[]byte")) return true;
            if (state.structs.contains(name) or state.enums.contains(name) or
                state.typedefs.contains(name) or state.error_sets.contains(name)) return true;
            return false;
        },
        .member => |m| {
            // A member chain rooted at a value (`rec.field.sub`) is an
            // expression, never a type; only module/type paths qualify.
            if (memberChainRoot(m.object)) |root| {
                const is_module = path.aliasModuleType(state, root) != null;
                if (!is_module) {
                    if (env.lookup(root) != null) return false;
                    if (state.global_vars.contains(root) or state.global_consts.contains(root)) return false;
                    if (state.functions.contains(root) or state.native_globals.contains(root)) return false;
                    if (state.externs.contains(root)) return false;
                }
            }
            if (isEnumOrErrorMember(state, node)) return false;
            // A module member that names a value (`mod.CONST`, `mod.value`) is
            // never a type; probing it as one would report an error that the
            // caller then swallows.
            if (path.tryResolveStaticPath(state, node) catch null) |qualified| {
                if (state.global_consts.contains(qualified) or
                    state.global_vars.contains(qualified) or
                    state.functions.contains(qualified) or
                    state.native_globals.contains(qualified))
                {
                    return false;
                }
            }
            var arena = std.heap.ArenaAllocator.init(state.allocator);
            defer arena.deinit();
            const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
            const t = from_ast.typeFromAst(node, state, ta) catch return false;
            return t != .unknown;
        },
        .binary => |b| {
            if (std.mem.eql(u8, b.operator, "|") or std.mem.eql(u8, b.operator, "&")) {
                return isBareTypeNode(state, env, b.left) and isBareTypeNode(state, env, b.right);
            }
            return false;
        },
        else => return false,
    }
}

/// Root identifier of a `.member` chain (`a.b.c` → `a`), or null when the
/// chain is not rooted at a plain identifier.
fn memberChainRoot(node: *const ast.Node) ?[]const u8 {
    var cur = node;
    while (true) switch (cur.*) {
        .primary => |p| return if (p.kind == .identifier) p.name else null,
        .member => |m| cur = m.object,
        else => return null,
    };
}

/// Returns true when `node` is a bare primary identifier whose text equals `name`.
/// Used to distinguish `@nameOf(Direction)` (the *type* — fold) from
/// `@nameOf(dir)` (a *variable* of enum type — runtime dispatch).
fn isBareName(node: *ast.Node, name: []const u8) bool {
    return node.* == .primary and
        node.primary.kind == .identifier and
        std.mem.eql(u8, node.primary.name, name);
}

/// Try to extract a static declaration name from an AST node for `@nameOf`.
///
/// Returns the *spelled* name (as declared in source) when the argument is:
///   - A local variable / parameter identifier
///   - A global variable, constant, or function identifier
///   - A struct, enum, error-set, or typedef identifier used as a value
///   - An enum variant accessed as `Enum.Variant` (returns `"Variant"`)
///   - A module-qualified name `mod.thing` (returns `"thing"`)
///
/// Returns `null` when the argument has no static declaration identity
/// (e.g. a numeric literal, arbitrary sub-expression, etc.).
fn tryResolveNameOfDecl(state: *CompilerState, node: *ast.Node) ?[]const u8 {
    switch (node.*) {
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) return null;
            const name = p.name;
            // Local variable or parameter.
            if (scope.resolveLocal(state, name) != -1) return name;
            // Global variable, constant, or function.
            if (state.global_vars.contains(name)) return name;
            if (state.global_consts.contains(name)) return name;
            if (state.functions.contains(name)) return name;
            if (state.native_globals.contains(name)) return name;
            if (state.externs.get(name)) |ext| {
                if (ext.kind == .data) return name;
                return null;
            }
            // Type declarations used as expressions.
            if (state.structs.contains(name)) return name;
            if (state.enums.contains(name)) return name;
            if (state.error_sets.contains(name)) return name;
            if (state.typedefs.contains(name)) return name;
            return null;
        },
        .member => |m| {
            if (m.property.* != .primary) return null;
            const prop = m.property.primary.name;
            // `Enum.Variant` — return the variant spelling.
            if (m.object.* == .primary) {
                const obj_name = m.object.primary.name;
                if (state.enums.get(obj_name)) |ed| {
                    if (ed.variants.contains(prop)) return prop;
                }
                // `ErrorSet.Member` — return the member spelling.
                if (state.error_sets.get(obj_name)) |esd| {
                    if (esd.variants.contains(prop)) return prop;
                }
            }
            // Module-qualified `mod.thing` — return the last segment.
            if (path.tryResolveStaticPath(state, m.object) catch null) |obj_path| {
                _ = obj_path;
                return prop;
            }
            return null;
        },
        else => return null,
    }
}

fn compileNameOfEnum(state: *CompilerState, ename: []const u8, arg: *ast.Node) !void {
    const ed = state.enums.get(ename) orelse {
        return compile_errors.compileFailFmt(state, "@nameOf: unknown enum '{s}'", .{ename});
    };

    const Entry = struct { name: []const u8, val: i32 };
    var variants: std.ArrayList(Entry) = .empty;
    defer variants.deinit(state.allocator);
    var it = ed.variants.iterator();
    while (it.next()) |e| {
        try variants.append(state.allocator, .{ .name = e.key_ptr.*, .val = e.value_ptr.* });
    }
    std.mem.sort(Entry, variants.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return a.val < b.val;
        }
    }.less);

    try expr.compileExpression(state, arg);

    var end_jumps: std.ArrayList(usize) = .empty;
    defer end_jumps.deinit(state.allocator);

    for (variants.items) |item| {
        try emit.emitOp(state, .OP_DUP);
        try emit.emitConstant(state, .{ .i64 = item.val });
        try emit.emitOp(state, .OP_EQUAL);
        const miss = try emit.emitJump(state, .OP_JUMP_IF_FALSE);
        try emit.emitOp(state, .OP_POP);
        try emit.emitOp(state, .OP_POP);
        try emit.emitString(state, item.name);
        const done = try emit.emitJump(state, .OP_JUMP);
        try end_jumps.append(state.allocator, done);
        emit.patchJump(state, miss);
        try emit.emitOp(state, .OP_POP);
    }
    try emit.emitOp(state, .OP_POP);
    try emit.emitString(state, "");
    for (end_jumps.items) |j| emit.patchJump(state, j);
}

/// `Name(expr)` cast sugar when `Name` is a type and not a function/native.
/// Returns the type AST node (the callee) on match.
pub fn tryTypeCastCall(state: *CompilerState, c: *const ast.Call) !?*ast.Node {
    if (c.args.len != 1) return null;

    if (c.callee.* == .primary) {
        const name = c.callee.primary.name;
        if (name.len == 0 or name[0] == '@') return null;
        if (isCallableName(state, name)) return null;
        if (!isTypeName(state, name)) return null;
        return c.callee;
    }

    if (c.callee.* == .member) {
        // `Mod.Type(x)` / `Enum.Variant(x)` via static path only — not `obj.field(x)`.
        const resolved = (path.tryResolveStaticPath(state, c.callee) catch null) orelse return null;
        if (isCallableName(state, resolved)) return null;
        if (!isTypeName(state, resolved)) return null;
        return c.callee;
    }

    return null;
}

fn isCallableName(state: *CompilerState, name: []const u8) bool {
    if (state.functions.contains(name)) return true;
    if (state.chunk.functions.contains(name)) return true;
    if (state.externs.get(name)) |ext| {
        if (ext.kind == .func) return true;
    }
    if (state.native_globals.contains(name)) return true;
    return false;
}

fn isTypeName(state: *CompilerState, name: []const u8) bool {
    if (ir.isBuiltinTypeName(name)) return true;
    if (std.mem.eql(u8, name, "[]byte")) return true;
    if (state.typedefs.contains(name)) return true;
    if (state.structs.contains(name)) return true;
    if (state.enums.contains(name)) return true;
    // `Enum.Variant` singleton type
    if (std.mem.indexOf(u8, name, "::") == null) {
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
            if (dot > 0 and dot + 1 < name.len) {
                const ename = name[0..dot];
                const vname = name[dot + 1 ..];
                if (state.enums.get(ename)) |ed| {
                    if (ed.variants.contains(vname)) return true;
                }
            }
        }
    }
    return false;
}

fn isSameExactType(a: ir.Type, b: ir.Type) bool {
    if (a == .defined or b == .defined) {
        if (a != .defined or b != .defined) return false;
        return std.mem.eql(u8, a.defined.name, b.defined.name);
    }
    return ir.typeEquals(a, b);
}

/// Typecheck `T(x)` / `@as(T, x)` — returns the target type.
pub fn typecheckCast(state: *CompilerState, env: *typecheck_root.Env, ta: ir.TypeAlloc, type_node: *ast.Node, value: *ast.Node) !ir.Type {
    try resolveTypeExprs(state, env, ta, type_node);
    const target = try from_ast.typeFromAst(type_node, state, ta);
    const src = try typecheck_root.inferExpr(state, env, ta, value);
    try checkAsCast(state, src, target, value);
    // An untyped numeric is display-equal to its default (`@as(i64, 1)` reports
    // i64) but the cast still pins the value's type, so it is not redundant.
    if (!ir.involvesUnknown(src) and !ir.involvesUnknown(target) and !ir.isUntypedNumeric(src) and isSameExactType(src, target)) {
        const dt = try typecheck_root.ownDisplay(state, target);
        compile_errors.compileWarnFmt(state, "redundant @as: expression already has type '{s}'", .{dt});
    }
    return target;
}

/// Emit `T(x)` / `@as(T, x)`.
pub fn compileCast(state: *CompilerState, type_node: *ast.Node, value: *ast.Node) !void {
    if (try asCastKind(state, type_node)) |kind| {
        try expr.compileExpression(state, value);
        try emit.emitOp(state, .OP_AS);
        try emit.emitByte(state, kind);
    } else {
        try expr.compileExpression(state, value);
    }
}

/// Operand for `OP_AS`: `widths.Width` discriminant, or null when no runtime cast needed.
pub fn asCastKind(state: *CompilerState, type_node: *ast.Node) !?u8 {
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const target = try from_ast.typeFromAst(type_node, state, ta);
    const peeled = ir.peelDefined(target);
    if (ir.widthOf(peeled)) |w| return @intFromEnum(w);
    if (peeled == .enum_ or peeled == .enum_lit) return @intFromEnum(widths.Width.i64);
    // Same-layout nominal / string / struct / etc. — no OP_AS.
    return null;
}

pub fn checkAsCast(state: *CompilerState, src: ir.Type, target: ir.Type, value: ?*ast.Node) !void {
    if (ir.involvesUnknown(src) or ir.involvesUnknown(target)) return;
    const su = ir.peelDefined(src);
    const tu = ir.peelDefined(target);
    // Numeric / enum casts (existing).
    const num_ok = (ir.isNumeric(su) or su == .enum_ or su == .enum_lit) and (ir.isNumeric(tu) or tu == .enum_ or tu == .enum_lit);
    if (num_ok) return;
    // Same underlying shape (UUID ↔ ID, Expr ↔ Literal|Add, etc.).
    if (ir.typeEquals(su, tu) or ir.isSubtype(su, tu) or ir.isSubtype(tu, su)) return;
    // c_str <-> string casts.
    if ((su == .c_str and isStringyIr(tu)) or (isStringyIr(su) and tu == .c_str)) return;
    if (ir.optionalPayload(su)) |s_opt| {
        if (ir.optionalPayload(tu)) |t_opt| {
            if ((s_opt == .c_str and isStringyIr(t_opt)) or (isStringyIr(s_opt) and t_opt == .c_str)) return;
        }
    }
    // `@as(string, [104, 105])` / `@as([2]u8, [104, 105])`: integer-literal arrays
    // coerce element-wise into bytes when every element fits in u8.
    if (value) |node| {
        if (try intLiteralArrayToBytes(state, node, su, tu)) return;
    }
    const ds = try typecheck_root.ownDisplay(state, src);
    const dt = try typecheck_root.ownDisplay(state, target);
    return compile_errors.compileFailFmt(state, "Cannot cast to '{s}' from '{s}'", .{ dt, ds });
}

fn isStringyIr(t: ir.Type) bool {
    return switch (ir.peelDefined(t)) {
        .array => |a| a.elem.* == .u8 and a.length == null,
        else => false,
    };
}

/// Pointee of `*T`, unwrapping an optional pointer (`?*T`).
/// Require a writable buffer — a slice (`[]T`) or a fixed array (`[N]T`) — and
/// return it peeled so bulk-memory intrinsics can check the element type.
fn bufferForWrite(state: *CompilerState, t: ir.Type, what: []const u8) !ir.Type {
    const p = ir.peelDefined(t);
    if (p != .array) {
        const d = try typecheck_root.ownDisplay(state, t);
        return compile_errors.compileFailFmt(state, "{s} must be a slice or array, got '{s}'", .{ what, d });
    }
    if (p.array.is_const) {
        const d = try typecheck_root.ownDisplay(state, t);
        return compile_errors.compileFailFmt(state, "{s} must be writable, got '{s}'", .{ what, d });
    }
    return p;
}

fn slicePointee(t: ir.Type) ?ir.Type {
    const p = ir.peelDefined(t);
    if (p == .ptr) return p.ptr.*;
    if (ir.optionalPayload(p)) |payload| {
        const q = ir.peelDefined(payload);
        if (q == .ptr) return q.ptr.*;
    }
    return null;
}
fn isByteArrayOrString(t: ir.Type) bool {
    const p = ir.peelDefined(t);
    if (isStringyIr(p)) return true;
    return p == .array and p.array.elem.* == .u8;
}

fn intLiteralArrayToBytes(
    state: *CompilerState,
    node: *ast.Node,
    src: ir.Type,
    target: ir.Type,
) !bool {
    if (!isByteArrayOrString(target)) return false;
    if (node.* != .array_literal) return false;
    const elems = node.array_literal.elements;
    const tu = ir.peelDefined(target);
    if (tu == .array and tu.array.length != null and tu.array.length.? != elems.len) {
        return compile_errors.compileFailFmt(
            state,
            "Cannot cast to '{s}' from '{s}': length mismatch",
            .{ try typecheck_root.ownDisplay(state, target), try typecheck_root.ownDisplay(state, src) },
        );
    }
    // Source must be a homogeneous integer array (literals infer as i64 / int_lit).
    if (src != .array or !ir.isInteger(ir.peelDefined(src.array.elem.*))) {
        if (src != .tuple) return false;
    }
    for (elems) |el| {
        // Non-literals fall through to the generic cast error (no silent truncating).
        if (el.* != .literal) return false;
        if (!typecheck_root.intLiteralFitsU8(el)) {
            return compile_errors.compileFailFmt(
                state,
                "Literal {s} overflows target type 'u8'",
                .{el.literal.value},
            );
        }
    }
    return true;
}

// ── @zeroed ──────────────────────────────────────────────────────────────────
//
// `@zeroed(T)` produces the zero value of `T`: every part holds that type's
// zero value. It is checked recursively at compile time (a non-null pointer, a
// closure, or a union without a zero variant deep inside a struct rejects the
// whole expression), and it is a value, not an allocation.

const ZeroCheck = struct {
    state: *CompilerState,
    /// Spelling of the type the user asked to zero, for the diagnostic header.
    root: []const u8,
    /// Aggregates already being expanded, so recursive types terminate.
    visited: std.StringHashMap(void),
    /// Arena for IR parsed from legacy display-only field types.
    ta: ir.TypeAlloc,
};

/// An inline type (`@zeroed({x: i64})`, `@zeroed(A | B)`) has no declaration
/// to register its layout, but the emitter needs one to build the zero value.
fn ensureZeroLayout(state: *CompilerState, t: ir.Type) !void {
    const disp = try typecheck_root.ownDisplay(state, t);
    if (disp.len >= 2 and disp[0] == '{' and disp[disp.len - 1] == '}') {
        try from_ast.ensureShapeLayoutFromDisplay(state, disp);
    }
    if (std.mem.indexOf(u8, disp, " | ") != null) {
        try from_ast.ensureUnionLayoutFromDisplay(state, disp);
    }
}

fn checkZeroable(state: *CompilerState, t: ir.Type) !void {
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    var ctx = ZeroCheck{
        .state = state,
        .root = try typecheck_root.ownDisplay(state, t),
        .visited = std.StringHashMap(void).init(state.allocator),
        .ta = .{ .allocator = arena.allocator() },
    };
    defer ctx.visited.deinit();
    // Keep the intrinsic's error set narrow: the typechecker only recovers from
    // CompileError, and allocation failure is its own error.
    zeroCheck(&ctx, t, "") catch |err| switch (err) {
        error.CompileError => return error.CompileError,
        else => return error.OutOfMemory,
    };
}

fn zeroFieldPath(ctx: *ZeroCheck, part: []const u8, field: []const u8) ![]const u8 {
    if (part.len == 0) return std.fmt.allocPrint(ctx.ta.allocator, "{s}", .{field});
    return std.fmt.allocPrint(ctx.ta.allocator, "{s}.{s}", .{ part, field });
}

fn zeroElemPath(ctx: *ZeroCheck, part: []const u8, comptime fmt: []const u8, args: anytype) ![]const u8 {
    const suffix = try std.fmt.allocPrint(ctx.ta.allocator, fmt, args);
    if (part.len == 0) return suffix;
    return std.fmt.allocPrint(ctx.ta.allocator, "{s}{s}", .{ part, suffix });
}

fn zeroFail(
    ctx: *ZeroCheck,
    t: ir.Type,
    part: []const u8,
    reason: []const u8,
    hint: ?[]const u8,
) error{CompileError} {
    const disp = typecheck_root.ownDisplay(ctx.state, t) catch {
        return compile_errors.compileFailFmt(ctx.state, "@zeroed({s}) is invalid: {s}", .{ ctx.root, reason });
    };
    if (part.len == 0) {
        if (hint) |h| {
            return compile_errors.compileFailFmt(ctx.state, "@zeroed({s}) is invalid: '{s}' is {s} (hint: {s})", .{ ctx.root, disp, reason, h });
        }
        return compile_errors.compileFailFmt(ctx.state, "@zeroed({s}) is invalid: '{s}' is {s}", .{ ctx.root, disp, reason });
    }
    if (hint) |h| {
        return compile_errors.compileFailFmt(ctx.state, "@zeroed({s}) is invalid: part '{s}' has type '{s}', {s} (hint: {s})", .{ ctx.root, part, disp, reason, h });
    }
    return compile_errors.compileFailFmt(ctx.state, "@zeroed({s}) is invalid: part '{s}' has type '{s}', {s}", .{ ctx.root, part, disp, reason });
}

fn checkZeroableEnum(
    ctx: *ZeroCheck,
    t: ir.Type,
    name: []const u8,
    variant: ?[]const u8,
    part: []const u8,
) !void {
    const ed = ctx.state.enums.get(name) orelse
        return zeroFail(ctx, t, part, "an enum whose declaration is unknown", null);
    if (ed.isString()) {
        return zeroFail(ctx, t, part, "a string-valued enum, which has no zero variant", null);
    }
    if (variant) |v| {
        const value = ed.variants.get(v) orelse
            return zeroFail(ctx, t, part, "an enum variant that is not declared", null);
        if (value != 0) {
            return zeroFail(ctx, t, part, "an enum variant that is not the zero variant", null);
        }
        return;
    }
    var it = ed.variants.valueIterator();
    while (it.next()) |value| {
        if (value.* == 0) return;
    }
    return zeroFail(ctx, t, part, "an enum with no variant whose value is 0", null);
}

fn zeroCheck(ctx: *ZeroCheck, t: ir.Type, part: []const u8) anyerror!void {
    // `unknown` shows up while a generic is still being resolved; the check
    // runs again on the instantiated type.
    if (ir.involvesUnknown(t)) return;
    const p = ir.peelDefined(t);
    if (ir.widthOf(p) != null) return;

    switch (p) {
        .null, .untyped_int, .untyped_float => return,
        .void => return zeroFail(ctx, t, part, "a unit type ('void'), which has no zero value", null),
        .never => return zeroFail(ctx, t, part, "an uninhabited type ('never'), which has no value", null),
        .ptr => {
            const disp = try typecheck_root.ownDisplay(ctx.state, t);
            const hint = try std.fmt.allocPrint(ctx.ta.allocator, "use '?{s}' if it may be absent", .{disp});
            return zeroFail(ctx, t, part, "a non-null pointer, which has no zero value", hint);
        },
        .c_str => return zeroFail(ctx, t, part, "a non-null C string pointer ('c_str'), which has no zero value", null),
        .func => return zeroFail(ctx, t, part, "a function value, which has no zero value", null),
        .error_, .error_set, .error_lit => return zeroFail(ctx, t, part, "an error value, which has no zero value", null),
        .type_ => return zeroFail(ctx, t, part, "the type of types, which has no zero value", null),
        .str_lit => return zeroFail(ctx, t, part, "a string singleton type, which has no zero value", null),
        .unknown => return,
        .array => |a| {
            // The element type is checked even when the length is zero, so
            // generic `[N]T` code cannot pass at N = 0 and fail at N = 1.
            return zeroCheck(ctx, a.elem.*, try zeroElemPath(ctx, part, "[]", .{}));
        },
        .tuple => |elems| {
            for (elems, 0..) |elem, i| {
                try zeroCheck(ctx, elem, try zeroElemPath(ctx, part, "[{d}]", .{i}));
            }
            return;
        },
        .union_ => {
            // `?T` is `T | null`, and its zero value is null.
            if (ir.optionalPayload(p) != null) return;
            return zeroFail(ctx, t, part, "a union, which has no zero variant in v1", null);
        },
        .enum_ => |name| return checkZeroableEnum(ctx, t, name, null, part),
        .enum_lit => |lit| return checkZeroableEnum(ctx, t, lit.enum_name, lit.variant, part),
        .struct_ => |name| {
            // Bare names that denote enums surface as `struct_` in some paths.
            if (ctx.state.enums.contains(name)) return checkZeroableEnum(ctx, t, name, null, part);
            const sd = ctx.state.structs.get(name) orelse
                return zeroFail(ctx, t, part, "an opaque or foreign type with no known layout", null);
            if (ctx.visited.contains(name)) return;
            try ctx.visited.put(name, {});
            defer _ = ctx.visited.remove(name);

            var field_names: std.ArrayList([]const u8) = .empty;
            defer field_names.deinit(ctx.state.allocator);
            if (sd.field_names.len > 0) {
                try field_names.appendSlice(ctx.state.allocator, sd.field_names);
            } else {
                var it = sd.field_irs.keyIterator();
                while (it.next()) |k| try field_names.append(ctx.state.allocator, k.*);
            }
            for (field_names.items) |field_name| {
                const field_ir: ?ir.Type = if (sd.field_irs.get(field_name)) |ft|
                    ft
                else if (sd.types.get(field_name)) |disp|
                    try from_ast.parseDisplayType(ctx.state, ctx.ta, disp, null)
                else
                    null;
                const ft = field_ir orelse continue;
                try zeroCheck(ctx, ft, try zeroFieldPath(ctx, part, field_name));
            }
            return;
        },
        .shape => |fields| {
            const disp = try typecheck_root.ownDisplay(ctx.state, t);
            if (ctx.visited.contains(disp)) return;
            try ctx.visited.put(disp, {});
            defer _ = ctx.visited.remove(disp);
            for (fields) |f| {
                try zeroCheck(ctx, f.ty, try zeroFieldPath(ctx, part, f.name));
            }
            return;
        },
        // Scalars are handled by `widthOf` above; `defined` is peeled first.
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => return,
        .int_lit, .bool_lit, .defined => return,
    }
}

/// Bytecode: push the zero value of `t` on the stack. Aggregates are built in
/// the current allocation region (frame bump, or immortal for module-level
/// bindings), never in a program-lifetime arena of their own.
fn emitZeroValue(state: *CompilerState, t: ir.Type) anyerror!void {
    const p = ir.peelDefined(t);
    if (ir.widthOf(p)) |w| {
        if (w.isFloat()) {
            try emit.emitConstant(state, .{ .f64 = 0 });
        } else if (w == .u1) {
            try emit.emitOp(state, .OP_FALSE);
        } else {
            try emit.emitConstant(state, .{ .i64 = 0 });
        }
        return;
    }

    switch (p) {
        .null, .union_ => try emit.emitOp(state, .OP_NULL),
        .enum_, .enum_lit => try emit.emitConstant(state, .{ .i64 = 0 }),
        .array => |a| {
            // `string` is a const `[]u8`; its zero value is the empty string,
            // not a fresh zero-length buffer.
            if (a.length == null and a.is_const and a.elem.* == .u8) {
                try emit.emitString(state, "");
                return;
            }
            const len: i32 = @intCast(a.length orelse 0);
            try emitZeroArray(state, len, a.elem.*);
        },
        .tuple => |elems| {
            const alloc = if (state.alloc_immortal) "__allocImmortalArray" else "__allocArray";
            try emit.emitNameGet(state, .OP_GET_GLOBAL, alloc);
            try emit.emitConstant(state, .{ .i64 = @intCast(elems.len) });
            try emit.emitCall(state, 1);
            for (elems, 0..) |elem, i| {
                try emit.emitOp(state, .OP_DUP);
                try emit.emitConstant(state, .{ .i64 = @intCast(i) });
                try emitZeroValue(state, elem);
                try emit.emitOp(state, .OP_SET_ARRAY);
                try emit.emitOp(state, .OP_POP);
            }
        },
        .struct_ => |name| {
            if (state.enums.contains(name)) {
                try emit.emitConstant(state, .{ .i64 = 0 });
                return;
            }
            const sd = state.structs.get(name) orelse {
                return compile_errors.compileFailFmt(state, "@zeroed: unknown struct '{s}'", .{name});
            };
            try emitZeroStruct(state, sd);
        },
        .shape => {
            const disp = try typecheck_root.ownDisplay(state, t);
            const sd = from_ast.lookupStruct(state, disp) orelse {
                return compile_errors.compileFailFmt(state, "@zeroed: unknown shape '{s}'", .{disp});
            };
            try emitZeroStruct(state, sd);
        },
        else => return compile_errors.compileFailFmt(state, "@zeroed: type has no runtime zero value", .{}),
    }
}

fn emitZeroArray(state: *CompilerState, len: i32, elem: ir.Type) anyerror!void {
    const alloc = if (state.alloc_immortal) "__allocImmortalArray" else "__allocArray";
    try emit.emitNameGet(state, .OP_GET_GLOBAL, alloc);
    try emit.emitConstant(state, .{ .i64 = len });
    try emit.emitCall(state, 1);
    var i: i32 = 0;
    while (i < len) : (i += 1) {
        try emit.emitOp(state, .OP_DUP);
        try emit.emitConstant(state, .{ .i64 = i });
        try emitZeroValue(state, elem);
        try emit.emitOp(state, .OP_SET_ARRAY);
        try emit.emitOp(state, .OP_POP);
    }
}

fn emitZeroStruct(state: *CompilerState, sd: state_mod.StructDef) anyerror!void {
    const alloc = if (state.alloc_immortal) "__allocImmortalBytes" else "__allocBytes";
    try emit.emitNameGet(state, .OP_GET_GLOBAL, alloc);
    try emit.emitConstant(state, .{ .i64 = sd.size });
    try emit.emitCall(state, 1);

    var field_names: std.ArrayList([]const u8) = .empty;
    defer field_names.deinit(state.allocator);
    if (sd.field_names.len > 0) {
        try field_names.appendSlice(state.allocator, sd.field_names);
    } else {
        var it = sd.field_irs.keyIterator();
        while (it.next()) |k| try field_names.append(state.allocator, k.*);
    }
    for (field_names.items) |field_name| {
        const field_ir = sd.field_irs.get(field_name) orelse continue;
        const offset = sd.offsets.get(field_name) orelse continue;
        const kind: u8 = @intFromEnum(layout.fieldKindFromType(field_ir));
        try emit.emitOp(state, .OP_DUP);
        try emitZeroValue(state, field_ir);
        try emit.emitStoreField(state, offset, kind);
        try emit.emitOp(state, .OP_POP);
    }
}
