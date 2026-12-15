const std = @import("std");
const ast = @import("../ast/root.zig");
const state_mod = @import("state.zig");
const path = @import("path.zig");
const types = @import("typecheck/from_ast.zig");
const ir = @import("typecheck/ir.zig");
const CompilerState = state_mod.CompilerState;

pub const Result = struct {
    functions: std.StringHashMap(void),
    globals: std.StringHashMap(void),
    externs: std.StringHashMap(void),
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Result) void {
        self.functions.deinit();
        self.globals.deinit();
        self.externs.deinit();
    }

    pub fn isFunctionReachable(self: *const Result, name: []const u8) bool {
        return self.functions.contains(name);
    }

    pub fn isExternReachable(self: *const Result, name: []const u8) bool {
        return self.externs.contains(name);
    }

    pub fn shouldEmitTopLevel(self: *const Result, doc: *ast.Document, node: *ast.Node) bool {
        switch (node.*) {
            .declaration => |d| {
                if (d.value.* == .call and d.value.call.callee.* == .primary and std.mem.eql(u8, d.value.call.callee.primary.name, "@import")) return false;
                if (std.mem.indexOf(u8, d.name, "::") == null) return true;
                return self.globals.contains(d.name);
            },
            else => {
                const loc = node.loc();
                return std.mem.eql(u8, loc.path, doc.path);
            },
        }
    }
};

pub fn compute(state: *CompilerState, doc: *ast.Document) !Result {
    var result: Result = .{
        .functions = std.StringHashMap(void).init(state.allocator),
        .globals = std.StringHashMap(void).init(state.allocator),
        .externs = std.StringHashMap(void).init(state.allocator),
        .allocator = state.allocator,
    };

    var work: std.ArrayList([]const u8) = .empty;
    defer work.deinit(state.allocator);

    if (state.hasFuncExact("main")) {
        try enqueueFunction(&result, &work, "main");
    }

    for (doc.statements) |s| {
        if (s.* == .function_decl or s.* == .struct_decl or s.* == .enum_decl or s.* == .error_decl) continue;
        const loc = s.loc();
        if (!std.mem.eql(u8, loc.path, doc.path)) continue;
        try collectRefs(state, null, s, &result, &work);
    }

    while (work.items.len > 0) {
        const name = work.pop().?;
        if (result.functions.contains(name)) continue;
        if (!state.hasFuncExact(name)) continue;
        try result.functions.put(name, {});

        const def = state.funcDefByName(name).?;
        try collectRefsFromFunction(state, name, def.node, &result, &work);

        var cit = def.calls.keyIterator();
        while (cit.next()) |call_name| {
            var targets = try expandCallTargets(state, state.moduleKeyOfFunc(name), call_name.*);
            defer targets.deinit(state.allocator);
            for (targets.items) |target| try enqueueFunction(&result, &work, target);
        }
    }

    try closeGlobalDeps(state, doc, &result, &work);

    while (work.items.len > 0) {
        const name = work.pop().?;
        if (result.functions.contains(name)) continue;
        if (!state.hasFuncExact(name)) continue;
        try result.functions.put(name, {});

        const def = state.funcDefByName(name).?;
        try collectRefsFromFunction(state, name, def.node, &result, &work);

        var cit = def.calls.keyIterator();
        while (cit.next()) |call_name| {
            var targets = try expandCallTargets(state, state.moduleKeyOfFunc(name), call_name.*);
            defer targets.deinit(state.allocator);
            for (targets.items) |target| try enqueueFunction(&result, &work, target);
        }
    }

    return result;
}

fn closeGlobalDeps(
    state: *CompilerState,
    doc: *ast.Document,
    result: *Result,
    work: *std.ArrayList([]const u8),
) !void {
    var changed = true;
    while (changed) {
        changed = false;
        const prev_count = result.globals.count();

        var pending: std.ArrayList([]const u8) = .empty;
        defer pending.deinit(state.allocator);

        var git = result.globals.keyIterator();
        while (git.next()) |gname| try pending.append(state.allocator, gname.*);

        for (pending.items) |gname| {
            const decl = findDeclaration(doc, gname) orelse continue;
            try collectRefs(state, null, decl.declaration.value, result, work);
        }

        if (result.globals.count() > prev_count) changed = true;
    }
}

fn findDeclaration(doc: *ast.Document, name: []const u8) ?*ast.Node {
    for (doc.statements) |s| {
        if (s.* == .declaration and std.mem.eql(u8, s.declaration.name, name)) return s;
    }
    return null;
}

fn enqueueFunction(result: *Result, work: *std.ArrayList([]const u8), name: []const u8) !void {
    if (result.functions.contains(name)) return;
    for (work.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try work.append(result.allocator, name);
}

/// Resolve a call name to reachable function keys (phase D): an exact
/// (qualified) key wins; a bare name resolves through the *caller's* module
/// namespace (stored `Decl.parent`, no name parsing), then falls back to
/// the bare-name method index, which over-approximates method calls whose
/// receiver type is unknown here. Typecheck owns ambiguity diagnostics;
/// reachability only needs a sound over-approximation.
fn expandCallTargets(state: *CompilerState, caller_module: ?[]const u8, call_name: []const u8) !std.ArrayList([]const u8) {
    var targets: std.ArrayList([]const u8) = .empty;

    if (state.hasFuncExact(call_name)) {
        try targets.append(state.allocator, call_name);
        return targets;
    }
    if (std.mem.indexOf(u8, call_name, "::") != null) return targets;

    if (caller_module) |mk| {
        if (state.namespaces.get(mk)) |ns| {
            if (ns.funcs.get(call_name)) |id| {
                try targets.append(state.allocator, state.declName(id));
                return targets;
            }
        }
    }
    if (state.method_index.get(call_name)) |matches| {
        for (matches.items) |mid| {
            try targets.append(state.allocator, state.declName(mid));
        }
    }
    return targets;
}

fn collectRefsFromFunction(
    state: *CompilerState,
    func_name: []const u8,
    node: *ast.Node,
    result: *Result,
    work: *std.ArrayList([]const u8),
) !void {
    switch (node.*) {
        .function_decl => |f| try collectRefsFromFunction(state, func_name, f.body, result, work),
        else => try collectRefs(state, func_name, node, result, work),
    }
}

fn collectRefs(
    state: *CompilerState,
    func_name: ?[]const u8,
    node: *ast.Node,
    result: *Result,
    work: *std.ArrayList([]const u8),
) !void {
    // Alias→module bindings are scoped per importing module; resolution needs to
    // know which file the referenced code lives in (same mechanism as `noteDiag`).
    const loc = node.loc();
    const prev_diag = state.diag_path;
    if (loc.path.len > 0) state.diag_path = loc.path;
    defer state.diag_path = prev_diag;
    switch (node.*) {
        .function_decl => |f| try collectRefs(state, func_name, f.body, result, work),
        .block => |b| {
            for (b.statements) |s| try collectRefs(state, func_name, s, result, work);
        },
        .declaration => |d| {
            try collectRefs(state, func_name, d.value, result, work);
        },
        .return_expr => |r| {
            if (r.return_value) |v| try collectRefs(state, func_name, v, result, work);
        },
        .break_expr => |br| {
            if (br.value) |v| try collectRefs(state, func_name, v, result, work);
        },
        .continue_expr => |c| {
            if (c.value) |v| try collectRefs(state, func_name, v, result, work);
        },
        .defer_stmt => |d| try collectRefs(state, func_name, d.body, result, work),
        .if_expr => |i| {
            try collectRefs(state, func_name, i.condition, result, work);
            // Comptime-specialized `@if`: only the live arm is reachable.
            if (state.comptime_if_folds.get(node)) |go| {
                if (go) {
                    try collectRefs(state, func_name, i.body, result, work);
                } else if (i.else_body) |e| {
                    try collectRefs(state, func_name, e, result, work);
                }
            } else {
                try collectRefs(state, func_name, i.body, result, work);
                if (i.else_body) |e| try collectRefs(state, func_name, e, result, work);
            }
        },
        .switch_expr => |sw| {
            try collectRefs(state, func_name, sw.condition, result, work);
            // Comptime-specialized `@switch`: only the live prong is reachable.
            if (state.comptime_switch_folds.get(node)) |live| {
                if (live < sw.prongs.len) {
                    try collectRefs(state, func_name, sw.prongs[live].body, result, work);
                }
                return;
            }
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| try collectRefs(state, func_name, pat, result, work);
                try collectRefs(state, func_name, prong.body, result, work);
            }
        },
        .for_expr => |f| {
            try collectRefs(state, func_name, f.expr, result, work);
            try collectRefs(state, func_name, f.body, result, work);
        },
        .binary => |b| {
            try collectRefs(state, func_name, b.left, result, work);
            try collectRefs(state, func_name, b.right, result, work);
            if (std.mem.eql(u8, b.operator, "|>")) {
                // `lhs |> f(a)` reaches whatever `f(lhs, a)` reaches.
                const callee: *ast.Node = if (b.right.* == .call) b.right.call.callee else b.right;
                try noteCall(state, func_name, callee, result, work);
            }
        },
        .unary => |u| try collectRefs(state, func_name, u.arg, result, work),
        .assignment => |a| {
            try collectRefs(state, func_name, a.left, result, work);
            try collectRefs(state, func_name, a.right, result, work);
        },
        .call => |c| {
            // Follow the compiler's resolved target (`List(u8)::init`, a
            // generic instance, ...) instead of re-resolving the callee here.
            if (state.call_targets.get(node)) |target| {
                try enqueueFunction(result, work, target.key);
            }
            try noteCall(state, func_name, c.callee, result, work);
            try collectRefs(state, func_name, c.callee, result, work);
            for (c.args) |arg| try collectRefs(state, func_name, arg, result, work);
        },
        .member => |m| {
            try noteStaticPath(state, node, result, work);
            try collectRefs(state, func_name, m.object, result, work);
            try collectRefs(state, func_name, m.property, result, work);
        },
        .index => |ix| {
            try collectRefs(state, func_name, ix.object, result, work);
            if (ix.index) |start| try collectRefs(state, func_name, start, result, work);
            if (ix.end) |end| try collectRefs(state, func_name, end, result, work);
        },
        .array_literal => |a| {
            for (a.elements) |e| try collectRefs(state, func_name, e, result, work);
        },
        .struct_init => |init| {
            if (init.type_expr) |te| try collectRefs(state, func_name, te, result, work);
            for (init.fields) |field| try collectRefs(state, func_name, field.value, result, work);
        },
        .try_expr => |t| try collectRefs(state, func_name, t.expression, result, work),
        .unwrap_expr => |u| try collectRefs(state, func_name, u.expression, result, work),
        .error_expr => |e| try collectRefs(state, func_name, e.args[0], result, work),
        .primary => |p| {
            if (p.kind == .identifier) {
                // First-class function value (`$f = add`) must keep `add` reachable.
                if (state.hasFuncExact(p.name)) {
                    try enqueueFunction(result, work, p.name);
                } else {
                    try noteGlobalRead(state, p.name, result);
                }
            }
        },
        else => {},
    }
}

fn noteStaticPath(
    state: *CompilerState,
    node: *ast.Node,
    result: *Result,
    work: *std.ArrayList([]const u8),
) !void {
    if (try path.tryResolveStaticPath(state, node)) |name| {
        if (state.hasFuncExact(name)) {
            try enqueueFunction(result, work, name);
        } else {
            try noteGlobalRead(state, name, result);
        }
    }
}

fn noteGlobalRead(state: *CompilerState, name: []const u8, result: *Result) !void {
    if (state.global_vars.contains(name)) {
        try result.globals.put(name, {});
        return;
    }
    if (path.aliasModuleType(state, name)) |ty| {
        if (std.mem.startsWith(u8, ty, "module:")) {
            try result.globals.put(name, {});
        }
    }
    if (state.isExternData(name)) {
        if (state.externDefByName(name)) |ext| {
            try result.externs.put(ext.symbol, {});
        } else {
            try result.externs.put(name, {});
        }
    }
}

fn noteExternRef(state: *CompilerState, name: []const u8, result: *Result) !void {
    if (state.externDefByName(name)) |ext| {
        try result.externs.put(ext.symbol, {});
    } else {
        try result.externs.put(name, {});
    }
}

fn selfReceiverTypeName(state: *CompilerState, full_name: []const u8) ?[]const u8 {
    const def = state.funcDefByName(full_name) orelse return null;
    if (def.node.* != .function_decl) return null;
    const f = &def.node.function_decl;
    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => return null,
    };
    for (plist) |param| {
        if (!std.mem.eql(u8, param.name, "self")) continue;
        const ann = param.type_annotation orelse return null;
        const disp = (types.typeAstToDisplay(ann, state) catch return null) orelse return null;
        return types.unwrapOptionalDisplay(disp);
    }
    return null;
}

/// Receiver type assumed from the function's own name (`T::method`). A
/// module-qualified name (`std/mem/arena.lls::arena_alloc`) is not a method:
/// stripping its last `::` yields a file key, and treating that as a struct
/// name silently drops the call target. Only a struct-shaped prefix counts.
fn receiverTypeFromName(state: *CompilerState, fname: []const u8) ?[]const u8 {
    // Stored `Decl.parent` first (phase D); the spelling parse below only
    // remains for instance methods registered after namespace building.
    if (state.ownerStructOfFunc(fname)) |sid| return state.declName(sid);
    const idx = std.mem.lastIndexOf(u8, fname, "::") orelse return null;
    const prefix = fname[0..idx];
    if (std.mem.endsWith(u8, prefix, ".lls")) return null;
    return prefix;
}

fn noteCall(
    state: *CompilerState,
    func_name: ?[]const u8,
    callee: *ast.Node,
    result: *Result,
    work: *std.ArrayList([]const u8),
) !void {
    if (callee.* == .primary and std.mem.eql(u8, callee.primary.name, "@spawn")) {
        // `@spawn` is a language primitive backed by the builtin extern.
        try result.externs.put(state_mod.builtin_spawn_symbol, {});
        return;
    }
    const callee_loc = callee.loc();
    const module_key: ?[]const u8 = mk_blk: {
        if (func_name) |f| {
            if (state.moduleKeyOfFunc(f)) |mk| break :mk_blk mk;
        }
        if (callee_loc.path.len > 0) break :mk_blk callee_loc.path;
        break :mk_blk null;
    };
    if (try resolveCallTarget(state, callee)) |name| {
        if (state.isNativeCallable(name)) {
            try noteExternRef(state, name, result);
            return;
        }
        // Module-qualified extern names like "std/syscall/c.lls::__errno_location":
        // externs are keyed by bare source name, so check the part after the last "::".
        if (std.mem.lastIndexOf(u8, name, "::")) |idx| {
            const bare = name[idx + 2 ..];
            if (state.isNativeCallable(bare)) {
                try noteExternRef(state, bare, result);
                return;
            }
        }
        var targets = try expandCallTargets(state, module_key, name);
        defer targets.deinit(state.allocator);
        for (targets.items) |target| try enqueueFunction(result, work, target);
        return;
    }

    if (callee.* == .member) {
        const mem = &callee.member;
        if (mem.property.* == .primary) {
            const prop = mem.property.primary.name;
            const object = mem.object;
            if (object.* == .primary and object.primary.kind == .identifier and std.mem.eql(u8, object.primary.name, "self")) {
                if (func_name) |fname| {
                    // Prefer annotated `self: *T` over assuming `fname` is `T::method`.
                    const type_name = selfReceiverTypeName(state, fname) orelse receiverTypeFromName(state, fname);
                    if (type_name) |tn| {
                        const canon = if (types.lookupStruct(state, tn)) |sd| sd.name else tn;
                        const method_name = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ canon, prop });
                        defer state.allocator.free(method_name);
                        var targets = try expandCallTargets(state, module_key, method_name);
                        defer targets.deinit(state.allocator);
                        for (targets.items) |target| try enqueueFunction(result, work, target);
                        return;
                    }
                }
            }
            // self.field.method() — resolve via struct definition when local types aren't available yet
            if (object.* == .member) {
                const inner_mem = &object.member;
                if (inner_mem.property.* == .primary and
                    inner_mem.object.* == .primary and
                    inner_mem.object.primary.kind == .identifier and
                    std.mem.eql(u8, inner_mem.object.primary.name, "self"))
                {
                    if (func_name) |fname| {
                        const self_type_name = selfReceiverTypeName(state, fname) orelse receiverTypeFromName(state, fname);
                        if (self_type_name) |stn| {
                            if (types.lookupStruct(state, stn)) |sd| {
                                const field_name = inner_mem.property.primary.name;
                                // Canonical IR first; displays only for defs without field IR.
                                var inner_type: ?[]const u8 = if (sd.field_irs.get(field_name)) |ft| (if (ir.structIdOf(ft)) |sid| state.declName(sid) else null) else null;
                                if (inner_type == null) {
                                    if (sd.types.get(field_name)) |field_ty| inner_type = types.unwrapOptionalDisplay(field_ty);
                                }
                                if (inner_type) |it| {
                                    const canon = if (types.lookupStruct(state, it)) |isd| isd.name else it;
                                    const method_name = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ canon, prop });
                                    defer state.allocator.free(method_name);
                                    var targets = try expandCallTargets(state, module_key, method_name);
                                    defer targets.deinit(state.allocator);
                                    for (targets.items) |target| try enqueueFunction(result, work, target);
                                    return;
                                }
                            }
                        }
                    }
                }
            }
            if (state.type_ir_of_results.get(mem.object)) |obj_t| {
                if (ir.structIdOf(obj_t)) |sid| {
                    try enqueueMethodTargets(state, module_key, result, work, state.declName(sid), prop);
                }
            } else if (types.resolveType(state, mem.object)) |type_name| {
                try enqueueMethodTargets(state, module_key, result, work, type_name, prop);
            } else {
                if (state.isNativeCallable(prop)) {
                    try noteExternRef(state, prop, result);
                } else {
                    var targets = try expandCallTargets(state, module_key, prop);
                    defer targets.deinit(state.allocator);
                    for (targets.items) |target| try enqueueFunction(result, work, target);
                }
            }
        }
    }
}

fn enqueueMethodTargets(
    state: *CompilerState,
    module_key: ?[]const u8,
    result: *Result,
    work: *std.ArrayList([]const u8),
    type_name: []const u8,
    prop: []const u8,
) !void {
    const sd = types.lookupStruct(state, type_name) orelse return;
    if (sd.offsets.get(prop) != null) return;
    const method_name = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ sd.name, prop });
    defer state.allocator.free(method_name);
    var targets = try expandCallTargets(state, module_key, method_name);
    defer targets.deinit(state.allocator);
    for (targets.items) |target| try enqueueFunction(result, work, target);
}

fn resolveCallTarget(state: *CompilerState, callee: *ast.Node) !?[]const u8 {
    if (state.call_return_targets.get(callee)) |target| return target;
    if (try path.tryResolveStaticPath(state, callee)) |p| return p;
    if (callee.* == .primary and callee.primary.kind == .identifier) {
        if (state.fn_aliases.get(callee.primary.name)) |aliased| return aliased;
        return callee.primary.name;
    }
    return null;
}
