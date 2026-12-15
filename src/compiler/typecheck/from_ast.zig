const std = @import("std");
const ast = @import("../../ast/root.zig");
const ir = @import("ir.zig");
const state_mod = @import("../state.zig");
const compile_error = @import("../../errors/compile.zig");
const layout = @import("../layout.zig");
const expr_path = @import("../path.zig");

pub const FromAstError = error{ OutOfMemory, CompileError, Overflow, InvalidCharacter };

pub const CType = state_mod.CType;

fn rejectForbiddenUnionArms(state: ?*state_mod.CompilerState, left: ir.Type, right: ir.Type) FromAstError!void {
    const has_error = ir.isErrorArm(left) or ir.isErrorArm(right);
    // A forward `@alias` RHS is still a stub while function signatures are
    // registered, so the other arm can be `unknown`. Defer the decision: the
    // resolved signature is validated again once declarations are compiled.
    const unresolved = ir.isUnknown(left) or ir.isUnknown(right);
    for ([_]ir.Type{ left, right }) |arm| {
        if (!ir.isForbiddenUnionArm(arm)) continue;
        // `void | E` is the error-union spelling for a fallible operation with
        // no success value. `void` on its own is still not a union arm.
        if (ir.isVoid(arm) and (has_error or unresolved)) continue;
        if (state) |st| {
            const d = ir.displayType(&st.decls, arm);
            return compile_error.compileFailFmt(st, "'{s}' cannot appear in a union (or optional); '{s}' is not a value-carrying union arm", .{ d, d });
        }
        return error.CompileError;
    }
}

/// Convert AST type node → Type IR. Validates unknown struct names when state is set.
pub fn typeFromAst(node: ?*ast.Node, state: ?*state_mod.CompilerState, ta: ir.TypeAlloc) FromAstError!ir.Type {
    const n = node orelse return ir.TUnknown;
    return switch (n.*) {
        .primary => |p| try resolveNamedType(p.name, state, ta),
        .literal => |lit| try literalTypeFromAst(state, lit),
        .array_type => |a| blk: {
            const elem = try typeFromAst(a.elem, state, ta);
            var length: ?usize = null;
            if (a.length_text) |text| {
                const parsed_len = parseArrayLengthString(text) catch |err| {
                    if (state) |st| {
                        return compile_error.compileFailFmt(st, "Invalid array length '{s}'", .{text});
                    }
                    return err;
                };
                length = parsed_len;
            }
            break :blk try ta.arrayType(elem, length, a.is_const);
        },
        .tuple_type => |t| blk: {
            var elems: std.ArrayList(ir.Type) = .empty;
            defer elems.deinit(ta.allocator);
            for (t.elems) |e| {
                try elems.append(ta.allocator, try typeFromAst(e, state, ta));
            }
            break :blk try ta.tupleType(elems.items);
        },
        .pointer_type => |p| try ta.ptrType(try typeFromAst(p.elem, state, ta)),
        .func_type => |f| blk: {
            var params: std.ArrayList(ir.Type) = .empty;
            defer params.deinit(ta.allocator);
            for (f.params) |p| {
                try params.append(ta.allocator, try typeFromAst(p, state, ta));
            }
            const ret = if (f.return_type) |rt| try typeFromAst(rt, state, ta) else ir.TUnknown;
            break :blk if (f.is_escaping)
                try ta.taskType(params.items, ret, f.is_variadic, &.{})
            else
                try ta.funcType(params.items, ret, f.is_variadic, &.{});
        },
        .shape_type => |s| blk: {
            var fields: std.ArrayList(ir.ShapeField) = .empty;
            defer fields.deinit(ta.allocator);
            for (s.fields) |f| {
                const ty = try typeFromAst(f.type_annotation, state, ta);
                try fields.append(ta.allocator, .{ .name = f.name, .ty = ty });
            }
            break :blk try ta.shapeType(fields.items);
        },
        .union_type => |u| blk: {
            const left = try typeFromAst(u.left, state, ta);
            const right = try typeFromAst(u.right, state, ta);
            try rejectForbiddenUnionArms(state, left, right);
            break :blk try ta.unionType(&.{ left, right });
        },
        .intersection_type => |ix| blk: {
            const left = try typeFromAst(ix.left, state, ta);
            const right = try typeFromAst(ix.right, state, ta);
            break :blk try intersectTypes(state, ta, left, right);
        },
        .binary => |b| blk: {
            if (std.mem.eql(u8, b.operator, "|")) {
                const left = try typeFromAst(b.left, state, ta);
                const right = try typeFromAst(b.right, state, ta);
                if (left != .unknown and right != .unknown) {
                    try rejectForbiddenUnionArms(state, left, right);
                    break :blk try ta.unionType(&.{ left, right });
                }
            } else if (std.mem.eql(u8, b.operator, "&")) {
                const left = try typeFromAst(b.left, state, ta);
                const right = try typeFromAst(b.right, state, ta);
                if (left != .unknown and right != .unknown) {
                    break :blk try intersectTypes(state, ta, left, right);
                }
            }
            break :blk ir.TUnknown;
        },
        .member => try resolveImportedType(n, state, ta),
        // Type-returning expression (`@typeOf(x)`): typecheck resolved it in context.
        .call => blk: {
            const st = state orelse break :blk ir.TUnknown;
            if (st.type_call_ir_results.get(n)) |t| break :blk t;
            break :blk ir.TUnknown;
        },
        else => ir.TUnknown,
    };
}

fn externFail(
    state: *state_mod.CompilerState,
    loc: ast.Location,
    comptime fmt: []const u8,
    args: anytype,
) FromAstError {
    const path = if (loc.path.len > 0) loc.path else state.diag_path;
    const line = if (loc.line > 0) loc.line else 1;
    const column = if (loc.column > 0) loc.column else 1;
    return compile_error.compileFailAt(state, path, line, column, fmt, args);
}

fn isExternScalar(t: ir.Type) bool {
    return switch (t) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize => true,
        else => false,
    };
}

fn isExternPointee(t: ir.Type) bool {
    if (ir.optionalPayload(t)) |payload| {
        return isExternPointee(payload);
    }
    // Nominal types (`@type Gid = u32`) reach C as their underlying width.
    const p = ir.peelDefined(t);
    return isExternScalar(p) or p == .c_str or p == .struct_ or p == .func or p == .ptr;
}

fn isNullTypeNode(node: *const ast.Node) bool {
    return node.* == .primary and std.mem.eql(u8, node.primary.name, "null");
}

/// Reject spellings that flatten into the same IR (`??c_str`) or that are not
/// optionals at all; `typeFromAst` alone cannot tell them apart after flattening.
fn checkExternTypeSyntax(
    state: *state_mod.CompilerState,
    node: *const ast.Node,
    loc: ast.Location,
) FromAstError!void {
    switch (node.*) {
        .union_type => |u| {
            if (u.left.* == .union_type or u.right.* == .union_type) {
                return externFail(state, loc, "Nested optionals are not supported in extern signatures", .{});
            }
            if (!isNullTypeNode(u.left) and !isNullTypeNode(u.right)) {
                return externFail(state, loc, "Only optional types ('?T') are supported in extern signatures", .{});
            }
        },
        .pointer_type => |p| try checkExternTypeSyntax(state, p.elem, loc),
        else => {},
    }
}

fn externTypeDisplay(state: *state_mod.CompilerState, node: *ast.Node, t: ir.Type) []const u8 {
    return (typeAstToDisplay(node, state) catch null) orelse ir.displayType(&state.decls, t);
}

/// Where an extern C type appears; controls `void` and missing-type handling.
pub const ExternTypeRole = enum { parameter, return_type, data };

/// Convert a registered C type back to IR (data reads, emitter binding types).
pub fn externCTypeToIr(ta: ir.TypeAlloc, ct: state_mod.CType) !ir.Type {
    return switch (ct) {
        .scalar => |t| t,
        .c_str => ir.TCStr,
        .optional_c_str => blk: {
            var arms = [_]ir.Type{ ir.TCStr, ir.TNull };
            break :blk try ta.unionType(&arms);
        },
        .ptr => |t| t,
        .optional_ptr => |t| blk: {
            var arms = [_]ir.Type{ t, ir.TNull };
            break :blk try ta.unionType(&arms);
        },
        .func_ptr => |t| t,
        .optional_func_ptr => |t| blk: {
            var arms = [_]ir.Type{ t, ir.TNull };
            break :blk try ta.unionType(&arms);
        },
    };
}

fn checkExternFuncSignature(
    state: *state_mod.CompilerState,
    node: *ast.Node,
    t: ir.Type,
    loc: ast.Location,
) FromAstError!void {
    const f = t.func;
    for (f.params) |p| {
        _ = try ctypeFromIr(state, node, p, .parameter, loc);
    }
    _ = try ctypeFromIr(state, node, f.ret.*, .return_type, loc);
}

fn ctypeFromIr(
    state: *state_mod.CompilerState,
    node: *ast.Node,
    t: ir.Type,
    role: ExternTypeRole,
    loc: ast.Location,
) FromAstError!state_mod.CType {
    if (ir.optionalPayload(t)) |payload| {
        if (payload == .c_str) return .{ .optional_c_str = {} };
        if (payload == .ptr) {
            const inner = payload.ptr.*;
            if (!isExternPointee(inner)) {
                return externFail(state, loc, "Unsupported C type '{s}' in extern signature", .{externTypeDisplay(state, node, t)});
            }
            return .{ .optional_ptr = payload };
        }
        if (payload == .func) {
            try checkExternFuncSignature(state, node, payload, loc);
            return .{ .optional_func_ptr = payload };
        }
        return externFail(
            state,
            loc,
            "Unsupported optional extern type '{s}' (only '?c_str', '?*T', and '?@func' are supported)",
            .{externTypeDisplay(state, node, t)},
        );
    }
    const peeled = ir.peelDefined(t);
    if (peeled == .c_str) return .{ .c_str = {} };
    if (peeled == .ptr) {
        if (!isExternPointee(peeled.ptr.*)) {
            return externFail(state, loc, "Unsupported C type '{s}' in extern signature", .{externTypeDisplay(state, node, t)});
        }
        return .{ .ptr = peeled };
    }
    if (t == .func) {
        try checkExternFuncSignature(state, node, t, loc);
        return .{ .func_ptr = t };
    }
    if (t == .void) {
        return switch (role) {
            .return_type => .{ .scalar = t },
            .parameter => externFail(state, loc, "Extern parameters cannot have type 'void'", .{}),
            .data => externFail(state, loc, "Extern data symbols cannot have type 'void'", .{}),
        };
    }
    // A C function that never returns (exit, abort, _Exit, …) maps to Zig
    // `noreturn`, so wrappers can declare `: never` instead of `: void`.
    if (t == .never) {
        return switch (role) {
            .return_type => .{ .scalar = t },
            .parameter => externFail(state, loc, "Extern parameters cannot have type 'never'", .{}),
            .data => externFail(state, loc, "Extern data symbols cannot have type 'never'", .{}),
        };
    }
    if (isExternScalar(peeled)) return .{ .scalar = peeled };
    return externFail(
        state,
        loc,
        "Unsupported C type '{s}' in extern signature; allowed types are scalars, 'c_str', '?c_str', '*T', '?*T', and '@func'",
        .{externTypeDisplay(state, node, t)},
    );
}

/// Resolve and validate one extern parameter/return/data type.
pub fn resolveExternCType(
    state: *state_mod.CompilerState,
    node: ?*ast.Node,
    role: ExternTypeRole,
    loc: ast.Location,
) FromAstError!state_mod.CType {
    const n = node orelse {
        return switch (role) {
            .return_type => .{ .scalar = ir.TVoid },
            .parameter => externFail(state, loc, "Extern parameters require an explicit type", .{}),
            .data => externFail(state, loc, "Extern data symbols require an explicit type", .{}),
        };
    };
    try checkExternTypeSyntax(state, n, loc);
    const t = try typeFromAst(n, state, state.typeAlloc());
    return ctypeFromIr(state, n, t, role, loc);
}

/// Intrinsics whose result is a `type` value.
const type_returning_intrinsics = [_][]const u8{ "@typeOf", "@fieldType" };

/// `@typeOf(...)`, any other intrinsic call that yields a `type`, or a call to
/// a user type function (`Opt(i64)`).
pub fn isTypeCall(state: ?*state_mod.CompilerState, node: *const ast.Node) bool {
    if (node.* != .call) return false;
    const callee = node.call.callee;
    if (callee.* == .primary) {
        for (type_returning_intrinsics) |name| {
            if (std.mem.eql(u8, callee.primary.name, name)) return true;
        }
    }
    const st = state orelse return false;
    const name = if (callee.* == .primary)
        callee.primary.name
    else
        (expr_path.tryResolveStaticPath(st, callee) catch null) orelse return false;
    // `Name(T)` — a generic struct instantiation is a type, not a value.
    if (st.hasStructTemplateExact(name)) return true;
    const template = st.funcTemplateNodeByName(name) orelse return false;
    const rt = template.function_decl.return_type orelse return false;
    return rt.* == .primary and std.mem.eql(u8, rt.primary.name, "type");
}

/// True when a type AST contains a call node anywhere (e.g. `?@typeOf(x)`).
pub fn typeNodeHasCall(node: ?*ast.Node) bool {
    const n = node orelse return false;
    return switch (n.*) {
        .call => true,
        .array_type => |a| typeNodeHasCall(a.elem),
        .tuple_type => |t| blk: {
            for (t.elems) |e| if (typeNodeHasCall(e)) break :blk true;
            break :blk false;
        },
        .pointer_type => |p| typeNodeHasCall(p.elem),
        .func_type => |f| blk: {
            for (f.params) |p| if (typeNodeHasCall(p)) break :blk true;
            break :blk typeNodeHasCall(f.return_type);
        },
        .shape_type => |s| blk: {
            for (s.fields) |f| if (typeNodeHasCall(f.type_annotation)) break :blk true;
            break :blk false;
        },
        .union_type => |u| typeNodeHasCall(u.left) or typeNodeHasCall(u.right),
        .intersection_type => |ix| typeNodeHasCall(ix.left) or typeNodeHasCall(ix.right),
        .binary => |b| typeNodeHasCall(b.left) or typeNodeHasCall(b.right),
        else => false,
    };
}

/// Merge two shape types **or** two error sets. Mixed shape/error → error.
fn intersectTypes(
    state: ?*state_mod.CompilerState,
    ta: ir.TypeAlloc,
    left: ir.Type,
    right: ir.Type,
) FromAstError!ir.Type {
    const lp = ir.peelDefined(left);
    const rp = ir.peelDefined(right);
    if (lp == .error_set and rp == .error_set) {
        // Member-merge: same assignability as `A | B`, plus duplicate-name conflict check.
        if (state) |st| try mergeErrorSets(st, lp.error_set, rp.error_set);
        return try ta.unionType(&.{ left, right });
    }
    if (lp == .error_set or rp == .error_set or lp == .error_lit or rp == .error_lit) {
        if (state) |st| {
            return compile_error.compileFailFmt(st, "'&' cannot mix error sets with other types", .{});
        }
        return error.CompileError;
    }
    return intersectShapes(state, ta, left, right);
}

/// `&` on error sets: duplicate member names across sets are a compile error.
/// On success, registers a synthetic merged set (for exhaustiveness) under `A&B`.
fn mergeErrorSets(state: *state_mod.CompilerState, left_id: ir.DeclId, right_id: ir.DeclId) FromAstError!void {
    const left = state.declName(left_id);
    const right = state.declName(right_id);
    const ld = state.errorSetDefById(left_id) orelse {
        return compile_error.compileFailFmt(state, "Unknown error set '{s}'", .{left});
    };
    const rd = state.errorSetDefById(right_id) orelse {
        return compile_error.compileFailFmt(state, "Unknown error set '{s}'", .{right});
    };
    var lit = ld.variants.iterator();
    while (lit.next()) |e| {
        const name = e.key_ptr.*;
        if (rd.variants.get(name)) |r_origin| {
            const l_origin = e.value_ptr.*;
            if (!std.mem.eql(u8, l_origin, r_origin)) {
                return compile_error.compileFailFmt(
                    state,
                    "Conflicting error member '{s}' in '{s}' & '{s}' (from '{s}' and '{s}')",
                    .{ name, left, right, l_origin, r_origin },
                );
            }
        }
    }
    const syn = try std.fmt.allocPrint(state.allocator, "{s}&{s}", .{ left, right });
    try state.owned.append(state.allocator, syn);
    if (state.hasErrorSetExact(syn)) return;
    var variants = std.StringHashMap([]const u8).init(state.allocator);
    errdefer variants.deinit();
    var lit2 = ld.variants.iterator();
    while (lit2.next()) |e| try variants.put(e.key_ptr.*, e.value_ptr.*);
    var rit = rd.variants.iterator();
    while (rit.next()) |e| {
        if (!variants.contains(e.key_ptr.*)) try variants.put(e.key_ptr.*, e.value_ptr.*);
    }
    const syn_id = try state.errorSetDeclId(syn);
    try state.error_sets.put(syn_id, .{ .name = syn, .variants = variants });
}

/// Merge two shape types (peeling `@type` wrappers). Duplicate field names must `typeEquals`.
fn intersectShapes(
    state: ?*state_mod.CompilerState,
    ta: ir.TypeAlloc,
    left: ir.Type,
    right: ir.Type,
) FromAstError!ir.Type {
    const lf = ir.shapeFieldsOf(left) orelse {
        if (state) |st| {
            const d = try ir.displayTypeAlloc(st.allocator, &st.decls, left);
            defer st.allocator.free(d);
            return compile_error.compileFailFmt(st, "'&' only on shape types, got '{s}'", .{d});
        }
        return error.CompileError;
    };
    const rf = ir.shapeFieldsOf(right) orelse {
        if (state) |st| {
            const d = try ir.displayTypeAlloc(st.allocator, &st.decls, right);
            defer st.allocator.free(d);
            return compile_error.compileFailFmt(st, "'&' only on shape types, got '{s}'", .{d});
        }
        return error.CompileError;
    };

    var fields: std.ArrayList(ir.ShapeField) = .empty;
    defer fields.deinit(ta.allocator);
    try fields.appendSlice(ta.allocator, lf);

    for (rf) |rfield| {
        var found = false;
        for (fields.items) |*existing| {
            if (std.mem.eql(u8, existing.name, rfield.name)) {
                if (!ir.typeEquals(existing.ty, rfield.ty)) {
                    if (state) |st| {
                        const lt = try ir.displayTypeAlloc(st.allocator, &st.decls, existing.ty);
                        defer st.allocator.free(lt);
                        const rt = try ir.displayTypeAlloc(st.allocator, &st.decls, rfield.ty);
                        defer st.allocator.free(rt);
                        return compile_error.compileFailFmt(
                            st,
                            "Conflicting types for field '{s}' in shape intersection ('{s}' vs '{s}')",
                            .{ rfield.name, lt, rt },
                        );
                    }
                    return error.CompileError;
                }
                found = true;
                break;
            }
        }
        if (!found) try fields.append(ta.allocator, rfield);
    }
    return try ta.shapeType(fields.items);
}

fn literalTypeFromAst(state: ?*state_mod.CompilerState, lit: ast.Literal) FromAstError!ir.Type {
    return switch (lit.literal_type) {
        .string => .{ .str_lit = lit.value },
        .boolean => .{ .bool_lit = std.mem.eql(u8, lit.value, "true") },
        .number, .hex, .octal, .binary => blk: {
            if (std.mem.indexOfScalar(u8, lit.value, '.') != null or
                std.mem.indexOfScalar(u8, lit.value, 'e') != null or
                std.mem.indexOfScalar(u8, lit.value, 'E') != null)
            {
                if (state) |st| {
                    return compile_error.compileFailFmt(st, "Float literals are not valid types (use f32/f64)", .{});
                }
                return error.CompileError;
            }
            const n: i64 = switch (lit.literal_type) {
                .hex => std.fmt.parseInt(i64, lit.value[2..], 16) catch return error.CompileError,
                .octal => std.fmt.parseInt(i64, lit.value[2..], 8) catch return error.CompileError,
                .binary => std.fmt.parseInt(i64, lit.value[2..], 2) catch return error.CompileError,
                else => std.fmt.parseInt(i64, lit.value, 10) catch return error.CompileError,
            };
            break :blk .{ .int_lit = n };
        },
        .null => ir.TNull,
    };
}

/// A generic struct used without arguments — name it with the arguments it
/// needs so there is something concrete to lay out.
fn missingTypeArgs(state: *state_mod.CompilerState, name: []const u8) FromAstError {
    const bare = ir.cleanTypeName(name);
    return compile_error.compileFailFmt(
        state,
        "Generic struct '{s}' needs type arguments, e.g. '{s}(T)'",
        .{ bare, bare },
    );
}

pub fn resolveNamedType(name: []const u8, state: ?*state_mod.CompilerState, ta: ir.TypeAlloc) FromAstError!ir.Type {
    if (state) |st| {
        // Probe without interning: `namedType` would mint a def-less twin
        // under the short spelling alongside the canonical declaration.
        if (ir.namedTypeScalar(name)) |t| return t;
        if (st.hasTypedefExact(name)) {
            return try resolveTypedef(st, ta, name, null);
        }
        if (st.errorSetIdExact(name)) |eid| return .{ .error_set = eid };
        if (st.enumIdExact(name)) |eid| return .{ .enum_ = eid };
        if (st.structIdExact(name)) |sid| return .{ .struct_ = sid };
        // Scope resolution (phase D): the writing module's namespace, then
        // the entry module, then a unique program-wide candidate. Multiple
        // candidates are an ambiguity error, never a prefix tie-break.
        const module_key = st.currentModuleKey();
        for ([_]state_mod.NamespaceKind{ .typedef_t, .error_set_t, .enum_t, .struct_t }) |kind| {
            switch (st.resolveScoped(kind, name, module_key)) {
                .found => |id| {
                    const qname = st.declName(id);
                    return switch (kind) {
                        .typedef_t => try resolveTypedef(st, ta, qname, null),
                        .error_set_t => .{ .error_set = id },
                        .enum_t => .{ .enum_ = id },
                        .struct_t => blk: {
                            if (st.hasStructTemplateExact(qname)) return missingTypeArgs(st, qname);
                            break :blk .{ .struct_ = id };
                        },
                        else => unreachable,
                    };
                },
                .ambiguous => {
                    return compile_error.compileFailFmt(st, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ ir.cleanTypeName(name), ir.cleanTypeName(name) });
                },
                .not_found => continue,
            }
        }
        if (st.hasStructTemplateExact(name)) return missingTypeArgs(st, name);
        return compile_error.compileFailFmt(st, "Unknown type '{s}'", .{ir.cleanTypeName(name)});
    }
    // Without state there is no declaration table to intern into; only
    // builtin names resolve (callers fall back on error).
    if (ir.namedTypeScalar(name)) |scalar| return scalar;
    return error.CompileError;
}

fn resolveTypedef(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    name: []const u8,
    stack: ?*std.StringHashMap(void),
) FromAstError!ir.Type {
    const td = state.typedefDefByName(name) orelse {
        return compile_error.compileFailFmt(state, "Unknown type '{s}'", .{name});
    };

    var owned_stack: ?std.StringHashMap(void) = null;
    defer if (owned_stack) |*s| s.deinit();
    const seen = stack orelse blk: {
        owned_stack = std.StringHashMap(void).init(ta.allocator);
        break :blk &owned_stack.?;
    };
    if (seen.contains(name)) {
        return compile_error.compileFailFmt(state, "Cyclic type definition involving '{s}'", .{name});
    }
    try seen.put(name, {});

    // Forward stub: name is known but RHS not compiled yet.
    if (td.stub or td.underlying.len == 0) {
        if (td.distinct) return try ta.definedType(&state.decls, td.name, ir.TUnknown);
        return ir.TUnknown;
    }

    const under = td.ir orelse {
        return compile_error.compileFailFmt(state, "Type '{s}' has no canonical type; its definition was not resolved", .{name});
    };
    if (!td.distinct) return under;
    return try ta.definedType(&state.decls, td.name, under);
}

/// Resolve a named `@type` / `@alias` / generic parameter to canonical IR.
pub fn resolveTypedefType(state: *state_mod.CompilerState, ta: ir.TypeAlloc, name: []const u8) FromAstError!ir.Type {
    return resolveTypedef(state, ta, name, null);
}

/// Resolve a bare type name to its binder key through module namespaces
/// (phase D): exact key, then the current module's namespace, then the
/// entry module, then a unique program-wide candidate. Ambiguity is a miss
/// here (soft lookups); `resolveDisplayKey` turns it into a diagnostic for
/// the hard resolution paths.
fn findScopedKey(state: *const state_mod.CompilerState, kind: state_mod.NamespaceKind, map: anytype, name: []const u8) ?[]const u8 {
    if (map.contains(name)) return name;
    return switch (state.resolveScoped(kind, name, state.currentModuleKey())) {
        .found => |id| state.declName(id),
        else => null,
    };
}

/// Hard variant of `findScopedKey`: ambiguity reports instead of missing.
fn resolveDisplayKey(state: *state_mod.CompilerState, kind: state_mod.NamespaceKind, map: anytype, name: []const u8) FromAstError!?[]const u8 {
    if (map.contains(name)) return name;
    return switch (state.resolveScoped(kind, name, state.currentModuleKey())) {
        .found => |id| state.declName(id),
        .ambiguous => {
            const shown = ir.cleanTypeName(name);
            return compile_error.compileFailFmt(state, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ shown, shown });
        },
        .not_found => null,
    };
}

pub fn findStructKey(state: *const state_mod.CompilerState, name: []const u8) ?[]const u8 {
    const id = state.structIdByName(name) orelse return null;
    return state.declName(id);
}

pub fn findEnumKey(state: *const state_mod.CompilerState, name: []const u8) ?[]const u8 {
    const id = state.enumIdByName(name) orelse return null;
    return state.declName(id);
}

pub fn findErrorSetKey(state: *const state_mod.CompilerState, name: []const u8) ?[]const u8 {
    const id = state.errorSetIdByName(name) orelse return null;
    return state.declName(id);
}

pub fn findTypedefKey(state: *const state_mod.CompilerState, name: []const u8) ?[]const u8 {
    const id = state.typedefIdByName(name) orelse return null;
    return state.declName(id);
}

/// Like `ir.parseDisplayType` but resolves `@type` / `@alias` / structs / enums via `state`.
pub fn parseDisplayType(
    state: ?*state_mod.CompilerState,
    ta: ir.TypeAlloc,
    s_in: []const u8,
    cycle: ?*std.StringHashMap(void),
) FromAstError!ir.Type {
    const s = std.mem.trim(u8, s_in, " \t");
    const union_parts = try ir.splitTopLevel(ta.allocator, s, " | ");
    defer ta.allocator.free(union_parts);
    if (union_parts.len > 1) {
        var arms: std.ArrayList(ir.Type) = .empty;
        defer arms.deinit(ta.allocator);
        for (union_parts) |part| {
            try arms.append(ta.allocator, try parseDisplayType(state, ta, part, cycle));
        }
        var has_error = false;
        var unresolved = false;
        for (arms.items) |arm| {
            if (ir.isErrorArm(arm)) has_error = true;
            if (ir.isUnknown(arm)) unresolved = true;
        }
        for (arms.items) |arm| {
            if (!ir.isForbiddenUnionArm(arm)) continue;
            if (ir.isVoid(arm) and (has_error or unresolved)) continue;
            if (state) |st| {
                const d = ir.displayType(&st.decls, arm);
                return compile_error.compileFailFmt(st, "'{s}' cannot appear in a union (or optional); '{s}' is not a value-carrying union arm", .{ d, d });
            }
            return error.CompileError;
        }
        return try ta.unionType(arms.items);
    }
    if (s.len > 0 and s[0] == '?') {
        const inner = try parseDisplayType(state, ta, s[1..], cycle);
        if (ir.isForbiddenUnionArm(inner)) {
            if (state) |st| {
                const d = ir.displayType(&st.decls, inner);
                return compile_error.compileFailFmt(st, "'{s}' cannot appear in a union (or optional); '{s}' is not a value-carrying union arm", .{ d, d });
            }
            return error.CompileError;
        }
        return try ta.unionType(&.{ inner, ir.TNull });
    }
    if (s.len > 0 and s[0] == '*') {
        return try ta.ptrType(try parseDisplayType(state, ta, s[1..], cycle));
    }
    if (std.mem.startsWith(u8, s, "const ")) {
        const inner_str = std.mem.trim(u8, s[6..], " \t");
        const inner = try parseDisplayType(state, ta, inner_str, cycle);
        if (inner == .array) {
            var arr = inner.array;
            arr.is_const = true;
            return .{ .array = arr };
        }
    }
    if (s.len > 0 and s[0] == '[') {
        if (s.len >= 2 and s[1] == ']') {
            var has_const = false;
            var rest = std.mem.trim(u8, s[2..], " \t");
            if (std.mem.startsWith(u8, rest, "const ")) {
                has_const = true;
                rest = std.mem.trim(u8, rest[6..], " \t");
            }
            var elem = try parseDisplayType(state, ta, rest, cycle);
            var is_const = false;
            if (has_const) {
                if (elem == .array) {
                    elem.array.is_const = true;
                } else {
                    is_const = true;
                }
            }
            return try ta.arrayType(elem, null, is_const);
        }
        var depth: i32 = 0;
        var close: ?usize = null;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '[') depth += 1;
            if (c == ']') {
                depth -= 1;
                if (depth == 0) {
                    close = i;
                    break;
                }
            }
        }
        const end = close orelse return error.CompileError;
        const interior = s[1..end];
        var rest = std.mem.trim(u8, s[end + 1 ..], " \t");
        if (rest.len > 0) {
            const len = std.fmt.parseInt(usize, interior, 10) catch return error.CompileError;
            var has_const = false;
            if (std.mem.startsWith(u8, rest, "const ")) {
                has_const = true;
                rest = std.mem.trim(u8, rest[6..], " \t");
            }
            var elem = try parseDisplayType(state, ta, rest, cycle);
            var is_const = false;
            if (has_const) {
                if (elem == .array) {
                    elem.array.is_const = true;
                } else {
                    is_const = true;
                }
            }
            return try ta.arrayType(elem, len, is_const);
        }
        const parts = try ir.splitTopLevel(ta.allocator, interior, ", ");
        defer ta.allocator.free(parts);
        var elems: std.ArrayList(ir.Type) = .empty;
        defer elems.deinit(ta.allocator);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            try elems.append(ta.allocator, try parseDisplayType(state, ta, p, cycle));
        }
        return try ta.tupleType(elems.items);
    }
    if (s.len > 0 and s[0] == '{') {
        if (s[s.len - 1] != '}') return error.CompileError;
        const interior = s[1 .. s.len - 1];
        const parts = try ir.splitTopLevel(ta.allocator, interior, ";");
        defer ta.allocator.free(parts);
        var fields: std.ArrayList(ir.ShapeField) = .empty;
        defer fields.deinit(ta.allocator);
        for (parts) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (p.len == 0) continue;
            const colon = blk: {
                var depth: i32 = 0;
                var i: usize = 0;
                while (i < p.len) : (i += 1) {
                    const c = p[i];
                    if (c == '[' or c == '(' or c == '{') depth += 1;
                    if (c == ']' or c == ')' or c == '}') depth -= 1;
                    if (depth == 0 and c == ':') break :blk i;
                }
                return error.CompileError;
            };
            const fname = std.mem.trim(u8, p[0..colon], " \t");
            const fty = std.mem.trim(u8, p[colon + 1 ..], " \t");
            if (fname.len == 0 or fty.len == 0) return error.CompileError;
            const name_owned = try ta.allocator.dupe(u8, fname);
            try fields.append(ta.allocator, .{
                .name = name_owned,
                .ty = try parseDisplayType(state, ta, fty, cycle),
            });
        }
        return try ta.shapeType(fields.items);
    }
    if (try parseFuncDisplayType(state, ta, s, cycle)) |ft| return ft;
    // Literal types stored as displays: `"a"`, `42`, `true`
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        const inner = try ta.allocator.dupe(u8, s[1 .. s.len - 1]);
        return .{ .str_lit = inner };
    }
    if (std.mem.eql(u8, s, "true")) return .{ .bool_lit = true };
    if (std.mem.eql(u8, s, "false")) return .{ .bool_lit = false };
    if (s.len > 0 and (s[0] == '-' or (s[0] >= '0' and s[0] <= '9'))) {
        if (std.mem.indexOfScalar(u8, s, '.') == null and std.mem.indexOfScalar(u8, s, 'e') == null and std.mem.indexOfScalar(u8, s, 'E') == null) {
            if (std.fmt.parseInt(i64, s, 10)) |n| {
                return .{ .int_lit = n };
            } else |_| {}
        }
    }

    if (state) |st| {
        if (st.typedefIdExact(s)) |tid| {
            return try resolveTypedef(st, ta, st.declName(tid), cycle);
        }
        switch (st.resolveScoped(.typedef_t, s, st.currentModuleKey())) {
            .found => |tid| if (st.typedefs.contains(tid)) return try resolveTypedef(st, ta, st.declName(tid), cycle),
            .ambiguous => return compile_error.compileFailFmt(st, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ ir.cleanTypeName(s), ir.cleanTypeName(s) }),
            .not_found => {},
        }
        // Builtins / widths before struct table (`string` is also a layout struct).
        // Non-interning probe (see `resolveNamedType`): scalars return here,
        // everything else falls through to scoped declaration resolution.
        if (ir.namedTypeScalar(s)) |builtin| return builtin;
        if (std.mem.lastIndexOfScalar(u8, s, '.')) |dot| {
            const ename = s[0..dot];
            const vname = s[dot + 1 ..];
            if (st.enumIdByName(ename)) |eid| {
                if (st.enums.get(eid)) |ed| {
                    if (ed.variants.contains(vname)) {
                        return .{ .enum_lit = .{ .enm = eid, .variant = try st.enumVariantDeclId(st.declName(eid), vname) } };
                    }
                }
            }
            if (st.errorSetIdByName(ename)) |eid| {
                if (st.error_sets.get(eid)) |es| {
                    if (es.variants.contains(vname)) {
                        return .{ .error_lit = .{ .set = eid, .variant = try st.errorVariantDeclId(st.declName(eid), vname) } };
                    }
                }
            }
        }
        if (st.errorSetIdExact(s)) |eid| return .{ .error_set = eid };
        switch (st.resolveScoped(.error_set_t, s, st.currentModuleKey())) {
            .found => |eid| if (st.error_sets.contains(eid)) return .{ .error_set = eid },
            .ambiguous => return compile_error.compileFailFmt(st, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ ir.cleanTypeName(s), ir.cleanTypeName(s) }),
            .not_found => {},
        }
        if (st.enumIdExact(s)) |eid| return .{ .enum_ = eid };
        switch (st.resolveScoped(.enum_t, s, st.currentModuleKey())) {
            .found => |eid| if (st.enums.contains(eid)) return .{ .enum_ = eid },
            .ambiguous => return compile_error.compileFailFmt(st, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ ir.cleanTypeName(s), ir.cleanTypeName(s) }),
            .not_found => {},
        }
        if (st.structIdExact(s)) |sid| return .{ .struct_ = sid };
        switch (st.resolveScoped(.struct_t, s, st.currentModuleKey())) {
            .found => |sid| {
                const qname = st.declName(sid);
                // Namespace entries include generic templates; a bare template
                // name still needs its type arguments.
                if (st.hasStructTemplateExact(qname)) return missingTypeArgs(st, qname);
                if (st.structs.contains(sid)) return .{ .struct_ = sid };
            },
            .ambiguous => return compile_error.compileFailFmt(st, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ ir.cleanTypeName(s), ir.cleanTypeName(s) }),
            .not_found => {},
        }
        if (st.hasStructTemplateExact(s)) return missingTypeArgs(st, s);
        return compile_error.compileFailFmt(st, "Unknown type '{s}'", .{s});
    }
    // No state: only builtin names resolve; nominal names need the table.
    if (ir.namedTypeScalar(s)) |scalar| return scalar;
    return error.CompileError;
}

fn parseFuncDisplayType(
    state: ?*state_mod.CompilerState,
    ta: ir.TypeAlloc,
    s: []const u8,
    cycle: ?*std.StringHashMap(void),
) FromAstError!?ir.Type {
    const parts = (try ir.splitFuncDisplay(s)) orelse return null;
    var params: std.ArrayList(ir.Type) = .empty;
    defer params.deinit(ta.allocator);
    var variadic = false;
    if (parts.params.len > 0) {
        const param_parts = try ir.splitTopLevel(ta.allocator, parts.params, ", ");
        defer ta.allocator.free(param_parts);
        for (param_parts, 0..) |part, pi| {
            var p = std.mem.trim(u8, part, " \t");
            if (std.mem.startsWith(u8, p, "...")) {
                if (pi + 1 != param_parts.len) return error.CompileError;
                variadic = true;
                p = std.mem.trim(u8, p[3..], " \t");
            }
            try params.append(ta.allocator, try parseDisplayType(state, ta, p, cycle));
        }
    }
    const ret = if (parts.ret) |r| try parseDisplayType(state, ta, r, cycle) else ir.TUnknown;
    // Display types (`@func(T, U): R`) carry no optional-parameter markers.
    return if (parts.escaping)
        try ta.taskType(params.items, ret, variadic, &.{})
    else
        try ta.funcType(params.items, ret, variadic, &.{});
}

fn resolveImportedType(node: *ast.Node, state: ?*state_mod.CompilerState, ta: ir.TypeAlloc) FromAstError!ir.Type {
    const st = state orelse return ir.TUnknown;

    // `ExprKind.Literal` — enum variant as a singleton type.
    // `IoError.NotFound` — error set member as a singleton type.
    if (node.* == .member and node.member.property.* == .primary) {
        if (resolveEnumName(st, node.member.object)) |ename| {
            const vname = node.member.property.primary.name;
            if (st.enumDefByName(ename)) |ed| {
                if (ed.variants.contains(vname)) {
                    return .{ .enum_lit = .{ .enm = try st.enumDeclId(ename), .variant = try st.enumVariantDeclId(ename, vname) } };
                }
                return compile_error.compileFailFmt(st, "Unknown enum variant '{s}' on '{s}'", .{ vname, ename });
            }
        }
        if (resolveErrorSetName(st, node.member.object)) |esname| {
            const vname = node.member.property.primary.name;
            if (st.errorSetDefByName(esname)) |es| {
                if (es.variants.contains(vname)) {
                    return .{ .error_lit = .{ .set = try st.errorSetDeclId(esname), .variant = try st.errorVariantDeclId(esname, vname) } };
                }
                return compile_error.compileFailFmt(st, "Unknown error member '{s}' on '{s}'", .{ vname, esname });
            }
        }
    }

    const q = resolveStructName(st, node) orelse {
        const loc = node.loc();
        const path = if (loc.path.len > 0) loc.path else st.file;
        // Name the type the user actually wrote; resolution already failed, so
        // this must come from the AST rather than a second type lookup.
        const written = switch (node.*) {
            .primary => |p| p.name,
            .member => |m| if (m.property.* == .primary) m.property.primary.name else "<type expression>",
            else => "<type expression>",
        };
        return compile_error.compileFailAt(
            st,
            path,
            loc.line,
            loc.column,
            "Unknown type '{s}'",
            .{written},
        );
    };
    if (st.hasTypedefExact(q)) {
        try checkStructInitExport(st, node, q);
        return try resolveTypedef(st, ta, q, null);
    }
    if (st.hasEnumExact(q)) {
        try checkStructInitExport(st, node, q);
        return .{ .enum_ = try st.enumDeclId(q) };
    }
    if (st.hasErrorSetExact(q)) {
        try checkStructInitExport(st, node, q);
        return .{ .error_set = try st.errorSetDeclId(q) };
    }
    if (st.hasStructExact(q)) {
        try checkStructInitExport(st, node, q);
        return .{ .struct_ = try st.structDeclId(q) };
    }
    const short = if (node.* == .member and node.member.property.* == .primary)
        node.member.property.primary.name
    else
        q;
    return compile_error.compileFailFmt(st, "Unknown type '{s}'", .{short});
}

/// Strip optional / pointer wrappers from a type display for struct name lookup:
/// `?*Node` / `*Node` / `?Node` / `Node | null` → `Node`.
pub fn unwrapOptionalDisplay(display: []const u8) []const u8 {
    var t = std.mem.trim(u8, display, " \t");
    while (t.len > 0 and t[0] == '?') {
        t = std.mem.trim(u8, t[1..], " \t");
    }
    if (std.mem.endsWith(u8, t, " | null")) {
        t = std.mem.trim(u8, t[0 .. t.len - 7], " \t");
    } else if (std.mem.startsWith(u8, t, "null | ")) {
        t = std.mem.trim(u8, t[7..], " \t");
    }
    while (t.len > 0 and t[0] == '*') {
        t = std.mem.trim(u8, t[1..], " \t");
    }
    return t;
}

/// Unwrap `@alias` fully and `@type` one step for layout / discrim lookup.
pub fn peelTypedefDisplay(state: *state_mod.CompilerState, display: []const u8) []const u8 {
    var cur = unwrapOptionalDisplay(display);
    var guard: usize = 0;
    while (guard < 32) : (guard += 1) {
        const td = if (findTypedefKey(state, cur)) |k| state.typedefDefByName(k) else state.typedefDefByName(cur);
        const td_val = td orelse return cur;
        cur = unwrapOptionalDisplay(td_val.underlying);
        if (td_val.distinct) return cur; // one step for distinct (keep nominal elsewhere)
    }
    return cur;
}

pub fn lookupStruct(state: *state_mod.CompilerState, display: []const u8) ?state_mod.StructDef {
    if (state.structDefByName(display)) |sd| return sd;
    if (findStructKey(state, display)) |k| return state.structDefByName(k);
    const peeled = peelTypedefDisplay(state, display);
    if (!std.mem.eql(u8, peeled, display)) {
        if (state.structDefByName(peeled)) |sd| return sd;
        if (findStructKey(state, peeled)) |k| return state.structDefByName(k);
    }
    // Lazy-layout anonymous shape displays `{ field: T; … }`.
    if (peeled.len > 0 and peeled[0] == '{') {
        ensureShapeLayoutFromDisplay(state, peeled) catch return null;
        return state.structDefByName(peeled);
    }
    // Lazy-layout tuples `[T, U, …]`.
    if (peeled.len > 0 and peeled[0] == '[' and std.mem.indexOfScalar(u8, peeled, ',') != null) {
        ensureTupleLayoutFromDisplay(state, peeled) catch return null;
        return state.structDefByName(peeled);
    }
    return null;
}

/// Parse a tuple display `[T, U, …]` and register packed layout under that key (idempotent).
pub fn ensureTupleLayoutFromDisplay(state: *state_mod.CompilerState, display: []const u8) FromAstError!void {
    if (state.hasStructExact(display)) return;
    if (display.len < 2 or display[0] != '[' or display[display.len - 1] != ']') return;

    const ta = state.typeAlloc();
    const t = try parseDisplayType(state, ta, display, null);
    if (t != .tuple) return;

    var type_map = std.StringHashMap([]const u8).init(state.allocator);
    var field_irs: std.StringHashMapUnmanaged(ir.Type) = .{};
    var field_list: std.ArrayList(layout.FieldSpec) = .empty;
    defer field_list.deinit(state.allocator);

    for (t.tuple, 0..) |elem_ir, i| {
        const field_disp = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, elem_ir);
        try state.owned.append(state.allocator, field_disp);
        const name_owned = try std.fmt.allocPrint(state.allocator, "{d}", .{i});
        try state.owned.append(state.allocator, name_owned);
        try type_map.put(name_owned, field_disp);
        try field_irs.put(state.allocator, name_owned, elem_ir);
        try field_list.append(state.allocator, .{ .name = name_owned, .type_name = field_disp });
    }
    const laid = try layout.layoutFields(state.allocator, field_list.items);
    const key_owned = try state.allocator.dupe(u8, display);
    try state.owned.append(state.allocator, key_owned);
    const kid = try state.structDeclId(key_owned);
    try state.structs.put(kid, .{
        .id = kid,
        .name = key_owned,
        .size = laid.size,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
    });
}

/// Parse a shape display and register packed layout under that key (idempotent).
pub fn ensureShapeLayoutFromDisplay(state: *state_mod.CompilerState, display: []const u8) FromAstError!void {
    try ensureShapeLayoutFromDisplayAs(state, display, display);
}

/// Parse shape `display` and register layout under `key` (idempotent).
pub fn ensureShapeLayoutFromDisplayAs(
    state: *state_mod.CompilerState,
    display: []const u8,
    key: []const u8,
) FromAstError!void {
    if (state.hasStructExact(key)) return;
    if (display.len < 2 or display[0] != '{' or display[display.len - 1] != '}') return;

    const ta = state.typeAlloc();
    const t = try parseDisplayType(state, ta, display, null);
    if (t != .shape) return;

    var type_map = std.StringHashMap([]const u8).init(state.allocator);
    var field_irs: std.StringHashMapUnmanaged(ir.Type) = .{};
    var field_list: std.ArrayList(layout.FieldSpec) = .empty;
    defer field_list.deinit(state.allocator);

    for (t.shape) |f| {
        const field_disp = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, f.ty);
        try state.owned.append(state.allocator, field_disp);
        const name_owned = try state.allocator.dupe(u8, f.name);
        try state.owned.append(state.allocator, name_owned);
        try type_map.put(name_owned, field_disp);
        try field_irs.put(state.allocator, name_owned, f.ty);
        try field_list.append(state.allocator, .{ .name = name_owned, .type_name = field_disp });
    }
    const laid = try layout.layoutFields(state.allocator, field_list.items);
    const key_owned = try state.allocator.dupe(u8, key);
    try state.owned.append(state.allocator, key_owned);
    const kid = try state.structDeclId(key_owned);
    try state.structs.put(kid, .{
        .id = kid,
        .name = key_owned,
        .size = laid.size,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
    });
}

/// Binder lookup for a synthetic union layout: display string -> DeclId ->
/// storage. The one sanctioned string hop; callers with an `ir.Type` union
/// already carry arm identities and never come through here.
fn unionDefByDisplay(state: *state_mod.CompilerState, display: []const u8) ?state_mod.UnionDef {
    const id = state.decls.lookup(.union_t, display) orelse return null;
    return state.unions.get(id);
}

pub fn lookupUnion(state: *state_mod.CompilerState, display: []const u8) ?state_mod.UnionDef {
    if (unionDefByDisplay(state, display)) |ud| return ud;
    const peeled = peelTypedefDisplay(state, display);
    if (!std.mem.eql(u8, peeled, display)) {
        if (unionDefByDisplay(state, peeled)) |ud| return ud;
    }
    ensureUnionLayoutFromDisplay(state, display) catch return null;
    return unionDefByDisplay(state, display) orelse unionDefByDisplay(state, peeled);
}

pub fn ensureUnionLayoutFromDisplay(state: *state_mod.CompilerState, display: []const u8) FromAstError!void {
    if (unionDefByDisplay(state, display) != null) return;
    const peeled = peelTypedefDisplay(state, display);
    if (unionDefByDisplay(state, peeled) != null) return;

    const ta = state.typeAlloc();
    const t = parseDisplayType(state, ta, peeled, null) catch return;
    if (t != .union_) return;

    var flat = std.ArrayList(ir.Type).empty;
    defer flat.deinit(ta.allocator);
    for (t.union_) |arm| {
        switch (ir.peelDefined(arm)) {
            .union_ => |inner| try flat.appendSlice(ta.allocator, inner),
            else => try flat.append(ta.allocator, arm),
        }
    }
    if (flat.items.len < 2) return;

    var arm_names = std.ArrayList([]const u8).empty;
    var arm_irs = std.ArrayList(ir.Type).empty;
    for (flat.items) |arm| {
        const arm_disp = (try ir.displayTypeQualifiedAlloc(ta.allocator, &state.decls, arm));
        try arm_names.append(ta.allocator, arm_disp);
        try arm_irs.append(ta.allocator, arm);
    }

    const ulayout = layout.layoutUnion(state, t, peeled) catch return;
    const key_owned = try ta.allocator.dupe(u8, display);

    const udef: state_mod.UnionDef = .{
        .name = key_owned,
        .size = ulayout.size,
        .alignment = ulayout.alignment,
        .tag_offset = ulayout.tag_offset,
        .discrim_field = ulayout.discrim_field,
        .enum_name = ulayout.enum_name,
        .arm_names = try arm_names.toOwnedSlice(ta.allocator),
        .arm_irs = try arm_irs.toOwnedSlice(ta.allocator),
    };
    const key_id = state.unionDeclId(key_owned) catch return;
    try state.unions.put(key_id, udef);
    if (!std.mem.eql(u8, key_owned, peeled)) {
        const peeled_owned = try ta.allocator.dupe(u8, peeled);
        const peeled_id = state.unionDeclId(peeled_owned) catch return;
        try state.unions.put(peeled_id, udef);
    }
}

/// Split a top-level `A | B | C` display (no nested parens needed for simple struct unions).
pub fn splitUnionDisplay(allocator: std.mem.Allocator, display: []const u8) ![][]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(allocator);
    var start: usize = 0;
    var i: usize = 0;
    while (i < display.len) {
        if (i + 2 < display.len and display[i] == ' ' and display[i + 1] == '|' and display[i + 2] == ' ') {
            const part = std.mem.trim(u8, display[start..i], " \t");
            if (part.len > 0) try parts.append(allocator, part);
            i += 3;
            start = i;
            continue;
        }
        i += 1;
    }
    const last = std.mem.trim(u8, display[start..], " \t");
    if (last.len > 0) try parts.append(allocator, last);
    return try parts.toOwnedSlice(allocator);
}

/// If `display` is a struct union whose arms share field `field` at the same offset, return one arm's def.
pub fn lookupStructField(
    state: *state_mod.CompilerState,
    display: []const u8,
    field: []const u8,
) ?struct { def: state_mod.StructDef, offset: i32, field_ty: []const u8 } {
    const bare = peelTypedefDisplay(state, display);
    if (lookupStruct(state, bare)) |sd| {
        const off = sd.offsets.get(field) orelse return null;
        const ty = sd.types.get(field) orelse return null;
        return .{ .def = sd, .offset = off, .field_ty = ty };
    }
    // `*T | error` / `T | error` — field access uses the success arm (gradual).
    if (typeAllowsError(bare)) {
        var arena = std.heap.ArenaAllocator.init(state.allocator);
        defer arena.deinit();
        const success = unwrapErrorDisplay(arena.allocator(), bare) catch return null;
        const peeled = peelTypedefDisplay(state, success);
        if (lookupStruct(state, peeled)) |sd| {
            const off = sd.offsets.get(field) orelse return null;
            const ty = sd.types.get(field) orelse return null;
            return .{ .def = sd, .offset = off, .field_ty = ty };
        }
    }
    // Struct union: `Literal | Add`
    if (std.mem.indexOf(u8, bare, " | ") == null) return null;
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const parts = splitUnionDisplay(arena.allocator(), bare) catch return null;
    if (parts.len < 2) return null;

    var first_off: ?i32 = null;
    var first_ty: ?[]const u8 = null;
    var first_def: ?state_mod.StructDef = null;
    for (parts) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, trimmed, "error")) continue;
        const sd = lookupStruct(state, peelTypedefDisplay(state, trimmed)) orelse return null;
        const off = sd.offsets.get(field) orelse return null;
        const ty = sd.types.get(field) orelse return null;
        if (first_off) |fo| {
            if (fo != off) return null; // layout must agree for un-narrowed access
        } else {
            first_off = off;
            first_ty = ty;
            first_def = sd;
        }
    }
    if (first_def == null) return null;
    return .{ .def = first_def.?, .offset = first_off.?, .field_ty = first_ty.? };
}

/// Map enum variant → struct name for a discriminated struct union (`kind: Enum.Variant` fields).
pub fn discrimVariantMap(
    state: *state_mod.CompilerState,
    allocator: std.mem.Allocator,
    display: []const u8,
) !?struct { enum_name: []const u8, map: std.StringHashMap([]const u8) } {
    const bare = peelTypedefDisplay(state, display);
    if (std.mem.indexOf(u8, bare, " | ") == null) return null;
    const parts = try splitUnionDisplay(allocator, bare);
    defer allocator.free(parts);
    if (parts.len < 2) return null;

    var map = std.StringHashMap([]const u8).init(allocator);
    errdefer map.deinit();
    var enum_name: ?[]const u8 = null;

    for (parts) |part| {
        const sname = std.mem.trim(u8, part, " \t");
        const sd = lookupStruct(state, sname) orelse {
            map.deinit();
            return null;
        };
        const kind_ty = sd.types.get("kind") orelse {
            map.deinit();
            return null;
        };
        // Expect `ExprKind.Literal`
        const dot = std.mem.lastIndexOfScalar(u8, kind_ty, '.') orelse {
            map.deinit();
            return null;
        };
        const ename = kind_ty[0..dot];
        const vname = kind_ty[dot + 1 ..];
        const canon_ename = findEnumKey(state, ename) orelse {
            map.deinit();
            return null;
        };
        if (enum_name) |en| {
            if (!std.mem.eql(u8, en, canon_ename)) {
                map.deinit();
                return null;
            }
        } else {
            enum_name = canon_ename;
        }
        // Store the canonical (qualified binder) name, not the short
        // spelling from the union display: consumers feed map values to
        // `structDeclId`, and interning the bare short name mints a twin
        // identity distinct from the registered declaration
        // (`<module>::Literal`), breaking type equality against the
        // union's arm identities in the emitter.
        try map.put(vname, findStructKey(state, sname) orelse sname);
    }
    return .{ .enum_name = enum_name.?, .map = map };
}

pub fn parseArrayLengthString(raw: []const u8) FromAstError!usize {
    const n: i64 = if (std.mem.startsWith(u8, raw, "0x"))
        std.fmt.parseInt(i64, raw[2..], 16) catch return error.CompileError
    else if (std.mem.startsWith(u8, raw, "0b"))
        std.fmt.parseInt(i64, raw[2..], 2) catch return error.CompileError
    else if (std.mem.startsWith(u8, raw, "0o"))
        std.fmt.parseInt(i64, raw[2..], 8) catch return error.CompileError
    else
        std.fmt.parseInt(i64, raw, 10) catch return error.CompileError;
    if (n < 0) return error.CompileError;
    return @intCast(n);
}

/// Display string for a type AST node. Validates unknown types when state is provided.
pub fn typeAstToDisplay(node: ?*ast.Node, state: ?*state_mod.CompilerState) FromAstError!?[]const u8 {
    const n = node orelse return null;
    var arena = std.heap.ArenaAllocator.init(if (state) |st| st.allocator else std.heap.page_allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const t = try typeFromAst(n, state, ta);
    if (state) |st| {
        const s = try ir.displayTypeAlloc(st.allocator, &st.decls, t);
        try st.owned.append(st.allocator, s);
        return s;
    }
    var scratch = ir.DeclTable.init(ta.allocator);
    defer scratch.deinit();
    return ir.displayTypeSimple(&scratch, t);
}

/// Like `typeAstToDisplay`, but keeps `mod.lls::Name` qualifiers so the stored
/// display round-trips through `parseDisplayType` without ambiguous bare-name
/// resolution.  Use for struct layouts / typedefs / param types.
pub fn typeAstToDisplayQualified(node: ?*ast.Node, state: ?*state_mod.CompilerState) FromAstError!?[]const u8 {
    const n = node orelse return null;
    var arena = std.heap.ArenaAllocator.init(if (state) |st| st.allocator else std.heap.page_allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const t = try typeFromAst(n, state, ta);
    if (state) |st| {
        const s = try ir.displayTypeQualifiedAlloc(st.allocator, &st.decls, t);
        try st.owned.append(st.allocator, s);
        return s;
    }
    var scratch = ir.DeclTable.init(ta.allocator);
    defer scratch.deinit();
    return ir.displayTypeSimple(&scratch, t);
}

pub fn typeAllowsError(display: []const u8) bool {
    if (std.mem.eql(u8, display, "error")) return true;
    var it = std.mem.splitSequence(u8, display, "|");
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, trimmed, "error")) return true;
    }
    return false;
}

/// Like `typeAllowsError`, but also recognizes `@error` sets / members via compiler state.
pub fn typeAllowsErrorState(state: *state_mod.CompilerState, display: []const u8) bool {
    if (typeAllowsError(display)) return true;
    if (state.hasErrorSetExact(display)) return true;
    var arena = std.heap.ArenaAllocator.init(state.allocator);
    defer arena.deinit();
    const ta = ir.TypeAlloc{ .allocator = arena.allocator() };
    const t = parseDisplayType(state, ta, display, null) catch return false;
    return ir.allowsError(t);
}

/// Strip ` | error` arms from a display string.
pub fn unwrapErrorDisplay(allocator: std.mem.Allocator, display: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var it = std.mem.splitSequence(u8, display, "|");
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (!std.mem.eql(u8, trimmed, "error")) try parts.append(allocator, trimmed);
    }
    if (parts.items.len == 0) return try allocator.dupe(u8, "error");
    if (parts.items.len == 1) return try allocator.dupe(u8, parts.items[0]);
    var total: usize = 0;
    for (parts.items, 0..) |p, i| {
        total += p.len;
        if (i > 0) total += 3;
    }
    var out = try allocator.alloc(u8, total);
    var offset: usize = 0;
    for (parts.items, 0..) |p, i| {
        if (i > 0) {
            @memcpy(out[offset .. offset + 3], " | ");
            offset += 3;
        }
        @memcpy(out[offset .. offset + p.len], p);
        offset += p.len;
    }
    return out;
}

/// Element type display for an array type string like `[2][3]int` → `[3]int`, `[]int` → `int`.
pub fn arrayElemDisplay(allocator: std.mem.Allocator, display: []const u8) !?[]const u8 {
    const s = std.mem.trim(u8, display, " \t");
    if (s.len == 0 or s[0] != '[') return null;
    if (s.len >= 2 and s[1] == ']') {
        return try allocator.dupe(u8, s[2..]);
    }
    var i: usize = 1;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    if (i < s.len and s[i] == ']') {
        return try allocator.dupe(u8, s[i + 1 ..]);
    }
    return null;
}

pub fn resolveType(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    return switch (node.*) {
        .literal => |lit| switch (lit.literal_type) {
            .string => blk: {
                const s = std.fmt.allocPrint(state.allocator, "const [{d}]u8", .{lit.value.len}) catch break :blk "const []u8";
                state.owned.append(state.allocator, s) catch {};
                break :blk s;
            },
            .boolean => "u1",
            .null => "null",
            .number => blk: {
                // Float if the source spelling contains '.' or exponent.
                if (std.mem.indexOfScalar(u8, lit.value, '.') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'e') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'E') != null)
                {
                    break :blk "f64";
                }
                break :blk "int";
            },
            else => "int",
        },
        .primary => |p| blk: {
            if (p.kind != .identifier and p.kind != .register) break :blk null;
            var type_name: ?[]const u8 = state.global_types.get(p.name);
            if (type_name) |tn| {
                // Don't treat `ExprKind.Literal` as `mod.Type`.
                const looks_enum_lit = lit: {
                    if (std.mem.indexOf(u8, tn, "::") != null) break :lit false;
                    if (std.mem.lastIndexOfScalar(u8, tn, '.')) |dot| {
                        break :lit state.hasEnumExact(tn[0..dot]);
                    }
                    break :lit false;
                };
                if (!looks_enum_lit and std.mem.indexOfScalar(u8, tn, '.') != null) {
                    type_name = expr_path.resolveModuleType(state, tn) catch tn;
                }
            }
            break :blk type_name;
        },
        // `x.?` — the payload type, so a member access through the unwrapped
        // value resolves instead of falling back to a dynamic property read.
        .unwrap_expr => |u| blk: {
            const inner = resolveType(state, u.expression) orelse break :blk null;
            const payload = unwrapOptionalDisplay(inner);
            // A pointer's pointee supplies member types, so `x.?.field` reads
            // the struct behind the pointer.
            const trimmed = std.mem.trimStart(u8, payload, "* \t");
            break :blk if (trimmed.len > 0) trimmed else payload;
        },
        .member => |m| blk: {
            if (m.property.* != .primary) break :blk null;
            if (resolveEnumName(state, m.object)) |ename| {
                if (state.enumDefByName(ename)) |ed| {
                    if (ed.variants.contains(m.property.primary.name)) break :blk ename;
                }
                break :blk null;
            }
            // Imported value: `io.stdout` → type of global `mod::stdout`.
            if (expr_path.tryResolveStaticPath(state, node) catch null) |static_path| {
                if (state.global_types.get(static_path)) |gt| {
                    if (!std.mem.startsWith(u8, gt, "module:")) break :blk gt;
                }
            }
            var object_type = resolveType(state, m.object) orelse break :blk null;
            if (std.mem.indexOfScalar(u8, object_type, '.') != null) {
                object_type = expr_path.resolveModuleType(state, object_type) catch object_type;
            }
            // Module namespace (`module:path`) — field types come from exported globals or submodules.
            if (std.mem.startsWith(u8, object_type, "module:")) {
                const mod_path = object_type["module:".len..];
                var sbuf: [512]u8 = undefined;
                const sk = std.fmt.bufPrint(&sbuf, "${s}::{s}", .{ mod_path, m.property.primary.name }) catch "";
                if (sk.len > 0) {
                    if (state.global_types.get(sk)) |sub_gt| {
                        if (std.mem.startsWith(u8, sub_gt, "module:")) break :blk sub_gt;
                    }
                }
                var qbuf: [512]u8 = undefined;
                const q = std.fmt.bufPrint(&qbuf, "{s}::{s}", .{ mod_path, m.property.primary.name }) catch break :blk null;
                if (state.global_types.get(q)) |gt| {
                    break :blk gt;
                }
                if (state.funcDefByName(q)) |fdef| {
                    if (fdef.return_type) |rt| break :blk rt;
                }
                break :blk null;
            }
            const struct_def = lookupStruct(state, object_type) orelse {
                // Struct union field (common fields only, e.g. `kind`).
                if (m.property.* == .primary) {
                    if (lookupStructField(state, object_type, m.property.primary.name)) |info| {
                        // Discrim `kind` on `A | B` → parent enum (not first arm's singleton).
                        if (std.mem.eql(u8, m.property.primary.name, "kind")) {
                            if (discrimVariantMap(state, state.allocator, object_type) catch null) |dinfo_owned| {
                                var dinfo = dinfo_owned;
                                defer dinfo.map.deinit();
                                break :blk dinfo.enum_name;
                            }
                        }
                        break :blk info.field_ty;
                    }
                }
                break :blk null;
            };
            break :blk struct_def.types.get(m.property.primary.name);
        },
        .call => |c| blk: {
            if (isTypeCall(state, node)) break :blk "type";
            if (c.callee.* == .primary and (std.mem.eql(u8, c.callee.primary.name, "@sizeOf") or std.mem.eql(u8, c.callee.primary.name, "@alignOf"))) break :blk "i64";
            if (state.generic_calls.get(node)) |gc| {
                if (state.funcDefByName(gc.instance)) |def| break :blk def.return_type;
            }
            // `@as(T, v)` / `T(v)` cast: the result's static type is T. Member access
            // on the cast result needs this to emit typed field loads (otherwise the
            // value stays `unknown` and falls back to dynamic GET_PROPERTY).
            if (c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "@as") and c.args.len == 2) {
                var scratch = std.heap.ArenaAllocator.init(state.allocator);
                defer scratch.deinit();
                const ta_cast = ir.TypeAlloc{ .allocator = scratch.allocator() };
                if (typeFromAst(c.args[0], state, ta_cast)) |target| {
                    if (ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, target)) |disp| {
                        state.owned.append(state.allocator, disp) catch {};
                        break :blk disp;
                    } else |_| {}
                } else |_| {}
            }
            if (c.callee.* == .primary and c.args.len == 1 and c.callee.primary.name.len > 0 and c.callee.primary.name[0] != '@') {
                const name = c.callee.primary.name;
                const is_callable = state.hasFuncExact(name) or
                    state.hasFuncExact(name) or
                    state.isNativeCallable(name);
                if (!is_callable) {
                    var scratch = std.heap.ArenaAllocator.init(state.allocator);
                    defer scratch.deinit();
                    const ta_cast = ir.TypeAlloc{ .allocator = scratch.allocator() };
                    if (resolveNamedType(name, state, ta_cast)) |target| {
                        if (ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, target)) |disp| {
                            state.owned.append(state.allocator, disp) catch {};
                            break :blk disp;
                        } else |_| {}
                    } else |_| {}
                }
            }
            if (c.callee.* == .primary) {
                if (state.funcDefByName(c.callee.primary.name)) |def| break :blk def.return_type;
            }
            if (expr_path.tryResolveStaticPath(state, c.callee) catch null) |p| {
                if (state.funcDefByName(p)) |def| break :blk def.return_type;
            }
            // Method call: obj.method() — resolve via Struct::method
            if (c.callee.* == .member) {
                const mem = &c.callee.member;
                if (mem.property.* == .primary) {
                    const prop = mem.property.primary.name;
                    if (resolveType(state, mem.object)) |obj_type| {
                        const canon = if (lookupStruct(state, obj_type)) |sd| sd.name else unwrapOptionalDisplay(obj_type);
                        var buf: [256]u8 = undefined;
                        const method_name = std.fmt.bufPrint(&buf, "{s}::{s}", .{ canon, prop }) catch break :blk null;
                        if (state.funcDefByName(method_name)) |def| break :blk def.return_type;
                    }
                }
            }
            break :blk null;
        },
        .try_expr => |t| blk: {
            const inner = resolveType(state, t.expression) orelse break :blk null;
            if (!typeAllowsError(inner)) break :blk inner;
            const unwrapped = unwrapErrorDisplay(state.allocator, inner) catch break :blk null;
            state.owned.append(state.allocator, unwrapped) catch {};
            break :blk unwrapped;
        },
        .index => |idx| blk: {
            // Auto-deref `*T` / `?*T` so `p[i]` / `p[i].field` resolve element types
            // the same as on the bare array (emit-side field layout lookup).
            const obj_raw = resolveType(state, idx.object) orelse break :blk null;
            const obj = unwrapOptionalDisplay(obj_raw);
            if (idx.is_slice) {
                // Slice views of strings/bytes.
                if (std.mem.eql(u8, obj, "string") or std.mem.eql(u8, obj, "const []u8") or std.mem.eql(u8, obj, "[]const u8") or
                    (std.mem.startsWith(u8, obj, "const [") and std.mem.endsWith(u8, obj, "]u8"))) break :blk "const []u8";
                if (std.mem.eql(u8, obj, "[]byte") or std.mem.eql(u8, obj, "[]u8") or
                    (std.mem.startsWith(u8, obj, "[") and (std.mem.endsWith(u8, obj, "]u8") or std.mem.endsWith(u8, obj, "]byte")))) break :blk "[]u8";
                if (arrayElemDisplay(state.allocator, obj) catch null) |e| {
                    const s = std.fmt.allocPrint(state.allocator, "[]{s}", .{e}) catch break :blk null;
                    state.allocator.free(e);
                    state.owned.append(state.allocator, s) catch {};
                    break :blk s;
                }
                break :blk null;
            }
            const elem = arrayElemDisplay(state.allocator, obj) catch break :blk null;
            if (elem) |e| {
                state.owned.append(state.allocator, e) catch {};
                break :blk e;
            }
            break :blk null;
        },
        .array_literal => |a| blk: {
            if (a.elements.len == 0) break :blk "[0]unknown";
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(state.allocator);
            for (a.elements) |el| {
                const t = resolveType(state, el) orelse "unknown";
                parts.append(state.allocator, t) catch break :blk null;
            }
            // Homogeneous → `[N]T`; else tuple `[T, U, …]`.
            var homo = true;
            const first = parts.items[0];
            for (parts.items[1..]) |p| {
                if (!std.mem.eql(u8, p, first)) {
                    homo = false;
                    break;
                }
            }
            if (homo) {
                const s = std.fmt.allocPrint(state.allocator, "[{d}]{s}", .{ a.elements.len, first }) catch break :blk null;
                state.owned.append(state.allocator, s) catch {};
                break :blk s;
            }
            var total: usize = 2;
            for (parts.items, 0..) |p, pi| {
                total += p.len;
                if (pi > 0) total += 2;
            }
            const out = state.allocator.alloc(u8, total) catch break :blk null;
            out[0] = '[';
            var off: usize = 1;
            for (parts.items, 0..) |p, pi| {
                if (pi > 0) {
                    @memcpy(out[off .. off + 2], ", ");
                    off += 2;
                }
                @memcpy(out[off .. off + p.len], p);
                off += p.len;
            }
            out[off] = ']';
            state.owned.append(state.allocator, out) catch {};
            break :blk out;
        },
        .struct_init => |s| if (s.type_expr) |te| resolveStructName(state, te) else null,
        .unary => |u| blk: {
            if (std.mem.eql(u8, u.operator, "const")) {
                break :blk resolveTypeLiteral(state, u.arg);
            }
            if (std.mem.eql(u8, u.operator, "&")) {
                const inner = resolveType(state, u.arg) orelse break :blk null;
                const s = std.fmt.allocPrint(state.allocator, "*{s}", .{inner}) catch break :blk null;
                state.owned.append(state.allocator, s) catch {};
                break :blk s;
            }
            if (std.mem.eql(u8, u.operator, "*")) {
                const inner = resolveType(state, u.arg) orelse break :blk null;
                if (inner.len > 1 and inner[0] == '*') break :blk inner[1..];
                break :blk null;
            }
            break :blk resolveType(state, u.arg);
        },
        else => null,
    };
}

/// Emit-time display for `const expr` — singleton / deep-literal forms.
fn resolveTypeLiteral(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    return switch (node.*) {
        .literal => |lit| switch (lit.literal_type) {
            .string => blk: {
                const s = std.fmt.allocPrint(state.allocator, "\"{s}\"", .{lit.value}) catch break :blk null;
                state.owned.append(state.allocator, s) catch {};
                break :blk s;
            },
            .boolean => if (std.mem.eql(u8, lit.value, "true")) "true" else "false",
            .null => "null",
            .number => blk: {
                if (std.mem.indexOfScalar(u8, lit.value, '.') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'e') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'E') != null)
                {
                    break :blk "f64";
                }
                break :blk lit.value;
            },
            .hex, .octal, .binary => lit.value,
        },
        .array_literal => |a| blk: {
            if (a.elements.len == 0) break :blk "[0]unknown";
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(state.allocator);
            for (a.elements) |el| {
                const t = resolveTypeLiteral(state, el) orelse resolveType(state, el) orelse "unknown";
                parts.append(state.allocator, t) catch break :blk null;
            }
            var total: usize = 2;
            for (parts.items, 0..) |p, pi| {
                total += p.len;
                if (pi > 0) total += 2;
            }
            const out = state.allocator.alloc(u8, total) catch break :blk null;
            out[0] = '[';
            var off: usize = 1;
            for (parts.items, 0..) |p, pi| {
                if (pi > 0) {
                    @memcpy(out[off .. off + 2], ", ");
                    off += 2;
                }
                @memcpy(out[off .. off + p.len], p);
                off += p.len;
            }
            out[off] = ']';
            state.owned.append(state.allocator, out) catch {};
            break :blk out;
        },
        .unary => |u| if (std.mem.eql(u8, u.operator, "const"))
            resolveTypeLiteral(state, u.arg)
        else
            resolveType(state, node),
        else => resolveType(state, node),
    };
}

pub fn isStringyType(t: ?[]const u8) bool {
    const s = t orelse return false;
    if (std.mem.eql(u8, s, "string") or std.mem.eql(u8, s, "const []u8") or std.mem.eql(u8, s, "[]const u8") or
        std.mem.eql(u8, s, "const []byte") or std.mem.eql(u8, s, "[]const byte")) return true;
    if (std.mem.eql(u8, s, "[]byte") or std.mem.eql(u8, s, "[]u8")) return true;
    if (std.mem.startsWith(u8, s, "const [") and (std.mem.endsWith(u8, s, "]u8") or std.mem.endsWith(u8, s, "]byte"))) return true;
    return std.mem.startsWith(u8, s, "[") and (std.mem.endsWith(u8, s, "]byte") or std.mem.endsWith(u8, s, "]u8"));
}

pub fn peelTypedefToEnum(state: *state_mod.CompilerState, name: []const u8) ?[]const u8 {
    if (state.hasEnumExact(name)) return name;
    if (state.typedefDefByName(name)) |td| {
        if (td.ir) |ir_ty| {
            if (ir_ty == .enum_) return state.declName(ir_ty.enum_);
        }
        if (td.underlying.len > 0 and !std.mem.eql(u8, td.underlying, name)) {
            if (peelTypedefToEnum(state, td.underlying)) |en| return en;
        }
    }
    if (std.mem.indexOf(u8, name, "::") == null) {
        if (findTypedefKey(state, name)) |k| {
            if (state.typedefDefByName(k)) |td| {
                if (td.ir) |ir_ty| {
                    if (ir_ty == .enum_) return state.declName(ir_ty.enum_);
                }
                if (td.underlying.len > 0 and !std.mem.eql(u8, td.underlying, k)) {
                    if (peelTypedefToEnum(state, td.underlying)) |en| return en;
                }
            }
        }
    }
    return null;
}

pub fn peelTypedefToErrorSet(state: *state_mod.CompilerState, name: []const u8) ?[]const u8 {
    if (state.hasErrorSetExact(name)) return name;
    if (state.typedefDefByName(name)) |td| {
        if (td.ir) |ir_ty| {
            if (ir_ty == .error_set) return state.declName(ir_ty.error_set);
        }
        if (td.underlying.len > 0 and !std.mem.eql(u8, td.underlying, name)) {
            if (peelTypedefToErrorSet(state, td.underlying)) |es| return es;
        }
    }
    if (std.mem.indexOf(u8, name, "::") == null) {
        if (findTypedefKey(state, name)) |k| {
            if (state.typedefDefByName(k)) |td| {
                if (td.ir) |ir_ty| {
                    if (ir_ty == .error_set) return state.declName(ir_ty.error_set);
                }
                if (td.underlying.len > 0 and !std.mem.eql(u8, td.underlying, k)) {
                    if (peelTypedefToErrorSet(state, td.underlying)) |es| return es;
                }
            }
        }
    }
    return null;
}

/// If `node` names an enum type (`Tok` or `lib.Tok`), return the (possibly module-qualified) enum name.
pub fn resolveEnumName(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    switch (node.*) {
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) return null;
            if (peelTypedefToEnum(state, p.name)) |en| return en;
            return null;
        },
        .member => |m| {
            if (m.object.* == .primary and m.property.* == .primary) {
                const alias = m.object.primary.name;
                const short = m.property.primary.name;
                var buf: [256]u8 = undefined;
                const dotted = std.fmt.bufPrint(&buf, "{s}.{s}", .{ alias, short }) catch return null;
                const q = expr_path.resolveModuleType(state, dotted) catch return null;
                if (peelTypedefToEnum(state, q)) |en| return en;
            }
            // Nested module path (`lib.mod.Tok`).
            const q = (expr_path.tryResolveStaticPath(state, node) catch null) orelse return null;
            if (peelTypedefToEnum(state, q)) |en| return en;
            return null;
        },
        else => return null,
    }
}

/// If `node` names an `@error` set (`IoError` or `lib.IoError`), return its name.
pub fn resolveErrorSetName(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    switch (node.*) {
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) return null;
            if (peelTypedefToErrorSet(state, p.name)) |es| return es;
            return null;
        },
        .member => |m| {
            if (m.object.* == .primary and m.property.* == .primary) {
                const alias = m.object.primary.name;
                const short = m.property.primary.name;
                var buf: [256]u8 = undefined;
                const dotted = std.fmt.bufPrint(&buf, "{s}.{s}", .{ alias, short }) catch return null;
                const q = expr_path.resolveModuleType(state, dotted) catch return null;
                if (peelTypedefToErrorSet(state, q)) |es| return es;
            }
            // Nested module path (`sys.core.SyscallError`).
            const q = (expr_path.tryResolveStaticPath(state, node) catch null) orelse return null;
            if (peelTypedefToErrorSet(state, q)) |es| return es;
            return null;
        },
        else => return null,
    }
}

pub fn resolveStructName(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    switch (node.*) {
        .primary => |p| {
            if (p.kind != .identifier) return null;
            if (state.hasStructExact(p.name)) return p.name;
            if (expr_path.aliasModuleType(state, p.name)) |rt| {
                if (!std.mem.startsWith(u8, rt, "module:")) return rt;
            }
            return p.name; // unresolved base name
        },
        .member => |m| {
            if (m.property.* != .primary) return null;
            const obj_path = expr_path.tryResolveStaticPath(state, m.object) catch null orelse return null;
            const q = std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ obj_path, m.property.primary.name }) catch return null;
            state.owned.append(state.allocator, q) catch {};
            return q;
        },
        else => return null,
    }
}

/// Reject `mod.Private { … }` when `Private` is not exported from the imported module.
pub fn checkStructInitExport(state: *state_mod.CompilerState, type_expr: *ast.Node, qualified: []const u8) FromAstError!void {
    if (type_expr.* != .member) return;
    const mem = type_expr.member;
    if (mem.object.* != .primary or mem.property.* != .primary) return;
    if (std.mem.indexOf(u8, qualified, "::") == null) return;
    if (state.exports.contains(qualified)) return;
    return compile_error.compileFailFmt(state, "'{s}' has no export '{s}'", .{
        mem.object.primary.name,
        mem.property.primary.name,
    });
}
