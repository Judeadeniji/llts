//! Packed byte layout for structs (Track B step 2).

const std = @import("std");
const state_mod = @import("state.zig");
const widths = @import("widths.zig");
const ir = @import("typecheck/ir.zig");
const from_ast = @import("typecheck/from_ast.zig");

/// Packed field storage kinds. Numeric kinds 10+ match `widths.Width` + offset.
pub const FieldKind = enum(u8) {
    i64 = 0,
    f64 = 1,
    u1 = 2, // was bool; bool/boolean → u1
    handle = 3,
    ptr = 4,
    u8 = 5,
    f32 = 6,
    i8 = 7,
    i16 = 8,
    i32 = 9,
    u16 = 10,
    u32 = 11,
    u64 = 12,
};

pub const HANDLE_NULL_OFFSET: u32 = 0xFFFF_FFFF;

pub fn alignUp(offset: i32, alignment: i32) i32 {
    const a = alignment - 1;
    return (offset + a) & ~a;
}

const FixedArray = struct { len: usize, elem: []const u8 };

/// `[N]T` when the first `[...]` holds digits. Checking the bracket prefix
/// (rather than "no comma anywhere") keeps generic element types such as
/// `[8]Entry(i64, i64)` from being mistaken for tuples.
fn fixedArrayInfo(bare: []const u8) ?FixedArray {
    if (bare.len < 3 or bare[0] != '[') return null;
    const rb = std.mem.indexOfScalar(u8, bare, ']') orelse return null;
    if (rb <= 1) return null;
    for (bare[1..rb]) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const n = std.fmt.parseInt(usize, bare[1..rb], 10) catch return null;
    return .{ .len = n, .elem = bare[rb + 1 ..] };
}

/// `[]T` / `[]byte` / `string`-shaped slice name.
fn isSliceName(bare: []const u8) bool {
    return bare.len >= 2 and bare[0] == '[' and bare[1] == ']';
}

fn isTupleName(bare: []const u8) bool {
    return bare.len > 0 and bare[0] == '[' and fixedArrayInfo(bare) == null and !isSliceName(bare);
}

/// Packed optional fields (`?T` / `T | null`) are stored as handles so `null`
/// has a representation; value-level `@sizeOf(?T)` still uses the payload size.
pub fn isOptionalTypeName(type_name: []const u8) bool {
    if (type_name.len > 0 and type_name[0] == '?') return true;
    if (std.mem.indexOf(u8, type_name, " | null") != null) return true;
    if (std.mem.startsWith(u8, type_name, "null | ")) return true;
    return false;
}

pub fn sizeOfTypeName(type_name: []const u8) i32 {
    if (isOptionalTypeName(type_name)) return 8;
    const bare = unwrapTypeName(type_name);
    if (bare.len > 0 and bare[0] == '*') return 8; // pointer / heap handle
    if (std.mem.startsWith(u8, bare, "@func(") or std.mem.startsWith(u8, bare, "@task(")) return 8; // function value / handle
    if (bare.len > 0 and bare[0] == '{') return 8; // shape / object handle
    if (isTupleName(bare)) return 8; // tuple
    if (widths.fromName(bare)) |w| return w.size();
    if (std.mem.eql(u8, bare, "null") or std.mem.eql(u8, bare, "void"))
        return 0;
    // A string and a slice are fat pointers (`{ ptr, len }`) in the native
    // backend, so they occupy two machine words.
    if (std.mem.eql(u8, bare, "string") or std.mem.eql(u8, bare, "[]byte"))
        return 16;
    // Fixed array `[N]T`: size is N * sizeOf(T)
    if (fixedArrayInfo(bare)) |fa| {
        return @as(i32, @intCast(fa.len)) * sizeOfTypeName(fa.elem);
    }
    // Slice `[]T` has no length prefix: a fat pointer.
    if (isSliceName(bare)) return 16;
    return 8;
}

/// Size of a named type when enum/struct defs are available.
pub fn sizeOfNamedType(state: *state_mod.CompilerState, type_name: []const u8) i32 {
    // Optional values use an 8-byte handle and pointers/function values are
    // always one word wide; never fall through to the pointee's layout.
    if (isOptionalTypeName(type_name)) return 8;
    const bare = unwrapTypeName(type_name);
    if (bare.len > 0 and bare[0] == '*') return 8;
    if (std.mem.startsWith(u8, bare, "@func(") or std.mem.startsWith(u8, bare, "@task(")) return 8;
    if (state.typedefDefByName(bare)) |td| return sizeOfNamedType(state, td.underlying);
    if (state.hasEnumExact(bare)) return 8; // tag-only i64
    if (state.hasErrorSetExact(bare)) return 16; // rt.err.Error is a slice
    if (from_ast.lookupStruct(state, bare)) |sd| return sd.size;
    if (state.structDefByName(bare)) |sd| return sd.size;
    // Fixed array `[N]T` with named/nested element type
    if (fixedArrayInfo(bare)) |fa| {
        return @as(i32, @intCast(fa.len)) * sizeOfNamedType(state, fa.elem);
    }
    if (isSliceName(bare)) return 16;
    return sizeOfTypeName(type_name);
}

/// Static `@sizeOf` for a resolved type. Null when the type has no static size
/// (`unknown`, `never`, `type`).
pub fn sizeOfType(state: *state_mod.CompilerState, t: ir.Type) !?i32 {
    return switch (t) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => ir.widthOf(t).?.size(),
        .int_lit, .untyped_int, .untyped_float => 8,
        .bool_lit => widths.Width.u1.size(),
        .null, .void => 0,
        .defined => |d| try sizeOfType(state, d.underlying.*),
        .struct_ => |id| blk: {
            const name = state.declName(id);
            if (state.hasEnumExact(name)) break :blk 8;
            if (from_ast.lookupStruct(state, name)) |sd| break :blk sd.size;
            break :blk 8;
        },
        .shape => blk: {
            const disp = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, t);
            try state.owned.append(state.allocator, disp);
            if (from_ast.lookupStruct(state, disp)) |sd| break :blk sd.size;
            break :blk 8;
        },
        .union_ => blk: {
            // Error unions lower to `rt.err.Result(success)` (a tagged union of
            // the success type and `rt.err.Error`), not to a bare optional or
            // a generic 8-byte union. Size it accordingly so channel buffers
            // and @sizeOf agree with the emitted Zig type.
            var has_error = false;
            for (t.union_) |arm| {
                if (ir.isErrorArm(arm)) { has_error = true; break; }
            }
            if (has_error) {
                var succ_size: i32 = 0;
                for (t.union_) |arm| {
                    if (ir.isErrorArm(arm)) continue;
                    const sz = (try sizeOfType(state, arm)) orelse 8;
                    if (sz > succ_size) succ_size = sz;
                }
                if (succ_size == 0) succ_size = 8;
                const max_sz = @max(succ_size, 16);
                // tag (1 byte) plus payload, aligned to 8
                const total = max_sz + 1;
                const aligned = @divTrunc(total + 7, 8) * 8;
                break :blk aligned;
            }
            if (ir.optionalPayload(t)) |payload| {
                break :blk try sizeOfType(state, payload);
            }
            break :blk 8;
        },
        .array => |arr| blk: {
            // Fixed array `[N]T` has concrete static size N * sizeOf(T).
            if (arr.length) |len| {
                const elem_sz = (try sizeOfType(state, arr.elem.*)) orelse return null;
                break :blk @as(i32, @intCast(len)) * elem_sz;
            }
            // Unbounded array / slice / string: emitted as `[]T`, a fat pointer.
            break :blk 16;
        },
        .str_lit => 16,
        .enum_, .enum_lit, .c_str, .shared, .tuple, .ptr, .func => 8,
        .error_, .error_set, .error_lit => 16,
        .unknown, .never, .type_ => null,
    };
}

pub fn alignOfTypeName(type_name: []const u8) i32 {
    if (isOptionalTypeName(type_name)) return 8;
    const bare = unwrapTypeName(type_name);
    if (bare.len > 0 and bare[0] == '*') return 8;
    if (widths.fromName(bare)) |w| return w.alignment();
    if (std.mem.eql(u8, bare, "null") or std.mem.eql(u8, bare, "void"))
        return 1;
    // Fixed array `[N]T` has alignment of element type T.
    if (fixedArrayInfo(bare)) |fa| return alignOfTypeName(fa.elem);
    return 8;
}

/// Alignment of a named type when enum/struct defs are available.
pub fn alignOfNamedType(state: *state_mod.CompilerState, type_name: []const u8) i32 {
    // Optional values and pointers are single-word handles regardless of the
    // alignment of their payload/pointee.
    if (isOptionalTypeName(type_name)) return 8;
    const bare = unwrapTypeName(type_name);
    if (bare.len > 0 and bare[0] == '*') return 8;
    if (std.mem.startsWith(u8, bare, "@func(") or std.mem.startsWith(u8, bare, "@task(")) return 8;
    if (state.typedefDefByName(bare)) |td| return alignOfNamedType(state, td.underlying);
    if (state.hasEnumExact(bare)) return 8;
    if (from_ast.lookupStruct(state, bare)) |sd| return sd.alignment;
    if (state.structDefByName(bare)) |sd| return sd.alignment;
    if (fixedArrayInfo(bare)) |fa| return alignOfNamedType(state, fa.elem);
    return alignOfTypeName(type_name);
}

/// Static `@alignOf` for a resolved canonical type.
pub fn alignOfType(state: *state_mod.CompilerState, t: ir.Type) error{ OutOfMemory, CompileError }!i32 {
    return switch (t) {
        .u1, .i8, .u8 => 1,
        .i16, .u16 => 2,
        .i32, .u32, .f32 => 4,
        .i64, .u64, .f64, .isize, .usize, .fsize => 8,
        .int_lit, .untyped_int, .untyped_float => 8,
        .bool_lit => 1,
        .null, .void => 1,
        .defined => |d| try alignOfType(state, d.underlying.*),
        .struct_ => |id| blk: {
            const name = state.declName(id);
            if (state.hasEnumExact(name)) break :blk 8;
            if (from_ast.lookupStruct(state, name)) |sd| break :blk sd.alignment;
            break :blk 8;
        },
        .shape => blk: {
            const disp = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, t);
            try state.owned.append(state.allocator, disp);
            if (from_ast.lookupStruct(state, disp)) |sd| break :blk sd.alignment;
            break :blk 8;
        },
        .union_ => if (ir.optionalPayload(t)) |payload| try alignOfType(state, payload) else 8,
        .array => |arr| if (arr.length == null) 8 else try alignOfType(state, arr.elem.*),
        .enum_, .enum_lit, .str_lit, .c_str, .shared, .tuple, .ptr, .func, .error_, .error_set, .error_lit => 8,
        .unknown, .never, .type_ => 1,
    };
}

pub fn fieldKind(state: ?*state_mod.CompilerState, type_name: []const u8) FieldKind {
    if (isOptionalTypeName(type_name)) return .handle;
    const bare = unwrapTypeName(type_name);
    if (bare.len > 0 and bare[0] == '*') return .handle;
    if (std.mem.startsWith(u8, bare, "@func(") or std.mem.startsWith(u8, bare, "@task(")) return .handle;
    if (bare.len > 0 and bare[0] == '{') return .handle;
    if (isTupleName(bare)) return .handle;
    if (widths.fromName(bare)) |w| return fieldKindFromWidth(w);
    if (std.mem.eql(u8, bare, "ptr"))
        return .ptr;
    // Tag-only enums / enum literals are i64 on the wire.
    if (state) |st| {
        if (st.typedefDefByName(bare)) |td| return fieldKind(state, td.underlying);
        if (st.hasEnumExact(bare)) return .i64;
        if (std.mem.lastIndexOfScalar(u8, bare, '.')) |dot| {
            const ename = bare[0..dot];
            if (st.hasEnumExact(ename)) return .i64;
        }
    }
    // Literal type displays: `"a"`, `0`, `true`
    if (bare.len >= 2 and bare[0] == '"' and bare[bare.len - 1] == '"') return .handle;
    if (std.mem.eql(u8, bare, "true") or std.mem.eql(u8, bare, "false")) return .u1;
    if (bare.len > 0 and bare[0] >= '0' and bare[0] <= '9') return .i64;
    if (bare.len > 1 and bare[0] == '-' and bare[1] >= '0' and bare[1] <= '9') return .i64;
    return .handle;
}

pub fn fieldKindFromWidth(w: widths.Width) FieldKind {
    return switch (w.concrete()) {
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
        else => unreachable,
    };
}

pub fn widthFromFieldKind(kind: FieldKind) ?widths.Width {
    return switch (kind) {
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
        else => null,
    };
}

pub fn unwrapTypeName(type_name: []const u8) []const u8 {
    var s = std.mem.trim(u8, type_name, " \t");
    if (std.mem.startsWith(u8, s, "const ")) s = std.mem.trim(u8, s[6..], " \t");
    while (s.len > 0 and s[0] == '?') s = s[1..];
    if (std.mem.indexOf(u8, s, " | ")) |idx| {
        s = std.mem.trim(u8, s[0..idx], " ");
    }
    return s;
}

pub const LayoutResult = struct {
    size: i32,
    alignment: i32 = 1,
    offsets: std.StringHashMap(i32),
};

pub const FieldSpec = struct {
    name: []const u8,
    type_name: []const u8,
};

/// Backward-compatible wrapper for non-extern structs without compiler state.
pub fn layoutFields(
    allocator: std.mem.Allocator,
    fields: []const FieldSpec,
) !LayoutResult {
    return layoutFieldsWithState(null, allocator, fields);
}

/// Computes struct field offsets and total size according to the LLTS layout
/// contract:
/// 1. Fields are placed in strictly declared order (no reordering).
/// 2. Each field sits at its natural alignment (1 for u8, 4 for i32/u32, 8 for
///    i64/pointers/`string`).
/// 3. The aggregate's size is padded only to a multiple of its widest field's
///    alignment. There is no blanket 8-byte minimum, so `{ a: u8 }` is 1 byte
///    and `{ a: u8, b: u8 }` is 2.
///
/// `@extern @struct` reaches the same rule, which is the C ABI rule for the
/// supported field types, so foreign structs keep their C layout. See
/// `docs/memory-and-safety.md` for the written contract.
pub fn layoutFieldsWithState(
    state: ?*state_mod.CompilerState,
    allocator: std.mem.Allocator,
    fields: []const FieldSpec,
) !LayoutResult {
    var offsets = std.StringHashMap(i32).init(allocator);
    errdefer offsets.deinit();
    var offset: i32 = 0;
    var max_align: i32 = 1;
    for (fields) |f| {
        const al = if (state) |st| alignOfNamedType(st, f.type_name) else alignOfTypeName(f.type_name);
        const sz = if (state) |st| sizeOfNamedType(st, f.type_name) else sizeOfTypeName(f.type_name);
        if (sz == 0) {
            try offsets.put(f.name, offset);
            continue;
        }
        offset = alignUp(offset, al);
        try offsets.put(f.name, offset);
        offset += sz;
        if (al > max_align) max_align = al;
    }
    const struct_align = max_align;
    const size = if (offset == 0) 0 else alignUp(offset, struct_align);
    return .{ .size = size, .alignment = struct_align, .offsets = offsets };
}

/// Field storage kind straight from canonical IR: no display parsing.
pub fn fieldKindFromType(t: ir.Type) FieldKind {
    return switch (ir.peelDefined(t)) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize, .fsize => fieldKindFromWidth(ir.widthOf(ir.peelDefined(t)).?),
        .int_lit, .untyped_int => .i64,
        .untyped_float => .f64,
        .bool_lit => .u1,
        .enum_, .enum_lit => .i64,
        else => .handle,
    };
}

pub fn fieldKindForStruct(state: *state_mod.CompilerState, sd: state_mod.StructDef, field: []const u8) FieldKind {
    if (sd.field_irs.get(field)) |t| return fieldKindFromType(t);
    const ty = sd.types.get(field) orelse "i64";
    return fieldKind(state, ty);
}

pub const UnionLayout = struct {
    size: i32,
    alignment: i32,
    tag_offset: ?i32 = null,
    discrim_field: ?[]const u8 = null,
    enum_name: ?[]const u8 = null,
};

pub fn layoutUnion(state: *state_mod.CompilerState, union_t: ir.Type, display: []const u8) !UnionLayout {
    var flat = std.ArrayList(ir.Type).empty;
    defer flat.deinit(state.allocator);
    switch (union_t) {
        .union_ => |arms| {
            for (arms) |a| {
                switch (ir.peelDefined(a)) {
                    .union_ => |inner| try flat.appendSlice(state.allocator, inner),
                    else => try flat.append(state.allocator, a),
                }
            }
        },
        else => try flat.append(state.allocator, union_t),
    }

    var max_size: i32 = 0;
    var max_align: i32 = 1;
    for (flat.items) |arm| {
        const sz = (try sizeOfType(state, arm)) orelse 8;
        if (sz > max_size) max_size = sz;
        const al: i32 = 8;
        if (al > max_align) max_align = al;
    }

    var discrim_field: ?[]const u8 = null;
    var enum_name: ?[]const u8 = null;
    var tag_offset: ?i32 = null;

    if (from_ast.discrimVariantMap(state, state.allocator, display) catch null) |dinfo| {
        var info = dinfo;
        defer info.map.deinit();
        discrim_field = "kind";
        enum_name = info.enum_name;
        tag_offset = 0;
    }

    return .{
        .size = max_size,
        .alignment = max_align,
        .tag_offset = tag_offset,
        .discrim_field = discrim_field,
        .enum_name = enum_name,
    };
}
