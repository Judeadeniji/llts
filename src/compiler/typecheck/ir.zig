const std = @import("std");
const widths = @import("../widths.zig");
const decls_mod = @import("../decls.zig");

/// Stable identity of a source declaration (see `../decls.zig`). Nominal
/// type payloads carry this, never a spelling: type equality is ID
/// equality, and names are fetched from the table for display only.
pub const DeclId = decls_mod.DeclId;
pub const DeclTable = decls_mod.DeclTable;

pub const TypeTag = enum(u8) {
    i64 = 1,
    u1 = 2, // was bool; bool/boolean alias u1
    string = 3,
    null = 4,
    error_ = 5,
    array = 6,
    struct_ = 7,
    error_union = 8,
    u8 = 9,
    f32 = 10,
    f64 = 11,
    i8 = 12,
    i16 = 13,
    i32 = 14,
    u16 = 15,
    u32 = 16,
    u64 = 17,
    isize = 18,
    usize = 19,
    fsize = 20,
};

pub const Type = union(enum) {
    u1,
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,
    f32,
    f64,
    isize,
    usize,
    fsize,
    /// NUL-terminated C string (`c_str`). Native extern ABI only; deliberately
    /// distinct from LLTS `string` (a length-carrying `const []u8`).
    c_str,
    null,
    /// Unit: function completed with no result (`(): void`, bare `return;`).
    /// Distinct from `null` (optional absence) and `never` (noreturn / bottom).
    void,
    error_,
    unknown,
    never,
    struct_: DeclId,
    enum_: DeclId,
    /// Singleton enum variant used as a type (`ExprKind.Literal`).
    enum_lit: struct { enm: DeclId, variant: DeclId },
    /// String / int / bool singleton types (`"a"`, `0`, `true`).
    str_lit: []const u8,
    int_lit: i64,
    bool_lit: bool,
    /// Untyped numeric literals/expressions (resolve at point of use or default to i64/f64).
    untyped_int,
    untyped_float,
    array: struct { elem: *Type, length: ?usize, is_const: bool = false },
    /// `[T, U, …]` fixed heterogeneous product (runtime: value array).
    tuple: []Type,
    ptr: *Type,
    /// Opaque runtime-owned handle (`Shared`): a single pointer word whose
    /// provenance is the runtime, not any caller frame, so *copying* the
    /// handle across a task/channel boundary is sendable by construction.
    /// The pointee is never accessed through it; FFI boundaries view it as
    /// `*u8`. This is a language type — any package may use it.
    shared,
    union_: []Type,
    /// Go-style distinct `@type Name = T` (aliases unwrap and never appear here).
    defined: struct { decl: DeclId, underlying: *Type },
    /// `@func(T, U): R` — first-class function type (structural).
    /// `escaping` (`@task(T, U): R`) means the callee may invoke the value
    /// after the call returns: immortal environment, sendable captures.
    func: struct { params: []Type, ret: *Type, variadic: bool, param_is_optional: []bool, escaping: bool = false },
    /// `{ field: T; … }` anonymous object shape (structural).
    shape: []ShapeField,
    /// `@error Name` closed error set.
    error_set: DeclId,
    /// Singleton error member used as a type (`IoError.NotFound`).
    error_lit: struct { set: DeclId, variant: DeclId },
    /// The type of types (`@typeOf(x)`, `i64` used as a value). Compile-time only;
    /// the denoted type of a type-valued node lives in `state.type_call_results`.
    type_,
};

pub const ShapeField = struct {
    name: []const u8,
    ty: Type,
};

pub const TUnknown: Type = .{ .unknown = {} };
pub const TU1: Type = .{ .u1 = {} };
/// Alias for u1 (`bool` / `boolean`).
pub const TBool: Type = TU1;
pub const TI8: Type = .{ .i8 = {} };
pub const TI16: Type = .{ .i16 = {} };
pub const TI32: Type = .{ .i32 = {} };
pub const TI64: Type = .{ .i64 = {} };
/// Alias for the default integer width (`int` / `number` → i64).
pub const TInt: Type = TI64;
pub const TU8: Type = .{ .u8 = {} };
pub const TU16: Type = .{ .u16 = {} };
pub const TU32: Type = .{ .u32 = {} };
pub const TU64: Type = .{ .u64 = {} };
/// Alias for u8 (`byte`).
pub const TByte: Type = TU8;
pub const TF32: Type = .{ .f32 = {} };
pub const TF64: Type = .{ .f64 = {} };
pub const TISize: Type = .{ .isize = {} };
pub const TUSize: Type = .{ .usize = {} };
pub const TFSize: Type = .{ .fsize = {} };
pub const TNull: Type = .{ .null = {} };
pub const TVoid: Type = .{ .void = {} };
pub const TError: Type = .{ .error_ = {} };
pub const TNever: Type = .{ .never = {} };
pub const TType: Type = .{ .type_ = {} };
pub const TUntypedInt: Type = .{ .untyped_int = {} };
pub const TUntypedFloat: Type = .{ .untyped_float = {} };

var byte_elem: Type = .{ .u8 = {} };
pub const TString: Type = .{ .array = .{ .elem = &byte_elem, .length = null, .is_const = true } };
pub const TCStr: Type = .{ .c_str = {} };
pub const TShared: Type = .{ .shared = {} };

/// Allocator used while building type trees during a typecheck pass.
pub const TypeAlloc = struct {
    allocator: std.mem.Allocator,

    pub fn allocType(self: TypeAlloc, t: Type) !*Type {
        const p = try self.allocator.create(Type);
        p.* = t;
        return p;
    }

    pub fn arrayType(self: TypeAlloc, elem: Type, length: ?usize, is_const: bool) !Type {
        const ep = try self.allocType(elem);
        return .{ .array = .{ .elem = ep, .length = length, .is_const = is_const } };
    }

    pub fn tupleType(self: TypeAlloc, elems: []const Type) !Type {
        const es = try self.allocator.alloc(Type, elems.len);
        @memcpy(es, elems);
        return .{ .tuple = es };
    }

    pub fn ptrType(self: TypeAlloc, elem: Type) !Type {
        const ep = try self.allocType(elem);
        return .{ .ptr = ep };
    }

    pub fn unionType(self: TypeAlloc, arms: []const Type) !Type {
        var flat: std.ArrayList(Type) = .empty;
        defer flat.deinit(self.allocator);
        for (arms) |a| {
            switch (a) {
                .union_ => |inner| try flat.appendSlice(self.allocator, inner),
                .never => {},
                else => try flat.append(self.allocator, a),
            }
        }
        var unique: std.ArrayList(Type) = .empty;
        errdefer unique.deinit(self.allocator);
        for (flat.items) |a| {
            var found = false;
            for (unique.items) |u| {
                if (typeEquals(a, u)) {
                    found = true;
                    break;
                }
            }
            if (!found) try unique.append(self.allocator, a);
        }
        if (unique.items.len == 0) return TNever;
        if (unique.items.len == 1) {
            const only = unique.items[0];
            unique.deinit(self.allocator);
            return only;
        }
        const slice = try unique.toOwnedSlice(self.allocator);
        return .{ .union_ = slice };
    }

    pub fn definedType(self: TypeAlloc, table: *DeclTable, name: []const u8, underlying: Type) !Type {
        const up = try self.allocType(underlying);
        const decl = try table.intern(.typedef_t, name, null);
        return .{ .defined = .{ .decl = decl, .underlying = up } };
    }

    pub fn funcType(self: TypeAlloc, params: []const Type, ret: Type, variadic: bool, param_is_optional: []bool) !Type {
        const ps = try self.allocator.alloc(Type, params.len);
        @memcpy(ps, params);
        const rp = try self.allocType(ret);
        const opt = try self.allocator.alloc(bool, param_is_optional.len);
        @memcpy(opt, param_is_optional);
        return .{ .func = .{ .params = ps, .ret = rp, .variadic = variadic, .param_is_optional = opt } };
    }

    /// `@task(T, U): R` — an escaping function type (see `Type.func`).
    pub fn taskType(self: TypeAlloc, params: []const Type, ret: Type, variadic: bool, param_is_optional: []bool) !Type {
        var t = try self.funcType(params, ret, variadic, param_is_optional);
        t.func.escaping = true;
        return t;
    }

    pub fn shapeType(self: TypeAlloc, fields: []const ShapeField) !Type {
        const fs = try self.allocator.alloc(ShapeField, fields.len);
        @memcpy(fs, fields);
        return .{ .shape = fs };
    }
};

/// Ultimate non-defined / non-alias shape (follows `.defined` chain).
pub fn peelDefined(t: Type) Type {
    var cur = t;
    while (cur == .defined) cur = cur.defined.underlying.*;
    return cur;
}

/// True when `t` is an escaping function type (`@task(...)`, optionally
/// behind `@type` wrappers or `?`). The compiler keys task lowering and
/// capture validation off this type — never off a callee's name.
pub fn isEscapingFunc(t: Type) bool {
    const p = peelDefined(t);
    if (p == .func) return p.func.escaping;
    if (optionalPayload(p)) |payload| return isEscapingFunc(payload);
    return false;
}

/// True when `t` is, or (through `@type` wrappers and union arms) contains,
/// an escaping `@task` function type: a value of this type may be invoked
/// as a task, so capture validation must run wherever a value flows into a
/// slot of this type. Descends unions only — aggregate slots (`[N]@task`,
/// shape fields) are validated element-wise at their own gates.
pub fn unionContainsEscapingFunc(t: Type) bool {
    return unionContainsEscapingFuncRec(t, 0);
}

fn unionContainsEscapingFuncRec(t: Type, depth: u8) bool {
    if (depth > 32) return false;
    return switch (peelDefined(t)) {
        .func => |f| f.escaping,
        .union_ => |arms| blk: {
            for (arms) |arm| if (unionContainsEscapingFuncRec(arm, depth + 1)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// True when `t` is, or (through `@type` wrappers and union arms)
/// contains, a function type at all: values of such a type may hold a
/// closure whose captures need checking. Plain data arms of a union slot
/// (e.g. the `i64` in `@task(): void | i64`) are not functions.
pub fn typeContainsFunc(t: Type) bool {
    return typeContainsFuncRec(t, 0);
}

fn typeContainsFuncRec(t: Type, depth: u8) bool {
    if (depth > 32) return false;
    return switch (peelDefined(t)) {
        .func => true,
        .union_ => |arms| blk: {
            for (arms) |arm| if (typeContainsFuncRec(arm, depth + 1)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// True when every value of `t` is either null or an escaping `@task`
/// function: such values were capture-validated when they were created, so
/// forwarding them into another escaping slot needs no re-check.
pub fn escapingOrNullOnly(t: Type) bool {
    return escapingOrNullOnlyRec(t, 0);
}

fn escapingOrNullOnlyRec(t: Type, depth: u8) bool {
    if (depth > 32) return false;
    const p = peelDefined(t);
    if (p == .null) return true;
    if (p == .func) return p.func.escaping;
    if (optionalPayload(p)) |payload| return escapingOrNullOnlyRec(payload, depth + 1);
    if (p == .union_) {
        for (p.union_) |arm| if (!escapingOrNullOnlyRec(arm, depth + 1)) return false;
        return true;
    }
    return false;
}

/// True when a value carries no frame/immortal reference: scalars and literal
/// singletons. Aggregates, slices, pointers, and closures do. Shared by the
/// allocation facts and the emitter's loop-watermark decision.
pub fn isFrameFree(t: Type) bool {
    return switch (peelDefined(t)) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => true,
        .int_lit, .bool_lit, .untyped_int, .untyped_float, .null, .void => true,
        else => false,
    };
}

/// True when `&x` is allowed: handle-backed aggregates (struct, array/`[]T`,
/// tuple, shape), plus pointers and optional pointers, whose slots may be
/// addressed to form `**T` / `*?*T` out-parameters. Scalars and optional
/// aggregates remain unaddressable.
pub fn isAddressableAggregate(t: Type) bool {
    return isAggregateBacked(t) or isPointerSlot(t);
}

/// True for handle-backed aggregates only (struct, array, tuple, shape).
pub fn isAggregateBacked(t: Type) bool {
    return switch (peelDefined(t)) {
        .struct_, .array, .tuple, .shape => true,
        else => false,
    };
}

/// True for types stored as a single machine-word pointer: `*T`, `c_str`, and
/// their optionals (`?*T`, `?c_str`). Such a slot may be addressed to form the
/// out-parameter spelling a C API expects (`T **`, `char **`).
pub fn isPointerSlot(t: Type) bool {
    const p = peelDefined(t);
    return switch (p) {
        .ptr, .c_str, .shared => true,
        else => if (optionalPayload(p)) |payload| isPointerSlot(payload) else false,
    };
}

/// Peel optional and pointer wrappers so indexing / slicing see the aggregate
/// (auto-deref for `*T` / `?*T`). Stops at the first non-ptr/non-optional layer.
pub fn peelForIndex(t: Type) Type {
    var cur = t;
    while (true) {
        if (optionalPayload(cur)) |p| {
            cur = p;
            continue;
        }
        if (cur == .ptr) {
            cur = cur.ptr.*;
            continue;
        }
        return peelDefined(cur);
    }
}

pub fn typeFromWidth(w: widths.Width) Type {
    return switch (w) {
        .u1 => TU1,
        .i8 => TI8,
        .i16 => TI16,
        .i32 => TI32,
        .i64 => TI64,
        .u8 => TU8,
        .u16 => TU16,
        .u32 => TU32,
        .u64 => TU64,
        .f32 => TF32,
        .f64 => TF64,
        .isize => TISize,
        .usize => TUSize,
        .fsize => TFSize,
    };
}

pub fn widthOf(t: Type) ?widths.Width {
    return switch (t) {
        .defined => |d| widthOf(d.underlying.*),
        .int_lit => .i64,
        .bool_lit => .u1,
        .u1 => .u1,
        .i8 => .i8,
        .i16 => .i16,
        .i32 => .i32,
        .i64 => .i64,
        .u8 => .u8,
        .u16 => .u16,
        .u32 => .u32,
        .u64 => .u64,
        .f32 => .f32,
        .f64 => .f64,
        .isize => .isize,
        .usize => .usize,
        .fsize => .fsize,
        else => null,
    };
}

/// Resolve a builtin type name (`i64`, `string`, `void`, …) to its scalar
/// type. Null when `name` is not builtin. Pure: no table needed.
pub fn namedTypeScalar(name: []const u8) ?Type {
    if (widths.fromName(name)) |w| return typeFromWidth(w);
    if (std.mem.eql(u8, name, "null")) return TNull;
    if (std.mem.eql(u8, name, "void")) return TVoid;
    if (std.mem.eql(u8, name, "never")) return TNever;
    if (std.mem.eql(u8, name, "error")) return TError;
    if (std.mem.eql(u8, name, "string")) return TString;
    if (std.mem.eql(u8, name, "c_str")) return TCStr;
    if (std.mem.eql(u8, name, "Shared")) return TShared;
    if (std.mem.eql(u8, name, "unknown")) return TUnknown;
    if (std.mem.eql(u8, name, "type")) return TType;
    return null;
}

/// Type denoted by a bare name: builtins resolve to scalars, anything else
/// is interned as a struct declaration. Kind-aware resolution (enum,
/// typedef, error set) lives in `from_ast.resolveNamedType`.
pub fn namedType(table: *DeclTable, name: []const u8) !Type {
    if (namedTypeScalar(name)) |scalar| return scalar;
    return .{ .struct_ = try table.intern(.struct_t, name, null) };
}

/// `void` and `never` are not union arms (`?void` / `never | T` rejected).
pub fn isForbiddenUnionArm(t: Type) bool {
    return switch (peelDefined(t)) {
        .void, .never => true,
        else => false,
    };
}

pub fn isBuiltinTypeName(name: []const u8) bool {
    if (std.mem.eql(u8, name, "TargetArch") or std.mem.eql(u8, name, "TargetOs") or
        std.mem.eql(u8, name, "TargetFamily")) return true;
    return namedTypeScalar(name) != null;
}

pub fn isUntypedNumeric(t: Type) bool {
    const p = peelDefined(t);
    return p == .untyped_int or p == .untyped_float;
}

pub fn isNumeric(t: Type) bool {
    return widthOf(t) != null or isUntypedNumeric(t);
}

pub fn isInteger(t: Type) bool {
    return if (widthOf(t)) |w| !w.isFloat() else peelDefined(t) == .untyped_int;
}

pub fn isFloat(t: Type) bool {
    return if (widthOf(t)) |w| w.isFloat() else peelDefined(t) == .untyped_float;
}

fn displayWidth(t: Type) []const u8 {
    return widthOf(t).?.name();
}

pub fn cleanTypeName(name: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, name, "::")) |idx| {
        return name[idx + 2 ..];
    }
    return name;
}

pub fn displayTypeAlloc(allocator: std.mem.Allocator, table: *const DeclTable, t: Type) ![]const u8 {
    return displayTypeAllocFlags(allocator, table, t, false);
}

/// Like `displayTypeAlloc`, but keeps module-qualified names (`mod.lls::Struct`)
/// intact.  Use for displays that are *stored and re-parsed* (struct field
/// layouts, typedef underlyings, param types) — stripping the qualifier there
/// makes same-named types from different modules indistinguishable.
pub fn displayTypeQualifiedAlloc(allocator: std.mem.Allocator, table: *const DeclTable, t: Type) ![]const u8 {
    return displayTypeAllocFlags(allocator, table, t, true);
}

fn dispNamed(allocator: std.mem.Allocator, table: *const DeclTable, id: DeclId, qualified: bool) ![]const u8 {
    const name = table.displayName(id);
    return try allocator.dupe(u8, if (qualified) name else cleanTypeName(name));
}

fn displayTypeAllocFlags(allocator: std.mem.Allocator, table: *const DeclTable, t: Type, qualified: bool) ![]const u8 {
    return switch (t) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => try allocator.dupe(u8, displayWidth(t)),
        .c_str => try allocator.dupe(u8, "c_str"),
        .shared => try allocator.dupe(u8, "Shared"),
        .null => try allocator.dupe(u8, "null"),
        .void => try allocator.dupe(u8, "void"),
        .error_ => try allocator.dupe(u8, "error"),
        .unknown => try allocator.dupe(u8, "unknown"),
        .never => try allocator.dupe(u8, "never"),
        .type_ => try allocator.dupe(u8, "type"),
        .struct_ => |id| try dispNamed(allocator, table, id, qualified),
        .enum_ => |id| try dispNamed(allocator, table, id, qualified),
        .enum_lit => |e| try dispNamed(allocator, table, e.variant, qualified),
        .str_lit => |s| try std.fmt.allocPrint(allocator, "\"{s}\"", .{s}),
        .int_lit => |n| try std.fmt.allocPrint(allocator, "{d}", .{n}),
        .bool_lit => |b| try allocator.dupe(u8, if (b) "true" else "false"),
        .untyped_int => try allocator.dupe(u8, "untyped_int"),
        .untyped_float => try allocator.dupe(u8, "untyped_float"),
        .array => |a| blk: {
            const elem = try displayTypeAllocFlags(allocator, table, a.elem.*, qualified);
            defer allocator.free(elem);
            if (a.is_const) {
                if (a.length) |len| {
                    break :blk try std.fmt.allocPrint(allocator, "const [{d}]{s}", .{ len, elem });
                }
                break :blk try std.fmt.allocPrint(allocator, "const []{s}", .{elem});
            }
            if (a.length) |len| {
                break :blk try std.fmt.allocPrint(allocator, "[{d}]{s}", .{ len, elem });
            }
            break :blk try std.fmt.allocPrint(allocator, "[]{s}", .{elem});
        },
        .tuple => |elems| blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            defer {
                for (parts.items) |p| allocator.free(p);
                parts.deinit(allocator);
            }
            for (elems) |e| try parts.append(allocator, try displayTypeAllocFlags(allocator, table, e, qualified));
            var total: usize = 2; // []
            for (parts.items, 0..) |p, i| {
                total += p.len;
                if (i > 0) total += 2;
            }
            const out = try allocator.alloc(u8, total);
            out[0] = '[';
            var offset: usize = 1;
            for (parts.items, 0..) |p, i| {
                if (i > 0) {
                    @memcpy(out[offset .. offset + 2], ", ");
                    offset += 2;
                }
                @memcpy(out[offset .. offset + p.len], p);
                offset += p.len;
            }
            out[offset] = ']';
            break :blk out;
        },
        .ptr => |p| blk: {
            const inner = try displayTypeAllocFlags(allocator, table, p.*, qualified);
            defer allocator.free(inner);
            break :blk try std.fmt.allocPrint(allocator, "*{s}", .{inner});
        },
        .func => |f| blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            defer {
                for (parts.items) |p| allocator.free(p);
                parts.deinit(allocator);
            }
            for (f.params, 0..) |p, i| {
                const d = try displayTypeAllocFlags(allocator, table, p, qualified);
                if (f.variadic and i + 1 == f.params.len) {
                    const with_dots = try std.fmt.allocPrint(allocator, "...{s}", .{d});
                    allocator.free(d);
                    try parts.append(allocator, with_dots);
                } else {
                    try parts.append(allocator, d);
                }
            }
            var param_total: usize = 0;
            for (parts.items, 0..) |p, i| {
                param_total += p.len;
                if (i > 0) param_total += 2;
            }
            const params_s = try allocator.alloc(u8, param_total);
            defer allocator.free(params_s);
            var poff: usize = 0;
            for (parts.items, 0..) |p, i| {
                if (i > 0) {
                    @memcpy(params_s[poff .. poff + 2], ", ");
                    poff += 2;
                }
                @memcpy(params_s[poff .. poff + p.len], p);
                poff += p.len;
            }
            const ret = try displayTypeAllocFlags(allocator, table, f.ret.*, qualified);
            defer allocator.free(ret);
            break :blk try std.fmt.allocPrint(allocator, "{s}({s}): {s}", .{ if (f.escaping) "@task" else "@func", params_s, ret });
        },
        .shape => |fields| blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            defer {
                for (parts.items) |p| allocator.free(p);
                parts.deinit(allocator);
            }
            for (fields) |f| {
                const ty = try displayTypeAllocFlags(allocator, table, f.ty, qualified);
                defer allocator.free(ty);
                try parts.append(allocator, try std.fmt.allocPrint(allocator, "{s}: {s}", .{ f.name, ty }));
            }
            var total: usize = 2; // {}
            for (parts.items, 0..) |p, i| {
                total += p.len;
                if (i > 0) total += 2; // "; "
            }
            const out = try allocator.alloc(u8, total);
            out[0] = '{';
            var offset: usize = 1;
            for (parts.items, 0..) |p, i| {
                if (i > 0) {
                    @memcpy(out[offset .. offset + 2], "; ");
                    offset += 2;
                }
                @memcpy(out[offset .. offset + p.len], p);
                offset += p.len;
            }
            out[offset] = '}';
            break :blk out;
        },
        .error_set => |id| try dispNamed(allocator, table, id, qualified),
        .error_lit => |e| try dispNamed(allocator, table, e.variant, qualified),
        .defined => |d| try dispNamed(allocator, table, d.decl, qualified),
        .union_ => |arms| blk: {
            if (optionalPayload(t)) |payload| {
                const inner = try displayTypeAllocFlags(allocator, table, payload, qualified);
                defer allocator.free(inner);
                break :blk try std.fmt.allocPrint(allocator, "?{s}", .{inner});
            }
            var parts: std.ArrayList([]const u8) = .empty;
            defer {
                for (parts.items) |p| allocator.free(p);
                parts.deinit(allocator);
            }
            for (arms) |arm| try parts.append(allocator, try displayTypeAllocFlags(allocator, table, arm, qualified));
            var total: usize = 0;
            for (parts.items, 0..) |p, i| {
                total += p.len;
                if (i > 0) total += 3;
            }
            const out = try allocator.alloc(u8, total);
            var offset: usize = 0;
            for (parts.items, 0..) |p, i| {
                if (i > 0) {
                    @memcpy(out[offset .. offset + 3], " | ");
                    offset += 3;
                }
                @memcpy(out[offset .. offset + p.len], p);
                offset += p.len;
            }
            break :blk out;
        },
    };
}

pub fn displayTypeSimple(table: *const DeclTable, t: Type) ?[]const u8 {
    return switch (t) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => displayWidth(t),
        .c_str => "c_str",
        .shared => "Shared",
        .null => "null",
        .void => "void",
        .error_ => "error",
        .unknown => "unknown",
        .never => "never",
        .type_ => "type",
        .struct_ => |id| cleanTypeName(table.displayName(id)),
        .enum_ => |id| cleanTypeName(table.displayName(id)),
        .enum_lit => null,
        .str_lit, .int_lit, .bool_lit => null,
        .untyped_int => "untyped_int",
        .untyped_float => "untyped_float",
        .array => |a| if (a.elem.* == .u8 and a.length == null) (if (a.is_const) "const []u8" else "[]u8") else null,
        .ptr, .union_, .func, .tuple, .shape => null,
        .error_set => |id| cleanTypeName(table.displayName(id)),
        .error_lit => null,
        .defined => |d| cleanTypeName(table.displayName(d.decl)),
    };
}

pub fn displayType(table: *const DeclTable, t: Type) []const u8 {
    return displayTypeSimple(table, t) orelse "unknown";
}

pub fn typeEquals(a: Type, b: Type) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) {
        if (a == .union_ or b == .union_) {
            // Fall through
        } else return false;
    }
    return switch (a) {
        .struct_ => |id| b == .struct_ and id == b.struct_,
        .enum_ => |id| b == .enum_ and id == b.enum_,
        .enum_lit => |e| b == .enum_lit and e.enm == b.enum_lit.enm and e.variant == b.enum_lit.variant,
        .str_lit => |s| b == .str_lit and std.mem.eql(u8, s, b.str_lit),
        .int_lit => |n| b == .int_lit and n == b.int_lit,
        .bool_lit => |v| b == .bool_lit and v == b.bool_lit,
        .array => |aa| b == .array and aa.length == b.array.length and aa.is_const == b.array.is_const and typeEquals(aa.elem.*, b.array.elem.*),
        .tuple => |ae| blk: {
            if (b != .tuple) break :blk false;
            const be = b.tuple;
            if (ae.len != be.len) break :blk false;
            for (ae, be) |x, y| {
                if (!typeEquals(x, y)) break :blk false;
            }
            break :blk true;
        },
        .ptr => |p| b == .ptr and typeEquals(p.*, b.ptr.*),
        .shared => b == .shared,
        .func => |fa| blk: {
            if (b != .func) break :blk false;
            const fb = b.func;
            if (fa.variadic != fb.variadic) break :blk false;
            if (fa.escaping != fb.escaping) break :blk false;
            if (fa.params.len != fb.params.len) break :blk false;
            if (!typeEquals(fa.ret.*, fb.ret.*)) break :blk false;
            for (fa.params, fb.params) |pa, pb| {
                if (!typeEquals(pa, pb)) break :blk false;
            }
            break :blk true;
        },
        .shape => |fa| blk: {
            if (b != .shape) break :blk false;
            const fb = b.shape;
            if (fa.len != fb.len) break :blk false;
            for (fa, fb) |a_f, b_f| {
                if (!std.mem.eql(u8, a_f.name, b_f.name)) break :blk false;
                if (!typeEquals(a_f.ty, b_f.ty)) break :blk false;
            }
            break :blk true;
        },
        .error_set => |id| b == .error_set and id == b.error_set,
        .error_lit => |e| b == .error_lit and e.set == b.error_lit.set and e.variant == b.error_lit.variant,
        .defined => |d| (b == .defined and d.decl == b.defined.decl) or typeEquals(d.underlying.*, b),
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize, .c_str, .null, .void, .error_, .unknown, .never, .type_, .untyped_int, .untyped_float => std.meta.activeTag(a) == std.meta.activeTag(b),
        .union_ => |arms| blk: {
            if (b != .union_) break :blk false;
            if (arms.len != b.union_.len) break :blk false;
            for (arms) |arm| {
                var found = false;
                for (b.union_) |other| {
                    if (typeEquals(arm, other)) {
                        found = true;
                        break;
                    }
                }
                if (!found) break :blk false;
            }
            break :blk true;
        },
    };
}

/// Canonical encoding of a type for instantiation identity (design §4.3):
/// a pure function of the type's structure and declaration IDs — never of
/// display spellings or of union arm order. Two types encode alike iff they
/// are the same type (modulo the func `param_is_optional` distinction, which
/// display-era memo keys also distinguished). The encoding is self-delimiting
/// so concatenated argument encodings cannot alias.
pub fn encodeType(t: Type, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    // IDs are the encoding; names never enter the key.
    switch (t) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => {
            try buf.appendSlice(allocator, "w");
            try buf.appendSlice(allocator, displayWidth(t));
            try buf.appendSlice(allocator, ";");
        },
        .c_str => try buf.appendSlice(allocator, "cs;"),
        .shared => try buf.appendSlice(allocator, "sh;"),
        .null => try buf.appendSlice(allocator, "n;"),
        .void => try buf.appendSlice(allocator, "v;"),
        .error_ => try buf.appendSlice(allocator, "err;"),
        .unknown => try buf.appendSlice(allocator, "?;"),
        .never => try buf.appendSlice(allocator, "!;"),
        .type_ => try buf.appendSlice(allocator, "T;"),
        .untyped_int => try buf.appendSlice(allocator, "ui;"),
        .untyped_float => try buf.appendSlice(allocator, "uf;"),
        .struct_ => |id| {
            try buf.appendSlice(allocator, "s");
            try appendDec(buf, allocator, @intFromEnum(id));
            try buf.appendSlice(allocator, ";");
        },
        .enum_ => |id| {
            try buf.appendSlice(allocator, "e");
            try appendDec(buf, allocator, @intFromEnum(id));
            try buf.appendSlice(allocator, ";");
        },
        .error_set => |id| {
            try buf.appendSlice(allocator, "r");
            try appendDec(buf, allocator, @intFromEnum(id));
            try buf.appendSlice(allocator, ";");
        },
        .enum_lit => |e| {
            try buf.appendSlice(allocator, "L");
            try appendDec(buf, allocator, @intFromEnum(e.enm));
            try buf.appendSlice(allocator, ".");
            try appendDec(buf, allocator, @intFromEnum(e.variant));
            try buf.appendSlice(allocator, ";");
        },
        .error_lit => |e| {
            try buf.appendSlice(allocator, "R");
            try appendDec(buf, allocator, @intFromEnum(e.set));
            try buf.appendSlice(allocator, ".");
            try appendDec(buf, allocator, @intFromEnum(e.variant));
            try buf.appendSlice(allocator, ";");
        },
        .defined => |d| {
            try buf.appendSlice(allocator, "d");
            try appendDec(buf, allocator, @intFromEnum(d.decl));
            try buf.appendSlice(allocator, "(");
            try encodeType(d.underlying.*, buf, allocator);
            try buf.appendSlice(allocator, ")");
        },
        .ptr => |p| {
            try buf.appendSlice(allocator, "p(");
            try encodeType(p.*, buf, allocator);
            try buf.appendSlice(allocator, ")");
        },
        .array => |a| {
            try buf.appendSlice(allocator, "a");
            if (a.length) |len| {
                try appendDec(buf, allocator, @intCast(len));
            } else {
                try buf.appendSlice(allocator, "-");
            }
            try buf.appendSlice(allocator, if (a.is_const) "c(" else "v(");
            try encodeType(a.elem.*, buf, allocator);
            try buf.appendSlice(allocator, ")");
        },
        .tuple => |elems| {
            try buf.appendSlice(allocator, "t[");
            for (elems, 0..) |elem, i| {
                if (i > 0) try buf.appendSlice(allocator, ",");
                try encodeType(elem, buf, allocator);
            }
            try buf.appendSlice(allocator, "]");
        },
        .shape => |fields| {
            try buf.appendSlice(allocator, "h[");
            for (fields) |f| {
                try buf.appendSlice(allocator, f.name);
                try buf.appendSlice(allocator, "=");
                try encodeType(f.ty, buf, allocator);
                try buf.appendSlice(allocator, ";");
            }
            try buf.appendSlice(allocator, "]");
        },
        .func => |f| {
            try buf.appendSlice(allocator, "f");
            if (f.escaping) try buf.appendSlice(allocator, "t");
            if (f.variadic) try buf.appendSlice(allocator, "v");
            try buf.appendSlice(allocator, "(");
            for (f.params, 0..) |param, i| {
                if (i > 0) try buf.appendSlice(allocator, ",");
                if (i < f.param_is_optional.len and f.param_is_optional[i]) {
                    try buf.appendSlice(allocator, "?");
                }
                try encodeType(param, buf, allocator);
            }
            try buf.appendSlice(allocator, ")->");
            try encodeType(f.ret.*, buf, allocator);
        },
        .union_ => |arms| {
            // Set semantics (as in `typeEquals`): sort arm encodings so the
            // key does not depend on spelling order.
            var encoded: std.ArrayList([]const u8) = .empty;
            defer encoded.deinit(allocator);
            defer {
                for (encoded.items) |e| allocator.free(e);
            }
            for (arms) |arm| {
                var tmp: std.ArrayList(u8) = .empty;
                errdefer tmp.deinit(allocator);
                try encodeType(arm, &tmp, allocator);
                try encoded.append(allocator, try tmp.toOwnedSlice(allocator));
            }
            // Insertion sort: arm counts are small and this avoids depending
            // on a sort helper's signature.
            var i: usize = 1;
            while (i < encoded.items.len) : (i += 1) {
                var j = i;
                while (j > 0 and std.mem.order(u8, encoded.items[j], encoded.items[j - 1]) == .lt) : (j -= 1) {
                    std.mem.swap([]const u8, &encoded.items[j], &encoded.items[j - 1]);
                }
            }
            try buf.appendSlice(allocator, "u[");
            for (encoded.items, 0..) |e, idx| {
                if (idx > 0) try buf.appendSlice(allocator, ",");
                try buf.appendSlice(allocator, e);
            }
            try buf.appendSlice(allocator, "]");
        },
        .str_lit => |s| {
            try buf.appendSlice(allocator, "S");
            try appendDec(buf, allocator, @intCast(s.len));
            try buf.appendSlice(allocator, ":");
            try buf.appendSlice(allocator, s);
            try buf.appendSlice(allocator, ";");
        },
        .int_lit => |n| {
            try buf.appendSlice(allocator, "i");
            var tmp: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch unreachable;
            try buf.appendSlice(allocator, s);
            try buf.appendSlice(allocator, ";");
        },
        .bool_lit => |v| try buf.appendSlice(allocator, if (v) "b1;" else "b0;"),
    }
}

fn appendDec(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch unreachable;
    try buf.appendSlice(allocator, s);
}

pub fn optionalPayload(t: Type) ?Type {
    if (t != .union_) return null;
    var payload: ?Type = null;
    var saw_null = false;
    for (t.union_) |arm| {
        if (arm == .null) {
            saw_null = true;
            continue;
        }
        if (payload != null) return null;
        payload = arm;
    }
    if (!saw_null) return null;
    return payload;
}

/// Declaration identity of the named struct a type denotes, peeling
/// pointers, optionals, and `@type` wrappers. Callers fetch the display
/// name from the declaration table when they need one (binding/diagnostics).
pub fn structIdOf(t: Type) ?DeclId {
    return switch (t) {
        .struct_ => |id| id,
        .ptr => |p| structIdOf(p.*),
        // `@type Name = {…}` layouts are registered under Name.
        .defined => |d| if (d.underlying.* == .shape) d.decl else structIdOf(d.underlying.*),
        else => if (optionalPayload(t)) |p| structIdOf(p) else null,
    };
}

/// Shape field list, peeling `@type` wrappers.
pub fn shapeFieldsOf(t: Type) ?[]ShapeField {
    return switch (peelDefined(t)) {
        .shape => |f| f,
        else => if (optionalPayload(t)) |p| shapeFieldsOf(p) else null,
    };
}

/// True when `t` (through `@type` wrappers) is exactly `Shared`: such
/// values may be copied (`Shared ⊑ *u8`) but never viewed through a
/// covariant container — see the guards in `isSubtype`.
fn peelIsShared(t: Type) bool {
    return peelDefined(t) == .shared;
}

/// `a ⊑ b` — assignability. Prefer switching on the *expected* type (`b`).
pub fn isSubtype(a: Type, b: Type) bool {
    // Hot paths: bottom / top / identical.
    switch (a) {
        .never, .unknown => return true,
        else => {},
    }
    if (b == .unknown) return true;
    if (typeEquals(a, b)) return true;

    return switch (b) {
        // Distinct `@type Name`: coerce *into* Name from underlying; Name values do not unwrap.
        .defined => |d| switch (a) {
            .defined => |ad| ad.decl == d.decl,
            else => isSubtype(a, d.underlying.*),
        },
        .union_ => |arms| switch (a) {
            .union_ => |a_arms| subtypeAll(a_arms, b),
            else => subtypeOfAny(a, arms),
        },
        .array => |ba| switch (a) {
            .array => arraySubtype(a, b),
            .str_lit => |s| ba.elem.* == .u8 and (ba.length == null or ba.length.? == s.len),
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .tuple => |be| switch (a) {
            .tuple => |ae| blk: {
                if (ae.len != be.len) break :blk false;
                for (ae, be) |x, y| {
                    if (peelIsShared(x) and !peelIsShared(y)) break :blk false;
                    if (!isSubtype(x, y)) break :blk false;
                }
                break :blk true;
            },
            // Homogeneous `[N]T` may fill a tuple of length N.
            .array => |aa| blk: {
                if (aa.length == null or aa.length.? != be.len) break :blk false;
                for (be) |bt| {
                    if (peelIsShared(aa.elem.*) and !peelIsShared(bt)) break :blk false;
                    if (!isSubtype(aa.elem.*, bt)) break :blk false;
                }
                break :blk true;
            },
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .ptr => |bp| switch (a) {
            // Covariant pointees: `*Lit ⊑ *Expr` when `Lit ⊑ Expr` (e.g. Expr = Lit | Bin).
            // Exception: a pointer *to* a `Shared` handle is invariant —
            // covariance would let a `**u8` alias overwrite runtime-owned
            // handle storage with raw pointers. (By-value `Shared ⊑ *u8`
            // below stays: copying a handle is not storing into one.)
            .ptr => |ap| blk: {
                if (peelIsShared(ap.*) and !peelIsShared(bp.*)) break :blk false;
                break :blk isSubtype(ap.*, bp.*);
            },
            // A `Shared` handle may be viewed as the raw `*u8` an FFI
            // boundary expects — never the reverse (that would launder
            // frame provenance into a trusted handle).
            .shared => bp.* == .u8,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .shared => switch (a) {
            .shared => true,
            .union_ => |arms| subtypeAll(arms, b),
            else => false,
        },
        .func => |bf| switch (a) {
            // `@func` and `@task` are mutually assignable at the top level:
            // escaping is a demand on the *creation* site (env lifetime +
            // captures), checked where a value flows into an escaping slot.
            // Parameter positions are the exception (see `funcSubtype`):
            // weakening an inner `@task` demand to `@func` would launder
            // unvalidated closures past every call-site gate.
            .func => |af| funcSubtype(af, bf),
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .shape => |bf| switch (a) {
            .shape => |af| shapeSubtype(af, bf),
            // Distinct `@type` values may satisfy a structural expected shape.
            .defined => |d| isSubtype(d.underlying.*, b),
            .union_ => |arms| subtypeAll(arms, b),
            else => false,
        },
        .error_set => |set_id| switch (a) {
            .error_set => |an| an == set_id,
            .error_lit => |e| e.set == set_id,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .error_lit => |el| switch (a) {
            .error_lit => |al| al.set == el.set and al.variant == el.variant,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .error_ => switch (a) {
            .error_, .error_set, .error_lit => true,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .enum_ => |enm| switch (a) {
            .enum_lit => |e| e.enm == enm,
            .i64 => true,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .c_str => switch (a) {
            // A string literal is a compile-time NUL-terminated C string when
            // passed/assigned directly; runtime `string` values are not.
            .str_lit => true,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .i64 => switch (a) {
            .enum_, .enum_lit, .int_lit => true,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        .u1 => switch (a) {
            .bool_lit => true,
            .union_ => |arms| subtypeAll(arms, b),
            .defined => false,
            else => false,
        },
        // Widths and everything else: only union/literal widenings left.
        else => switch (a) {
            .defined => false,
            .union_ => |arms| subtypeAll(arms, b),
            .str_lit => isByteSlice(b),
            .int_lit => isInteger(b),
            .bool_lit => false, // only ⊑ u1, handled above
            .enum_lit => false,
            else => false,
        },
    };
}

fn subtypeOfAny(a: Type, arms: []const Type) bool {
    for (arms) |arm| {
        if (isSubtype(a, arm)) return true;
    }
    return false;
}

fn subtypeAll(arms: []const Type, b: Type) bool {
    for (arms) |arm| {
        if (!isSubtype(arm, b)) return false;
    }
    return true;
}

fn arraySubtype(a: Type, b: Type) bool {
    const aa = a.array;
    const ba = b.array;
    // Stored `Shared` elements stay `Shared` (see the pointer case in
    // `isSubtype`): an `[]*u8` view must not alias handle storage.
    if (peelIsShared(aa.elem.*) and !peelIsShared(ba.elem.*)) return false;
    if (!isSubtype(aa.elem.*, ba.elem.*)) return false;
    if (aa.is_const and !ba.is_const) return false;
    if (ba.length == null) return true;
    if (aa.length == null) return false;
    return aa.length.? == ba.length.?;
}

/// `fn(A)→R` ⊑ `fn(B)→S` when params are contravariant and return is covariant.
fn funcSubtype(a: anytype, b: anytype) bool {
    if (a.variadic != b.variadic) return false;
    if (a.params.len != b.params.len) return false;
    // Symmetric to parameters: a return position must not *introduce* an
    // escaping guarantee the supplier never declared. A plain-`@func`
    // factory whose result is consumed as `@task` would launder
    // unvalidated closures past the consumer's spawn gates; factories
    // must declare the `@task` return (their bodies are then checked at
    // the return gate). Direct closure-to-task conversions at validated
    // flow sites are unaffected (they do not go through `funcSubtype`).
    if (unionContainsEscapingFunc(b.ret.*) and !unionContainsEscapingFunc(a.ret.*)) return false;
    if (!isSubtype(a.ret.*, b.ret.*)) return false;
    for (a.params, b.params) |ap, bp| {
        // A parameter position must not weaken an escaping demand: if the
        // supplied function demands `@task` but the expected type only
        // promises `@func`, values the caller passes are checked against
        // the weakened type and never capture-validated.
        if (unionContainsEscapingFunc(ap) and !unionContainsEscapingFunc(bp)) return false;
        if (!isSubtype(bp, ap)) return false;
    }
    return true;
}

/// Structural: got has every expected field with a subtype (extra fields OK).
fn shapeSubtype(got: []const ShapeField, expected: []const ShapeField) bool {
    for (expected) |ef| {
        var found = false;
        for (got) |gf| {
            if (std.mem.eql(u8, gf.name, ef.name)) {
                if (peelIsShared(gf.ty) and !peelIsShared(ef.ty)) return false;
                if (!isSubtype(gf.ty, ef.ty)) return false;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

pub fn involvesUnknown(t: Type) bool {
    return switch (t) {
        .unknown => true,
        .array => |a| involvesUnknown(a.elem.*),
        .tuple => |elems| blk: {
            for (elems) |e| {
                if (involvesUnknown(e)) break :blk true;
            }
            break :blk false;
        },
        .ptr => |p| involvesUnknown(p.*),
        .func => |f| blk: {
            if (involvesUnknown(f.ret.*)) break :blk true;
            for (f.params) |p| {
                if (involvesUnknown(p)) break :blk true;
            }
            break :blk false;
        },
        .shape => |fields| blk: {
            for (fields) |f| {
                if (involvesUnknown(f.ty)) break :blk true;
            }
            break :blk false;
        },
        .defined => |d| involvesUnknown(d.underlying.*),
        .union_ => |arms| blk: {
            for (arms) |arm| {
                if (involvesUnknown(arm)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// True when the type peels to exactly `unknown`.
pub fn isUnknown(t: Type) bool {
    return peelDefined(t) == .unknown;
}

/// True when the type peels to exactly `null`.
pub fn isNull(t: Type) bool {
    return peelDefined(t) == .null;
}

/// True when the type peels to exactly `void` (unit).
pub fn isVoid(t: Type) bool {
    return peelDefined(t) == .void;
}

/// True when the type peels to exactly `never` (bottom).
pub fn isNever(t: Type) bool {
    return peelDefined(t) == .never;
}

/// True when the type peels to the bare `error` face (an error value with no
/// success arm).
pub fn isBareError(t: Type) bool {
    return peelDefined(t) == .error_;
}

/// True when the success arm is still `unknown`: plain `unknown`, or a union
/// carrying `unknown` (typically `unknown | error` from error-return
/// refinement). Used to decide whether a body can still refine the type.
pub fn hasUnknownSuccessArm(t: Type) bool {
    return switch (peelDefined(t)) {
        .unknown => true,
        .union_ => |arms| blk: {
            for (arms) |arm| {
                if (peelDefined(arm) == .unknown) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

pub fn isErrorArm(t: Type) bool {
    return switch (peelDefined(t)) {
        .error_, .error_set, .error_lit => true,
        .union_ => |arms| blk: {
            for (arms) |arm| {
                if (isErrorArm(arm)) break :blk true;
            }
            break :blk false;
        },
        else => if (optionalPayload(t)) |p| isErrorArm(p) else false,
    };
}

pub fn isErrorUnion(t: Type) bool {
    return switch (t) {
        .error_, .error_set, .error_lit => true,
        .defined => |d| isErrorUnion(d.underlying.*),
        .union_ => |arms| blk: {
            for (arms) |arm| {
                if (isErrorArm(arm)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

pub fn allowsError(t: Type) bool {
    return switch (t) {
        .error_, .error_set, .error_lit, .unknown => true,
        .defined => |d| allowsError(d.underlying.*),
        .union_ => |arms| blk: {
            for (arms) |arm| {
                if (isErrorArm(arm)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// True when a type carries no success payload: `void`, or an error union whose
/// only non-error arm is `void` (`void | E`). Such a function may fall off the
/// end of its body and is emitted as `.{ .ok = {} }`.
pub fn isVoidSuccess(t: Type) bool {
    const p = peelDefined(t);
    if (p == .void) return true;
    if (p != .union_) return false;
    var has_error = false;
    var has_void = false;
    for (p.union_) |arm| {
        if (isErrorArm(arm)) {
            has_error = true;
            continue;
        }
        if (peelDefined(arm) == .void) {
            has_void = true;
            continue;
        }
        return false;
    }
    return has_error and has_void;
}

pub fn unwrapError(ta: TypeAlloc, t: Type) !Type {
    return switch (t) {
        .error_, .error_set, .error_lit => TNever,
        .defined => |d| try unwrapError(ta, d.underlying.*),
        .union_ => |arms| blk: {
            var kept: std.ArrayList(Type) = .empty;
            defer kept.deinit(ta.allocator);
            for (arms) |arm| {
                if (!isErrorArm(arm)) try kept.append(ta.allocator, arm);
            }
            break :blk try ta.unionType(kept.items);
        },
        else => t,
    };
}

pub fn isByteSlice(t: Type) bool {
    const p = peelDefined(t);
    return p == .array and p.array.elem.* == .u8;
}

pub fn isString(t: Type) bool {
    const p = peelDefined(t);
    if (p == .str_lit) return true;
    if (p == .array and p.array.elem.* == .u8 and p.array.is_const and p.array.length == null) return true;
    return false;
}

pub fn typeTag(t: Type) ?TypeTag {
    return switch (peelDefined(t)) {
        .i8 => .i8,
        .i16 => .i16,
        .i32 => .i32,
        .i64 => .i64,
        .u8 => .u8,
        .u16 => .u16,
        .u32 => .u32,
        .u64 => .u64,
        .f32 => .f32,
        .f64 => .f64,
        .u1 => .u1,
        .isize => .isize,
        .usize => .usize,
        .fsize => .fsize,
        .null => .null,
        .error_ => .error_,
        .error_set, .error_lit => .error_,
        .array => |a| if (a.elem.* == .u8) .string else .array,
        .struct_, .shape => .struct_,
        .enum_, .enum_lit => .i64,
        .int_lit => .i64,
        .untyped_int => .i64,
        .untyped_float => .f64,
        .bool_lit => .u1,
        .str_lit => .string,
        .union_ => |u| if (isErrorUnion(.{ .union_ = u })) .error_union else null,
        // Native-only ABI type; no runtime tag representation.
        .c_str => null,
        else => null,
    };
}

/// Split `@func(…): R` into the params interior and optional return display.
pub fn splitFuncDisplay(s: []const u8) !?struct { params: []const u8, ret: ?[]const u8, escaping: bool } {
    const escaping = std.mem.startsWith(u8, s, "@task(");
    if (!escaping and !std.mem.startsWith(u8, s, "@func(")) return null;
    const open = "@func(".len - 1; // index of '('
    var depth: i32 = 0;
    var close: ?usize = null;
    var i: usize = open;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) {
                close = i;
                break;
            }
        }
    }
    const end = close orelse return error.CompileError;
    const params = s[open + 1 .. end];
    var rest = std.mem.trim(u8, s[end + 1 ..], " \t");
    var ret: ?[]const u8 = null;
    if (std.mem.startsWith(u8, rest, ":")) {
        ret = std.mem.trim(u8, rest[1..], " \t");
    }
    return .{ .params = params, .ret = ret, .escaping = escaping };
}

pub fn splitTopLevel(allocator: std.mem.Allocator, s: []const u8, sep: []const u8) ![][]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(allocator);
    var depth: i32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '[' or c == '(' or c == '{') depth += 1;
        if (c == ']' or c == ')' or c == '}') depth -= 1;
        if (depth == 0 and std.mem.startsWith(u8, s[i..], sep)) {
            try parts.append(allocator, std.mem.trim(u8, s[start..i], " \t"));
            i += sep.len;
            start = i;
            continue;
        }
        i += 1;
    }
    try parts.append(allocator, std.mem.trim(u8, s[start..], " \t"));
    return try parts.toOwnedSlice(allocator);
}

test "typeEquals is by DeclId; struct and enum never unify" {
    var table = DeclTable.init(std.testing.allocator);
    defer table.deinit();
    const s = try table.intern(.struct_t, "mod::Foo", null);
    const e = try table.intern(.enum_t, "mod::Foo", null);
    const same = try table.intern(.struct_t, "mod::Foo", null);
    try std.testing.expectEqual(s, same);
    // Same spelling, different declaration kind: distinct types, never equal.
    try std.testing.expect(!typeEquals(.{ .struct_ = s }, .{ .enum_ = e }));
    try std.testing.expect(!isSubtype(.{ .struct_ = s }, .{ .enum_ = e }));
    try std.testing.expect(typeEquals(.{ .struct_ = s }, .{ .struct_ = same }));
}

test "encodeType is canonical by DeclId and union-order independent" {
    const alloc = std.testing.allocator;
    var table = DeclTable.init(alloc);
    defer table.deinit();
    const s = try table.intern(.struct_t, "mod::Foo", null);
    const e = try table.intern(.enum_t, "mod::Foo", null);
    const bar = try table.intern(.struct_t, "mod::Bar", null);

    const Enc = struct {
        fn enc(t: Type) ![]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(std.testing.allocator);
            try encodeType(t, &buf, std.testing.allocator);
            return buf.toOwnedSlice(std.testing.allocator);
        }
    };

    const es = try Enc.enc(.{ .struct_ = s });
    defer alloc.free(es);
    const ee = try Enc.enc(.{ .enum_ = e });
    defer alloc.free(ee);
    // Same spelling, different declaration: different keys.
    try std.testing.expect(!std.mem.eql(u8, es, ee));

    const eb = try Enc.enc(.{ .struct_ = bar });
    defer alloc.free(eb);
    try std.testing.expect(!std.mem.eql(u8, es, eb));

    // Union arm order must not change the key.
    var arms1 = [_]Type{ .{ .struct_ = s }, .{ .struct_ = bar } };
    var arms2 = [_]Type{ .{ .struct_ = bar }, .{ .struct_ = s } };
    const enc1 = try Enc.enc(.{ .union_ = &arms1 });
    defer alloc.free(enc1);
    const enc2 = try Enc.enc(.{ .union_ = &arms2 });
    defer alloc.free(enc2);
    try std.testing.expectEqualStrings(enc1, enc2);

    // Structure matters: `*Foo` is not `Foo`, `[3]u8` is not `[]u8`.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ta = TypeAlloc{ .allocator = arena.allocator() };
    const ps = try Enc.enc(try ta.ptrType(.{ .struct_ = s }));
    defer alloc.free(ps);
    try std.testing.expect(!std.mem.eql(u8, ps, es));
    const a3 = try Enc.enc(try ta.arrayType(TU8, 3, false));
    defer alloc.free(a3);
    const aslice = try Enc.enc(try ta.arrayType(TU8, null, false));
    defer alloc.free(aslice);
    try std.testing.expect(!std.mem.eql(u8, a3, aslice));
    _ = &arms1;
    _ = &arms2;
}
