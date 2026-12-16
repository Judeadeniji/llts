//! Top-level type registration shared by the analyzer and the LSP.
//!
//! These functions populate the compiler's type tables (`structs`, `enums`,
//! `error_sets`, `typedefs`) and qualify method names. They never emit code:
//! the native backend reads the tables during lowering, and the analyzer
//! needs them before typecheck so declarations can refer to each other.

const std = @import("std");
const ast = @import("../ast/root.zig");
const state_mod = @import("state.zig");
const from_ast = @import("typecheck/from_ast.zig");
const ir = @import("typecheck/ir.zig");
const compile_errors = @import("../errors/compile.zig");
const layout = @import("layout.zig");

const CompilerState = state_mod.CompilerState;

/// Register a top-level declaration's type. Other statement kinds are
/// ignored; this is the analysis-only slice of the old statement compiler.
pub fn compileDeclaration(state: *CompilerState, node: *ast.Node) !void {
    // Field and RHS types resolve aliases relative to the module that wrote
    // them, so point diagnostics at this declaration before touching tables.
    const loc = node.loc();
    if (loc.line > 0) state.diag_line = loc.line;
    if (loc.column > 0) state.diag_column = loc.column;
    if (loc.path.len > 0) state.diag_path = loc.path;
    if (loc.path.len > 0) state.module_hint = loc.path;

    switch (node.*) {
        .struct_decl => |*s| try compileStruct(state, s, node),
        .enum_decl => |*e| try compileEnum(state, e),
        .error_decl => |*e| try compileErrorDecl(state, e),
        .type_decl => |*td| try compileTypeDecl(state, td),
        else => {},
    }
}

pub fn compileStruct(state: *CompilerState, s: *const ast.StructDecl, origin: ?*ast.Node) !void {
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
            from_ast.typeFromAst(ann, state, state.typeAlloc()) catch try ir.namedType(&state.decls, disp)
        else
            try ir.namedType(&state.decls, disp);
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
    const sid0 = try state.structDeclId(s.name);
    if (state.structs.fetchRemove(sid0)) |kv| {
        var old = kv.value;
        old.offsets.deinit();
        old.types.deinit();
        old.field_irs.deinit(state.allocator);
        old.field_metadata.deinit(state.allocator);
        if (old.field_names.len > 0) state.allocator.free(old.field_names);
    }
    const struct_id = sid0;
    try state.structs.put(struct_id, .{
        .name = s.name,
        // Identity of the declaration — privacy is decided against this, not
        // against the type's (possibly aliased) spelling or its module.
        .id = struct_id,
        .size = laid.size,
        .alignment = laid.alignment,
        .is_extern = s.is_extern,
        .abi = s.abi,
        .origin = origin,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
        .field_metadata = field_metadata,
        .field_names = field_names,
    });

    // Qualify method names to Struct::method for dispatch
    for (s.methods) |m| {
        if (m.* != .function_decl) continue;
        if (std.mem.indexOf(u8, m.function_decl.name, "::") != null) {
            if (state.funcDefPtrByName(m.function_decl.name)) |def| def.owner_struct = struct_id;
            continue;
        }
        const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ s.name, m.function_decl.name });
        try state.owned.append(state.allocator, q);
        // Update pending function registry key
        const old_id = state.funcIdExact(m.function_decl.name);
        if (old_id) |oid| if (state.functions.fetchRemove(oid)) |kv| {
            var def = kv.value;
            m.function_decl.name = q;
            def.node = m;
            def.owner_struct = struct_id;
            const qid = try state.funcDeclId(q);
            try state.functions.put(qid, def);
        } else {
            m.function_decl.name = q;
            if (state.funcDefPtrByName(q)) |def| def.owner_struct = struct_id;
        } else {
            m.function_decl.name = q;
            if (state.funcDefPtrByName(q)) |def| def.owner_struct = struct_id;
        }
    }
}

pub fn compileEnum(state: *CompilerState, e: *const ast.EnumDecl) !void {
    if (std.mem.eql(u8, e.name, "TargetArch") or std.mem.eql(u8, e.name, "TargetOs") or
        std.mem.eql(u8, e.name, "TargetFamily"))
    {
        return compile_errors.compileFailFmt(state, "Cannot redefine builtin enum '{s}'", .{e.name});
    }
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
    const eid = try state.enumDeclId(e.name);
    if (state.enums.fetchRemove(eid)) |kv| {
        var old = kv.value;
        old.variants.deinit();
        if (old.string_values) |*sv| sv.deinit();
    }
    try state.enums.put(eid, .{
        .name = e.name,
        .variants = variants,
        .string_values = string_values,
    });
}

pub fn compileErrorDecl(state: *CompilerState, e: *const ast.ErrorDecl) !void {
    if (state.hasStructExact(e.name) or state.hasEnumExact(e.name) or state.hasTypedefExact(e.name)) {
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
    const eid = try state.errorSetDeclId(e.name);
    if (state.error_sets.fetchRemove(eid)) |kv| {
        var old = kv.value;
        old.variants.deinit();
    }
    try state.error_sets.put(eid, .{
        .name = e.name,
        .variants = variants,
    });
}

pub fn compileTypeDecl(state: *CompilerState, td: *const ast.TypeDecl) !void {
    if (state.hasStructExact(td.name) or state.hasEnumExact(td.name) or state.hasErrorSetExact(td.name)) {
        return compile_errors.compileFailFmt(state, "Type name '{s}' already used by a struct, enum, or error set", .{td.name});
    }
    if (state.typedefDefByName(td.name)) |existing| {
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
    const tid = try state.typedefDeclId(td.name);
    try state.typedefs.put(tid, .{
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
    if (state.hasStructExact(key)) return;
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
            from_ast.typeFromAst(ann, state, state.typeAlloc()) catch try ir.namedType(&state.decls, field_disp)
        else
            try ir.namedType(&state.decls, field_disp);
        try field_irs.put(state.allocator, field.name, field_ir);
        try field_list.append(state.allocator, .{ .name = field.name, .type_name = field_disp });
    }
    const laid = try layout.layoutFields(state.allocator, field_list.items);
    const kid = try state.structDeclId(key);
    try state.structs.put(kid, .{
        .id = kid,
        .name = key,
        .size = laid.size,
        .offsets = laid.offsets,
        .types = type_map,
        .field_irs = field_irs,
    });
}
