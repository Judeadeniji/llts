const std = @import("std");
const ast_mod = @import("../../../ast/root.zig");
const state_mod = @import("../../state.zig");
const from_ast = @import("../../typecheck/from_ast.zig");
const ir = @import("../../typecheck/ir.zig");
const root_mod = @import("root.zig");
const stmt_mod = @import("stmt.zig");
const expr_mod = @import("expr.zig");
const const_eval_mod = @import("../../const_eval.zig");
const widths_mod = @import("../../widths.zig");
const Emitter = root_mod.Emitter;
const ValType = root_mod.ValType;
const Binding = root_mod.Binding;
const Global = root_mod.Global;

pub fn collectGlobals(self: *Emitter) !void {
    const a = self.arena.allocator();
    for (self.doc.statements) |s| {
        if (s.* != .declaration) continue;
        const d = &s.declaration;
        if (root_mod.isImportDecl(d)) continue;
        if (self.reach) |r| {
            if (!r.shouldEmitTopLevel(self.doc, s)) continue;
        }
        if (self.globals.contains(d.name)) continue;
        const fn_key: ?[]const u8 = self.resolveStaticFunctionKey(d.value);
        const module_path = if (fn_key == null) self.resolveModuleValue(d.value) else null;
        const display = if (fn_key != null)
            "func"
        else if (module_path != null)
            "module"
        else
            self.displayForDeclValue(d) catch |err| switch (err) {
                error.CompileError => return error.CompileError,
                else => return err,
            };
        const g = try a.create(Global);
        g.* = .{
            .name = d.name,
            .zig_name = try self.globalName(d.name),
            .display = display,
            .ir_type = if (fn_key != null or module_path != null) null else self.declaredIRType(d),
            .node = s,
            .fn_key = fn_key,
            .module_path = module_path,
        };
        if (d.is_const and fn_key == null and module_path == null) {
            const maybe_cval = self.state.const_values.get(d.name) orelse self.state.comptime_node_values.get(d.value);
            if (maybe_cval) |cval| {
                if (d.type_annotation) |ta| {
                    if (ta.* == .primary and ta.primary.kind == .identifier) {
                        if (widths_mod.fromName(ta.primary.name)) |w| {
                            try const_eval_mod.checkFitsWidth(self.state, cval, w);
                        }
                    }
                }
                const is_table = switch (cval) {
                    .array, .tuple, .struct_val => true,
                    else => false,
                };
                const should_be_static = d.value.* == .comptime_expr or is_table;
                if (should_be_static) {
                    if (self.valTypeFor(s, g.ir_type, g.display) catch null) |vt| {
                        if (constValueZig(self, s, vt, cval) catch null) |txt| {
                            g.is_static_const = true;
                            g.const_text = txt;
                        }
                    }
                }
            }
        }
        try self.globals.put(d.name, g);
    }
}

pub fn emitEntry(self: *Emitter) !void {
    try self.writer.writeAll(
        \\fn lls_finish(err: anyerror) noreturn {
        \\    if (err == error.OutOfMemory) {
        \\        rt.io.failMsg("Out of memory") catch {};
        \\    }
        \\    rt.exitProcess(1);
        \\}
        \\
        \\pub fn main(init: std.process.Init) void {
        \\    var ctx = rt.Context.init(.{}) catch {
        \\        rt.io.writeStderr("Error: out of memory\n");
        \\        rt.exitProcess(1);
        \\    };
        \\    ctx.setTraceSites(lls_trace_sites[0..]);
        \\    ctx.activate();
        \\    rt.test_runner.active_ctx = &ctx;
        \\    rt.process.init(&ctx, init.minimal.args) catch |err| lls_finish(err);
        \\    defer rt.test_runner.active_ctx = null;
        \\    defer ctx.deinit();
        \\    _ = lls_top_level(&ctx) catch |err| lls_finish(err);
        \\
    );
    self.indent = 1;
    try self.writeIndent();
    const main_t = if (self.state.funcDefByName("main")) |def| try functionReturnType(self, "main", def) else null;
    if (main_t) |t| {
        if (t.may_error) {
            try self.writer.print("const lls_main_result = {s}(&ctx) catch |err| lls_finish(err);\n", .{try self.fnName("main")});
            try self.writeIndent();
            if (t.kind == .error_value) {
                try self.writer.writeAll("rt.io.failMsg(lls_main_result.message) catch {};\n");
                try self.writeIndent();
                try self.writer.writeAll("rt.exitProcess(1);\n");
            } else {
                try self.writer.writeAll("switch (lls_main_result) {\n");
                self.indent += 1;
                try self.writeIndent();
                try self.writer.writeAll(".ok => {},\n");
                try self.writeIndent();
                try self.writer.writeAll(".err => |e| {\n");
                self.indent += 1;
                try self.writeIndent();
                try self.writer.writeAll("rt.io.failMsg(e.message) catch {};\n");
                try self.writeIndent();
                try self.writer.writeAll("rt.exitProcess(1);\n");
                self.indent -= 1;
                try self.writeIndent();
                try self.writer.writeAll("},\n");
                self.indent -= 1;
                try self.writeIndent();
                try self.writer.writeAll("}\n");
            }
        } else {
            try self.writer.print("_ = {s}(&ctx) catch |err| lls_finish(err);\n", .{try self.fnName("main")});
        }
    } else {
        try self.writer.print("_ = {s}(&ctx) catch |err| lls_finish(err);\n", .{try self.fnName("main")});
    }
    try self.writer.writeAll("}\n");
}

fn emitFramePrologue(self: *Emitter, func_name: []const u8, file: []const u8) !void {
    self.current_trace_func = func_name;
    self.current_trace_file = file;
    if (self.options.release) {
        try self.writeIndent();
        try self.writer.writeAll("const _mark = ctx.enterFrame();\n");
        try self.writeIndent();
        try self.writer.writeAll("defer ctx.leaveFrame(_mark);\n");
        return;
    }
    const entry_site = try self.addTraceSite(func_name, file, 0, 0);
    try self.writeIndent();
    try self.writer.print("const _mark = try ctx.enterFunction({d});\n", .{entry_site});
    try self.writeIndent();
    try self.writer.writeAll("defer ctx.leaveFunction(_mark);\n");
}

/// Write a fully rendered function, inserting a `@setEvalBranchQuota` right
/// after its opening brace.
///
/// Zig charges the enclosing function's comptime branch quota for every inline
/// helper it expands. A large generated function (a long `main`, a big closure)
/// therefore trips the default 1000-branch limit even though the equivalent
/// hand-written Zig is fine. The fix is Zig's own idiom (see `std.Io.Writer`):
/// size the quota from the body that was actually produced, so it grows with
/// the generated code instead of hard-coding a fixed ceiling.
///
/// The function is emitted into a scratch buffer first so its final size — and
/// therefore the quota — is known before the header is written.
fn emitWithQuota(self: *Emitter, text: []const u8) !void {
    const brace = std.mem.indexOfScalar(u8, text, '{') orelse {
        try self.writer.writeAll(text);
        return;
    };
    var lines: usize = 0;
    for (text) |c| {
        if (c == '\n') lines += 1;
    }
    const quota = 4096 + lines * 8 + text.len / 8;
    try self.writer.writeAll(text[0 .. brace + 1]);
    try self.writer.print("\n    @setEvalBranchQuota({d});", .{quota});
    try self.writer.writeAll(text[brace + 1 ..]);
}

pub fn emitFunction(self: *Emitter, name: []const u8, def: state_mod.FunctionDef) !void {
    if (def.node.* != .function_decl) {
        return self.failAt(def.node, "native backend cannot emit non-function '{s}'", .{name});
    }
    const f = &def.node.function_decl;
    const params = switch (f.params.*) {
        .params => |p| p.params,
        else => return self.failAt(f.params, "native backend cannot emit this parameter list", .{}),
    };

    try prepareFunction(self, f, params, self.methodStructFor(name));
    const ret = try functionReturnType(self, name, def);
    self.cur_ret = ret;

    var body_buf: std.Io.Writer.Allocating = .init(self.arena.allocator());
    defer body_buf.deinit();
    const saved_writer = self.writer;
    self.writer = &body_buf.writer;
    errdefer self.writer = saved_writer;

    const zig_fn = try self.fnName(name);
    try self.writer.print("fn {s}(ctx: *rt.Context", .{zig_fn});
    for (self.params.items) |p| {
        try self.writer.print(", {s}: {s}", .{ p.arg_name, p.zig });
    }
    try self.writer.print(") anyerror!{s} {{\n", .{ret.zig});
    self.indent = 1;

    const file = if (f.loc.path.len > 0) f.loc.path else self.doc.path;
    try emitFramePrologue(self, name, file);
    try emitClosureEnvLocals(self, def.closure_ids.items);

    try emitParameterCopies(self);

    const block = switch (f.body.*) {
        .block => |b| b,
        else => return self.failAt(f.body, "native backend expects a block body", .{}),
    };
    self.pushScope();
    try stmt_mod.emitStatements(self, block.statements);
    try self.emitDeferredAtScopeEnd(block.statements);
    // Emission stops at the first terminating statement, so an earlier
    // return makes any following statements (and the implicit return)
    // unreachable.
    const terminates = self.statementsTerminate(block.statements);
    if (!terminates and ret.may_error) {
        if (ret.kind == .error_value) {
            self.popScope();
            return self.failAt(f.body, "function returning '{s}' must return an error value", .{ret.display});
        }
        const success = ret.success orelse {
            self.popScope();
            return self.failAt(f.body, "native backend cannot determine the success type of '{s}'", .{ret.display});
        };
        try self.writeIndent();
        if (success.kind == .void) {
            try self.writer.writeAll("return .{ .ok = {} };\n");
        } else {
            try self.writer.print("return .{{ .ok = {s} }};\n", .{try zeroValue(self, success.*)});
        }
    }
    self.popScope();

    try self.writer.writeAll("}\n\n");
    self.writer = saved_writer;
    try emitWithQuota(self, body_buf.writer.buffer[0..body_buf.writer.end]);
}

pub fn emitFunctions(self: *Emitter) !void {
    const a = self.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    if (self.reach) |r| {
        var it = r.functions.keyIterator();
        while (it.next()) |name| try names.append(a, name.*);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    for (names.items) |name| {
        const def = self.state.funcDefByName(name) orelse continue;
        // Declaration-boundary recovery: an unsupported function is reported
        // and the rest are still emitted (the output is discarded anyway when
        // any diagnostic was recorded).
        emitFunction(self, name, def) catch |err| switch (err) {
            error.CompileError => {
                self.resetItemState();
                continue;
            },
            else => |e| return e,
        };
    }
}

pub fn emitClosures(self: *Emitter) !void {
    const a = self.arena.allocator();

    // 1. Sort closure ids so output is deterministic
    var closure_ids: std.ArrayList(u32) = .empty;
    var it = self.state.closures.valueIterator();
    while (it.next()) |info| {
        try closure_ids.append(a, info.id);
    }
    std.mem.sort(u32, closure_ids.items, {}, struct {
        fn lessThan(_: void, lhs: u32, rhs: u32) bool {
            return lhs < rhs;
        }
    }.lessThan);

    // 2. Emit environment structs
    for (closure_ids.items) |id| {
        var info_opt: ?state_mod.ClosureInfo = null;
        var cit = self.state.closures.valueIterator();
        while (cit.next()) |info| {
            if (info.id == id) {
                info_opt = info.*;
                break;
            }
        }
        const info = info_opt orelse continue;
        if (info.captures.len == 0) continue;

        try self.writer.print("const lls_env_{d} = struct {{\n", .{info.id});
        self.indent += 1;
        for (info.captures) |cap| {
            const cap_vt = (try self.valTypeOfIR(info.node, cap.ir_type));
            try self.writeIndent();
            if (cap.is_mutated) {
                try self.writer.print("{s}: *{s},\n", .{ cap.name, cap_vt.zig });
            } else {
                try self.writer.print("{s}: {s},\n", .{ cap.name, cap_vt.zig });
            }
        }
        self.indent -= 1;
        try self.writeIndent();
        try self.writer.writeAll("};\n\n");
    }

    // 3. Emit closure execution functions
    for (closure_ids.items) |id| {
        var info_opt: ?state_mod.ClosureInfo = null;
        var cit = self.state.closures.valueIterator();
        while (cit.next()) |info| {
            if (info.id == id) {
                info_opt = info.*;
                break;
            }
        }
        const info = info_opt orelse continue;
        emitSingleClosure(self, info) catch |err| switch (err) {
            error.CompileError => {
                self.resetItemState();
                continue;
            },
            else => |e| return e,
        };
    }
}

fn emitClosureEnvLocals(self: *Emitter, closure_ids: []const u32) !void {
    for (closure_ids) |cid| {
        var cit = self.state.closures.valueIterator();
        while (cit.next()) |cinfo| {
            if (cinfo.id == cid and !cinfo.escapes and cinfo.captures.len > 0) {
                try self.writeIndent();
                try self.writer.print("var lls_env_stack_{d}: lls_env_{d} = undefined;\n", .{ cid, cid });
                break;
            }
        }
    }
}

fn emitSingleClosure(self: *Emitter, info: state_mod.ClosureInfo) !void {
    const a = self.arena.allocator();
    const f = &info.node.function_decl;
    const params = switch (f.params.*) {
        .params => |p| p.params,
        else => return self.failAt(f.params, "native backend cannot emit closure parameter list", .{}),
    };

    try prepareFunction(self, f, params, null);
    const ret = try self.valTypeOfIR(info.node, info.ret_ir);
    self.cur_ret = ret;

    var body_buf: std.Io.Writer.Allocating = .init(self.arena.allocator());
    defer body_buf.deinit();
    const saved_writer = self.writer;
    self.writer = &body_buf.writer;
    errdefer self.writer = saved_writer;

    try self.writer.print("fn lls_closure_fn_{d}(ctx: *rt.Context, env_raw: ?*anyopaque", .{info.id});
    for (self.params.items) |p| {
        try self.writer.print(", {s}: {s}", .{ p.arg_name, p.zig });
    }
    try self.writer.print(") anyerror!{s} {{\n", .{ret.zig});
    self.indent = 1;

    const file = if (f.loc.path.len > 0) f.loc.path else self.doc.path;
    try emitFramePrologue(self, info.name, file);
    try emitClosureEnvLocals(self, info.child_closure_ids.items);

    // The context is always consumed by the frame bookkeeping above; the
    // environment is not, so a capture-free closure would leave `env_raw`
    // unused in the emitted Zig.
    if (info.captures.len == 0) {
        try self.writeIndent();
        try self.writer.writeAll("_ = &env_raw;\n");
    }

    // Unpack environment into scope
    if (info.captures.len > 0) {
        try self.writeIndent();
        try self.writer.print("const env: *lls_env_{d} = @ptrCast(@alignCast(env_raw.?));\n", .{info.id});
        for (info.captures) |cap| {
            const cap_vt = try self.valTypeOfIR(info.node, cap.ir_type);
            const b = try a.create(Binding);
            b.* = .{
                .name = cap.name,
                .zig_name = if (cap.is_mutated)
                    try std.fmt.allocPrint(a, "env.{s}.*", .{cap.name})
                else
                    try std.fmt.allocPrint(a, "env.{s}", .{cap.name}),
                .display = cap_vt.display,
                .ir_type = cap.ir_type,
                .read = true,
                .assigned = cap.is_mutated,
                .reassigned = cap.is_mutated,
            };
            try self.scopes.items[0].put(cap.name, b);
        }
    }

    try emitParameterCopies(self);

    const block = switch (f.body.*) {
        .block => |b| b,
        else => return self.failAt(f.body, "native backend expects a block body", .{}),
    };
    self.pushScope();
    try stmt_mod.emitStatements(self, block.statements);
    try self.emitDeferredAtScopeEnd(block.statements);
    // Emission stops at the first terminating statement, so an earlier
    // return makes any following statements (and the implicit return)
    // unreachable.
    const terminates = self.statementsTerminate(block.statements);
    if (!terminates and ret.may_error) {
        if (ret.kind == .error_value) {
            self.popScope();
            return self.failAt(f.body, "function returning '{s}' must return an error value", .{ret.display});
        }
        const success = ret.success orelse {
            self.popScope();
            return self.failAt(f.body, "native backend cannot determine the success type of '{s}'", .{ret.display});
        };
        try self.writeIndent();
        if (success.kind == .void) {
            try self.writer.writeAll("return .{ .ok = {} };\n");
        } else {
            try self.writer.print("return .{{ .ok = {s} }};\n", .{try zeroValue(self, success.*)});
        }
    }
    self.popScope();

    try self.writer.writeAll("}\n\n");
    self.writer = saved_writer;
    try emitWithQuota(self, body_buf.writer.buffer[0..body_buf.writer.end]);
}

pub fn emitTrampolines(self: *Emitter) !void {
    var it = self.trampolines_needed.keyIterator();
    while (it.next()) |fn_name_ptr| {
        emitTrampoline(self, fn_name_ptr.*) catch |err| switch (err) {
            error.CompileError => continue,
            else => |e| return e,
        };
    }
}

pub fn emitCCallbackThunks(self: *Emitter) !void {
    var it = self.c_callbacks_needed.keyIterator();
    while (it.next()) |fn_name_ptr| {
        emitCCallbackThunk(self, fn_name_ptr.*) catch |err| switch (err) {
            error.CompileError => continue,
            else => |e| return e,
        };
    }
    try emitCCallbackClosureSlots(self);
}

/// Slot + trampoline pairs for closures handed to C for the duration of one
/// call. The trampoline is C-ABI, so it finds the active context through the
/// global `lls_active_ctx` and the closure through its slot.
fn emitCCallbackClosureSlots(self: *Emitter) !void {
    for (self.c_callback_slots.items) |slot| {
        if (slot.mode == .queue or slot.mode == .persistent) {
            // Locked storage shared by both escaping modes; only the
            // container and the trampoline's consumption differ: `.queue`
            // (spawn) pops one env per invocation, `.persistent` reads the
            // latest registration without consuming it.
            if (slot.mode == .queue) {
                const inner = if (std.mem.startsWith(u8, slot.slot_zig, "?")) slot.slot_zig[1..] else slot.slot_zig;
                try self.writer.print("var {s}: std.ArrayList({s}) = .empty;\n", .{ slot.slot, inner });
            } else {
                try self.writer.print("var {s}: {s} = null;\n", .{ slot.slot, slot.slot_zig });
            }
            try self.writer.print("var {s}_mtx: std.atomic.Mutex = .unlocked;\n", .{slot.slot});
            // The trampoline must match the C callback signature exactly —
            // parameterized `@task(X): R` parameters forward their C
            // arguments (and produce the return value) just like the
            // synchronous trampoline below; only the storage differs
            // (locked storage instead of a plain slot).
            try self.writer.print("fn {s}(", .{slot.tramp});
            for (slot.params.items, 0..) |p_zig, i| {
                if (i > 0) try self.writer.writeAll(", ");
                try self.writer.print("arg_{d}: {s}", .{ i, p_zig });
            }
            try self.writer.print(") callconv(.c) {s} {{\n", .{slot.ret_zig});
            try self.writer.writeAll("    const ctx = rt.test_runner.active_ctx orelse ");
            const fallback: ?[]const u8 = if (std.mem.eql(u8, slot.ret_zig, "void")) null else try zeroValue(self, slot.ret);
            if (fallback) |fb| {
                try self.writer.print("return {s};\n", .{fb});
            } else {
                try self.writer.writeAll("return;\n");
            }
            try self.writer.writeAll("    while (!");
            try self.writer.print("{s}_mtx.tryLock()) std.Thread.yield() catch {{}};\n", .{slot.slot});
            if (slot.mode == .queue) {
                try self.writer.print("    const cb = if ({s}.items.len > 0) {s}.orderedRemove(0) else null;\n", .{ slot.slot, slot.slot });
            } else {
                try self.writer.print("    const cb = {s};\n", .{slot.slot});
            }
            try self.writer.print("    {s}_mtx.unlock();\n", .{slot.slot});
            if (fallback) |fb| {
                try self.writer.writeAll("    if (cb) |c| return c.call(ctx, c.env");
                for (slot.params.items, 0..) |_, i| {
                    try self.writer.print(", arg_{d}", .{i});
                }
                try self.writer.print(") catch {s};\n", .{fb});
                try self.writer.print("    return {s};\n", .{fb});
            } else {
                try self.writer.writeAll("    if (cb) |c| c.call(ctx, c.env");
                for (slot.params.items, 0..) |_, i| {
                    try self.writer.print(", arg_{d}", .{i});
                }
                try self.writer.writeAll(") catch {};\n");
            }
            try self.writer.writeAll("}\n\n");
            continue;
        }
        try self.writer.print("var {s}: {s} = null;\n", .{ slot.slot, slot.slot_zig });
        try self.writer.print("fn {s}(", .{slot.tramp});
        for (slot.params.items, 0..) |p_zig, i| {
            if (i > 0) try self.writer.writeAll(", ");
            try self.writer.print("arg_{d}: {s}", .{ i, p_zig });
        }
        try self.writer.print(") callconv(.c) {s} {{\n", .{slot.ret_zig});
        try self.writer.writeAll("    const ctx = rt.test_runner.active_ctx orelse ");
        if (std.mem.eql(u8, slot.ret_zig, "void")) {
            try self.writer.writeAll("return;\n");
            try self.writer.writeAll("    const cb = ");
            try self.writer.print("{s} orelse return;\n", .{slot.slot});
            try self.writer.print("    cb.call(ctx, cb.env", .{});
        } else {
            const fallback = try zeroValue(self, slot.ret);
            try self.writer.print("return {s};\n", .{fallback});
            try self.writer.writeAll("    const cb = ");
            try self.writer.print("{s} orelse return {s};\n", .{ slot.slot, fallback });
            try self.writer.print("    return cb.call(ctx, cb.env", .{});
        }
        for (slot.params.items, 0..) |_, i| {
            try self.writer.print(", arg_{d}", .{i});
        }
        if (std.mem.eql(u8, slot.ret_zig, "void")) {
            try self.writer.writeAll(") catch {};\n}\n\n");
        } else {
            const fallback = try zeroValue(self, slot.ret);
            try self.writer.print(") catch {s};\n}}\n\n", .{fallback});
        }
    }
}

fn emitCCallbackThunk(self: *Emitter, fn_name: []const u8) !void {
    const a = self.arena.allocator();
    const def = self.state.funcDefByName(fn_name) orelse return;
    if (def.node.* != .function_decl) return;
    const f = &def.node.function_decl;
    const params = switch (f.params.*) {
        .params => |p| p.params,
        else => return,
    };
    const ret = try functionReturnType(self, fn_name, def);
    const zig_fn = try self.fnName(fn_name);

    try self.writer.print("fn lls_c_thunk_{s}(", .{zig_fn});
    var arg_names: std.ArrayList([]const u8) = .empty;
    for (params, 0..) |p, i| {
        var p_vt: ?ValType = null;
        if (def.param_irs) |pirs| {
            if (i < pirs.len and !ir.isUnknown(pirs[i])) {
                p_vt = self.valTypeFor(def.node, pirs[i], "") catch null;
            }
        }
        if (p_vt == null) {
            if (p.type_annotation) |ann| {
                const p_ir = from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
                const disp = (try from_ast.typeAstToDisplay(ann, self.state)) orelse "unknown";
                const vt = try self.valTypeFor(def.node, p_ir, disp);
                if (vt.kind != .other) p_vt = vt;
            }
        }
        const p_zig = if (p_vt) |pv| pv.zig else "i64";
        const arg_name = try std.fmt.allocPrint(a, "arg_{d}", .{i});
        try arg_names.append(a, arg_name);
        if (i > 0) try self.writer.writeAll(", ");
        try self.writer.print("{s}: {s}", .{ arg_name, p_zig });
    }
    const ret_zig = if (std.mem.eql(u8, ret.zig, "void") or ret.kind == .void)
        "void"
    else
        ret.zig;
    try self.writer.print(") callconv(.c) {s} {{\n", .{ret_zig});
    const joined_args = try std.mem.join(a, ", ", arg_names.items);
    if (std.mem.eql(u8, ret_zig, "void")) {
        if (joined_args.len == 0) {
            try self.writer.print("    if (rt.test_runner.active_ctx) |ctx| {{ _ = {s}(ctx) catch {{}}; }}\n", .{zig_fn});
        } else {
            try self.writer.print("    if (rt.test_runner.active_ctx) |ctx| {{ _ = {s}(ctx, {s}) catch {{}}; }}\n", .{ zig_fn, joined_args });
        }
    } else {
        const fallback = try zeroValue(self, ret);
        if (joined_args.len == 0) {
                        try self.writer.print("    if (rt.test_runner.active_ctx) |ctx| {{ return {s}(ctx) catch {s}; }}\n", .{zig_fn, fallback});
        } else {
            try self.writer.print("    if (rt.test_runner.active_ctx) |ctx| {{ return {s}(ctx, {s}) catch {s}; }}\n", .{ zig_fn, joined_args, fallback });
        }
        try self.writer.print("    return {s};\n", .{fallback});
    }
    try self.writer.writeAll("}\n\n");
}

fn emitTrampoline(self: *Emitter, fn_name: []const u8) !void {
    const a = self.arena.allocator();
    const def = self.state.funcDefByName(fn_name) orelse return;
    if (def.node.* != .function_decl) return;
    const f = &def.node.function_decl;
    const params = switch (f.params.*) {
        .params => |p| p.params,
        else => return,
    };
    const ret = try functionReturnType(self, fn_name, def);
    const zig_fn = try self.fnName(fn_name);

    try self.writer.print("fn lls_trampoline_{s}(ctx: *rt.Context, _: ?*anyopaque", .{zig_fn});
    var arg_names: std.ArrayList([]const u8) = .empty;
    for (params, 0..) |p, i| {
        var p_vt: ?ValType = null;
        if (p.is_rest) {
            // The rest parameter is absent from `param_irs`; its type is
            // the slice in `rest_ir` (as in `prepareFunction`), not the
            // scalar AST annotation. Both the closure ABI and the target
            // function take the slice.
            if (def.rest_ir) |rir| {
                p_vt = self.valTypeFor(def.node, rir, "") catch null;
            } else if (p.type_annotation) |ann| {
                const tir = from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
                if (tir) |t| {
                    const elem = if (t == .array) t.array.elem.* else t;
                    if (self.state.typeAlloc().arrayType(elem, null, true)) |sir| {
                        p_vt = self.valTypeFor(def.node, sir, "") catch null;
                    } else |_| {}
                }
            }
        }
        if (p_vt == null) {
            if (def.param_irs) |pirs| {
                if (i < pirs.len and !ir.isUnknown(pirs[i])) {
                    p_vt = self.valTypeFor(def.node, pirs[i], "") catch null;
                }
            }
        }
        if (p_vt == null) {
            if (p.type_annotation) |ann| {
                const p_ir = from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
                const disp = (try from_ast.typeAstToDisplay(ann, self.state)) orelse "unknown";
                const vt = try self.valTypeFor(def.node, p_ir, disp);
                if (vt.kind != .other) p_vt = vt;
            }
        }
        const p_zig = if (p_vt) |pv| pv.zig else "i64";
        const arg_name = try std.fmt.allocPrint(a, "arg_{d}", .{i});
        try arg_names.append(a, arg_name);
        try self.writer.print(", {s}: {s}", .{ arg_name, p_zig });
    }
    try self.writer.print(") anyerror!{s} {{\n", .{ret.zig});
    const joined_args = try std.mem.join(a, ", ", arg_names.items);
    if (joined_args.len == 0) {
        try self.writer.print("    return try {s}(ctx);\n", .{zig_fn});
    } else {
        try self.writer.print("    return try {s}(ctx, {s});\n", .{ zig_fn, joined_args });
    }
    try self.writer.writeAll("}\n\n");
}

pub fn emitGlobalDecls(self: *Emitter) !void {

    const a = self.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = self.globals.keyIterator();
    while (it.next()) |name| try names.append(a, name.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (names.items) |name| {
        const g = self.globals.get(name).?;
        if (g.fn_key != null or g.module_path != null) continue;
        emitGlobalDecl(self, g) catch |err| switch (err) {
            error.CompileError => continue,
            else => |e| return e,
        };
    }
    if (self.globals.count() > 0) try self.writer.writeAll("\n");
}

pub fn emitExternDecls(self: *Emitter) !void {
    const a = self.arena.allocator();
    var infos: std.ArrayList(*const state_mod.ExternInfo) = .empty;
    var it = self.state.externs.valueIterator();
    while (it.next()) |info| try infos.append(a, info);
    std.mem.sort(*const state_mod.ExternInfo, infos.items, {}, struct {
        fn lessThan(_: void, lhs: *const state_mod.ExternInfo, rhs: *const state_mod.ExternInfo) bool {
            const by_symbol = std.mem.order(u8, lhs.symbol, rhs.symbol);
            if (by_symbol != .eq) return by_symbol == .lt;
            return std.mem.lessThan(u8, lhs.source_name, rhs.source_name);
        }
    }.lessThan);

    var seen = std.StringHashMap(void).init(a);
    var emitted = false;
    for (infos.items) |info| {
        if (self.reach) |r| {
            if (!r.isExternReachable(info.symbol)) continue;
        }
        if (seen.contains(info.symbol)) continue;
        try seen.put(info.symbol, {});
        emitted = true;

        const symbol = try self.zigIdentifier(info.symbol);
        switch (info.kind) {
            .func => {
                try self.writer.print("extern fn {s}(", .{symbol});
                for (info.params, 0..) |param, i| {
                    if (i > 0) try self.writer.writeAll(", ");
                    const param_vt = try self.externCTypeValType(info.node, param.ctype);
                    try self.writer.print("{s}: {s}", .{ try self.zigIdentifier(param.name), param_vt.zig });
                }
                if (info.is_c_variadic) {
                    if (info.params.len > 0) try self.writer.writeAll(", ");
                    try self.writer.writeAll("...");
                }
                const ret_vt = try self.externCTypeValType(info.node, info.ret);
                try self.writer.print(") {s};\n", .{ret_vt.zig});
            },
            .data => {
                const dt = info.data_type orelse {
                    return self.failAt(info.node, "native backend cannot represent extern data '{s}'", .{info.symbol});
                };
                const data_vt = try self.externCTypeValType(info.node, dt);
                try self.writer.print("extern var {s}: {s};\n", .{ symbol, data_vt.zig });
            },
        }
    }
    if (emitted) try self.writer.writeAll("\n");
}

fn emitGlobalDecl(self: *Emitter, g: *Global) !void {
    const vt = try self.valTypeFor(g.node, g.ir_type, g.display);
    try self.requireValueType(g.node, vt);
    if (g.is_static_const) {
        if (g.const_text) |txt| {
            try self.writer.print("pub const {s}: {s} = {s};\n", .{ g.zig_name, vt.zig, txt });
            return;
        }
    }
    try self.writer.print("var {s}: {s} = {s};\n", .{ g.zig_name, vt.zig, try zeroValue(self, vt) });
}

pub fn emitTopLevel(self: *Emitter) !void {
    self.cur_ret = .{ .display = "void", .clean = "void", .kind = .void, .zig = "void" };
    self.current_trace_func = null;
    self.current_trace_file = "";

    var body_buf: std.Io.Writer.Allocating = .init(self.arena.allocator());
    defer body_buf.deinit();
    const saved_writer = self.writer;
    self.writer = &body_buf.writer;
    errdefer self.writer = saved_writer;

    try self.writer.writeAll("fn lls_top_level(ctx: *rt.Context) anyerror!void {\n");
    self.indent = 1;
    try self.writeIndent();
    try self.writer.writeAll("ctx.setSite(0);\n");
    try emitClosureEnvLocals(self, self.state.top_level_closure_ids.items);
    self.pushScope();
    const scope_floor = self.scopes.items.len;
    for (self.doc.statements) |s| {
        if (s.* == .function_decl or s.* == .struct_decl or s.* == .enum_decl or
            s.* == .error_decl or s.* == .type_decl or s.* == .extern_decl) continue;
        if (self.reach) |r| {
            if (!r.shouldEmitTopLevel(self.doc, s)) continue;
        }
        // Statement-boundary recovery: keep emitting later top-level
        // statements after one fails.
        emitTopLevelStatement(self, s) catch |err| switch (err) {
            error.CompileError => {
                self.truncateScopesTo(scope_floor);
                self.indent = 1;
                continue;
            },
            else => |e| return e,
        };
    }
    try self.emitDeferredAtScopeEnd(self.doc.statements);
    self.popScope();
    try self.writer.writeAll("}\n\n");
    self.writer = saved_writer;
    try emitWithQuota(self, body_buf.writer.buffer[0..body_buf.writer.end]);
}

fn emitTopLevelStatement(self: *Emitter, s: *ast_mod.Node) !void {
    if (s.* == .declaration) {
        const d = &s.declaration;
        if (root_mod.isImportDecl(d)) return;
        const g = self.globals.get(d.name) orelse {
            return self.failAt(s, "native backend does not support this top-level declaration", .{});
        };
        if (g.fn_key != null or g.module_path != null) return;
        if (g.is_static_const) return;
        // Fold `@const` initializers so static faults (overflow, out-of-range
        // indexes) are diagnosed at compile time instead of trapping once the
        // built binary runs.
        if (d.is_const and try foldConst(self, d, s)) return;
        try stmt_mod.emitLineMarker(self, s);
        const vt = try self.valTypeFor(s, g.ir_type, g.display);
        const code = try expr_mod.emitDeclaredValue(self, d.value, vt);
        try self.writeIndent();
        try self.writer.print("{s} = {s};\n", .{ g.zig_name, code });
        return;
    }
    try stmt_mod.emitStmt(self, s);
}

/// Emit a `@const` declaration as its folded value. Returns false when the
/// initializer is not statically evaluable (or its shape cannot be written as
/// a Zig literal), leaving the normal expression path in charge.
fn foldConst(self: *Emitter, d: *const ast_mod.Declaration, node: *ast_mod.Node) !bool {
    const cval = (try const_eval_mod.evalExpr(self.state, null, d.value)) orelse return false;
    const g = self.globals.get(d.name) orelse return false;
    if (d.type_annotation) |ta| {
        if (ta.* == .primary and ta.primary.kind == .identifier) {
            if (widths_mod.fromName(ta.primary.name)) |w| {
                try const_eval_mod.checkFitsWidth(self.state, cval, w);
            }
        }
    }
    const vt = try self.valTypeFor(node, g.ir_type, g.display);
    const text = (try constValueZig(self, node, vt, cval)) orelse return false;
    // Later constants can reference this one (`@const $b = a + 1;`).
    self.state.const_values.put(d.name, cval) catch {};
    try stmt_mod.emitLineMarker(self, node);
    try self.writeIndent();
    try self.writer.print("{s} = {s};\n", .{ g.zig_name, text });
    return true;
}

/// Render a folded constant as Zig source, using `vt` for struct field names
/// and omitted-field defaults. Returns null for values the native backend
/// should keep building at run time (pointers, error values, nested structs of
/// unknown layout).
pub fn constValueZig(self: *Emitter, node: *ast_mod.Node, vt: ValType, value: const_eval_mod.ConstValue) anyerror!?[]const u8 {
    const a = self.arena.allocator();
    switch (value) {
        .null => return "null",
        // `bool` lowers to `u1`: a folded boolean is its bit.
        .bool => |b| {
            if (std.mem.eql(u8, vt.zig, "bool")) return if (b) "true" else "false";
            return if (b) "1" else "0";
        },
        .i64 => |n| return try std.fmt.allocPrint(a, "{d}", .{n}),
        .f64 => |f| {
            if (!std.math.isFinite(f)) return null;
            const text = try std.fmt.allocPrint(a, "{d}", .{f});
            // Zig needs a float-looking literal for float targets.
            if (std.mem.indexOfAny(u8, text, ".eE") == null) {
                return try std.fmt.allocPrint(a, "{s}.0", .{text});
            }
            return text;
        },
        .string => |s| return try self.zigString(s),
        .enum_variant => |ev| {
            if (vt.kind != .int) return null;
            return try std.fmt.allocPrint(a, "{d}", .{ev.tag});
        },
        .array => |arr| return try constAggregateZig(self, node, vt, arr.elements.items),
        .tuple => |items| {
            if (vt.kind != .struct_) return try constAggregateZig(self, node, vt, items);
            const info = try self.ensureStructType(node, vt.display);
            if (items.len != info.fields.len) return null;
            var parts: std.ArrayList([]const u8) = .empty;
            for (items, info.fields) |item, field| {
                const text = (try constValueZig(self, node, field.vt, item)) orelse return null;
                try parts.append(a, try std.fmt.allocPrint(a, ".{s} = {s}", .{ field.zig_name, text }));
            }
            const joined = try std.mem.join(a, ", ", parts.items);
            return try std.fmt.allocPrint(a, ".{{ {s} }}", .{joined});
        },
        .struct_val => |sv| {
            if (vt.kind != .struct_) return null;
            const info = try self.ensureStructType(node, vt.display);
            var parts: std.ArrayList([]const u8) = .empty;
            for (info.fields) |field| {
                const text = if (sv.fields.get(field.name)) |fv|
                    (try constValueZig(self, node, field.vt, fv)) orelse return null
                else
                    try zeroValue(self, field.vt);
                try parts.append(a, try std.fmt.allocPrint(a, ".{s} = {s}", .{ field.zig_name, text }));
            }
            const joined = try std.mem.join(a, ", ", parts.items);
            return try std.fmt.allocPrint(a, ".{{ {s} }}", .{joined});
        },
    }
}

pub fn constAggregateZig(
    self: *Emitter,
    node: *ast_mod.Node,
    vt: ValType,
    items: []const const_eval_mod.ConstValue,
) anyerror!?[]const u8 {
    const a = self.arena.allocator();
    var parts: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        const elem_vt: ValType = if (vt.elem) |e| e.* else .{ .display = "", .clean = "", .kind = .other, .zig = "" };
        const text = (try constValueZig(self, node, elem_vt, item)) orelse return null;
        try parts.append(a, text);
    }
    if (parts.items.len == 0) {
        if (vt.kind == .slice) return "&.{}";
        return ".{}";
    }
    const joined = try std.mem.join(a, ", ", parts.items);
    if (vt.kind == .slice) {
        return try std.fmt.allocPrint(a, "&.{{ {s} }}", .{joined});
    }
    return try std.fmt.allocPrint(a, ".{{ {s} }}", .{joined});
}

pub fn functionReturnType(self: *Emitter, name: []const u8, def: state_mod.FunctionDef) !ValType {
    const display = def.return_type orelse blk: {
        if (def.node.* == .function_decl) {
            if (def.node.function_decl.return_type) |rt| {
                if (try from_ast.typeAstToDisplay(rt, self.state)) |disp| break :blk disp;
            }
        }
        break :blk "void";
    };
    const t = try self.valTypeFor(def.node, def.return_ir, display);
    if (t.clean.len == 0) {
        return self.failAt(def.node, "native backend does not support the return type of '{s}'", .{name});
    }
    if (t.kind == .other) {
        return self.failAt(def.node, "native backend does not support return type '{s}'", .{display});
    }
    return t;
}

/// Give every value parameter its own `var` local, always.
///
/// Whether a body mutates a parameter is recorded by the analysis passes,
/// which resolve bindings by name and walk hash maps; that answer can change
/// from run to run, and the emitted code must not. Copying unconditionally is
/// legal in every case (a parameter is immutable in Zig, so a body that
/// assigns to one needs a local anyway) and makes the output depend only on
/// the AST.
///
/// The copy doubles as the parameter's use, and `_ = &local` silences Zig's
/// "local variable is never mutated" rule, so this pair is all a parameter
/// needs.
fn emitParameterCopies(self: *Emitter) !void {
    for (self.params.items) |p| {
        const b = self.scopes.items[0].get(p.name).?;
        // Function values and module names have no representation to copy.
        const copyable = p.kind != .func and b.fn_key == null and b.module_path == null;
        if (!copyable) {
            try self.writeIndent();
            try self.writer.print("_ = &{s};\n", .{p.arg_name});
            continue;
        }
        b.zig_name = try self.localName(p.name);
        b.is_zig_var = true;
        try self.writeIndent();
        try self.writer.print("var {s}: {s} = {s};\n", .{ b.zig_name, p.zig, p.arg_name });
        try self.writeIndent();
        try self.writer.print("_ = &{s};\n", .{b.zig_name});
    }
}

pub fn prepareFunction(
    self: *Emitter,
    f: *const ast_mod.FunctionDecl,
    params: []const ast_mod.Param,
    method_struct: ?[]const u8,
) !void {
    const a = self.arena.allocator();
    self.infos.clearRetainingCapacity();
    self.scopes.clearRetainingCapacity();
    self.params.clearRetainingCapacity();
    self.break_targets.clearRetainingCapacity();
    self.defer_scopes.clearRetainingCapacity();

    var base = std.StringHashMap(*Binding).init(a);
    for (params, 0..) |*p, i| {
        var ir_type: ?ir.Type = null;
        if (p.type_annotation) |ann| {
            ir_type = from_ast.typeFromAst(ann, self.state, self.state.typeAlloc()) catch null;
        } else if (i == 0 and method_struct != null and std.mem.eql(u8, p.name, "self")) {
            const struct_ty: ir.Type = .{ .struct_ = try self.state.structDeclId(method_struct.?) };
            ir_type = try self.state.typeAlloc().ptrType(struct_ty);
        }
        if (p.is_rest) {
            const def_lookup = self.state.funcDefByName(f.name);
            if (def_lookup != null and def_lookup.?.rest_ir != null) {
                ir_type = def_lookup.?.rest_ir;
            } else if (ir_type) |irt| {
                const elem = if (irt == .array) irt.array.elem.* else irt;
                ir_type = try self.state.typeAlloc().arrayType(elem, null, true);
            }
        }
        var display = if (p.type_annotation) |ann|
            (try from_ast.typeAstToDisplay(ann, self.state)) orelse "unknown"
        else
            "unknown";
        // Unannotated method `self` is pointer-like (`*T`): mutations through it
        // are visible to the caller.
        if (i == 0 and method_struct != null and p.type_annotation == null and
            std.mem.eql(u8, p.name, "self"))
        {
            display = try std.fmt.allocPrint(a, "*{s}", .{method_struct.?});
        }
        if (p.is_rest and ir_type != null) {
            display = try ir.displayTypeQualifiedAlloc(a, &self.state.decls, ir_type.?);
        }
        // An optional param (`x?: T`) is `?T` in the body and in the Zig
        // signature, so omitted calls can pass `null`.
        if (p.is_optional and ir_type != null and ir.optionalPayload(ir_type.?) == null) {
            const ta = self.state.typeAlloc();
            ir_type = try ta.unionType(&.{ ir_type.?, ir.TNull });
            display = try ir.displayTypeQualifiedAlloc(a, &self.state.decls, ir_type.?);
        }
        const vt = try self.valTypeFor(f.params, ir_type, display);
        try self.requireValueType(f.params, vt);
        const b = try a.create(Binding);
        b.* = .{
            .name = p.name,
            .zig_name = try self.paramArgName(p.name),
            .display = display,
            .ir_type = ir_type,
            .is_param = true,
            .closure_id = self.state.closure_params.get(p),
        };
        // Initialize mutation/read flags from the compiler-recorded facts.
        if (self.state.param_facts.get(p)) |facts| {
            b.read = facts.read;
            b.assigned = facts.assigned;
            b.reassigned = facts.reassigned;
        }
        try base.put(p.name, b);
        try self.params.append(a, .{
            .name = p.name,
            .arg_name = b.zig_name,
            .display = display,
            .ir_type = ir_type,
            .zig = vt.zig,
            .kind = vt.kind,
        });
    }
    try self.scopes.append(a, base);
    try self.defer_scopes.append(a, .empty);
}

pub fn zeroValue(self: *Emitter, t: ValType) ![]const u8 {
    return switch (t.kind) {
        .int => "0",
        .float => "0.0",
        .bool => "0",
        .string => "\"\"",
        .optional, .null_value => "null",
        .struct_, .union_, .array, .slice, .pointer, .func => "undefined",
        .error_value => "undefined",
        else => if (t.may_error)
            "undefined"
        else
            self.failNoLoc("native backend cannot zero-initialize type '{s}'", .{t.display}),
    };
}
