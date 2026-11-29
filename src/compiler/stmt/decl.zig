const std = @import("std");
const ast = @import("../../ast/root.zig");
const emit = @import("../emit.zig");
const scope = @import("../scope.zig");
const state_mod = @import("../state.zig");
const expr = @import("../expr/root.zig");
const from_ast = @import("../typecheck/from_ast.zig");
const ir = @import("../typecheck/ir.zig");
const types = @import("../typecheck/from_ast.zig");
const const_expr = @import("../const_expr.zig");
const const_eval = @import("../const_eval.zig");
const compile_errors = @import("../../errors/compile.zig");
const layout = @import("../layout.zig");
const widths = @import("../widths.zig");
const escape = @import("../escape.zig");
const value_clone = @import("../value_clone.zig");

const CompilerState = state_mod.CompilerState;

pub fn compileDeclaration(state: *CompilerState, decl: *const ast.Declaration) !void {
    if (decl.value.* == .call and decl.value.call.callee.* == .primary and std.mem.eql(u8, decl.value.call.callee.primary.name, "@import")) return;

    var comptime_value: ?const_eval.ConstValue = null;
    if (decl.is_const) {
        var cenv = try const_expr.createConstEnv(state);
        defer cenv.deinit();
        // Include locals that are const in current scopes
        for (state.locals.items) |local| {
            if (local.is_const) try cenv.const_names.put(local.name, {});
        }
        if (!const_expr.isConstantExpr(state, &cenv, decl.value)) {
            return compile_errors.compileFailFmt(
                state,
                "'{s}' is @const but initializer is not a compile-time constant",
                .{decl.name},
            );
        }
        // Evaluate the constant so static faults (division by zero, out-of-bounds
        // indexing) surface here and so later constants can reference this value.
        emit.noteLoc(state, decl.loc.line, decl.loc.column, decl.loc.path);
        const evaluated = try const_eval.evalExpr(state, null, decl.value);
        if (evaluated) |cval| {
            // The folder computes in i64; an annotated declaration can still be
            // too narrow for the result. Check every integer width here so the
            // fault is a compile diagnostic naming that width instead of a
            // backend trap at run time.
            try checkConstFitsDeclaredWidth(state, decl, cval);
            comptime_value = cval;
            // Store under the declared spelling only; `evalExpr` normalizes the
            // leading `$` on lookup, so a single entry serves both forms.
            try state.const_values.put(decl.name, cval);
        } else if (decl.value.* == .comptime_expr) {
            return compile_errors.compileFailFmt(
                state,
                "@comptime initializer of '{s}' could not be evaluated at compile time",
                .{decl.name},
            );
        }
    }

    const is_module_export = std.mem.indexOf(u8, decl.name, "::") != null;
    // Module / top-level values outlive any frame — allocate literals immortally.
    // Also promote any local whose address is taken (`&x`) anywhere in the enclosing
    // function body: a handle stored into a field/returned must outlive the frame
    // rewind, so we allocate it below the immortal floor rather than in the frame.
    const prev_immortal = state.alloc_immortal;
    const addr_taken = state.addr_taken_decls.contains(decl.value);
    if (state.scope_depth == 0 or is_module_export or addr_taken) state.alloc_immortal = true;
    defer state.alloc_immortal = prev_immortal;

    if (comptime_value) |cval| {
        try const_eval.emitConstValue(state, cval);
    } else if (value_clone.cloneBuiltin(state, decl.value)) |clone_name| {
        // Aggregate binding — clone so the declaration copies;
        // sharing requires explicit `*T` / `&x`.
        try emit.emitNameGet(state, .OP_GET_GLOBAL, clone_name);
        try expr.compileExpression(state, decl.value);
        try emit.emitCall(state, 1);
    } else {
        try expr.compileExpression(state, decl.value);
    }

    if (decl.type_annotation) |ta| {
        if (widthCastKind(ta)) |kind| {
            try emit.emitOp(state, .OP_AS);
            try emit.emitByte(state, kind);
        }
    }

    var type_name: ?[]const u8 = null;
    if (decl.type_annotation) |ta| {
        // Prefer type already validated/normalized by the typecheck pass.
        if (state.global_types.get(decl.name)) |gt| {
            type_name = gt;
        } else {
            type_name = try from_ast.typeAstToDisplayQualified(ta, state);
        }
        // Assignability is enforced in typecheck; keep a defensive check for emit-only
        // paths. Prefer the recorded IR so the check reads canonical identity.
        if (type_name) |expected| {
            var arena = std.heap.ArenaAllocator.init(state.allocator);
            defer arena.deinit();
            const got: ?[]const u8 = if (state.type_ir_of_results.get(decl.value)) |got_ir|
                try ir.displayTypeQualifiedAlloc(arena.allocator(), got_ir)
            else
                types.resolveType(state, decl.value);
            if (got) |g| {
                if (!typesAssignable(state, g, expected)) {
                    return compile_errors.compileFailFmt(
                        state,
                        "declaration of '{s}': type '{s}' is not assignable to '{s}'",
                        .{ decl.name, g, expected },
                    );
                }
            }
        }
        if (state.debug) {
            var arena = std.heap.ArenaAllocator.init(state.allocator);
            defer arena.deinit();
            const talloc = ir.TypeAlloc{ .allocator = arena.allocator() };
            const t = try from_ast.typeFromAst(ta, state, talloc);
            if (ir.typeTag(t)) |tag| {
                try emit.emitOp(state, .OP_ASSERT_TYPE);
                try emit.emitByte(state, @intFromEnum(tag));
            }
        }
    } else {
        // Prefer typecheck's recorded type for this initializer (function locals must
        // not clobber `global_types`; see Env.in_function). Fall back to global /
        // AST inference for module-level and pre-typecheck paths.
        type_name = if (state.type_of_results.get(decl.value)) |tr|
            tr
        else if (state.global_types.get(decl.name)) |gt|
            gt
        else
            inferDeclType(state, decl.value);
    }

    if (state.scope_depth > 0 and !is_module_export) {
        try checkLocalDup(state, decl.name);
        // When the clone branch above fired (`__cloneBytes` / `__cloneArray`),
        // the copy was allocated in the *current frame* (`allocFrameBytes`).
        // The local is therefore frame-bound even when the RHS is a parameter,
        // global, or other pass-through handle — inheriting the RHS region
        // would let `return local` hand out a handle the frame rewind frees.
        const cloned = comptime_value == null and value_clone.cloneBuiltin(state, decl.value) != null;
        try state.locals.append(state.allocator, .{
            .name = decl.name,
            .depth = state.scope_depth,
            .type_name = type_name,
            .is_const = decl.is_const,
            .alloc_region = if (cloned) .frame else escape.regionOfRhs(state, decl.value),
        });
        // If this local's address is taken anywhere in the enclosing function
        // body, mark it `.pass` so that reads of `x` keep resolving to the
        // immortal shell (the `&x` itself is type-level for aggregate handles,
        // but `return &x` / field stores must not dangle).
        if (addr_taken) {
            escape.markLocalRegion(state, decl.name, .pass);
        }
        if (decl.is_const) {
            const slot: u8 = @intCast(state.locals.items.len - 1);
            try emit.emitOp(state, .OP_MARK_CONST);
            try emit.emitByte(state, slot);
            // Freeze packed storage so aliases cannot write through the constant.
            try emit.emitNameGet(state, .OP_GET_GLOBAL, "__freeze");
            try emit.emitOp(state, .OP_GET_LOCAL);
            try emit.emitByte(state, slot);
            try emit.emitCall(state, 1);
            try emit.emitOp(state, .OP_POP);
        }
    } else {
        if (type_name) |tn| {
            try state.global_types.put(decl.name, tn);
            if (!state.global_type_irs.contains(decl.name)) {
                const t_ir: ?ir.Type = if (std.mem.startsWith(u8, tn, "module:"))
                    ir.Type{ .struct_ = tn }
                else
                    from_ast.parseDisplayType(state, state.typeAlloc(), tn, null) catch null;
                if (t_ir) |t| try state.global_type_irs.put(decl.name, t);
            }
        }
        try emit.emitNameGet(state, .OP_SET_GLOBAL, decl.name);
        try emit.emitOp(state, .OP_POP);
        if (decl.is_const) {
            // Arrays and strings are shared handles; freeze the storage so
            // aliases (`$r = A`, `f(A)`) cannot write through to the constant.
            try emit.emitNameGet(state, .OP_GET_GLOBAL, "__freeze");
            try emit.emitNameGet(state, .OP_GET_GLOBAL, decl.name);
            try emit.emitCall(state, 1);
            try emit.emitOp(state, .OP_POP);
            try state.ready_global_consts.put(decl.name, {});
        }
    }
}

/// Reject a folded constant that does not fit the declaration's integer width
/// (`@const $x: u8 = a + 10` where the fold lands above 255).
fn checkConstFitsDeclaredWidth(
    state: *CompilerState,
    decl: *const ast.Declaration,
    cval: const_eval.ConstValue,
) !void {
    const ta = decl.type_annotation orelse return;
    if (ta.* != .primary or ta.primary.kind != .identifier) return;
    const w = widths.fromName(ta.primary.name) orelse return;
    try const_eval.checkFitsWidth(state, cval, w);
}

fn typesAssignable(state: *CompilerState, got: []const u8, expected: []const u8) bool {
    if (std.mem.eql(u8, got, expected)) return true;
    if (std.mem.eql(u8, expected, "unknown") or std.mem.eql(u8, got, "unknown")) return true;
    if (std.mem.indexOf(u8, got, "unknown") != null or std.mem.indexOf(u8, expected, "unknown") != null) return true;
    // Enum ↔ untyped int (runtime values are ints)
    if (std.mem.eql(u8, got, "int") and state.enums.contains(expected)) return true;
    if ((std.mem.eql(u8, expected, "int") or std.mem.eql(u8, expected, "i64")) and state.enums.contains(got)) return true;
    // Enum.Variant literal type ↔ parent enum / matching variant value display
    if (std.mem.lastIndexOfScalar(u8, expected, '.')) |dot| {
        const ename = expected[0..dot];
        if (state.enums.contains(ename)) {
            if (std.mem.eql(u8, got, ename) or std.mem.eql(u8, got, expected)) return true;
            if (std.mem.eql(u8, got, "int") or std.mem.eql(u8, got, "i64")) return true;
        }
    }
    if (std.mem.lastIndexOfScalar(u8, got, '.')) |dot| {
        const ename = got[0..dot];
        if (state.enums.contains(ename) and std.mem.eql(u8, expected, ename)) return true;
    }
    // string aliases / [N]byte <: []byte
    if (types.isStringyType(got) and types.isStringyType(expected)) {
        // Sized [N]byte is not assignable to [M]byte when N != M
        if (std.mem.startsWith(u8, expected, "[") and expected.len > 1 and expected[1] != ']') {
            // expected is sized
            if (std.mem.startsWith(u8, got, "[") and got.len > 1 and got[1] != ']') {
                return std.mem.eql(u8, got, expected);
            }
            // []byte / []u8 / string / const []u8 </: [N]byte / [N]u8
            if (std.mem.eql(u8, got, "[]byte") or std.mem.eql(u8, got, "[]u8") or std.mem.eql(u8, got, "string") or
                std.mem.eql(u8, got, "const []u8") or std.mem.eql(u8, got, "[]const u8")) return false;
            return std.mem.eql(u8, got, expected);
        }
        return true;
    }
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const g = from_ast.parseDisplayType(state, ta, got, null) catch return false;
    const e = from_ast.parseDisplayType(state, ta, expected, null) catch return false;
    if (ir.isSubtype(g, e)) return true;
    // Literal-type annotations: value match was checked in typecheck; emit only checks parent shape.
    const ep = ir.peelDefined(e);
    if (literalTypeAcceptsDisplay(ep, got, g)) return true;
    // Untyped integer literal display still spells "int" (not "i64"); may coerce into any integer width,
    // including nested `[N]int` / `[2][3]int` and optional integer targets (`?usize`).
    if (isUntypedIntDisplay(got) and untypedIntCoerces(g, e)) return true;
    // Untyped / f64 float literal may narrow to f32 (and `?f32`).
    if (std.mem.eql(u8, got, "float") or std.mem.eql(u8, got, "f64")) {
        const pe = ir.peelDefined(e);
        if (pe == .f32) return true;
        if (ir.optionalPayload(pe)) |payload| {
            if (ir.peelDefined(payload) == .f32) return true;
        }
    }
    return false;
}

fn literalTypeAcceptsDisplay(expected: ir.Type, got_disp: []const u8, got: ir.Type) bool {
    const exp = ir.peelDefined(expected);
    if (exp == .union_) {
        for (exp.union_) |arm| {
            if (literalTypeAcceptsDisplay(arm, got_disp, got)) return true;
        }
        return false;
    }
    if (exp == .str_lit and types.isStringyType(got_disp)) return true;
    if (exp == .int_lit and (isUntypedIntDisplay(got_disp) or got == .i64 or ir.isInteger(got))) return true;
    if (exp == .bool_lit and (got == .u1 or std.mem.eql(u8, got_disp, "bool") or std.mem.eql(u8, got_disp, "boolean") or std.mem.eql(u8, got_disp, "u1"))) return true;
    return false;
}

/// `int` / `number` as spelled by literal inference (before alias normalize to `i64`).
fn isUntypedIntDisplay(s: []const u8) bool {
    if (std.mem.eql(u8, s, "int") or std.mem.eql(u8, s, "number")) return true;
    if (arrayElemSuffix(s)) |elem| return isUntypedIntDisplay(elem);
    return false;
}

fn untypedIntCoerces(g: ir.Type, e: ir.Type) bool {
    const pe = ir.peelDefined(e);
    if (ir.isInteger(pe) and (g == .i64 or ir.peelDefined(g) == .int_lit or ir.peelDefined(g) == .untyped_int)) return true;
    if (ir.isFloat(pe) and (ir.peelDefined(g) == .untyped_int or ir.peelDefined(g) == .untyped_float)) return true;
    if (ir.optionalPayload(pe)) |payload| {
        if (untypedIntCoerces(g, payload)) return true;
    }
    if (g == .array and pe == .array) {
        if (!untypedIntCoerces(g.array.elem.*, pe.array.elem.*)) return false;
        if (pe.array.length == null) return true;
        if (g.array.length == null) return false;
        return g.array.length.? == pe.array.length.?;
    }
    return false;
}

fn arrayElemSuffix(display: []const u8) ?[]const u8 {
    if (display.len < 2 or display[0] != '[') return null;
    if (display[1] == ']') return display[2..];
    var i: usize = 1;
    while (i < display.len and display[i] >= '0' and display[i] <= '9') : (i += 1) {}
    if (i < display.len and display[i] == ']') return display[i + 1 ..];
    return null;
}

fn inferDeclType(state: *CompilerState, value: *ast.Node) ?[]const u8 {
    return switch (value.*) {
        .struct_init => |s| if (s.type_expr) |te| types.resolveStructName(state, te) else null,
        .array_literal => |a| blk: {
            if (a.elements.len == 0) {
                const s = std.fmt.allocPrint(state.allocator, "[0]unknown", .{}) catch break :blk null;
                state.owned.append(state.allocator, s) catch {};
                break :blk s;
            }
            const elem = inferDeclType(state, a.elements[0]) orelse "unknown";
            const s = std.fmt.allocPrint(state.allocator, "[{d}]{s}", .{ a.elements.len, elem }) catch break :blk null;
            state.owned.append(state.allocator, s) catch {};
            break :blk s;
        },
        .literal => |lit| switch (lit.literal_type) {
            .string => "const []u8",
            .boolean => "u1",
            .null => "null",
            .number, .hex, .octal, .binary => if (std.mem.indexOfScalar(u8, lit.value, '.') != null) "float" else "int",
        },
        .call => types.resolveType(state, value),
        .try_expr => types.resolveType(state, value),
        .index => types.resolveType(state, value),
        .unary => |u| inferDeclType(state, u.arg),
        .binary => |b| blk: {
            const lt = inferDeclType(state, b.left);
            const rt = inferDeclType(state, b.right);
            if (lt != null and rt != null) {
                if (std.mem.eql(u8, lt.?, "float") or std.mem.eql(u8, rt.?, "float")) break :blk "float";
                if (std.mem.eql(u8, lt.?, "int") and std.mem.eql(u8, rt.?, "int")) break :blk "int";
            }
            break :blk types.resolveType(state, value);
        },
        .primary => types.resolveType(state, value),
        .member => types.resolveType(state, value),
        else => null,
    };
}

fn checkLocalDup(state: *CompilerState, name: []const u8) !void {
    var i = state.locals.items.len;
    while (i > 0) {
        i -= 1;
        const local = state.locals.items[i];
        if (local.depth < state.scope_depth) break;
        if (std.mem.eql(u8, local.name, name)) {
            return compile_errors.compileFailFmt(state, "Variable '{s}' already declared in this scope", .{name});
        }
    }
}

pub fn compileExtern(state: *CompilerState, ext: *const ast.Extern) !void {
    _ = ext;
    return compile_errors.compileFailFmt(state, "extern declarations are native-only", .{});
}

pub fn compileStruct(state: *CompilerState, s: *const ast.StructDecl) !void {
    var type_map = std.StringHashMap([]const u8).init(state.allocator);
    var field_irs: std.StringHashMapUnmanaged(ir.Type) = .{};
    var field_list: std.ArrayList(layout.FieldSpec) = .empty;
    defer field_list.deinit(state.allocator);

    const field_names = try state.allocator.alloc([]const u8, s.fields.len);
    for (s.fields, 0..) |field, i| {
        field_names[i] = field.name;
        var disp: []const u8 = "int";
        if (field.type_annotation) |ta| {
            disp = (try from_ast.typeAstToDisplayQualified(ta, state)) orelse "unknown";
        }
        try type_map.put(field.name, disp);
        const field_ir = if (field.type_annotation) |ann|
            from_ast.typeFromAst(ann, state, state.typeAlloc()) catch ir.namedType(disp)
        else
            ir.namedType(disp);
        try field_irs.put(state.allocator, field.name, field_ir);
        try field_list.append(state.allocator, .{ .name = field.name, .type_name = disp });
    }
    var field_metadata: std.StringHashMapUnmanaged(state_mod.FieldMetadata) = .{};
    for (s.fields) |field| {
        try field_metadata.put(state.allocator, field.name, .{
            .is_public = field.is_public or s.is_extern,
            .is_readonly = field.is_readonly,
            .default = field.default,
        });
    }
    const laid = try layout.layoutFieldsWithState(state, state.allocator, field_list.items);
    if (state.structs.fetchRemove(s.name)) |kv| {
        var old = kv.value;
        old.offsets.deinit();
        old.types.deinit();
        old.field_irs.deinit(state.allocator);
        old.field_metadata.deinit(state.allocator);
        if (old.field_names.len > 0) state.allocator.free(old.field_names);
    }
    try state.structs.put(s.name, .{
        .name = s.name,
        .size = laid.size,
        .alignment = laid.alignment,
        .is_extern = s.is_extern,
        .abi = s.abi,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
        .field_metadata = field_metadata,
        .field_names = field_names,
    });

    // Qualify method names to Struct::method for dispatch
    for (s.methods) |m| {
        if (m.* != .function_decl) continue;
        if (std.mem.indexOf(u8, m.function_decl.name, "::") != null) continue;
        const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ s.name, m.function_decl.name });
        try state.owned.append(state.allocator, q);
        // Update pending function registry key
        if (state.functions.fetchRemove(m.function_decl.name)) |kv| {
            var def = kv.value;
            m.function_decl.name = q;
            def.node = m;
            try state.functions.put(q, def);
        } else {
            m.function_decl.name = q;
        }
    }
}

pub fn compileEnum(state: *CompilerState, e: *const ast.EnumDecl) !void {
    if (e.params.len > 0) {
        return compile_errors.compileFailFmt(
            state,
            "Enum '{s}' cannot take type parameters: variants carry no types to parameterize",
            .{e.name},
        );
    }
    var variants = std.StringHashMap(i32).init(state.allocator);
    var string_values: ?std.StringHashMap([]const u8) = null;
    errdefer if (string_values) |*sv| sv.deinit();
    var next: i32 = 0;
    for (e.variants) |variant| {
        if (variants.contains(variant.name)) {
            variants.deinit();
            return compile_errors.compileFailFmt(state, "Duplicate enum variant '{s}' in '{s}'", .{ variant.name, e.name });
        }
        // Explicit initializer: `Red = 3` / `Red = "crimson"`. A string value
        // marks the whole enum as a string enum (stored verbatim; numeric
        // enums keep the auto-increment ordinal).
        if (variant.value) |val_node| switch (val_node.*) {
            .literal => |lit| switch (lit.literal_type) {
                .number, .hex, .octal, .binary => {
                    const parsed = std.fmt.parseInt(i32, lit.value, 0) catch
                        return compile_errors.compileFailFmt(state, "Invalid enum variant value '{s}' for '{s}.{s}'", .{ lit.value, e.name, variant.name });
                    try variants.put(variant.name, parsed);
                    next = parsed + 1;
                },
                .string => {
                    if (string_values == null) string_values = std.StringHashMap([]const u8).init(state.allocator);
                    try string_values.?.put(variant.name, lit.value);
                    try variants.put(variant.name, @intCast(next));
                    next += 1;
                },
                else => {
                    return compile_errors.compileFailFmt(state, "Enum variant value for '{s}.{s}' must be an integer or string literal", .{ e.name, variant.name });
                },
            },
            else => {
                return compile_errors.compileFailFmt(state, "Enum variant value for '{s}.{s}' must be a literal", .{ e.name, variant.name });
            },
        } else {
            try variants.put(variant.name, next);
            next += 1;
        }
    }
    if (state.enums.fetchRemove(e.name)) |kv| {
        var old = kv.value;
        old.variants.deinit();
        if (old.string_values) |*sv| sv.deinit();
    }
    try state.enums.put(e.name, .{
        .name = e.name,
        .variants = variants,
        .string_values = string_values,
    });
}

pub fn compileErrorDecl(state: *CompilerState, e: *const ast.ErrorDecl) !void {
    if (state.structs.contains(e.name) or state.enums.contains(e.name) or state.typedefs.contains(e.name)) {
        return compile_errors.compileFailFmt(state, "Type name '{s}' already used", .{e.name});
    }
    var variants = std.StringHashMap([]const u8).init(state.allocator);
    for (e.variants) |name| {
        if (variants.contains(name)) {
            variants.deinit();
            return compile_errors.compileFailFmt(state, "Duplicate error member '{s}' in '{s}'", .{ name, e.name });
        }
        try variants.put(name, e.name);
    }
    if (state.error_sets.fetchRemove(e.name)) |kv| {
        var old = kv.value;
        old.variants.deinit();
    }
    try state.error_sets.put(e.name, .{
        .name = e.name,
        .variants = variants,
    });
}

pub fn compileTypeDecl(state: *CompilerState, td: *const ast.TypeDecl) !void {
    if (state.structs.contains(td.name) or state.enums.contains(td.name) or state.error_sets.contains(td.name)) {
        return compile_errors.compileFailFmt(state, "Type name '{s}' already used by a struct, enum, or error set", .{td.name});
    }
    if (state.typedefs.get(td.name)) |existing| {
        if (!existing.stub) {
            return compile_errors.compileFailFmt(state, "Duplicate type '{s}'", .{td.name});
        }
    }
    if (ir.isBuiltinTypeName(td.name)) {
        return compile_errors.compileFailFmt(state, "Cannot redefine builtin type '{s}'", .{td.name});
    }
    const disp = (try from_ast.typeAstToDisplayQualified(td.type_expr, state)) orelse {
        return compile_errors.compileFailFmt(state, "Invalid type expression for '{s}'", .{td.name});
    };
    try state.typedefs.put(td.name, .{
        .name = td.name,
        .underlying = disp,
        .ir = try from_ast.typeFromAst(td.type_expr, state, state.typeAlloc()),
        .distinct = td.distinct,
        .stub = false,
    });
    // Shape / merged-intersection RHS: layout under typedef name and display key.
    if (disp.len > 0 and disp[0] == '{') {
        if (td.type_expr.* == .shape_type) {
            try registerShapeLayout(state, td.name, &td.type_expr.shape_type);
            if (!std.mem.eql(u8, td.name, disp)) {
                try registerShapeLayout(state, disp, &td.type_expr.shape_type);
            }
        } else {
            try from_ast.ensureShapeLayoutFromDisplay(state, disp);
            if (!std.mem.eql(u8, td.name, disp)) {
                try from_ast.ensureShapeLayoutFromDisplayAs(state, disp, td.name);
            }
        }
    }
    if (std.mem.indexOf(u8, disp, " | ") != null) {
        try from_ast.ensureUnionLayoutFromDisplay(state, td.name);
        try from_ast.ensureUnionLayoutFromDisplay(state, disp);
    }
}

fn registerShapeLayout(state: *CompilerState, key: []const u8, shape: *const ast.ShapeType) !void {
    if (state.structs.contains(key)) return;
    var type_map = std.StringHashMap([]const u8).init(state.allocator);
    var field_irs: std.StringHashMapUnmanaged(ir.Type) = .{};
    var field_list: std.ArrayList(layout.FieldSpec) = .empty;
    defer field_list.deinit(state.allocator);

    for (shape.fields) |field| {
        var field_disp: []const u8 = "int";
        if (field.type_annotation) |ta| {
            field_disp = (try from_ast.typeAstToDisplayQualified(ta, state)) orelse "unknown";
        }
        try type_map.put(field.name, field_disp);
        const field_ir = if (field.type_annotation) |ann|
            from_ast.typeFromAst(ann, state, state.typeAlloc()) catch ir.namedType(field_disp)
        else
            ir.namedType(field_disp);
        try field_irs.put(state.allocator, field.name, field_ir);
        try field_list.append(state.allocator, .{ .name = field.name, .type_name = field_disp });
    }
    const laid = try layout.layoutFields(state.allocator, field_list.items);
    try state.structs.put(key, .{
        .name = key,
        .size = laid.size,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
    });
}

fn widthCastKind(node: *ast.Node) ?u8 {
    if (node.* != .primary or node.primary.kind != .identifier) return null;
    if (widths.fromName(node.primary.name)) |w| {
        if (w == .i64 or w == .isize or w == .f64 or w == .fsize) return null;
        return @intFromEnum(w);
    }
    return null;
}
