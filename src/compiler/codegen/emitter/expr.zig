const std = @import("std");
const ast_mod = @import("../../../ast/root.zig");
const state_mod = @import("../../state.zig");
const path_mod = @import("../../path.zig");
const from_ast = @import("../../typecheck/from_ast.zig");
const ir = @import("../../typecheck/ir.zig");
const widths = @import("../../widths.zig");
const intrinsics_mod = @import("../../intrinsics.zig");
const root_mod = @import("root.zig");
const unit_mod = @import("unit.zig");
const stmt_mod = @import("stmt.zig");
const Emitter = root_mod.Emitter;
const ValType = root_mod.ValType;
const MemberTarget = root_mod.MemberTarget;

pub fn emitBinary(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary) ![]const u8 {
    return emitBinaryTyped(self, node, b, null);
}

/// Emit a binary expression whose result type is already known (compound
/// assignments synthesize a binary node that the typechecker never saw).
fn emitBinaryTyped(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary, result_type: ?ValType) ![]const u8 {
    const a = self.arena.allocator();
    const op = b.operator;
    if (std.mem.eql(u8, op, "|>")) return emitPipe(self, b);
    if (std.mem.eql(u8, op, "??")) return emitNullCoalesce(self, node, b);
    if (std.mem.eql(u8, op, "&&") or std.mem.eql(u8, op, "||")) {
        const lt = try self.valueType(b.left);
        const rt = try self.valueType(b.right);
        if (lt.kind != .bool or rt.kind != .bool) {
            return self.failAt(node, "logical '{s}' requires boolean operands", .{op});
        }
        const zig_op = if (std.mem.eql(u8, op, "&&")) "and" else "or";
        // `bool` is `u1`, so the operands are bits and the result is the bit
        // of the Zig boolean combination.
        return std.fmt.allocPrint(a, "@intFromBool(({s} != 0) {s} ({s} != 0))", .{
            try emitExpr(self, b.left), zig_op, try emitExpr(self, b.right),
        });
    }

    if (std.mem.eql(u8, op, "+") and (try isStringy(self, b.left) or try isStringy(self, b.right) or try isStringBufferPtr(self, b.left) or try isStringBufferPtr(self, b.right))) {
        return self.failAt(node, "'+' does not join strings; use a template literal or std/buffer", .{});
    }

    if (isComparison(op)) return emitComparison(self, node, b);

    const lt = try self.valueType(b.left);
    const rt = try self.valueType(b.right);
    if (lt.may_error or rt.may_error) {
        return self.failAt(node, "error-union operand must be handled with '?' first", .{});
    }
    if (isBitwiseOp(op) or isShiftOp(op)) {
        // Preserve the expression's own width (the left operand's type, or an
        // untyped literal's i64). Operands are widened only for the runtime
        // helper; the result is narrowed back before any destination coercion.
        if (!(lt.kind == .int or lt.kind == .bool) or !(rt.kind == .int or rt.kind == .bool)) {
            return self.failAt(node, "native backend: '{s}' requires integer operands, got '{s}' and '{s}'", .{
                op, lt.display, rt.display,
            });
        }
        const vt = result_type orelse try self.valueType(node);
        if (vt.kind != .int and vt.kind != .bool) {
            return self.failAt(node, "native backend: '{s}' requires an integer result, got '{s}'", .{ op, vt.display });
        }
        return emitIntBinary(self, node, b, vt);
    }
    if (lt.kind == .int and rt.kind == .int) return emitIntBinary(self, node, b, result_type orelse try self.valueType(node));
    if (lt.kind == .float or rt.kind == .float) return emitFloatBinary(self, node, b, lt, rt);
    return self.failAt(node, "native backend does not support '{s}' on '{s}' and '{s}'", .{
        op, lt.display, rt.display,
    });
}

/// `lhs |> f(a)` emits as the ordinary call `f(lhs, a)`: the left operand
/// becomes the callee's first argument. Pure desugaring — no runtime support.
/// The synthetic call is keyed on the right-hand node so generic-call and
/// diagnostic lookups match what typecheck recorded for it.
fn emitPipe(self: *Emitter, b: *const ast_mod.Binary) ![]const u8 {
    const a = self.arena.allocator();
    const right = b.right;
    const callee: *ast_mod.Node = if (right.* == .call) right.call.callee else right;
    const explicit: []const *ast_mod.Node = if (right.* == .call) right.call.args else &.{};
    const args = try a.alloc(*ast_mod.Node, explicit.len + 1);
    args[0] = b.left;
    @memcpy(args[1..], explicit);
    const synth = ast_mod.Call{ .callee = callee, .args = args, .loc = right.loc() };
    return emitCall(self, right, &synth);
}

/// `left ?? right`. A present payload is the result; `null` evaluates the
/// fallback. Zig `orelse` covers the unwrapped case. When the result stays
/// optional (`null` or `?T` on the right), rewrap the payload so both arms
/// have the optional type.
fn emitNullCoalesce(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary) ![]const u8 {
    const a = self.arena.allocator();
    const result = try self.valueType(node);
    const lt = try self.valueType(b.left);
    if (lt.may_error) {
        return self.failAt(node, "'??' does not unwrap errors; handle '{s}' with '?' first", .{lt.display});
    }
    if (lt.kind == .null_value) {
        return emitValueCoerced(self, b.right, result);
    }
    if (lt.kind != .optional) {
        return self.failAt(node, "'??' requires an optional on the left, got '{s}'", .{lt.display});
    }
    const payload = lt.payload orelse {
        return self.failAt(node, "native backend cannot determine the payload type of '{s}'", .{lt.display});
    };
    const right = try emitValueCoerced(self, b.right, result);
    const left = try emitExpr(self, b.left);
    // A `const` null optional folds in Zig to the bare fallback (`null orelse 9`
    // is a `comptime_int`). Force the result type so print and later uses see
    // the payload width, not an untyped literal.
    if (std.mem.eql(u8, result.zig, payload.zig)) {
        return std.fmt.allocPrint(a, "@as({s}, ({s}) orelse ({s}))", .{ result.zig, left, right });
    }
    self.counter += 1;
    const id = self.counter;
    return std.fmt.allocPrint(a,
        \\@as({s}, lls_coal_{d}: {{
        \\    if ({s}) |lls_coal_v_{d}| break :lls_coal_{d} @as({s}, lls_coal_v_{d});
        \\    break :lls_coal_{d} {s};
        \\}})
    , .{ result.zig, id, left, id, id, result.zig, id, id, right });
}

fn calleeParamValType(self: *Emitter, func_name: []const u8, arg_idx: usize) ?ValType {
    const def = self.state.funcDefByName(func_name) orelse return null;
    if (def.param_irs) |pirs| {
        if (arg_idx < pirs.len and !ir.isUnknown(pirs[arg_idx])) {
            if (self.valTypeFromIR(def.node, pirs[arg_idx]) catch null) |vt| return vt;
        }
    }
    if (def.node.* != .function_decl) return null;
    const f = &def.node.function_decl;
    const params = switch (f.params.*) {
        .params => |p| p.params,
        else => return null,
    };
    if (arg_idx >= params.len) return null;
    const p = params[arg_idx];
    const p_ann = p.type_annotation orelse return null;
    const ta = self.state.typeAlloc();
    const tir = from_ast.typeFromAst(p_ann, self.state, ta) catch null;
    const disp = (from_ast.typeAstToDisplay(p_ann, self.state) catch null) orelse "unknown";
    const vt = self.valTypeFor(p_ann, tir, disp) catch return null;
    if (vt.kind != .other) return vt;
    return null;
}

fn emitCallArguments(
    self: *Emitter,
    node: *ast_mod.Node,
    func_name: []const u8,
    args: []*ast_mod.Node,
    param_offset: usize,
    args_buf: *std.ArrayList([]const u8),
) !void {
    const a = self.arena.allocator();
    const def = self.state.funcDefByName(func_name);
    const is_variadic = if (def) |d| d.is_variadic else false;
    const rest_ir = if (def) |d| d.rest_ir else null;
    const named_param_count: usize = if (def) |d|
        (if (d.param_irs) |pirs| (if (pirs.len > param_offset) pirs.len - param_offset else 0) else 0)
    else blk: {
        if (def == null or def.?.node.* != .function_decl) break :blk args.len;
        const f = &def.?.node.function_decl;
        const plist = switch (f.params.*) {
            .params => |p| p.params,
            else => break :blk args.len,
        };
        const total = if (is_variadic and plist.len > 0) plist.len - 1 else plist.len;
        break :blk if (total > param_offset) total - param_offset else 0;
    };
    const param_is_optional = if (def) |d| d.param_is_optional else &[_]bool{};

    if (!is_variadic) {
        var provided_count: usize = 0;
        for (args, 0..) |arg, i| {
            const param_vt = calleeParamValType(self, func_name, i + param_offset);
            if (param_vt) |pt| {
                try args_buf.append(a, try emitValueCoerced(self, arg, pt));
            } else {
                try args_buf.append(a, try emitExpr(self, arg));
            }
            provided_count += 1;
        }
        // Fill missing trailing optional params with null
        while (provided_count < named_param_count) {
            const opt_idx = provided_count + param_offset;
            if (opt_idx < param_is_optional.len and param_is_optional[opt_idx]) {
                try args_buf.append(a, "null");
                provided_count += 1;
            } else {
                // Required param not provided - should have been caught by typecheck
                break;
            }
        }
        return;
    }

    // Variadic call: emit named arguments first
    var i: usize = 0;
    while (i < named_param_count and i < args.len) : (i += 1) {
        const param_vt = calleeParamValType(self, func_name, i + param_offset);
        if (param_vt) |pt| {
            try args_buf.append(a, try emitValueCoerced(self, args[i], pt));
        } else {
            try args_buf.append(a, try emitExpr(self, args[i]));
        }
    }

    // Trailing arguments: pack into stack slice &[_]T{ ... }
    var rest_elem_vt: ?ValType = null;
    if (rest_ir) |rir| {
        if (rir == .array) {
            rest_elem_vt = try self.valTypeOfIR(node, rir.array.elem.*);
        }
    }
    if (rest_elem_vt == null and def != null and def.?.node.* == .function_decl) {
        const f = &def.?.node.function_decl;
        const plist = switch (f.params.*) {
            .params => |p| p.params,
            else => &[_]ast_mod.Param{},
        };
        if (plist.len > 0 and plist[plist.len - 1].is_rest) {
            const last_p = plist[plist.len - 1];
            if (last_p.type_annotation) |ann| {
                const ta = self.state.typeAlloc();
                const tir = from_ast.typeFromAst(ann, self.state, ta) catch null;
                if (tir) |t| {
                    const elem = if (t == .array) t.array.elem.* else t;
                    rest_elem_vt = try self.valTypeOfIR(node, elem);
                }
            }
        }
    }

    const elem_vt = rest_elem_vt orelse {
        return self.failAt(node, "native backend cannot determine rest parameter element type for '{s}'", .{func_name});
    };

    var rest_items: std.ArrayList([]const u8) = .empty;
    while (i < args.len) : (i += 1) {
        const val_code = try emitValueCoerced(self, args[i], elem_vt);
        try rest_items.append(a, val_code);
    }

    const rest_slice = try std.fmt.allocPrint(a, "&[_]{s}{{{s}}}", .{
        elem_vt.zig,
        try std.mem.join(a, ", ", rest_items.items),
    });
    try args_buf.append(a, rest_slice);
}

/// Emit the argument list for a function-value call (a known closure's
/// trampoline or an indirect `.call`), packing trailing arguments into
/// the slice rest parameter when the callee's recorded type is variadic.
/// Mirrors the rest handling in `emitCallArguments` for named calls: the
/// closure ABI always has exactly one trailing slice parameter, so
/// calling `f(1, 2)` through `@func(...const []i64): void` must emit
/// `&[_]i64{ 1, 2 }` — and `&[_]i64{}` when no rest arguments are given.
fn emitFuncValueArgList(
    self: *Emitter,
    node: *ast_mod.Node,
    callee: *ast_mod.Node,
    r_args: []*ast_mod.Node,
) ![]const u8 {
    const a = self.arena.allocator();
    var args_buf: std.ArrayList([]const u8) = .empty;
    var rest_elem_vt: ?ValType = null;
    var fixed_count: usize = r_args.len;
    if (self.recordedType(callee)) |rec| {
        const peeled = ir.peelDefined(rec);
        if (peeled == .func and peeled.func.variadic and peeled.func.params.len > 0) {
            const rest_param = peeled.func.params[peeled.func.params.len - 1];
            const elem = if (rest_param == .array) rest_param.array.elem.* else rest_param;
            rest_elem_vt = self.valTypeOfIR(node, elem) catch null;
            if (rest_elem_vt != null) fixed_count = peeled.func.params.len - 1;
        }
    }
    var i: usize = 0;
    while (i < fixed_count and i < r_args.len) : (i += 1) {
        try args_buf.append(a, try emitExpr(self, r_args[i]));
    }
    if (rest_elem_vt) |evt| {
        var rest_items: std.ArrayList([]const u8) = .empty;
        while (i < r_args.len) : (i += 1) {
            try rest_items.append(a, try emitValueCoerced(self, r_args[i], evt));
        }
        try args_buf.append(a, try std.fmt.allocPrint(a, "&[_]{s}{{{s}}}", .{
            evt.zig,
            try std.mem.join(a, ", ", rest_items.items),
        }));
    }
    return std.mem.join(a, ", ", args_buf.items);
}

fn externIsBytePtr(t: ir.Type) bool {
    const p = ir.peelDefined(t);
    return p == .ptr and ir.peelDefined(p.ptr.*) == .u8;
}

fn isStringLiteralExpr(node: *ast_mod.Node) bool {
    return node.* == .literal and node.literal.literal_type == .string;
}

fn isIntLiteralExpr(node: *ast_mod.Node) bool {
    if (isIntLiteral(node)) return true;
    return node.* == .unary and std.mem.eql(u8, node.unary.operator, "-") and isIntLiteral(node.unary.arg);
}

fn emitExternBytePtrArg(self: *Emitter, arg: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    if (isNullLiteral(arg)) return "null";
    const at = try self.valueType(arg);
    if (at.kind == .pointer) return emitExpr(self, arg);
    if (at.kind == .string or at.kind == .slice or at.kind == .array) {
        const code = try emitExpr(self, arg);
        return std.fmt.allocPrint(a, "@constCast(&({s})[0])", .{code});
    }
    return emitExpr(self, arg);
}

fn emitExternFixedArg(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node, ct: state_mod.CType) ![]const u8 {
    switch (ct) {
        .scalar => {
            const target = try self.externCTypeValType(node, ct);
            return emitStrongCoercion(self, arg, target);
        },
        .c_str, .optional_c_str => return emitExpr(self, arg),
        .ptr => |t| {
            if (externIsBytePtr(t)) return emitExternBytePtrArg(self, arg);
            return emitExpr(self, arg);
        },
        .optional_ptr => |payload| {
            if (externIsBytePtr(payload)) return emitExternBytePtrArg(self, arg);
            return emitExpr(self, arg);
        },
        .func_ptr, .optional_func_ptr => return emitExternFuncPtrArg(self, node, arg, ct),
    }
}

/// Strip a leading `<module>::` binder-key prefix from a cached `@typeOf`
/// display (defense in depth for the fallback when no IR was recorded):
/// qualified spellings must never reach user output as a type name.
/// Only a module-looking prefix (path characters with a `.` or `/`) is
/// stripped, and only the first segment — nested generic arguments keep
/// whatever form the recorder produced (the short-name pass owns that).
fn cleanTypeOfDisplay(s: []const u8) []const u8 {
    const idx = std.mem.indexOf(u8, s, "::") orelse return s;
    const prefix = s[0..idx];
    if (prefix.len == 0) return s;
    for (prefix) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '/' or c == '-';
        if (!ok) return s;
    }
    if (std.mem.indexOfScalar(u8, prefix, '.') == null and std.mem.indexOfScalar(u8, prefix, '/') == null) return s;
    return s[idx + 2 ..];
}

fn emitExternFuncPtrArg(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node, ct: state_mod.CType) ![]const u8 {
    const a = self.arena.allocator();
    if (isNullLiteral(arg)) return "null";
    if (arg.* == .primary and (arg.primary.kind == .identifier or arg.primary.kind == .register)) {
        const raw_name = arg.primary.name;
        const target_fn: ?[]const u8 = self.staticFnKeyForName(raw_name);
        if (target_fn) |fn_name| {
            try self.c_callbacks_needed.put(fn_name, {});
            const zig_fn = try self.fnName(fn_name);
            return std.fmt.allocPrint(a, "lls_c_thunk_{s}", .{zig_fn});
        }
    }
    // Anything else is a closure value (a `@func` parameter, or a function
    // named through a module path). It cannot become a C function pointer by
    // itself, so route it through a slot + trampoline pair that lives for the
    // duration of this call.
    if (try closureCallbackSlot(self, node, arg, ct)) |slot| return slot;
    return emitExpr(self, arg);
}

/// Emit `lls_cb_tramp_N` for `arg` and return that name, recording the slot
/// assignment the call site must perform before calling into C.
fn closureCallbackSlot(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node, ct: state_mod.CType) !?[]const u8 {
    const a = self.arena.allocator();
    const func_ir = switch (ct) {
        .func_ptr => |t| t,
        .optional_func_ptr => |t| t,
        else => return null,
    };
    if (func_ir != .func) return null;
    // A binding already knows the Zig type it was emitted with, which may be a
    // C function pointer even where the recorded LLTS type says `@func`.
    var at: ValType = undefined;
    const is_named = arg.* == .primary and
        (arg.primary.kind == .identifier or arg.primary.kind == .register);
    const from_binding = if (is_named and arg.* == .primary)
        if (self.lookupBindingOptional(arg.primary.name)) |b| b.vt else null
    else
        null;
    if (from_binding) |vt| at = vt else at = self.valueType(arg) catch return null;
    const is_func = at.kind == .func or
        (at.kind == .optional and at.payload != null and at.payload.?.kind == .func);
    if (!is_func) return null;
    // A value that came back from C is already a C function pointer (for
    // example the previous handler `signal` returns); pass it straight through.
    if (std.mem.indexOf(u8, at.zig, "rt.Closure") == null) return null;

    var params: std.ArrayList([]const u8) = .empty;
    for (func_ir.func.params) |p| {
        const p_vt = (try self.valTypeFromIR(node, p)) orelse return null;
        try params.append(a, p_vt.zig);
    }
    const ret = (try self.valTypeFromIR(node, func_ir.func.ret.*)) orelse return null;
    const id: usize = self.c_callback_slots.items.len;
    try self.c_callback_slots.append(a, .{
        .slot = try std.fmt.allocPrint(a, "lls_cb_slot_{d}", .{id}),
        .tramp = try std.fmt.allocPrint(a, "lls_cb_tramp_{d}", .{id}),
        .slot_zig = if (at.kind == .optional) at.zig else try std.fmt.allocPrint(a, "?{s}", .{at.zig}),
        .ret_zig = ret.zig,
        .ret = ret,
        .params = params,
        .mode = self.callback_mode,
    });
    const slot = self.c_callback_slots.items[id];
    try self.c_callback_pending.append(a, .{
        .slot = slot.slot,
        .value = try emitExpr(self, arg),
        .mode = self.callback_mode,
    });
    // The call site fills the slot before evaluating the arguments, so a slot
    // that stayed empty means the caller passed no callback at all; C must see
    // a null function pointer, not a trampoline that filters everything out.
    if (ct == .optional_func_ptr) {
        const target = try self.externCTypeValType(node, ct);
        // An empty slot means the caller passed no callback (checked
        // after the pending fill has run, before the call): queue slots
        // test queue length, the others test for null.
        const cond: []const u8 = if (slot.mode == .queue)
            try std.fmt.allocPrint(a, "{s}.items.len > 0", .{slot.slot})
        else
            try std.fmt.allocPrint(a, "{s} != null", .{slot.slot});
        return @as(?[]const u8, try std.fmt.allocPrint(a, "@as({s}, if ({s}) {s} else null)", .{ target.zig, cond, slot.tramp }));
    }
    return slot.tramp;
}

fn emitExternVararg(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    if (isNullLiteral(arg)) return "@as(?*anyopaque, null)";
    if (isStringLiteralExpr(arg)) return emitExpr(self, arg);
    const code = try emitExpr(self, arg);
    if (isIntLiteralExpr(arg)) return std.fmt.allocPrint(a, "@as(i32, {s})", .{code});

    const at = try self.valueType(arg);
    if (at.may_error) {
        return self.failAt(node, "native backend cannot pass an error union as an extern variadic argument", .{});
    }
    switch (at.kind) {
        .int => {
            const w = at.width orelse {
                return self.failAt(node, "native backend cannot promote extern variadic type '{s}'", .{at.display});
            };
            return switch (w) {
                .i8, .i16, .u8, .u16 => std.fmt.allocPrint(a, "@as(i32, @intCast({s}))", .{code}),
                .i32, .u32, .i64, .u64, .isize, .usize => code,
                else => code,
            };
        },
        .float => {
            const w = at.width orelse return code;
            if (w == .f32) return std.fmt.allocPrint(a, "@as(f64, @floatCast({s}))", .{code});
            return code;
        },
        .bool => return std.fmt.allocPrint(a, "@as(i32, @intCast({s}))", .{code}),
        .pointer => return code,
        .func => {
            if (arg.* == .primary and (arg.primary.kind == .identifier or arg.primary.kind == .register)) {
                const raw_name = arg.primary.name;
                const target_fn: ?[]const u8 = self.staticFnKeyForName(raw_name);
                if (target_fn) |fn_name| {
                    try self.c_callbacks_needed.put(fn_name, {});
                    const zig_fn = try self.fnName(fn_name);
                    return std.fmt.allocPrint(a, "lls_c_thunk_{s}", .{zig_fn});
                }
            }
            return code;
        },
        .optional => {
            const payload = at.payload orelse {
                return self.failAt(node, "native backend cannot pass optional extern variadic type '{s}'", .{at.display});
            };
            if (payload.kind == .pointer or payload.kind == .func) return code;
            return self.failAt(node, "native backend cannot pass optional extern variadic type '{s}'", .{at.display});
        },
        .string, .slice, .array => {
            return self.failAt(node, "cannot pass runtime string or slice '{s}' as an extern variadic argument; pass a string literal or c_str", .{at.display});
        },
        else => return self.failAt(node, "native backend cannot pass '{s}' as an extern variadic argument", .{at.display}),
    }
}

fn emitExternCall(
    self: *Emitter,
    node: *ast_mod.Node,
    c: *const ast_mod.Call,
    source_id: state_mod.DeclId,
) ![]const u8 {
    const a = self.arena.allocator();
    const ext = self.state.externs.get(source_id) orelse {
        return self.failAt(node, "native backend cannot resolve extern '{s}'", .{self.state.declName(source_id)});
    };
    const pending_start = self.c_callback_pending.items.len;
    const prev_mode = self.callback_mode;
    // Callback storage is classified *per parameter* by lifetime:
    // - a plain `@func` parameter is consumed synchronously by the callee
    //   and keeps the single-slot trampoline, valid for repeated
    //   invocation during the call and cleared afterwards;
    // - the `@spawn` builtin's `@task` parameter uses a one-shot FIFO
    //   queue: every pool enqueue runs the trampoline exactly once, so
    //   each registration's env must be consumed exactly once (a loop
    //   spawning per iteration queues one env per iteration);
    // - any other escaping `@task` parameter gets a persistent
    //   latest-registration slot: `@task` promises escaping lifetime,
    //   not one-shot delivery, so repeated C invocations (signal
    //   handlers, destroy notifiers) keep reaching the closure.
    const is_spawn_builtin = std.mem.eql(u8, ext.source_name, state_mod.builtin_spawn_name) or std.mem.eql(u8, ext.source_name, "spawn") or std.mem.eql(u8, ext.symbol, "spawn");
    var args: std.ArrayList([]const u8) = .empty;
    for (c.args, 0..) |arg, i| {
        if (i < ext.params.len) {
            self.callback_mode = if (!state_mod.ctypeIsEscapingTask(ext.params[i].ctype))
                .sync
            else if (is_spawn_builtin)
                .queue
            else
                .persistent;
            try args.append(a, try emitExternFixedArg(self, node, arg, ext.params[i].ctype));
        } else {
            self.callback_mode = .sync;
            try args.append(a, try emitExternVararg(self, node, arg));
        }
    }
    const symbol = try self.zigIdentifier(ext.symbol);
    const call = try std.fmt.allocPrint(a, "{s}({s})", .{ symbol, try std.mem.join(a, ", ", args.items) });

    self.callback_mode = prev_mode;
    if (self.c_callback_pending.items.len == pending_start) return call;
    // A closure argument is only reachable through its slot while this call
    // runs, so the slot is filled immediately before and cleared afterwards.
    self.counter += 1;
    const id = self.counter;
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(a, "lls_cb_blk_{d}: {{\n", .{id});
    for (self.c_callback_pending.items[pending_start..]) |p| {
        switch (p.mode) {
            .queue => {
                // One-shot spawn registration: enqueue the env for FIFO
                // consumption by exactly one trampoline invocation.
                try buf.print(a, "    while (!{s}_mtx.tryLock()) std.Thread.yield() catch {{}};\n", .{p.slot});
                try buf.print(a, "    {s}.append(std.heap.page_allocator, {s}) catch {{}};\n", .{ p.slot, p.value });
                try buf.print(a, "    {s}_mtx.unlock();\n", .{p.slot});
            },
            .persistent => {
                // Escaping `@task` registration: latest registration wins
                // and stays installed for the callback's declared
                // lifetime; invocations read it without consuming.
                try buf.print(a, "    while (!{s}_mtx.tryLock()) std.Thread.yield() catch {{}};\n", .{p.slot});
                try buf.print(a, "    {s} = {s};\n", .{ p.slot, p.value });
                try buf.print(a, "    {s}_mtx.unlock();\n", .{p.slot});
            },
            .sync => {
                try buf.print(a, "    {s} = {s};\n", .{ p.slot, p.value });
                // Synchronous slots are cleared after the call (per-slot
                // classification, not per-extern): the closure env is only
                // reachable through the slot while the call runs.
                try buf.print(a, "    defer if ({s}) |cb| {{ if (cb.env != null) {s} = null; }};\n", .{ p.slot, p.slot });
            },
        }
    }
    self.c_callback_pending.shrinkRetainingCapacity(pending_start);
    const is_void = blk: {
        const vt = self.valueType(node) catch break :blk false;
        break :blk vt.kind == .void;
    };
    if (is_void) {
        try buf.print(a, "    {s};\n    break :lls_cb_blk_{d} {{}};\n}}", .{ call, id });
    } else {
        try buf.print(a, "    break :lls_cb_blk_{d} {s};\n}}", .{ id, call });
    }
    return buf.items;
}

pub fn emitCall(self: *Emitter, node: *ast_mod.Node, c: *const ast_mod.Call) anyerror![]const u8 {
    const a = self.arena.allocator();

    if (self.state.type_call_results.get(node)) |disp| {
        // Render from IR when available: the cached string keeps the qualified
        // binder key (`module.lls::T`) for re-parsing in type positions, but a
        // type used as a value must print under its short name.
        if (self.state.type_call_ir_results.get(node)) |t| {
            return self.zigString(try ir.displayTypeAlloc(a, &self.state.decls, t));
        }
        return self.zigString(disp);
    }

    if (self.state.extern_calls.get(node)) |extern_name| {
        return emitExternCall(self, node, c, extern_name);
    }

    if (try intrinsics_mod.tryTypeCastCall(self.state, c)) |_| {
        const target = try self.valueType(node);
        return emitStrongCoercion(self, c.args[0], target);
    }

    if (c.callee.* == .primary and std.mem.startsWith(u8, c.callee.primary.name, "@")) {
        const intrinsic = c.callee.primary.name;
        if (std.mem.eql(u8, intrinsic, "@asm")) {
            if (c.inline_asm != null) return emitExtendedAsm(self, node, c);
            if (c.args.len != 1) return self.failAt(node, "@asm expects 1 argument", .{});
            const template = c.args[0];
            if (template.* != .literal or template.literal.literal_type != .string) {
                return self.failAt(template, "@asm expects a string literal template", .{});
            }
            return std.fmt.allocPrint(a, "asm volatile ({s})", .{
                try self.zigString(template.literal.value),
            });
        }
        if (std.mem.eql(u8, intrinsic, "@isError")) {
            if (c.args.len != 1) return self.failAt(node, "@isError expects 1 argument", .{});
            const t = try self.valueType(c.args[0]);
            if (t.may_error and t.kind != .error_value) {
                self.counter += 1;
                const id = self.counter;
                const res_name = try std.fmt.allocPrint(a, "lls_iseres_{d}", .{id});
                return std.fmt.allocPrint(a,
                    \\@intFromBool(blk: {{
                    \\    const {s}: {s} = {s};
                    \\    break :blk switch ({s}) {{ .ok => false, .err => true }};
                    \\}})
                , .{ res_name, t.zig, try emitExpr(self, c.args[0]), res_name });
            }
            const has_effects = exprHasEffects(c.args[0]);
            if (t.kind == .error_value) {
                if (!has_effects) return "1";
                return std.fmt.allocPrint(a, "@intFromBool(blk: {{ _ = {s}; break :blk true; }})", .{try emitExpr(self, c.args[0])});
            }
            if (t.kind == .void or t.kind == .null_value) return "0";
            if (!has_effects) return "0";
            return std.fmt.allocPrint(a, "@intFromBool(blk: {{ _ = {s}; break :blk false; }})", .{try emitExpr(self, c.args[0])});
        }
        if (std.mem.eql(u8, intrinsic, "@new")) {
            return self.failAt(
                node,
                "@new is removed; allocate with std/mem (`alloc.create(a, T)`, `alloc_slice`, `Buffer`)",
                .{},
            );
        }
        if (std.mem.eql(u8, intrinsic, "@addrOf")) {
            if (c.args.len != 1) return self.failAt(node, "@addrOf expects 1 argument", .{});
            const ptr = try addrOfPointerCode(self, node, c.args[0]);
            return std.fmt.allocPrint(a, "@as(i64, @intCast(@intFromPtr({s})))", .{ptr});
        }
        if (std.mem.eql(u8, intrinsic, "@typeOf")) {
            if (c.args.len != 1) return self.failAt(node, "@typeOf expects 1 argument", .{});
            // Prefer the recorded IR (short display): the string cache may hold
            // the qualified binder key (`module.lls::T`) written by the generic
            // recorder, which must never surface as a type's printed name.
            const disp = if (self.recordedType(node)) |t|
                try ir.displayTypeAlloc(a, &self.state.decls, t)
            else
                cleanTypeOfDisplay(self.state.type_of_results.get(node) orelse "unknown");
            return self.zigString(disp);
        }
        if (std.mem.eql(u8, intrinsic, "@targetArch")) {
            if (c.args.len != 0) return self.failAt(node, "@targetArch expects 0 arguments", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{self.state.targetArchTag()});
        }
        if (std.mem.eql(u8, intrinsic, "@targetOs")) {
            if (c.args.len != 0) return self.failAt(node, "@targetOs expects 0 arguments", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{self.state.targetOsTag()});
        }
        if (std.mem.eql(u8, intrinsic, "@targetFamily")) {
            if (c.args.len != 0) return self.failAt(node, "@targetFamily expects 0 arguments", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{self.state.targetFamilyTag()});
        }
        if (std.mem.eql(u8, intrinsic, "@targetBits")) {
            if (c.args.len != 0) return self.failAt(node, "@targetBits expects 0 arguments", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{self.state.target_bits});
        }
        if (std.mem.eql(u8, intrinsic, "@targetTriple")) {
            if (c.args.len != 0) return self.failAt(node, "@targetTriple expects 0 arguments", .{});
            return self.zigString(self.state.target_triple);
        }
        if (std.mem.eql(u8, intrinsic, "@sizeOf")) {
            if (c.args.len != 1) return self.failAt(node, "@sizeOf expects 1 argument", .{});
            if (self.state.size_of_results.get(node)) |size| {
                return std.fmt.allocPrint(a, "@as(i64, {d})", .{size});
            }
            return self.failAt(node, "native backend cannot determine @sizeOf statically", .{});
        }
        if (std.mem.eql(u8, intrinsic, "@sendable")) {
            if (c.args.len != 1) return self.failAt(node, "@sendable expects 1 argument", .{});
            if (self.state.sendable_results.get(node)) |ok| {
                return std.fmt.allocPrint(a, "@as(u1, {s})", .{if (ok) "1" else "0"});
            }
            return self.failAt(node, "native backend cannot determine @sendable statically", .{});
        }
        if (std.mem.eql(u8, intrinsic, "@spawn")) {
            if (c.args.len != 1) return self.failAt(node, "@spawn expects 1 argument", .{});
            // Recorded by the front end as the builtin spawn extern; fall back
            // to that constant so no library declaration is ever consulted.
            const spawn_id = self.state.extern_calls.get(node) orelse
                try self.state.externDeclId(state_mod.builtin_spawn_name);
            return emitExternCall(self, node, c, spawn_id);
        }
        if (std.mem.eql(u8, intrinsic, "@alignOf")) {
            if (c.args.len != 1) return self.failAt(node, "@alignOf expects 1 argument", .{});
            if (self.state.align_of_results.get(node)) |al| {
                return std.fmt.allocPrint(a, "@as(i64, {d})", .{al});
            }
            return self.failAt(node, "native backend cannot determine @alignOf statically", .{});
        }
        if (std.mem.eql(u8, intrinsic, "@zeroed")) {
            if (c.args.len != 1) return self.failAt(node, "@zeroed expects 1 argument", .{});
            if (self.state.zeroed_results.get(node) == null) {
                return self.failAt(node, "native backend cannot determine the @zeroed type", .{});
            }
            return emitZeroed(self, node, try self.valueType(node));
        }
        if (std.mem.eql(u8, intrinsic, "@uninit")) {
            if (c.args.len != 1) return self.failAt(node, "@uninit expects 1 argument", .{});
            if (self.state.uninit_results.get(node) == null) {
                return self.failAt(node, "native backend cannot determine the @uninit type", .{});
            }
            const vt = try self.valueType(node);
            return std.fmt.allocPrint(a, "@as({s}, undefined)", .{vt.zig});
        }
        if (std.mem.eql(u8, intrinsic, "@nameOf")) {
            if (c.args.len != 1) return self.failAt(node, "@nameOf expects 1 argument", .{});
            const plan = self.state.name_of_plans.get(node) orelse {
                return self.failAt(node, "native backend cannot resolve @nameOf", .{});
            };
            return switch (plan) {
                .fold => |spelling| self.zigString(spelling),
                .decl_name => |spelling| self.zigString(spelling),
                .error_code => std.fmt.allocPrint(a, "({s}).message", .{try errorOperandCode(self, c.args[0])}),
                .enum_type => |ename| emitNameOfEnum(self, node, ename, c.args[0]),
            };
        }
        if (std.mem.eql(u8, intrinsic, "@fieldCount")) {
            if (c.args.len != 1) return self.failAt(node, "@fieldCount expects 1 argument", .{});
            const n = self.state.field_count_results.get(node) orelse
                return self.failAt(node, "native backend cannot determine @fieldCount statically", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{n});
        }
        if (std.mem.eql(u8, intrinsic, "@fieldName")) {
            if (c.args.len != 2) return self.failAt(node, "@fieldName expects 2 arguments", .{});
            const field_name = self.state.field_name_results.get(node) orelse
                return self.failAt(node, "native backend cannot determine @fieldName statically", .{});
            return self.zigString(field_name);
        }
        if (std.mem.eql(u8, intrinsic, "@fieldOffset")) {
            if (c.args.len != 2) return self.failAt(node, "@fieldOffset expects 2 arguments", .{});
            const offset = self.state.field_offset_results.get(node) orelse
                return self.failAt(node, "native backend cannot determine @fieldOffset statically", .{});
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{offset});
        }
        if (std.mem.eql(u8, intrinsic, "@fieldType")) {
            if (c.args.len != 2) return self.failAt(node, "@fieldType expects 2 arguments", .{});
            const disp = self.state.type_call_results.get(node) orelse
                return self.failAt(node, "native backend cannot resolve @fieldType statically", .{});
            return self.zigString(disp);
        }
        if (std.mem.eql(u8, intrinsic, "@as")) {
            if (c.args.len != 2) return self.failAt(node, "@as expects 2 arguments", .{});
            const target = try self.valueType(node);
            if (target.kind == .other or target.kind == .void) {
                return self.failAt(node, "native backend does not support @as to '{s}'", .{target.display});
            }
            return emitStrongCoercion(self, c.args[1], target);
        }
        if (std.mem.eql(u8, intrinsic, "@interpolate")) {
            // Template lowering: stringify every piece and join into one
            // frame-backed slice via the runtime formatter.
            const codes = try a.alloc([]const u8, c.args.len);
            for (c.args, 0..) |arg, i| codes[i] = try emitExpr(self, arg);
            return std.fmt.allocPrint(a, "(try rt.print.interpolate(ctx, .{{ {s} }}))", .{
                try std.mem.join(a, ", ", codes),
            });
        }
        if (std.mem.eql(u8, intrinsic, "@sliceOf")) {
            if (c.args.len != 2) return self.failAt(node, "@sliceOf expects 2 arguments", .{});
            const target = try self.valueType(node);
            const elem = target.elem orelse return self.failAt(node, "@sliceOf result has no element type", .{});
            const at = try self.valueType(c.args[0]);
            var ptr_t = at;
            var unwrap = false;
            if (ptr_t.kind == .optional and ptr_t.payload != null and ptr_t.payload.?.kind == .pointer) {
                ptr_t = ptr_t.payload.?.*;
                unwrap = true;
            }
            if (ptr_t.kind != .pointer) return self.failAt(node, "@sliceOf expects a pointer operand", .{});
            self.counter += 1;
            const id = self.counter;
            const p_name = try std.fmt.allocPrint(a, "lls_sp_{d}", .{id});
            const n_name = try std.fmt.allocPrint(a, "lls_sn_{d}", .{id});
            const ptr_code = try emitExpr(self, c.args[0]);
            const count_code = try emitExpr(self, c.args[1]);
            const stored = if (unwrap)
                try std.fmt.allocPrint(a, "{s}.?", .{ptr_code})
            else
                ptr_code;
            const label = try std.fmt.allocPrint(a, "lls_sp_blk_{d}", .{id});
            return std.fmt.allocPrint(a,
                \\{s}: {{
                \\    const {s} = {s};
                \\    const {s}: usize = @intCast({s});
                \\    break :{s} @as([*]{s}, @ptrCast({s}))[0..{s}];
                \\}}
            , .{ label, p_name, stored, n_name, count_code, label, elem.zig, p_name, n_name });
        }
        if (std.mem.eql(u8, intrinsic, "@bytesOf")) {
            if (c.args.len != 1) return self.failAt(node, "@bytesOf expects 1 argument", .{});
            const src = try self.valueType(c.args[0]);
            if (src.kind != .slice and src.kind != .string and src.kind != .array) {
                return self.failAt(node, "@bytesOf expects a slice or array, got '{s}'", .{src.display});
            }
            const elem = src.elem orelse return self.failAt(node, "@bytesOf: buffer has no element type", .{});
            self.counter += 1;
            const id = self.counter;
            const s_name = try std.fmt.allocPrint(a, "lls_bs_{d}", .{id});
            const label = try std.fmt.allocPrint(a, "lls_bs_blk_{d}", .{id});
            const item_ptr = if (src.is_const) "[*]const u8" else "[*]u8";
            if (src.kind == .array) {
                // A fixed array is a value, so its bytes are borrowed by
                // addressing the storage rather than reading the array out.
                return std.fmt.allocPrint(a,
                    \\{s}: {{
                    \\    const {s} = {s};
                    \\    break :{s} @as({s}, @ptrCast({s}))[0 .. {s}.len * @sizeOf({s})];
                    \\}}
                , .{ label, s_name, try emitAddressOf(self, node, c.args[0]), label, item_ptr, s_name, s_name, elem.zig });
            }
            return std.fmt.allocPrint(a,
                \\{s}: {{
                \\    const {s} = {s};
                \\    break :{s} @as({s}, @ptrCast({s}.ptr))[0 .. {s}.len * @sizeOf({s})];
                \\}}
            , .{ label, s_name, try emitExpr(self, c.args[0]), label, item_ptr, s_name, s_name, elem.zig });
        }
        if (std.mem.eql(u8, intrinsic, "@fail")) {
            return self.failAt(node, "@fail is compile-time only and should not reach emission", .{});
        }
        if (std.mem.eql(u8, intrinsic, "@memcpy")) {
            if (c.args.len != 2) return self.failAt(node, "@memcpy expects 2 arguments", .{});
            const dst = try self.valueType(c.args[0]);
            const src = try self.valueType(c.args[1]);
            if (dst.kind != .slice and dst.kind != .array) {
                return self.failAt(node, "@memcpy expects a slice or array destination, got '{s}'", .{dst.display});
            }
            if (src.kind != .slice and src.kind != .array) {
                return self.failAt(node, "@memcpy expects a slice or array source, got '{s}'", .{src.display});
            }
            self.counter += 1;
            const id = self.counter;
            return std.fmt.allocPrint(a,
                \\(lls_mc_blk_{d}: {{
                \\    const lls_mc_dst_{d} = {s};
                \\    const lls_mc_src_{d} = {s};
                \\    if (lls_mc_dst_{d}.len != lls_mc_src_{d}.len) return rt.failMsg("@memcpy: destination and source lengths differ");
                \\    @memcpy(lls_mc_dst_{d}, lls_mc_src_{d});
                \\    break :lls_mc_blk_{d} {{}};
                \\}})
            , .{
                id,
                id, try emitBufferOperand(self, node, c.args[0], dst),
                id, try emitBufferOperand(self, node, c.args[1], src),
                id, id,
                id, id,
                id,
            });
        }
        if (std.mem.eql(u8, intrinsic, "@memset")) {
            if (c.args.len != 2) return self.failAt(node, "@memset expects 2 arguments", .{});
            const dst = try self.valueType(c.args[0]);
            if (dst.kind != .slice and dst.kind != .array) {
                return self.failAt(node, "@memset expects a slice or array, got '{s}'", .{dst.display});
            }
            const elem = (dst.elem orelse return self.failAt(node, "@memset: buffer has no element type", .{})).*;
            self.counter += 1;
            const id = self.counter;
            return std.fmt.allocPrint(a,
                \\(lls_ms_blk_{d}: {{
                \\    const lls_ms_dst_{d} = {s};
                \\    @memset(lls_ms_dst_{d}, {s});
                \\    break :lls_ms_blk_{d} {{}};
                \\}})
            , .{
                id,
                id, try emitBufferOperand(self, node, c.args[0], dst),
                id, try emitValueCoerced(self, c.args[1], elem),
                id,
            });
        }
        if (std.mem.eql(u8, intrinsic, "@fromBytes")) {
            if (c.args.len != 2) return self.failAt(node, "@fromBytes expects 2 arguments", .{});
            const target = try self.valueType(node);
            const elem = target.elem orelse return self.failAt(node, "@fromBytes result has no element type", .{});
            self.counter += 1;
            const id = self.counter;
            const b_name = try std.fmt.allocPrint(a, "lls_fb_{d}", .{id});
            const code = try emitExpr(self, c.args[1]);
            const byte_ptr = if (target.is_const) "[]const u8" else "[]u8";
            const item_ptr = if (target.is_const) "[*]const" else "[*]";
            const label = try std.fmt.allocPrint(a, "lls_fb_blk_{d}", .{id});
            return std.fmt.allocPrint(a,
                \\{s}: {{
                \\    const {s}: {s} = {s};
                \\    if ({s}.len % @sizeOf({s}) != 0) std.debug.panic("@fromBytes: byte slice is not a whole number of records", .{{}});
                \\    break :{s} @as({s} {s}, @ptrCast(@alignCast({s}.ptr)))[0 .. {s}.len / @sizeOf({s})];
                \\}}
            , .{ label, b_name, byte_ptr, code, b_name, elem.zig, label, item_ptr, elem.zig, b_name, b_name, elem.zig });
        }
        if (std.mem.eql(u8, intrinsic, "@ptrFromInt")) {
            if (c.args.len != 2) return self.failAt(node, "@ptrFromInt expects 2 arguments", .{});
            const target = try self.valueType(node);
            const addr_code = try emitExpr(self, c.args[1]);
            return std.fmt.allocPrint(a, "@as({s}, @ptrFromInt(@as(usize, @intCast({s}))))", .{ target.zig, addr_code });
        }
        if (std.mem.eql(u8, intrinsic, "len")) {
            if (c.args.len != 1) return self.failAt(node, "len expects 1 argument", .{});
            const at = try self.valueType(c.args[0]);
            if (at.kind != .string and at.kind != .slice and at.kind != .array) {
                return self.failAt(node, "native backend cannot take the length of '{s}'", .{at.display});
            }
            return std.fmt.allocPrint(a, "@as(i64, @intCast(({s}).len))", .{try emitExpr(self, c.args[0])});
        }
        return self.failAt(node, "native backend does not support intrinsic '{s}'", .{intrinsic});
    }

    if (c.callee.* == .member) {
        // Module exports resolve by static path; struct methods by receiver type.
        if (try emitModuleCall(self, node, c)) |code| return code;
        if (try emitMethodCall(self, node, c)) |code| return code;
    }

    // A closure literal may be called on the spot (`(@func (x: int) { … })(1)`);
    // its target is registered by the binding analysis like any other closure.
    // A function-valued field (`counter.increment()`) is not a method, and an
    // element (`handlers[0]()`) is not a name, so both fall through to the
    // function-value call path below.
    if (c.callee.* != .primary and c.callee.* != .call and
        c.callee.* != .function_decl and c.callee.* != .member and
        c.callee.* != .index)
    {
        return self.failAt(node, "native backend only supports direct function calls", .{});
    }
    // A `.call` callee is a devirtualized function call (`f()()`), recorded in
    // `state.call_targets`; it has no builtin name.
    const callee: []const u8 = if (c.callee.* == .primary) c.callee.primary.name else "";

    if (std.mem.eql(u8, callee, "panic")) {
        if (c.args.len != 1) return self.failAt(node, "panic expects 1 argument", .{});
        const at = try self.valueType(c.args[0]);
        if (at.may_error and at.kind != .error_value) {
            return self.failAt(c.args[0], "panic does not accept an error union; unwrap with '?' or '@isError' first", .{});
        }
        const arg = try emitExpr(self, c.args[0]);
        const msg = if (at.kind == .error_value)
            try std.fmt.allocPrint(a, "({s}).message", .{arg})
        else
            arg;
        // Statement form becomes `return rt.io.panicMsg(...);` via emitExprStatement /
        // emitReturnValue for `: never`.
        return std.fmt.allocPrint(a, "return rt.io.panicMsg({s})", .{msg});
    }

    if (std.mem.eql(u8, callee, "assert")) {
        if (c.args.len < 1 or c.args.len > 2) return self.failAt(node, "assert expects 1 or 2 arguments", .{});
        // The typechecker already requires a boolean condition, but re-confirm
        // here so emitExpr is robust when called directly.
        const cond_t = try self.valueType(c.args[0]);
        if (cond_t.kind != .bool) {
            return self.failAt(c.args[0], "assert condition must be boolean, got '{s}'", .{cond_t.display});
        }
        const cond_code = try stmt_mod.emitBoolCondition(self, c.args[0], "assert");
        const panic_call = blk: {
            if (c.args.len == 2) {
                const msg_code = try emitExpr(self, c.args[1]);
                break :blk try std.fmt.allocPrint(a, "rt.io.panicMsg(\"assertion failed: \" ++ {s})", .{msg_code});
            }
            break :blk "rt.io.panicMsg(\"assertion failed\")";
        };
        // `assert` lowers to a complete `if (!cond) return ...;` statement.
        // emitExprStatement prints it without appending another semicolon.
        return try std.fmt.allocPrint(a, "if (!{s}) return {s};", .{cond_code, panic_call});
    }

    if (std.mem.eql(u8, callee, "print")) {
        var args_buf: std.ArrayList([]const u8) = .empty;
        for (c.args) |arg| {
            if (arg.* == .call and arg.call.callee.* == .primary and
                std.mem.eql(u8, arg.call.callee.primary.name, "@addrOf"))
            {
                if (arg.call.args.len != 1) return self.failAt(arg, "@addrOf expects 1 argument", .{});
                const ptr = try addrOfPointerCode(self, arg, arg.call.args[0]);
                try args_buf.append(a, try std.fmt.allocPrint(a, "rt.print.Addr{{ .value = @intFromPtr({s}) }}", .{ptr}));
                continue;
            }
            const at = try self.valueType(arg);
            if (at.kind == .func) {
                return self.failAt(arg, "cannot materialize function value at runtime", .{});
            }
            if (at.kind == .struct_ or
                (at.kind == .pointer and at.payload != null and at.payload.?.kind == .struct_))
            {
                var object = try emitExpr(self, arg);
                if (at.kind == .pointer) {
                    object = try std.fmt.allocPrint(a, "({s}).*", .{object});
                }
                _ = (try self.structInfoForValType(arg, at)) orelse {
                    return self.failAt(arg, "native backend cannot resolve struct type '{s}'", .{at.display});
                };
                try args_buf.append(a, object);
                continue;
            }
            // Pointers are not printable values — require an explicit `*ptr`
            // (or `@addrOf` above). Do not auto-deref; that would hide the load.
            if (at.kind == .pointer) {
                return self.failAt(arg, "cannot print pointer type '{s}'; use * to load the pointee", .{at.display});
            }
            if (at.kind == .null_value) {
                try args_buf.append(a, std.fmt.allocPrint(a, "@as(?u8, {s})", .{try emitExpr(self, arg)}) catch unreachable);
                continue;
            }
            // `print` supplies the runtime type. A folded enum tag, comparison,
            // or numeric literal is otherwise a Zig `comptime_int` / `comptime_float`.
            const raw = try emitStrongCoercion(self, arg, at);
            if (at.kind == .int or at.kind == .float or at.kind == .bool) {
                const zig_ty = if (std.mem.eql(u8, at.zig, "bool")) "u1" else at.zig;
                try args_buf.append(a, try std.fmt.allocPrint(a, "@as({s}, {s})", .{ zig_ty, raw }));
            } else {
                try args_buf.append(a, raw);
            }
        }
        const args_joined = try std.mem.join(a, ", ", args_buf.items);
        return std.fmt.allocPrint(a, "(try rt.print.print(ctx, .{{{s}}}))", .{args_joined});
    }

    if (std.mem.eql(u8, callee, "len")) {
        if (c.args.len != 1) return self.failAt(node, "len expects 1 argument", .{});
        var at = try self.valueType(c.args[0]);
        var operand = try emitExpr(self, c.args[0]);
        if (at.kind == .pointer) {
            const payload = at.payload orelse return self.failAt(node, "native backend cannot determine the pointee type of '{s}'", .{at.display});
            at = payload.*;
            operand = try std.fmt.allocPrint(a, "({s}).*", .{operand});
        }
        if (at.may_error) {
            return self.failAt(c.args[0], "error-union len argument must be handled with '?' first", .{});
        }
        if (at.kind != .string and at.kind != .slice and at.kind != .array) {
            return self.failAt(node, "native backend cannot take the length of '{s}'", .{at.display});
        }
        return std.fmt.allocPrint(a, "@as(i64, @intCast(({s}).len))", .{operand});
    }

    const closure_target = if (self.state.call_targets.get(node)) |t|
        t.closure_id
    else if (self.state.call_targets.get(c.callee)) |t|
        t.closure_id
    else
        null;

    if (closure_target) |cid| {
        var cinfo_opt: ?state_mod.ClosureInfo = null;
        var cit = self.state.closures.valueIterator();
        while (cit.next()) |cinfo| {
            if (cinfo.id == cid) {
                cinfo_opt = cinfo.*;
                break;
            }
        }
        if (cinfo_opt) |cinfo| {
            const r_args = self.runtimeArgs(node, c);
            const args_joined = try emitFuncValueArgList(self, node, c.callee, r_args);
            if (cinfo.captures.len == 0) {
                return if (args_joined.len == 0)
                    try std.fmt.allocPrint(a, "(try lls_closure_fn_{d}(ctx, @as(?*anyopaque, null)))", .{cid})
                else
                    try std.fmt.allocPrint(a, "(try lls_closure_fn_{d}(ctx, @as(?*anyopaque, null), {s}))", .{ cid, args_joined });
            }

            // A closure declared in a statement seeds its stack environment when
            // the declaration runs; one created and called in a single expression
            // (an immediately invoked closure) has no declaration to do that, so
            // seed it here, right before the call.
            var fields_buf: std.ArrayList([]const u8) = .empty;
            for (cinfo.captures) |cap| {
                const resolved = try self.lookupBinding(node, cap.name);
                const field_code = if (cap.is_mutated)
                    try std.fmt.allocPrint(a, ".{s} = @constCast(&({s}))", .{ cap.name, resolved.zig_name })
                else
                    try std.fmt.allocPrint(a, ".{s} = {s}", .{ cap.name, resolved.zig_name });
                try fields_buf.append(a, field_code);
            }
            const fields_joined = try std.mem.join(a, ", ", fields_buf.items);
            const seeded_call = if (args_joined.len == 0)
                try std.fmt.allocPrint(a, "(try lls_closure_fn_{d}(ctx, @as(?*anyopaque, @ptrCast(&lls_env_stack_{d}))))", .{ cid, cid })
            else
                try std.fmt.allocPrint(a, "(try lls_closure_fn_{d}(ctx, @as(?*anyopaque, @ptrCast(&lls_env_stack_{d})), {s}))", .{ cid, cid, args_joined });
            self.counter += 1;
            const label = try std.fmt.allocPrint(a, "lls_closure_call_{d}", .{self.counter});
            return try std.fmt.allocPrint(a, "{s}: {{ lls_env_stack_{d} = .{{ {s} }}; break :{s} {s}; }}", .{ label, cid, fields_joined, label, seeded_call });
        }
    }

    // A primary callee bound in the local environment (parameter, local,
    // capture, or module-level value) is a function-value call. It must
    // never be re-resolved through the program-wide name tables below:
    // `fn_aliases` is keyed by bare name, so an unrelated same-named local
    // alias in another function (e.g. `$f = add;` in a test) would hijack
    // the call and emit this site calling the wrong function entirely.
    // Direct calls the front end vetted are already recorded in
    // `call_targets` (consulted first); reaching the name-table fallback
    // with a local binding means a genuine value call.
    const callee_shadowed = c.callee.* == .primary and self.bindingShadowsName(c.callee.primary.name);
    const callee_fn_key = if (c.callee.* == .primary) self.localFnKey(c.callee.primary.name) else null;

    var target_name: ?[]const u8 = null;
    if (self.state.call_targets.get(node)) |t| {
        target_name = t.key;
    } else if (self.state.call_targets.get(c.callee)) |t| {
        target_name = t.key;
    } else if (self.state.generic_calls.get(node)) |gc| {
        target_name = gc.instance;
    } else if (callee_fn_key) |fk| {
        // Local alias binding (`$f = add;`): devirtualize through the
        // binding's own key, resolved in this scope — never `fn_aliases`
        // by bare name.
        target_name = fk;
    } else if (c.callee.* == .primary and !callee_shadowed and self.state.hasFuncExact(c.callee.primary.name)) {
        target_name = c.callee.primary.name;
    } else if (c.callee.* == .primary and !callee_shadowed and self.state.fn_aliases.get(c.callee.primary.name) != null) {
        target_name = self.state.fn_aliases.get(c.callee.primary.name);
    }
    if (target_name) |name| {
        if (self.reach) |r| {
            if (!r.isFunctionReachable(name)) {
                return self.failAt(node, "internal: function '{s}' not marked reachable", .{name});
            }
        }

        var args_buf: std.ArrayList([]const u8) = .empty;
        const r_args = self.runtimeArgs(node, c);
        try emitCallArguments(self, node, name, r_args, 0, &args_buf);
        const args_joined = try std.mem.join(a, ", ", args_buf.items);
        const zig_fn = try self.fnName(name);

        if (c.callee.* == .call) {
            self.counter += 1;
            const cid = self.counter;
            const callee_code = try emitExpr(self, c.callee);
            if (args_joined.len == 0) {
                return std.fmt.allocPrint(a, "lls_call_{d}: {{ _ = {s}; break :lls_call_{d} (try {s}(ctx)); }}", .{ cid, callee_code, cid, zig_fn });
            }
            return std.fmt.allocPrint(a, "lls_call_{d}: {{ _ = {s}; break :lls_call_{d} (try {s}(ctx, {s})); }}", .{ cid, callee_code, cid, zig_fn, args_joined });
        }

        if (args_joined.len == 0) {
            return std.fmt.allocPrint(a, "(try {s}(ctx))", .{zig_fn});
        }
        return std.fmt.allocPrint(a, "(try {s}(ctx, {s}))", .{ zig_fn, args_joined });
    }

    const callee_vt = self.valueType(c.callee) catch null;
    if (callee_vt != null and callee_vt.?.kind == .func) {
        const r_args = self.runtimeArgs(node, c);
        const args_joined = try emitFuncValueArgList(self, node, c.callee, r_args);
        const callee_expr = try emitExpr(self, c.callee);

        if (std.mem.indexOf(u8, callee_vt.?.zig, "callconv(.c)") != null) {
            self.counter += 1;
            const cid = self.counter;
            const label = try std.fmt.allocPrint(a, "lls_cfptr_{d}", .{cid});
            if (args_joined.len == 0) {
                return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} lls_f_{d}(); }}", .{ label, cid, callee_expr, label, cid });
            }
            return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} lls_f_{d}({s}); }}", .{ label, cid, callee_expr, label, cid, args_joined });
        }
        // A field or element that always holds the same closure calls that
        // closure's trampoline directly; the environment still arrives in the
        // aggregate, so no indirect call is needed.
        const agg_ref = switch (c.callee.*) {
            .member => self.state.closure_member_ids.get(c.callee),
            .index => self.state.closure_index_ids.get(c.callee),
            else => null,
        };
        if (agg_ref) |ref| {
            self.counter += 1;
            const cid = self.counter;
            const tramp = try std.fmt.allocPrint(a, "lls_closure_fn_{d}", .{ref.id});
            // An element read carries its own `blk:` (bounds check), so the
            // label must not be reused.
            const label = try std.fmt.allocPrint(a, "lls_agg_{d}", .{cid});
            if (args_joined.len == 0) {
                return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} (try {s}(ctx, lls_f_{d}.env)); }}", .{ label, cid, callee_expr, label, tramp, cid });
            }
            return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} (try {s}(ctx, lls_f_{d}.env, {s})); }}", .{ label, cid, callee_expr, label, tramp, cid, args_joined });
        }

        // A parameter that always receives the same closure calls that
        // closure's trampoline directly; the environment still arrives as the
        // value the caller built, so no indirect call is needed.
        if (c.callee.* == .primary and (c.callee.primary.kind == .identifier or c.callee.primary.kind == .register)) {
            const b = self.lookupBindingOptional(c.callee.primary.name);
            if (b != null and b.?.closure_id != null) {
                self.counter += 1;
                const cid = self.counter;
                const tramp = try std.fmt.allocPrint(a, "lls_closure_fn_{d}", .{b.?.closure_id.?});
                if (args_joined.len == 0) {
                    return std.fmt.allocPrint(a, "blk: {{ const lls_f_{d} = {s}; break :blk (try {s}(ctx, lls_f_{d}.env)); }}", .{ cid, callee_expr, tramp, cid });
                }
                return std.fmt.allocPrint(a, "blk: {{ const lls_f_{d} = {s}; break :blk (try {s}(ctx, lls_f_{d}.env, {s})); }}", .{ cid, callee_expr, tramp, cid, args_joined });
            }
        }
        self.counter += 1;
        const cid = self.counter;
        // The callee expression can carry its own `blk:` (an indexed or
        // bounds-checked read), so this wrapper needs a label of its own.
        const label = try std.fmt.allocPrint(a, "lls_fptr_{d}", .{cid});
        if (args_joined.len == 0) {
            return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} (try lls_f_{d}.call(ctx, lls_f_{d}.env)); }}", .{ label, cid, callee_expr, label, cid, cid });
        }
        return std.fmt.allocPrint(a, "{s}: {{ const lls_f_{d} = {s}; break :{s} (try lls_f_{d}.call(ctx, lls_f_{d}.env, {s})); }}", .{ label, cid, callee_expr, label, cid, cid, args_joined });
    }

    return self.failAt(node, "native backend cannot resolve function '{s}' (function values must be called directly)", .{callee});
}

fn emitExtendedAsm(self: *Emitter, node: *ast_mod.Node, c: *const ast_mod.Call) ![]const u8 {
    const spec = c.inline_asm orelse return self.failAt(node, "internal: missing @asm specification", .{});
    const result_type = try self.valueType(node);
    var buf: std.Io.Writer.Allocating = .init(self.arena.allocator());
    const writer = &buf.writer;

    try writer.writeAll(if (spec.is_volatile) "asm volatile (" else "asm (");
    try writer.writeAll(try self.zigString(spec.template));
    try writer.writeAll("\n    : ");
    for (spec.outputs, 0..) |output, i| {
        if (i > 0) try writer.writeAll(",\n      ");
        try writer.print("[{s}] {s} (", .{ output.name, try self.zigString(output.constraint) });
        if (output.return_type != null) {
            try writer.print("-> {s}", .{result_type.zig});
        } else {
            const arg_index = output.arg_index orelse {
                return self.failAt(node, "internal: missing @asm output target", .{});
            };
            try writer.writeAll(try stmt_mod.emitPlaceLvalue(self, c.args[arg_index]));
        }
        try writer.writeByte(')');
    }

    try writer.writeAll("\n    : ");
    for (spec.inputs, 0..) |input, i| {
        if (i > 0) try writer.writeAll(",\n      ");
        try writer.print("[{s}] {s} ({s})", .{
            input.name,
            try self.zigString(input.constraint),
            try emitExpr(self, c.args[input.arg_index]),
        });
    }

    try writer.writeAll("\n    : .{");
    for (spec.clobbers, 0..) |clobber, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.print(" .{s} = true", .{clobber});
    }
    if (spec.clobbers.len > 0) try writer.writeByte(' ');
    try writer.writeAll("})");
    return self.arena.allocator().dupe(u8, buf.writer.buffer[0..buf.writer.end]);
}

/// `mod.fn(args)` / `mod.sub.fn(args)` — emits a direct call to a module export.
fn emitModuleCall(self: *Emitter, node: *ast_mod.Node, c: *const ast_mod.Call) !?[]const u8 {
    const a = self.arena.allocator();
    const target = self.state.call_targets.get(node) orelse self.state.call_targets.get(c.callee) orelse return null;
    if (target.receiver_mode != .none) return null;
    const name = target.key;
    if (!self.state.hasFuncExact(name)) return null;
    if (self.reach) |r| {
        if (!r.isFunctionReachable(name)) {
            return self.failAt(node, "internal: function '{s}' not marked reachable", .{name});
        }
    }
    var args_buf: std.ArrayList([]const u8) = .empty;
    const r_args = self.runtimeArgs(node, c);
    try emitCallArguments(self, node, name, r_args, 0, &args_buf);
    const zig_fn = try self.fnName(name);
    if (args_buf.items.len == 0) {
        return try std.fmt.allocPrint(a, "(try {s}(ctx))", .{zig_fn});
    }
    return try std.fmt.allocPrint(a, "(try {s}(ctx, {s}))", .{ zig_fn, try std.mem.join(a, ", ", args_buf.items) });
}

/// `obj.method(args)` — resolves `Type::method` and emits a direct call with
/// the receiver prepended. Returns null when the callee is not a struct method
/// (fields and module exports fall through to the generic path).
fn emitMethodCall(self: *Emitter, node: *ast_mod.Node, c: *const ast_mod.Call) !?[]const u8 {
    const a = self.arena.allocator();
    const m = &c.callee.member;
    if (m.property.* != .primary) return null;
    const target = (self.methodTarget(c.callee) catch null) orelse return null;
    if (self.reach) |r| {
        if (!r.isFunctionReachable(target.key)) {
            return self.failAt(node, "internal: function '{s}' not marked reachable", .{target.key});
        }
    }

    var args_buf: std.ArrayList([]const u8) = .empty;
    switch (target.mode) {
        .none => {},
        .value => try args_buf.append(a, try emitExpr(self, m.object)),
        .pointer => {
            if (target.receiver_is_pointer) {
                try args_buf.append(a, try emitExpr(self, m.object));
            } else if (Emitter.isPlaceNode(m.object)) {
                // Locals are `const` in emitted Zig unless reassigned; the LLTS
                // const rules already rejected mutating a `@const` receiver, so
                // taking the address here is sound.
                const lvalue = try stmt_mod.emitPlaceLvalue(self, m.object);
                const needs_cast = switch (m.object.*) {
                    .primary => |p| if (p.kind == .identifier or p.kind == .register)
                        !(try self.lookupBinding(m.object, p.name)).is_zig_var
                    else
                        true,
                    else => true,
                };
                if (needs_cast) {
                    try args_buf.append(a, try std.fmt.allocPrint(a, "@constCast(&({s}))", .{lvalue}));
                } else {
                    try args_buf.append(a, try std.fmt.allocPrint(a, "&({s})", .{lvalue}));
                }
            } else {
                self.counter += 1;
                try args_buf.append(a, try std.fmt.allocPrint(
                    a,
                    "blk: {{ var lls_recv_{d} = {s}; break :blk &lls_recv_{d}; }}",
                    .{ self.counter, try emitExpr(self, m.object), self.counter },
                ));
            }
        },
    }
    const r_args = self.runtimeArgs(node, c);
    const param_offset: usize = if (target.mode == .none) 0 else 1;
    try emitCallArguments(self, node, target.key, r_args, param_offset, &args_buf);
    const zig_fn = try self.fnName(target.key);
    if (args_buf.items.len == 0) {
        return try std.fmt.allocPrint(a, "(try {s}(ctx))", .{zig_fn});
    }
    return try std.fmt.allocPrint(a, "(try {s}(ctx, {s}))", .{ zig_fn, try std.mem.join(a, ", ", args_buf.items) });
}

pub fn emitComparison(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary) ![]const u8 {
    const a = self.arena.allocator();
    const raw = try emitComparisonBool(self, node, b);
    // `bool` is an alias for `u1`. `@intFromBool` of a comptime-known
    // condition is a `comptime_int`, which `print` and other sinks reject.
    return std.fmt.allocPrint(a, "@as(u1, @intFromBool({s}))", .{raw});
}

fn intBitWidth(w: widths.Width) u8 {
    return switch (w.concrete()) {
        .u1 => 1,
        .i8, .u8 => 8,
        .i16, .u16 => 16,
        .i32, .u32 => 32,
        .i64, .u64 => 64,
        .isize, .usize => 64,
        .f32, .f64, .fsize => 0,
    };
}

/// Width both integer operands can be compared at without truncation. Null
/// when either side has no width or the signednesses differ; the checker
/// rejects mixed signed/unsigned ordering, so the caller keeps the i64 path as
/// a safety fallback.
fn commonIntWidth(lt: ValType, rt: ValType) ?widths.Width {
    const lw = lt.width orelse return null;
    const rw = rt.width orelse return null;
    const lc = lw.concrete();
    const rc = rw.concrete();
    if (lc.isUnsigned() != rc.isUnsigned()) return null;
    return if (intBitWidth(lw) >= intBitWidth(rw)) lw else rw;
}

fn emitComparisonBool(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary) ![]const u8 {
    const a = self.arena.allocator();
    const op = b.operator;
    if (self.state.type_eq_folds.get(b.left)) |same| {
        return if (same) "true" else "false";
    }
    const lt = try self.valueType(b.left);
    const rt = try self.valueType(b.right);
    const eq = std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=");
    if (lt.may_error or rt.may_error) {
        if (eq and lt.kind == .error_value and rt.kind == .error_value) {
            const base = try std.fmt.allocPrint(a, "rt.err.eq({s}, {s})", .{
                try errorOperandCode(self, b.left), try errorOperandCode(self, b.right),
            });
            return if (std.mem.eql(u8, op, "!=")) std.fmt.allocPrint(a, "(!{s})", .{base}) else base;
        }
        return self.failAt(node, "error-union operand must be handled with '?' first", .{});
    }

    if (eq) {
        const negate = std.mem.eql(u8, op, "!=");
        const lt_optional = lt.kind == .optional;
        const rt_optional = rt.kind == .optional;
        const lt_null = lt.kind == .null_value;
        const rt_null = rt.kind == .null_value;
        if ((lt_optional and rt_null) or (lt_null and rt_optional)) {
            const optional = if (lt_optional) b.left else b.right;
            return std.fmt.allocPrint(a, "({s} {s} null)", .{
                try emitExpr(self, optional),
                if (negate) "!=" else "==",
            });
        }
        if (lt_optional and rt_optional and std.mem.eql(u8, lt.zig, rt.zig)) {
            const base = try std.fmt.allocPrint(a, "({s} == {s})", .{
                try emitExpr(self, b.left), try emitExpr(self, b.right),
            });
            return if (negate) std.fmt.allocPrint(a, "(!{s})", .{base}) else base;
        }
        if (lt_null and rt_null) return if (negate) "false" else "true";
        if (lt.isByteSequence() and rt.isByteSequence()) {
            const l_expr = try emitExpr(self, b.left);
            const r_expr = try emitExpr(self, b.right);
            const left_slice = if (lt.kind == .array) try std.fmt.allocPrint(a, "({s})[0..]", .{l_expr}) else l_expr;
            const right_slice = if (rt.kind == .array) try std.fmt.allocPrint(a, "({s})[0..]", .{r_expr}) else r_expr;
            const base = try std.fmt.allocPrint(a, "rt.arith.eqStr({s}, {s})", .{
                left_slice, right_slice,
            });
            return if (negate) std.fmt.allocPrint(a, "(!{s})", .{base}) else base;
        }
        if (lt.kind == .bool and rt.kind == .bool) {
            // Both sides are `u1` bits, so compare them directly.
            const base = try std.fmt.allocPrint(a, "({s} {s} {s})", .{
                try emitExpr(self, b.left), if (negate) "!=" else "==", try emitExpr(self, b.right),
            });
            return base;
        }
        if (lt.kind == .int and rt.kind == .int) {
            const base = try std.fmt.allocPrint(a, "rt.arith.eqI64({s}, {s})", .{
                try emitI64Operand(self, b.left), try emitI64Operand(self, b.right),
            });
            return if (negate) std.fmt.allocPrint(a, "(!{s})", .{base}) else base;
        }
        if (lt.kind == .float and rt.kind == .float) {
            const l = try emitF64Operand(self, b.left);
            const r = try emitF64Operand(self, b.right);
            const base = try std.fmt.allocPrint(a, "rt.arith.eqF64({s}, {s})", .{ l, r });
            return if (negate) std.fmt.allocPrint(a, "(!{s})", .{base}) else base;
        }
        return self.failAt(node, "cannot compare '{s}' with '{s}'", .{ lt.display, rt.display });
    }

    if (lt.kind == .int and rt.kind == .int) {
        const prefix = switch (op[0]) {
            '<' => if (op.len == 1) "lt" else "le",
            '>' => if (op.len == 1) "gt" else "ge",
            else => return self.failAt(node, "unsupported comparison '{s}'", .{op}),
        };
        const l = try emitI64Operand(self, b.left);
        const r = try emitI64Operand(self, b.right);
        if (commonIntWidth(lt, rt)) |cw| {
            return std.fmt.allocPrint(a, "rt.arith.{s}Width(.{s}, {s}, {s})", .{
                prefix, @tagName(cw), l, r,
            });
        }
        return std.fmt.allocPrint(a, "rt.arith.{s}I64({s}, {s})", .{ prefix, l, r });
    }
    if (lt.kind == .float or rt.kind == .float) {
        const use_f32 = std.mem.eql(u8, lt.zig, "f32") and std.mem.eql(u8, rt.zig, "f32");
        const suffix: []const u8 = if (use_f32) "F32" else "F64";
        const prefix = switch (op[0]) {
            '<' => if (op.len == 1) "lt" else "le",
            '>' => if (op.len == 1) "gt" else "ge",
            else => return self.failAt(node, "unsupported comparison '{s}'", .{op}),
        };
        const fn_name = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, suffix });
        const l = if (use_f32) try emitF32Operand(self, b.left) else try emitF64Operand(self, b.left);
        const r = if (use_f32) try emitF32Operand(self, b.right) else try emitF64Operand(self, b.right);
        return std.fmt.allocPrint(a, "rt.arith.{s}({s}, {s})", .{ fn_name, l, r });
    }
    return self.failAt(node, "cannot order '{s}' and '{s}'", .{ lt.display, rt.display });
}

pub fn emitExpr(self: *Emitter, node: *ast_mod.Node) anyerror![]const u8 {
    switch (node.*) {
        .literal => |lit| return emitLiteral(self, node, lit),
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) {
                return self.failAt(node, "native backend does not support '{s}' operands", .{@tagName(p.kind)});
            }
            const resolved = try self.lookupBinding(node, p.name);
            if (resolved.ir_type) |bind_ir| {
                const bind_peeled = ir.peelDefined(bind_ir);
                if (bind_peeled == .union_) {
                    if (self.recordedType(node)) |rec_t| {
                        const rec_peeled = ir.peelDefined(rec_t);
                        // Error unions lower to `rt.err.Result(T)` (`.ok` /
                        // `.err`), not a user tagged union. Narrowed uses
                        // from `@isError(x)` / `@else` must project those
                        // fields — never `ensureUnionType` arm names. This
                        // applies even when the narrowed type is itself a
                        // union (e.g. an optional success arm of a combined
                        // optional+error union).
                        if (ir.isErrorUnion(bind_peeled)) {
                            if (!ir.typeEquals(rec_peeled, bind_peeled)) {
                                if (ir.isErrorArm(rec_peeled) or rec_peeled == .error_) {
                                    return std.fmt.allocPrint(self.arena.allocator(), "({s}.err)", .{resolved.zig_name});
                                }
                                return std.fmt.allocPrint(self.arena.allocator(), "({s}.ok)", .{resolved.zig_name});
                            }
                        }
                        if (rec_peeled != .union_) {
                            // A flow-narrowed optional (`x != null` guards this
                            // use) is not a user union: the variable still holds
                            // a Zig optional, so unwrap the payload. Flow
                            // narrowing guarantees it is non-null here.
                            if (ir.optionalPayload(bind_peeled)) |payload| {
                                if (ir.isSubtype(rec_peeled, ir.peelDefined(payload))) {
                                    return std.fmt.allocPrint(self.arena.allocator(), "({s} orelse unreachable)", .{resolved.zig_name});
                                }
                            }
                            const uinfo = try self.ensureUnionType(node, resolved.display);
                            for (uinfo.variants) |v| {
                                if (ir.typeEquals(rec_peeled, ir.peelDefined(v.arm_ir)) or ir.isSubtype(rec_peeled, v.arm_ir)) {
                                    return std.fmt.allocPrint(self.arena.allocator(), "({s}.{s})", .{ resolved.zig_name, v.zig_name });
                                }
                            }
                        }
                    }
                }
            }
            // Materialize a declared function as a closure value — unless the
            // name is bound locally to a real closure value
            // (parameter/local/capture), in which case `resolved` already
            // denotes that binding and must win over the program-wide name
            // tables (see `bindingShadowsName`). A devirtualized alias
            // binding materializes through its own scope-resolved key.
            const materialize_name: ?[]const u8 = self.localFnKey(p.name) orelse blk: {
                if (self.bindingShadowsName(p.name)) break :blk null;
                if (self.state.hasFuncExact(p.name)) break :blk p.name;
                break :blk self.state.fn_aliases.get(p.name);
            };
            if (materialize_name) |fn_name| {
                if (self.recordedType(node)) |rec_ir| {
                    if (ir.peelDefined(rec_ir) == .func) {
                        try self.trampolines_needed.put(fn_name, {});
                        const vt = try self.valueType(node);
                        const zname = try self.fnName(fn_name);
                        return std.fmt.allocPrint(self.arena.allocator(), "{s}{{ .env = null, .call = lls_trampoline_{s} }}", .{ vt.zig, zname });
                    }
                }
            }
            return resolved.zig_name;
        },
        .binary => |b| return emitBinary(self, node, &b),
        .unary => |u| return emitUnary(self, node, &u),
        .call => |c| return emitCall(self, node, &c),
        .member => |m| return emitMember(self, node, &m),
        .index => |ix| return emitIndex(self, node, &ix),
        .array_literal => |al| {
            const vt = try self.valueType(node);
            if (vt.kind == .struct_) {
                return emitTupleLiteral(self, node, &al, vt);
            }
            return emitArrayLiteral(self, node, &al, vt);
        },
        .struct_init => |si| return emitStructLiteral(self, node, &si, try self.valueType(node)),
        .unwrap_expr => |u| return emitOptionalUnwrap(self, node, &u),
        .comptime_expr => |ce| {
            if (self.state.comptime_node_values.get(node) orelse self.state.comptime_node_values.get(ce.expr)) |cval| {
                if (self.valueType(node) catch null) |vt| {
                    if (unit_mod.constValueZig(self, node, vt, cval) catch null) |txt| {
                        return txt;
                    }
                }
            }
            return emitExpr(self, ce.expr);
        },
        .try_expr => |t| return emitTryExpr(self, node, &t),
        .error_expr => |e| return emitErrorExpr(self, node, &e),
        .if_expr => |i| return stmt_mod.emitIfValue(self, node, &i),
        .switch_expr => |sw| return stmt_mod.emitSwitchValue(self, node, &sw),
        .block => |b| return stmt_mod.emitBlockValue(self, node, &b),
        .function_decl => {
            const a = self.arena.allocator();
            const info = self.state.closures.get(node) orelse {
                return self.failAt(node, "internal: closure metadata not found", .{});
            };
            const vt = try self.valueType(node);
            if (info.captures.len == 0) {
                return std.fmt.allocPrint(a, "{s}{{ .env = null, .call = lls_closure_fn_{d} }}", .{ vt.zig, info.id });
            }
            var fields_buf: std.ArrayList([]const u8) = .empty;
            for (info.captures) |cap| {
                const resolved = try self.lookupBinding(node, cap.name);
                if (cap.is_mutated) {
                    const field_code = try std.fmt.allocPrint(a, ".{s} = @constCast(&({s}))", .{ cap.name, resolved.zig_name });
                    try fields_buf.append(a, field_code);
                } else {
                    const field_code = try std.fmt.allocPrint(a, ".{s} = {s}", .{ cap.name, resolved.zig_name });
                    try fields_buf.append(a, field_code);
                }
            }
            const fields_joined = try std.mem.join(a, ", ", fields_buf.items);
            if (!info.escapes) {
                return std.fmt.allocPrint(a,
                    \\blk: {{
                    \\    lls_env_stack_{d} = .{{ {s} }};
                    \\    break :blk {s}{{ .env = @ptrCast(&lls_env_stack_{d}), .call = lls_closure_fn_{d} }};
                    \\}}
                , .{ info.id, fields_joined, vt.zig, info.id, info.id });
            } else {
                return std.fmt.allocPrint(a,
                    \\blk: {{
                    \\    const lls_env_cell_{d} = try ctx.allocImmortal(@sizeOf(lls_env_{d}), @alignOf(lls_env_{d}));
                    \\    const lls_env_ptr_{d}: *lls_env_{d} = @ptrCast(@alignCast(lls_env_cell_{d}.ptr));
                    \\    lls_env_ptr_{d}.* = .{{ {s} }};
                    \\    break :blk {s}{{ .env = @ptrCast(lls_env_ptr_{d}), .call = lls_closure_fn_{d} }};
                    \\}}
                , .{ info.id, info.id, info.id, info.id, info.id, info.id, info.id, fields_joined, vt.zig, info.id, info.id });
            }
        },
        .declaration, .return_expr, .for_expr, .break_expr, .continue_expr, .defer_stmt, .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => {
            return self.failAt(node, "native backend does not support {s} in expression position", .{@tagName(node.*)});
        },
        else => {
            return self.failAt(node, "native backend does not support {s} here", .{@tagName(node.*)});
        },
    }
}

pub fn writeErrorReturn(self: *Emitter, node: ?*ast_mod.Node, err_code: []const u8) !void {
    // Inside a defer body a direct return would abandon the rest of the LIFO
    // cleanup chain. Break out of the body instead; the caller records the
    // failure and keeps running the remaining defers.
    if (self.defer_body_label) |label| {
        try self.writeIndent();
        try self.writer.print("break :{s} {s};\n", .{ label, err_code });
        return;
    }
    if (self.cur_ret.kind == .error_value) {
        try self.writeIndent();
        try self.writer.print("return {s};\n", .{err_code});
        return;
    }
    if (self.cur_ret.may_error) {
        try self.writeIndent();
        try self.writer.print("return .{{ .err = {s} }};\n", .{err_code});
        return;
    }
    if (self.cur_ret.kind == .void) {
        try self.writeIndent();
        try self.writer.print("return rt.io.failMsg({s}.message);\n", .{err_code});
        return;
    }
    if (node) |n| {
        return self.failAt(n, "cannot propagate an error from a function returning '{s}'", .{self.cur_ret.display});
    }
    return self.failNoLoc("cannot propagate an error from a function returning '{s}'", .{self.cur_ret.display});
}

pub fn emitTryExpr(self: *Emitter, node: *ast_mod.Node, t: *const ast_mod.TryExpr) ![]const u8 {
    const a = self.arena.allocator();
    const vt = try self.valueType(t.expression);
    self.counter += 1;
    const id = self.counter;
    const tmp = try std.fmt.allocPrint(a, "lls_try_{d}", .{id});
    const value = try std.fmt.allocPrint(a, "lls_try_val_{d}", .{id});
    const err_name = try std.fmt.allocPrint(a, "lls_try_err_{d}", .{id});

    var buf: std.Io.Writer.Allocating = .init(a);
    const old_writer = self.writer;
    const old_indent = self.indent;
    self.writer = &buf.writer;
    self.indent += 1;
    defer {
        self.writer = old_writer;
        self.indent = old_indent;
    }

    const label = try std.fmt.allocPrint(a, "lls_try_blk_{d}", .{id});
    try self.writer.writeAll(try std.fmt.allocPrint(a, "{s}: {{\n", .{label}));
    try self.writeIndent();
    if (vt.kind == .error_value) {
        try self.writer.print("const {s}: rt.err.Error = {s};\n", .{ tmp, try emitExpr(self, t.expression) });
        try self.emitErrorCleanup();
        try writeErrorReturn(self, node, tmp);
    } else if (vt.may_error) {
        try self.writer.print("const {s}: {s} = {s};\n", .{ tmp, vt.zig, try emitExpr(self, t.expression) });
        try self.writeIndent();
        try self.writer.print("break :{s} switch ({s}) {{\n", .{ label, tmp });
        self.indent += 1;
        try self.writeIndent();
        try self.writer.print(".ok => |{s}| {s},\n", .{ value, value });
        try self.writeIndent();
        try self.writer.print(".err => |{s}| {{\n", .{err_name});
        self.indent += 1;
        try self.emitErrorCleanup();
        try writeErrorReturn(self, node, err_name);
        self.indent -= 1;
        try self.writeIndent();
        try self.writer.writeAll("},\n");
        self.indent -= 1;
        try self.writeIndent();
        try self.writer.writeAll("};\n");
    } else {
        return self.failAt(node, "'?' requires an error or error-union value", .{});
    }
    try self.writer.writeAll("}");
    return buf.writer.buffer[0..buf.writer.end];
}

pub fn emitErrorExpr(self: *Emitter, node: *ast_mod.Node, e: *const ast_mod.ErrorExpr) ![]const u8 {
    const a = self.arena.allocator();
    if (e.args.len != 1) {
        return self.failAt(node, "error() takes exactly 1 argument (a message string)", .{});
    }
    const message = try emitExpr(self, e.args[0]);
    return std.fmt.allocPrint(a, "rt.err.make({s})", .{message});
}

pub fn emitF32Operand(self: *Emitter, node: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    const t = try self.valueType(node);
    if (t.may_error) return self.failAt(node, "error-union value must be handled with '?' first", .{});
    const code = try emitExpr(self, node);
    if (t.kind == .float) {
        if (std.mem.eql(u8, t.zig, "f64")) return std.fmt.allocPrint(a, "@as(f32, @floatCast({s}))", .{code});
        return code;
    }
    if (t.kind == .int) {
        if (isBareIntLiteral(node)) return code;
        return std.fmt.allocPrint(a, "@as(f32, @floatFromInt({s}))", .{code});
    }
    return self.failAt(node, "expected a numeric operand, got '{s}'", .{t.display});
}

pub fn emitF64Operand(self: *Emitter, node: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    const t = try self.valueType(node);
    if (t.may_error) return self.failAt(node, "error-union value must be handled with '?' first", .{});
    const code = try emitExpr(self, node);
    if (t.kind == .float) {
        if (std.mem.eql(u8, t.zig, "f32")) return std.fmt.allocPrint(a, "@as(f64, @floatCast({s}))", .{code});
        return code;
    }
    if (t.kind == .int) {
        if (isBareIntLiteral(node)) return code;
        return std.fmt.allocPrint(a, "@as(f64, @floatFromInt({s}))", .{code});
    }
    return self.failAt(node, "expected a numeric operand, got '{s}'", .{t.display});
}

pub fn emitFloatBinary(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary, lt: ValType, rt: ValType) ![]const u8 {
    const a = self.arena.allocator();
    if (lt.kind != .float or rt.kind != .float) {
        return self.failAt(node, "mixed integer/float arithmetic is not supported yet", .{});
    }
    const use_f32 = std.mem.eql(u8, lt.zig, "f32") and std.mem.eql(u8, rt.zig, "f32");
    const suffix: []const u8 = if (use_f32) "F32" else "F64";
    const l = if (use_f32) try emitF32Operand(self, b.left) else try emitF64Operand(self, b.left);
    const r = if (use_f32) try emitF32Operand(self, b.right) else try emitF64Operand(self, b.right);
    const op = b.operator;
    // Match full operator spellings: `**` must not fall through `op[0] == '*'`
    // (that miscompiled float power as multiply).
    if (std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "*") or
        std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**"))
    {
        const base: []const u8 = if (std.mem.eql(u8, op, "+"))
            "add"
        else if (std.mem.eql(u8, op, "-"))
            "sub"
        else if (std.mem.eql(u8, op, "*"))
            "mul"
        else
            "pow";
        return std.fmt.allocPrint(a, "(rt.arith.{s}{s}({s}, {s}))", .{ base, suffix, l, r });
    }
    if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%")) {
        const base = if (std.mem.eql(u8, op, "/")) "div" else "mod";
        return std.fmt.allocPrint(a, "(try rt.arith.{s}{s}({s}, {s}))", .{ base, suffix, l, r });
    }
    return self.failAt(node, "native backend does not support '{s}' on floats", .{op});
}

pub fn emitI64Operand(self: *Emitter, node: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    const t = try self.valueType(node);
    if (t.may_error) return self.failAt(node, "error-union value must be handled with '?' first", .{});
    if (t.kind == .bool) {
        return std.fmt.allocPrint(a, "@as(i64, @intFromBool({s}))", .{try emitExpr(self, node)});
    }
    if (t.kind != .int) return self.failAt(node, "expected an integer operand, got '{s}'", .{t.display});
    const code = try emitExpr(self, node);
    // A literal is emitted as a Zig comptime_int, which cannot be bitCast; its
    // recorded width only reflects the untyped numeric's default.
    if (isIntLiteralExpr(node)) return code;
    if (t.isU64()) return std.fmt.allocPrint(a, "@as(i64, @bitCast({s}))", .{code});
    return code;
}

pub fn isBitwiseOp(op: []const u8) bool {
    return std.mem.eql(u8, op, "&") or std.mem.eql(u8, op, "|") or std.mem.eql(u8, op, "~");
}

pub fn isShiftOp(op: []const u8) bool {
    return std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>");
}

/// Map a bitwise compound assignment operator to its binary form (`&=` → `&`).
pub const CompoundOp = struct {
    /// Binary operator to apply (`+`, `&`, …).
    op: []const u8,
    bitwise: bool,
};

/// Resolve an assignment operator (`+=`, `&=`, …) to the binary operation it
/// applies. Null covers plain `=`.
pub fn compoundOp(assign_op: []const u8) ?CompoundOp {
    // Bitwise and shift compounds lower through `emitCompoundBitwiseValue`.
    // Every compound evaluates its place once; see `emitCompoundFromLoaded`.
    if (compoundBitwiseOp(assign_op)) |op| return .{ .op = op, .bitwise = true };
    // Arithmetic compounds reuse the ordinary binary expression path.
    if (std.mem.eql(u8, assign_op, "+=")) return .{ .op = "+", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "-=")) return .{ .op = "-", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "*=")) return .{ .op = "*", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "**=")) return .{ .op = "**", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "/=")) return .{ .op = "/", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "%=")) return .{ .op = "%", .bitwise = false };
    // `^=` / `**=` are power assignment (`^` and `**` are power); `~=` is the
    // bitwise-XOR compound. Logical compounds keep `&&`/`||` short-circuiting
    // through the regular binary lowering.
    if (std.mem.eql(u8, assign_op, "^=")) return .{ .op = "^", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "&&=")) return .{ .op = "&&", .bitwise = false };
    if (std.mem.eql(u8, assign_op, "||=")) return .{ .op = "||", .bitwise = false };
    return null;
}

/// Lower `lhs op= rhs` into a value expression with the destination's storage
/// type. Arithmetic compounds reuse `emitBinary`, so they keep the checked
/// overflow, width narrowing, and error behaviour of `lhs op rhs`.
pub fn emitCompoundValue(
    self: *Emitter,
    node: *ast_mod.Node,
    left: *ast_mod.Node,
    right: *ast_mod.Node,
    compound: CompoundOp,
    vt: ValType,
) ![]const u8 {
    if (compound.bitwise) return emitCompoundBitwiseValue(self, left, right, compound.op, vt);
    // Synthesize the equivalent `lhs op rhs` node and reuse `emitBinary` so
    // arithmetic, power, and short-circuiting logical compounds share the
    // exact semantics and diagnostics of their expression forms. The loc comes
    // from the assignment so errors point at the compound statement.
    const a = self.arena.allocator();
    const synthetic = try a.create(ast_mod.Node);
    synthetic.* = .{ .binary = .{
        .left = left,
        .operator = compound.op,
        .right = right,
        .loc = node.loc(),
    } };
    return emitBinaryTyped(self, synthetic, &synthetic.binary, vt);
}

/// `place op= rhs` after `place` has been lowered once and loaded into
/// `left_code`. The right operand is still an AST node. Re-emitting `place`
/// would run a side-effecting index or call a second time, and the read and
/// the write could observe different values.
pub fn emitCompoundFromLoaded(
    self: *Emitter,
    node: *ast_mod.Node,
    right: *ast_mod.Node,
    compound: CompoundOp,
    vt: ValType,
    left_code: []const u8,
) ![]const u8 {
    const a = self.arena.allocator();
    const op = compound.op;
    if (std.mem.eql(u8, op, "&&") or std.mem.eql(u8, op, "||")) {
        if (vt.kind != .bool) {
            return self.failAt(node, "logical '{s}=' requires a boolean destination, got '{s}'", .{ op, vt.display });
        }
        const zig_op = if (std.mem.eql(u8, op, "&&")) "and" else "or";
        return std.fmt.allocPrint(a, "@intFromBool(({s} != 0) {s} ({s} != 0))", .{
            left_code, zig_op, try emitExpr(self, right),
        });
    }
    if (vt.kind == .float) {
        const rt = try self.valueType(right);
        if (rt.kind != .float) {
            return self.failAt(node, "mixed integer/float arithmetic is not supported yet", .{});
        }
        const use_f32 = std.mem.eql(u8, vt.zig, "f32") and std.mem.eql(u8, rt.zig, "f32");
        const suffix: []const u8 = if (use_f32) "F32" else "F64";
        const l = if (use_f32 or !std.mem.eql(u8, vt.zig, "f32"))
            left_code
        else
            try std.fmt.allocPrint(a, "@as(f64, @floatCast({s}))", .{left_code});
        const r = if (use_f32) try emitF32Operand(self, right) else try emitF64Operand(self, right);
        if (std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "*") or
            std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**"))
        {
            const base: []const u8 = if (std.mem.eql(u8, op, "+"))
                "add"
            else if (std.mem.eql(u8, op, "-"))
                "sub"
            else if (std.mem.eql(u8, op, "*"))
                "mul"
            else
                "pow";
            return std.fmt.allocPrint(a, "(rt.arith.{s}{s}({s}, {s}))", .{ base, suffix, l, r });
        }
        if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%")) {
            const base = if (std.mem.eql(u8, op, "/")) "div" else "mod";
            return std.fmt.allocPrint(a, "(try rt.arith.{s}{s}({s}, {s}))", .{ base, suffix, l, r });
        }
        return self.failAt(node, "native backend does not support compound '{s}=' on '{s}'", .{ op, vt.display });
    }
    if (vt.kind != .int and vt.kind != .bool) {
        return self.failAt(node, "native backend does not support compound '{s}=' on '{s}'", .{ op, vt.display });
    }
    const left_i64 = try loadedAsI64(self, node, vt, left_code);
    if (compound.bitwise) return emitCompoundBitwiseLoaded(self, node, right, op, vt, left_i64);
    const synthetic = try a.create(ast_mod.Node);
    synthetic.* = .{ .binary = .{
        .left = node,
        .operator = op,
        .right = right,
        .loc = node.loc(),
    } };
    return emitIntBinaryLeft(self, synthetic, &synthetic.binary, vt, left_i64);
}

fn loadedAsI64(self: *Emitter, node: *ast_mod.Node, vt: ValType, code: []const u8) ![]const u8 {
    const a = self.arena.allocator();
    if (vt.kind == .bool) return std.fmt.allocPrint(a, "@as(i64, @intFromBool({s}))", .{code});
    if (vt.kind != .int) return self.failAt(node, "expected an integer operand, got '{s}'", .{vt.display});
    if (vt.isU64()) return std.fmt.allocPrint(a, "@as(i64, @bitCast({s}))", .{code});
    return code;
}

fn emitCompoundBitwiseLoaded(
    self: *Emitter,
    node: *ast_mod.Node,
    right: *ast_mod.Node,
    bin_op: []const u8,
    vt: ValType,
    left_i64: []const u8,
) ![]const u8 {
    const a = self.arena.allocator();
    const r = try emitI64Operand(self, right);
    if (isShiftOp(bin_op)) {
        const w = vt.width orelse return self.failAt(node, "missing integer width for '{s}='", .{bin_op});
        const base = if (std.mem.eql(u8, bin_op, "<<")) "shl" else "shr";
        const call = try std.fmt.allocPrint(a, "(try rt.arith.{s}Width(.{s}, {s}, {s}))", .{
            base, @tagName(w), left_i64, r,
        });
        return wrapWidth(self, vt, call);
    }
    const call = if (std.mem.eql(u8, bin_op, "&"))
        try std.fmt.allocPrint(a, "(rt.arith.band({s}, {s}))", .{ left_i64, r })
    else if (std.mem.eql(u8, bin_op, "|"))
        try std.fmt.allocPrint(a, "(rt.arith.bor({s}, {s}))", .{ left_i64, r })
    else if (std.mem.eql(u8, bin_op, "~"))
        try std.fmt.allocPrint(a, "(rt.arith.bxor({s}, {s}))", .{ left_i64, r })
    else
        return self.failAt(node, "native backend does not support compound '{s}='", .{bin_op});
    return wrapWidth(self, vt, call);
}

pub fn compoundBitwiseOp(op: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, op, "&=")) return "&";
    if (std.mem.eql(u8, op, "|=")) return "|";
    if (std.mem.eql(u8, op, "~=")) return "~";
    if (std.mem.eql(u8, op, "<<=")) return "<<";
    if (std.mem.eql(u8, op, ">>=")) return ">>";
    return null;
}

/// Lower `lhs op= rhs` for bitwise/shift compounds into a value expression
/// typed as `vt` (the destination's storage type).
pub fn emitCompoundBitwiseValue(
    self: *Emitter,
    left: *ast_mod.Node,
    right: *ast_mod.Node,
    bin_op: []const u8,
    vt: ValType,
) ![]const u8 {
    const a = self.arena.allocator();
    if (vt.kind != .int) {
        return self.failAt(left, "bitwise '{s}=' requires an integer destination, got '{s}'", .{ bin_op, vt.display });
    }
    const l = try emitI64Operand(self, left);
    const r = try emitI64Operand(self, right);
    if (isShiftOp(bin_op)) {
        const w = vt.width orelse return self.failAt(left, "missing integer width for '{s}='", .{bin_op});
        const base = if (std.mem.eql(u8, bin_op, "<<")) "shl" else "shr";
        const call = try std.fmt.allocPrint(a, "(try rt.arith.{s}Width(.{s}, {s}, {s}))", .{
            base, @tagName(w), l, r,
        });
        return wrapWidth(self, vt, call);
    }
    const call = if (std.mem.eql(u8, bin_op, "&"))
        try std.fmt.allocPrint(a, "(rt.arith.band({s}, {s}))", .{ l, r })
    else if (std.mem.eql(u8, bin_op, "|"))
        try std.fmt.allocPrint(a, "(rt.arith.bor({s}, {s}))", .{ l, r })
    else if (std.mem.eql(u8, bin_op, "~"))
        try std.fmt.allocPrint(a, "(rt.arith.bxor({s}, {s}))", .{ l, r })
    else
        return self.failAt(left, "native backend does not support compound '{s}='", .{bin_op});
    return wrapWidth(self, vt, call);
}

pub fn emitIntBinary(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary, lt: ValType) ![]const u8 {
    return emitIntBinaryLeft(self, node, b, lt, null);
}

/// `left_i64` is an already-lowered i64 operand. Compound assignment passes
/// the value loaded from the place so the place expression is not emitted again.
fn emitIntBinaryLeft(self: *Emitter, node: *ast_mod.Node, b: *const ast_mod.Binary, lt: ValType, left_i64: ?[]const u8) ![]const u8 {
    const a = self.arena.allocator();
    const op = b.operator;
    const w = lt.width orelse return self.failAt(node, "missing integer width", .{});
    const l = if (left_i64) |code| code else try emitI64Operand(self, b.left);
    const r = try emitI64Operand(self, b.right);

    var checked_call: ?[]const u8 = null;
    var plain_call: ?[]const u8 = null;
    const wrap_needed = !(w == .i64 or w == .isize);

    if (std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "*")) {
        const base = switch (op[0]) {
            '+' => "add",
            '-' => "sub",
            else => "mul",
        };
        if (self.state.proven_arithmetic.contains(node)) {
            plain_call = try std.fmt.allocPrint(a, "(rt.arith.{s}Proven(.{s}, {s}, {s}))", .{
                base, @tagName(w), l, r,
            });
        } else if (!wrap_needed) {
            plain_call = try std.fmt.allocPrint(a, "(try rt.arith.{s}({s}, {s}))", .{
                base, l, r,
            });
        } else {
            checked_call = try std.fmt.allocPrint(a, "(try rt.arith.{s}Checked(.{s}, {s}, {s}))", .{
                base, @tagName(w), l, r,
            });
        }
    } else if (std.mem.eql(u8, op, "+%") or std.mem.eql(u8, op, "-%") or std.mem.eql(u8, op, "*%")) {
        const base = switch (op[0]) {
            '+' => "add",
            '-' => "sub",
            else => "mul",
        };
        plain_call = try std.fmt.allocPrint(a, "(rt.arith.{s}Wrapped(.{s}, {s}, {s}))", .{
            base, @tagName(w), l, r,
        });
    } else if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%")) {
        const base = if (std.mem.eql(u8, op, "/")) "div" else "rem";
        plain_call = try std.fmt.allocPrint(a, "(try rt.arith.{s}Width(.{s}, {s}, {s}))", .{
            base, @tagName(w), l, r,
        });
    } else if (std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**")) {
        plain_call = try std.fmt.allocPrint(a, "(rt.arith.powWidth(.{s}, {s}, {s}))", .{ @tagName(w), l, r });
    } else if (std.mem.eql(u8, op, "&") or std.mem.eql(u8, op, "|") or std.mem.eql(u8, op, "~")) {
        const base = switch (op[0]) {
            '&' => "band",
            '|' => "bor",
            else => "bxor",
        };
        plain_call = try std.fmt.allocPrint(a, "(rt.arith.{s}({s}, {s}))", .{ base, l, r });
    } else if (std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>")) {
        const base = if (std.mem.eql(u8, op, "<<")) "shl" else "shr";
        plain_call = try std.fmt.allocPrint(a, "(try rt.arith.{s}Width(.{s}, {s}, {s}))", .{
            base, @tagName(w), l, r,
        });
    } else {
        return self.failAt(node, "native backend does not support operator '{s}'", .{op});
    }

    const call = checked_call orelse plain_call.?;
    return wrapWidth(self, lt, call);
}

pub fn emitLiteral(self: *Emitter, node: *ast_mod.Node, lit: ast_mod.Literal) ![]const u8 {
    _ = node;
    switch (lit.literal_type) {
        .string => return self.zigString(lit.value),
        // `bool` lowers to `u1`: the literal is its bit.
        .boolean => return if (std.mem.eql(u8, lit.value, "true")) "1" else "0",
        .number, .hex, .octal, .binary => return lit.value,
        .null => return "null",
    }
}

pub fn emitStrongCoercion(self: *Emitter, node: *ast_mod.Node, target: ValType) ![]const u8 {
    const a = self.arena.allocator();
    if (node.* == .literal) {
        const code = try emitExpr(self, node);
        if (target.kind == .int and isIntLiteral(node)) {
            return std.fmt.allocPrint(a, "@as({s}, {s})", .{ target.zig, code });
        }
        if (target.kind == .float and isIntLiteral(node)) {
            return std.fmt.allocPrint(a, "@as({s}, @floatFromInt(@as(i128, {s})))", .{ target.zig, code });
        }
        if (target.kind == .float and isNumericLiteral(node)) {
            return std.fmt.allocPrint(a, "@as({s}, {s})", .{ target.zig, code });
        }
        // String literals are already string-compatible in Zig (print
        // accepts pointer-to-array, annotated slots coerce to []const u8).
    }
    return emitValueCoercedForce(self, node, target);
}

pub fn addrOfPointerCode(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node) ![]const u8 {
    const at = try self.valueType(arg);
    if (at.kind == .pointer) return emitExpr(self, arg);
    return emitAddressOf(self, node, arg);
}

pub fn emitAddressOf(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    switch (arg.*) {
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) {
                return self.failAt(node, "native backend only supports '&' on place expressions", .{});
            }
            const target = try self.lookupBinding(node, p.name);
            if (target.is_zig_var) {
                return std.fmt.allocPrint(a, "&{s}", .{target.zig_name});
            }
            return std.fmt.allocPrint(a, "@constCast(&{s})", .{target.zig_name});
        },
        .member, .index => {
            var buf: std.Io.Writer.Allocating = .init(a);
            const old_writer = self.writer;
            self.writer = &buf.writer;
            const place = stmt_mod.emitPlaceLvalue(self, arg) catch |err| {
                self.writer = old_writer;
                return err;
            };
            self.writer = old_writer;
            self.counter += 1;
            const id = self.counter;
            return std.fmt.allocPrint(a, "lls_addr_blk_{d}: {{\n{s}    break :lls_addr_blk_{d} @constCast(&({s}));\n}}", .{ id, buf.writer.buffer[0..buf.writer.end], id, place });
        },
        else => return self.failAt(node, "native backend only supports '&' on place expressions", .{}),
    }
}

pub fn emitUnary(self: *Emitter, node: *ast_mod.Node, u: *const ast_mod.Unary) ![]const u8 {
    const a = self.arena.allocator();
    if (std.mem.eql(u8, u.operator, "const")) return emitExpr(self, u.arg);
    // Unary `+` is identity.
    if (std.mem.eql(u8, u.operator, "+")) return emitExpr(self, u.arg);
    if (std.mem.eql(u8, u.operator, "&")) {
        return emitAddressOf(self, node, u.arg);
    }
    const t = try self.valueType(u.arg);
    if (t.may_error) {
        return self.failAt(u.arg, "error-union value must be handled with '?' first", .{});
    }
    if (std.mem.eql(u8, u.operator, "*")) {
        if (t.kind != .pointer) {
            return self.failAt(node, "cannot dereference non-pointer type '{s}'", .{t.display});
        }
        return std.fmt.allocPrint(a, "({s}).*", .{try emitExpr(self, u.arg)});
    }
    if (std.mem.eql(u8, u.operator, "!")) {
        if (t.kind != .bool) {
            return self.failAt(node, "'!' requires a boolean operand, got '{s}'", .{t.display});
        }
        // `bool` lowers to `u1`: negate in Zig's boolean domain, then take
        // the bit back.
        return std.fmt.allocPrint(a, "@intFromBool(!(({s}) != 0))", .{try emitExpr(self, u.arg)});
    }
    if (std.mem.eql(u8, u.operator, "-")) {
        if (t.kind == .float) {
            const fn_name = if (std.mem.eql(u8, t.zig, "f32")) "negF32" else "negF64";
            return std.fmt.allocPrint(a, "(rt.arith.{s}({s}))", .{ fn_name, try emitExpr(self, u.arg) });
        }
        if (t.kind != .int) {
            return self.failAt(node, "unary '-' requires a numeric operand", .{});
        }
        const w = t.width orelse return self.failAt(node, "missing integer width", .{});
        const inner = try std.fmt.allocPrint(a, "(try rt.arith.negWidth(.{s}, {s}))", .{
            @tagName(w), try emitI64Operand(self, u.arg),
        });
        return wrapWidth(self, t, inner);
    }
    if (std.mem.eql(u8, u.operator, "~")) {
        if (t.kind != .int) {
            return self.failAt(node, "unary '~' requires an integer operand", .{});
        }
        if (t.isI64()) {
            return std.fmt.allocPrint(a, "(rt.arith.bnot({s}))", .{try emitExpr(self, u.arg)});
        }
        const w = t.width orelse return self.failAt(node, "missing integer width", .{});
        // Complement at the operand width so narrow unsigned results stay in
        // range for the `@intCast` in `wrapWidth` (e.g. `~@as(u8, 0) == 255`).
        const inner = try std.fmt.allocPrint(a, "(rt.arith.bnotWidth(.{s}, {s}))", .{ @tagName(w), try emitI64Operand(self, u.arg) });
        return wrapWidth(self, t, inner);
    }
    return self.failAt(node, "native backend does not support unary '{s}'", .{u.operator});
}

/// Operand for a bulk-memory intrinsic: slices are already pointers into their
/// storage, while a fixed array is a value that must be addressed so the write
/// lands in the original buffer.
fn emitBufferOperand(self: *Emitter, node: *ast_mod.Node, arg: *ast_mod.Node, vt: ValType) ![]const u8 {
    if (vt.kind == .array) return emitAddressOf(self, node, arg);
    return emitExpr(self, arg);
}

pub fn emitValueCoerced(self: *Emitter, node: *ast_mod.Node, target: ValType) ![]const u8 {
    return emitValueCoercedMode(self, node, target, false);
}

pub fn emitValueCoercedForce(self: *Emitter, node: *ast_mod.Node, target: ValType) ![]const u8 {
    return emitValueCoercedMode(self, node, target, true);
}

pub fn emitValueCoercedMode(self: *Emitter, node: *ast_mod.Node, target: ValType, force: bool) ![]const u8 {
    return emitValueCoercedFrom(self, node, null, target, force);
}

/// Coerce a declaration initializer to the declared type. The checker rewrites
/// the initializer's recorded type to the annotation, so a place initializer
/// (`$b: B = a;`) would otherwise look like it already has the target type.
/// The place's storage type is what the emitted Zig actually holds.
pub fn emitDeclaredValue(self: *Emitter, node: *ast_mod.Node, target: ValType) anyerror![]const u8 {
    var src = try placeStorageType(self, node);
    // The checker retypes an initializer to the annotation when an exact
    // constant is accepted into a narrower width. Arithmetic (`-128`, `2 + 3`)
    // still lowers to i64, so derive the storage type from the lowering — not
    // the retyped node — and let the coercion insert the narrowing cast.
    if (src == null and isIntArithmeticNode(node) and (target.kind == .int or target.kind == .bool)) {
        src = try self.valTypeOfIR(node, ir.TI64);
    }
    return emitValueCoercedFrom(self, node, src, target, false);
}

/// Integer expression shapes that lower to i64 arithmetic rather than to a
/// value of the retyped node's width.
fn isIntArithmeticNode(node: *ast_mod.Node) bool {
    return switch (node.*) {
        .unary => |u| std.mem.eql(u8, u.operator, "-") or std.mem.eql(u8, u.operator, "+") or std.mem.eql(u8, u.operator, "~"),
        .binary => |b| blk: {
            const ops = [_][]const u8{ "+", "-", "*", "/", "%", "**", "&", "|", "^", "<<", ">>" };
            for (ops) |op| if (std.mem.eql(u8, b.operator, op)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn isNumberLiteralNode(node: *ast_mod.Node) bool {
    if (node.* != .literal) return false;
    return switch (node.literal.literal_type) {
        .number, .hex, .binary, .octal => true,
        else => false,
    };
}

fn emitValueCoercedFrom(self: *Emitter, node: *ast_mod.Node, src_override: ?ValType, target: ValType, force: bool) anyerror![]const u8 {
    const a = self.arena.allocator();
    const src = src_override orelse try self.valueType(node);
    if (target.kind == .error_value) {
        if (src.kind != .error_value) {
            return self.failAt(node, "cannot assign '{s}' to '{s}' in native emission", .{ src.display, target.display });
        }
        return emitExpr(self, node);
    }
    if (target.may_error) {
        if (src.kind == .error_value) {
            return std.fmt.allocPrint(a, ".{{ .err = {s} }}", .{try emitExpr(self, node)});
        }
        if (src.may_error) {
            if (std.mem.eql(u8, src.zig, target.zig)) return emitExpr(self, node);
            return self.failAt(node, "cannot assign error union '{s}' to '{s}' in native emission", .{ src.display, target.display });
        }
        const success = target.success orelse {
            return self.failAt(node, "native backend cannot determine the success type of '{s}'", .{target.display});
        };
        const inner = try emitValueCoercedMode(self, node, success.*, force);
        return std.fmt.allocPrint(a, ".{{ .ok = {s} }}", .{inner});
    }
    if (src.may_error and !(target.kind == .optional and target.payload != null and target.payload.?.kind == .error_value and src.kind == .error_value)) {
        return self.failAt(node, "error-union value must be handled with '?' first", .{});
    }
    if (target.kind == .func) {
        if (std.mem.indexOf(u8, target.zig, "callconv(.c)") != null) {
            if (isNullLiteral(node)) return "null";
            if (self.resolveStaticFunctionKey(node)) |fn_name| {
                try self.c_callbacks_needed.put(fn_name, {});
                const zig_fn = try self.fnName(fn_name);
                return std.fmt.allocPrint(a, "lls_c_thunk_{s}", .{zig_fn});
            }
            return emitExpr(self, node);
        }
        if (self.resolveStaticFunctionKey(node)) |fn_name| {
            try self.trampolines_needed.put(fn_name, {});
            const zig_fn = try self.fnName(fn_name);
            return std.fmt.allocPrint(a, "{s}{{ .env = null, .call = lls_trampoline_{s} }}", .{ target.zig, zig_fn });
        }
        return emitExpr(self, node);
    }
    if (target.kind == .union_) {
        if (src.kind == .union_ and std.mem.eql(u8, src.zig, target.zig)) {
            return emitExpr(self, node);
        }
        const uinfo = try self.ensureUnionType(node, target.display);
        for (uinfo.variants) |v| {
            if (std.mem.eql(u8, src.zig, v.vt.zig) or std.mem.eql(u8, src.clean, v.vt.clean) or std.mem.eql(u8, src.display, v.vt.display)) {
                const inner = try emitValueCoercedMode(self, node, v.vt, force);
                return std.fmt.allocPrint(a, "{s}{{ .{s} = {s} }}", .{ target.zig, v.zig_name, inner });
            }
        }
        if (self.recordedType(node)) |src_ir| {
            for (uinfo.variants) |v| {
                if (ir.isSubtype(src_ir, v.arm_ir)) {
                    const inner = try emitValueCoercedMode(self, node, v.vt, force);
                    return std.fmt.allocPrint(a, "{s}{{ .{s} = {s} }}", .{ target.zig, v.zig_name, inner });
                }
            }
        }
        return self.failAt(node, "cannot coerce '{s}' to union '{s}'", .{ src.display, target.display });
    }
    if (node.* == .array_literal and target.kind == .array) {
        return emitArrayLiteral(self, node, &node.array_literal, target);
    }
    if (node.* == .array_literal and target.kind == .struct_) {
        return emitTupleLiteral(self, node, &node.array_literal, target);
    }
    // `@as(string, [104, 105])` / `@as([]byte, […])` — integer-literal arrays
    // become a fresh byte slice (same path as slice literals).
    if (node.* == .array_literal and (target.kind == .slice or target.kind == .string)) {
        return emitSliceLiteral(self, node, &node.array_literal, target);
    }
    if (node.* == .struct_init and target.kind == .struct_) {
        return emitStructLiteral(self, node, &node.struct_init, target);
    }

    // c_str -> string / slice: std.mem.span(...)
    if ((std.mem.eql(u8, src.clean, "c_str") or (src.kind == .pointer and std.mem.eql(u8, src.clean, "c_str"))) and (target.kind == .string or target.kind == .slice)) {
        const code = try emitExpr(self, node);
        return std.fmt.allocPrint(a, "std.mem.span({s})", .{code});
    }

    // ?c_str -> ?string / ?slice:
    if (src.kind == .optional and src.payload != null and std.mem.eql(u8, src.payload.?.clean, "c_str") and
        target.kind == .optional and target.payload != null and (target.payload.?.kind == .string or target.payload.?.kind == .slice))
    {
        const code = try emitExpr(self, node);
        return std.fmt.allocPrint(a, "(if ({s}) |lls_cstr_p| @as(?[]const u8, std.mem.span(lls_cstr_p)) else null)", .{code});
    }

    // string / slice / byte array -> c_str:
    if ((src.kind == .string or src.kind == .slice or (src.kind == .array and src.elem != null and std.mem.eql(u8, src.elem.?.zig, "u8"))) and std.mem.eql(u8, target.clean, "c_str")) {
        if (node.* == .literal and node.literal.literal_type == .string) {
            return emitExpr(self, node);
        }
        const code = try emitExpr(self, node);
        if (src.kind == .array) {
            return std.fmt.allocPrint(a, "(try rt.mem.stringToCStr(ctx, &({s})))", .{code});
        }
        return std.fmt.allocPrint(a, "(try rt.mem.stringToCStr(ctx, {s}))", .{code});
    }

    // ?string / ?slice -> ?c_str:
    if (src.kind == .optional and src.payload != null and (src.payload.?.kind == .string or src.payload.?.kind == .slice) and
        target.kind == .optional and target.payload != null and std.mem.eql(u8, target.payload.?.clean, "c_str"))
    {
        const code = try emitExpr(self, node);
        return std.fmt.allocPrint(a, "(if ({s}) |lls_str_s| @as(?[*:0]const u8, (try rt.mem.stringToCStr(ctx, lls_str_s))) else null)", .{code});
    }

    const code = try emitExpr(self, node);

    // Literals are already polymorphic; the surrounding declaration,
    // assignment, return, print, or @as supplies the concrete type.
    if (node.* == .literal and !isNullLiteral(node)) {
        // `u1` lowers to `u1`: a numeric literal is the bit, not a boolean.
        if (target.kind == .bool and isNumberLiteralNode(node)) {
            return std.fmt.allocPrint(a, "@intFromBool({s} != 0)", .{code});
        }
        if (target.kind == .array and node.literal.literal_type == .string) {
            return std.fmt.allocPrint(a, "{s}.*", .{code});
        }
        if (target.kind == .slice and !target.is_const and target.elem != null and std.mem.eql(u8, target.elem.?.zig, "u8") and node.literal.literal_type == .string) {
            return std.fmt.allocPrint(a, "(try rt.mem.cloneBytes(ctx, {s}))", .{code});
        }
        if (target.kind == .float and isIntLiteral(node)) {
            return std.fmt.allocPrint(a, "@as({s}, @floatFromInt(@as(i128, {s})))", .{ target.zig, code });
        }
        return code;
    }

    // Slices are borrowed views, not owners: assigning or passing one never
    // copies its elements (see docs/sequences.md).
    if (src.kind == .slice and target.kind == .slice) {
        if (std.mem.eql(u8, src.zig, target.zig)) return code;
        if (target.elem != null and src.elem != null and std.mem.eql(u8, target.elem.?.zig, src.elem.?.zig)) {
            return std.fmt.allocPrint(a, "@as({s}, {s})", .{ target.zig, code });
        }
    }

    if (target.kind == .optional) {
        if (src.kind == .null_value) return "null";
        if (target.payload != null and std.mem.indexOf(u8, target.payload.?.zig, "callconv(.c)") != null) {
            if (node.* == .primary and (node.primary.kind == .identifier or node.primary.kind == .register)) {
                const raw_name = node.primary.name;
                const target_fn: ?[]const u8 = self.staticFnKeyForName(raw_name);
                if (target_fn) |fn_name| {
                    try self.c_callbacks_needed.put(fn_name, {});
                    const zig_fn = try self.fnName(fn_name);
                    return std.fmt.allocPrint(a, "lls_c_thunk_{s}", .{zig_fn});
                }
            }
        }
        if (src.kind == .optional and std.mem.eql(u8, src.zig, target.zig)) return code;
        if (src.kind == .other) {
            return self.failAt(node, "cannot assign '{s}' to '{s}' in native emission", .{ src.display, target.display });
        }
        return code;
    }
    if (target.kind == .null_value) {
        if (src.kind == .null_value) return "null";
        return self.failAt(node, "cannot assign '{s}' to 'null'", .{src.display});
    }
    if (target.kind == .slice and src.kind == .array) {
        return emitArrayToSlice(self, node, src, target, code);
    }

    if (src.kind == target.kind and src.zig.len == target.zig.len and
        std.mem.eql(u8, src.zig, target.zig))
    {
        // `u1` lowers to `u1`, but an integer literal still needs the
        // comparison that turns the bit into a boolean.
        if (target.kind == .bool and isNumberLiteralNode(node)) {
            return std.fmt.allocPrint(a, "@intFromBool({s} != 0)", .{code});
        }
        return code;
    }
    if (target.kind == .func and src.kind == .func) return code;
    if (target.kind == .int and src.kind == .int) {
        if (src.isU64() and target.isI64()) return std.fmt.allocPrint(a, "@as(i64, @bitCast({s}))", .{code});
        if (src.isI64() and target.isU64()) return std.fmt.allocPrint(a, "@as(u64, @bitCast({s}))", .{code});
        if (!force and src.width != null and target.width != null and
            widths.isWidening(src.width.?, target.width.?))
        {
            return code;
        }
        return std.fmt.allocPrint(a, "@as({s}, @intCast({s}))", .{ target.zig, code });
    }
    if (target.kind == .float and src.kind == .float) {
        if (!force and std.mem.eql(u8, src.zig, "f32") and std.mem.eql(u8, target.zig, "f64")) return code;
        return std.fmt.allocPrint(a, "@as({s}, @floatCast({s}))", .{ target.zig, code });
    }
    if (target.kind == .float and src.kind == .int) {
        return std.fmt.allocPrint(a, "@as({s}, @floatFromInt({s}))", .{ target.zig, code });
    }
    if (target.kind == .int and src.kind == .float) {
        return std.fmt.allocPrint(a, "@as({s}, @intFromFloat({s}))", .{ target.zig, code });
    }
    if (target.kind == .void and src.kind == .void) return code;
    if (target.kind == .bool and src.kind == .bool) {
        // `u1` lowers to `u1`: a numeric literal is the bit itself.
        if (isNumberLiteralNode(node)) return std.fmt.allocPrint(a, "@intFromBool({s} != 0)", .{code});
        return code;
    }
    if (target.kind == .bool and src.kind == .int) {
        return std.fmt.allocPrint(a, "@intFromBool({s} != 0)", .{code});
    }
    if (target.kind == .string and src.kind == .string) return code;
    if (target.kind == .string and isByteSliceType(src)) return code;
    if (isByteSliceType(target) and isByteSliceType(src)) {
        if (target.kind == .slice and !target.is_const and src.kind == .string) {
            return std.fmt.allocPrint(a, "(try rt.mem.cloneBytes(ctx, {s}))", .{code});
        }
        return code;
    }
    if (target.kind == .struct_ and src.kind == .struct_) {
        if (std.mem.eql(u8, src.zig, target.zig)) return code;
        return coerceStructValue(self, node, code, src, target);
    }
    // `return self` from a pointer-receiver method: the declared type reports
    // the struct display, so copy the pointee to match it.
    if (target.kind == .struct_ and src.kind == .pointer and src.payload != null and
        src.payload.?.kind == .struct_ and std.mem.eql(u8, src.payload.?.zig, target.zig))
    {
        return std.fmt.allocPrint(a, "({s}).*", .{code});
    }
    if (target.kind == .array and src.kind == .array) return code;
    if (target.kind == .slice and src.kind == .slice) return code;
    if (target.kind == .pointer and src.kind == .pointer) return code;
    return self.failAt(node, "cannot assign '{s}' to '{s}' in native emission", .{ src.display, target.display });
}

/// Storage type of a place expression (identifier/member/index) as emitted,
/// independent of any contextual type the checker recorded on the node. Used
/// for declaration initializers, where the annotation replaces the recorded
/// initializer type (`$b: B = a;` records `B` on `a`).
fn placeStorageType(self: *Emitter, node: *ast_mod.Node) anyerror!?ValType {
    switch (node.*) {
        .primary => |p| {
            if (p.kind != .identifier and p.kind != .register) return null;
            if (self.lookupBindingOptional(p.name)) |b| {
                if (b.fn_key != null or b.module_path != null or b.ir_type == null) return null;
                return try self.valTypeFor(node, b.ir_type, b.display);
            }
            if (self.state.externDefByName(p.name)) |ext| {
                if (ext.kind == .data) {
                    return try self.externCTypeValType(node, ext.data_type.?);
                }
            }
            if (self.globals.get(p.name)) |g| {
                if (g.fn_key != null or g.module_path != null or g.ir_type == null) return null;
                return try self.valTypeFor(node, g.ir_type, g.display);
            }
            return null;
        },
        .member => |*m| {
            const target = (try resolveMemberField(self, node, m)) orelse return null;
            return target.valueType();
        },
        .index => |*ix| {
            if (ix.is_slice) return null;
            var obj = try self.valueType(ix.object);
            if (obj.kind == .pointer) obj = (obj.payload orelse return null).*;
            if (obj.kind == .array or obj.kind == .slice) {
                return (obj.elem orelse return null).*;
            }
            if (obj.kind == .struct_) {
                const info = (try self.structInfoForValType(node, obj)) orelse return null;
                const idx_node = ix.index orelse return null;
                const idx_text = switch (idx_node.*) {
                    .literal => |lit| if (lit.literal_type == .number) lit.value else null,
                    else => null,
                };
                if (idx_text) |text| {
                    if (info.field_index.get(text)) |fidx| return info.fields[fidx].vt;
                }
            }
            return null;
        },
        else => return null,
    }
}

/// Rebuild a struct value in another struct type that shares its field names.
/// Zig struct types are nominal, so a value of a named `@type`/`@struct` and an
/// anonymous shape spelling of the same fields (or an alias of either) cannot
/// be assigned directly even though the LLTS type checker accepts the subtype
/// relation. Fields absent from the target are dropped, matching shape width
/// subtyping.
fn coerceStructValue(self: *Emitter, node: *ast_mod.Node, code: []const u8, src: ValType, target: ValType) anyerror![]const u8 {
    const a = self.arena.allocator();
    const src_info = (try self.structInfoForValType(node, src)) orelse {
        return self.failAt(node, "cannot assign '{s}' to '{s}' in native emission", .{ src.display, target.display });
    };
    const target_info = (try self.structInfoForValType(node, target)) orelse {
        return self.failAt(node, "cannot assign '{s}' to '{s}' in native emission", .{ src.display, target.display });
    };
    self.counter += 1;
    const id = self.counter;
    var parts: std.ArrayList([]const u8) = .empty;
    for (target_info.fields) |target_field| {
        const src_index = src_info.field_index.get(target_field.name) orelse {
            return self.failAt(node, "cannot assign '{s}' to '{s}': missing field '{s}'", .{
                src.display, target.display, target_field.name,
            });
        };
        const src_field = src_info.fields[src_index];
        const field_code = try std.fmt.allocPrint(a, "lls_conv_{d}.{s}", .{ id, src_field.zig_name });
        const coerced = try coerceStructField(self, node, field_code, src_field.vt, target_field.vt);
        try parts.append(a, try std.fmt.allocPrint(a, ".{s} = {s}", .{ target_field.zig_name, coerced }));
    }
    const joined = try std.mem.join(a, ", ", parts.items);
    return std.fmt.allocPrint(a,
        \\lls_conv_{d}: {{
        \\    const lls_conv_{d}: {s} = {s};
        \\    break :lls_conv_{d} {s}{{ {s} }};
        \\}}
    , .{ id, id, src.zig, code, id, target_info.zig_name, joined });
}

/// Convert one field of a structural rebuild. Named and anonymous struct types
/// with the same fields are converted recursively; equal Zig types pass
/// through unchanged.
fn coerceStructField(self: *Emitter, node: *ast_mod.Node, code: []const u8, src: ValType, target: ValType) anyerror![]const u8 {
    if (std.mem.eql(u8, src.zig, target.zig)) return code;
    if (src.kind == .struct_ and target.kind == .struct_) {
        return coerceStructValue(self, node, code, src, target);
    }
    return code;
}

pub fn isNullLiteral(node: *ast_mod.Node) bool {
    if (node.* != .literal) return false;
    return node.literal.literal_type == .null;
}

pub fn containsStruct(t: ValType) bool {
    if (t.may_error) {
        if (t.success) |success| return containsStruct(success.*);
    }
    return switch (t.kind) {
        .struct_ => true,
        .array, .slice => if (t.elem) |e| containsStruct(e.*) else false,
        .optional, .pointer => if (t.payload) |p| containsStruct(p.*) else false,
        else => false,
    };
}

/// True when `object` is a local, parameter, or capture that is not itself a
/// module value. Those names shadow a nested module alias (`$c`, `$list`).
fn localShadowsAlias(self: *Emitter, object: *ast_mod.Node) bool {
    if (object.* != .primary) return false;
    if (object.primary.kind != .identifier and object.primary.kind != .register) return false;
    const b = self.lookupBindingOptional(object.primary.name) orelse return false;
    return b.module_path == null;
}

pub fn resolveMemberField(self: *Emitter, node: *ast_mod.Node, m: *const ast_mod.Member) !?MemberTarget {
    if (m.property.* != .primary) return null;
    if (from_ast.resolveErrorSetName(self.state, m.object) != null) return null;
    if (m.object.* == .primary and self.state.hasErrorSetExact(m.object.primary.name)) return null;
    // `mod.CONST` / `mod.Type` are static paths, not fields of a value; the
    // caller emits them through the qualified global binding. A local or
    // capture with the same name (`@if (opt) |c|` while `$c` is a nested
    // module alias) is a value, not that module.
    if (!localShadowsAlias(self, m.object)) {
        if ((path_mod.tryResolveStaticPath(self.state, node) catch null) != null) return null;
    }
    // `Enum` / `lib.Enum` names a type, and `Enum.Variant` / `lib.Enum.Variant`
    // is a constant, not a field-bearing value.
    if (from_ast.resolveEnumName(self.state, node) != null) return null;
    if (from_ast.resolveEnumName(self.state, m.object) != null) return null;
    const field_name = m.property.primary.name;
    const obj_t = try self.valueType(m.object);
    if (std.mem.eql(u8, field_name, "len")) {
        switch (obj_t.kind) {
            .string, .slice, .array => return .{ .builtin = .{
                .zig_name = "len",
                .vt = .{ .display = "i64", .clean = "i64", .kind = .int, .width = .i64, .zig = "i64" },
                .needs_int_cast = true,
            } },
            else => {},
        }
    }
    const info = (try self.structInfoForValType(m.object, obj_t)) orelse return null;
    const index = info.field_index.get(field_name) orelse {
        return self.failAt(m.property, "'{s}' does not exist on type '{s}' (this might be a bug in llts: the typechecker should have caught it)", .{
            field_name, obj_t.display,
        });
    };
    return .{ .field = .{ .info = info, .index = index } };
}

pub fn errorOperandCode(self: *Emitter, node: *ast_mod.Node) ![]const u8 {
    const t = try self.storageValueType(node);
    const code = try emitExpr(self, node);
    if (t.may_error and t.kind != .error_value) {
        return std.fmt.allocPrint(self.arena.allocator(), "rt.err.expectError({s})", .{code});
    }
    return code;
}

/// `union.field`: the runtime tag selects the arm that owns the field. Flow
/// narrowing lets the typechecker accept a field that only one arm declares;
/// arms without it are unreachable, so Zig gets `unreachable` for that prong.
fn emitUnionFieldAccess(
    self: *Emitter,
    node: *ast_mod.Node,
    m: *const ast_mod.Member,
    union_vt: ValType,
    deref: bool,
    field_name: []const u8,
) ![]const u8 {
    const a = self.arena.allocator();
    const uinfo = try self.ensureUnionType(m.object, union_vt.display);
    self.counter += 1;
    const id = self.counter;
    var arms: std.ArrayList([]const u8) = .empty;
    for (uinfo.variants) |v| {
        const sinfo = (try self.structInfoForValType(node, v.vt)) orelse {
            return self.failAt(m.property, "native backend cannot resolve union arm '{s}'", .{v.name});
        };
        if (sinfo.field_index.get(field_name)) |idx| {
            try arms.append(a, try std.fmt.allocPrint(a, ".{s} => |lls_p| lls_p.{s}", .{ v.zig_name, sinfo.fields[idx].zig_name }));
        } else {
            try arms.append(a, try std.fmt.allocPrint(a, ".{s} => unreachable", .{v.zig_name}));
        }
    }
    // The switch must run over the union storage itself: emitting the
    // object expression would project a flow-narrowed binding to its arm
    // payload (`(e.Literal)`), leaving a struct with nothing to switch on.
    const object = blk: {
        if (m.object.* == .primary and (m.object.primary.kind == .identifier or m.object.primary.kind == .register)) {
            if (self.lookupBinding(m.object, m.object.primary.name) catch null) |resolved| {
                break :blk resolved.zig_name;
            }
        }
        break :blk try emitExpr(self, m.object);
    };
    const object_code = if (deref)
        try std.fmt.allocPrint(a, "({s}).*", .{object})
    else
        object;
    return std.fmt.allocPrint(a, "lls_uf_{d}: {{ const lls_u_{d} = {s}; break :lls_uf_{d} switch (lls_u_{d}) {{ {s} }}; }}", .{
        id, id, object_code, id, id, try std.mem.join(a, ", ", arms.items),
    });
}

pub fn emitMemberAccess(self: *Emitter, node: *ast_mod.Node, m: *const ast_mod.Member) ![]const u8 {
    if (m.property.* == .primary and !Emitter.isTypeOfCall(m.object)) {
        const storage = try self.storageValueType(m.object);
        var union_vt: ?ValType = null;
        var deref = false;
        // Narrowing changes `valueType` to the arm, but the emitted variable
        // still holds the union; the binding's declared type recovers that.
        if (m.object.* == .primary and m.object.primary.kind == .identifier) {
            if (self.lookupBindingOptional(m.object.primary.name)) |b| {
                if (b.ir_type) |irt| {
                    if (try self.valTypeFromIR(node, irt)) |declared| {
                        if (declared.kind == .union_) union_vt = declared;
                    }
                }
            }
        }
        if (union_vt == null and storage.kind == .union_) {
            union_vt = storage;
        } else if (union_vt == null and storage.kind == .pointer) {
            if (storage.payload) |payload| {
                if (payload.kind == .union_) {
                    union_vt = payload.*;
                    deref = true;
                }
            }
        }
        // If flow narrowing already reduced the object to a single arm, the
        // emitted expression is that arm's payload (a struct), so a direct
        // field access is correct; the union projection above would switch on
        // the payload struct and fail to compile.
        if (union_vt) |uvt| {
            const obj_vt = self.valueType(m.object) catch null;
            if (obj_vt == null or obj_vt.?.kind != .union_) {
                // narrowed (or unknown): fall through to normal field access
            } else {
                return emitUnionFieldAccess(self, node, m, uvt, deref, m.property.primary.name);
            }
        }
    }
    const target = (try resolveMemberField(self, node, m)) orelse {
        const name = if (m.property.* == .primary) m.property.primary.name else "?";
        if (self.valueType(m.object) catch null) |t| {
            return self.failAt(node, "'{s}' does not exist on type '{s}' (this might be a bug in llts: the typechecker should have caught it)", .{ name, t.display });
        }
        return self.failAt(node, "'{s}' does not exist on this value (this might be a bug in llts: the typechecker should have caught it)", .{name});
    };
    const obj_t = try self.valueType(m.object);
    const deref: []const u8 = if (obj_t.kind == .pointer) ".*" else "";
    const access = try std.fmt.allocPrint(self.arena.allocator(), "({s}){s}.{s}", .{
        try emitExpr(self, m.object), deref, target.zigName(),
    });
    // A flow-narrowed optional field (`@if (h.u != null) { h.u.name }`)
    // records the payload type for this member node while the storage
    // still holds a Zig optional. Project like the primary case in
    // `emitExpr`: unwrap the payload, which the guard proved non-null.
    // The null/never recorded types (the other guard arm) keep the raw
    // optional value, so whole-value uses there still work.
    const projected: []const u8 = blk: {
        if (target == .field and target.valueType().kind == .optional) {
            if (self.recordedType(node)) |rec_t| {
                const rec_peeled = ir.peelDefined(rec_t);
                if (rec_peeled != .union_ and rec_peeled != .null and rec_peeled != .never) {
                    break :blk try std.fmt.allocPrint(self.arena.allocator(), "({s} orelse unreachable)", .{access});
                }
            }
        }
        break :blk access;
    };
    return switch (target) {
        .builtin => |b| if (b.needs_int_cast)
            std.fmt.allocPrint(self.arena.allocator(), "@as({s}, @intCast({s}))", .{ b.vt.zig, projected })
        else
            projected,
        .field => projected,
    };
}

pub fn emitMember(self: *Emitter, node: *ast_mod.Node, m: *const ast_mod.Member) ![]const u8 {
    const a = self.arena.allocator();
    // Recorded member resolution wins over name-based enum/error lookup:
    // when the object denotes a *value* (its recorded type is a struct,
    // shape, union, or tuple), `obj.field` is a field access even if an
    // imported enum/error-set shares the object's name (`$Box =
    // Record{value: 42}` beside an imported `Box.value = 7`). A genuine
    // `Enum.Variant` records a type value for the object instead.
    const object_is_value: bool = blk: {
        if (localShadowsAlias(self, m.object)) break :blk true;
        const rec = self.recordedType(m.object) orelse break :blk false;
        break :blk switch (ir.peelDefined(rec)) {
            .struct_, .shape, .union_, .tuple => true,
            else => false,
        };
    };
    if (!object_is_value and m.object.* == .primary and m.property.* == .primary) {
        const object_name = m.object.primary.name;
        const member_name = m.property.primary.name;
        if (self.state.enumDefByName(object_name)) |ed| {
            const variant = member_name;
            if (ed.string_values) |values| {
                if (values.get(variant)) |s| return self.zigString(s);
            }
            const value = ed.variants.get(variant) orelse {
                return self.failAt(node, "native backend cannot resolve enum variant '{s}'", .{variant});
            };
            // A bare integer is a Zig `comptime_int`, which `print` rejects.
            return std.fmt.allocPrint(a, "@as(i64, {d})", .{value});
        }
        if (self.state.errorSetDefByName(object_name)) |ed| {
            if (ed.variants.contains(member_name)) {
                return std.fmt.allocPrint(a, "rt.err.make({s})", .{try self.zigString(member_name)});
            }
            return self.failAt(node, "native backend cannot resolve error member '{s}'", .{member_name});
        }
    }
    // Module-qualified enum value (`lib.Color.Green`).
    if (!object_is_value and m.property.* == .primary) {
        if (from_ast.resolveEnumName(self.state, m.object)) |ename| {
            if (self.state.enumDefByName(ename)) |ed| {
                const variant = m.property.primary.name;
                if (ed.string_values) |values| {
                    if (values.get(variant)) |s| return self.zigString(s);
                }
                const value = ed.variants.get(variant) orelse {
                    return self.failAt(node, "native backend cannot resolve enum variant '{s}'", .{variant});
                };
                return std.fmt.allocPrint(a, "@as(i64, {d})", .{value});
            }
        }
        if (from_ast.resolveErrorSetName(self.state, m.object)) |esname| {
            if (self.state.errorSetDefByName(esname)) |ed| {
                const member_name = m.property.primary.name;
                if (ed.variants.contains(member_name)) {
                    return std.fmt.allocPrint(a, "rt.err.make({s})", .{try self.zigString(member_name)});
                }
                return self.failAt(node, "native backend cannot resolve error member '{s}'", .{member_name});
            }
        }
    }
    if (m.property.* == .primary) {
        // `mod.CONST` / `mod.sub.CONST`: module globals are emitted under their
        // qualified `module::NAME` keys, so read the emitted binding directly.
        // Skip this when the object is a local that only shares the alias's name.
        if (!localShadowsAlias(self, m.object)) {
            if ((path_mod.tryResolveStaticPath(self.state, node) catch null)) |import_key| {
                if (self.state.externDefByName(import_key)) |ext| {
                    if (ext.kind == .data) return self.zigIdentifier(ext.symbol);
                }
                if (self.globals.get(import_key)) |g| return g.zig_name;
                // Module function value: `mod.add` as a first-class `@func` handle.
                if (self.state.hasFuncExact(import_key)) {
                    if (self.recordedType(node)) |rec_ir| {
                        if (ir.peelDefined(rec_ir) == .func) {
                            try self.trampolines_needed.put(import_key, {});
                            const vt = try self.valueType(node);
                            const zname = try self.fnName(import_key);
                            return std.fmt.allocPrint(a, "{s}{{ .env = null, .call = lls_trampoline_{s} }}", .{ vt.zig, zname });
                        }
                    }
                }
            }
        }
        const obj_t = try self.storageValueType(m.object);
        if (obj_t.kind == .error_value or obj_t.may_error) {
            const prop = m.property.primary.name;
            const object_code = try emitExpr(self, m.object);
            const err_code = if (obj_t.kind == .error_value)
                object_code
            else
                try std.fmt.allocPrint(a, "rt.err.expectError({s})", .{object_code});
            if (std.mem.eql(u8, prop, "message")) {
                return std.fmt.allocPrint(a, "({s}).message", .{err_code});
            }
        }
        if (obj_t.kind == .union_) {
            const prop = m.property.primary.name;
            const uinfo = try self.ensureUnionType(m.object, obj_t.display);
            if (uinfo.discrim_field) |df| {
                if (std.mem.eql(u8, prop, df)) {
                    const object_code = try emitExpr(self, m.object);
                    return std.fmt.allocPrint(a, "({s}).get_{s}()", .{ object_code, df });
                }
            }
        }
    }
    return emitMemberAccess(self, node, m);
}

/// True when `node` is an addressable place whose evaluation has no side
/// effects. Indexing such an array can borrow it through a pointer instead of
/// copying the whole aggregate into a temporary. Mirrors the place rule the
/// typechecker uses for `&` (identifier/register, field, deref).
fn isAddressablePlace(node: *ast_mod.Node) bool {
    return switch (node.*) {
        .primary => |p| p.kind == .identifier or p.kind == .register,
        .member => |m| isAddressablePlace(m.object),
        .unary => |u| std.mem.eql(u8, u.operator, "*") and isAddressablePlace(u.arg),
        else => false,
    };
}

pub fn emitIndex(self: *Emitter, node: *ast_mod.Node, ix: *const ast_mod.Index) ![]const u8 {
    if (ix.is_slice) return emitSlice(self, node, ix);

    const a = self.arena.allocator();
    var obj_t = try self.valueType(ix.object);
    var object_expr = try emitExpr(self, ix.object);
    // Indexing an optional place the checker accepted (flow-narrowed, or
    // recorded with its declared optional type after a write invalidated
    // the path fact): unwrap the payload the index operates on.
    if (obj_t.kind == .optional) {
        const payload = obj_t.payload orelse return self.failAt(node, "native backend cannot determine the payload type of '{s}'", .{obj_t.display});
        obj_t = payload.*;
        object_expr = try std.fmt.allocPrint(a, "({s} orelse unreachable)", .{object_expr});
    }
    if (obj_t.kind == .pointer) {
        const payload = obj_t.payload orelse return self.failAt(node, "native backend cannot determine the pointee type of '{s}'", .{obj_t.display});
        obj_t = payload.*;
        object_expr = try std.fmt.allocPrint(a, "({s}).*", .{object_expr});
    }
    if (obj_t.kind == .struct_) {
        if (try self.structInfoForValType(node, obj_t)) |info| {
            if (ix.index) |idx_node| {
                const idx_str = switch (idx_node.*) {
                    .literal => |lit| if (lit.literal_type == .number) lit.value else null,
                    else => null,
                };
                if (idx_str) |s| {
                    if (info.field_index.get(s)) |fidx| {
                        const field = info.fields[fidx];
                        return std.fmt.allocPrint(a, "({s}).{s}", .{ object_expr, field.zig_name });
                    }
                }
            }
        }
    }
    const word: []const u8 = switch (obj_t.kind) {
        .string => "String",
        .slice => "Slice",
        .array => "Array",
        else => return self.failAt(node, "native backend cannot index '{s}' yet", .{obj_t.display}),
    };
    const use: []const u8 = switch (obj_t.kind) {
        .string => "str",
        .slice => "slice",
        else => "arr",
    };
    const index_node = ix.index orelse return self.failAt(node, "expected index expression", .{});
    const index_code = try emitI64Operand(self, index_node);

    self.counter += 1;
    const id = self.counter;
    const idx_name = try std.fmt.allocPrint(a, "lls_idx_{d}", .{id});
    // Index reads nest (`a[0][1]`), and Zig rejects a reused label in the
    // enclosing block, so each one gets its own.
    const label = try std.fmt.allocPrint(a, "lls_idx_blk_{d}", .{id});
    const fmt = try std.fmt.allocPrint(a, "{s} index out of bounds: {{d}} (len {{d}}); use len({s})", .{ word, use });

    if (obj_t.kind == .array and obj_t.array_len != null and isAddressablePlace(ix.object)) {
        // Fixed arrays carry their length in the type. Borrow the place by
        // pointer so `s.data[i]` does not copy an entire array per read.
        const len = obj_t.array_len.?;
        const ptr_name = try std.fmt.allocPrint(a, "lls_idx_ptr_{d}", .{id});
        return std.fmt.allocPrint(a,
            \\{s}: {{
            \\    const {s} = &({s});
            \\    const {s}: i64 = {s};
            \\    if ({s} < 0 or {s} >= {d}) return rt.io.fail({s}, .{{ {s}, @as(i64, {d}) }});
            \\    break :{s} ({s}).*[@intCast({s})];
            \\}}
        , .{
            label,
            ptr_name, object_expr,
            idx_name, index_code,
            idx_name, idx_name, len, try self.zigString(fmt),
            idx_name, len,
            label, ptr_name, idx_name,
        });
    }

    const obj_name = try std.fmt.allocPrint(a, "lls_idx_obj_{d}", .{id});
    return std.fmt.allocPrint(a,
        \\{s}: {{
        \\    const {s}: {s} = {s};
        \\    const {s}: i64 = {s};
        \\    if ({s} < 0 or {s} >= @as(i64, @intCast({s}.len))) return rt.io.fail({s}, .{{ {s}, @as(i64, @intCast({s}.len)) }});
        \\    break :{s} {s}[@intCast({s})];
        \\}}
    , .{
        label,
        obj_name, obj_t.zig,  object_expr,
        idx_name, index_code, idx_name,
        idx_name, obj_name,   try self.zigString(fmt),
        idx_name, obj_name,   label, obj_name,
        idx_name,
    });
}

pub fn emitSlice(self: *Emitter, node: *ast_mod.Node, ix: *const ast_mod.Index) ![]const u8 {
    const a = self.arena.allocator();
    const src_t = try self.valueType(ix.object);
    var obj_t = src_t;
    var eff_src_t = src_t;
    var opt_wrapped = false;
    if (src_t.kind == .optional) {
        const payload = src_t.payload orelse return self.failAt(node, "native backend cannot determine the payload type of '{s}'", .{src_t.display});
        eff_src_t = payload.*;
        obj_t = eff_src_t;
        opt_wrapped = true;
    }
    if (eff_src_t.kind == .pointer) {
        const payload = eff_src_t.payload orelse return self.failAt(node, "native backend cannot determine the pointee type of '{s}'", .{eff_src_t.display});
        obj_t = payload.*;
    }
    if (obj_t.kind != .string and obj_t.kind != .slice and obj_t.kind != .array) {
        return self.failAt(node, "native backend cannot slice '{s}' yet", .{obj_t.display});
    }

    // Slices are borrowed views, not copies. For an array lvalue, take the
    // address of the original storage; for a `*[N]T`, slice the pointer
    // directly. Only temporary array values (literals/call results) need a
    // local copy.
    const aliases_array = if (eff_src_t.kind == .pointer)
        obj_t.kind == .array
    else
        obj_t.kind == .array and !opt_wrapped and Emitter.isPlaceNode(ix.object);

    var object_expr: []const u8 = undefined;
    var object_zig = obj_t.zig;
    if (aliases_array) {
        if (eff_src_t.kind == .pointer) {
            object_expr = try emitExpr(self, ix.object);
            if (opt_wrapped) {
                object_expr = try std.fmt.allocPrint(a, "({s} orelse unreachable)", .{object_expr});
            }
            object_zig = eff_src_t.zig;
        } else {
            object_expr = try emitAddressOf(self, node, ix.object);
            object_zig = try std.fmt.allocPrint(a, "*{s}", .{obj_t.zig});
        }
    } else if (eff_src_t.kind == .pointer) {
        var ptr_expr = try emitExpr(self, ix.object);
        if (opt_wrapped) {
            ptr_expr = try std.fmt.allocPrint(a, "({s} orelse unreachable)", .{ptr_expr});
        }
        object_expr = try std.fmt.allocPrint(a, "({s}).*", .{ptr_expr});
    } else {
        object_expr = try emitExpr(self, ix.object);
        if (opt_wrapped) {
            object_expr = try std.fmt.allocPrint(a, "({s} orelse unreachable)", .{object_expr});
        }
    }

    self.counter += 1;
    const id = self.counter;
    const obj_name = try std.fmt.allocPrint(a, "lls_slice_obj_{d}", .{id});
    const label = try std.fmt.allocPrint(a, "lls_slice_{d}", .{id});
    const lo_name = try std.fmt.allocPrint(a, "lls_slice_lo_{d}", .{id});
    const hi_name = try std.fmt.allocPrint(a, "lls_slice_hi_{d}", .{id});

    const lo_code = if (ix.index) |idx| try emitI64Operand(self, idx) else "0";
    const hi_code = if (ix.end) |end|
        try emitI64Operand(self, end)
    else
        try std.fmt.allocPrint(a, "@as(i64, @intCast({s}.len))", .{obj_name});

    // Copying a temporary mutable array keeps its mutability; borrowed arrays
    // are addressed above and must stay const bindings of the pointer.
    const obj_decl: []const u8 = if (obj_t.kind == .array and !aliases_array and !obj_t.is_const) "var" else "const";

    return std.fmt.allocPrint(a,
        \\{s}: {{
        \\    {s} {s}: {s} = {s};
        \\    const {s}: i64 = {s};
        \\    const {s}: i64 = {s};
        \\    if ({s} < 0 or {s} < {s} or {s} > @as(i64, @intCast({s}.len))) return rt.io.fail("Slice out of bounds: [{{d}}..{{d}}] (len {{d}})", .{{ {s}, {s}, @as(i64, @intCast({s}.len)) }});
        \\    break :{s} {s}[@intCast({s})..@intCast({s})];
        \\}}
    , .{
        label,   obj_decl, obj_name, object_zig, object_expr,
        lo_name, lo_code,  hi_name,  hi_code,    lo_name,
        hi_name, lo_name,  hi_name,  obj_name,   lo_name,
        hi_name, obj_name, label,    obj_name,   lo_name,
        hi_name,
    });
}

pub fn emitTupleLiteral(self: *Emitter, node: *ast_mod.Node, al: *const ast_mod.ArrayLiteral, target: ValType) ![]const u8 {
    const a = self.arena.allocator();
    const info = (try self.structInfoForValType(node, target)) orelse {
        return self.failAt(node, "native backend cannot determine tuple layout for '{s}'", .{target.display});
    };
    if (al.elements.len != info.fields.len) {
        return self.failAt(node, "tuple literal element count ({d}) does not match expected ({d})", .{ al.elements.len, info.fields.len });
    }
    var parts: std.ArrayList([]const u8) = .empty;
    for (al.elements, info.fields) |element, field| {
        const val_code = try emitValueCoerced(self, element, field.vt);
        try parts.append(a, try std.fmt.allocPrint(a, ".{s} = {s}", .{ field.zig_name, val_code }));
    }
    const joined = try std.mem.join(a, ", ", parts.items);
    return std.fmt.allocPrint(a, "{s}{{ {s} }}", .{ target.zig, joined });
}

pub fn emitArrayLiteral(self: *Emitter, node: *ast_mod.Node, al: *const ast_mod.ArrayLiteral, target: ValType) ![]const u8 {
    const a = self.arena.allocator();
    if (target.kind != .array or target.elem == null or target.array_len == null) {
        return self.failAt(node, "native backend needs a fixed array type for this array literal", .{});
    }
    const elem = target.elem.?;
    if (al.elements.len != target.array_len.?) {
        return self.failAt(node, "array literal length does not match '{s}'", .{target.display});
    }
    var parts: std.ArrayList([]const u8) = .empty;
    for (al.elements) |element| {
        try parts.append(a, try emitValueCoerced(self, element, elem.*));
    }
    if (parts.items.len == 0) {
        return std.fmt.allocPrint(a, "{s}{{}}", .{target.zig});
    }
    const joined = try std.mem.join(a, ", ", parts.items);
    return std.fmt.allocPrint(a, "{s}{{ {s} }}", .{ target.zig, joined });
}

pub fn emitCloneSlice(self: *Emitter, node: *ast_mod.Node, src: ValType, src_code: []const u8) ![]const u8 {
    const a = self.arena.allocator();
    const elem = src.elem orelse {
        return self.failAt(node, "native backend cannot determine the slice element type", .{});
    };
    self.counter += 1;
    const id = self.counter;
    const src_name = try std.fmt.allocPrint(a, "lls_slice_src_{d}", .{id});
    const buf_name = try std.fmt.allocPrint(a, "lls_slice_clone_buf_{d}", .{id});
    const dst_name = try std.fmt.allocPrint(a, "lls_slice_clone_dst_{d}", .{id});
    const item_name = try std.fmt.allocPrint(a, "lls_slice_item_{d}", .{id});
    const i_name = try std.fmt.allocPrint(a, "lls_slice_i_{d}", .{id});
    const label = try std.fmt.allocPrint(a, "lls_clone_blk_{d}", .{id});
    return std.fmt.allocPrint(a,
        \\{s}: {{
        \\    const {s}: {s} = {s};
        \\    const {s} = try rt.mem.allocArray(ctx, {s}.len, @sizeOf({s}), @alignOf({s}));
        \\    const {s}: [*]{s} = @ptrCast(@alignCast({s}.ptr));
        \\    for ({s}, 0..) |{s}, {s}| {s}[{s}] = {s};
        \\    break :{s} {s}[0..{s}.len];
        \\}}
    , .{
        label,
        src_name,  src.zig,  src_code,
        buf_name,  src_name, elem.zig,
        elem.zig,  dst_name, elem.zig,
        buf_name,  src_name, item_name,
        i_name,    dst_name, i_name,
        item_name, label,    dst_name, src_name,
    });
}

pub fn emitArrayToSlice(self: *Emitter, node: *ast_mod.Node, src: ValType, target: ValType, src_code: []const u8) ![]const u8 {
    const a = self.arena.allocator();
    const elem = target.elem orelse {
        return self.failAt(node, "native backend cannot determine the slice element type", .{});
    };
    const len = src.array_len orelse {
        return self.failAt(node, "native backend cannot determine the array length", .{});
    };
    self.counter += 1;
    const id = self.counter;
    const src_name = try std.fmt.allocPrint(a, "lls_arrcopy_src_{d}", .{id});
    const buf_name = try std.fmt.allocPrint(a, "lls_arrcopy_buf_{d}", .{id});
    const dst_name = try std.fmt.allocPrint(a, "lls_arrcopy_dst_{d}", .{id});
    const label = try std.fmt.allocPrint(a, "lls_arrcopy_blk_{d}", .{id});
    return std.fmt.allocPrint(a,
        \\{s}: {{
        \\    const {s}: {s} = {s};
        \\    const {s} = try rt.mem.allocArray(ctx, {d}, @sizeOf({s}), @alignOf({s}));
        \\    const {s}: *[{d}]{s} = @ptrCast(@alignCast({s}.ptr));
        \\    {s}.* = {s};
        \\    break :{s} {s}[0..{d}];
        \\}}
    , .{
        label,
        src_name, src.zig,  src_code,
        buf_name, len,      elem.zig,
        elem.zig, dst_name, len,
        elem.zig, buf_name, dst_name,
        src_name, label,   dst_name, len,
    });
}

pub fn emitSliceLiteral(self: *Emitter, node: *ast_mod.Node, al: *const ast_mod.ArrayLiteral, target: ValType) ![]const u8 {
    const a = self.arena.allocator();
    const elem = target.elem orelse {
        return self.failAt(node, "native backend cannot determine the slice element type", .{});
    };
    var parts: std.ArrayList([]const u8) = .empty;
    for (al.elements) |element| {
        try parts.append(a, try emitValueCoerced(self, element, elem.*));
    }
    const joined = if (parts.items.len == 0) "" else try std.mem.join(a, ", ", parts.items);
    self.counter += 1;
    const id = self.counter;
    const buf_name = try std.fmt.allocPrint(a, "lls_slice_buf_{d}", .{id});
    const arr_name = try std.fmt.allocPrint(a, "lls_slice_arr_{d}", .{id});
    const label = try std.fmt.allocPrint(a, "lls_slicelit_blk_{d}", .{id});
    return std.fmt.allocPrint(a,
        \\{s}: {{
        \\    const {s} = try rt.mem.allocArray(ctx, {d}, @sizeOf({s}), @alignOf({s}));
        \\    const {s}: *[{d}]{s} = @ptrCast(@alignCast({s}.ptr));
        \\    {s}.* = [{d}]{s}{{ {s} }};
        \\    break :{s} {s}[0..{d}];
        \\}}
    , .{
        label,
        buf_name, al.elements.len, elem.zig, elem.zig,
        arr_name, al.elements.len, elem.zig, buf_name,
        arr_name, al.elements.len, elem.zig, joined,
        label, arr_name, al.elements.len,
    });
}

pub fn emitStructLiteral(self: *Emitter, node: *ast_mod.Node, si: *const ast_mod.StructInit, target: ValType) ![]const u8 {
    const a = self.arena.allocator();
    if (target.kind != .struct_) {
        return self.failAt(node, "native backend needs a struct type for this initializer", .{});
    }
    const info = try self.ensureStructType(node, target.display);
    var parts: std.ArrayList([]const u8) = .empty;
    for (info.fields) |field| {
        var provided: ?*ast_mod.Node = null;
        for (si.fields) |init_field| {
            if (std.mem.eql(u8, init_field.name, field.name)) {
                provided = init_field.value;
                break;
            }
        }
        const code = if (provided) |value|
            try emitValueCoerced(self, value, field.vt)
        else if (field.default_zig.len > 0)
            field.default_zig
        else
            try unit_mod.zeroValue(self, field.vt);
        try parts.append(a, try std.fmt.allocPrint(a, ".{s} = {s}", .{ field.zig_name, code }));
    }
    if (parts.items.len == 0) {
        return std.fmt.allocPrint(a, "{s}{{}}", .{info.zig_name});
    }
    const joined = try std.mem.join(a, ", ", parts.items);
    return std.fmt.allocPrint(a, "{s}{{ {s} }}", .{ info.zig_name, joined });
}

pub fn emitOptionalUnwrap(self: *Emitter, node: *ast_mod.Node, u: *const ast_mod.UnwrapExpr) ![]const u8 {
    _ = node;
    const vt = try self.valueType(u.expression);
    // `?T` normally classifies as `.optional`; a display spelling that starts
    // with `?` covers the shapes that keep a union classification.
    const is_optional = vt.kind == .optional or
        (vt.display.len > 0 and vt.display[0] == '?');
    if (!is_optional) return emitExpr(self, u.expression);
    return std.fmt.allocPrint(self.arena.allocator(), "({s} orelse return rt.io.failMsg(\"Attempted to unwrap null\"))", .{
        try emitExpr(self, u.expression),
    });
}

pub fn f64Code(self: *Emitter, code: []const u8, t: ValType) ![]const u8 {
    if (std.mem.eql(u8, t.zig, "f32")) {
        return std.fmt.allocPrint(self.arena.allocator(), "@as(f64, @floatCast({s}))", .{code});
    }
    return code;
}

pub fn i64Code(self: *Emitter, code: []const u8, t: ValType) ![]const u8 {
    if (t.isU64()) return std.fmt.allocPrint(self.arena.allocator(), "@as(i64, @bitCast({s}))", .{code});
    return code;
}

fn isByteSliceType(t: ValType) bool {
    if (t.kind == .string) return true;
    if (t.kind == .slice and t.elem != null and std.mem.eql(u8, t.elem.?.zig, "u8")) return true;
    return false;
}

pub fn isStringy(self: *Emitter, node: *ast_mod.Node) !bool {
    const t = try self.valueType(node);
    return t.kind == .string;
}

fn isStringBufferPtr(self: *Emitter, node: *ast_mod.Node) !bool {
    const t = try self.valueType(node);
    return t.kind == .pointer and t.payload != null and t.payload.?.kind == .string;
}

pub fn wrapWidth(self: *Emitter, t: ValType, expr: []const u8) ![]const u8 {
    const a = self.arena.allocator();
    if (t.isI64()) return expr;
    if (t.isU64()) return std.fmt.allocPrint(a, "@as(u64, @bitCast({s}))", .{expr});
    if (t.kind == .bool) return std.fmt.allocPrint(a, "({s} != 0)", .{expr});
    return std.fmt.allocPrint(a, "@as({s}, @intCast({s}))", .{ t.zig, expr });
}

pub fn isComparison(op: []const u8) bool {
    return std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=") or
        std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<=") or
        std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">=");
}

pub fn isBareIntLiteral(node: *ast_mod.Node) bool {
    return isIntLiteral(node);
}

pub fn isIntLiteral(node: *ast_mod.Node) bool {
    if (node.* != .literal) return false;
    const lit = node.literal;
    return switch (lit.literal_type) {
        .number => std.mem.indexOfScalar(u8, lit.value, '.') == null and
            std.mem.indexOfScalar(u8, lit.value, 'e') == null and
            std.mem.indexOfScalar(u8, lit.value, 'E') == null,
        .hex, .octal, .binary => true,
        else => false,
    };
}

pub fn isNumericLiteral(node: *ast_mod.Node) bool {
    if (node.* != .literal) return false;
    return switch (node.literal.literal_type) {
        .number, .hex, .octal, .binary => true,
        else => false,
    };
}

fn emitNameOfEnum(self: *Emitter, node: *ast_mod.Node, ename: []const u8, arg: *ast_mod.Node) ![]const u8 {
    const a = self.arena.allocator();
    const ed = self.state.enumDefByName(ename) orelse {
        return self.failAt(node, "native backend cannot resolve enum type '{s}' for @nameOf", .{ename});
    };

    const Entry = struct { name: []const u8, val: i32 };
    var variants: std.ArrayList(Entry) = .empty;
    defer variants.deinit(a);
    var it = ed.variants.iterator();
    while (it.next()) |e| {
        try variants.append(a, .{ .name = e.key_ptr.*, .val = e.value_ptr.* });
    }
    std.mem.sort(Entry, variants.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return x.val < y.val;
        }
    }.less);

    self.counter += 1;
    const id = self.counter;
    const arg_code = try emitExpr(self, arg);

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    if (ed.isString()) {
        const values = ed.string_values.?;
        try w.print("blk: {{ const lls_nameof_{d} = {s}; ", .{ id, arg_code });
        for (variants.items) |item| {
            const s = values.get(item.name) orelse continue;
            try w.print("if (rt.arith.eqStr(lls_nameof_{d}, {s})) break :blk {s}; ", .{
                id, try self.zigString(s), try self.zigString(item.name),
            });
        }
        try w.writeAll("break :blk \"\"; }");
        return a.dupe(u8, out.writer.buffer[0..out.writer.end]);
    }

    try w.print("blk: {{ const lls_nameof_{d}: i64 = {s}; break :blk switch (lls_nameof_{d}) {{ ", .{
        id, arg_code, id,
    });
    var prev: ?i32 = null;
    for (variants.items) |item| {
        if (prev != null and prev.? == item.val) continue;
        prev = item.val;
        try w.print("{d} => {s}, ", .{ item.val, try self.zigString(item.name) });
    }
    try w.writeAll("else => \"\", }; }");
    return a.dupe(u8, out.writer.buffer[0..out.writer.end]);
}

fn exprHasEffects(node: *ast_mod.Node) bool {
    return switch (node.*) {
        .call, .index, .try_expr, .unwrap_expr => true,
        .binary => |b| exprHasEffects(b.left) or exprHasEffects(b.right),
        .unary => |u| exprHasEffects(u.arg),
        .member => |m| exprHasEffects(m.object),
        .array_literal => |al| blk: {
            for (al.elements) |e| if (exprHasEffects(e)) break :blk true;
            break :blk false;
        },
        .struct_init => |si| blk: {
            for (si.fields) |f| if (exprHasEffects(f.value)) break :blk true;
            break :blk false;
        },
        .error_expr => |e| blk: {
            for (e.args) |arg| if (exprHasEffects(arg)) break :blk true;
            break :blk false;
        },
        .comptime_expr => |ce| exprHasEffects(ce.expr),
        else => false,
    };
}

/// `@zeroed(T)` — materialize the zero value of `vt` as a Zig expression.
/// Scalars and optionals are immediates; slices become a real empty slice
/// (never an all-zero pointer); arrays and structs are built field by field so
/// padding and non-bit-zero representations cannot leak garbage.
fn emitZeroed(self: *Emitter, node: *ast_mod.Node, vt: ValType) anyerror![]const u8 {
    const a = self.arena.allocator();
    switch (vt.kind) {
        // Immediates are explicitly typed: `print(@zeroed(i64))` must not leave
        // Zig to infer a `comptime_int`.
        .int, .float => return std.fmt.allocPrint(a, "0", .{}),
        .bool => return if (std.mem.eql(u8, vt.zig, "bool"))
            "@as(bool, false)"
        else
            std.fmt.allocPrint(a, "@as({s}, 0)", .{vt.zig}),
        .null_value, .optional => return "null",
        .string => return "\"\"",
        .slice => {
            const elem = vt.elem orelse {
                return self.failAt(node, "native backend cannot determine the slice element type", .{});
            };
            self.counter += 1;
            const id = self.counter;
            return std.fmt.allocPrint(a,
                \\lls_zero_blk_{d}: {{
                \\    const lls_zero_buf_{d} = try rt.mem.allocArray(ctx, 0, @sizeOf({s}), @alignOf({s}));
                \\    break :lls_zero_blk_{d} @as([*]{s}, @ptrCast(@alignCast(lls_zero_buf_{d}.ptr)))[0..0];
                \\}}
            , .{ id, id, elem.zig, elem.zig, id, elem.zig, id });
        },
        .array => {
            const elem = vt.elem orelse {
                return self.failAt(node, "native backend cannot determine the array element type", .{});
            };
            const len = vt.array_len orelse {
                return self.failAt(node, "native backend cannot determine the array length", .{});
            };
            if (len == 0) return std.fmt.allocPrint(a, "{s}{{}}", .{vt.zig});
            const zero = try emitZeroed(self, node, elem.*);
            return std.fmt.allocPrint(a, "@as({s}, @splat({s}))", .{ vt.zig, zero });
        },
        .struct_ => {
            const info = try self.ensureStructType(node, vt.display);
            if (info.fields.len == 0) return std.fmt.allocPrint(a, "{s}{{}}", .{info.zig_name});

            // Zero the whole slot first so padding bytes are deterministic, then
            // write only the parts whose zero is not all-zero bits (a slice's
            // empty value needs a real non-null pointer).
            var needs_store = false;
            for (info.fields) |field| {
                if (!try zeroIsBitwise(self, node, field.vt)) {
                    needs_store = true;
                    break;
                }
            }
            self.counter += 1;
            const id = self.counter;
            if (!needs_store) {
                return std.fmt.allocPrint(a,
                    \\lls_zero_blk_{d}: {{
                    \\    var lls_zero_{d}: {s} = undefined;
                    \\    @memset(std.mem.asBytes(&lls_zero_{d}), 0);
                    \\    break :lls_zero_blk_{d} lls_zero_{d};
                    \\}}
                , .{ id, id, info.zig_name, id, id, id });
            }
            var stores: std.ArrayList([]const u8) = .empty;
            for (info.fields) |field| {
                if (try zeroIsBitwise(self, node, field.vt)) continue;
                const zero = try emitZeroed(self, node, field.vt);
                try stores.append(a, try std.fmt.allocPrint(a, "    lls_zero_{d}.{s} = {s};\n", .{
                    id, field.zig_name, zero,
                }));
            }
            return std.fmt.allocPrint(a,
                \\lls_zero_blk_{d}: {{
                \\    var lls_zero_{d}: {s} = undefined;
                \\    @memset(std.mem.asBytes(&lls_zero_{d}), 0);
                \\{s}    break :lls_zero_blk_{d} lls_zero_{d};
                \\}}
            , .{ id, id, info.zig_name, id, try std.mem.join(a, "", stores.items), id, id });
        },
        else => return self.failAt(node, "native backend cannot produce a zero value for '{s}'", .{vt.display}),
    }
}

/// True when `vt`'s zero value is represented entirely by zero bits, so a
/// whole-slot memset is enough (and zeroes padding too).
fn zeroIsBitwise(self: *Emitter, node: *ast_mod.Node, vt: ValType) anyerror!bool {
    switch (vt.kind) {
        .int, .float, .bool, .null_value, .optional => return true,
        .array => return vt.elem != null and try zeroIsBitwise(self, node, vt.elem.?.*),
        .struct_ => {
            const info = try self.ensureStructType(node, vt.display);
            for (info.fields) |field| {
                if (!try zeroIsBitwise(self, node, field.vt)) return false;
            }
            return true;
        },
        else => return false,
    }
}
