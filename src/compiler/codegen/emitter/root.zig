//! Zig code emitter — translates analyzed LLTS AST into runtime-driving Zig source.
//!
//! Emission strategy:
//!   - Each LLTS @func → `fn lls_fn_*(ctx: *rt.Context, ...) anyerror!RetType`
//!   - Local variables and parameters → unboxed native Zig variables
//!   - Frame watermark RAII → `const mark = ctx.enterFunction(...); defer ctx.leaveFunction(mark);`
//!   - Top-level code → `lls_top_level(ctx)` initializing globals then running statements
//!   - Entry wrapper → `pub fn main()` wiring Context + the LLTS-owned trap sink
//!
//! Supported subset: functions, returns, locals, scalar arithmetic,
//! comparisons, string interpolation, `print`, structured `@if`, scalar
//! `@switch`, loops, aggregates (structs/arrays/slices/optionals/pointers),
//! error values and unions, struct methods (pointer and by-value `self`),
//! and `@import` modules (qualified calls, structs, and globals). Calls are
//! resolved during typecheck and recorded in `state.call_targets`; using a function
//! as a runtime value is rejected. Remaining gaps (native `__*` std backends) are
//! rejected with a compile-time diagnostic. The LLTS typechecker owns semantic
//! validation; the emitter only rejects shapes it cannot lower and never adds
//! its own runtime assertions.
const std = @import("std");
const ast_mod = @import("../../../ast/root.zig");
const state_mod = @import("../../state.zig");
const reachability = @import("../../reachability.zig");
const from_ast = @import("../../typecheck/from_ast.zig");
const ir = @import("../../typecheck/ir.zig");
const path_mod = @import("../../path.zig");
const const_eval_mod = @import("../../const_eval.zig");
const widths = @import("../../widths.zig");
const compile_errors = @import("../../../errors/compile.zig");
const resources = @import("../../../resources.zig");
const root_mod = @import("../root.zig");
const unit_mod = @import("unit.zig");
const stmt_mod = @import("stmt.zig");
const expr_mod = @import("expr.zig");
const sys = @import("../../../io/sys.zig");

const CompilerState = state_mod.CompilerState;

pub const ValKind = enum {
    int,
    float,
    bool,
    string,
    void,
    never,
    other,
    struct_,
    union_,
    array,
    slice,
    optional,
    pointer,
    null_value,
    error_value,
    func,
};

pub const ValType = struct {
    display: []const u8,
    clean: []const u8,
    kind: ValKind,
    zig: []const u8,
    width: ?widths.Width = null,
    may_error: bool = false,
    elem: ?*ValType = null,
    array_len: ?usize = null,
    payload: ?*ValType = null,
    success: ?*ValType = null,
    /// Read-only view (`const []T` / `const [N]T`): writes through it are rejected.
    is_const: bool = false,

    pub fn isI64(self: ValType) bool {
        return self.kind == .int and self.width != null and
            (self.width.? == .i64 or self.width.? == .isize);
    }

    pub fn isU64(self: ValType) bool {
        return self.kind == .int and self.width != null and
            (self.width.? == .u64 or self.width.? == .usize);
    }

    pub fn isByteSequence(self: ValType) bool {
        if (self.kind == .string) return true;
        if ((self.kind == .slice or self.kind == .array) and self.elem != null and std.mem.eql(u8, self.elem.?.zig, "u8")) return true;
        return false;
    }
};

pub const StructField = struct {
    name: []const u8,
    zig_name: []const u8,
    display: []const u8,
    vt: ValType,
    offset: i32,
    is_readonly: bool = false,
    default_zig: []const u8 = "",
};

pub const StructType = struct {
    key: []const u8,
    name: []const u8 = "",
    zig_name: []const u8,
    size: usize,
    fields: []StructField = &.{},
    field_index: std.StringHashMap(usize),
    is_tuple: bool = false,
    /// When true, emitted as `extern struct { ... }` matching C ABI.
    is_extern: bool = false,
    /// ABI string when is_extern is true (e.g. "c", "sysv", "win64").
    abi: ?[]const u8 = null,
};

pub const MemberTarget = union(enum) {
    /// A declared field of a struct/shape value.
    field: struct {
        info: *StructType,
        index: usize,
    },
    /// A member every value of a builtin type has (`string`/slice/array `.len`).
    builtin: struct {
        zig_name: []const u8,
        vt: ValType,
        /// The language type differs from Zig's native member type, so the
        /// access needs an explicit narrowing cast (`usize` -> `i64`).
        needs_int_cast: bool = false,
    },

    pub fn valueType(self: MemberTarget) ValType {
        return switch (self) {
            .field => |f| f.info.fields[f.index].vt,
            .builtin => |b| b.vt,
        };
    }

    pub fn zigName(self: MemberTarget) []const u8 {
        return switch (self) {
            .field => |f| f.info.fields[f.index].zig_name,
            .builtin => |b| b.zig_name,
        };
    }
};

pub const DeferEntry = struct {
    body: *ast_mod.Node,
    is_errdefer: bool,
};

pub const Binding = struct {
    /// Original LLTS spelling (for diagnostics).
    name: []const u8,
    /// Emitted Zig identifier.
    zig_name: []const u8,
    display: []const u8,
    /// Compiler-recorded type for this binding; null for devirtualized
    /// function/module values and synthesized captures.
    ir_type: ?ir.Type = null,
    assigned: bool = false,
    reassigned: bool = false,
    read: bool = false,
    is_param: bool = false,
    is_zig_var: bool = false,
    /// Statically known function value (devirtualized — no Zig variable).
    fn_key: ?[]const u8 = null,
    /// Module namespace value — no runtime representation.
    module_path: ?[]const u8 = null,
    /// This parameter is always handed the same closure (a generic instance
    /// specialised on a closure argument); its calls go straight to the
    /// closure's trampoline instead of through the fat pointer.
    closure_id: ?u32 = null,
    vt: ?ValType = null,
    /// For a loop-carried slice binding (`keep = b`), the Zig name of the
    /// `?rt.Owned` slot that holds the binding's current allocation. Assignments
    /// clone into that slot and free the previous value, so memory tracks the
    /// live set instead of the iteration count.
    owned_slot: ?[]const u8 = null,
};

pub const Global = struct {
    name: []const u8,
    zig_name: []const u8,
    display: []const u8,
    /// Compiler-recorded type of the binding; null for function/module values.
    ir_type: ?ir.Type = null,
    node: *ast_mod.Node,
    /// Statically known function value (`$f = add;` / `$p = mod.fn;`).
    fn_key: ?[]const u8 = null,
    /// Module namespace value (`$m = std.fmt;`) — no runtime representation.
    module_path: ?[]const u8 = null,
    is_static_const: bool = false,
    const_text: ?[]const u8 = null,
};

pub const ParamInfo = struct {
    name: []const u8,
    arg_name: []const u8,
    display: []const u8,
    ir_type: ?ir.Type = null,
    zig: []const u8,
    kind: ValKind,
};

pub const UnionVariant = struct {
    name: []const u8,
    zig_name: []const u8,
    vt: ValType,
    arm_ir: ir.Type,
};

pub const UnionType = struct {
    key: []const u8,
    zig_name: []const u8,
    size: i32,
    discrim_field: ?[]const u8 = null,
    enum_name: ?[]const u8 = null,
    variants: []UnionVariant,
};

pub const BreakTarget = struct {
    /// LLTS label, if the value expression was labeled.
    label: ?[]const u8,
    /// Unique Zig label for the emitted block.
    zig_label: []const u8,
    value_type: ValType,
    scope_depth: usize = 0,
};

pub const LoopTarget = struct {
    /// LLTS loop label, if any.
    label: ?[]const u8,
    /// Unique Zig label, emitted only when a labeled break/continue uses it.
    zig_label: ?[]const u8,
    scope_depth: usize = 0,
};

/// A labeled `@switch` lowered to a generated wrapper loop so that
/// `continue :label value` can re-run dispatch with a new scrutinee.
pub const SwitchContinueTarget = struct {
    /// LLTS label of the labeled `@switch`.
    label: []const u8,
    /// Generated Zig label on the wrapper loop.
    zig_label: []const u8,
    /// Generated Zig variable holding the current scrutinee.
    scrut_name: []const u8,
    scrut_type: ValType,
    scope_depth: usize = 0,
};

pub const TraceSite = struct {
    func_name: []const u8,
    file: []const u8,
    line: u32,
    column: u32,
};

pub const Emitter = struct {
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: root_mod.EmitOptions,
    arena: std.heap.ArenaAllocator,
    doc: *ast_mod.Document,
    state: *CompilerState,

    reach: ?*const reachability.Result = null,
    runtime_path: []const u8 = "",
    globals: std.StringHashMap(*Global),
    struct_types: std.ArrayList(*StructType) = .empty,
    struct_by_key: std.StringHashMap(*StructType),
    union_types: std.ArrayList(*UnionType) = .empty,
    union_by_key: std.StringHashMap(*UnionType),
    scopes: std.ArrayList(std.StringHashMap(*Binding)) = .empty,
    defer_scopes: std.ArrayList(std.ArrayList(DeferEntry)) = .empty,
    /// Frame index of the defer body being emitted, if any. Error cleanup
    /// inside a defer must not re-emit that defer (or the outer sequence it
    /// belongs to); it only runs defers registered in scopes nested inside the
    /// body. Without this a `defer cleanup()?` recurses until the stack
    /// overflows and expands the cleanup combinatorially.
    defer_cleanup_floor: ?usize = null,
    /// Label of the labeled block that wraps the defer body currently being
    /// emitted. Error propagation inside that body breaks here so the rest of
    /// the LIFO cleanup chain still runs; a direct `return` would skip it.
    defer_body_label: ?[]const u8 = null,
    infos: std.AutoHashMap(*ast_mod.Node, *Binding),
    params: std.ArrayList(ParamInfo) = .empty,
    break_targets: std.ArrayList(BreakTarget) = .empty,
    loop_targets: std.ArrayList(LoopTarget) = .empty,
    switch_targets: std.ArrayList(SwitchContinueTarget) = .empty,
    trace_sites: std.ArrayList(TraceSite) = .empty,
    trampolines_needed: std.StringHashMap(void),
    c_callbacks_needed: std.StringHashMap(void),
    /// One global slot + C-ABI trampoline per (C signature, argument index), so
    /// a closure value can be handed to a C function that calls it back while
    /// the extern call is running.
    c_callback_slots: std.ArrayList(CCallbackSlot) = .empty,
    /// Slot assignments discovered while emitting an extern call's arguments;
    /// the call site drains this into a block around the call.
    c_callback_pending: std.ArrayList(CCallbackPending) = .empty,
    callback_mode: CallbackMode = .sync,
    current_trace_func: ?[]const u8 = null,
    current_trace_file: []const u8 = "",
    cur_ret: ValType = undefined,
    counter: usize = 0,
    indent: usize = 1,

    pub const Resolved = struct {
        zig_name: []const u8,
        display: []const u8,
        ir_type: ?ir.Type = null,
        is_zig_var: bool = false,
        /// Non-null when this name is an owned loop-carried slice (see
        /// `Binding.owned_slot`).
        owned_slot: ?[]const u8 = null,
    };

    /// How a closure handed to C as a callback is stored for invocation:
    /// `.sync` — plain slot valid only during the call (cleared after);
    /// `.queue` — one-shot FIFO queue (the `@spawn` builtin: each pool
    /// enqueue runs the trampoline exactly once, consuming one env);
    /// `.persistent` — latest-registration slot read on every invocation
    /// (general escaping `@task` callbacks, e.g. signal handlers).
    pub const CallbackMode = enum { sync, queue, persistent };

    /// A C callback slot: `slot_zig` is the closure type stored in the slot
    /// (`?T` always, so a null slot means "cleared").
    pub const CCallbackSlot = struct {
        slot: []const u8,
        tramp: []const u8,
        slot_zig: []const u8,
        ret_zig: []const u8,
        ret: ValType,
        params: std.ArrayList([]const u8) = .empty,
        mode: CallbackMode = .sync,
    };

    pub const CCallbackPending = struct {
        slot: []const u8,
        value: []const u8,
        mode: CallbackMode = .sync,
    };

    /// Lower a compiler-recorded type. Without a record (or when the recorded
    /// shape has no runtime projection) the result is the unsupported `other`
    /// kind carrying the recorded display; no display string is re-parsed.
    pub fn valTypeFor(
        self: *Emitter,
        node: *ast_mod.Node,
        t: ?ir.Type,
        display: []const u8,
    ) anyerror!ValType {
        if (t) |ty| {
            if (try self.valTypeFromIR(node, ty)) |vt| return vt;
        }
        return .{ .display = display, .clean = display, .kind = .other, .zig = "void" };
    }

    /// Lower a compiler-recorded type that the run must be able to represent.
    pub fn valTypeOfIR(self: *Emitter, node: *ast_mod.Node, t: ir.Type) anyerror!ValType {
        if (try self.valTypeFromIR(node, t)) |vt| return vt;
        const d = try ir.displayTypeQualifiedAlloc(self.arena.allocator(), &self.state.decls, t);
        return self.failAt(node, "native backend does not support type '{s}'", .{d});
    }

    /// Compiler-recorded type of a declaration binding: its annotation when
    /// present (authoritative), else the recorded initializer type.
    pub fn declaredIRType(self: *Emitter, d: *const ast_mod.Declaration) ?ir.Type {
        if (d.type_annotation) |ann| {
            return from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
        }
        return self.state.type_ir_of_results.get(d.value);
    }

    fn enumKind(self: *Emitter, clean: []const u8) !?bool {
        if (self.state.enumDefByName(clean)) |ed| return ed.isString();
        if (std.mem.lastIndexOfScalar(u8, clean, '.')) |dot| {
            if (self.state.enumDefByName(clean[0..dot])) |ed| return ed.isString();
        }
        return null;
    }

    pub fn ensureStructType(self: *Emitter, node: *ast_mod.Node, display: []const u8) anyerror!*StructType {
        const clean = std.mem.trim(u8, display, " \t");
        const def = from_ast.lookupStruct(self.state, clean) orelse {
            return self.failAt(node, "native backend cannot resolve struct type '{s}'", .{clean});
        };
        if (self.struct_by_key.get(def.name)) |info| return info;

        const a = self.arena.allocator();
        const info = try a.create(StructType);
        const is_tuple = clean.len > 0 and clean[0] == '[' and std.mem.indexOfScalar(u8, clean, ',') != null;
        const base_name = if (std.mem.lastIndexOf(u8, def.name, "::")) |idx|
            def.name[idx + 2 ..]
        else if (std.mem.lastIndexOfScalar(u8, def.name, '.')) |idx|
            def.name[idx + 1 ..]
        else
            def.name;
        const struct_name = if (base_name.len > 0 and (base_name[0] == '{' or base_name[0] == '['))
            ""
        else
            base_name;
        info.* = .{
            .key = def.name,
            .name = struct_name,
            .zig_name = try std.fmt.allocPrint(a, "lls_t_{s}", .{try self.mangle(def.name)}),
            .size = @intCast(def.size),
            .field_index = std.StringHashMap(usize).init(a),
            .is_tuple = is_tuple,
            .is_extern = def.is_extern,
            .abi = def.abi,
        };
        try self.struct_by_key.put(def.name, info);
        try self.struct_types.append(a, info);

        const Seed = struct {
            name: []const u8,
            display: []const u8,
            offset: i32,
        };
        var seeds: std.ArrayList(Seed) = .empty;
        // Prefer declared field order when recorded to ensure strict C ABI struct layout
        if (def.field_names.len > 0) {
            for (def.field_names) |field_name| {
                const display_ty = def.types.get(field_name) orelse "i64";
                const offset = def.offsets.get(field_name) orelse 0;
                try seeds.append(a, .{
                    .name = field_name,
                    .display = display_ty,
                    .offset = offset,
                });
            }
        } else {
            var it = def.types.iterator();
            while (it.next()) |entry| {
                const field_name = entry.key_ptr.*;
                const offset = def.offsets.get(field_name) orelse 0;
                try seeds.append(a, .{
                    .name = field_name,
                    .display = entry.value_ptr.*,
                    .offset = offset,
                });
            }
            std.mem.sort(Seed, seeds.items, {}, struct {
                fn lessThan(_: void, lhs: Seed, rhs: Seed) bool {
                    if (lhs.offset != rhs.offset) return lhs.offset < rhs.offset;
                    return std.mem.lessThan(u8, lhs.name, rhs.name);
                }
            }.lessThan);
        }

        const fields = try a.alloc(StructField, seeds.items.len);
        for (seeds.items, 0..) |seed, i| {
            var vt = try self.valTypeFor(node, def.field_irs.get(seed.name), seed.display);
            if (def.is_extern) {
                if (def.field_irs.get(seed.name)) |fir| {
                    if (fir == .func) {
                        vt = try self.cFuncValTypeFromIR(node, fir, false);
                    } else if (ir.optionalPayload(fir)) |payload| {
                        if (payload == .func) {
                            vt = try self.cFuncValTypeFromIR(node, payload, true);
                        }
                    }
                }
            }
            if (vt.kind == .other or vt.kind == .void) {
                return self.failAt(node, "native backend cannot store field '{s}.{s}' of type '{s}'", .{
                    clean, seed.name, seed.display,
                });
            }
            const meta = def.field_metadata.get(seed.name);
            var default_zig: []const u8 = "";
            if (meta) |fm| {
                if (fm.default) |def_node| {
                    if (const_eval_mod.evalExpr(self.state, null, def_node) catch null) |cval| {
                        if (unit_mod.constValueZig(self, def_node, vt, cval) catch null) |z| {
                            default_zig = z;
                        }
                    }
                }
            }
            fields[i] = .{
                .name = seed.name,
                .zig_name = try std.fmt.allocPrint(a, "f{d}", .{i}),
                .display = seed.display,
                .vt = vt,
                .offset = seed.offset,
                .is_readonly = if (meta) |fm| fm.is_readonly else false,
                .default_zig = default_zig,
            };
            try info.field_index.put(seed.name, i);
        }
        info.fields = fields;
        return info;
    }

    /// Struct layout behind a lowered type (`T`, `*T`, `?T`, `T | error`): peels
    /// the handles the projection already produced instead of parsing them.
    pub fn structInfoForValType(self: *Emitter, node: *ast_mod.Node, t_in: ValType) anyerror!?*StructType {
        var vt = t_in;
        while (true) {
            switch (vt.kind) {
                .struct_ => break,
                .pointer, .optional => vt = (vt.payload orelse return null).*,
                else => return null,
            }
        }
        if (from_ast.lookupStruct(self.state, vt.display) == null) return null;
        return try self.ensureStructType(node, vt.display);
    }

    pub fn emitStructTypeDecls(self: *Emitter) !void {
        var i: usize = 0;
        while (i < self.struct_types.items.len) : (i += 1) {
            const info = self.struct_types.items[i];
            if (info.is_extern) {
                try self.writer.print("const {s} = extern struct {{\n", .{info.zig_name});
            } else {
                try self.writer.print("const {s} = struct {{\n", .{info.zig_name});
            }
            for (info.fields) |field| {
                try self.writer.print("    {s}: {s},\n", .{ field.zig_name, field.vt.zig });
            }
            if (info.is_tuple) {
                try self.writer.writeAll("    pub const is_tuple = true;\n");
            }
            try self.writer.print("    pub const lls_struct_name = \"{s}\";\n", .{info.name});
            try self.writer.writeAll("    pub const lls_field_names = [_][]const u8{\n");
            for (info.fields) |field| {
                try self.writer.print("        \"{s}\",\n", .{field.name});
            }
            try self.writer.writeAll("    };\n");
            try self.writer.writeAll("};\n\n");
        }
    }

    pub fn ensureUnionType(self: *Emitter, node: *ast_mod.Node, display: []const u8) anyerror!*UnionType {
        const clean = std.mem.trim(u8, display, " \t");
        const udef = from_ast.lookupUnion(self.state, clean) orelse {
            return self.failAt(node, "native backend cannot resolve union type '{s}'", .{clean});
        };
        if (self.union_by_key.get(udef.name)) |info| return info;

        const a = self.arena.allocator();
        const info = try a.create(UnionType);
        info.* = .{
            .key = udef.name,
            .zig_name = try std.fmt.allocPrint(a, "lls_u_{s}", .{try self.mangle(udef.name)}),
            .size = udef.size,
            .discrim_field = udef.discrim_field,
            .enum_name = udef.enum_name,
            .variants = &.{},
        };
        try self.union_by_key.put(udef.name, info);
        try self.union_types.append(a, info);

        var variants = std.ArrayList(UnionVariant).empty;
        for (udef.arm_names, udef.arm_irs, 0..) |arm_name, arm_ir, i| {
            const vt = try self.valTypeFor(node, arm_ir, arm_name);
            const vname = cleanVariantName(a, arm_name, i);
            try variants.append(a, .{
                .name = arm_name,
                .zig_name = vname,
                .vt = vt,
                .arm_ir = arm_ir,
            });
        }
        info.variants = try variants.toOwnedSlice(a);
        return info;
    }

    fn cleanVariantName(a: std.mem.Allocator, name: []const u8, idx: usize) []const u8 {
        var valid = true;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') {
                valid = false;
                break;
            }
        }
        if (valid and name.len > 0 and !std.ascii.isDigit(name[0])) return name;
        return std.fmt.allocPrint(a, "v{d}", .{idx}) catch "v";
    }

    pub fn emitUnionTypeDecls(self: *Emitter) !void {
        var i: usize = 0;
        while (i < self.union_types.items.len) : (i += 1) {
            const info = self.union_types.items[i];
            try self.writer.print("const {s} = union(enum) {{\n", .{info.zig_name});
            for (info.variants) |v| {
                try self.writer.print("    {s}: {s},\n", .{ v.zig_name, v.vt.zig });
            }
            if (info.discrim_field) |df| {
                try self.writer.print("\n    pub fn get_{s}(self: @This()) i64 {{\n", .{df});
                try self.writer.writeAll("        return switch (self) {\n");
                for (info.variants) |v| {
                    try self.writer.print("            .{s} => |val| val.f0,\n", .{v.zig_name});
                }
                try self.writer.writeAll("        };\n    }\n");
            }
            try self.writer.writeAll("};\n\n");
        }
    }

    pub fn deinit(self: *Emitter) void {
        self.globals.deinit();
        self.struct_by_key.deinit();
        self.union_by_key.deinit();
        self.infos.deinit();
        self.trampolines_needed.deinit();
        self.c_callbacks_needed.deinit();
        self.arena.deinit();
    }

    pub fn displayForDeclValue(self: *Emitter, d: *const ast_mod.Declaration) ![]const u8 {
        if (d.type_annotation) |ann| {
            if (try from_ast.typeAstToDisplay(ann, self.state)) |disp| return disp;
        }
        if (self.state.type_of_results.get(d.value)) |disp| return disp;
        if (from_ast.resolveType(self.state, d.value)) |disp| return disp;
        return self.failAt(d.value, "native backend cannot infer the type of '{s}'; add an annotation", .{d.name});
    }

    /// True when a node is a call to the compile-time `@typeOf` intrinsic.
    pub fn isTypeOfCall(node: *ast_mod.Node) bool {
        return node.* == .call and node.call.callee.* == .primary and
            std.mem.eql(u8, node.call.callee.primary.name, "@typeOf");
    }

    /// True when a node is a call to the compile-time `@sizeOf` intrinsic.
    pub fn isSizeOfCall(node: *ast_mod.Node) bool {
        return node.* == .call and node.call.callee.* == .primary and
            std.mem.eql(u8, node.call.callee.primary.name, "@sizeOf");
    }

    /// Typecheck's recorded identity for an expression node. `type_of_results`
    /// is a derived cache of this IR, so codegen lowers the IR rather than a
    /// re-derived display string.
    pub fn recordedType(self: *Emitter, node: *ast_mod.Node) ?ir.Type {
        const t = self.state.type_ir_of_results.get(node) orelse return null;
        if (t == .unknown) return null;
        return t;
    }

    /// Flatten a union's arms through aliases and nested unions so `int | AppError`
    /// (where `AppError = IoError | HttpError`) classifies as one success plus
    /// error arms instead of two opaque success arms.
    fn appendUnionArms(a: std.mem.Allocator, out: *std.ArrayList(ir.Type), arms: []const ir.Type) !void {
        for (arms) |arm| {
            switch (ir.peelDefined(arm)) {
                .union_ => |inner| try appendUnionArms(a, out, inner),
                .never => {},
                else => try out.append(a, arm),
            }
        }
    }

    /// Project a recorded compiler type onto the emitter's `ValType`.
    /// Returns null for shapes the run has no representation for (tuples,
    /// function values, singletons, plain non-error unions); callers report
    /// them as unsupported instead of re-parsing a display string.
    pub fn valTypeFromIR(self: *Emitter, node: *ast_mod.Node, t_in: ir.Type) anyerror!?ValType {
        const a = self.arena.allocator();
        const display = try ir.displayTypeQualifiedAlloc(a, &self.state.decls, t_in);
        const t = ir.peelDefined(t_in);
        var vt: ValType = .{ .display = display, .clean = display, .kind = .other, .zig = "void" };

        if (ir.widthOf(t)) |w| {
            vt.width = w;
            if (w.isFloat()) {
                vt.kind = .float;
                vt.zig = switch (w.concrete()) {
                    .f32 => "f32",
                    else => "f64",
                };
            } else {
                vt.kind = if (w == .u1) .bool else .int;
                vt.zig = switch (w.concrete()) {
                    .i8 => "i8",
                    .i16 => "i16",
                    .i32 => "i32",
                    .i64 => "i64",
                    .u1 => "u1",
                    .u8 => "u8",
                    .u16 => "u16",
                    .u32 => "u32",
                    .u64 => "u64",
                    else => "i64",
                };
            }
            return vt;
        }

        switch (t) {
            .c_str => {
                const payload_vt = try a.create(ValType);
                payload_vt.* = (try self.valTypeFromIR(node, try ir.namedType(&self.state.decls, "u8"))) orelse {
                    return self.failAt(node, "native backend cannot represent the c_str payload type", .{});
                };
                vt.kind = .pointer;
                vt.clean = "c_str";
                vt.payload = payload_vt;
                vt.zig = "[*:0]const u8";
                return vt;
            },
            .null => {
                vt.kind = .null_value;
                vt.zig = "@TypeOf(null)";
            },
            .void => {
                vt.kind = .void;
                vt.zig = "void";
            },
            .never => {
                vt.kind = .never;
                vt.zig = "noreturn";
            },
            .func => |f| {
                vt.kind = .func;
                const ret_vt = (try self.valTypeFromIR(node, f.ret.*)) orelse return null;
                var param_zigs: std.ArrayList([]const u8) = .empty;
                try param_zigs.append(a, "*rt.Context");
                try param_zigs.append(a, "?*anyopaque");
                for (f.params) |p| {
                    const p_vt = (try self.valTypeFromIR(node, p)) orelse return null;
                    try param_zigs.append(a, p_vt.zig);
                }
                const params_joined = try std.mem.join(a, ", ", param_zigs.items);
                vt.zig = try std.fmt.allocPrint(a, "rt.Closure(*const fn({s}) anyerror!{s})", .{
                    params_joined,
                    ret_vt.zig,
                });
                return vt;
            },
            .error_, .error_set, .error_lit => {
                vt.kind = .error_value;
                vt.clean = "error";
                vt.zig = "rt.err.Error";
                vt.may_error = true;
            },
            .array => |arr| {
                const elem = (try self.valTypeFromIR(node, arr.elem.*)) orelse return null;
                const elem_p = try a.create(ValType);
                elem_p.* = elem;
                vt.elem = elem_p;
                vt.array_len = arr.length;
                vt.is_const = arr.is_const;
                if (arr.is_const and arr.length == null and std.mem.eql(u8, elem.zig, "u8")) {
                    vt.kind = .string;
                    vt.zig = "[]const u8";
                    return vt;
                }
                if (arr.length) |len| {
                    vt.kind = .array;
                    vt.zig = try std.fmt.allocPrint(a, "[{d}]{s}", .{ len, elem.zig });
                } else {
                    vt.kind = .slice;
                    vt.zig = if (arr.is_const)
                        try std.fmt.allocPrint(a, "[]const {s}", .{elem.zig})
                    else
                        try std.fmt.allocPrint(a, "[]{s}", .{elem.zig});
                }
            },
            .ptr => |p| {
                const payload = (try self.valTypeFromIR(node, p.*)) orelse return null;
                const payload_p = try a.create(ValType);
                payload_p.* = payload;
                vt.kind = .pointer;
                vt.payload = payload_p;
                vt.zig = try std.fmt.allocPrint(a, "*{s}", .{payload.zig});
            },
            .shared => {
                // Runtime-owned opaque handle: one pointer word at the FFI
                // boundary (`*u8`), like a raw handle field.
                const payload = (try self.valTypeFromIR(node, ir.TU8)) orelse return null;
                const payload_p = try a.create(ValType);
                payload_p.* = payload;
                vt.kind = .pointer;
                vt.payload = payload_p;
                vt.zig = "*u8";
            },
            .shape, .tuple => {
                // Keep the declared identity (`@type Point = { … };` is emitted
                // as `Point`, not as a second layout for the shape spelling).
                const info = try self.ensureStructType(node, display);
                vt.kind = .struct_;
                vt.clean = display;
                vt.zig = info.zig_name;
            },
            .struct_ => |id| {
                const name = self.state.declName(id);
                if (std.mem.startsWith(u8, name, "module:")) return null;
                const info = try self.ensureStructType(node, name);
                vt.kind = .struct_;
                vt.zig = info.zig_name;
            },
            .enum_, .enum_lit => {
                const is_string = (try self.enumKind(display)) orelse return null;
                if (is_string) {
                    vt.kind = .string;
                    vt.zig = "[]const u8";
                } else {
                    vt.kind = .int;
                    vt.width = .i64;
                    vt.zig = "i64";
                }
            },
            .str_lit => {
                vt.kind = .string;
                vt.zig = "[]const u8";
                vt.is_const = true;
            },
            .int_lit, .untyped_int => {
                vt.kind = .int;
                vt.width = .i64;
                vt.zig = "i64";
            },
            .untyped_float => {
                vt.kind = .float;
                vt.width = .f64;
                vt.zig = "f64";
            },
            .bool_lit => {
                vt.kind = .bool;
                vt.width = .u1;
                vt.zig = "bool";
            },
            .union_ => |arms| {
                var has_error = false;
                var has_null = false;
                var success: ?ir.Type = null;
                var extra_success = false;
                var flat: std.ArrayList(ir.Type) = .empty;
                defer flat.deinit(a);
                try appendUnionArms(a, &flat, arms);
                for (flat.items) |arm| switch (ir.peelDefined(arm)) {
                    .error_, .error_set, .error_lit => has_error = true,
                    .null => has_null = true,
                    else => {
                        if (success == null) success = arm else extra_success = true;
                    },
                };
                if (!extra_success and success != null) {
                    // Gradual `unknown | error`: no success value is known yet, so
                    // at runtime the value is a bare error.
                    if (has_error and ir.isUnknown(success.?)) {
                        vt.kind = .error_value;
                        vt.clean = "error";
                        vt.zig = "rt.err.Error";
                        vt.may_error = true;
                        return vt;
                    }
                    const raw_inner = (try self.valTypeFromIR(node, success.?)) orelse return null;
                    const inner: ValType = if (has_null and has_error) blk: {
                        const raw_p = try a.create(ValType);
                        raw_p.* = raw_inner;
                        break :blk .{
                            .display = try std.fmt.allocPrint(a, "?{s}", .{raw_inner.display}),
                            .clean = raw_inner.clean,
                            .kind = .optional,
                            .payload = raw_p,
                            .zig = try std.fmt.allocPrint(a, "?{s}", .{raw_inner.zig}),
                        };
                    } else raw_inner;
                    const inner_p = try a.create(ValType);
                    inner_p.* = inner;
                    if (has_error) {
                        vt = inner;
                        vt.display = display;
                        vt.clean = try ir.displayTypeQualifiedAlloc(a, &self.state.decls, success.?);
                        vt.may_error = true;
                        vt.success = inner_p;
                        vt.zig = try std.fmt.allocPrint(a, "rt.err.Result({s})", .{inner.zig});
                    } else {
                        vt.kind = .optional;
                        vt.payload = inner_p;
                        vt.zig = try std.fmt.allocPrint(a, "?{s}", .{inner.zig});
                    }
                    return vt;
                }
                if (success == null and has_error and !has_null) {
                    vt.kind = .error_value;
                    vt.clean = "error";
                    vt.zig = "rt.err.Error";
                    vt.may_error = true;
                    return vt;
                }
                if (success == null and has_error and has_null) {
                    const payload = try a.create(ValType);
                    payload.* = .{
                        .kind = .error_value,
                        .clean = "error",
                        .zig = "rt.err.Error",
                        .display = "error",
                    };
                    vt.kind = .optional;
                    vt.payload = payload;
                    vt.zig = "?rt.err.Error";
                    vt.display = display;
                    return vt;
                }
                const uinfo = try self.ensureUnionType(node, display);
                vt.kind = .union_;
                vt.clean = display;
                vt.zig = uinfo.zig_name;
                if (has_error) vt.may_error = true;
            },
            else => return null,
        }
        return vt;
    }

    pub fn emit(self: *Emitter) !void {
        if (self.state.reachability == null) {
            self.state.reachability = try reachability.compute(self.state, self.doc);
        }
        self.reach = &self.state.reachability.?;
        self.runtime_path = sys.realPathAlloc(self.arena.allocator(), self.options.runtime_path) catch blk: {
            const found = resources.resolveRuntimePath(self.arena.allocator()) catch {
                return self.failNoLoc("runtime path '{s}' not found (pass --runtime-path or set LLTS_HOME)", .{self.options.runtime_path});
            };
            break :blk found;
        };

        try unit_mod.collectGlobals(self);

        // `@import("rt")` is a module name, not a file path. An absolute
        // `@import` is rejected once the generated file and the runtime are
        // not in the same Zig module root. `llts run` / `llts build` pass
        // this path as `-Mrt`.
        try self.writer.writeAll("// Generated by `llts emit-zig` — do not edit.\n");
        try self.writer.print("// Runtime module \"rt\": {s}\n", .{self.runtime_path});
        try self.writer.writeAll("const std = @import(\"std\");\n");
        try self.writer.writeAll("const rt = @import(\"rt\");\n\n");

        try unit_mod.emitGlobalDecls(self);
        try unit_mod.emitExternDecls(self);
        try unit_mod.emitClosures(self);
        try unit_mod.emitFunctions(self);
        try unit_mod.emitTopLevel(self);
        try unit_mod.emitTrampolines(self);
        try unit_mod.emitCCallbackThunks(self);
        try self.emitTraceSiteTable();
        try unit_mod.emitEntry(self);
        try self.emitStructTypeDecls();
        try self.emitUnionTypeDecls();
    }

    pub fn addTraceSite(self: *Emitter, func_name: []const u8, file: []const u8, line: u32, column: u32) !u32 {
        if (self.trace_sites.items.len > std.math.maxInt(u32)) {
            return self.failNoLoc("native trace site table exceeds {d} entries", .{std.math.maxInt(u32)});
        }
        const id: u32 = @intCast(self.trace_sites.items.len);
        try self.trace_sites.append(self.arena.allocator(), .{
            .func_name = func_name,
            .file = file,
            .line = line,
            .column = column,
        });
        return id;
    }

    pub fn emitTraceSiteTable(self: *Emitter) !void {
        try self.writer.writeAll("const lls_trace_sites = [_]rt.trace.Site{\n");
        for (self.trace_sites.items) |site| {
            try self.writer.print("    .{{ .func_name = {s}, .file = {s}, .line = {d}, .column = {d} }},\n", .{
                try self.zigString(site.func_name),
                try self.zigString(site.file),
                site.line,
                site.column,
            });
        }
        try self.writer.writeAll("};\n\n");
    }

    pub fn failAt(self: *Emitter, node: *ast_mod.Node, comptime fmt: []const u8, args: anytype) error{CompileError} {
        const loc = node.loc();
        if (loc.path.len > 0) self.state.diag_path = loc.path;
        if (loc.line > 0) self.state.diag_line = loc.line;
        if (loc.column > 0) self.state.diag_column = loc.column;
        return compile_errors.compileFailFmt(self.state, fmt, args);
    }

    pub fn failNoLoc(self: *Emitter, comptime fmt: []const u8, args: anytype) error{CompileError} {
        self.state.diag_path = self.doc.path;
        self.state.diag_line = 1;
        self.state.diag_column = 1;
        return compile_errors.compileFailFmt(self.state, fmt, args);
    }

    pub const ReceiverMode = enum { none, pointer, value };

    pub const MethodTarget = struct {
        key: []const u8,
        mode: ReceiverMode,
        receiver_is_pointer: bool,
    };

    /// Resolve `object.method` to its `Type::method` definition when the object
    /// is a struct (or `*struct`) and `method` is not a field.
    pub fn methodTarget(self: *Emitter, member: *ast_mod.Node) anyerror!?MethodTarget {
        if (member.* != .member) return null;
        const target = self.state.call_targets.get(member) orelse return null;
        if (target.receiver_mode == .none) return null;
        const recv_t = try self.valueType(member.member.object);
        return .{
            .key = target.key,
            .mode = switch (target.receiver_mode) {
                .none => .none,
                .pointer => .pointer,
                .value => .value,
            },
            .receiver_is_pointer = recv_t.kind == .pointer,
        };
    }

    /// The call's arguments that exist at runtime. A generic call's type
    /// arguments are compile-time only, so they are not passed — regardless of
    /// whether they lead the list or sit between value args.
    pub fn runtimeArgs(self: *Emitter, node: *ast_mod.Node, c: *const ast_mod.Call) []*ast_mod.Node {
        if (self.state.generic_calls.get(node)) |gc| return gc.value_args;
        return c.args;
    }

    pub fn lookupBindingOptional(self: *Emitter, name: []const u8) ?*Binding {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |b| return b;
        }
        return null;
    }

    /// True when `name` resolves to a real value binding in the current
    /// scope chain (parameter, local, closure capture, or module-level
    /// value) that holds a closure at runtime, in which case name-table
    /// resolutions (`hasFuncExact`, `fn_aliases`) must not override it:
    /// those tables are keyed by bare name across the whole program, so an
    /// unrelated same-named alias in another function would hijack the
    /// reference. Devirtualized alias bindings (`fn_key != null`, e.g.
    /// `$f = add;`) are not shadows — they resolve through `localFnKey`.
    pub fn bindingShadowsName(self: *Emitter, name: []const u8) bool {
        if (self.lookupBindingOptional(name)) |b| return b.fn_key == null;
        if (self.globals.get(name)) |g| return g.fn_key == null;
        return false;
    }

    /// The devirtualized target of the binding `name` resolves to in the
    /// current scope chain (a local alias such as `$f = add;`), if any.
    /// This is the scope-correct replacement for consulting `fn_aliases`
    /// by bare name at a use site.
    pub fn localFnKey(self: *Emitter, name: []const u8) ?[]const u8 {
        if (self.lookupBindingOptional(name)) |b| return b.fn_key;
        if (self.globals.get(name)) |g| return g.fn_key;
        return null;
    }

    /// Static function key for a bare primary name used as a function
    /// value: a devirtualized local alias resolves through its binding,
    /// a real local binding (parameter/local/capture holding a closure)
    /// shadows the program-wide name tables entirely, and only an
    /// unshadowed name may fall back to `hasFuncExact` / `fn_aliases`.
    pub fn staticFnKeyForName(self: *Emitter, name: []const u8) ?[]const u8 {
        if (self.localFnKey(name)) |k| return k;
        if (self.bindingShadowsName(name)) return null;
        if (self.state.hasFuncExact(name)) return name;
        return self.state.fn_aliases.get(name);
    }

    /// True when the outermost name in a static path is a runtime value
    /// binding (local or global), which therefore shadows any module alias a
    /// different module registered under the same bare key.
    pub fn staticPathRootIsValue(self: *Emitter, node: *ast_mod.Node) bool {
        var cur = node;
        while (true) {
            switch (cur.*) {
                .primary => |p| {
                    if (p.kind != .identifier and p.kind != .register) return false;
                    if (self.lookupBindingOptional(p.name)) |b| return b.module_path == null;
                    if (self.globals.get(p.name)) |g| return g.module_path == null;
                    return false;
                },
                .member => |m| cur = m.object,
                else => return false,
            }
        }
    }

    /// Module namespace value (`std.fmt`, `lib.sub`) or null.
    pub fn resolveModuleValue(self: *Emitter, node: *ast_mod.Node) ?[]const u8 {
        const a = self.arena.allocator();
        if (self.staticPathRootIsValue(node)) return null;
        switch (node.*) {
            .primary => |p| {
                if (p.kind != .identifier and p.kind != .register) return null;
                const mod = path_mod.aliasModuleType(self.state, p.name) orelse return null;
                if (std.mem.startsWith(u8, mod, "module:")) return mod["module:".len..];
                return null;
            },
            .member => |m| {
                if (m.property.* != .primary) return null;
                const obj_path = (path_mod.tryResolveStaticPath(self.state, m.object) catch null) orelse return null;
                const key = std.fmt.allocPrint(a, "${s}::{s}", .{ obj_path, m.property.primary.name }) catch return null;
                const ty = self.state.global_types.get(key) orelse return null;
                if (std.mem.startsWith(u8, ty, "module:")) return ty["module:".len..];
                return null;
            },
            else => return null,
        }
    }

    pub fn isPlaceNode(node: *ast_mod.Node) bool {
        return switch (node.*) {
            .primary => |p| p.kind == .identifier or p.kind == .register,
            .member, .index => true,
            else => false,
        };
    }

    /// Struct canon name for a method function key (`Type::method`), or null
    /// for ordinary functions and module exports (`std/fmt.lls::sprintf`).
    /// The struct a function key belongs to: everything before the last `::`,
    /// whether the key is `Type::method`, `module::Type::method`, or a generic
    /// instance `Type(T)::method`. A free module function's prefix is not a
    /// struct, so it resolves to null.
    pub fn methodStructFor(self: *Emitter, name: []const u8) ?[]const u8 {
        const sep = std.mem.lastIndexOf(u8, name, "::") orelse return null;
        const prefix = name[0..sep];
        const sd = from_ast.lookupStruct(self.state, prefix) orelse return null;
        return sd.name;
    }

    /// Qualified function key for a static path (`add`, `mod.add`, alias).
    /// Used to materialize / coerce first-class function values from modules.
    pub fn resolveStaticFunctionKey(self: *Emitter, node: *ast_mod.Node) ?[]const u8 {
        if (node.* == .primary and (node.primary.kind == .identifier or node.primary.kind == .register)) {
            return self.staticFnKeyForName(node.primary.name);
        }
        if ((path_mod.tryResolveStaticPath(self.state, node) catch null)) |key| {
            if (self.state.hasFuncExact(key)) return key;
        }
        return null;
    }

    pub fn fnName(self: *Emitter, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "lls_fn_{s}", .{try self.mangle(name)});
    }

    pub fn globalName(self: *Emitter, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "lls_g_{s}", .{try self.mangle(name)});
    }

    pub fn init(
        allocator: std.mem.Allocator,
        doc: *ast_mod.Document,
        state: *CompilerState,
        writer: *std.Io.Writer,
        options: root_mod.EmitOptions,
    ) !Emitter {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        return .{
            .allocator = allocator,
            .writer = writer,
            .options = options,
            .arena = arena,
            .doc = doc,
            .state = state,
            .globals = std.StringHashMap(*Global).init(allocator),
            .struct_by_key = std.StringHashMap(*StructType).init(allocator),
            .union_by_key = std.StringHashMap(*UnionType).init(allocator),
            .infos = std.AutoHashMap(*ast_mod.Node, *Binding).init(allocator),
            .trampolines_needed = std.StringHashMap(void).init(allocator),
            .c_callbacks_needed = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn localName(self: *Emitter, name: []const u8) ![]const u8 {
        self.counter += 1;
        return std.fmt.allocPrint(self.arena.allocator(), "lls_l{d}_{s}", .{ self.counter, try self.mangle(name) });
    }

    pub fn lookupBinding(self: *Emitter, node: *ast_mod.Node, name: []const u8) !Resolved {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |b| {
                return .{ .zig_name = b.zig_name, .display = b.display, .ir_type = b.ir_type, .is_zig_var = b.is_zig_var, .owned_slot = b.owned_slot };
            }
        }
        if (self.globals.get(name)) |g| {
            return .{ .zig_name = g.zig_name, .display = g.display, .ir_type = g.ir_type };
        }
        if (self.state.externDefByName(name)) |ext| {
            if (ext.kind == .data) {
                const ct = ext.data_type orelse {
                    return self.failAt(node, "native backend cannot resolve extern data '{s}'", .{name});
                };
                const vt = try self.externCTypeValType(node, ct);
                return .{
                    .zig_name = try self.zigIdentifier(ext.symbol),
                    .display = vt.display,
                    .ir_type = try from_ast.externCTypeToIr(self.state.typeAlloc(), ct),
                };
            }
        }
        if (self.state.funcDefByName(name)) |_| {
            const zname = try self.fnName(name);
            const rec_ir = self.recordedType(node);
            return .{ .zig_name = zname, .display = "@func", .ir_type = rec_ir };
        }
        if (self.state.fn_aliases.get(name)) |aliased| {
            const zname = try self.fnName(aliased);
            const rec_ir = self.recordedType(node);
            return .{ .zig_name = zname, .display = "@func", .ir_type = rec_ir };
        }
        return self.failAt(node, "native backend cannot resolve '{s}'", .{name});
    }

    pub fn mangle(self: *Emitter, name: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (name) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                try out.append(a, ch);
            } else {
                try out.append(a, '_');
                try out.print(a, "{X:0>2}", .{ch});
            }
        }
        return out.toOwnedSlice(a);
    }

    pub fn paramArgName(self: *Emitter, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "lls_arg_{s}", .{try self.mangle(name)});
    }

    pub fn popScope(self: *Emitter) void {
        _ = self.scopes.pop();
        _ = self.defer_scopes.pop();
    }

    /// Drop scope state left behind by a failed item. Everything here is
    /// arena-backed, so truncation is enough; the partial text already written
    /// for the failed item is discarded by the caller.
    pub fn truncateScopesTo(self: *Emitter, floor: usize) void {
        self.scopes.shrinkRetainingCapacity(floor);
        self.defer_scopes.shrinkRetainingCapacity(floor);
    }

    /// Clean slate between per-item emission attempts (functions, closures,
    /// trampolines, globals).
    pub fn resetItemState(self: *Emitter) void {
        self.indent = 1;
        self.scopes.clearRetainingCapacity();
        self.defer_scopes.clearRetainingCapacity();
        self.defer_cleanup_floor = null;
        self.defer_body_label = null;
        self.params.clearRetainingCapacity();
        self.break_targets.clearRetainingCapacity();
        self.loop_targets.clearRetainingCapacity();
        self.switch_targets.clearRetainingCapacity();
        self.infos.clearRetainingCapacity();
    }

    pub fn pushScope(self: *Emitter) void {
        self.scopes.append(self.arena.allocator(), std.StringHashMap(*Binding).init(self.arena.allocator())) catch unreachable;
        self.defer_scopes.append(self.arena.allocator(), .empty) catch unreachable;
    }

    pub fn statementsTerminate(self: *Emitter, statements: []*ast_mod.Node) bool {
        for (statements) |s| {
            if (self.state.terminates.get(s) orelse false) return true;
        }
        return false;
    }

    /// Lowest frame still owned by the defer body currently being emitted.
    /// Outer frames are part of the already-running cleanup sequence.
    fn cleanupFloorStart(self: *Emitter) usize {
        return if (self.defer_cleanup_floor) |floor| floor + 1 else 0;
    }

    const CleanupMode = enum {
        /// The pass starts on a non-error exit. `errdefer` entries run only
        /// after an earlier (LIFO) defer in the same pass has failed.
        normal,
        /// The pass starts on an error exit, so every `errdefer` runs.
        error_exit,
    };

    /// Declare a local slot that records the first failure of one cleanup
    /// pass. A fresh slot per pass keeps failures inside a defer body from
    /// being confused with an error the outer chain is already returning.
    fn declareCleanupSlot(self: *Emitter, prefix: []const u8) ![]const u8 {
        self.counter += 1;
        const slot = try std.fmt.allocPrint(self.arena.allocator(), "{s}_{d}", .{ prefix, self.counter });
        try self.writeIndent();
        try self.writer.print("var {s}: ?rt.err.Error = null;\n", .{slot});
        try self.writeIndent();
        try self.writer.print("_ = &{s};\n", .{slot});
        return slot;
    }

    fn emitCleanupFailureCheck(self: *Emitter, slot: []const u8) !void {
        self.counter += 1;
        const failure = try std.fmt.allocPrint(self.arena.allocator(), "lls_defer_failure_{d}", .{self.counter});
        try self.writeIndent();
        try self.writer.print("if ({s}) |{s}| {{\n", .{ slot, failure });
        self.indent += 1;
        try expr_mod.writeErrorReturn(self, null, failure);
        self.indent -= 1;
        try self.writeIndent();
        try self.writer.writeAll("}\n");
    }

    pub fn emitDeferBody(self: *Emitter, body: *ast_mod.Node, slot: []const u8) anyerror!void {
        const a = self.arena.allocator();
        self.counter += 1;
        const id = self.counter;
        const label = try std.fmt.allocPrint(a, "lls_defer_body_{d}", .{id});
        const result = try std.fmt.allocPrint(a, "lls_defer_result_{d}", .{id});
        const terminates = switch (body.*) {
            .block => |b| self.statementsTerminate(b.statements),
            else => self.state.terminates.get(body) orelse false,
        };

        if (terminates) {
            // A body that always exits cannot fall through, so there is no
            // result to capture. Keep its exit semantics unchanged.
            try self.writeIndent();
            try self.writer.writeAll("{\n");
        } else {
            try self.writeIndent();
            try self.writer.print("const {s}: ?rt.err.Error = {s}: {{\n", .{ result, label });
        }

        const saved_label = self.defer_body_label;
        if (!terminates) self.defer_body_label = label;
        self.indent += 1;
        self.pushScope();
        if (body.* == .block) {
            try stmt_mod.emitStatements(self, body.block.statements);
            if (!terminates) try self.emitDeferredAtScopeEnd(body.block.statements);
        } else {
            try stmt_mod.emitStmt(self, body);
        }
        self.popScope();
        if (!terminates) {
            try self.writeIndent();
            try self.writer.print("break :{s} null;\n", .{label});
        }
        self.indent -= 1;
        self.defer_body_label = saved_label;
        try self.writeIndent();
        try self.writer.writeAll("};\n");

        if (!terminates) {
            const failure = try std.fmt.allocPrint(a, "lls_defer_failure_{d}", .{id});
            try self.writeIndent();
            try self.writer.print("if ({s}) |{s}| {{\n", .{ result, failure });
            self.indent += 1;
            try self.writeIndent();
            try self.writer.print("if ({s} == null) {s} = {s};\n", .{ slot, slot, failure });
            self.indent -= 1;
            try self.writeIndent();
            try self.writer.writeAll("}\n");
        }
    }

    fn emitDeferEntry(self: *Emitter, frame_index: usize, entry: DeferEntry, slot: []const u8, mode: CleanupMode) !void {
        if (entry.is_errdefer and mode == .normal) {
            // This entry only runs if the exit became an error earlier in the
            // LIFO chain; entries that already had their turn stay skipped.
            try self.writeIndent();
            try self.writer.print("if ({s} != null) {{\n", .{slot});
            self.indent += 1;
        }
        const saved_floor = self.defer_cleanup_floor;
        self.defer_cleanup_floor = frame_index;
        defer self.defer_cleanup_floor = saved_floor;
        try self.emitDeferBody(entry.body, slot);
        if (entry.is_errdefer and mode == .normal) {
            self.indent -= 1;
            try self.writeIndent();
            try self.writer.writeAll("}\n");
        }
    }

    /// Emit frames `(start_exclusive, end_inclusive]`, newest first. Returns
    /// the number of defer entries actually emitted.
    fn emitDeferFrames(
        self: *Emitter,
        start_exclusive: usize,
        end_inclusive: usize,
        slot: []const u8,
        mode: CleanupMode,
    ) anyerror!usize {
        var emitted: usize = 0;
        var i = start_exclusive;
        while (i > end_inclusive) {
            i -= 1;
            const frame = self.defer_scopes.items[i];
            var j = frame.items.len;
            while (j > 0) {
                j -= 1;
                emitted += 1;
                try self.emitDeferEntry(i, frame.items[j], slot, mode);
            }
        }
        return emitted;
    }

    pub fn emitDeferredScope(self: *Emitter) anyerror!void {
        const len = self.defer_scopes.items.len;
        if (len == 0) return;
        const frame_index = len - 1;
        if (self.defer_scopes.items[frame_index].items.len == 0) return;

        const slot = try self.declareCleanupSlot("lls_scope_defer_err");
        const emitted = try self.emitDeferFrames(len, frame_index, slot, .normal);
        if (emitted == 0) return;
        // A failure inside a defer body can only leave the function when the
        // function can return an error. Otherwise the cleanup still runs, but
        // there is nothing to propagate it to.
        if (!self.cur_ret.may_error and self.cur_ret.kind != .error_value) return;
        // A failing defer turns this scope exit into an error exit. Finish the
        // outer frames (including their errdefers) before propagating the
        // first failure, so no cleanup is skipped. Inside a defer body
        // writeErrorReturn breaks the body label, which records the failure
        // and still lets the enclosing LIFO chain continue.
        self.counter += 1;
        const failure = try std.fmt.allocPrint(self.arena.allocator(), "lls_defer_failure_{d}", .{self.counter});
        try self.writeIndent();
        try self.writer.print("if ({s}) |{s}| {{\n", .{ slot, failure });
        self.indent += 1;
        const stop = self.cleanupFloorStart();
        if (frame_index > stop) _ = try self.emitDeferFrames(frame_index, stop, slot, .error_exit);
        try expr_mod.writeErrorReturn(self, null, failure);
        self.indent -= 1;
        try self.writeIndent();
        try self.writer.writeAll("}\n");
    }

    pub fn emitDeferredAtScopeEnd(self: *Emitter, statements: []*ast_mod.Node) anyerror!void {
        // Emission stops at the first terminating statement, so statements
        // after it (including the scope's cleanup) are unreachable.
        if (self.statementsTerminate(statements)) return;
        try self.emitDeferredScope();
    }

    fn emitCleanupFromDepth(self: *Emitter, depth: usize, mode: CleanupMode) anyerror!void {
        // Inside a defer body the outer cleanup is already running, so only
        // scopes nested inside that body are still owed their own defers.
        var start = depth;
        const floor_start = self.cleanupFloorStart();
        if (floor_start > start) start = floor_start;
        const len = self.defer_scopes.items.len;
        if (len <= start) return;
        var has_entries = false;
        for (self.defer_scopes.items[start..len]) |frame| {
            if (frame.items.len > 0) {
                has_entries = true;
                break;
            }
        }
        if (!has_entries) return;

        const slot = try self.declareCleanupSlot(switch (mode) {
            .normal => "lls_exit_defer_err",
            .error_exit => "lls_error_defer_err",
        });
        const emitted = try self.emitDeferFrames(len, start, slot, mode);
        if (emitted == 0 or mode == .error_exit) return;
        // Only a function that can return an error has somewhere to send a
        // cleanup failure; for the rest the cleanup still runs and the failure
        // has no channel.
        if (!self.cur_ret.may_error and self.cur_ret.kind != .error_value) return;
        try self.emitCleanupFailureCheck(slot);
    }

    pub fn emitDeferredFromDepth(self: *Emitter, depth: usize) anyerror!void {
        try self.emitCleanupFromDepth(depth, .normal);
    }

    pub fn emitErrorCleanup(self: *Emitter) anyerror!void {
        try self.emitCleanupFromDepth(0, .error_exit);
    }

    pub fn requireValueType(self: *Emitter, node: *ast_mod.Node, t: ValType) !void {
        if (t.kind == .other) {
            return self.failAt(node, "native backend does not support type '{s}'", .{t.display});
        }
        if (t.kind == .void and !t.may_error) {
            return self.failAt(node, "native backend cannot bind a void value", .{});
        }
    }

    pub fn storageValueType(self: *Emitter, node: *ast_mod.Node) anyerror!ValType {
        const narrowed = try self.valueType(node);
        if (narrowed.kind != .error_value) return narrowed;
        if (node.* == .primary and (node.primary.kind == .identifier or node.primary.kind == .register)) {
            const b = try self.lookupBinding(node, node.primary.name);
            const stored = try self.valTypeFor(node, b.ir_type, b.display);
            if (stored.may_error and stored.kind != .error_value) return stored;
        }
        return narrowed;
    }

    pub fn valueType(self: *Emitter, node: *ast_mod.Node) anyerror!ValType {
        if (isTypeOfCall(node)) return try self.valTypeOfIR(node, ir.TString);
        if (isSizeOfCall(node)) return try self.valTypeOfIR(node, ir.TI64);
        if (node.* == .call) {
            if (self.state.extern_calls.get(node) orelse self.state.extern_calls.get(node.call.callee)) |ext_name| {
                if (self.state.externs.get(ext_name)) |ext| {
                    return try self.externCTypeValType(node, ext.ret);
                }
            }
        }
        if (self.recordedType(node)) |t| {
            if (try self.valTypeFromIR(node, t)) |vt| return vt;
        }
        // Module-qualified enum values (`lib.Color.Green`) are resolved by the
        // checker but may not carry a recorded expression type here; resolve
        // the parent enum directly so emission does not depend on that record.
        if (node.* == .member) {
            if (from_ast.resolveEnumName(self.state, node.member.object)) |ename| {
                if (try self.valTypeFromIR(node, .{ .enum_ = try self.state.enumDeclId(ename) })) |vt| return vt;
            }
            if (from_ast.resolveErrorSetName(self.state, node.member.object)) |esname| {
                if (try self.valTypeFromIR(node, .{ .error_set = try self.state.errorSetDeclId(esname) })) |vt| return vt;
            }
            // Imported module globals (`lib.CAPACITY`) are emitted under their
            // qualified key; read their type from the collected global.
            if (node.member.property.* == .primary) {
                if (path_mod.tryResolveStaticPath(self.state, node) catch null) |import_key| {
                    if (self.globals.get(import_key)) |g| {
                        if (g.ir_type != null) return try self.valTypeFor(node, g.ir_type, g.display);
                    }
                }
            }
        }
        // Assignment targets (an identifier on the left of `+=`, for example)
        // carry no recorded expression type; their runtime type is the
        // binding's storage type.
        if (node.* == .primary and (node.primary.kind == .identifier or node.primary.kind == .register)) {
            if (self.lookupBindingOptional(node.primary.name)) |b| {
                if (b.vt) |bvt| return bvt;
                if (b.ir_type != null) return try self.valTypeFor(node, b.ir_type, b.display);
            }
            if (self.globals.get(node.primary.name)) |g| {
                if (g.ir_type != null) return try self.valTypeFor(node, g.ir_type, g.display);
            }
        }
        // A call recorded while its callee was still unrefined (mutual
        // recursion, forward calls) keeps a stale `unknown`; re-resolve it
        // through the callee's final recorded return type.
        if (node.* == .call) {
            const target = self.state.call_targets.get(node) orelse self.state.call_targets.get(node.call.callee);
            if (target) |t| {
                if (self.state.funcDefByName(t.key)) |def| {
                    return try unit_mod.functionReturnType(self, t.key, def);
                }
            }
        }
        return self.failAt(node, "native backend cannot infer the type of this expression", .{});
    }

    pub fn writeIndent(self: *Emitter) !void {
        var i: usize = 0;
        while (i < self.indent) : (i += 1) try self.writer.writeAll("    ");
    }

    pub fn zigString(self: *Emitter, s: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '"');
        for (s) |ch| {
            switch (ch) {
                '"' => try out.appendSlice(a, "\\\""),
                '\\' => try out.appendSlice(a, "\\\\"),
                '\n' => try out.appendSlice(a, "\\n"),
                '\r' => try out.appendSlice(a, "\\r"),
                '\t' => try out.appendSlice(a, "\\t"),
                else => {
                    if (ch >= 0x20 and ch <= 0x7e) {
                        try out.append(a, ch);
                    } else {
                        try out.print(a, "\\x{X:0>2}", .{ch});
                    }
                },
            }
        }
        try out.append(a, '"');
        return out.toOwnedSlice(a);
    }

    pub fn zigIdentifier(self: *Emitter, name: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const needs_quote = name.len == 0 or
            (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') or blk: {
            for (name[1..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_') break :blk true;
            }
            break :blk isZigKeyword(name) or isZigPrimitive(name);
        };
        if (needs_quote) return std.fmt.allocPrint(a, "@{s}", .{try self.zigString(name)});
        return name;
    }

    pub fn cFuncValTypeFromIR(self: *Emitter, node: *ast_mod.Node, func_ir: ir.Type, is_optional: bool) anyerror!ValType {
        const a = self.arena.allocator();
        const f = func_ir.func;
        var param_zigs: std.ArrayList([]const u8) = .empty;
        for (f.params) |p| {
            const p_vt = (try self.valTypeFromIR(node, p)) orelse {
                return self.failAt(node, "native backend cannot represent function pointer parameter type", .{});
            };
            try param_zigs.append(a, p_vt.zig);
        }
        const ret_vt = (try self.valTypeFromIR(node, f.ret.*)) orelse {
            return self.failAt(node, "native backend cannot represent function pointer return type", .{});
        };
        const params_str = try std.mem.join(a, ", ", param_zigs.items);
        if (is_optional) {
            const inner_p = try a.create(ValType);
            inner_p.* = .{
                .display = "@func",
                .clean = "@func",
                .kind = .func,
                .zig = try std.fmt.allocPrint(a, "*const fn ({s}) callconv(.c) {s}", .{ params_str, ret_vt.zig }),
            };
            return .{
                .display = "?@func",
                .clean = "@func",
                .kind = .optional,
                .payload = inner_p,
                .zig = try std.fmt.allocPrint(a, "?*const fn ({s}) callconv(.c) {s}", .{ params_str, ret_vt.zig }),
            };
        } else {
            return .{
                .display = "@func",
                .clean = "@func",
                .kind = .func,
                .zig = try std.fmt.allocPrint(a, "*const fn ({s}) callconv(.c) {s}", .{ params_str, ret_vt.zig }),
            };
        }
    }

    /// Zig representation of a C type, shared by extern declarations and calls.
    pub fn externCTypeValType(self: *Emitter, node: *ast_mod.Node, ct: state_mod.CType) !ValType {
        const a = self.arena.allocator();
        return switch (ct) {
            .scalar => |t| (try self.valTypeFromIR(node, t)) orelse {
                return self.failAt(node, "native backend cannot represent extern C type '{s}'", .{try ir.displayTypeQualifiedAlloc(a, &self.state.decls, t)});
            },
            .c_str => (try self.valTypeFromIR(node, ir.TCStr)) orelse {
                return self.failAt(node, "native backend cannot represent c_str", .{});
            },
            .optional_c_str => blk: {
                const inner = (try self.valTypeFromIR(node, ir.TCStr)) orelse {
                    return self.failAt(node, "native backend cannot represent c_str", .{});
                };
                const inner_p = try a.create(ValType);
                inner_p.* = inner;
                break :blk .{
                    .display = "?c_str",
                    .clean = "c_str",
                    .kind = .optional,
                    .payload = inner_p,
                    .zig = "?[*:0]const u8",
                };
            },
            .ptr => |t| (try self.valTypeFromIR(node, t)) orelse {
                return self.failAt(node, "native backend cannot represent extern pointer type", .{});
            },
            .optional_ptr => |ptr| blk: {
                const inner = (try self.valTypeFromIR(node, ptr)) orelse {
                    return self.failAt(node, "native backend cannot represent extern pointer type", .{});
                };
                const inner_p = try a.create(ValType);
                inner_p.* = inner;
                break :blk .{
                    .display = try std.fmt.allocPrint(a, "?{s}", .{inner.display}),
                    .clean = inner.clean,
                    .kind = .optional,
                    .payload = inner_p,
                    .zig = try std.fmt.allocPrint(a, "?{s}", .{inner.zig}),
                };
            },
            .func_ptr => |t| return self.cFuncValTypeFromIR(node, t, false),
            .optional_func_ptr => |t| return self.cFuncValTypeFromIR(node, t, true),
        };
    }
};

fn isZigKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "addrspace", "align",  "allowzero",   "and",            "anyframe", "anytype",
        "asm",       "async",  "await",       "break",          "callconv", "catch",
        "comptime",  "const",  "continue",    "defer",          "else",     "enum",
        "errdefer",  "error",  "export",      "extern",         "fn",       "for",
        "if",        "inline", "linksection", "noalias",        "noinline", "nosuspend",
        "opaque",    "or",     "orelse",      "packed",         "pub",      "resume",
        "return",    "struct", "suspend",     "switch",         "test",     "threadlocal",
        "try",       "union",  "unreachable", "usingnamespace", "var",      "volatile",
        "while",
    };
    for (keywords) |kw| if (std.mem.eql(u8, name, kw)) return true;
    return false;
}

fn isZigPrimitive(name: []const u8) bool {
    const primitives = [_][]const u8{
        "anyerror",     "anyframe", "anyopaque", "bool",    "c_char",      "c_int",    "c_long",
        "c_longlong",   "c_short",  "c_uint",    "c_ulong", "c_ulonglong", "c_ushort", "comptime_float",
        "comptime_int", "f16",      "f32",       "f64",     "f80",         "f128",     "i8",
        "i16",          "i32",      "i64",       "i128",    "isize",       "noreturn", "type",
        "u8",           "u16",      "u32",       "u64",     "u128",        "usize",    "void",
    };
    for (primitives) |prim| if (std.mem.eql(u8, name, prim)) return true;
    return false;
}

pub fn isImportDecl(decl: *const ast_mod.Declaration) bool {
    if (decl.value.* != .call) return false;
    const c = decl.value.call;
    return c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "@import");
}
