//! Binding-facts analysis: walk function bodies and record per-binding
//! read / assigned / reassigned flags into `CompilerState`.
//!
//! These facts drive `var` vs `const` and `_ =` suppression in the native
//! emitter (unit.zig + stmt.zig) so the emitter never re-walks the AST.
//!
//! Keys written into CompilerState:
//!   state.binding_facts       : *ast.Node (declaration node) → BindingFacts
//!   state.param_facts         : *const ast.Param              → BindingFacts
//!   state.for_capture_facts   : *const ast.Node (for_expr)   → [2]BindingFacts
//!   state.if_capture_facts    : *const ast.Node (if_expr)    → BindingFacts

const std = @import("std");
const ast = @import("../../ast/root.zig");
const state_mod = @import("../state.zig");
const ir = @import("../typecheck/ir.zig");

// ── public entry point ───────────────────────────────────────────────────────

/// Walk every function body in `state.functions` and all top-level statements,
/// populating `state.binding_facts`, `state.param_facts`,
/// `state.for_capture_facts`, and `state.if_capture_facts`.
/// Keys written into CompilerState:
///   state.binding_facts       : *ast.Node (declaration node) → BindingFacts
///   state.param_facts         : *const ast.Param              → BindingFacts
///   state.for_capture_facts   : *const ast.Node (for_expr)   → [2]BindingFacts
///   state.if_capture_facts    : *const ast.Node (if_expr)    → BindingFacts
pub fn analyze(state: *state_mod.CompilerState, doc: *ast.Document) !void {
    // Escape facts need a fixpoint: whether `&x` escapes at a call site depends
    // on whether the callee retains that parameter, which depends on its own
    // call sites. The walk is idempotent (it only ever ORs flags in), so repeat
    // it until nothing new is learned. Bounded by the number of pointer params
    // in the program; the cap is a safety net, not the expected trip count.
    // Run every round regardless of whether the address-taken counts moved.
    // The counts only track pointer params/decls; the read/assigned/reassigned
    // flags (and therefore codegen's `var` vs `const` choice) can still grow
    // in later rounds. Stopping early made the final flag set depend on how
    // fast the counts converged, which varied between runs.
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        try walkProgram(state, doc);
    }

    try recordClosureParams(state);
    pruneAggregateClosures(state);

    // Synchronize closure captures with addr_taken facts: any capture that is mutated
    // must have its declaration in addr_taken_decls (boxed in immortal heap cell), and any
    // capture whose declaration is addr_taken must capture by pointer (is_mutated = true).
    // This pass only ever ORs flags in, but it reads flags it also writes:
    // a capture marked mutable here can make the enclosing closure escape, and
    // that in turn marks further declarations. `state.closures` is keyed by
    // pointer, so its iteration order differs between runs; a single pass would
    // therefore stop at a different point each time. Repeating until nothing
    // changes makes the result depend on the graph, not the iteration order.
    var sync_round: usize = 0;
    while (sync_round < 8) : (sync_round += 1) {
        var changed = false;
        var cit = state.closures.valueIterator();
        while (cit.next()) |info| {
            if (info.enclosing_fn == null and !info.escapes) {
                info.escapes = true;
                changed = true;
            }
            for (info.captures) |*cap| {
                var bit = state.binding_facts.keyIterator();
                while (bit.next()) |decl_node| {
                    if (decl_node.*.* != .declaration) continue;
                    if (!std.mem.eql(u8, decl_node.*.declaration.name, cap.name)) continue;
                    const decl_value = decl_node.*.declaration.value;
                    if (cap.is_mutated) {
                        const entry = try state.addr_taken_decls.getOrPut(decl_value);
                        if (!entry.found_existing) changed = true;
                    } else if (state.addr_taken_decls.contains(decl_value)) {
                        cap.is_mutated = true;
                        changed = true;
                    }
                    if (info.escapes) {
                        if (state.closures.getPtr(decl_value)) |cap_info| {
                            if (!cap_info.escapes) {
                                cap_info.escapes = true;
                                changed = true;
                            }
                        }
                    }
                }
            }
        }
        if (!changed) break;
    }
}

/// Drop aggregate-element closure facts whose aggregate is mutated anywhere: an
/// element or field write, a pointer receiver, or `&obj`. Aggregates are
/// marked assigned at different fixpoint rounds, so the entries are re-checked
/// here once all rounds are done.
fn pruneAggregateClosures(state: *state_mod.CompilerState) void {
    pruneStaleAggregate(state, &state.closure_member_ids);
    pruneStaleAggregate(state, &state.closure_index_ids);
}

fn pruneStaleAggregate(state: *state_mod.CompilerState, ids: *std.AutoHashMap(*ast.Node, state_mod.ClosureValueRef)) void {
    var stale: std.ArrayList(*ast.Node) = .empty;
    defer stale.deinit(state.allocator);
    var it = ids.iterator();
    while (it.next()) |entry| {
        const facts = state.binding_facts.get(entry.value_ptr.decl_node) orelse state_mod.BindingFacts{};
        if (facts.assigned or facts.reassigned) {
            stale.append(state.allocator, entry.key_ptr.*) catch return;
        }
    }
    for (stale.items) |key| _ = ids.remove(key);
}

/// The element index of a literal integer, or null when the expression is not a
/// compile-time constant (a variable index cannot denote a fixed element).
fn constantIndex(node: *ast.Node) ?usize {
    if (node.* != .literal) return null;
    const lit = node.literal;
    if (lit.literal_type != .number) return null;
    var raw = lit.value;
    var radix: u8 = 10;
    if (std.mem.startsWith(u8, raw, "0x")) {
        radix = 16;
        raw = raw[2..];
    } else if (std.mem.startsWith(u8, raw, "0o")) {
        radix = 8;
        raw = raw[2..];
    } else if (std.mem.startsWith(u8, raw, "0b")) {
        radix = 2;
        raw = raw[2..];
    }
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (raw) |ch| {
        if (ch == '_') continue;
        if (len == buf.len) return null;
        buf[len] = ch;
        len += 1;
    }
    return std.fmt.parseInt(usize, buf[0..len], radix) catch null;
}

/// Record instance parameters that every call site fills with the same closure
/// literal. Such a parameter can never hold a different closure at runtime, so
/// the emitter may call that closure's trampoline directly instead of going
/// through the fat pointer's indirect call.
fn recordClosureParams(state: *state_mod.CompilerState) !void {
    var sites = std.StringHashMap(std.ArrayList(*ast.Node)).init(state.allocator);
    defer {
        var lit = sites.valueIterator();
        while (lit.next()) |list| list.deinit(state.allocator);
        sites.deinit();
    }
    var git = state.generic_calls.iterator();
    while (git.next()) |entry| {
        const gop = try sites.getOrPut(entry.value_ptr.instance);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(state.allocator, entry.key_ptr.*);
    }

    var sit = sites.iterator();
    while (sit.next()) |entry| {
        const def = state.funcDefByName(entry.key_ptr.*) orelse continue;
        if (def.node.* != .function_decl) continue;
        const f = &def.node.function_decl;
        if (f.params.* != .params) continue;
        const params = f.params.params.params;
        for (params, 0..) |*param, pi| {
            // Storing the parameter would let it be called as something else
            // later; only a parameter that never leaves the instance is safe.
            if (state.escaping_params.contains(param)) continue;
            // Reassigning the parameter inside the body breaks the "always this
            // closure" claim just as surely as storing it does.
            if (state.param_facts.get(param)) |facts| {
                if (facts.assigned or facts.reassigned) continue;
            }
            var found: ?u32 = null;
            var agreed = true;
            for (entry.value_ptr.items) |call_node| {
                const gc = state.generic_calls.get(call_node) orelse {
                    agreed = false;
                    break;
                };
                // A method's receiver leads the instance's parameters but is not
                // among the call's value arguments.
                const offset: usize = if (gc.receiver) 1 else 0;
                if (pi < offset or pi - offset >= gc.value_args.len) {
                    agreed = false;
                    break;
                }
                const cid = closureIdOf(state, gc.value_args[pi - offset]) orelse {
                    agreed = false;
                    break;
                };
                if (found) |prev| {
                    if (prev != cid) {
                        agreed = false;
                        break;
                    }
                } else found = cid;
            }
            if (agreed) if (found) |cid| try state.closure_params.put(param, cid);
        }
    }
}

/// Id of the closure an expression denotes: a closure literal, or a variable
/// that always holds one. A variable counts only when it is never reassigned and
/// its closure never escapes, so the value at the call cannot be anything else.
fn closureIdOf(state: *state_mod.CompilerState, node: *ast.Node) ?u32 {
    if (node.* == .function_decl) {
        const info = state.closures.get(node) orelse return null;
        return info.id;
    }
    const ref = state.closure_value_ids.get(node) orelse return null;
    if (state.binding_facts.get(ref.decl_node)) |facts| {
        if (facts.reassigned) return null;
    }
    const info = state.closures.get(ref.closure_node) orelse return null;
    if (info.escapes) return null;
    return ref.id;
}

fn walkProgram(state: *state_mod.CompilerState, doc: *ast.Document) !void {
    // 1. Analyze every registered function (includes methods, module functions, generic instances)
    var it = state.functions.valueIterator();
    while (it.next()) |def| {
        if (def.node.* == .function_decl) {
            try analyzeFunction(state, def.node.function_decl);
        }
    }

    // 2. Analyze top-level statements in doc and module docs
    try analyzeTopLevelStatements(state, doc.statements);
    for (state.module_docs.items) |mdoc| {
        try analyzeTopLevelStatements(state, mdoc.statements);
    }
}

fn analyzeTopLevelStatements(state: *state_mod.CompilerState, stmts: []*ast.Node) !void {
    var ctx = Ctx.init(state);
    defer ctx.deinit();

    try ctx.pushScope();
    for (stmts) |s| {
        switch (s.*) {
            .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => continue,
            else => try ctx.walkStmt(s),
        }
    }
    try ctx.finalizeClosureDevirtualization();
    ctx.popScope();
}

// ── per-function walk ────────────────────────────────────────────────────────

fn analyzeFunction(state: *state_mod.CompilerState, f: ast.FunctionDecl) !void {
    var ctx = Ctx.init(state);
    defer ctx.deinit();
    ctx.in_function = true;

    try ctx.pushScope();
    if (f.params.* == .params) {
        for (f.params.params.params) |*p| {
            // `getOrPut`: `analyze` walks the program several times to reach the
            // escape fixpoint, and a plain `put` would wipe the flags recorded by
            // the earlier rounds.
            _ = try state.param_facts.getOrPut(p);
            try ctx.putParam(p.name, p);
        }
    }

    try ctx.walkStmt(f.body);
    try ctx.finalizeClosureDevirtualization();
    ctx.popScope();
}

// ── analysis context ─────────────────────────────────────────────────────────

const ScopeEntry = union(enum) {
    decl: *ast.Node,
    param: *const ast.Param,
    for_cap: struct {
        /// The *ast.Node carrying the .for_expr variant (stable address).
        for_node: *const ast.Node,
        index: usize,
    },
    /// The *ast.Node carrying the .if_expr variant (stable address).
    if_cap: *const ast.Node,
};

const Scope = std.StringHashMap(ScopeEntry);

const ClosureDeclTracker = struct {
    decl_node: *ast.Node,
    closure_node: *ast.Node,
    closure_id: u32,
    call_sites: std.ArrayList(*ast.Node) = .empty,
    value_read: bool = false,
};

const Ctx = struct {
    state: *state_mod.CompilerState,
    scopes: std.ArrayList(Scope) = .empty,
    closure_decls: std.StringHashMap(ClosureDeclTracker),
    /// Escape facts only matter for function bodies: module-level storage is
    /// allocated immortal already.
    in_function: bool = false,
    closure_base_depth: ?usize = null,

    fn init(state: *state_mod.CompilerState) Ctx {
        return .{
            .state = state,
            .scopes = .empty,
            .closure_decls = std.StringHashMap(ClosureDeclTracker).init(state.allocator),
        };
    }

    fn deinit(ctx: *Ctx) void {
        for (ctx.scopes.items) |*s| s.deinit();
        ctx.scopes.deinit(ctx.state.allocator);
        var cdit = ctx.closure_decls.valueIterator();
        while (cdit.next()) |cd| cd.call_sites.deinit(ctx.state.allocator);
        ctx.closure_decls.deinit();
    }

    fn pushScope(ctx: *Ctx) !void {
        try ctx.scopes.append(ctx.state.allocator, Scope.init(ctx.state.allocator));
    }

    fn popScope(ctx: *Ctx) void {
        if (ctx.scopes.items.len == 0) return;
        var s = ctx.scopes.pop().?;
        s.deinit();
    }

    fn putDecl(ctx: *Ctx, name: []const u8, node: *ast.Node) !void {
        const scope = &ctx.scopes.items[ctx.scopes.items.len - 1];
        try scope.put(name, .{ .decl = node });
    }

    fn putParam(ctx: *Ctx, name: []const u8, p: *const ast.Param) !void {
        const scope = &ctx.scopes.items[ctx.scopes.items.len - 1];
        try scope.put(name, .{ .param = p });
    }

    fn putForCapture(ctx: *Ctx, name: []const u8, for_node: *const ast.Node, index: usize) !void {
        const scope = &ctx.scopes.items[ctx.scopes.items.len - 1];
        try scope.put(name, .{ .for_cap = .{ .for_node = for_node, .index = index } });
    }

    fn putIfCapture(ctx: *Ctx, name: []const u8, if_node: *const ast.Node) !void {
        const scope = &ctx.scopes.items[ctx.scopes.items.len - 1];
        try scope.put(name, .{ .if_cap = if_node });
    }

    fn finalizeClosureDevirtualization(ctx: *Ctx) !void {
        var cdit = ctx.closure_decls.iterator();
        while (cdit.next()) |entry| {
            const cdecl = entry.value_ptr;
            const bfacts = ctx.state.binding_facts.get(cdecl.decl_node) orelse state_mod.BindingFacts{};
            if (!cdecl.value_read and !bfacts.reassigned) {
                if (ctx.state.closures.get(cdecl.closure_node)) |cinfo| {
                    if (!cinfo.escapes) {
                        try ctx.state.devirtualized_closures.put(cdecl.decl_node, cdecl.closure_id);
                        try ctx.state.devirtualized_closures.put(cdecl.closure_node, cdecl.closure_id);
                        for (cdecl.call_sites.items) |cs| {
                            try ctx.state.call_targets.put(cs, .{ .key = cinfo.name, .closure_id = cdecl.closure_id });
                            if (cs.* == .call) {
                                try ctx.state.call_targets.put(cs.call.callee, .{ .key = cinfo.name, .closure_id = cdecl.closure_id });
                            }
                        }
                    }
                }
            }
        }
    }

    fn markRead(ctx: *Ctx, name: []const u8) void {
        if (ctx.closure_decls.getPtr(name)) |cdecl| {
            cdecl.value_read = true;
        }
        var i = ctx.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &ctx.scopes.items[i];
            if (scope.get(name)) |entry| {
                switch (entry) {
                    .decl => |node| {
                        if (ctx.state.binding_facts.getPtr(node)) |f| f.read = true;
                    },
                    .param => |p| {
                        if (ctx.state.param_facts.getPtr(p)) |f| f.read = true;
                    },
                    .for_cap => |fc| {
                        if (ctx.state.for_capture_facts.getPtr(fc.for_node)) |slots| {
                            if (fc.index < 2) slots[fc.index].read = true;
                        }
                    },
                    .if_cap => |if_node| {
                        if (ctx.state.if_capture_facts.getPtr(if_node)) |f| f.read = true;
                    },
                }
                return;
            }
        }
    }

    fn markAssigned(ctx: *Ctx, name: []const u8) void {
        var i = ctx.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &ctx.scopes.items[i];
            if (scope.get(name)) |entry| {
                if (ctx.closure_base_depth) |base| {
                    if (i < base) {
                        switch (entry) {
                            .decl => |node| ctx.state.addr_taken_decls.put(node.declaration.value, {}) catch {},
                            .param => |p| ctx.state.addr_taken_params.put(p, {}) catch {},
                            else => {},
                        }
                    }
                }
                switch (entry) {
                    .decl => |node| {
                        if (ctx.state.binding_facts.getPtr(node)) |f| f.assigned = true;
                    },
                    .param => |p| {
                        if (ctx.state.param_facts.getPtr(p)) |f| f.assigned = true;
                    },
                    .for_cap => |fc| {
                        if (ctx.state.for_capture_facts.getPtr(fc.for_node)) |slots| {
                            if (fc.index < 2) slots[fc.index].assigned = true;
                        }
                    },
                    .if_cap => |if_node| {
                        if (ctx.state.if_capture_facts.getPtr(if_node)) |f| f.assigned = true;
                    },
                }
                return;
            }
        }
    }

    fn markReassigned(ctx: *Ctx, name: []const u8) void {
        var i = ctx.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &ctx.scopes.items[i];
            if (scope.get(name)) |entry| {
                if (ctx.closure_base_depth) |base| {
                    if (i < base) {
                        switch (entry) {
                            .decl => |node| ctx.state.addr_taken_decls.put(node.declaration.value, {}) catch {},
                            .param => |p| ctx.state.addr_taken_params.put(p, {}) catch {},
                            else => {},
                        }
                    }
                }
                switch (entry) {
                    .decl => |node| {
                        if (ctx.state.binding_facts.getPtr(node)) |f| {
                            f.assigned = true;
                            f.reassigned = true;
                        }
                    },
                    .param => |p| {
                        if (ctx.state.param_facts.getPtr(p)) |f| {
                            f.assigned = true;
                            f.reassigned = true;
                        }
                    },
                    .for_cap => |fc| {
                        if (ctx.state.for_capture_facts.getPtr(fc.for_node)) |slots| {
                            if (fc.index < 2) {
                                slots[fc.index].assigned = true;
                                slots[fc.index].reassigned = true;
                            }
                        }
                    },
                    .if_cap => |if_node| {
                        if (ctx.state.if_capture_facts.getPtr(if_node)) |f| {
                            f.assigned = true;
                            f.reassigned = true;
                        }
                    },
                }
                return;
            }
        }
    }

    fn lookup(ctx: *Ctx, name: []const u8) ?ScopeEntry {
        var i = ctx.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (ctx.scopes.items[i].get(name)) |entry| return entry;
        }
        return null;
    }

    /// Remember that `node` names a local bound to a closure literal, so a
    /// closure passed to a call through a variable can still be identified.
    /// Whether the binding stayed put is re-checked when the fact is used.
    fn recordClosureValue(ctx: *Ctx, node: *ast.Node, name: []const u8) !void {
        const cdecl = ctx.closure_decls.get(name) orelse return;
        const entry = ctx.lookup(name) orelse return;
        switch (entry) {
            // A shadowing declaration of the same name is a different closure.
            .decl => |decl_node| if (decl_node != cdecl.decl_node) return,
            else => return,
        }
        try ctx.state.closure_value_ids.put(node, .{
            .decl_node = cdecl.decl_node,
            .closure_node = cdecl.closure_node,
            .id = cdecl.closure_id,
        });
    }

    /// Remember that `obj.field` always reads the same closure literal, when
    /// `obj` is a local built from a struct literal that initializes the field
    /// with that closure. A later field write or `&obj` marks the local
    /// `assigned`, and `pruneMemberClosures` drops the entry then.
    fn recordMemberClosure(ctx: *Ctx, node: *ast.Node, m: ast.Member) !void {
        if (m.object.* != .primary) return;
        const obj = m.object.primary;
        if (obj.kind != .identifier and obj.kind != .register) return;
        const entry = ctx.lookup(obj.name) orelse return;
        const decl_node = switch (entry) {
            .decl => |d| d,
            else => return,
        };
        if (decl_node.* != .declaration) return;
        const value = decl_node.declaration.value;
        if (value.* != .struct_init) return;
        const prop = m.property.primary.name;
        for (value.struct_init.fields) |field| {
            if (!std.mem.eql(u8, field.name, prop)) continue;
            const ref = ctx.closureRefOf(field.value) orelse return;
            try ctx.state.closure_member_ids.put(node, .{
                .decl_node = decl_node,
                .closure_node = ref.closure_node,
                .id = ref.id,
            });
            return;
        }
    }

    /// Remember that `arr[i]` always reads the same closure literal, when `arr`
    /// is a local built from an array literal, `i` is a compile-time constant,
    /// and that element holds the closure. Mutating the array, or taking its
    /// address, marks the local `assigned` and drops the entry.
    fn recordIndexClosure(ctx: *Ctx, node: *ast.Node, ix: ast.Index) !void {
        if (ix.is_slice) return;
        const index_node = ix.index orelse return;
        const index = constantIndex(index_node) orelse return;
        if (ix.object.* != .primary) return;
        const obj = ix.object.primary;
        if (obj.kind != .identifier and obj.kind != .register) return;
        const entry = ctx.lookup(obj.name) orelse return;
        const decl_node = switch (entry) {
            .decl => |d| d,
            else => return,
        };
        if (decl_node.* != .declaration) return;
        const value = decl_node.declaration.value;
        if (value.* != .array_literal) return;
        if (index >= value.array_literal.elements.len) return;
        const ref = ctx.closureRefOf(value.array_literal.elements[index]) orelse return;
        try ctx.state.closure_index_ids.put(node, .{
            .decl_node = decl_node,
            .closure_node = ref.closure_node,
            .id = ref.id,
        });
    }

    /// The closure an expression denotes: a closure literal, or a local bound to
    /// one that is never reassigned.
    fn closureRefOf(ctx: *Ctx, expr: *ast.Node) ?state_mod.ClosureValueRef {
        if (expr.* == .function_decl) {
            const info = ctx.state.closures.get(expr) orelse return null;
            return .{ .decl_node = expr, .closure_node = expr, .id = info.id };
        }
        if (expr.* != .primary) return null;
        const p = expr.primary;
        if (p.kind != .identifier and p.kind != .register) return null;
        const cdecl = ctx.closure_decls.get(p.name) orelse return null;
        // A shadowing declaration of the same name is a different closure.
        const entry = ctx.lookup(p.name) orelse return null;
        switch (entry) {
            .decl => |decl_node| if (decl_node != cdecl.decl_node) return null,
            else => return null,
        }
        if (ctx.state.binding_facts.get(cdecl.decl_node)) |facts| {
            if (facts.reassigned) return null;
        }
        return .{
            .decl_node = cdecl.decl_node,
            .closure_node = cdecl.closure_node,
            .id = cdecl.closure_id,
        };
    }

    /// The named binding a place expression starts from: `obj` for `&obj`,
    /// `&obj.field` and `&obj[i]`. Null for places that no binding backs.
    fn placeRoot(place: *ast.Node) ?*ast.Node {
        var root = place;
        while (true) {
            switch (root.*) {
                .member => |m| root = m.object,
                .index => |ix| root = ix.object,
                .primary => break,
                else => return null,
            }
        }
        if (root.primary.kind != .identifier and root.primary.kind != .register) return null;
        return root;
    }

    /// Record that `&place` hands out a pointer that outlives this frame.
    ///
    /// Consumers rely on this: the emitter boxes the binding in immortal heap,
    /// so a pointer stored into a field (or returned) cannot dangle once the
    /// frame is rewound. Keyed the way each consumer sees the
    /// binding: locals by their initializer node, parameters by the `ast.Param`.
    ///
    /// `&obj.field` counts: the pointer points into `obj`, so `obj` itself has
    /// to outlive the frame.
    fn markAddrTaken(ctx: *Ctx, place: *ast.Node) anyerror!void {
        if (!ctx.in_function) return; // globals already live forever
        // Escaping implies addressed: the slot has to be writable as well as
        // long-lived.
        try ctx.markAddressed(place);
        const root = placeRoot(place) orelse return;
        const entry = ctx.lookup(root.primary.name) orelse return;
        switch (entry) {
            .decl => |decl_node| try ctx.state.addr_taken_decls.put(decl_node.declaration.value, {}),
            .param => |p| try ctx.state.addr_taken_params.put(p, {}),
            // Loop/if captures are re-bound per iteration by the backends; a
            // `&capture` is only reachable from inside that iteration.
            .for_cap, .if_cap => {},
        }
    }

    /// Record that `&place` was taken on this binding, regardless of whether the
    /// pointer escapes. Both backends need it to make the storage writable; it
    /// is a weaker fact than `addr_taken_*`, which additionally requires log
    /// immorality. Recorded for every `&` in the body, not only escape sites.
    fn markAddressed(ctx: *Ctx, place: *ast.Node) anyerror!void {
        if (!ctx.in_function) return; // globals are already writable
        const root = placeRoot(place) orelse return;
        const entry = ctx.lookup(root.primary.name) orelse return;
        switch (entry) {
            .decl => |decl_node| try ctx.state.addressed_decls.put(decl_node.declaration.value, {}),
            .param => |p| try ctx.state.addressed_params.put(p, {}),
            // Captures are re-bound per iteration, so the backends never expose
            // their storage directly.
            .for_cap, .if_cap => {},
        }
    }

    /// Note that `expr` is stored somewhere that may outlive the frame. Only
    /// then does an address-taken local need immortal storage: a pointer that is
    /// read, compared, or passed to a callee that does not keep it dies with the
    /// frame and can stay on the stack.
    fn noteEscape(ctx: *Ctx, expr: *ast.Node) anyerror!void {
        var inner = expr;
        while (true) {
            switch (inner.*) {
                .comptime_expr => |c| inner = c.expr,
                .try_expr => |t| inner = t.expression,
                .unwrap_expr => |u| inner = u.expression,
                // `@as(T, ptr)` / `@constCast(ptr)` are value-preserving.
                .call => |c| {
                    if (c.args.len == 0 or c.callee.* != .primary) break;
                    const name = c.callee.primary.name;
                    if (std.mem.eql(u8, name, "@as") and c.args.len == 2) {
                        inner = c.args[1];
                    } else if (std.mem.eql(u8, name, "@constCast") or std.mem.eql(u8, name, "@alignCast")) {
                        inner = c.args[0];
                    } else break;
                },
                else => break,
            }
        }
        switch (inner.*) {
            .function_decl => {
                if (ctx.state.closures.getPtr(inner)) |info| {
                    info.escapes = true;
                }
            },
            .unary => |u| if (std.mem.eql(u8, u.operator, "&")) try ctx.markAddrTaken(u.arg),
            .primary => |p| {
                if (p.kind != .identifier and p.kind != .register) return;
                // A parameter holds a pointer value; handing it on means this
                // function keeps a pointer the caller gave it.
                if (ctx.lookup(p.name)) |entry| switch (entry) {
                    .param => |param| try ctx.state.escaping_params.put(param, {}),
                    .decl => |decl_node| {
                        if (decl_node.* == .declaration) {
                            if (ctx.state.closures.getPtr(decl_node.declaration.value)) |info| {
                                info.escapes = true;
                            }
                        }
                    },
                    else => {},
                };
            },
            else => {},
        }
    }

    /// True when a parameter's declared type is (or contains) an escaping
    /// `@task` function type: the callee may keep and invoke the closure
    /// after returning, so the caller's environment must be immortal.
    fn annotationIsEscaping(n: ?*const ast.Node) bool {
        const t = n orelse return false;
        return switch (t.*) {
            .func_type => |f| f.is_escaping,
            .union_type => |u| Ctx.annotationIsEscaping(u.left) or Ctx.annotationIsEscaping(u.right),
            else => false,
        };
    }

    /// True when the binding currently visible under `name` (a local decl or
    /// a parameter) was declared with an escaping `@task` annotation:
    /// storing a closure there is a store into an escaping slot.
    fn bindingAnnotationIsEscaping(ctx: *Ctx, name: []const u8) bool {
        const entry = ctx.lookup(name) orelse return false;
        return switch (entry) {
            .decl => |decl_node| decl_node.* == .declaration and annotationIsEscaping(decl_node.declaration.type_annotation),
            .param => |param| annotationIsEscaping(param.type_annotation),
            else => false,
        };
    }

    /// Does the callee keep the pointer passed at `index`? Unknown callees
    /// (builtins, externs, variadics) are assumed to keep it.
    fn argEscapes(ctx: *Ctx, call_node: *ast.Node, c: ast.Call, index: usize) bool {
        const target = ctx.state.call_targets.get(c.callee) orelse return true;
        const def = ctx.state.funcDefPtrByName(target.key) orelse return true;
        if (def.is_variadic or def.node.* != .function_decl) return true;
        const f = &def.node.function_decl;
        if (f.params.* != .params) return true;
        const params = f.params.params.params;
        // A generic call's type arguments bind no value slot (they may lead or
        // sit between value args). Align on the recorded value-argument list.
        const offset: usize = if (target.receiver_mode == .none) 0 else 1;
        const slot: usize = if (ctx.state.generic_calls.get(call_node)) |gc| blk: {
            var value_i: ?usize = null;
            for (gc.value_args, 0..) |va, i| {
                if (va == c.args[index]) {
                    value_i = i;
                    break;
                }
            }
            // A type argument is compile-time: it cannot outlive the frame.
            const vi = value_i orelse return false;
            break :blk vi + offset;
        } else index + offset;
        if (slot >= params.len) return true;
        if (annotationIsEscaping(params[slot].type_annotation)) return true;
        return ctx.state.escaping_params.contains(&params[slot]);
    }

    fn walkPlaceRootAssigned(ctx: *Ctx, node: *ast.Node) anyerror!void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind == .identifier or p.kind == .register) ctx.markAssigned(p.name);
            },
            .member => |m| try ctx.walkPlaceRootAssigned(m.object),
            .index => |ix| try ctx.walkPlaceRootAssigned(ix.object),
            else => try ctx.walkExpr(node),
        }
    }

    fn walkAssignTarget(ctx: *Ctx, node: *ast.Node) anyerror!void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind == .identifier or p.kind == .register) ctx.markReassigned(p.name);
            },
            .member => |m| {
                try ctx.walkPlaceRootAssigned(m.object);
                try ctx.walkExpr(m.object);
            },
            .index => |ix| {
                try ctx.walkPlaceRootAssigned(ix.object);
                try ctx.walkExpr(ix.object);
                if (ix.index) |v| try ctx.walkExpr(v);
                if (ix.end) |v| try ctx.walkExpr(v);
            },
            else => try ctx.walkExpr(node),
        }
    }

    fn ctypeMayWrite(ct: state_mod.CType) bool {
        return switch (ct) {
            .ptr, .optional_ptr => true,
            else => false,
        };
    }

    /// A C callee may write through a pointer argument, so the underlying LLTS
    /// storage cannot be emitted as an immutable Zig local.
    fn externWritesArrayStorage(ctx: *Ctx, arg: *ast.Node) bool {
        const t = ctx.state.type_ir_of_results.get(arg) orelse return false;
        return switch (ir.peelDefined(t)) {
            .array => |arr| arr.length != null and !arr.is_const,
            else => false,
        };
    }

    fn markExternWriteRoot(ctx: *Ctx, node: *ast.Node) void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind == .identifier or p.kind == .register) ctx.markAssigned(p.name);
            },
            .member => |m| markExternWriteRoot(ctx, m.object),
            .index => |ix| markExternWriteRoot(ctx, ix.object),
            else => {},
        }
    }

    fn walkExpr(ctx: *Ctx, node: *ast.Node) anyerror!void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind == .identifier or p.kind == .register) {
                    ctx.markRead(p.name);
                    try ctx.recordClosureValue(node, p.name);
                }
            },
            .literal => {},
            .binary => |b| {
                // Compile-time type-eq folds — operands are not evaluated.
                if (ctx.state.type_eq_folds.get(b.left) != null) return;
                if (std.mem.eql(u8, b.operator, "|>")) {
                    // `x |> obj.method` — pointer receiver mutates its receiver.
                    const callee: *ast.Node = if (b.right.* == .call) b.right.call.callee else b.right;
                    if (callee.* == .member and callee.member.property.* == .primary) {
                        const m = &callee.member;
                        if (ctx.state.call_targets.get(callee)) |t| {
                            if (t.receiver_mode == .pointer) try ctx.walkPlaceRootAssigned(m.object);
                        }
                    }
                }
                try ctx.walkExpr(b.left);
                try ctx.walkExpr(b.right);
            },
            .unary => |u| {
                if (std.mem.eql(u8, u.operator, "&")) {
                    // Merely taking an address does not escape the frame; the
                    // escape positions are the ones that call `noteEscape`.
                    // It does make the binding's storage writable, though.
                    try ctx.markAddressed(u.arg);
                    try ctx.walkPlaceRootAssigned(u.arg);
                } else {
                    try ctx.walkExpr(u.arg);
                }
            },
            .assignment => |asn| {
                try ctx.walkAssignTarget(asn.left);
                try ctx.walkExpr(asn.right);
                // `obj.field = &x` / `arr[i] = &x` publish the pointer into
                // storage that outlives the frame. Assigning to a name that is
                // not local to this body (a module global) escapes for the same
                // reason.
                const stores_into_place = switch (asn.left.*) {
                    .member, .index => true,
                    .unary => |u| std.mem.eql(u8, u.operator, "*"),
                    .primary => |p| (p.kind == .identifier or p.kind == .register) and ctx.lookup(p.name) == null,
                    else => false,
                };
                if (stores_into_place) try ctx.noteEscape(asn.right);
                // Assigning into an existing `@task`-typed local or parameter
                // is the same store into an escaping slot.
                if (asn.left.* == .primary and ctx.bindingAnnotationIsEscaping(asn.left.primary.name)) {
                    try ctx.noteEscape(asn.right);
                }
            },
            .call => |c| {
                if (c.inline_asm) |spec| {
                    for (spec.outputs) |output| {
                        if (output.arg_index) |index| try ctx.walkAssignTarget(c.args[index]);
                    }
                    for (spec.inputs) |input| try ctx.walkExpr(c.args[input.arg_index]);
                    return;
                }
                // Compile-time intrinsics don't evaluate operands at runtime.
                if (c.callee.* == .primary) {
                    const name = c.callee.primary.name;
                    if (std.mem.eql(u8, name, "@typeOf") or
                        std.mem.eql(u8, name, "@sizeOf") or
                        std.mem.eql(u8, name, "@alignOf") or
                        std.mem.eql(u8, name, "@zeroed") or
                        std.mem.eql(u8, name, "@nameOf") or
                        std.mem.eql(u8, name, "@fieldCount") or
                        std.mem.eql(u8, name, "@fieldName") or
                        std.mem.eql(u8, name, "@fieldType") or
                        std.mem.eql(u8, name, "@fieldOffset")) return;
                    if ((std.mem.eql(u8, name, "@as") or std.mem.eql(u8, name, "@ptrFromInt")) and c.args.len == 2) {
                        try ctx.walkExpr(c.args[1]);
                        return;
                    }
                    // `@addrOf(place)` hands out the place's address just like
                    // `&place`, so the binding must live in writable storage —
                    // otherwise a write through the pointer is invisible to
                    // reads of the binding. The generic argument walk below
                    // still records escaping arguments.
                    if (std.mem.eql(u8, name, "@addrOf") and c.args.len == 1) {
                        try ctx.markAddressed(c.args[0]);
                        try ctx.walkPlaceRootAssigned(c.args[0]);
                    }
                    // `@memset`/`@memcpy` write through their destination, so a
                    // fixed array passed there must be emitted writable (`var`)
                    // — otherwise reads of it fold to the initializer.
                    if ((std.mem.eql(u8, name, "@memcpy") or std.mem.eql(u8, name, "@memset")) and c.args.len >= 1) {
                        try ctx.markAddressed(c.args[0]);
                        try ctx.walkPlaceRootAssigned(c.args[0]);
                    }
                }
                const extern_info: ?state_mod.ExternInfo = if (ctx.state.extern_calls.get(node)) |ename|
                    ctx.state.externs.get(ename)
                else
                    null;
                for (c.args, 0..) |arg, ai| {
                    try ctx.walkExpr(arg);
                    if (extern_info) |ext| {
                        if (ai < ext.params.len and ctypeMayWrite(ext.params[ai].ctype) and externWritesArrayStorage(ctx, arg)) {
                            markExternWriteRoot(ctx, arg);
                        }
                    }
                    // A callee that keeps the pointer (or one we cannot see
                    // into) extends the pointee's lifetime past this frame.
                    if (ctx.argEscapes(node, c, ai)) try ctx.noteEscape(arg);
                }
                if (c.callee.* == .member) {
                    const m = &c.callee.member;
                    if (m.property.* == .primary) {
                        // Pointer-receiver method mutates its receiver.
                        if (ctx.state.call_targets.get(c.callee)) |t| {
                            if (t.receiver_mode == .pointer) {
                                try ctx.walkPlaceRootAssigned(m.object);
                                try ctx.walkExpr(m.object);
                                return;
                            }
                        }
                    }
                    try ctx.walkExpr(m.object);
                    // The callee is a field of func type: it skips the generic
                    // member walk, so record its closure here.
                    if (m.property.* == .primary) try ctx.recordMemberClosure(c.callee, m.*);
                } else {
                    if (c.callee.* == .function_decl) {
                        if (ctx.state.closures.get(c.callee)) |info| {
                            try ctx.state.call_targets.put(node, .{ .key = info.name, .closure_id = info.id });
                            try ctx.state.call_targets.put(c.callee, .{ .key = info.name, .closure_id = info.id });
                        }
                        try ctx.walkExpr(c.callee);
                    } else if (c.callee.* == .primary and (c.callee.primary.kind == .identifier or c.callee.primary.kind == .register)) {
                        const pname = c.callee.primary.name;
                        if (ctx.closure_decls.getPtr(pname)) |cdecl| {
                            try cdecl.call_sites.append(ctx.state.allocator, node);
                        } else {
                            try ctx.walkExpr(c.callee);
                        }
                    } else {
                        try ctx.walkExpr(c.callee);
                    }
                }
            },
            .member => |m| {
                try ctx.walkExpr(m.object);
                if (m.property.* != .primary) {
                    try ctx.walkExpr(m.property);
                } else {
                    try ctx.recordMemberClosure(node, m);
                }
            },
            .index => |ix| {
                // A slice view borrows the backing aggregate, and the view is
                // writable whenever the source is. The root must therefore be
                // emitted as mutable storage even if the view itself is the
                // only thing that writes through it.
                if (ix.is_slice) try ctx.walkPlaceRootAssigned(ix.object);
                try ctx.walkExpr(ix.object);
                if (ix.index) |v| try ctx.walkExpr(v);
                if (ix.end) |v| try ctx.walkExpr(v);
                try ctx.recordIndexClosure(node, ix);
            },
            .array_literal => |al| {
                for (al.elements) |e| {
                    try ctx.walkExpr(e);
                    try ctx.noteEscape(e);
                }
            },
            .try_expr => |t| try ctx.walkExpr(t.expression),
            .unwrap_expr => |u| try ctx.walkExpr(u.expression),
            .error_expr => |e| {
                for (e.args) |arg| try ctx.walkExpr(arg);
            },
            .struct_init => |si| {
                if (si.type_expr) |te| try ctx.walkExpr(te);
                for (si.fields) |field| {
                    try ctx.walkExpr(field.value);
                    // The aggregate may be stored or returned; a pointer in one
                    // of its fields then outlives this frame.
                    try ctx.noteEscape(field.value);
                }
            },
            .comptime_expr => |ce| try ctx.walkExpr(ce.expr),
            .block, .return_expr, .defer_stmt, .break_expr, .continue_expr, .if_expr, .for_expr, .switch_expr => try ctx.walkStmt(node),
            .function_decl => |f| {
                const prev_closure_depth = ctx.closure_base_depth;
                ctx.closure_base_depth = ctx.scopes.items.len;
                defer ctx.closure_base_depth = prev_closure_depth;
                try ctx.pushScope();
                defer ctx.popScope();
                if (f.params.* == .params) {
                    for (f.params.params.params) |*p| {
                        _ = try ctx.state.param_facts.getOrPut(p);
                        try ctx.putParam(p.name, p);
                    }
                }
                try ctx.walkStmt(f.body);
            },
            else => {},
        }
    }

    fn walkStmt(ctx: *Ctx, node: *ast.Node) anyerror!void {
        switch (node.*) {
            .declaration => |d| {
                try ctx.walkExpr(d.value);
                // `$t: @task(): void = closure` stores the closure in an
                // escaping slot: its environment must outlive this frame,
                // exactly as when passed straight to an escaping parameter.
                if (annotationIsEscaping(d.type_annotation) or ctx.bindingAnnotationIsEscaping(d.name)) try ctx.noteEscape(d.value);
                // Insert *after* walking initializer to match runtime scoping.
                // `getOrPut`: repeated fixpoint rounds must not clear flags.
                _ = try ctx.state.binding_facts.getOrPut(node);
                try ctx.putDecl(d.name, node);
                if (d.value.* == .function_decl) {
                    if (ctx.state.closures.get(d.value)) |info| {
                        try ctx.closure_decls.put(d.name, .{
                            .decl_node = node,
                            .closure_node = d.value,
                            .closure_id = info.id,
                            .call_sites = .empty,
                        });
                    }
                }
            },
            .block => |b| {
                try ctx.pushScope();
                for (b.statements) |s| try ctx.walkStmt(s);
                ctx.popScope();
            },
            .return_expr => |r| {
                if (r.return_value) |v| {
                    try ctx.walkExpr(v);
                    try ctx.noteEscape(v);
                }
            },
            .defer_stmt => |d| try ctx.walkStmt(d.body),
            .break_expr => |b| {
                if (b.value) |v| try ctx.walkExpr(v);
            },
            .continue_expr => |c| {
                if (c.value) |v| try ctx.walkExpr(v);
            },
            .if_expr => |*i| {
                try ctx.walkExpr(i.condition);
                // Comptime-specialized `@if`: only the live arm has binding facts.
                if (ctx.state.comptime_if_folds.get(node)) |go| {
                    if (go) {
                        try ctx.walkStmt(i.body);
                    } else if (i.else_body) |e| {
                        try ctx.walkStmt(e);
                    }
                } else if (i.pipe_value) |pv| {
                    if (pv.* == .primary and
                        (pv.primary.kind == .identifier or pv.primary.kind == .register))
                    {
                        const cap_name = pv.primary.name;
                        try ctx.state.if_capture_facts.put(node, .{});
                        try ctx.pushScope();
                        try ctx.putIfCapture(cap_name, node);
                        try ctx.walkStmt(i.body);
                        ctx.popScope();
                    } else {
                        try ctx.walkExpr(pv);
                        try ctx.walkStmt(i.body);
                    }
                    if (i.else_body) |e| try ctx.walkStmt(e);
                } else {
                    try ctx.walkStmt(i.body);
                    if (i.else_body) |e| try ctx.walkStmt(e);
                }
            },
            .for_expr => |*f| {
                try ctx.walkExpr(f.expr);
                try ctx.state.for_capture_facts.put(node, .{ .{}, .{} });
                try ctx.pushScope();
                for (f.captures, 0..) |cap, ci| {
                    if (ci < 2) try ctx.putForCapture(cap.name, node, ci);
                }
                try ctx.walkStmt(f.body);
                ctx.popScope();
            },
            .switch_expr => |sw| {
                try ctx.walkExpr(sw.condition);
                // Comptime-specialized `@switch`: only the live prong has
                // binding facts.
                if (ctx.state.comptime_switch_folds.get(node)) |live| {
                    if (live < sw.prongs.len) try ctx.walkStmt(sw.prongs[live].body);
                    return;
                }
                for (sw.prongs) |prong| {
                    for (prong.patterns) |p| try ctx.walkExpr(p);
                    try ctx.walkStmt(prong.body);
                }
            },
            .function_decl => try ctx.walkExpr(node),
            .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => {},
            else => try ctx.walkExpr(node),
        }
    }
};
