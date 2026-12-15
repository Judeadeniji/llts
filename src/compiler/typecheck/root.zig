const std = @import("std");
const ast = @import("../../ast/root.zig");

const state_mod = @import("../state.zig");
const from_ast = @import("from_ast.zig");
const ir = @import("ir.zig");
const path = @import("../path.zig");
const intrinsics = @import("../intrinsics.zig");
const compiler_errors = @import("../../errors/compile.zig");
const widths = @import("../widths.zig");
const layout = @import("../layout.zig");
const generics = @import("../generics.zig");
const report = @import("../../errors/report.zig");
const cfg_mod = @import("cfg.zig");
const flow_mod = @import("flow.zig");
const reachability = @import("../reachability.zig");
const const_eval = @import("../const_eval.zig");
const sendability = @import("../analyze/sendability.zig");

/// Binding at the root of a place expression: `a`, `a.b.c`, `a[i].b` → `a`.
fn placeRoot(node: *const ast.Node) ?[]const u8 {
    var n = node;
    while (true) {
        switch (n.*) {
            .primary => |p| return if (p.kind == .identifier or p.kind == .register) p.name else null,
            .member => |m| n = m.object,
            .index => |ix| n = ix.object,
            else => return null,
        }
    }
}

pub fn typeOfConstValue(state: *state_mod.CompilerState, ta: ir.TypeAlloc, val: const_eval.ConstValue) anyerror!ir.Type {
    return switch (val) {
        .null => ir.TNull,
        .bool => ir.TBool,
        .i64 => ir.TI64,
        .f64 => ir.TF64,
        .string => ir.TString,
        .enum_variant => |ev| ir.Type{ .enum_ = try state.enumDeclId(ev.enum_name) },
        .array => |arr| {
            if (arr.elements.items.len == 0) {
                return try ta.arrayType(ir.TUnknown, 0, false);
            }
            var elem_ty = try typeOfConstValue(state, ta, arr.elements.items[0]);
            for (arr.elements.items[1..]) |elem| {
                const cur_ty = try typeOfConstValue(state, ta, elem);
                if (!ir.typeEquals(elem_ty, cur_ty)) {
                    elem_ty = try ta.unionType(&.{ elem_ty, cur_ty });
                }
            }
            return try ta.arrayType(elem_ty, arr.elements.items.len, false);
        },
        .tuple => |items| {
            const types = try ta.allocator.alloc(ir.Type, items.len);
            for (items, 0..) |item, i| {
                types[i] = try typeOfConstValue(state, ta, item);
            }
            return try ta.tupleType(types);
        },
        .struct_val => |s| {
            if (state.structIdByName(s.type_name)) |sid| {
                return ir.Type{ .struct_ = sid };
            }
            var fields = try ta.allocator.alloc(ir.ShapeField, s.fields.count());
            var it = s.fields.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                fields[i] = .{
                    .name = entry.key_ptr.*,
                    .ty = try typeOfConstValue(state, ta, entry.value_ptr.*),
                };
            }
            return try ta.shapeType(fields);
        },
    };
}

fn checkConstFitsDeclaredWidth(state: *state_mod.CompilerState, type_annotation: ?*ast.Node, cval: const_eval.ConstValue) !void {
    const ta = type_annotation orelse return;
    if (ta.* != .primary or ta.primary.kind != .identifier) return;
    const w = widths.fromName(ta.primary.name) orelse return;
    try const_eval.checkFitsWidth(state, cval, w);
}

pub const typeAstToDisplay = from_ast.typeAstToDisplay;
pub const typeAstToDisplayQualified = from_ast.typeAstToDisplayQualified;

pub const TypecheckError = error{ OutOfMemory, CompileError, Overflow, InvalidCharacter };

/// A labeled control-flow target visible to `continue`.
pub const LabelKind = enum { loop, switch_, block, if_ };

pub const LabelFrame = struct {
    name: []const u8,
    kind: LabelKind,
    /// `@switch` scrutinee type: an operand of `continue :label value` must be
    /// assignable to it (null for non-switch labels).
    cond_type: ?ir.Type = null,
};

pub const Env = struct {
    locals: std.ArrayList(std.StringHashMap(ir.Type)),
    globals: std.StringHashMap(ir.Type),
    /// Scope-correct static-function keys for bindings declared as
    /// `$f = someFunction` (devirtualized aliases), parallel to
    /// `locals` (one map per scope) and `globals`. Mirrors the
    /// emitter's `Binding.fn_key`: typecheck publishes `call_targets`
    /// for calls through such bindings from the binding's own key,
    /// never from the program-wide `fn_aliases` name table.
    local_fn_keys: std.ArrayList(std.StringHashMap([]const u8)),
    global_fn_keys: std.StringHashMap([]const u8),
    /// Module-global fn keys shared across function envs (see
    /// `decl_globals`); consulted after this env's own globals.
    decl_global_fn_keys: ?*const std.StringHashMap([]const u8) = null,
    expected_return: ?ir.Type = null,
    annotated_return: ?ir.Type = null,
    /// Const names visible outside any pushed scope (module level / function-wide).
    const_names: std.StringHashMap(void),
    /// Const names per lexical scope, parallel to `locals`. Block-local `@const`s
    /// live here so they are forgotten when the block exits.
    const_scopes: std.ArrayList(std.StringHashMap(void)),
    /// When set, literals keep singleton types (`"x"`, `0`, `true`) and arrays become deep tuples.
    prefer_literals: bool = false,
    /// True while typechecking a function body — locals must not overwrite `global_types`.
    in_function: bool = false,
    /// CFG-based flow analysis results for the current function body (arena-owned).
    flow_results: ?*const flow_mod.FlowResults = null,
    /// Current flow-sensitive narrowing overlay.  Consulted by `lookup` only
    /// to *refine* an existing lexical binding.  Updated as the AST walker
    /// enters each statement / branch whose entry env the dataflow pass
    /// computed.
    flow: ?*const flow_mod.FlowEnv = null,
    /// Names whose declaring scope has been popped.  The dataflow pass does
    /// not model lexical scoping (blocks are flattened into the CFG), so its
    /// snapshots may still contain bindings that the walker has popped —
    /// possibly shadowing an outer binding of the same name.  `lookup` skips
    /// the flow overlay for these names (sound; loses precision after
    /// shadowing).  Monotonic: never unmarked.
    flow_dead: std.StringHashMap(void),
    /// Innermost-last labeled control-flow targets (`@for`, `@switch`, labeled
    /// block, `@if`) consulted by `continue :label [value]`.
    labels: std.ArrayList(LabelFrame) = .empty,
    /// Module globals with statically known types (see `seedDeclEnv`), consulted
    /// after `globals`. Shared across function envs, never copied.
    decl_globals: ?*const std.StringHashMap(ir.Type) = null,
    /// Module-level `@const` / `@import` names of the whole compilation unit.
    /// Shared across function envs, never copied: the set is fixed before any
    /// function is checked, so re-seeding it per function was pure overhead.
    top_consts: ?*const std.StringHashMap(void) = null,
    current_fn: ?[]const u8 = null,
    /// Struct whose body declares the function currently being checked.
    /// `null` for free functions; privacy compares it against a field's owner.
    current_struct: ?state_mod.StructId = null,
    current_closure: ?u32 = null,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) Env {
        return .{
            .locals = .empty,
            .globals = std.StringHashMap(ir.Type).init(allocator),
            .local_fn_keys = .empty,
            .global_fn_keys = std.StringHashMap([]const u8).init(allocator),
            .const_names = std.StringHashMap(void).init(allocator),
            .const_scopes = .empty,
            .flow_dead = std.StringHashMap(void).init(allocator),
            .labels = .empty,
            .allocator = allocator,
        };
    }

    fn deinit(self: *Env) void {
        for (self.locals.items) |*m| m.deinit();
        self.locals.deinit(self.allocator);
        for (self.local_fn_keys.items) |*m| m.deinit();
        self.local_fn_keys.deinit(self.allocator);
        self.global_fn_keys.deinit();
        self.globals.deinit();
        self.const_names.deinit();
        for (self.const_scopes.items) |*m| m.deinit();
        self.const_scopes.deinit(self.allocator);
        self.flow_dead.deinit();
        self.labels.deinit(self.allocator);
    }

    fn pushScope(self: *Env) !void {
        try self.locals.append(self.allocator, std.StringHashMap(ir.Type).init(self.allocator));
        try self.local_fn_keys.append(self.allocator, std.StringHashMap([]const u8).init(self.allocator));
        try self.const_scopes.append(self.allocator, std.StringHashMap(void).init(self.allocator));
    }

    fn popScope(self: *Env) void {
        if (self.local_fn_keys.items.len > 0) {
            var fk = self.local_fn_keys.pop().?;
            fk.deinit();
        }
        if (self.locals.items.len == 0) return;
        var m = self.locals.pop().?;
        // Names leaving this scope must not be refined through `flow` any
        // more: a flow snapshot may still hold the inner (shadowing) binding.
        var kit = m.keyIterator();
        while (kit.next()) |k| self.flow_dead.put(k.*, {}) catch {};
        m.deinit();
        if (self.const_scopes.items.len > 0) {
            var c = self.const_scopes.pop().?;
            c.deinit();
        }
    }

    /// Record a `@const` name in the innermost scope (or the base set if none).
    fn putConstName(self: *Env, name: []const u8) !void {
        if (self.const_scopes.items.len > 0) {
            try self.const_scopes.items[self.const_scopes.items.len - 1].put(name, {});
        } else {
            try self.const_names.put(name, {});
        }
    }

    /// Whether `name` names a `@const` visible from the current scope.
    fn hasConstName(self: *const Env, name: []const u8) bool {
        var i = self.const_scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.const_scopes.items[i].contains(name)) return true;
        }
        if (self.const_names.contains(name)) return true;
        if (self.top_consts) |tc| return tc.contains(name);
        return false;
    }

    fn pushLabel(self: *Env, frame: LabelFrame) !void {
        try self.labels.append(self.allocator, frame);
    }

    fn popLabel(self: *Env) void {
        _ = self.labels.pop();
    }

    fn findLabel(self: *const Env, name: []const u8) ?LabelFrame {
        var i = self.labels.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.labels.items[i].name, name)) return self.labels.items[i];
        }
        return null;
    }

    /// True when `name` resolves to a `@const` binding. Inner bindings shadow
    /// outer ones, so a mutable local may reuse a module-level const's name.
    fn isConstBinding(self: *const Env, name: []const u8) bool {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (self.const_scopes.items[i].contains(name)) return true;
            if (self.locals.items[i].contains(name)) return false;
        }
        if (self.const_names.contains(name)) return true;
        if (self.top_consts) |tc| return tc.contains(name);
        return false;
    }

    /// Module-level `@const` at the root of a place expression (`C`, `C.a.b`, `C[i].x`).
    fn constPlaceRoot(self: *const Env, node: *const ast.Node) ?[]const u8 {
        const name = placeRoot(node) orelse return null;
        if (self.isLocalBinding(name)) return null;
        if (self.hasConstName(name)) return name;
        if (name.len > 0 and name[0] == '$' and self.hasConstName(name[1..])) return name;
        return null;
    }

    /// Any visible `@const` at the root of a place expression, including
    /// function and block locals. A nearer mutable binding shadows an outer
    /// constant of the same name.
    pub fn anyConstPlaceRoot(self: *const Env, node: *const ast.Node) ?[]const u8 {
        const name = placeRoot(node) orelse return null;
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (!self.locals.items[i].contains(name)) continue;
            return if (i < self.const_scopes.items.len and self.const_scopes.items[i].contains(name))
                name
            else
                null;
        }
        if (self.const_names.contains(name)) return name;
        if (self.top_consts) |tc| if (tc.contains(name)) return name;
        return null;
    }

    /// True when `name` is bound in a *local* scope (function body / block),
    /// not a module-level global. Locals shadow same-named module consts —
    /// including consts of other modules merged into this compilation unit.
    pub fn isLocalBinding(self: *const Env, name: []const u8) bool {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (self.locals.items[i].contains(name)) return true;
        }
        return false;
    }

    pub fn define(self: *Env, name: []const u8, t: ir.Type) !void {
        if (self.locals.items.len > 0) {
            try self.locals.items[self.locals.items.len - 1].put(name, t);
            // A fresh definition is a real value binding: any devirtualized
            // alias key recorded for a previous binding in this scope dies.
            if (self.local_fn_keys.items.len > 0) {
                _ = self.local_fn_keys.items[self.local_fn_keys.items.len - 1].remove(name);
            }
        } else {
            try self.globals.put(name, t);
            _ = self.global_fn_keys.remove(name);
        }
    }

    /// Record that the binding just defined for `name` is a devirtualized
    /// alias of the static function `key` (mirrors `define`'s placement).
    pub fn setFnKey(self: *Env, name: []const u8, key: []const u8) !void {
        if (self.locals.items.len > 0) {
            if (self.local_fn_keys.items.len == 0) return;
            try self.local_fn_keys.items[self.local_fn_keys.items.len - 1].put(name, key);
        } else {
            try self.global_fn_keys.put(name, key);
        }
    }

    /// The static function key for `name`'s own binding, if it was declared
    /// as an alias of a named function. Innermost scope wins; a name with
    /// no entry is either unbound or a real value binding (closure
    /// parameter/local/capture), which callers must not devirtualize.
    pub fn lookupFnKey(self: *const Env, name: []const u8) ?[]const u8 {
        var i = self.local_fn_keys.items.len;
        while (i > 0) {
            i -= 1;
            if (self.local_fn_keys.items[i].get(name)) |k| return k;
        }
        if (self.global_fn_keys.get(name)) |k| return k;
        if (self.decl_global_fn_keys) |dg| {
            if (dg.get(name)) |k| return k;
        }
        return null;
    }

    /// Install a flow overlay for the upcoming region (statement / branch).
    pub fn setFlow(self: *Env, f: ?*const flow_mod.FlowEnv) void {
        self.flow = f;
    }

    pub fn lookup(self: *Env, name: []const u8) ?ir.Type {
        // The flow overlay only *refines* an existing lexical binding: find
        // the declared type first so out-of-scope names can never resolve
        // through a stale snapshot.
        var declared: ?ir.Type = null;
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (self.locals.items[i].get(name)) |t| {
                declared = t;
                break;
            }
        }
        if (declared == null) declared = self.lookupGlobal(name);
        const d = declared orelse return null;
        // A binding whose scope was popped may still linger in the overlay
        // (the dataflow pass flattens blocks) — never refine through it.
        if (self.flow_dead.contains(name)) return d;
        if (self.flow) |f| {
            if (f.get(name)) |ft| {
                // Accept only a concrete narrowing of the declared type;
                // anything else (unknown, unrelated shadow type) falls back.
                if (!ir.involvesUnknown(ft) and ir.isSubtype(ft, d)) return ft;
            }
        }
        return d;
    }

    /// Declared (non-flow) lookup — used when assigning to a variable so the
    /// target type is the binding's declared type, not a path-narrowed one.
    pub fn lookupDeclared(self: *Env, name: []const u8) ?ir.Type {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (self.locals.items[i].get(name)) |t| return t;
        }
        return self.lookupGlobal(name);
    }

    /// Lookup in outer local scopes up to `max_depth` (used to detect closure free variables).
    pub fn lookupBelow(self: *const Env, name: []const u8, max_depth: usize) ?ir.Type {
        var i = @min(self.locals.items.len, max_depth);
        while (i > 0) {
            i -= 1;
            if (self.locals.items[i].get(name)) |t| return t;
        }
        return null;
    }

    /// Lookup in scopes at or above `min_depth` (used to detect in-closure locals/params).
    pub fn lookupAtOrAbove(self: *const Env, name: []const u8, min_depth: usize) ?ir.Type {
        var i = self.locals.items.len;
        while (i > min_depth) {
            i -= 1;
            if (self.locals.items[i].get(name)) |t| return t;
        }
        return null;
    }

    /// `globals` may record a module global as unknown (untyped in
    /// `global_types`); a statically known `decl_globals` entry wins then.
    fn lookupGlobal(self: *Env, name: []const u8) ?ir.Type {
        const found = self.globals.get(name);
        const weak = if (found) |t| ir.involvesUnknown(t) else true;
        if (weak) {
            if (self.decl_globals) |dg| {
                if (dg.get(name)) |t| return t;
            }
        }
        return found;
    }
};

/// Bare variant spelling behind a composed variant-decl name
/// (`Enum.Variant` → `Variant`); declaration names are binder keys, while
/// variant lookups key on the short spelling.
fn shortVariantName(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| return name[dot + 1 ..];
    return name;
}

/// True when `t` is a module pseudo-type (a `module`-kind declaration used
/// as a struct type) — identity by kind, never by a `module:` spelling.
fn isModuleType(state: *state_mod.CompilerState, t: ir.Type) bool {
    if (t != .struct_) return false;
    const d = state.decls.get(t.struct_) orelse return false;
    return d.kind == .module;
}

pub fn ownDisplay(state: *state_mod.CompilerState, t: ir.Type) ![]const u8 {
    const s = try ir.displayTypeAlloc(state.allocator, &state.decls, t);
    try state.owned.append(state.allocator, s);
    return s;
}

/// Like `ownDisplay`, but keeps module qualifiers — for displays stored in
/// `global_types` / signatures that are later re-parsed via `parseDisplayType`.
pub fn ownDisplayQualified(state: *state_mod.CompilerState, t: ir.Type) ![]const u8 {
    const s = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, t);
    try state.owned.append(state.allocator, s);
    return s;
}

/// Render an expression back to LLTS source for use in a diagnostic
/// suggestion. Returns null when any part of the expression has no faithful
/// single-expression form (blocks, control flow, inline asm, type nodes, …),
/// so the caller omits the suggestion rather than print code that would not
/// compile.
fn suggestionExpr(state: *state_mod.CompilerState, node: *ast.Node) !?[]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    if (!(try appendExprSource(&buf, state.allocator, node))) {
        buf.deinit(state.allocator);
        return null;
    }
    const text = try buf.toOwnedSlice(state.allocator);
    try state.owned.append(state.allocator, text);
    return text;
}

/// Append `node` as LLTS source. Returns false (leaving the buffer in an
/// unspecified state) when the node cannot be reproduced faithfully.
fn appendExprSource(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, node: *ast.Node) !bool {
    switch (node.*) {
        .primary => |p| switch (p.kind) {
            .identifier => {
                try buf.appendSlice(alloc, p.name);
                return true;
            },
            else => return false,
        },
        .literal => |lit| switch (lit.literal_type) {
            .number, .hex, .octal, .binary, .boolean, .null => {
                try buf.appendSlice(alloc, lit.value);
                return true;
            },
            .string => {
                try buf.append(alloc, '"');
                for (lit.value) |ch| switch (ch) {
                    '\\' => try buf.appendSlice(alloc, "\\\\"),
                    '"' => try buf.appendSlice(alloc, "\\\""),
                    '\n' => try buf.appendSlice(alloc, "\\n"),
                    '\r' => try buf.appendSlice(alloc, "\\r"),
                    '\t' => try buf.appendSlice(alloc, "\\t"),
                    '$' => try buf.appendSlice(alloc, "\\$"),
                    else => try buf.append(alloc, ch),
                };
                try buf.append(alloc, '"');
                return true;
            },
        },
        .member => |m| {
            if (!isAtomicExpr(m.object)) try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, m.object))) return false;
            if (!isAtomicExpr(m.object)) try buf.append(alloc, ')');
            switch (m.property.*) {
                .primary => |p| if (p.kind == .identifier) {
                    try buf.append(alloc, '.');
                    try buf.appendSlice(alloc, p.name);
                    return true;
                },
                .literal => |lit| if (lit.literal_type == .number) {
                    try buf.append(alloc, '.');
                    try buf.appendSlice(alloc, lit.value);
                    return true;
                },
                else => {},
            }
            return false;
        },
        .index => |ix| {
            if (!isAtomicExpr(ix.object)) try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, ix.object))) return false;
            if (!isAtomicExpr(ix.object)) try buf.append(alloc, ')');
            try buf.append(alloc, '[');
            if (ix.is_slice) {
                if (ix.index) |start| if (!(try appendExprSource(buf, alloc, start))) return false;
                try buf.appendSlice(alloc, "..");
                if (ix.end) |end| if (!(try appendExprSource(buf, alloc, end))) return false;
            } else {
                const idx = ix.index orelse return false;
                if (!(try appendExprSource(buf, alloc, idx))) return false;
            }
            try buf.append(alloc, ']');
            return true;
        },
        .call => |c| {
            if (c.inline_asm != null) return false;
            if (!(try appendExprSource(buf, alloc, c.callee))) return false;
            try buf.append(alloc, '(');
            for (c.args, 0..) |arg, i| {
                if (i > 0) try buf.appendSlice(alloc, ", ");
                if (!(try appendExprSource(buf, alloc, arg))) return false;
            }
            try buf.append(alloc, ')');
            return true;
        },
        .unary => |u| {
            try buf.appendSlice(alloc, u.operator);
            if (!isAtomicExpr(u.arg)) try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, u.arg))) return false;
            if (!isAtomicExpr(u.arg)) try buf.append(alloc, ')');
            return true;
        },
        .binary => |b| {
            try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, b.left))) return false;
            try buf.append(alloc, ' ');
            try buf.appendSlice(alloc, b.operator);
            try buf.append(alloc, ' ');
            if (!(try appendExprSource(buf, alloc, b.right))) return false;
            try buf.append(alloc, ')');
            return true;
        },
        .try_expr => |t| {
            if (!isAtomicExpr(t.expression)) try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, t.expression))) return false;
            if (!isAtomicExpr(t.expression)) try buf.append(alloc, ')');
            try buf.append(alloc, '?');
            return true;
        },
        .unwrap_expr => |u| {
            if (!isAtomicExpr(u.expression)) try buf.append(alloc, '(');
            if (!(try appendExprSource(buf, alloc, u.expression))) return false;
            if (!isAtomicExpr(u.expression)) try buf.append(alloc, ')');
            try buf.appendSlice(alloc, ".?");
            return true;
        },
        .array_literal => |a| {
            try buf.append(alloc, '[');
            for (a.elements, 0..) |el, i| {
                if (i > 0) try buf.appendSlice(alloc, ", ");
                if (!(try appendExprSource(buf, alloc, el))) return false;
            }
            try buf.append(alloc, ']');
            return true;
        },
        .struct_init => |si| {
            if (si.type_expr) |te| {
                if (!(try appendExprSource(buf, alloc, te))) return false;
                try buf.append(alloc, ' ');
            }
            try buf.appendSlice(alloc, "{ ");
            for (si.fields, 0..) |f, i| {
                if (i > 0) try buf.appendSlice(alloc, ", ");
                try buf.appendSlice(alloc, f.name);
                try buf.appendSlice(alloc, ": ");
                if (!(try appendExprSource(buf, alloc, f.value))) return false;
            }
            try buf.appendSlice(alloc, " }");
            return true;
        },
        .error_expr => |e| {
            try buf.appendSlice(alloc, "error(");
            for (e.args, 0..) |arg, i| {
                if (i > 0) try buf.appendSlice(alloc, ", ");
                if (!(try appendExprSource(buf, alloc, arg))) return false;
            }
            try buf.append(alloc, ')');
            return true;
        },
        .comptime_expr => |ce| {
            if (ce.expr.* == .block) return false;
            try buf.appendSlice(alloc, "@comptime ");
            if (!(try appendExprSource(buf, alloc, ce.expr))) return false;
            return true;
        },
        else => return false,
    }
}

/// Whether `node` can be printed without parentheses around it.
fn isAtomicExpr(node: *ast.Node) bool {
    return switch (node.*) {
        .primary, .literal, .member, .index, .call, .try_expr, .unwrap_expr, .array_literal, .struct_init, .error_expr => true,
        else => false,
    };
}

/// Whether `@as(target, value)` would be accepted by `checkAsCast`. A cast
/// suggestion is only printed when the suggested code would compile; this
/// mirrors the non-failing part of the cast rules (literal-array coercion is
/// omitted, so those cases simply get no suggestion).
fn asCastAllowed(src: ir.Type, target: ir.Type) bool {
    const su = ir.peelDefined(src);
    const tu = ir.peelDefined(target);
    if (ir.involvesUnknown(su) or ir.involvesUnknown(tu)) return false;
    const src_num = ir.isNumeric(su) or su == .enum_ or su == .enum_lit;
    const dst_num = ir.isNumeric(tu) or tu == .enum_ or tu == .enum_lit;
    if (src_num and dst_num) return true;
    if (ir.typeEquals(su, tu) or ir.isSubtype(su, tu) or ir.isSubtype(tu, su)) return true;
    if (su == .ptr) {
        const pointee = ir.peelDefined(su.ptr.*);
        if (ir.typeEquals(pointee, tu) or ir.isSubtype(pointee, tu) or ir.isSubtype(tu, pointee)) return true;
        if (isStringLike(pointee) and isStringLike(tu)) return true;
    }
    // c_str <-> string
    if ((su == .c_str and isStringLike(tu)) or (isStringLike(su) and tu == .c_str)) return true;
    if (ir.optionalPayload(su)) |s_opt| {
        if (ir.optionalPayload(tu)) |t_opt| {
            if ((s_opt == .c_str and isStringLike(t_opt)) or (isStringLike(s_opt) and t_opt == .c_str)) return true;
        }
    }
    return false;
}

fn isStringLike(t: ir.Type) bool {
    const p = ir.peelDefined(t);
    return p == .array and p.array.elem.* == .u8 and p.array.length == null;
}

pub fn requireAssign(state: *state_mod.CompilerState, got: ir.Type, expected: ir.Type, ctx: []const u8) TypecheckError!void {
    try requireAssignAt(state, got, expected, ctx, .{}, null);
}

pub fn requireAssignFrom(state: *state_mod.CompilerState, got: ir.Type, expected: ir.Type, ctx: []const u8, from: ?*ast.Node) TypecheckError!void {
    const loc = if (from) |n| n.loc() else ast.Location{};
    try requireAssignAt(state, got, expected, ctx, loc, from);
}

fn requireAssignAt(state: *state_mod.CompilerState, got: ir.Type, expected: ir.Type, ctx: []const u8, loc: ast.Location, from: ?*ast.Node) TypecheckError!void {
    if (!state.strict and (ir.involvesUnknown(got) or ir.involvesUnknown(expected))) return;
    if (state.strict and ir.peelDefined(got) == .unknown and ir.peelDefined(expected) != .unknown) {
        const g = try ownDisplay(state, got);
        const e = try ownDisplay(state, expected);
        const file_path = if (loc.path.len > 0) loc.path else state.file;
        const line = if (loc.line > 0) loc.line else 1;
        const col = if (loc.column > 0) loc.column else 1;
        return compiler_errors.compileFailAt(
            state,
            file_path,
            line,
            col,
            "{s}: Cannot assign opaque type '{s}' to '{s}'; explicit cast or narrowing required",
            .{ ctx, g, e },
        );
    }
    // Untyped numeric expressions (`untyped_int`, `untyped_float`, or `int_lit`
    // in a numeric target) materialize recursively to the target width with
    // exact range/precision checking.
    if (ir.isUntypedNumeric(got) or ir.peelDefined(got) == .int_lit) {
        if (ir.peelDefined(got) == .untyped_int and ir.peelDefined(expected) == .untyped_float) {
            return;
        }
        const maybe_target = integerAssignTarget(expected) orelse floatAssignTarget(expected);
        if (maybe_target) |target| {
            if (from) |node| {
                // If expected is a union of literal types (e.g. `0 | 1`), check literal matching first.
                if (matchesValueLiteralToType(node, expected)) return;
                try materializeUntypedExpr(state, node, got, target, loc, ctx);
                return;
            }
            if (ir.peelDefined(got) == .untyped_float and !ir.isFloat(target)) {
                // Untyped float cannot implicitly convert to an integer target.
            } else {
                return;
            }
        }
    }
    if (ir.isSubtype(got, expected)) {
        return;
    }
    // String literals are compile-time NUL-terminated C strings when assigned
    // directly to c_str; runtime strings remain rejected.
    if (from) |node| {
        if (ir.peelDefined(expected) == .c_str and node.* == .literal and node.literal.literal_type == .string) {
            try recordExprType(state, node, expected);
            return;
        }
    }
    // int_lit as the expected type means a mutable variable whose type was inferred
    // from an integer literal without annotation (e.g. `$b = 20`).  Unlike its role
    // as a singleton in `@const` / switch patterns, here it acts as a "flexible
    // integer" and accepts reassignment from any concrete integer width silently.
    if (ir.peelDefined(expected) == .int_lit and ir.isInteger(ir.peelDefined(got))) {
        if (from) |node| try recordExprType(state, node, ir.TInt);
        return;
    }
    // Whole enum value → literal field only when RHS is that static variant.
    if (got == .enum_ and expected == .enum_lit) {
        if (got.enum_ == expected.enum_lit.enm) {
            if (from) |node| {
                const vname = shortVariantName(state.declName(expected.enum_lit.variant));
                if (isEnumVariantValue(state, node, state.declName(expected.enum_lit.enm), vname)) return;
            }
        }
    }
    // Error set value → member lit / union arm when RHS is that static member.
    if (from) |node| {
        if (matchesErrorMemberToType(state, node, got, expected)) return;
    }
    // Value literal types / `@type` wrapping them (incl. unions of literals): matching literal RHS.
    if (from) |node| {
        if (matchesValueLiteralToType(node, expected)) return;
    }
    // Integer literals may coerce into any integer width that fits,
    // including optional integer targets (`?usize`, `?i32`, …).
    if (integerAssignTarget(expected)) |target| {
        if (got == .i64 or ir.peelDefined(got) == .int_lit) {
            if (from) |node| {
                if (intLiteralFits(node, ir.widthOf(target).?)) {
                    try recordExprType(state, node, target);
                    return;
                } else if (isIntegerLiteral(node)) {
                    const exp_name = try ownDisplay(state, expected);
                    const file_path = if (loc.path.len > 0) loc.path else state.file;
                    const line = if (loc.line > 0) loc.line else 1;
                    const col = if (loc.column > 0) loc.column else 1;
                    return compiler_errors.compileFailAt(
                        state,
                        file_path,
                        line,
                        col,
                        "Literal {s} overflows target type '{s}'",
                        .{ node.literal.value, exp_name },
                    );
                }
            }
        }
    }
    // Float literals are f64; may coerce into f32 (and `?f32`).
    if (floatAssignTarget(expected)) |target| {
        if (target == .f32 and got == .f64) {
            if (from) |node| {
                if (isFloatLiteral(node)) {
                    try recordExprType(state, node, target);
                    return;
                }
            }
        }
    }
    // String literals infer as []byte unless const, but may coerce into fixed [N]byte when length matches.
    if (from) |node| {
        if (node.* == .literal and node.literal.literal_type == .string) {
            const exp = ir.peelDefined(expected);
            if (exp == .array and exp.array.elem.* == .u8) {
                if (exp.array.length == null or exp.array.length.? == node.literal.value.len) {
                    try recordExprType(state, node, expected);
                    return;
                }
            }
        }
    }
    // Empty array literal `[]` contextually typed by expected array type
    if (from) |node| {
        if (node.* == .array_literal and node.array_literal.elements.len == 0) {
            const exp = ir.peelDefined(expected);
            if (exp == .array) {
                if (exp.array.length == null or exp.array.length.? == 0) {
                    try recordExprType(state, node, expected);
                    return;
                }
            }
        }
    }
    if (got == .array and expected == .array) {
        const ga = got.array;
        const ea = expected.array;
        const length_matches = ea.length == null or (ga.length != null and ea.length.? == ga.length.?);
        if (length_matches) {
            if (from) |node| {
                const maybe_cval = state.comptime_node_values.get(node) orelse
                    (if (node.* == .comptime_expr) state.comptime_node_values.get(node.comptime_expr.expr) else null);
                if (maybe_cval) |cval| {
                    if (cval == .array) {
                        if (ir.widthOf(ir.peelDefined(ea.elem.*))) |ew| {
                            var all_fit = true;
                            for (cval.array.elements.items) |item| {
                                if (item != .i64 or !widths.i64Fits(ew, item.i64)) {
                                    all_fit = false;
                                    break;
                                }
                            }
                            if (all_fit) {
                                try recordExprType(state, node, expected);
                                return;
                            }
                        }
                    }
                }
            }
            if (from.?.* == .array_literal and ir.isUntypedNumeric(ga.elem.*) and ir.widthOf(ir.peelDefined(ea.elem.*)) != null) {
                for (from.?.array_literal.elements) |el| {
                    const el_ty = state.type_ir_of_results.get(el) orelse ga.elem.*;
                    if (ir.isUntypedNumeric(el_ty) or el_ty == .i64 or el_ty == .f64) {
                        try materializeUntypedExpr(state, el, ga.elem.*, ea.elem.*, el.loc(), ctx);
                    }
                }
                try recordExprTypeForced(state, from.?, expected);
                return;
            }
        }
    }
    // Implicit numeric coercion: accept widening and narrowing within the
    // same signedness family, emitting a warning in both cases.
    // • Widening (i32→i64, u8→u32, f32→f64, int→float): lossless; soft warn.
    // • Narrowing (i64→i32, f64→f32, etc.): potentially lossy; stronger warn.
    // Cross-signedness (i32↔u32) and unrelated types remain hard errors.
    {
        const got_w = ir.widthOf(ir.peelDefined(got));
        const exp_w = ir.widthOf(ir.peelDefined(expected));
        if (got_w != null and exp_w != null) {
            const file_path = if (loc.path.len > 0) loc.path else state.file;
            const line = if (loc.line > 0) loc.line else 1;
            const col = if (loc.column > 0) loc.column else 1;
            const g = try ownDisplay(state, got);
            const e = try ownDisplay(state, expected);
            // An exact constant that fits the target needs no cast, whatever
            // the signedness: `$n: u32 = 4294967295;`, `$i: i8 = -128;`. The
            // initializer stays typed at its folded width so the emitter still
            // inserts the narrowing cast.
            if (from) |node| {
                if (constIntFitsExpr(node, exp_w.?)) return;
            }
            if (widths.isWidening(got_w.?, exp_w.?)) {
                if (from) |node| try recordExprType(state, node, expected);
                return;
            }
            if (widths.isNarrowing(got_w.?, exp_w.?)) {
                if (state.strict) {
                    return compiler_errors.compileFailAt(
                        state,
                        file_path,

                        line,
                        col,
                        "{s}: implicit narrowing from '{s}' to '{s}' rejected in strict mode (use @as to convert)",
                        .{ ctx, g, e },
                    );
                }
                compiler_errors.compileWarnAt(
                    state,
                    file_path,
                    line,
                    col,
                    "{s}: implicit narrowing from '{s}' to '{s}' — possible data loss (use @as to silence)",
                    .{ ctx, g, e },
                );
                if (from) |node| try recordExprType(state, node, expected);
                return;
            }
            // Cross-signedness integers (`i64` index arithmetic into a `u8`
            // slot, `u32` into `i32`): accepted, but the emitter inserts a
            // checked cast — an out-of-range value traps at runtime rather
            // than being silently reinterpreted. Nominal `@type`s, bools and
            // untyped literals keep their strict rules.
            if (isPlainInt(got) and isPlainInt(expected)) {
                compiler_errors.compileWarnAt(
                    state,
                    file_path,
                    line,
                    col,
                    "{s}: implicit conversion from '{s}' to '{s}' — checked at runtime (use @as to silence)",
                    .{ ctx, g, e },
                );
                if (from) |node| try recordExprType(state, node, expected);
                return;
            }
        }
    }
    const g = try ownDisplay(state, got);
    const e = try ownDisplay(state, expected);
    // Only suggest a cast when the value can be printed back as source and
    // the cast would actually be accepted; `@as(T, <type>)` is not valid code,
    // and a rejected cast is not a useful suggestion.
    const suggestion = if (from) |n| (try suggestionExpr(state, n)) else null;
    const cast_suggestion = blk: {
        const value = suggestion orelse break :blk null;
        break :blk if (asCastAllowed(got, expected)) value else null;
    };
    if (loc.line > 0 or loc.path.len > 0) {
        const file_path = if (loc.path.len > 0) loc.path else state.file;
        const line = if (loc.line > 0) loc.line else 1;
        const col = if (loc.column > 0) loc.column else 1;
        if (cast_suggestion) |value| {
            return compiler_errors.compileFailAt(
                state,
                file_path,
                line,
                col,
                "{s}: type '{s}' is not assignable to '{s}'; did you mean '@as({s}, {s})'?",
                .{ ctx, g, e, e, value },
            );
        }
        return compiler_errors.compileFailAt(
            state,
            file_path,
            line,
            col,
            "{s}: type '{s}' is not assignable to '{s}'",
            .{ ctx, g, e },
        );
    }
    if (cast_suggestion) |value| {
        return compiler_errors.compileFailFmt(state, "{s}: type '{s}' is not assignable to '{s}'; did you mean '@as({s}, {s})'?", .{ ctx, g, e, e, value });
    }
    return compiler_errors.compileFailFmt(state, "{s}: type '{s}' is not assignable to '{s}'", .{ ctx, g, e });
}

fn matchesValueLiteralToType(node: *ast.Node, expected: ir.Type) bool {
    const exp = ir.peelDefined(expected);
    if (exp == .union_) {
        for (exp.union_) |arm| {
            if (matchesValueLiteralToType(node, arm)) return true;
        }
        return false;
    }
    return matchesValueLiteral(node, exp);
}

fn matchesValueLiteral(node: *ast.Node, expected: ir.Type) bool {
    if (node.* != .literal) return false;
    const lit = node.literal;
    return switch (expected) {
        .str_lit => lit.literal_type == .string and std.mem.eql(u8, lit.value, expected.str_lit),
        .bool_lit => lit.literal_type == .boolean and std.mem.eql(u8, lit.value, if (expected.bool_lit) "true" else "false"),
        .int_lit => blk: {
            const n: i64 = switch (lit.literal_type) {
                .number => parseNumWithUnderscores(i64, lit.value, 10) orelse break :blk false,
                .hex => parseNumWithUnderscores(i64, lit.value[2..], 16) orelse break :blk false,
                .octal => parseNumWithUnderscores(i64, lit.value[2..], 8) orelse break :blk false,
                .binary => parseNumWithUnderscores(i64, lit.value[2..], 2) orelse break :blk false,
                else => break :blk false,
            };
            break :blk n == expected.int_lit;
        },
        else => false,
    };
}

fn parseNumWithUnderscores(comptime T: type, raw: []const u8, radix: u8) ?T {
    var buf: [128]u8 = undefined;
    var len: usize = 0;
    for (raw) |c| {
        if (c == '_') continue;
        if (len >= buf.len) return null;
        buf[len] = c;
        len += 1;
    }
    return std.fmt.parseInt(T, buf[0..len], radix) catch null;
}

fn isIntegerLiteral(node: *ast.Node) bool {
    if (node.* != .literal) return false;
    return switch (node.literal.literal_type) {
        .number => std.mem.indexOfScalar(u8, node.literal.value, '.') == null and
            std.mem.indexOfScalar(u8, node.literal.value, 'e') == null and
            std.mem.indexOfScalar(u8, node.literal.value, 'E') == null,
        .hex, .octal, .binary => true,
        else => false,
    };
}

fn intLiteralFits(node: *ast.Node, width: widths.Width) bool {
    if (node.* != .literal) return false;
    const lit = node.literal;
    const text = switch (lit.literal_type) {
        .number => blk: {
            if (std.mem.indexOfAny(u8, lit.value, ".eE") != null) return false;
            break :blk lit.value;
        },
        .hex => lit.value[2..],
        .octal => lit.value[2..],
        .binary => lit.value[2..],
        else => return false,
    };
    const base: u8 = switch (lit.literal_type) {
        .hex => 16,
        .octal => 8,
        .binary => 2,
        else => 10,
    };
    if (parseNumWithUnderscores(i64, text, base)) |n| return widths.i64Fits(width, n);
    // Values above `maxInt(i64)` (e.g. `u64` maxima) still fit unsigned targets.
    const u = parseNumWithUnderscores(u64, text, base) orelse return false;
    return switch (width.concrete()) {
        .u8 => u <= std.math.maxInt(u8),
        .u16 => u <= std.math.maxInt(u16),
        .u32 => u <= std.math.maxInt(u32),
        .u64 => true,
        else => false,
    };
}

/// A concrete integer type (`i64`, `u8`, `usize`, …). Excludes `u1` (bools),
/// untyped literals and nominal `@type` wrappers, whose conversions stay
/// strict.
fn isPlainInt(t: ir.Type) bool {
    return switch (t) {
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .isize, .usize => true,
        else => false,
    };
}

/// Fold an integer expression made only of literals (`-5`, `2 + 3`, `0xFF`)
/// so an exact constant can narrow to a smaller width without a cast.
fn constIntFitsExpr(node: *ast.Node, width: widths.Width) bool {
    // `@if (cond) { break 1; } @else { break 0; }` is constant when every
    // branch produces a constant that fits, even though the selected value is
    // only known at runtime.
    if (node.* == .if_expr) {
        const ife = node.if_expr;
        if (!branchIntFits(ife.body, width)) return false;
        const else_body = ife.else_body orelse return false;
        return branchIntFits(else_body, width);
    }
    const n = foldIntLiteralExpr(node) orelse return false;
    return widths.i64Fits(width, n);
}

fn branchIntFits(node: *ast.Node, width: widths.Width) bool {
    return switch (node.*) {
        .block => |blk| blk.statements.len == 1 and blk.statements[0].* == .break_expr and
            if (blk.statements[0].break_expr.value) |v| constIntFitsExpr(v, width) else false,
        else => constIntFitsExpr(node, width),
    };
}

fn foldIntLiteralExpr(node: *ast.Node) ?i64 {
    switch (node.*) {
        .literal => |lit| {
            return switch (lit.literal_type) {
                .number => blk: {
                    if (std.mem.indexOfAny(u8, lit.value, ".eE") != null) break :blk null;
                    break :blk parseNumWithUnderscores(i64, lit.value, 10);
                },
                .hex => parseNumWithUnderscores(i64, lit.value[2..], 16),
                .octal => parseNumWithUnderscores(i64, lit.value[2..], 8),
                .binary => parseNumWithUnderscores(i64, lit.value[2..], 2),
                else => null,
            };
        },
        .unary => |u| {
            const v = foldIntLiteralExpr(u.arg) orelse return null;
            if (std.mem.eql(u8, u.operator, "-")) {
                if (v == std.math.minInt(i64)) return null;
                return -v;
            }
            if (std.mem.eql(u8, u.operator, "+")) return v;
            if (std.mem.eql(u8, u.operator, "~")) return ~v;
            return null;
        },
        .binary => |b| {
            const lhs = foldIntLiteralExpr(b.left) orelse return null;
            const rhs = foldIntLiteralExpr(b.right) orelse return null;
            const op = b.operator;
            if (std.mem.eql(u8, op, "+")) {
                const r = @addWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "-")) {
                const r = @subWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "*")) {
                const r = @mulWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%")) {
                if (rhs == 0) return null;
                if (lhs == std.math.minInt(i64) and rhs == -1) return null;
                return if (op[0] == '/') @divTrunc(lhs, rhs) else @rem(lhs, rhs);
            }
            return null;
        },
        else => return null,
    }
}

fn parseFloatWithUnderscores(raw: []const u8) ?f64 {
    var buf: [128]u8 = undefined;
    var len: usize = 0;
    for (raw) |c| {
        if (c == '_') continue;
        if (len >= buf.len) return null;
        buf[len] = c;
        len += 1;
    }
    return std.fmt.parseFloat(f64, buf[0..len]) catch null;
}

fn evalUntypedInt(state: *state_mod.CompilerState, node: *ast.Node) ?i128 {
    switch (node.*) {
        .literal => |lit| return switch (lit.literal_type) {
            .number => blk: {
                if (std.mem.indexOfAny(u8, lit.value, ".eE") != null) break :blk null;
                break :blk parseNumWithUnderscores(i128, lit.value, 10);
            },
            .hex => parseNumWithUnderscores(i128, lit.value[2..], 16),
            .octal => parseNumWithUnderscores(i128, lit.value[2..], 8),
            .binary => parseNumWithUnderscores(i128, lit.value[2..], 2),
            else => null,
        },
        .primary => |p| {
            if (p.kind == .identifier or p.kind == .register) {
                if (state.const_values.get(p.name)) |cv| {
                    return switch (cv) {
                        .i64 => |n| n,
                        .bool => |b| if (b) 1 else 0,
                        else => null,
                    };
                }
            }
            return null;
        },
        .unary => |u| {
            const v = evalUntypedInt(state, u.arg) orelse return null;
            if (std.mem.eql(u8, u.operator, "-")) {
                if (v == std.math.minInt(i128)) return null;
                return -v;
            }
            if (std.mem.eql(u8, u.operator, "+")) return v;
            if (std.mem.eql(u8, u.operator, "~")) return ~v;
            return null;
        },
        .binary => |b| {
            const lhs = evalUntypedInt(state, b.left) orelse return null;
            const rhs = evalUntypedInt(state, b.right) orelse return null;
            const op = b.operator;
            if (std.mem.eql(u8, op, "+")) {
                const r = @addWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "-")) {
                const r = @subWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "*")) {
                const r = @mulWithOverflow(lhs, rhs);
                return if (r[1] != 0) null else r[0];
            }
            if (std.mem.eql(u8, op, "%")) {
                if (rhs == 0) return null;
                if (lhs == std.math.minInt(i128) and rhs == -1) return null;
                return @rem(lhs, rhs);
            }
            if (std.mem.eql(u8, op, "&")) return lhs & rhs;
            if (std.mem.eql(u8, op, "|")) return lhs | rhs;
            if (std.mem.eql(u8, op, "~")) return lhs ^ rhs;
            if (std.mem.eql(u8, op, "<<")) {
                if (rhs < 0 or rhs >= 128) return null;
                return lhs << @intCast(rhs);
            }
            if (std.mem.eql(u8, op, ">>")) {
                if (rhs < 0 or rhs >= 128) return null;
                return lhs >> @intCast(rhs);
            }
            if (std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**")) {
                if (rhs < 0) return null;
                return std.math.powi(i128, lhs, rhs) catch null;
            }
            return null;
        },
        .comptime_expr => |ce| return evalUntypedInt(state, ce.expr),
        else => return null,
    }
}

fn evalUntypedFloat(state: *state_mod.CompilerState, node: *ast.Node) ?f64 {
    switch (node.*) {
        .literal => |lit| return switch (lit.literal_type) {
            .number => parseFloatWithUnderscores(lit.value),
            .hex, .octal, .binary => if (evalUntypedInt(state, node)) |n| @floatFromInt(n) else null,
            else => null,
        },
        .primary => |p| {
            if (p.kind == .identifier or p.kind == .register) {
                if (state.const_values.get(p.name)) |cv| {
                    return switch (cv) {
                        .f64 => |f| f,
                        .i64 => |n| @floatFromInt(n),
                        else => null,
                    };
                }
            }
            return null;
        },
        .unary => |u| {
            const v = evalUntypedFloat(state, u.arg) orelse return null;
            if (std.mem.eql(u8, u.operator, "-")) return -v;
            if (std.mem.eql(u8, u.operator, "+")) return v;
            return null;
        },
        .binary => |b| {
            const lhs = evalUntypedFloat(state, b.left) orelse return null;
            const rhs = evalUntypedFloat(state, b.right) orelse return null;
            const op = b.operator;
            if (std.mem.eql(u8, op, "+")) return lhs + rhs;
            if (std.mem.eql(u8, op, "-")) return lhs - rhs;
            if (std.mem.eql(u8, op, "*")) return lhs * rhs;
            if (std.mem.eql(u8, op, "/")) return if (rhs == 0.0) null else lhs / rhs;
            if (std.mem.eql(u8, op, "%")) return if (rhs == 0.0) null else @rem(lhs, rhs);
            if (std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**")) return std.math.pow(f64, lhs, rhs);
            return null;
        },
        .comptime_expr => |ce| return evalUntypedFloat(state, ce.expr),
        else => return null,
    }
}

fn intFitsFloatExact(val: i128, w: widths.Width) bool {
    const cw = w.concrete();
    if (cw == .f32) {
        const f: f32 = @floatFromInt(val);
        if (!std.math.isFinite(f)) return false;
        const max_i128_f: f32 = @floatFromInt(std.math.maxInt(i128));
        const min_i128_f: f32 = @floatFromInt(std.math.minInt(i128));
        if (f >= max_i128_f or f < min_i128_f) return false;
        return @as(i128, @intFromFloat(f)) == val;
    }
    const f: f64 = @floatFromInt(val);
    if (!std.math.isFinite(f)) return false;
    const max_i128_f: f64 = @floatFromInt(std.math.maxInt(i128));
    const min_i128_f: f64 = @floatFromInt(std.math.minInt(i128));
    if (f >= max_i128_f or f < min_i128_f) return false;
    return @as(i128, @intFromFloat(f)) == val;
}

fn floatLiteralHasExcessPrecisionForF32(node: *ast.Node) bool {
    switch (node.*) {
        .literal => |lit| {
            if (lit.literal_type != .number) return false;
            var sig_digits: usize = 0;
            var seen_nonzero = false;
            for (lit.value) |c| {
                if (c == 'e' or c == 'E') break;
                if (c == '.' or c == '_') continue;
                if (c >= '0' and c <= '9') {
                    if (c != '0' or seen_nonzero) {
                        seen_nonzero = true;
                        sig_digits += 1;
                    }
                }
            }
            return sig_digits > 7;
        },
        .unary => |u| return floatLiteralHasExcessPrecisionForF32(u.arg),
        .comptime_expr => |ce| return floatLiteralHasExcessPrecisionForF32(ce.expr),
        else => return false,
    }
}

fn floatLosesF32Precision(node: *ast.Node, val: f64) bool {
    if (!std.math.isFinite(val)) return false;
    const f32_val: f32 = @floatCast(val);
    if (!std.math.isFinite(f32_val)) return true; // overflows f32 to inf
    if (val != 0.0 and f32_val == 0.0) return true; // underflows f32 to 0
    if (@trunc(val) == val and @abs(val) > 16_777_216.0 and @as(f64, f32_val) != val) return true;
    return floatLiteralHasExcessPrecisionForF32(node);
}

fn recordUntypedTree(state: *state_mod.CompilerState, node: *ast.Node, target: ir.Type) TypecheckError!void {
    try recordExprTypeForced(state, node, target);
    switch (node.*) {
        .unary => |u| {
            if (state.type_ir_of_results.get(u.arg)) |arg_t| {
                if (ir.isUntypedNumeric(arg_t) or arg_t == .i64 or arg_t == .f64) {
                    try recordUntypedTree(state, u.arg, target);
                }
            } else {
                try recordUntypedTree(state, u.arg, target);
            }
        },
        .binary => |b| {
            const op = b.operator;
            if (std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>")) {
                try recordUntypedTree(state, b.left, target);
                if (b.right.* == .literal or b.right.* == .unary or b.right.* == .binary) {
                    const rt = state.type_ir_of_results.get(b.right) orelse ir.TInt;
                    if (ir.isUntypedNumeric(rt) or isUntypedAstSubtree(state, b.right)) {
                        try recordUntypedTree(state, b.right, ir.TInt);
                    }
                }
                return;
            }
            if (isUntypedAstSubtree(state, b.left)) {
                try recordUntypedTree(state, b.left, target);
            }
            if (isUntypedAstSubtree(state, b.right)) {
                try recordUntypedTree(state, b.right, target);
            }
        },
        .comptime_expr => |ce| try recordUntypedTree(state, ce.expr, target),
        .if_expr => |ife| {
            try recordUntypedBranch(state, ife.body, target);
            if (ife.else_body) |eb| try recordUntypedBranch(state, eb, target);
        },
        .block => |blk| {
            if (blk.statements.len > 0) {
                const last = blk.statements[blk.statements.len - 1];
                if (last.* == .break_expr and last.break_expr.value != null) {
                    try recordUntypedTree(state, last.break_expr.value.?, target);
                }
            }
        },
        else => {},
    }
}

fn recordUntypedBranch(state: *state_mod.CompilerState, node: *ast.Node, target: ir.Type) TypecheckError!void {
    switch (node.*) {
        .block => |blk| {
            try recordExprTypeForced(state, node, target);
            if (blk.statements.len > 0) {
                const last = blk.statements[blk.statements.len - 1];
                if (last.* == .break_expr and last.break_expr.value != null) {
                    try recordUntypedTree(state, last.break_expr.value.?, target);
                }
            }
        },
        else => try recordUntypedTree(state, node, target),
    }
}

fn isUntypedAstSubtree(state: *state_mod.CompilerState, node: *ast.Node) bool {
    return switch (node.*) {
        .literal => |lit| switch (lit.literal_type) {
            .number, .hex, .octal, .binary => true,
            else => false,
        },
        .primary => |p| (p.kind == .identifier or p.kind == .register) and state.const_values.contains(p.name) and blk: {
            const t = state.type_ir_of_results.get(node) orelse break :blk false;
            break :blk ir.isUntypedNumeric(t) or t == .i64 or t == .f64;
        },
        .unary => |u| (std.mem.eql(u8, u.operator, "-") or std.mem.eql(u8, u.operator, "+") or std.mem.eql(u8, u.operator, "~")) and isUntypedAstSubtree(state, u.arg),
        .binary => |b| isUntypedAstSubtree(state, b.left) and isUntypedAstSubtree(state, b.right),
        .comptime_expr => |ce| isUntypedAstSubtree(state, ce.expr),
        else => false,
    };
}

fn materializeUntypedExpr(
    state: *state_mod.CompilerState,
    node: *ast.Node,
    got: ir.Type,
    target: ir.Type,
    loc: ast.Location,
    ctx: []const u8,
) TypecheckError!void {
    const peeled_got = ir.peelDefined(got);
    const peeled_target = ir.peelDefined(target);
    const target_w = ir.widthOf(peeled_target) orelse return;
    const file_path = if (loc.path.len > 0) loc.path else state.file;
    const line = if (loc.line > 0) loc.line else 1;
    const col = if (loc.column > 0) loc.column else 1;
    const target_name = try ownDisplay(state, target);

    if (peeled_got == .untyped_float) {
        if (!target_w.isFloat()) {
            return compiler_errors.compileFailAt(
                state,
                file_path,
                line,
                col,
                "{s}: cannot implicitly convert untyped float to integer type '{s}' (use @as({s}, ...))",
                .{ ctx, target_name, target_name },
            );
        }
        if (target_w.concrete() == .f32) {
            if (evalUntypedFloat(state, node)) |fval| {
                if (floatLosesF32Precision(node, fval)) {
                    compiler_errors.compileWarnAt(
                        state,
                        file_path,
                        line,
                        col,
                        "{s}: float constant loses precision when converted to '{s}' (use @as({s}, ...) or type as f64 to silence)",
                        .{ ctx, target_name, target_name },
                    );
                }
            }
        }
        try recordUntypedTree(state, node, target);
        return;
    }

    // untyped_int or int_lit
    if (target_w.isFloat()) {
        if (evalUntypedInt(state, node)) |ival| {
            if (!intFitsFloatExact(ival, target_w)) {
                compiler_errors.compileWarnAt(
                    state,
                    file_path,
                    line,
                    col,
                    "{s}: integer constant {d} loses precision when converted to '{s}' (use @as({s}, {d}) or a float literal to silence)",
                    .{ ctx, ival, target_name, target_name, ival },
                );
            }
        }
        try recordUntypedTree(state, node, target);
        return;
    }

    // untyped_int -> integer target
    if (evalUntypedInt(state, node)) |ival| {
        if (!widths.i128Fits(target_w, ival)) {
            return compiler_errors.compileFailAt(
                state,
                file_path,
                line,
                col,
                "Constant {d} overflows target type '{s}'",
                .{ ival, target_name },
            );
        }
    } else if (isIntegerLiteral(node) and !intLiteralFits(node, target_w)) {
        return compiler_errors.compileFailAt(
            state,
            file_path,
            line,
            col,
            "Literal {s} overflows target type '{s}'",
            .{ node.literal.value, target_name },
        );
    }
    try recordUntypedTree(state, node, target);
}

/// True when `node` is an integer literal that fits in `u8` (for `@as(string, […])`).
pub fn intLiteralFitsU8(node: *ast.Node) bool {
    return intLiteralFits(node, .u8);
}

/// Integer width to coerce an untyped literal into for `expected`, including `?T` and unions like `T | error`.
fn integerAssignTarget(expected: ir.Type) ?ir.Type {
    const pe = ir.peelDefined(expected);
    if (ir.isInteger(pe)) return pe;
    if (ir.optionalPayload(pe)) |payload| {
        const pp = ir.peelDefined(payload);
        if (ir.isInteger(pp)) return pp;
    }
    if (pe == .union_) {
        for (pe.union_) |arm| {
            if (integerAssignTarget(arm)) |target| return target;
        }
    }
    return null;
}

/// Float width for literal coercion into `expected`, including `?f32` and unions.
fn floatAssignTarget(expected: ir.Type) ?ir.Type {
    const pe = ir.peelDefined(expected);
    if (pe == .f32 or pe == .f64 or pe == .fsize) return pe;
    if (ir.optionalPayload(pe)) |payload| {
        const pp = ir.peelDefined(payload);
        if (pp == .f32 or pp == .f64 or pp == .fsize) return pp;
    }
    if (pe == .union_) {
        for (pe.union_) |arm| {
            if (floatAssignTarget(arm)) |target| return target;
        }
    }
    return null;
}

fn isStringBufferPtr(t: ir.Type) bool {
    const pe = ir.peelDefined(t);
    if (pe != .ptr) return false;
    return ir.isByteSlice(pe.ptr.*);
}

fn isFloatLiteral(node: *ast.Node) bool {
    if (node.* != .literal) return false;
    const lit = node.literal;
    if (lit.literal_type != .number) return false;
    return std.mem.indexOfScalar(u8, lit.value, '.') != null or
        std.mem.indexOfScalar(u8, lit.value, 'e') != null or
        std.mem.indexOfScalar(u8, lit.value, 'E') != null;
}

fn isEnumVariantValue(state: *state_mod.CompilerState, node: *ast.Node, enum_name: []const u8, variant: []const u8) bool {
    if (node.* != .member) return false;
    const mem = node.member;
    if (mem.property.* != .primary) return false;
    if (!std.mem.eql(u8, mem.property.primary.name, variant)) return false;
    const ename = from_ast.resolveEnumName(state, mem.object) orelse return false;
    return std.mem.eql(u8, ename, enum_name);
}

fn isErrorMemberValue(state: *state_mod.CompilerState, node: *ast.Node, set_name: []const u8, variant: []const u8) bool {
    if (node.* != .member) return false;
    const mem = node.member;
    if (mem.property.* != .primary) return false;
    if (!std.mem.eql(u8, mem.property.primary.name, variant)) return false;
    const esname = from_ast.resolveErrorSetName(state, mem.object) orelse return false;
    return std.mem.eql(u8, esname, set_name);
}

fn matchesErrorMemberToType(state: *state_mod.CompilerState, node: *ast.Node, got: ir.Type, expected: ir.Type) bool {
    if (got != .error_set) return false;
    const exp = ir.peelDefined(expected);
    if (exp == .error_lit) {
        if (got.error_set != exp.error_lit.set) return false;
        return isErrorMemberValue(state, node, state.declName(exp.error_lit.set), shortVariantName(state.declName(exp.error_lit.variant)));
    }
    if (exp == .union_) {
        for (exp.union_) |arm| {
            if (matchesErrorMemberToType(state, node, got, arm)) return true;
        }
    }
    return false;
}

fn isNumericType(t: ir.Type) bool {
    return ir.isNumeric(t);
}

/// Same-width numeric ops only (no implicit int↔float or f32↔f64).
/// Singleton int/bool literals widen to i64/u1 for operators.
fn requireNumericPair(state: *state_mod.CompilerState, l: ir.Type, r: ir.Type, ctx: []const u8, loc: ast.Location) TypecheckError!ir.Type {
    _ = loc;
    const lw = numericOpType(l);
    const rw = numericOpType(r);
    if (!isNumericType(lw) or !isNumericType(rw)) {
        const dl = try ownDisplay(state, l);
        const dr = try ownDisplay(state, r);
        return compiler_errors.compileFailFmt(state, "{s}: expected matching numeric types, got '{s}' and '{s}'", .{ ctx, dl, dr });
    }
    if (!ir.typeEquals(lw, rw)) {
        const lw_w = ir.widthOf(lw);
        const rw_w = ir.widthOf(rw);
        if (lw_w != null and rw_w != null) {
            const wider: ?ir.Type = if (widths.isWidening(lw_w.?, rw_w.?))
                rw
            else if (widths.isWidening(rw_w.?, lw_w.?))
                lw
            else
                null;
            if (wider) |result_type| {
                return result_type;
            }
        }
        const dl = try ownDisplay(state, l);
        const dr = try ownDisplay(state, r);
        return compiler_errors.compileFailFmt(state, "{s}: mixed '{s}' and '{s}' (use @as)", .{ ctx, dl, dr });
    }
    return lw;
}

fn numericOpType(t: ir.Type) ir.Type {
    return switch (ir.peelDefined(t)) {
        .int_lit => ir.TInt,
        .bool_lit => ir.TBool,
        else => |p| p,
    };
}

fn isPureLiteralExpr(node: *ast.Node) bool {
    return switch (node.*) {
        .literal => true,
        .array_literal => |a| blk: {
            for (a.elements) |el| {
                if (!isPureLiteralExpr(el)) break :blk false;
            }
            break :blk true;
        },
        .unary => |u| std.mem.eql(u8, u.operator, "const") and isPureLiteralExpr(u.arg),
        .struct_init => |init| blk: {
            for (init.fields) |f| {
                if (!isPureLiteralExpr(f.value)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn inferLiteral(ta: ir.TypeAlloc, lit: ast.Literal, prefer_literals: bool) !ir.Type {
    _ = ta;
    return switch (lit.literal_type) {
        .string => blk: {
            if (prefer_literals) break :blk .{ .str_lit = lit.value };
            break :blk ir.TString;
        },
        .boolean => blk: {
            if (prefer_literals) break :blk .{ .bool_lit = std.mem.eql(u8, lit.value, "true") };
            break :blk ir.TBool;
        },
        .null => ir.TNull,
        .number => blk: {
            if (std.mem.indexOfScalar(u8, lit.value, '.') != null or
                std.mem.indexOfScalar(u8, lit.value, 'e') != null or
                std.mem.indexOfScalar(u8, lit.value, 'E') != null)
            {
                break :blk ir.TUntypedFloat;
            }
            if (prefer_literals) {
                if (std.fmt.parseInt(i64, lit.value, 10)) |n| break :blk .{ .int_lit = n } else |_| {}
            }
            break :blk ir.TUntypedInt;
        },
        .hex, .octal, .binary => blk: {
            if (prefer_literals) {
                const maybe_n: ?i64 = switch (lit.literal_type) {
                    .hex => std.fmt.parseInt(i64, lit.value[2..], 16) catch null,
                    .octal => std.fmt.parseInt(i64, lit.value[2..], 8) catch null,
                    .binary => std.fmt.parseInt(i64, lit.value[2..], 2) catch null,
                    else => unreachable,
                };
                if (maybe_n) |n| break :blk .{ .int_lit = n };
            }
            break :blk ir.TUntypedInt;
        },
    };
}

fn fieldTypeFromStruct(state: *state_mod.CompilerState, ta: ir.TypeAlloc, struct_name: []const u8, field: []const u8) !ir.Type {
    _ = ta;
    const def = from_ast.lookupStruct(state, struct_name) orelse return ir.TUnknown;
    return def.field_irs.get(field) orelse ir.TUnknown;
}

fn preferredGlobalIr(state: *state_mod.CompilerState, key: []const u8) ?ir.Type {
    const t = state.global_type_irs.get(key) orelse return null;
    if (t == .unknown) return null;
    return t;
}

fn lookupModuleDeclExact(state: *state_mod.CompilerState, ta: ir.TypeAlloc, mod_path: []const u8, member: []const u8) !?ir.Type {
    var sbuf: [512]u8 = undefined;
    const sub_key = std.fmt.bufPrint(&sbuf, "${s}::{s}", .{ mod_path, member }) catch return null;
    if (preferredGlobalIr(state, sub_key)) |t| return t;
    var bbuf: [512]u8 = undefined;
    const bare_sub_key = std.fmt.bufPrint(&bbuf, "${s}", .{member}) catch "";
    if (bare_sub_key.len > 0) {
        if (preferredGlobalIr(state, bare_sub_key)) |t| return t;
    }

    var qbuf: [512]u8 = undefined;
    const q = std.fmt.bufPrint(&qbuf, "{s}::{s}", .{ mod_path, member }) catch return null;
    if (state.externDefByName(q)) |ext| {
        return switch (ext.kind) {
            .data => try externCTypeToIr(ta, ext.data_type.?),
            .func => compiler_errors.compileFailFmt(state, "extern function '{s}' can only be called directly", .{ir.cleanTypeName(q)}),
        };
    }
    if (preferredGlobalIr(state, q)) |t| return t;
    if (state.exports.contains(q) or state.global_vars.contains(q) or state.global_consts.contains(q)) {
        if (try funcTypeOfName(state, ta, q)) |ft| return ft;
        if (state.hasStructExact(q) or state.hasEnumExact(q) or state.hasErrorSetExact(q) or state.hasTypedefExact(q)) return ir.TType;
        return ir.TUnknown;
    }
    if (try funcTypeOfName(state, ta, q)) |ft| return ft;
    if (state.hasStructExact(q) or state.hasEnumExact(q) or state.hasErrorSetExact(q) or state.hasTypedefExact(q)) return ir.TType;
    if (state.native_globals.contains(member)) return ir.TUnknown;
    return null;
}

fn resolveModuleMemberType(state: *state_mod.CompilerState, ta: ir.TypeAlloc, mod_path: []const u8, member: []const u8) !?ir.Type {
    if (try lookupModuleDeclExact(state, ta, mod_path, member)) |t| return t;
    if (std.mem.endsWith(u8, mod_path, ".lls")) {
        const no_ext = mod_path[0 .. mod_path.len - 4];
        if (try lookupModuleDeclExact(state, ta, no_ext, member)) |t| return t;
    } else {
        var mext: [512]u8 = undefined;
        const with_ext = std.fmt.bufPrint(&mext, "{s}.lls", .{mod_path}) catch return null;
        if (try lookupModuleDeclExact(state, ta, with_ext, member)) |t| return t;
    }
    return null;
}

const UnionFieldInfo = struct {
    /// Type of the field when it exists on every arm (a union when arms differ).
    ty: ir.Type,
    /// Set when the field is present on every arm but with *incompatible* types —
    /// the Common Property Rule is violated (Phase 3.2).
    conflict: bool,
};

/// Field type on a struct union. Discriminant `kind` with enum literals → parent enum.
fn fieldTypeFromUnion(state: *state_mod.CompilerState, ta: ir.TypeAlloc, union_t: ir.Type, field: []const u8) !UnionFieldInfo {
    if (union_t != .union_) return .{ .ty = ir.TUnknown, .conflict = false };
    var field_types: std.ArrayList(ir.Type) = .empty;
    defer field_types.deinit(ta.allocator);
    var enum_parent: ?ir.DeclId = null;
    var all_kind_lits = std.mem.eql(u8, field, "kind");

    for (union_t.union_) |arm| {
        const sid = ir.structIdOf(arm) orelse return .{ .ty = ir.TUnknown, .conflict = false };
        const sname = state.declName(sid);
        const def = from_ast.lookupStruct(state, sname) orelse return .{ .ty = ir.TUnknown, .conflict = false };
        if (def.types.get(field) == null) return .{ .ty = ir.TUnknown, .conflict = false };
        const ft = try fieldTypeFromStruct(state, ta, sname, field);
        if (ft == .unknown) return .{ .ty = ir.TUnknown, .conflict = false };
        if (all_kind_lits) {
            if (ft == .enum_lit) {
                if (enum_parent) |ep| {
                    if (ep != ft.enum_lit.enm) all_kind_lits = false;
                } else {
                    enum_parent = ft.enum_lit.enm;
                }
            } else {
                all_kind_lits = false;
            }
        }
        try field_types.append(ta.allocator, ft);
    }
    if (field_types.items.len == 0) return .{ .ty = ir.TUnknown, .conflict = false };
    if (all_kind_lits) {
        if (enum_parent) |ep| return .{ .ty = .{ .enum_ = ep }, .conflict = false };
    }
    // All equal → that type; otherwise the arms disagree (conflict).
    const first = field_types.items[0];
    for (field_types.items[1..]) |ft| {
        if (!ir.typeEquals(first, ft)) {
            return .{ .ty = try ta.unionType(field_types.items), .conflict = true };
        }
    }
    return .{ .ty = first, .conflict = false };
}

const KindNarrow = struct {
    subject: []const u8,
    enum_name: []const u8,
    map: std.StringHashMap([]const u8),
};

fn kindSwitchNarrowing(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *Env,
    condition: *ast.Node,
) TypecheckError!?KindNarrow {
    _ = ta;
    if (condition.* != .member) return null;
    const mem = condition.member;
    if (mem.property.* != .primary or !std.mem.eql(u8, mem.property.primary.name, "kind")) return null;
    if (mem.object.* != .primary) return null;
    const subject = mem.object.primary.name;
    var obj_t = env.lookup(subject) orelse return null;
    if (obj_t == .defined) obj_t = obj_t.defined.underlying.*;
    if (obj_t != .union_) return null;
    const disp = try ownDisplayQualified(state, obj_t);
    const info = (try from_ast.discrimVariantMap(state, state.allocator, disp)) orelse return null;
    return .{ .subject = subject, .enum_name = info.enum_name, .map = info.map };
}

fn resolveSwitchVariant(state: *state_mod.CompilerState, pat: *ast.Node, enum_name: []const u8) ?[]const u8 {
    if (pat.* != .member) return null;
    const mem = &pat.member;
    if (mem.property.* != .primary) return null;
    const ename = from_ast.resolveEnumName(state, mem.object) orelse return null;
    if (!std.mem.eql(u8, ename, enum_name)) return null;
    if (state.enumDefByName(ename)) |ed| {
        if (!ed.variants.contains(mem.property.primary.name)) return null;
    } else return null;
    return mem.property.primary.name;
}

/// Remaining discrim arms after named patterns are covered (for `@else` narrowing).
fn remainingNarrowType(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    n: KindNarrow,
    covered: *const std.StringHashMap(void),
) TypecheckError!?ir.Type {
    var arms: std.ArrayList(ir.Type) = .empty;
    defer arms.deinit(ta.allocator);
    var it = n.map.iterator();
    while (it.next()) |e| {
        if (!covered.contains(e.key_ptr.*)) {
            try arms.append(ta.allocator, .{ .struct_ = try state.structDeclId(e.value_ptr.*) });
        }
    }
    if (arms.items.len == 0) return null;
    if (arms.items.len == 1) return arms.items[0];
    return try ta.unionType(arms.items);
}

fn fnReturnType(state: *state_mod.CompilerState, ta: ir.TypeAlloc, func_name: []const u8) !ir.Type {
    if (state.funcDefByName(func_name)) |def| {
        if (def.return_ir) |t| return t;
        if (def.node.* == .function_decl) {
            if (def.node.function_decl.return_type) |rt_node| {
                return try from_ast.typeFromAst(rt_node, state, ta);
            }
        }
    }
    return ir.TUnknown;
}

fn funcTypeOfName(state: *state_mod.CompilerState, ta: ir.TypeAlloc, func_name: []const u8) !?ir.Type {
    if (!state.hasFuncExact(func_name)) return null;
    var params: std.ArrayList(ir.Type) = .empty;
    defer params.deinit(ta.allocator);
    var rest: ?ir.Type = null;
    var variadic = false;
    if (!try fnParamTypes(state, ta, func_name, &params, &rest, &variadic)) return null;
    const ret = try fnReturnType(state, ta, func_name);
    const def = state.funcDefByName(func_name) orelse return null;
    var param_is_optional: std.ArrayList(bool) = .empty;
    defer param_is_optional.deinit(ta.allocator);
    try param_is_optional.appendSlice(ta.allocator, def.param_is_optional);
    // Mirror closure/annotated func types: a variadic function's type
    // carries its rest parameter as a trailing slice parameter, so call
    // checking through a function value can recover the rest element type
    // (and validate `@task` rest captures).
    if (rest) |r| {
        try params.append(ta.allocator, r);
        try param_is_optional.append(ta.allocator, false);
    }
    return try ta.funcType(params.items, ret, variadic, param_is_optional.items);
}

fn resolveMethodSelfType(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    struct_name: []const u8,
    has_annotation: bool,
    annotated: ir.Type,
) TypecheckError!ir.Type {
    const sid = state.structIdByName(struct_name) orelse try state.structDeclId(struct_name);
    const bare: ir.Type = .{ .struct_ = sid };
    if (!has_annotation) return try ta.ptrType(bare);
    if (annotated == .struct_ and annotated.struct_ == sid) return annotated;
    if (annotated == .ptr and annotated.ptr.* == .struct_ and annotated.ptr.*.struct_ == sid)
        return annotated;
    const d = try ownDisplay(state, annotated);
    return compiler_errors.compileFailFmt(
        state,
        "Method self must be '{s}' or '*{s}', got '{s}'",
        .{ struct_name, struct_name, d },
    );
}

/// Recoverable receiver check: reports and returns `false` instead of aborting
/// so the remaining arguments and calls are still checked.
fn requireMethodReceiver(
    state: *state_mod.CompilerState,
    got: ir.Type,
    expected: ir.Type,
    method_name: []const u8,
    from: ?*ast.Node,
) TypecheckError!bool {
    if (ir.involvesUnknown(got) or ir.involvesUnknown(expected)) return true;
    if (ir.isSubtype(got, expected)) return true;
    // Value receivers auto-& into *T; *T auto-deref into value receivers.
    if (expected == .ptr and got == .struct_) {
        if (expected.ptr.* == .struct_ and got.struct_ == expected.ptr.*.struct_) return true;
    }
    if (got == .ptr and expected == .struct_) {
        if (got.ptr.* == .struct_ and got.ptr.*.struct_ == expected.struct_) return true;
    }
    if (ir.optionalPayload(got)) |payload| {
        return requireMethodReceiver(state, payload, expected, method_name, from);
    }
    const g = try ownDisplay(state, got);
    const e = try ownDisplay(state, expected);
    _ = compiler_errors.compileFailFmt(
        state,
        "Method '{s}' receiver: type '{s}' is not assignable to '{s}'",
        .{ method_name, g, e },
    ) catch {};
    return false;
}

/// Struct denoted by a type expression used as a value (`Point`, `List(i64)`,
/// `mod.PageAllocator`). Used for associated functions: `List(i64).init(a)`.
fn denotedStructName(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    if (state.type_call_ir_results.get(node)) |ty| {
        if (ir.structIdOf(ty)) |sid| return state.declName(sid);
        return null;
    }
    if (node.* == .primary and (node.primary.kind == .identifier or node.primary.kind == .register)) {
        if (state.hasStructExact(node.primary.name)) return node.primary.name;
    }
    if (path.tryResolveStaticPath(state, node) catch null) |p| {
        if (state.hasStructExact(p)) return p;
    }
    return null;
}

/// True when the method's first parameter is the `self` receiver. Controls
/// whether the call-site value is prepended; type vs value call shape is
/// decided by `is_static`, not by this.
fn methodHasSelfParam(state: *state_mod.CompilerState, method_name: []const u8) bool {
    const decl = methodFunctionDecl(state, method_name) orelse return false;
    const plist = switch (decl.params.*) {
        .params => |p| p.params,
        else => return false,
    };
    return plist.len > 0 and std.mem.eql(u8, plist[0].name, "self");
}

fn methodFunctionDecl(state: *state_mod.CompilerState, method_name: []const u8) ?*ast.FunctionDecl {
    if (state.funcDefPtrByName(method_name)) |def| {
        if (def.node.* != .function_decl) return null;
        return &def.node.function_decl;
    }
    if (state.funcTemplateNodeByName(method_name)) |tmpl| {
        if (tmpl.* != .function_decl) return null;
        return &tmpl.function_decl;
    }
    return null;
}

fn methodIsStatic(state: *state_mod.CompilerState, method_name: []const u8) bool {
    const decl = methodFunctionDecl(state, method_name) orelse return false;
    return decl.is_static;
}

fn methodIsPublic(state: *state_mod.CompilerState, method_name: []const u8) bool {
    const decl = methodFunctionDecl(state, method_name) orelse return false;
    // Static methods are always public (`static` implies `pub` at parse time).
    return decl.is_public or decl.is_static;
}

fn checkStructMethodVisibility(
    state: *state_mod.CompilerState,
    def: *const state_mod.StructDef,
    method_name: []const u8,
    prop: []const u8,
    env: *const Env,
) TypecheckError!void {
    if (methodIsPublic(state, method_name) or inDeclaringStruct(def, env)) return;
    return compiler_errors.compileFailFmt(
        state,
        "Method '{s}' is private to struct '{s}'",
        .{ prop, ir.cleanTypeName(def.name) },
    );
}

fn resolveMethodCallee(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    c: *const ast.Call,
) TypecheckError!?struct { name: []const u8, receiver: ?*ast.Node } {
    if (c.callee.* != .member) return null;
    const mem = c.callee.member;
    if (mem.property.* != .primary) return null;
    const prop = mem.property.primary.name;
    const obj_ty = try inferExpr(state, env, ta, mem.object);

    // Static / associated: `List(i64).init(a)` / `Point.origin()` — object is a
    // type. Only `static` methods are eligible.
    if (obj_ty == .type_) {
        const sname = denotedStructName(state, mem.object) orelse return null;
        const sd = from_ast.lookupStruct(state, sname) orelse return null;
        if (sd.offsets.contains(prop)) return null;
        const method_name = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ sd.name, prop });
        try state.owned.append(state.allocator, method_name);
        if (!state.hasFuncExact(method_name) and !state.hasFuncTemplateExact(method_name)) return null;
        if (!methodIsStatic(state, method_name)) {
            return compiler_errors.compileFailFmt(
                state,
                "Method '{s}' needs a value receiver; call it on a {s} value, not the type",
                .{ prop, ir.cleanTypeName(sd.name) },
            );
        }
        if (methodHasSelfParam(state, method_name)) {
            return compiler_errors.compileFailFmt(
                state,
                "Static method '{s}' cannot take a 'self' parameter",
                .{prop},
            );
        }
        try checkStructMethodVisibility(state, &sd, method_name, prop, env);
        return .{ .name = method_name, .receiver = null };
    }

    const sid = ir.structIdOf(obj_ty) orelse return null;
    const sname = state.declName(sid);
    const sd = from_ast.lookupStruct(state, sname) orelse return null;
    if (sd.offsets.contains(prop)) return null; // field, not method
    const method_name = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ sd.name, prop });
    try state.owned.append(state.allocator, method_name);
    if (!state.hasFuncExact(method_name) and !state.hasFuncTemplateExact(method_name)) return null;
    if (methodIsStatic(state, method_name)) {
        return compiler_errors.compileFailFmt(
            state,
            "Static method '{s}' must be called on the type {s}, not a value",
            .{ prop, ir.cleanTypeName(sd.name) },
        );
    }
    try checkStructMethodVisibility(state, &sd, method_name, prop, env);
    // Prepend the value receiver only when the method declares `self`.
    const recv: ?*ast.Node = if (methodHasSelfParam(state, method_name)) mem.object else null;
    return .{ .name = method_name, .receiver = recv };
}

/// A generic struct instance's method is registered as a function but only
/// typechecked once something calls it: this records that first use. An unused
/// method that does not hold for every element type (`Name(u8, 4)::sum`) must
/// not fail instances that never call it.
fn noteInstanceMethodUse(state: *state_mod.CompilerState, name: []const u8) TypecheckError!void {
    const mid = state.funcIdExact(name) orelse return;
    const pending = state.instance_methods.fetchRemove(mid) orelse return;
    try state.instance_fns.put(state.allocator, name, try state.funcDeclId(name));
    try state.pending_instances.append(state.allocator, .{
        .name = name,
        .depth = pending.value.depth,
        .site = pending.value.site,
    });
}

/// True when the method's `self` param is a pointer to the struct:
/// unannotated (defaults to *T) or explicitly `*T`. A by-value `self: T`
/// (or no self at all) cannot mutate the caller's original.
fn methodSelfIsPointerLike(state: *state_mod.CompilerState, method_name: []const u8) bool {
    const def = state.funcDefByName(method_name) orelse return false;
    if (def.node.* != .function_decl) return false;
    const f = &def.node.function_decl;
    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => return false,
    };
    if (plist.len == 0) return false;
    const self_param = plist[0];
    if (!std.mem.eql(u8, self_param.name, "self")) return false;
    // Unannotated self defaults to *T → pointer-like.
    const ann = self_param.type_annotation orelse return true;
    const disp = from_ast.typeAstToDisplay(ann, state) catch return true;
    return disp == null or (disp.?.len > 0 and disp.?[0] == '*');
}

fn fnParamTypes(state: *state_mod.CompilerState, ta: ir.TypeAlloc, func_name: []const u8, out_params: *std.ArrayList(ir.Type), out_rest: *?ir.Type, out_variadic: *bool) !bool {
    const def = state.funcDefPtrByName(func_name) orelse return false;
    if (def.node.* != .function_decl) return false;
    if (def.param_irs) |pirs| {
        for (pirs) |pt| try out_params.append(ta.allocator, pt);
        out_rest.* = def.rest_ir;
        out_variadic.* = def.is_variadic;
        return true;
    }
    const f = &def.node.function_decl;
    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => return false,
    };
    const is_variadic = switch (f.params.*) {
        .params => |p| p.is_variadic,
        else => false,
    };
    out_variadic.* = is_variadic;
    out_rest.* = null;
    // The owner is everything before the *last* `::`: `Type::method` for a
    // plain method, `module::Type::method` for a module one, and
    // `Type(T)::method` for a generic instance.
    const method_struct: ?[]const u8 = blk: {
        if (std.mem.lastIndexOf(u8, f.name, "::")) |idx| {
            const sname = f.name[0..idx];
            if (state.hasStructExact(sname)) break :blk sname;
        }
        break :blk null;
    };
    var param_is_optional: std.ArrayList(bool) = .empty;
    defer param_is_optional.deinit(ta.allocator);
    for (plist, 0..) |pnode, i| {
        var t: ir.Type = ir.TUnknown;
        if (pnode.type_annotation) |ann| {
            noteDiag(state, ann);
            t = try from_ast.typeFromAst(ann, state, ta);
        } else if (state.strict) {
            const is_method_self = (method_struct != null and i == 0 and std.mem.eql(u8, pnode.name, "self"));
            if (!is_method_self) {
                return compiler_errors.compileFailFmt(state, "Parameter '{s}' of function '{s}' must have an explicit type annotation in strict mode; did you mean '{s}: int'?", .{ pnode.name, f.name, pnode.name });
            }
        }
        if (method_struct) |sname| {
            if (i == 0 and std.mem.eql(u8, pnode.name, "self")) {
                t = try resolveMethodSelfType(state, ta, sname, pnode.type_annotation != null, t);
            }
        }

        const is_rest = pnode.is_rest;
        if (is_rest and i != plist.len - 1) {
            return compiler_errors.compileFailFmt(state, "Rest parameter must be the last parameter", .{});
        }

        if (is_variadic and i == plist.len - 1) {
            const elem = if (t == .array) t.array.elem.* else (if (t == .unknown) ir.TUnknown else t);
            out_rest.* = try ta.arrayType(elem, null, true);
            continue;
        }

        if (pnode.is_optional) {
            t = try ta.unionType(&.{ t, ir.TNull });
        }
        try param_is_optional.append(ta.allocator, pnode.is_optional);
        try out_params.append(ta.allocator, t);
    }
    def.is_variadic = is_variadic;
    def.rest_ir = out_rest.*;
    def.param_irs = try ta.allocator.dupe(ir.Type, out_params.items);
    def.param_is_optional = try ta.allocator.dupe(bool, param_is_optional.items);
    return true;
}

fn resolveCalleeName(state: *state_mod.CompilerState, call: *const ast.Call) ?[]const u8 {
    if (call.callee.* == .primary) {
        if (state.fn_aliases.get(call.callee.primary.name)) |aliased| return aliased;
        return call.callee.primary.name;
    }
    if (path.tryResolveStaticPath(state, call.callee) catch null) |p| return p;
    if (state.call_return_targets.get(call.callee)) |target| return target;
    return null;
}

fn recordFnAliasIfAny(state: *state_mod.CompilerState, name: []const u8, value: *ast.Node) !void {
    if (value.* == .primary and (value.primary.kind == .identifier or value.primary.kind == .register)) {
        if (state.hasFuncExact(value.primary.name)) {
            try state.fn_aliases.put(name, value.primary.name);
            return;
        }
        if (state.fn_aliases.get(value.primary.name)) |aliased| {
            try state.fn_aliases.put(name, aliased);
            return;
        }
    }
    if (path.tryResolveStaticPath(state, value) catch null) |p| {
        if (state.hasFuncExact(p)) {
            try state.fn_aliases.put(name, p);
            return;
        }
    }
}

/// Scope-correct alias resolution for one declaration binding: the static
/// function `value` denotes *in this env*, or null when it denotes a real
/// closure value. Mirrors the emitter's `resolveStaticFunctionKey`:
/// the value's own binding wins (alias chains resolve through `env`, never
/// the bare-name `fn_aliases` table), a real local binding shadows the
/// program-wide tables, and only an unshadowed name may devirtualize.
fn resolveLocalAliasTarget(state: *state_mod.CompilerState, env: *Env, value: *ast.Node) ?[]const u8 {
    if (value.* == .primary and (value.primary.kind == .identifier or value.primary.kind == .register)) {
        const vname = value.primary.name;
        if (env.lookupFnKey(vname)) |k| return k;
        if (env.isLocalBinding(vname)) return null;
        if (state.hasFuncExact(vname)) return vname;
        if (env.lookup(vname) != null) return null;
        if (state.fn_aliases.get(vname)) |aliased| return aliased;
        return null;
    }
    if (path.tryResolveStaticPath(state, value) catch null) |p| {
        if (state.hasFuncExact(p)) return p;
    }
    return null;
}

fn scanReturnFunctionTarget(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    switch (node.*) {
        .return_expr => |r| {
            if (r.return_value) |v| {
                if (v.* == .primary and (v.primary.kind == .identifier or v.primary.kind == .register)) {
                    if (state.hasFuncExact(v.primary.name)) return v.primary.name;
                    if (state.fn_aliases.get(v.primary.name)) |aliased| return aliased;
                }
                if (path.tryResolveStaticPath(state, v) catch null) |p| {
                    if (state.hasFuncExact(p)) return p;
                }
            }
            return null;
        },
        .block => |b| {
            for (b.statements) |s| {
                if (scanReturnFunctionTarget(state, s)) |t| return t;
            }
            return null;
        },
        .if_expr => |ife| {
            if (scanReturnFunctionTarget(state, ife.body)) |t| return t;
            if (ife.else_body) |eb| {
                if (scanReturnFunctionTarget(state, eb)) |t| return t;
            }
            return null;
        },
        else => return null,
    }
}

/// `lhs |> f(a)` typechecks as the call `f(lhs, a)`: the left operand is the
/// callee's first argument, so arity, argument types, and the result type all
/// come from the callee's signature.
fn inferPipe(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, b: *const ast.Binary) TypecheckError!ir.Type {
    const right = b.right;
    const callee: *ast.Node = if (right.* == .call) right.call.callee else right;
    const explicit: []const *ast.Node = if (right.* == .call) right.call.args else &.{};
    const args = try ta.allocator.alloc(*ast.Node, explicit.len + 1);
    args[0] = b.left;
    @memcpy(args[1..], explicit);
    const synth = ast.Call{ .callee = callee, .args = args, .loc = right.loc() };
    try checkPipeTarget(state, env, ta, &synth);
    return try inferCall(state, env, ta, right, &synth);
}

/// A pipe target must be callable: literals, fields, and plain values are
/// rejected here instead of crashing at runtime with "Cannot call <value>".
/// Methods and module exports resolve through the call machinery itself, so
/// only plain values are type-checked as values.
fn checkPipeTarget(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, c: *const ast.Call) TypecheckError!void {
    if (c.callee.* == .member) {
        const is_static = (path.tryResolveStaticPath(state, c.callee) catch null) != null;
        if (is_static) {
            // A module export: a function is callable, anything else isn't.
            if (resolveCalleeName(state, c)) |name| {
                if (state.hasFuncExact(name)) return;
            }
        } else if (try resolveMethodCallee(state, env, ta, c)) |_| return;
    }
    const target = ir.peelDefined(try inferExpr(state, env, ta, c.callee));
    if (target == .unknown or target == .func) return;
    const d = try ownDisplay(state, target);
    return compiler_errors.compileFailFmt(state, "Pipe target must be a function, got '{s}'", .{d});
}

fn noteDiag(state: *state_mod.CompilerState, node: *ast.Node) void {
    const loc = node.loc();
    if (loc.line > 0) state.diag_line = loc.line;
    if (loc.column > 0) state.diag_column = loc.column;
    if (loc.path.len > 0) state.diag_path = loc.path;
    if (loc.path.len > 0) state.module_hint = loc.path;
}

/// Attach a note pointing at a function's declaration to the diagnostic that
/// was just reported: the caller learns where the signature it violated lives.
fn noteFnDecl(state: *state_mod.CompilerState, fn_name: []const u8, comptime fmt: []const u8, args: anytype) void {
    const def = state.funcDefByName(fn_name) orelse return;
    compiler_errors.compileNoteNode(state, def.node, fmt, args);
}

/// Attach a note pointing at a struct's declaration, so a field error shows
/// the declaration that lists the valid fields.
fn noteStructDecl(state: *state_mod.CompilerState, struct_name: []const u8, comptime fmt: []const u8, args: anytype) void {
    const def = from_ast.lookupStruct(state, struct_name) orelse return;
    const node = state.structNodeByName(def.name) orelse state.structNodeByName(struct_name) orelse return;
    compiler_errors.compileNoteNode(state, node, fmt, args);
}

/// Note where a struct field's type comes from: the field's own type
/// annotation in the struct body, and — when that type is itself a struct —
/// the declaration of that named type too.
fn noteFieldTypeDecl(state: *state_mod.CompilerState, struct_name: []const u8, field_name: []const u8, expected: ir.Type) void {
    const def = from_ast.lookupStruct(state, struct_name);
    const decl: ?*ast.Node = if (def) |d|
        (state.structNodeByName(d.name) orelse state.structNodeByName(struct_name))
    else
        state.structNodeByName(struct_name);

    var annotated = false;
    if (decl) |node| {
        if (node.* == .struct_decl) {
            for (node.struct_decl.fields) |field| {
                if (!std.mem.eql(u8, field.name, field_name)) continue;
                if (field.type_annotation) |ann| {
                    compiler_errors.compileNoteNode(
                        state,
                        ann,
                        "field '{s}' is declared with type '{s}' here",
                        .{ field_name, ir.displayType(&state.decls, expected) },
                    );
                    annotated = true;
                }
                break;
            }
        }
    }
    if (!annotated) noteStructDecl(state, struct_name, "struct '{s}' is declared here", .{ir.cleanTypeName(struct_name)});

    // The field's type may be a named type declared elsewhere; point there so
    // the reader can see what the value has to look like.
    const peeled = ir.peelDefined(expected);
    if (peeled == .struct_) {
        const type_name = state.declName(peeled.struct_);
        if (!std.mem.eql(u8, ir.cleanTypeName(type_name), ir.cleanTypeName(struct_name))) {
            noteStructDecl(state, type_name, "type '{s}' is declared here", .{ir.cleanTypeName(type_name)});
        }
    }
}

/// Note the enclosing function's declared return type on a return mismatch.
fn noteDeclaredReturn(state: *state_mod.CompilerState, env: *Env, ret: ir.Type) void {
    const fn_name = env.current_fn orelse return;
    noteFnDecl(state, fn_name, "function '{s}' is declared to return '{s}' here", .{ fn_name, ir.displayType(&state.decls, ret) });
}

/// Levenshtein distance, enough for "did you mean" on identifiers. Names
/// longer than 64 bytes are compared on their first 64 bytes.
fn editDistance(a: []const u8, b: []const u8) usize {
    // 64 compared bytes need 65 DP cells (index 0..64).
    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    const n = @min(b.len, 64);
    for (0..n + 1) |j| prev[j] = j;
    for (a[0..@min(a.len, 64)], 0..) |ca, i| {
        cur[0] = i + 1;
        for (0..n) |j| {
            const cost: usize = if (ca == b[j]) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. n + 1], cur[0 .. n + 1]);
    }
    return prev[n];
}

/// A name that resolves to something visible: a local/global binding, a
/// function, a type, an extern, or a runtime builtin. Used to decide whether an
/// identifier should be reported as unknown during typechecking.
fn isKnownName(state: *state_mod.CompilerState, env: *Env, name: []const u8) bool {
    if (env.lookup(name) != null) return true;
    if (env.globals.contains(name)) return true;
    if (std.mem.startsWith(u8, name, "__")) return true;
    var qualified_buf: [256]u8 = undefined;
    const qualified = std.fmt.bufPrint(&qualified_buf, "${s}", .{name}) catch null;
    return state.native_globals.contains(name) or
        state.hasFuncExact(name) or
        state.fn_aliases.contains(name) or
        state.hasFuncTemplateExact(name) or
        state.hasStructTemplateExact(name) or
        state.hasStructExact(name) or
        state.hasEnumExact(name) or
        state.hasErrorSetExact(name) or
        state.hasTypedefExact(name) or
        state.hasExternExact(name) or
        state.global_vars.contains(name) or
        state.global_consts.contains(name) or
        state.global_types.contains(name) or
        (qualified != null and state.global_types.contains(qualified.?));
}

fn considerClosest(best: *?[]const u8, best_dist: *usize, name: []const u8, candidate: []const u8) void {
    if (candidate.len == 0) return;
    const d = editDistance(name, candidate);
    if (d < best_dist.*) {
        best_dist.* = d;
        best.* = candidate;
    }
}

/// Closest visible name (local, global, or function), when it is close enough
/// to be a plausible typo rather than an unrelated name.
fn closestKnownName(state: *state_mod.CompilerState, env: *Env, name: []const u8) ?[]const u8 {
    const limit: usize = if (name.len <= 4) 1 else if (name.len <= 8) 2 else 3;
    var best: ?[]const u8 = null;
    var best_dist: usize = limit + 1;
    for (env.locals.items) |scope_map| {
        var it = scope_map.keyIterator();
        while (it.next()) |key| considerClosest(&best, &best_dist, name, key.*);
    }
    var git = env.globals.keyIterator();
    while (git.next()) |key| considerClosest(&best, &best_dist, name, key.*);
    var fit = state.functions.keyIterator();
    while (fit.next()) |key| considerClosest(&best, &best_dist, name, state.declName(key.*));
    return best;
}

pub fn recordExprType(state: *state_mod.CompilerState, node: *ast.Node, t: ir.Type) !void {
    try recordExprTypeMode(state, node, t, false);
}

/// Record a contextually-typed expression, replacing any earlier inference.
/// An annotated declaration (`$buf: [4]byte = [10, 20, 30, 40];`) infers its
/// initializer before the annotation is available, so the annotation must
/// overwrite the provisional type (`[4]i64`) instead of being dropped by the
/// first-write-wins rule in `recordExprType`.
pub fn recordExprTypeForced(state: *state_mod.CompilerState, node: *ast.Node, t: ir.Type) !void {
    try recordExprTypeMode(state, node, t, true);
}

fn recordExprTypeMode(state: *state_mod.CompilerState, node: *ast.Node, t: ir.Type, overwrite: bool) !void {
    const codegen_t: ir.Type = switch (t) {
        .int_lit, .untyped_int => ir.TInt,
        .untyped_float => ir.TF64,
        .bool_lit => ir.TBool,
        .str_lit => ir.TString,
        else => t,
    };
    // Never poison `type_of_results` with `unknown`: emit-time resolveType runs
    // after return-type refinement, so it can see through forward-referenced
    // unannotated functions. Recording `unknown` here would shadow that better
    // answer and degrade field access to dynamic GET_PROPERTY.
    if (codegen_t == .unknown) return;
    const disp = try ownDisplayQualified(state, codegen_t);
    if (overwrite or !state.type_of_results.contains(node)) {
        try state.type_of_results.put(node, disp);
    }
    if (overwrite or !state.type_ir_of_results.contains(node)) {
        try state.type_ir_of_results.put(node, codegen_t);
    }
}

fn isBareIntLiteral(node: *ast.Node) bool {
    if (node.* != .literal) return false;
    return switch (node.literal.literal_type) {
        .number, .hex, .octal, .binary => true,
        else => false,
    };
}

/// A bare integer literal or untyped numeric expression may take on the other operand's numeric width.
fn coerceNumericPair(
    state: *state_mod.CompilerState,
    l: ir.Type,
    r: ir.Type,
    left_node: *ast.Node,
    right_node: *ast.Node,
    op: []const u8,
    ctx: []const u8,
) TypecheckError!ir.Type {
    const pl = ir.peelDefined(l);
    const pr = ir.peelDefined(r);
    const left_untyped = ir.isUntypedNumeric(pl) or pl == .int_lit;
    const right_untyped = ir.isUntypedNumeric(pr) or pr == .int_lit;

    if (left_untyped and right_untyped) {
        if (pl == .untyped_float or pr == .untyped_float) {
            if (pl != .untyped_float) try recordUntypedTree(state, left_node, ir.TF64);
            if (pr != .untyped_float) try recordUntypedTree(state, right_node, ir.TF64);
            return ir.TUntypedFloat;
        }
        if (std.mem.eql(u8, op, "/")) {
            try recordUntypedTree(state, left_node, ir.TF64);
            try recordUntypedTree(state, right_node, ir.TF64);
            return ir.TUntypedFloat;
        }
        return ir.TUntypedInt;
    }
    if (left_untyped and ir.widthOf(pr) != null) {
        try materializeUntypedExpr(state, left_node, pl, r, left_node.loc(), ctx);
        return r;
    }
    if (right_untyped and ir.widthOf(pl) != null) {
        try materializeUntypedExpr(state, right_node, pr, l, right_node.loc(), ctx);
        return l;
    }

    const lw = numericOpType(l);
    const rw = numericOpType(r);
    if (!isNumericType(lw) or !isNumericType(rw)) {
        const dl = try ownDisplay(state, l);
        const dr = try ownDisplay(state, r);
        return compiler_errors.compileFailFmt(state, "{s}: expected matching numeric types, got '{s}' and '{s}'", .{ ctx, dl, dr });
    }
    if (ir.typeEquals(lw, rw)) return lw;
    // Untyped integer variables (`int_lit` type from unannotated literal declarations
    // like `$a = 10`) adapt silently to the concrete type of the other operand —
    // just like a bare literal node does, but via the stored type rather than AST.
    const left_is_untyped = ir.peelDefined(l) == .int_lit;
    const right_is_untyped = ir.peelDefined(r) == .int_lit;
    if (left_is_untyped and !right_is_untyped) {
        try recordExprType(state, left_node, rw);
        return rw;
    }
    if (right_is_untyped and !left_is_untyped) {
        try recordExprType(state, right_node, lw);
        return lw;
    }
    if (lw == .f64 and isBareIntLiteral(right_node)) {
        try recordExprType(state, right_node, lw);
        return lw;
    }
    if (rw == .f64 and isBareIntLiteral(left_node)) {
        try recordExprType(state, left_node, rw);
        return rw;
    }
    if (ir.isInteger(lw) and ir.isInteger(rw)) {
        // Both untyped OR both typed with same i64 width: fall through.
        // Existing bare-literal coercion (lw == .i64 and isBareIntLiteral) below.
        if (lw == .i64 and isBareIntLiteral(left_node) and rw != .i64) {
            try recordExprType(state, left_node, rw);
            return rw;
        }
        if (rw == .i64 and isBareIntLiteral(right_node) and lw != .i64) {
            try recordExprType(state, right_node, lw);
            return lw;
        }
    }
    // Implicit numeric coercion for binary operators: if both operands are in
    // the same integer/float signedness family, widen the narrower one and
    // warn.  The result type is the wider of the two.
    {
        const lw_w = ir.widthOf(lw);
        const rw_w = ir.widthOf(rw);
        if (lw_w != null and rw_w != null) {
            const wider: ?ir.Type = if (widths.isWidening(lw_w.?, rw_w.?))
                rw // rw is wider
            else if (widths.isWidening(rw_w.?, lw_w.?))
                lw // lw is wider
            else
                null;
            if (wider) |result_type| {
                return result_type;
            }
        }
    }
    const dl = try ownDisplay(state, l);
    const dr = try ownDisplay(state, r);
    return compiler_errors.compileFailFmt(state, "{s}: mixed '{s}' and '{s}' (use @as)", .{ ctx, dl, dr });
}

pub fn inferExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!ir.Type {
    noteDiag(state, node);
    // Statement-like nodes reached through `inferExpr` (single-statement
    // if/switch/for bodies, expression statements) also carry snapshots.
    if (env.flow_results) |fr| {
        if (fr.stmtEnv(node)) |f| env.flow = f;
    }
    const result = try inferExprInner(state, env, ta, node);
    // Primaries can be refined by flow overlays or by `@isError`/`@else`
    // scope narrowing after an earlier pass recorded the wide declared type.
    // Always overwrite so codegen projects `.ok` / `.err` / optional payloads.
    if (node.* == .primary) {
        try recordExprTypeForced(state, node, result);
    } else {
        try recordExprType(state, node, result);
    }
    return result;
}

/// True when the shared collector already holds a recorded error, meaning the
/// rest of this typecheck can only produce cascades.
pub fn hasCollectedErrors() bool {
    const collector = @import("../../errors/collector.zig");
    if (collector.getActive()) |c| return c.hasErrors();
    return false;
}

fn collectedErrorCount() usize {
    const collector = @import("../../errors/collector.zig");
    if (collector.getActive()) |c| return c.errorCount();
    return 0;
}

/// A child expression that failed to typecheck independently. `ok == false`
/// means a diagnostic was already recorded; the type is `unknown` so callers
/// can skip dependent checks instead of cascading.
const Recovered = struct { ty: ir.Type = ir.TUnknown, ok: bool = true };

/// Infer one expression, recovering from a reported `CompileError`.
fn inferExprRec(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!Recovered {
    const t = inferExpr(state, env, ta, node) catch |err| switch (err) {
        error.CompileError => return .{ .ty = ir.TUnknown, .ok = false },
        else => |e| return e,
    };
    return .{ .ty = t, .ok = true };
}

/// `requireAssignFrom` for aggregate recovery: reports the mismatch and returns
/// false instead of aborting the enclosing expression.
fn assignRec(
    state: *state_mod.CompilerState,
    got: ir.Type,
    expected: ir.Type,
    ctx: []const u8,
    from: ?*ast.Node,
) TypecheckError!bool {
    requireAssignFrom(state, got, expected, ctx, from) catch |err| switch (err) {
        error.CompileError => return false,
        else => |e| return e,
    };
    return true;
}

/// Run one statement, recovering from a reported `CompileError` so the next
/// statement in the same block is still checked.
fn checkStmtRec(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!void {
    _ = checkStmt(state, env, ta, node) catch |err| switch (err) {
        error.CompileError => return,
        else => |e| return e,
    };
}

fn inferExprInner(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!ir.Type {
    return switch (node.*) {
        .literal => |lit| try inferLiteral(ta, lit, env.prefer_literals),
        .primary => |p| try inferPrimaryExpr(state, env, ta, p),
        .unary => |u| try inferUnaryExpr(state, env, ta, u),
        .binary => |b| try inferBinaryExpr(state, env, ta, b),
        .call => |*c| try inferCall(state, env, ta, node, c),
        .member => |m| try inferMemberExpr(state, env, ta, node, m),
        .index => |idx| try inferIndexExpr(state, env, ta, idx),
        .array_literal => |a| try inferArrayLiteral(state, env, ta, a),
        .struct_init => |init| try inferStructInit(state, env, ta, init),
        .error_expr => |e| try inferErrorExprType(state, env, ta, e),
        .try_expr => |t| try inferTryExprType(state, env, ta, t),
        .unwrap_expr => |u| try inferUnwrapExprType(state, env, ta, u),
        .assignment => |a| try inferAssignmentExpr(state, env, ta, a),
        .block => |b| try inferBlockExprType(state, env, ta, node, b),
        .if_expr => |i| try inferIfExprType(state, env, ta, node, i),
        .switch_expr => |sw| try inferSwitchExprType(state, env, ta, node, sw),
        .for_expr => |f| try inferForExprType(state, env, ta, node, f),
        .break_expr => |br| try inferBreakExprType(state, env, ta, br),
        .comptime_expr => |ce| try inferComptimeExprType(state, env, ta, node, ce),
        .function_decl => |*f| try inferFunctionDeclExpr(state, env, ta, node, f),
        else => ir.TUnknown,
    };
}

fn inferPrimaryExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, p: ast.Primary) TypecheckError!ir.Type {
    if (p.kind == .identifier or p.kind == .register) {
        // Locals shadow module aliases. For globals, prefer the alias scoped to
        // the file being checked (`$mod::io`) over a bare `$io` from another
        // module's nested import.
        if (env.isLocalBinding(p.name)) {
            if (env.lookup(p.name)) |t| return t;
        } else {
            // A concrete global value shadows a leaked bare alias from another
            // module's nested import (`$c = 5` vs `std/syscall`'s `$c`). Module
            // aliases still win over module-typed or unresolved globals so the
            // scoped binding for the file being checked is preferred.
            const global_ty = env.lookup(p.name);
            const global_is_module = if (global_ty) |t| blk: {
                const peeled = ir.peelDefined(t);
                break :blk isModuleType(state, peeled);
            } else false;
            if (global_ty) |t| {
                if (!global_is_module and !ir.involvesUnknown(t)) return t;
            }
            if (path.aliasModuleType(state, p.name)) |mod| {
                return .{ .struct_ = try state.decls.intern(.module, mod, null) };
            }
            if (global_ty) |t| return t;
        }
        if (state.externDefByName(p.name)) |ext| {
            return switch (ext.kind) {
                .data => try externCTypeToIr(ta, ext.data_type.?),
                .func => compiler_errors.compileFailFmt(state, "extern function '{s}' can only be called directly", .{ir.cleanTypeName(p.name)}),
            };
        }
        if (state.global_type_irs.get(p.name)) |gt| {
            if (gt != .unknown) return gt;
        }
        if (try funcTypeOfName(state, ta, p.name)) |ft| return ft;
        if (state.hasFuncTemplateExact(p.name)) {
            return compiler_errors.compileFailFmt(state, "Generic function '{s}' cannot be used as a value; call it with type arguments", .{ir.cleanTypeName(p.name)});
        }
        if (state.hasStructExact(p.name) or state.hasEnumExact(p.name) or state.hasErrorSetExact(p.name) or state.hasTypedefExact(p.name)) {
            return ir.TType;
        }
        // Nothing declares this name: report it at the use site instead of
        // letting an `unknown` type surface later as a vague "cannot infer" or
        // "opaque type" diagnostic, or only when codegen reaches it.
        if (p.kind == .identifier and !isKnownName(state, env, p.name)) {
            if (closestKnownName(state, env, p.name)) |suggestion| {
                return compiler_errors.compileFailFmt(state, "Unknown identifier '{s}'; did you mean '{s}'?", .{ p.name, suggestion });
            }
            return compiler_errors.compileFailFmt(state, "Unknown identifier '{s}'", .{p.name});
        }
    }
    return ir.TUnknown;
}

fn inferUnaryExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, u: ast.Unary) TypecheckError!ir.Type {
    if (std.mem.eql(u8, u.operator, "const")) {
        const prev = env.prefer_literals;
        env.prefer_literals = true;
        defer env.prefer_literals = prev;
        return try inferExpr(state, env, ta, u.arg);
    }
    const arg = try inferExprRec(state, env, ta, u.arg);
    if (!arg.ok) return ir.TUnknown;
    const t = arg.ty;
    if (std.mem.eql(u8, u.operator, "!")) return ir.TBool;
    if (std.mem.eql(u8, u.operator, "*")) {
        if (ir.involvesUnknown(t)) return ir.TUnknown;
        const peeled = ir.peelDefined(t);
        if (peeled == .ptr) return peeled.ptr.*;
        const d = try ownDisplay(state, t);
        return compiler_errors.compileFailFmt(state, "Cannot dereference non-pointer type '{s}'", .{d});
    }
    if (std.mem.eql(u8, u.operator, "&")) {
        if (env.anyConstPlaceRoot(u.arg)) |name| {
            return compiler_errors.compileFailFmt(state, "Cannot take the address of constant '{s}'", .{name});
        }
        if (ir.involvesUnknown(t)) return ir.TUnknown;
        // `&p` where `p` holds a pointer yields a pointer to that slot: `**T`
        // for `p: *T`, `*?*T` for `p: ?*T` (and `*?c_str` for an argv element).
        // This is how C out-parameters are formed. Optional *aggregates* stay
        // rejected: an inline optional has no storage a C callee could
        // legitimately overwrite.
        if (ir.isPointerSlot(t)) return try ta.ptrType(t);
        if (ir.optionalPayload(t) != null) {
            return compiler_errors.compileFailFmt(state, "Cannot take the address of an optional; use a non-optional aggregate", .{});
        }
        const is_place = switch (u.arg.*) {
            .primary => |p| p.kind == .identifier or p.kind == .register,
            .member, .index => true,
            .unary => |inner_u| std.mem.eql(u8, inner_u.operator, "*"),
            else => false,
        };
        if (!is_place) {
            const d = try ownDisplay(state, t);
            return compiler_errors.compileFailFmt(state, "Address-of requires a place expression (variable, field, or index), got '{s}'", .{d});
        }
        return try ta.ptrType(t);
    }
    if (std.mem.eql(u8, u.operator, "~") and ir.isFloat(t)) {
        const d = try ownDisplay(state, t);
        return compiler_errors.compileFailFmt(state, "Bitwise NOT '~' is not defined on '{s}'", .{d});
    }
    return t;
}

/// `left ?? right`: left must be optional (or `null`). A fallback that fits the
/// payload unwraps to that payload; `null` or another optional keeps the
/// optional. The right operand is typechecked either way so a bad fallback is
/// still reported.
fn inferNullCoalesce(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, b: ast.Binary) TypecheckError!ir.Type {
    const lr = try inferExprRec(state, env, ta, b.left);
    const rr = try inferExprRec(state, env, ta, b.right);
    if (!lr.ok or !rr.ok) return ir.TUnknown;
    const left_ty = lr.ty;
    const right_ty = rr.ty;
    if (ir.involvesUnknown(left_ty) or ir.involvesUnknown(right_ty)) return ir.TUnknown;

    const left_peel = ir.peelDefined(left_ty);
    if (left_peel == .null) return right_ty;

    const payload = ir.optionalPayload(left_peel) orelse {
        const d = try ownDisplay(state, left_ty);
        if (ir.isErrorUnion(left_ty)) {
            return compiler_errors.compileFailFmt(state, "'??' does not unwrap errors; handle '{s}' with '?' first", .{d});
        }
        return compiler_errors.compileFailFmt(state, "'??' requires an optional on the left, got '{s}'", .{d});
    };

    // Prefer the unwrapped payload so `opt ?? 0` is `i64`, not `?i64`.
    if (nullCoalesceFits(right_ty, payload)) {
        try requireAssignFrom(state, right_ty, payload, "'??' fallback", b.right);
        return payload;
    }
    if (nullCoalesceFits(right_ty, left_ty)) {
        try requireAssignFrom(state, right_ty, left_ty, "'??' fallback", b.right);
        return left_ty;
    }
    const rd = try ownDisplay(state, right_ty);
    const ld = try ownDisplay(state, left_ty);
    return compiler_errors.compileFailFmt(state, "'??' fallback has type '{s}', which does not match '{s}'", .{ rd, ld });
}

/// Whether `got` can be the fallback for `expected` without recording a
/// diagnostic. Untyped numerics count as a fit so the real range check can
/// still run through `requireAssignFrom`.
fn nullCoalesceFits(got: ir.Type, expected: ir.Type) bool {
    if (ir.involvesUnknown(got) or ir.involvesUnknown(expected)) return true;
    const peeled = ir.peelDefined(got);
    if (ir.isUntypedNumeric(peeled) or peeled == .int_lit) {
        if (integerAssignTarget(expected) != null or floatAssignTarget(expected) != null) return true;
    }
    return ir.isSubtype(got, expected);
}

fn inferBinaryExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, b: ast.Binary) TypecheckError!ir.Type {
    if (std.mem.eql(u8, b.operator, "|>")) return try inferPipe(state, env, ta, &b);
    if (std.mem.eql(u8, b.operator, "??")) return try inferNullCoalesce(state, env, ta, b);
    if (std.mem.eql(u8, b.operator, "==") or std.mem.eql(u8, b.operator, "!=")) {
        if (intrinsics.isTypeValueNode(state, env, b.left) or intrinsics.isTypeValueNode(state, env, b.right)) {
            try checkTypeComparison(state, env, ta, b);
            return ir.TBool;
        }
    }
    // Both operands are inferred independently: `a + b` with two bad sides
    // reports both instead of stopping at the left one.
    const lr = try inferExprRec(state, env, ta, b.left);
    const rr = try inferExprRec(state, env, ta, b.right);
    if (!lr.ok or !rr.ok) return ir.TUnknown;
    const l = lr.ty;
    const r = rr.ty;
    const op = b.operator;
    if (l == .type_ or r == .type_) {
        return compiler_errors.compileFailFmt(state, "Operator '{s}' is not defined on 'type' values", .{op});
    }
    if (isCmpOrLogic(op)) {
        const is_ord = std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<=") or std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">=");
        const is_eq = std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=");
        if ((is_ord or is_eq) and !ir.involvesUnknown(l) and !ir.involvesUnknown(r)) {
            const pl = ir.peelDefined(l);
            const pr = ir.peelDefined(r);
            const lu = ir.isUntypedNumeric(pl) or pl == .int_lit;
            const ru = ir.isUntypedNumeric(pr) or pr == .int_lit;
            var l_adj = l;
            var r_adj = r;
            if (lu and ru) {
                const def_ty: ir.Type = if (pl == .untyped_float or pr == .untyped_float) ir.TF64 else ir.TInt;
                try materializeUntypedExpr(state, b.left, pl, def_ty, b.left.loc(), "comparison");
                try materializeUntypedExpr(state, b.right, pr, def_ty, b.right.loc(), "comparison");
                l_adj = def_ty;
                r_adj = def_ty;
            } else if (ru and ir.widthOf(pl) != null) {
                try materializeUntypedExpr(state, b.right, pr, l, b.right.loc(), "comparison");
                r_adj = l;
            } else if (lu and ir.widthOf(pr) != null) {
                try materializeUntypedExpr(state, b.left, pl, r, b.left.loc(), "comparison");
                l_adj = r;
            }
            if (is_ord) {
                _ = try requireNumericPair(state, l_adj, r_adj, "comparison", b.left.loc());
            }
        }
        return ir.TBool;
    }
    if (std.mem.eql(u8, op, "+")) {
        if (ir.isByteSlice(l) or ir.isByteSlice(r) or l == .str_lit or r == .str_lit or isStringBufferPtr(l) or isStringBufferPtr(r)) {
            // String `+` is rejected: build strings with a template literal or
            // `std/buffer` instead of implicit allocation.
            return compiler_errors.compileFailFmt(
                state,
                "'+' does not join strings; use a template literal or std/buffer",
                .{},
            );
        }
        if (!ir.involvesUnknown(l) and !ir.involvesUnknown(r)) {
            return try coerceNumericPair(state, l, r, b.left, b.right, op, "numeric +");
        }
        return ir.TInt;
    }
    if (isArith(op)) {
        if (!ir.involvesUnknown(l) and !ir.involvesUnknown(r)) {
            return try coerceNumericPair(state, l, r, b.left, b.right, op, "operator");
        }
        return ir.TInt;
    }
    if (isBitwise(op)) {
        if (!ir.involvesUnknown(l) and !ir.involvesUnknown(r)) {
            return try coerceBitwisePair(state, l, r, b.left, b.right);
        }
        return ir.TInt;
    }
    if (isShift(op)) {
        if (!ir.involvesUnknown(l) and !ir.involvesUnknown(r)) {
            return try coerceShiftPair(state, l, r, b.left, b.right);
        }
        return ir.TInt;
    }
    return ir.TUnknown;
}

fn inferMemberExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, m: ast.Member) TypecheckError!ir.Type {
    const declared = try inferMemberExprCore(state, env, ta, m);
    // Flow overlay for places (`h.u`): when the dataflow pass narrowed this
    // exact member chain, prefer it — provided it is still a subtype of the
    // declared field type and the root binding is in scope (same guards as
    // `Env.lookup` for plain variables).
    if (env.flow) |f| {
        if (flow_mod.pathRoot(node)) |root| {
            if (!env.flow_dead.contains(root)) {
                if (try flow_mod.pathKey(ta.allocator, node)) |key| {
                    if (f.get(key)) |ft| {
                        if (!ir.involvesUnknown(ft) and !ir.involvesUnknown(declared) and
                            ir.isSubtype(ft, declared))
                        {
                            return ft;
                        }
                    }
                }
            }
        }
    }
    return declared;
}

fn inferMemberExprCore(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, m: ast.Member) TypecheckError!ir.Type {
    if (m.property.* == .primary) {
        if (from_ast.resolveErrorSetName(state, m.object)) |esname| {
            if (state.errorSetDefByName(esname)) |ed| {
                if (!ed.variants.contains(m.property.primary.name)) {
                    return compiler_errors.compileFailFmt(state, "Unknown error member '{s}' on '{s}'", .{ m.property.primary.name, esname });
                }
                // Value `Set.Member` has parent set type (like enums).
                return .{ .error_set = try state.errorSetDeclId(esname) };
            }
        }
        if (from_ast.resolveEnumName(state, m.object)) |ename| {
            if (state.enumDefByName(ename)) |ed| {
                if (!ed.variants.contains(m.property.primary.name)) {
                    return compiler_errors.compileFailFmt(state, "Unknown enum variant '{s}' on '{s}'", .{ m.property.primary.name, ename });
                }
                // Value `Enum.Variant` has parent enum type; singleton `Enum.Variant` is a *type* annotation.
                return .{ .enum_ = try state.enumDeclId(ename) };
            }
        }
    }
    const obj_rec = try inferExprRec(state, env, ta, m.object);
    if (!obj_rec.ok) return ir.TUnknown;
    const obj = obj_rec.ty;
    if (state.strict and ir.optionalPayload(obj) != null) {
        const d = try ownDisplay(state, obj);
        return compiler_errors.compileFailFmt(
            state,
            "Cannot access field '{s}' on optional type '{s}'; unwrap with '@if' or '.?'",
            .{ m.property.primary.name, d },
        );
    }
    if (m.property.* == .primary) {
        // Layout key first — `@type Name = {…}` registers under Name.
        if (ir.structIdOf(obj)) |sid| {
            const sname = state.declName(sid);
            if (std.mem.startsWith(u8, sname, "module:")) {
                const mod_path = sname["module:".len..];
                const mod_display = if (m.object.* == .primary) m.object.primary.name else mod_path;
                if (!path.moduleMemberIsExported(state, mod_path, m.property.primary.name)) {
                    return compiler_errors.compileFailFmt(state, "'{s}' has no export '{s}'", .{ mod_display, m.property.primary.name });
                }
                if (try resolveModuleMemberType(state, ta, mod_path, m.property.primary.name)) |mt| {
                    return mt;
                }
                return compiler_errors.compileFailFmt(state, "'{s}' has no export '{s}'", .{ mod_display, m.property.primary.name });
            }
            if (from_ast.lookupStruct(state, sname)) |def| {
                if (def.types.get(m.property.primary.name) == null) {
                    return compiler_errors.compileFailFmt(state, "Field '{s}' does not exist on '{s}'", .{ m.property.primary.name, ir.cleanTypeName(sname) });
                }
                try checkStructFieldVisibility(state, &def, m.property.primary.name, env);
            }
            return try fieldTypeFromStruct(state, ta, sname, m.property.primary.name);
        }
        const field_obj = ir.peelDefined(obj);
        if (field_obj == .error_ or field_obj == .error_set or field_obj == .error_lit) {
            const prop = m.property.primary.name;
            if (std.mem.eql(u8, prop, "message")) {
                return ir.TString;
            }
            return compiler_errors.compileFailFmt(state, "Unknown error field '{s}'", .{prop});
        }
        // Error unions (`T | error`) expose the message too; the
        // emitter unwraps the error arm at runtime.
        if (ir.isErrorUnion(field_obj)) {
            const prop = m.property.primary.name;
            if (std.mem.eql(u8, prop, "message")) {
                return ir.TString;
            }
        }
        // Tuple / array numeric field access: `.0`, `.1`, …
        if (field_obj == .tuple) {
            if (std.fmt.parseInt(i64, m.property.primary.name, 10)) |ci| {
                if (ci < 0 or ci >= field_obj.tuple.len) {
                    return compiler_errors.compileFailFmt(state, "Tuple field .{s} out of range (len {d})", .{ m.property.primary.name, field_obj.tuple.len });
                }
                return field_obj.tuple[@intCast(ci)];
            } else |_| {
                return compiler_errors.compileFailFmt(state, "Tuple fields are numeric (.0, .1, …), got '.{s}'", .{m.property.primary.name});
            }
        }
        if (field_obj == .array) {
            if (std.fmt.parseInt(i64, m.property.primary.name, 10) catch null) |ci| {
                if (field_obj.array.length) |alen| {
                    if (ci < 0 or ci >= @as(i64, @intCast(alen))) {
                        return compiler_errors.compileFailFmt(state, "Tuple field .{s} out of range (len {d})", .{ m.property.primary.name, alen });
                    }
                }
                return field_obj.array.elem.*;
            }
            if (std.mem.eql(u8, m.property.primary.name, "len")) {
                return ir.TInt;
            }
        }
        if (field_obj == .shape) {
            for (field_obj.shape) |sf| {
                if (std.mem.eql(u8, sf.name, m.property.primary.name)) return sf.ty;
            }
            const d = try ownDisplay(state, field_obj);
            return compiler_errors.compileFailFmt(state, "Field '{s}' does not exist on '{s}'", .{ m.property.primary.name, d });
        }
        if (field_obj == .union_) {
            const info = try fieldTypeFromUnion(state, ta, field_obj, m.property.primary.name);
            const ft = info.ty;
            // Hard reject only for discrim struct unions (`Literal | Add`).
            // Error unions (`T | error`) still allow gradual field access.
            if (ft == .unknown) {
                const d = try ownDisplay(state, field_obj);
                if (try from_ast.discrimVariantMap(state, state.allocator, try ownDisplayQualified(state, field_obj))) |info_owned| {
                    var info2 = info_owned;
                    info2.map.deinit();
                    return compiler_errors.compileFailFmt(state, "Field '{s}' is not available on all arms of '{s}' (narrow with @switch on .kind)", .{ m.property.primary.name, d });
                }
                if (state.strict) {
                    return compiler_errors.compileFailFmt(state, "Field '{s}' is not available on union type '{s}'", .{ m.property.primary.name, d });
                }
            }
            // Common Property Rule (Phase 3.2): every arm defines the field,
            // but the types disagree — reject rather than silently union them.
            if (info.conflict and state.strict) {
                const d = try ownDisplay(state, field_obj);
                return compiler_errors.compileFailFmt(state, "Field '{s}' has incompatible types across arms of union '{s}'; narrow with @switch on .kind or use @as", .{ m.property.primary.name, d });
            }
            return ft;
        }
        if (state.strict and field_obj != .unknown and ir.structIdOf(obj) == null and field_obj != .tuple and field_obj != .shape) {
            const d = try ownDisplay(state, obj);
            return compiler_errors.compileFailFmt(state, "Cannot access field '{s}' on type '{s}'", .{ m.property.primary.name, d });
        }
    }
    if (state.strict and obj != .unknown) {
        const d = try ownDisplay(state, obj);
        return compiler_errors.compileFailFmt(state, "Cannot access property on type '{s}'", .{d});
    }
    return ir.TUnknown;
}

/// Reject a constant index that is provably outside a fixed sequence's length
/// at compile time. Dynamic or non-foldable indices keep the runtime check.
fn checkConstIndexBounds(state: *state_mod.CompilerState, len: usize, index_node: *ast.Node, what: []const u8) TypecheckError!void {
    const ci = evalUntypedInt(state, index_node) orelse return;
    const n: i128 = @intCast(len);
    if (ci < 0 or ci >= n) {
        return compiler_errors.compileFailFmt(state, "Index {d} out of bounds for {s} of length {d}", .{ ci, what, len });
    }
}

/// Same for slice ranges on a fixed sequence; missing start/end mean `0`/`len`.
/// If a supplied bound is not compile-time constant, skip the check and let the
/// emitted runtime trap handle it.
fn checkConstSliceBounds(state: *state_mod.CompilerState, len: usize, start_node: ?*ast.Node, end_node: ?*ast.Node, what: []const u8) TypecheckError!void {
    var lo: i128 = 0;
    if (start_node) |n| lo = evalUntypedInt(state, n) orelse return;
    var hi: i128 = @intCast(len);
    if (end_node) |n| hi = evalUntypedInt(state, n) orelse return;
    const n: i128 = @intCast(len);
    if (lo < 0 or hi < lo or hi > n) {
        return compiler_errors.compileFailFmt(state, "Slice [{d}..{d}] out of bounds for {s} of length {d}", .{ lo, hi, what, len });
    }
}

/// Byte length of a string literal expression, if it is one. A template made
/// only of text is parsed to the same `.literal` node, so it is covered too.
fn stringLiteralLen(node: *ast.Node) ?usize {
    return switch (node.*) {
        .literal => |lit| if (lit.literal_type == .string) lit.value.len else null,
        .unary => |u| if (std.mem.eql(u8, u.operator, "const")) stringLiteralLen(u.arg) else null,
        else => null,
    };
}

/// Byte length known at compile time for a string literal or a binding whose
/// value is a `@const` string. Globals are widened to `string` during seeding,
/// so their length comes from the recorded const value instead of the type.
fn knownStringLen(state: *state_mod.CompilerState, node: *ast.Node) ?usize {
    if (stringLiteralLen(node)) |len| return len;
    return switch (node.*) {
        .primary => |p| if (p.kind == .identifier or p.kind == .register) blk: {
            const cv = state.const_values.get(p.name) orelse break :blk null;
            break :blk if (cv == .string) cv.string.len else null;
        } else null,
        else => null,
    };
}

fn inferIndexExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, idx: ast.Index) TypecheckError!ir.Type {
    const obj_rec = try inferExprRec(state, env, ta, idx.object);
    if (!obj_rec.ok) return ir.TUnknown;
    const obj_raw = obj_rec.ty;
    // Auto-deref `*T` / `?*T` so `p[i]` works like field access on `*Struct`.
    const obj = ir.peelForIndex(obj_raw);
    if (idx.is_slice) {
        if (idx.index) |start_node| {
            const i = try inferExpr(state, env, ta, start_node);
            if (!ir.involvesUnknown(i)) try requireAssignFrom(state, i, ir.TInt, "slice start", start_node);
        }
        if (idx.end) |end_node| {
            const e = try inferExpr(state, env, ta, end_node);
            if (!ir.involvesUnknown(e)) try requireAssignFrom(state, e, ir.TInt, "slice end", end_node);
        }
        if (obj == .array) {
            if (obj.array.length) |len| {
                try checkConstSliceBounds(state, len, idx.index, idx.end, "array");
            } else if (knownStringLen(state, idx.object)) |len| {
                try checkConstSliceBounds(state, len, idx.index, idx.end, "string");
            }
            const is_const_view = obj.array.is_const or env.anyConstPlaceRoot(idx.object) != null;
            return try ta.arrayType(obj.array.elem.*, null, is_const_view);
        }
        if (obj == .str_lit) {
            // `@const $s = "abc"` keeps the singleton type, so the byte length
            // is known even though the runtime value is an ordinary string view.
            try checkConstSliceBounds(state, obj.str_lit.len, idx.index, idx.end, "string");
            return try ta.arrayType(ir.TU8, null, true);
        }
        if (!ir.involvesUnknown(obj) and obj != .unknown) {
            const d = try ownDisplay(state, obj_raw);
            return compiler_errors.compileFailFmt(state, "Cannot slice type '{s}'", .{d});
        }
        return ir.TUnknown;
    }
    const start_node = idx.index orelse {
        return compiler_errors.compileFailFmt(state, "Expected index expression", .{});
    };
    const i = try inferExpr(state, env, ta, start_node);
    if (!ir.involvesUnknown(i)) try requireAssignFrom(state, i, ir.TInt, "index", start_node);
    if (obj == .array) {
        if (obj.array.length) |len| {
            try checkConstIndexBounds(state, len, start_node, "array");
        } else if (knownStringLen(state, idx.object)) |len| {
            try checkConstIndexBounds(state, len, start_node, "string");
        }
        return obj.array.elem.*;
    }
    if (obj == .str_lit) {
        try checkConstIndexBounds(state, obj.str_lit.len, start_node, "string");
        return ir.TU8;
    }
    if (obj == .tuple) {
        if (try constIntIndex(idx.index.?)) |ci| {
            if (ci < 0 or ci >= obj.tuple.len) {
                return compiler_errors.compileFailFmt(state, "Tuple index {d} out of range (len {d})", .{ ci, obj.tuple.len });
            }
            return obj.tuple[@intCast(ci)];
        }
        // Non-constant index: gradual
        return ir.TUnknown;
    }
    if (!ir.involvesUnknown(obj) and obj != .unknown) {
        const d = try ownDisplay(state, obj_raw);
        return compiler_errors.compileFailFmt(state, "Cannot index type '{s}'", .{d});
    }
    return ir.TUnknown;
}

fn inferErrorExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, e: ast.ErrorExpr) TypecheckError!ir.Type {
    if (e.args.len != 1) {
        return compiler_errors.compileFailFmt(state, "error() takes exactly 1 argument (a code string)", .{});
    }
    const msg = try inferExpr(state, env, ta, e.args[0]);
    try requireAssign(state, msg, ir.TString, "error(...)");
    return ir.TError;
}

fn inferTryExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, t: ast.TryExpr) TypecheckError!ir.Type {
    const inner = try inferExpr(state, env, ta, t.expression);
    if (!ir.involvesUnknown(inner)) {
        if (inner != .error_ and !ir.isErrorUnion(inner) and inner != .unknown) {
            if (!ir.allowsError(inner)) {
                const d = try ownDisplay(state, inner);
                return compiler_errors.compileFailFmt(state, "'?' operator used on non-error-union type '{s}'", .{d});
            }
        }
        // `main` reports a propagated error by exiting non-zero, so `?` is
        // allowed there even when its return type is annotated `void`.
        const in_main = if (env.current_fn) |name| std.mem.eql(u8, name, "main") else false;
        if (env.annotated_return) |ar| {
            if (!in_main and !ir.allowsError(ar)) {
                const d = try ownDisplay(state, ar);
                return compiler_errors.compileFailFmt(state, "Cannot use '?' here: enclosing function return type '{s}' does not allow error", .{d});
            }
        }
    }
    return try ir.unwrapError(ta, inner);
}

/// `x.?` — assertion unwrap of an optional. The payload type is the single
/// non-`null` arm of the union; the runtime traps when the value is `null`.
fn inferUnwrapExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, u: ast.UnwrapExpr) TypecheckError!ir.Type {
    const inner = try inferExpr(state, env, ta, u.expression);
    if (ir.involvesUnknown(inner)) return ir.TUnknown;
    switch (ir.peelDefined(inner)) {
        .union_ => |arms| {
            var payload: ?ir.Type = null;
            var extra = false;
            for (arms) |arm| {
                if (arm == .null) continue;
                if (payload == null) payload = arm else extra = true;
            }
            if (payload != null and !extra) return payload.?;
        },
        else => {},
    }
    const d = try ownDisplay(state, inner);
    return compiler_errors.compileFailFmt(state, "'.?' operator used on non-optional type '{s}'", .{d});
}

fn inferAssignmentExpr(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, a: ast.Assignment) TypecheckError!ir.Type {
    const val_rec = try inferExprRec(state, env, ta, a.right);
    if (!val_rec.ok) return ir.TUnknown;
    const val = val_rec.ty;
    var assigned_ty = val;
    try rejectTypeValue(state, val, "an assigned value");
    if (a.left.* == .primary) {
        if (env.isConstBinding(a.left.primary.name)) {
            return compiler_errors.compileFailFmt(state, "Cannot reassign to constant variable '{s}'", .{a.left.primary.name});
        }
        // Against the *declared* type: a narrowed branch may re-widen
        // the variable (`x = null` inside `if (x != null)`).
        if (env.lookupDeclared(a.left.primary.name)) |existing| {
            try requireAssignFrom(state, val, existing, "assignment", a.right);
            if (ir.unionContainsEscapingFunc(existing)) {
                try validateEscapingTaskArg(state, env, a.right, val);
            }
            assigned_ty = existing;
        } else if (state.externDefByName(a.left.primary.name)) |ext| {
            if (ext.kind == .data) {
                const target = try externCTypeToIr(ta, ext.data_type.?);
                try requireAssignFrom(state, val, target, "assignment to extern data symbol", a.right);
                try recordExprType(state, a.left, target);
                assigned_ty = target;
            }
        }
    } else if (a.left.* == .member) {
        const mem = a.left.member;
        // A function/block local shadows any module-level const
        // with the same name (incl. consts of other modules).
        if (env.anyConstPlaceRoot(mem.object)) |obj_name| {
            return compiler_errors.compileFailFmt(state, "Cannot mutate field of constant '{s}'", .{obj_name});
        }
        const obj_rec = try inferExprRec(state, env, ta, mem.object);
        if (!obj_rec.ok) return ir.TUnknown;
        const obj = obj_rec.ty;
        if (mem.property.* == .primary) {
            var field_obj = obj;
            if (field_obj == .defined) field_obj = field_obj.defined.underlying.*;
            if (field_obj == .tuple) {
                if (std.fmt.parseInt(i64, mem.property.primary.name, 10)) |ci| {
                    if (ci < 0 or ci >= field_obj.tuple.len) {
                        return compiler_errors.compileFailFmt(state, "Tuple field .{s} out of range (len {d})", .{ mem.property.primary.name, field_obj.tuple.len });
                    }
                    try requireAssignFrom(state, val, field_obj.tuple[@intCast(ci)], "assignment to tuple field", a.right);
                    if (ir.unionContainsEscapingFunc(field_obj.tuple[@intCast(ci)])) {
                        try validateEscapingTaskArg(state, env, a.right, val);
                    }
                    assigned_ty = field_obj.tuple[@intCast(ci)];
                } else |_| {
                    return compiler_errors.compileFailFmt(state, "Tuple fields are numeric (.0, .1, …), got '.{s}'", .{mem.property.primary.name});
                }
            } else if (field_obj == .array) {
                if (std.fmt.parseInt(i64, mem.property.primary.name, 10) catch null) |ci| {
                    if (field_obj.array.length) |alen| {
                        if (ci < 0 or ci >= @as(i64, @intCast(alen))) {
                            return compiler_errors.compileFailFmt(state, "Tuple field .{s} out of range (len {d})", .{ mem.property.primary.name, alen });
                        }
                    }
                    try requireAssignFrom(state, val, field_obj.array.elem.*, "assignment to array element", a.right);
                    if (ir.unionContainsEscapingFunc(field_obj.array.elem.*)) {
                        try validateEscapingTaskArg(state, env, a.right, val);
                    }
                    assigned_ty = field_obj.array.elem.*;
                } else {
                    return compiler_errors.compileFailFmt(state, "Array fields are numeric (.0, .1, …), got '.{s}'", .{mem.property.primary.name});
                }
            } else if (ir.structIdOf(obj)) |sid| {
                const sname = state.declName(sid);
                if (std.mem.startsWith(u8, sname, "module:")) {
                    const mod_path = sname["module:".len..];
                    const mod_display = if (mem.object.* == .primary) mem.object.primary.name else mod_path;
                    if (!path.moduleMemberIsExported(state, mod_path, mem.property.primary.name)) {
                        return compiler_errors.compileFailFmt(state, "'{s}' has no export '{s}'", .{ mod_display, mem.property.primary.name });
                    }
                    // A module may write another module's exported *mutable*
                    // global (`internal.defaultOutput = bridge`); everything
                    // else reachable through the namespace is read-only.
                    if (path.moduleMemberIsMutableGlobal(state, mod_path, mem.property.primary.name) or
                        path.moduleMemberIsExternData(state, mod_path, mem.property.primary.name))
                    {
                        if (try resolveModuleMemberType(state, ta, mod_path, mem.property.primary.name)) |mt| {
                            try recordExprType(state, a.left, mt);
                            try requireAssignFrom(state, val, mt, "assignment to field", a.right);
                            if (ir.unionContainsEscapingFunc(mt)) {
                                try validateEscapingTaskArg(state, env, a.right, val);
                            }
                            assigned_ty = mt;
                        }
                        return assigned_ty;
                    }
                    return compiler_errors.compileFailFmt(
                        state,
                        "Cannot assign to member '{s}' of imported module '{s}'",
                        .{ mem.property.primary.name, mod_path },
                    );
                }
                if (from_ast.lookupStruct(state, sname)) |def| {
                    if (def.types.get(mem.property.primary.name) == null) {
                        compiler_errors.compileFailFmt(
                            state,
                            "Field '{s}' does not exist on '{s}'",
                            .{ mem.property.primary.name, ir.cleanTypeName(sname) },
                        ) catch {};
                        noteStructDecl(state, sname, "struct '{s}' is declared here", .{ir.cleanTypeName(sname)});
                        return error.CompileError;
                    }
                    try checkStructFieldVisibility(state, &def, mem.property.primary.name, env);
                    if (def.field_metadata.get(mem.property.primary.name)) |meta| {
                        if (meta.is_readonly) {
                            return compiler_errors.compileFailFmt(
                                state,
                                "Cannot assign to readonly field '{s}'",
                                .{mem.property.primary.name},
                            );
                        }
                    }
                }
                const ft = try fieldTypeFromStruct(state, ta, sname, mem.property.primary.name);
                // Record the field type on the member node so editor
                // features (hover) can resolve assignment targets.
                try recordExprType(state, a.left, ft);
                requireAssignFrom(state, val, ft, "assignment to field", a.right) catch |err| {
                    noteFieldTypeDecl(state, sname, mem.property.primary.name, ft);
                    return err;
                };
                if (ir.unionContainsEscapingFunc(ft)) {
                    try validateEscapingTaskArg(state, env, a.right, val);
                }
                assigned_ty = ft;
            } else if (ir.shapeFieldsOf(obj)) |shape_fields| {
                var ft: ?ir.Type = null;
                for (shape_fields) |sf| {
                    if (std.mem.eql(u8, sf.name, mem.property.primary.name)) {
                        ft = sf.ty;
                        break;
                    }
                }
                const field_type = ft orelse {
                    const d = try ownDisplay(state, obj);
                    return compiler_errors.compileFailFmt(
                        state,
                        "Field '{s}' does not exist on '{s}'",
                        .{ mem.property.primary.name, d },
                    );
                };
                try recordExprType(state, a.left, field_type);
                try requireAssignFrom(state, val, field_type, "assignment to field", a.right);
                if (ir.unionContainsEscapingFunc(field_type)) {
                    try validateEscapingTaskArg(state, env, a.right, val);
                }
                assigned_ty = field_type;
            } else {
                if (field_obj != .unknown) {
                    const d = try ownDisplay(state, obj);
                    return compiler_errors.compileFailFmt(state, "Cannot assign field '{s}' on type '{s}'", .{ mem.property.primary.name, d });
                }
            }
        }
    } else if (a.left.* == .index) {
        if (a.left.index.is_slice) {
            return compiler_errors.compileFailFmt(state, "Cannot assign to a slice view", .{});
        }
        if (env.anyConstPlaceRoot(a.left.index.object)) |obj_name| {
            return compiler_errors.compileFailFmt(state, "Cannot mutate elements of constant '{s}'", .{obj_name});
        }
        const obj_t = ir.peelForIndex(try inferExpr(state, env, ta, a.left.index.object));
        const start_node = a.left.index.index orelse {
            return compiler_errors.compileFailFmt(state, "Expected index expression", .{});
        };
        const i = try inferExpr(state, env, ta, start_node);
        if (!ir.involvesUnknown(i)) try requireAssignFrom(state, i, ir.TInt, "index", start_node);
        if (obj_t == .array) {
            if (obj_t.array.is_const) {
                return compiler_errors.compileFailFmt(state, "Cannot mutate elements of a constant slice", .{});
            }
            // Record the element type on the index node so editor features
            // (hover) and codegen can resolve the assignment target.
            try recordExprType(state, a.left, obj_t.array.elem.*);
            try requireAssignFrom(state, val, obj_t.array.elem.*, "assignment to index", a.right);
            if (ir.unionContainsEscapingFunc(obj_t.array.elem.*)) {
                try validateEscapingTaskArg(state, env, a.right, val);
            }
            assigned_ty = obj_t.array.elem.*;
        } else if (obj_t == .tuple) {
            if (try constIntIndex(start_node)) |ci| {
                if (ci < 0 or ci >= obj_t.tuple.len) {
                    return compiler_errors.compileFailFmt(state, "Tuple index {d} out of range (len {d})", .{ ci, obj_t.tuple.len });
                }
                const elem_t = obj_t.tuple[@intCast(ci)];
                try recordExprType(state, a.left, elem_t);
                try requireAssignFrom(state, val, elem_t, "assignment to tuple index", a.right);
                if (ir.unionContainsEscapingFunc(elem_t)) {
                    try validateEscapingTaskArg(state, env, a.right, val);
                }
                assigned_ty = elem_t;
            }
        }
    } else if (a.left.* == .unary and std.mem.eql(u8, a.left.unary.operator, "*")) {
        const ptr_t = try inferExpr(state, env, ta, a.left.unary.arg);
        if (!ir.involvesUnknown(ptr_t)) {
            const peeled = ir.peelDefined(ptr_t);
            if (peeled != .ptr) {
                const d = try ownDisplay(state, ptr_t);
                return compiler_errors.compileFailFmt(state, "Cannot dereference non-pointer type '{s}'", .{d});
            }
            const pointee = peeled.ptr.*;
            try recordExprType(state, a.left, pointee);
            try requireAssignFrom(state, val, pointee, "assignment through pointer", a.right);
            if (ir.unionContainsEscapingFunc(pointee)) {
                try validateEscapingTaskArg(state, env, a.right, val);
            }
            assigned_ty = pointee;
        }
    }
    return assigned_ty;
}

fn inferBlockExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, b: ast.Block) TypecheckError!ir.Type {
    try env.pushScope();
    defer env.popScope();
    if (b.label) |lab| try env.pushLabel(.{ .name = lab, .kind = .block });
    defer {
        if (b.label != null) env.popLabel();
    }
    var last: ir.Type = ir.TUnknown;
    for (b.statements) |s| {
        last = (try checkStmt(state, env, ta, s)) orelse ir.TUnknown;
    }
    if (b.label != null) {
        return try joinBreakTypes(state, env, ta, node);
    }
    return last;
}

/// Fold an `@if` condition that is known at compile time: boolean literals,
/// `!` / `&&` / `||`, type comparisons already recorded in `type_eq_folds`, and
/// any condition whose value constant-evaluates (`@const` globals, imported
/// constants, enum variants, constant arithmetic).
/// Returns null when the condition still depends on runtime values.
fn foldComptimeIfCond(state: *state_mod.CompilerState, env: *const Env, node: *ast.Node) ?bool {
    switch (node.*) {
        .literal => |l| {
            if (l.literal_type != .boolean) return null;
            return std.mem.eql(u8, l.value, "true");
        },
        .unary => |u| {
            if (!std.mem.eql(u8, u.operator, "!")) return null;
            const v = foldComptimeIfCond(state, env, u.arg) orelse return null;
            return !v;
        },
        .binary => |b| {
            if (std.mem.eql(u8, b.operator, "||") or std.mem.eql(u8, b.operator, "&&")) {
                const l = foldComptimeIfCond(state, env, b.left) orelse return null;
                const r = foldComptimeIfCond(state, env, b.right) orelse return null;
                return if (std.mem.eql(u8, b.operator, "||")) (l or r) else (l and r);
            }
            if (std.mem.eql(u8, b.operator, "==") or std.mem.eql(u8, b.operator, "!=")) {
                if (state.type_eq_folds.get(b.left)) |eq| return eq;
            }
        },
        else => {},
    }
    return constTruthy(state, env, node);
}

/// Fold a condition whose value is a compile-time constant.
///
/// `const_values` is keyed by module-level declaration name, so a local binding
/// that shadows a module constant would fold to the wrong value. Bail out
/// whenever the expression mentions one; expressions that are merely runtime
/// values evaluate to null and stay dynamic.
fn constTruthy(state: *state_mod.CompilerState, env: *const Env, node: *ast.Node) ?bool {
    if (exprRefsLocalBinding(env, node)) return null;
    const value = (const_eval.evalExpr(state, null, node) catch return null) orelse return null;
    return value.isTruthy();
}

/// Conservative "no compile-time fold" walk: true when `node` mentions a local
/// binding (which shadows same-named module constants) or uses a shape the
/// constant evaluator does not model.
fn exprRefsLocalBinding(env: *const Env, node: *const ast.Node) bool {
    return switch (node.*) {
        .literal => false,
        .primary => |p| (p.kind == .identifier or p.kind == .register) and env.isLocalBinding(p.name),
        .binary => |b| exprRefsLocalBinding(env, b.left) or exprRefsLocalBinding(env, b.right),
        .unary => |u| exprRefsLocalBinding(env, u.arg),
        .member => |m| exprRefsLocalBinding(env, m.object),
        .index => |ix| exprRefsLocalBinding(env, ix.object) or
            (if (ix.index) |i| exprRefsLocalBinding(env, i) else false) or
            (if (ix.end) |e| exprRefsLocalBinding(env, e) else false),
        .call => |c| blk: {
            if (exprRefsLocalBinding(env, c.callee)) break :blk true;
            for (c.args) |arg| if (exprRefsLocalBinding(env, arg)) break :blk true;
            break :blk false;
        },
        .array_literal => |al| blk: {
            for (al.elements) |e| if (exprRefsLocalBinding(env, e)) break :blk true;
            break :blk false;
        },
        .struct_init => |si| blk: {
            for (si.fields) |f| if (exprRefsLocalBinding(env, f.value)) break :blk true;
            break :blk false;
        },
        .comptime_expr => |ce| exprRefsLocalBinding(env, ce.expr),
        else => true,
    };
}

/// Select the `@switch` prong that a compile-time constant scrutinee takes.
/// Returns null (leave the switch dynamic) when the scrutinee or any pattern is
/// not constant, when a local shadows a module constant, or when no prong
/// matches.
fn foldComptimeSwitch(state: *state_mod.CompilerState, env: *const Env, sw: ast.Switch) ?usize {
    if (exprRefsLocalBinding(env, sw.condition)) return null;
    const cond = (const_eval.evalExpr(state, null, sw.condition) catch return null) orelse return null;
    switch (cond) {
        .null, .bool, .i64, .string, .enum_variant => {},
        else => return null,
    }
    for (sw.prongs, 0..) |prong, i| {
        if (prong.is_else) return i;
        for (prong.patterns) |pat| {
            if (exprRefsLocalBinding(env, pat)) return null;
            const pv = (const_eval.evalExpr(state, null, pat) catch return null) orelse return null;
            if (const_eval.constValueEql(cond, pv)) return i;
        }
    }
    return null;
}

fn inferIfExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, i: ast.If) TypecheckError!ir.Type {
    const cond_t = try inferExpr(state, env, ta, i.condition);
    try env.pushScope();
    defer env.popScope();
    if (i.label) |lab| try env.pushLabel(.{ .name = lab, .kind = .if_ });
    defer {
        if (i.label != null) env.popLabel();
    }
    // `@if (@isError(x))` — then-arm narrows `x` to `error`; else-arm to the
    // success payload. Each arm gets its own scope so the error narrowing does
    // not leak into `@else` (that made `return x` in the success arm type as
    // bare `error`).
    const err_narrow = isErrorNarrowName(i.condition);
    var success_narrow: ?ir.Type = null;
    if (err_narrow) |ename| {
        if (env.lookup(ename)) |cur| {
            const peeled_cur = ir.peelDefined(cur);
            if (ir.isErrorUnion(peeled_cur)) {
                success_narrow = try ir.unwrapError(ta, peeled_cur);
            }
        }
    }
    if (i.pipe_value) |pv| {
        if (pv.* != .primary) return compiler_errors.compileFailFmt(state, "@if capture must be an identifier", .{});
        const peeled = ir.peelDefined(cond_t);
        if (ir.optionalPayload(peeled)) |opt| {
            try env.define(pv.primary.name, opt);
        } else if (ir.isErrorUnion(peeled)) {
            // `?T | E` is stored as a flat `T | null | E` union; unwrap error
            // first, then peel the optional so the capture is `T` (else covers
            // both null and the error arms).
            var unwrapped = try ir.unwrapError(ta, peeled);
            if (ir.optionalPayload(ir.peelDefined(unwrapped))) |opt| {
                unwrapped = opt;
            }
            try env.define(pv.primary.name, unwrapped);
        } else if (state.strict) {
            const disp = try ownDisplay(state, cond_t);
            return compiler_errors.compileFailFmt(state, "Cannot capture from a non-container type '{s}'; @if capture requires an optional '?T' or an error union", .{disp});
        } else {
            const unwrapped = cond_t;
            try env.define(pv.primary.name, unwrapped);
        }
    } else if (state.strict) {
        if (!ir.isSubtype(ir.peelDefined(cond_t), ir.TBool)) {
            const disp = try ownDisplay(state, cond_t);
            return compiler_errors.compileFailFmt(state, "Condition of @if must be boolean ('bool' or 'u1'), got '{s}'; did you mean 'x != 0'?", .{disp});
        }
    }

    // Specialize on compile-time conditions (`K == i64`, etc.): only the live
    // arm is typechecked, matching type-function `@if` folding.
    const folded = if (i.pipe_value == null) foldComptimeIfCond(state, env, i.condition) else null;
    if (folded) |go| {
        try state.comptime_if_folds.put(node, go);
        if (go) {
            try env.pushScope();
            defer env.popScope();
            if (err_narrow) |ename| try env.define(ename, ir.TError);
            _ = try inferExpr(state, env, ta, i.body);
        } else if (i.else_body) |e| {
            try env.pushScope();
            defer env.popScope();
            if (err_narrow) |ename| {
                if (success_narrow) |st| try env.define(ename, st);
            }
            _ = try inferExpr(state, env, ta, e);
        }
    } else {
        try env.pushScope();
        if (err_narrow) |ename| try env.define(ename, ir.TError);
        _ = try inferExpr(state, env, ta, i.body);
        env.popScope();
        if (i.else_body) |e| {
            try env.pushScope();
            if (err_narrow) |ename| {
                if (success_narrow) |st| try env.define(ename, st);
            }
            _ = try inferExpr(state, env, ta, e);
            env.popScope();
        }
    }
    // Value-producing if (has else) joins break payloads.
    if (i.else_body != null) {
        return try joinBreakTypes(state, env, ta, node);
    }
    return ir.TUnknown;
}

fn inferSwitchExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, sw: ast.Switch) TypecheckError!ir.Type {
    const cond_t = try inferExpr(state, env, ta, sw.condition);
    if (sw.label) |lab| try env.pushLabel(.{ .name = lab, .kind = .switch_, .cond_type = cond_t });
    defer {
        if (sw.label != null) env.popLabel();
    }
    // Narrow subject when switching on `e.kind` for a discrim struct union.
    var narrow = try kindSwitchNarrowing(state, ta, env, sw.condition);
    defer if (narrow) |*n| n.map.deinit();

    // Comptime-specialized `@switch`: only the matching prong is typechecked.
    // Discriminated-union `kind` switches keep their narrowing pass, so those
    // stay dynamic.
    const folded: ?usize = if (narrow == null) foldComptimeSwitch(state, env, sw) else null;
    if (folded) |idx| try state.comptime_switch_folds.put(node, idx);

    var covered = std.StringHashMap(void).init(ta.allocator);
    defer covered.deinit();
    if (narrow) |n| {
        for (sw.prongs) |prong| {
            if (prong.is_else) continue;
            for (prong.patterns) |pat| {
                if (resolveSwitchVariant(state, pat, n.enum_name)) |vname| {
                    try covered.put(vname, {});
                }
            }
        }
    }

    // Join break payloads while still narrowed (do not re-walk after scopes pop).
    var acc: ?ir.Type = null;
    for (sw.prongs, 0..) |prong, pi| {
        for (prong.patterns) |pat| _ = try inferExpr(state, env, ta, pat);
        // Dead prongs of a folded switch still have their patterns checked
        // (typos must not hide), but their bodies are never analysed.
        if (folded) |live| {
            if (live != pi) continue;
        }
        try env.pushScope();
        defer env.popScope();
        if (narrow) |n| {
            if (prong.is_else) {
                if (try remainingNarrowType(state, ta, n, &covered)) |rt| {
                    try env.define(n.subject, rt);
                }
            } else if (prong.patterns.len == 1) {
                if (resolveSwitchVariant(state, prong.patterns[0], n.enum_name)) |vname| {
                    if (n.map.get(vname)) |sname| {
                        try env.define(n.subject, .{ .struct_ = try state.structDeclId(sname) });
                    }
                }
            }
        }
        _ = try inferExpr(state, env, ta, prong.body);
        try walkBreakValues(state, env, ta, prong.body, &acc, false);
    }
    return acc orelse ir.TUnknown;
}

fn inferForExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, f: ast.For) TypecheckError!ir.Type {
    const expr_type = try inferExpr(state, env, ta, f.expr);
    try env.pushScope();
    defer env.popScope();
    if (f.label) |lab| try env.pushLabel(.{ .name = lab, .kind = .loop });
    defer {
        if (f.label != null) env.popLabel();
    }
    if (f.captures.len > 0) {
        if (f.expr.* == .binary and std.mem.eql(u8, f.expr.binary.operator, "..")) {
            if (f.captures.len > 1) return compiler_errors.compileFailFmt(state, "Range loop only supports 1 capture", .{});
            for (f.captures) |cap| try env.define(cap.name, ir.TInt);
        } else if (ir.isByteSlice(expr_type) or expr_type == .array or ir.isString(expr_type)) {
            if (f.captures.len > 2) return compiler_errors.compileFailFmt(state, "Loop supports at most 2 captures", .{});
            const elem_type = if (expr_type == .array) expr_type.array.elem.* else ir.TU8;
            try env.define(f.captures[0].name, elem_type);
            if (f.captures.len > 1) {
                try env.define(f.captures[1].name, ir.TInt);
            }
        } else if (ir.involvesUnknown(expr_type)) {
            // It might be a loop over an unknown optional payload or unknown array.
            // We assume it's valid and bind `unknown`.
            if (f.captures.len > 2) return compiler_errors.compileFailFmt(state, "Loop supports at most 2 captures", .{});
            if (f.captures.len > 0) try env.define(f.captures[0].name, ir.TUnknown);
            if (f.captures.len > 1) try env.define(f.captures[1].name, ir.TUnknown);
        } else if (ir.optionalPayload(expr_type)) |payload| {
            if (f.captures.len > 1) return compiler_errors.compileFailFmt(state, "Optional while-loop only supports 1 capture", .{});
            try state.for_is_cond.put(&node.for_expr, {});
            try env.define(f.captures[0].name, payload);
        } else {
            return compiler_errors.compileFailFmt(state, "Cannot iterate over type '{any}'", .{ir.typeTag(expr_type).?});
        }
    } else if (!(f.expr.* == .binary and std.mem.eql(u8, f.expr.binary.operator, ".."))) {
        // Condition loop `@for (cond) { … }` — same invariant as `@if`:
        // the condition must be a real boolean, no truthiness coercion.
        if (state.strict and !ir.isSubtype(ir.peelDefined(expr_type), ir.TBool)) {
            const disp = try ownDisplay(state, expr_type);
            return compiler_errors.compileFailFmt(state, "Condition of @for must be boolean ('bool' or 'u1'), got '{s}'; did you mean 'i < n'?", .{disp});
        }
    }
    _ = try inferExpr(state, env, ta, f.body);
    return ir.TUnknown;
}

fn inferBreakExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, br: ast.Break) TypecheckError!ir.Type {
    if (br.value) |v| return try inferExpr(state, env, ta, v);
    return ir.TUnknown;
}

fn inferComptimeExprType(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, ce: ast.ComptimeExpr) TypecheckError!ir.Type {
    if (ce.expr.* == .block) {
        try env.pushScope();
        defer env.popScope();
        for (ce.expr.block.statements) |s| _ = try checkStmt(state, env, ta, s);
    }

    if (const_eval.evalExpr(state, null, ce.expr) catch null) |cval| {
        try state.comptime_node_values.put(node, cval);
        const ty = (typeOfConstValue(state, ta, cval) catch ir.TUnknown);
        if (ty != .unknown) return ty;
    }

    if (ce.expr.* == .block) {
        return try joinComptimeTypes(state, env, ta, ce.expr);
    }
    return try inferExpr(state, env, ta, ce.expr);
}

/// `T == U` / `T != U` on types: both sides must be types; folded at compile time.
fn checkTypeComparison(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, b: ast.Binary) TypecheckError!void {
    const sides = [_]*ast.Node{ b.left, b.right };
    var denoted: [2]ir.Type = undefined;
    for (sides, 0..) |side, i| {
        if (!intrinsics.isTypeValueNode(state, env, side)) {
            const other = try inferExpr(state, env, ta, side);
            const d = try ownDisplay(state, other);
            return compiler_errors.compileFailFmt(state, "Cannot compare 'type' with a value of type '{s}'", .{d});
        }
        denoted[i] = try intrinsics.denotedType(state, env, ta, side);
        if (ir.involvesUnknown(denoted[i])) {
            return compiler_errors.compileFailFmt(state, "Cannot compare types: the operand's static type is unknown (add a type annotation)", .{});
        }
    }
    const same = typeIdentical(denoted[0], denoted[1]);
    try state.type_eq_folds.put(b.left, if (std.mem.eql(u8, b.operator, "==")) same else !same);
}

/// Type identity for `==` on types: distinct `@type` names compare nominally.
fn typeIdentical(a: ir.Type, b: ir.Type) bool {
    if (a == .defined or b == .defined) {
        return a == .defined and b == .defined and a.defined.decl == b.defined.decl;
    }
    return ir.typeEquals(a, b);
}

/// `type` values exist only at compile time; reject them in runtime slots.
fn rejectTypeValue(state: *state_mod.CompilerState, t: ir.Type, what: []const u8) TypecheckError!void {
    if (t != .type_) return;
    return compiler_errors.compileFailFmt(state, "Cannot use a 'type' value as {s}; types exist only at compile time (name a type with '@alias')", .{what});
}

const FreeVarScanner = struct {
    env: *const Env,
    base_depth: usize,
    local_names: std.StringHashMap(void),
    captures: *std.ArrayList(state_mod.ClosureCapture),
    ta: ir.TypeAlloc,

    fn scan(self: *FreeVarScanner, node: *ast.Node) TypecheckError!void {
        switch (node.*) {
            .primary => |p| {
                if (p.kind == .identifier or p.kind == .register) {
                    try self.checkRef(p.name, false);
                }
            },
            .declaration => |d| {
                try self.scan(d.value);
                try self.local_names.put(d.name, {});
            },
            .assignment => |a| {
                if (placeRoot(a.left)) |root_name| {
                    try self.checkRef(root_name, true);
                }
                try self.scan(a.left);
                try self.scan(a.right);
            },
            .unary => |u| {
                if (std.mem.eql(u8, u.operator, "&")) {
                    if (placeRoot(u.arg)) |root_name| {
                        try self.checkRef(root_name, true);
                    }
                }
                try self.scan(u.arg);
            },
            .binary => |b| {
                try self.scan(b.left);
                try self.scan(b.right);
            },
            .call => |c| {
                try self.scan(c.callee);
                for (c.args) |arg| try self.scan(arg);
            },
            .member => |m| {
                try self.scan(m.object);
                if (m.property.* != .primary) try self.scan(m.property);
            },
            .index => |ix| {
                try self.scan(ix.object);
                if (ix.index) |i| try self.scan(i);
                if (ix.end) |e| try self.scan(e);
            },
            .array_literal => |al| {
                for (al.elements) |el| try self.scan(el);
            },
            .struct_init => |si| {
                if (si.type_expr) |te| try self.scan(te);
                for (si.fields) |f| try self.scan(f.value);
            },
            .block => |b| {
                for (b.statements) |s| try self.scan(s);
            },
            .if_expr => |ife| {
                try self.scan(ife.condition);
                if (ife.pipe_value) |pv| {
                    if (pv.* == .primary) try self.local_names.put(pv.primary.name, {});
                }
                try self.scan(ife.body);
                if (ife.else_body) |eb| try self.scan(eb);
            },
            .for_expr => |fe| {
                try self.scan(fe.expr);
                for (fe.captures) |cap| {
                    try self.local_names.put(cap.name, {});
                }
                try self.scan(fe.body);
            },
            .switch_expr => |swe| {
                try self.scan(swe.condition);
                for (swe.prongs) |prong| {
                    try self.scan(prong.body);
                }
            },
            .return_expr => |r| {
                if (r.return_value) |rv| try self.scan(rv);
            },
            .break_expr => |br| {
                if (br.value) |bv| try self.scan(bv);
            },
            .continue_expr => |c| {
                if (c.value) |cv| try self.scan(cv);
            },
            .defer_stmt => |d| try self.scan(d.body),
            .try_expr => |t| try self.scan(t.expression),
            .unwrap_expr => |u| try self.scan(u.expression),
            .error_expr => |e| {
                for (e.args) |a| try self.scan(a);
            },
            .comptime_expr => |ce| try self.scan(ce.expr),
            .function_decl => |f_inner| {
                try self.scan(f_inner.body);
            },
            else => {},
        }
    }

    fn checkRef(self: *FreeVarScanner, name: []const u8, is_mutation: bool) TypecheckError!void {
        if (self.local_names.contains(name)) return;
        if (self.env.lookupBelow(name, self.base_depth)) |t| {
            for (self.captures.items) |*existing| {
                if (std.mem.eql(u8, existing.name, name)) {
                    if (is_mutation) existing.is_mutated = true;
                    return;
                }
            }
            try self.captures.append(self.ta.allocator, .{
                .name = name,
                .ir_type = t,
                .is_mutated = is_mutation,
            });
        }
    }
};

fn collectFreeVariables(
    env: *const Env,
    base_depth: usize,
    body: *ast.Node,
    params: []const ast.Param,
    captures: *std.ArrayList(state_mod.ClosureCapture),
    ta: ir.TypeAlloc,
) TypecheckError!void {
    var scanner = FreeVarScanner{
        .env = env,
        .base_depth = base_depth,
        .local_names = std.StringHashMap(void).init(ta.allocator),
        .captures = captures,
        .ta = ta,
    };
    defer scanner.local_names.deinit();

    for (params) |p| {
        try scanner.local_names.put(p.name, {});
    }

    try scanner.scan(body);
}

fn inferFunctionDeclExpr(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    node: *ast.Node,
    f: *ast.FunctionDecl,
) TypecheckError!ir.Type {
    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => &[_]ast.Param{},
    };
    const is_variadic = switch (f.params.*) {
        .params => |p| p.is_variadic,
        else => false,
    };

    var params_buf: std.ArrayList(ir.Type) = .empty;
    defer params_buf.deinit(ta.allocator);
    var param_is_optional_buf: std.ArrayList(bool) = .empty;
    defer param_is_optional_buf.deinit(ta.allocator);
    for (plist, 0..) |pnode, i| {
        var t: ir.Type = ir.TUnknown;
        if (pnode.type_annotation) |ann| {
            noteDiag(state, ann);
            t = try from_ast.typeFromAst(ann, state, ta);
        } else if (state.strict) {
            return compiler_errors.compileFailFmt(
                state,
                "Parameter '{s}' of closure must have an explicit type annotation in strict mode",
                .{pnode.name},
            );
        }
        if (is_variadic and i == plist.len - 1) {
            const elem = if (t == .array) t.array.elem.* else (if (t == .unknown) ir.TUnknown else t);
            t = try ta.arrayType(elem, null, true);
        }
        if (pnode.is_optional) {
            t = try ta.unionType(&.{ t, ir.TNull });
        }
        try param_is_optional_buf.append(ta.allocator, pnode.is_optional);
        try params_buf.append(ta.allocator, t);
    }

    const annotated_ret: ?ir.Type = if (f.return_type) |rt|
        try from_ast.typeFromAst(rt, state, ta)
    else
        null;

    const base_depth = env.locals.items.len;

    var captures_list = std.ArrayList(state_mod.ClosureCapture).empty;
    defer captures_list.deinit(ta.allocator);

    try collectFreeVariables(env, base_depth, f.body, plist, &captures_list, ta);

    try env.pushScope();
    defer env.popScope();

    for (plist, 0..) |pnode, i| {
        try env.define(pnode.name, params_buf.items[i]);
    }

    const closure_id = state.closure_counter;
    state.closure_counter += 1;

    const prev_in_func = env.in_function;
    const prev_annotated = env.annotated_return;
    const prev_expected = env.expected_return;
    const prev_closure = env.current_closure;
    env.in_function = true;
    env.annotated_return = annotated_ret;
    env.expected_return = annotated_ret;
    env.current_closure = closure_id;
    defer {
        env.in_function = prev_in_func;
        env.annotated_return = prev_annotated;
        env.expected_return = prev_expected;
        env.current_closure = prev_closure;
    }

    var inferred_ret: ir.Type = ir.TVoid;
    var has_return = false;
    const block = switch (f.body.*) {
        .block => |b| b,
        else => return compiler_errors.compileFailFmt(state, "Function body must be a block", .{}),
    };

    for (block.statements) |s| {
        if (try checkStmt(state, env, ta, s)) |stmt_ret| {
            if (s.* == .return_expr) {
                has_return = true;
                inferred_ret = stmt_ret;
            }
        }
    }

    const final_ret: ir.Type = if (annotated_ret) |ar|
        ar
    else if (has_return)
        inferred_ret
    else
        ir.TVoid;

    const closure_name = if (f.name.len > 0)
        try std.fmt.allocPrint(ta.allocator, "{s}_{d}", .{ f.name, closure_id })
    else
        try std.fmt.allocPrint(ta.allocator, "__closure_{d}", .{closure_id});

    const captures_duped = try ta.allocator.dupe(state_mod.ClosureCapture, captures_list.items);
    const params_duped = try ta.allocator.dupe(ir.Type, params_buf.items);

    const info = state_mod.ClosureInfo{
        .id = closure_id,
        .name = closure_name,
        .captures = captures_duped,
        .ret_ir = final_ret,
        .param_irs = params_duped,
        .node = node,
        .escapes = false,
        .enclosing_fn = env.current_fn,
    };
    try state.closures.put(node, info);

    if (prev_closure) |parent_cid| {
        var it = state.closures.valueIterator();
        while (it.next()) |parent_info| {
            if (parent_info.id == parent_cid) {
                try parent_info.child_closure_ids.append(state.allocator, closure_id);
                break;
            }
        }
    } else if (env.current_fn) |fn_name| {
        if (state.funcDefPtrByName(fn_name)) |def| {
            try def.closure_ids.append(state.allocator, closure_id);
        }
    } else {
        try state.top_level_closure_ids.append(state.allocator, closure_id);
    }

    const func_type = try ta.funcType(params_duped, final_ret, is_variadic, param_is_optional_buf.items);
    try recordExprType(state, node, func_type);
    return func_type;
}

/// Fill in a hoisted local typedef whose RHS contains type-returning calls.
fn resolveLocalTypeDecl(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, td: *const ast.TypeDecl) TypecheckError!void {
    const entry = state.typedefDefPtrByName(td.name) orelse return;
    if (entry.ir) |known| {
        if (known != .unknown) return;
    }
    if (!from_ast.typeNodeHasCall(td.type_expr)) return;
    try intrinsics.resolveTypeExprs(state, env, ta, td.type_expr);
    const disp = (try from_ast.typeAstToDisplayQualified(td.type_expr, state)) orelse return;
    entry.underlying = disp;
    entry.ir = try from_ast.typeFromAst(td.type_expr, state, ta);
    if (disp.len > 0 and disp[0] == '{' and !std.mem.eql(u8, disp, td.name)) {
        try from_ast.ensureShapeLayoutFromDisplayAs(state, disp, td.name);
    }
}

fn joinBreakTypes(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!ir.Type {
    var acc: ?ir.Type = null;
    try walkBreakValues(state, env, ta, node, &acc, false);
    return acc orelse ir.TUnknown;
}

/// Like `joinBreakTypes`, but a `@comptime` block also yields its value via
/// `return`, so those payloads participate in the join too.
fn joinComptimeTypes(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!ir.Type {
    var acc: ?ir.Type = null;
    try walkBreakValues(state, env, ta, node, &acc, true);
    if (acc == null and node.* == .block and node.block.statements.len > 0) {
        const last_stmt = node.block.statements[node.block.statements.len - 1];
        acc = inferExpr(state, env, ta, last_stmt) catch null;
    }
    return acc orelse ir.TUnknown;
}

/// Merge a produced value type into the running `acc`, widening to `unknown` on
/// an irreconcilable conflict and to a union when one side is `null`.
fn mergeResultType(ta: ir.TypeAlloc, acc: *?ir.Type, t: ir.Type) !void {
    if (acc.*) |cur| {
        if (ir.isUntypedNumeric(cur) or ir.isUntypedNumeric(t)) {
            if (ir.isUntypedNumeric(cur) and ir.isUntypedNumeric(t)) {
                acc.* = if (cur == .untyped_float or t == .untyped_float) ir.TUntypedFloat else ir.TUntypedInt;
                return;
            }
            if (ir.isUntypedNumeric(cur) and ir.widthOf(ir.peelDefined(t)) != null) {
                if (cur == .untyped_int or ir.isFloat(t)) {
                    acc.* = t;
                    return;
                }
            }
            if (ir.isUntypedNumeric(t) and ir.widthOf(ir.peelDefined(cur)) != null) {
                if (t == .untyped_int or ir.isFloat(cur)) {
                    acc.* = cur;
                    return;
                }
            }
        }
        if (!ir.isSubtype(t, cur) and !ir.isSubtype(cur, t)) {
            if (!ir.involvesUnknown(t) and !ir.involvesUnknown(cur) and !ir.typeEquals(t, cur)) {
                if ((t == .null or cur == .null) and t != .union_ and cur != .union_) {
                    const u_arms = try ta.allocator.alloc(ir.Type, 2);
                    u_arms[0] = cur;
                    u_arms[1] = t;
                    acc.* = .{ .union_ = u_arms };
                } else {
                    acc.* = ir.TUnknown;
                }
            } else {
                acc.* = ir.TUnknown;
            }
        } else if (ir.isSubtype(cur, t)) {
            acc.* = t;
        }
    } else {
        acc.* = t;
    }
}

fn walkBreakValues(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node, acc: *?ir.Type, include_returns: bool) TypecheckError!void {
    switch (node.*) {
        .break_expr => |br| {
            if (br.value) |v| {
                try mergeResultType(ta, acc, try inferExpr(state, env, ta, v));
            }
        },
        .return_expr => |r| {
            if (include_returns) {
                if (r.return_value) |v| {
                    try mergeResultType(ta, acc, try inferExpr(state, env, ta, v));
                }
            }
        },
        .block => |b| {
            for (b.statements) |s| try walkBreakValues(state, env, ta, s, acc, include_returns);
        },
        .if_expr => |i| {
            if (state.comptime_if_folds.get(node)) |go| {
                if (go) {
                    try walkBreakValues(state, env, ta, i.body, acc, include_returns);
                } else if (i.else_body) |e| {
                    try walkBreakValues(state, env, ta, e, acc, include_returns);
                }
            } else {
                try walkBreakValues(state, env, ta, i.body, acc, include_returns);
                if (i.else_body) |e| try walkBreakValues(state, env, ta, e, acc, include_returns);
            }
        },
        .switch_expr => |sw| {
            // Comptime-specialized `@switch`: only the live prong contributes.
            if (state.comptime_switch_folds.get(node)) |live| {
                if (live < sw.prongs.len) {
                    try walkBreakValues(state, env, ta, sw.prongs[live].body, acc, include_returns);
                }
            } else for (sw.prongs) |p| try walkBreakValues(state, env, ta, p.body, acc, include_returns);
        },
        .for_expr => |f| try walkBreakValues(state, env, ta, f.body, acc, include_returns),
        .declaration => |d| try walkBreakValues(state, env, ta, d.value, acc, include_returns),
        else => {},
    }
}

fn isCmpOrLogic(op: []const u8) bool {
    return std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=") or
        std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<=") or
        std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">=") or
        std.mem.eql(u8, op, "&&") or std.mem.eql(u8, op, "||");
}

/// `@if (@isError(name))` → `name` for then-branch narrowing to `error`.
fn isErrorNarrowName(cond: *ast.Node) ?[]const u8 {
    if (cond.* != .call) return null;
    const c = &cond.call;
    if (c.callee.* != .primary) return null;
    if (!std.mem.eql(u8, c.callee.primary.name, "@isError")) return null;
    if (c.args.len != 1) return null;
    if (c.args[0].* != .primary) return null;
    const p = c.args[0].primary;
    if (p.kind != .identifier and p.kind != .register) return null;
    return p.name;
}

fn isArith(op: []const u8) bool {
    return std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "*") or
        std.mem.eql(u8, op, "/") or std.mem.eql(u8, op, "%") or
        std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "**") or
        // Wrapping arithmetic mirrors the checked operators' types exactly.
        std.mem.eql(u8, op, "+%") or std.mem.eql(u8, op, "-%") or std.mem.eql(u8, op, "*%");
}

/// Binary `&` / `|` / `~` (XOR). Unary `~` is handled in the unary arm.
fn isBitwise(op: []const u8) bool {
    return std.mem.eql(u8, op, "&") or std.mem.eql(u8, op, "|") or std.mem.eql(u8, op, "~");
}

fn isShift(op: []const u8) bool {
    return std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>");
}

/// Bitwise `&` / `|` / `~`: both sides integers; result is the left operand's
/// type (literals default to `i64`). A bare/untyped right adapts to the left;
/// two different concrete widths need `@as`.
fn coerceBitwisePair(
    state: *state_mod.CompilerState,
    l: ir.Type,
    r: ir.Type,
    left_node: *ast.Node,
    right_node: *ast.Node,
) TypecheckError!ir.Type {
    const lw = numericOpType(l);
    const rw = numericOpType(r);
    if (!ir.isInteger(lw) or !ir.isInteger(rw)) {
        const dl = try ownDisplay(state, l);
        const dr = try ownDisplay(state, r);
        return compiler_errors.compileFailFmt(state, "bitwise: operands must be integers, got '{s}' and '{s}'", .{ dl, dr });
    }
    const pl = ir.peelDefined(l);
    const pr = ir.peelDefined(r);
    const left_untyped = pl == .untyped_int or pl == .int_lit or (lw == .i64 and isBareIntLiteral(left_node));
    const right_untyped = pr == .untyped_int or pr == .int_lit or (rw == .i64 and isBareIntLiteral(right_node));
    if (left_untyped and right_untyped) return ir.TUntypedInt;
    if (left_untyped) {
        try materializeUntypedExpr(state, left_node, pl, lw, left_node.loc(), "bitwise");
        return lw;
    }
    if (right_untyped) {
        try materializeUntypedExpr(state, right_node, pr, lw, right_node.loc(), "bitwise");
        return lw;
    }
    if (ir.typeEquals(lw, rw)) return lw;
    if (ir.widthOf(lw)) |lw_w| {
        if (ir.widthOf(rw)) |rw_w| {
            if (widths.isWidening(lw_w, rw_w)) return rw;
            if (widths.isWidening(rw_w, lw_w)) return lw;
        }
    }
    const dl = try ownDisplay(state, l);
    const dr = try ownDisplay(state, r);
    return compiler_errors.compileFailFmt(state, "bitwise: mixed '{s}' and '{s}' (use @as)", .{ dl, dr });
}

/// Shifts keep the left operand's type; the count may be any integer width.
fn coerceShiftPair(
    state: *state_mod.CompilerState,
    l: ir.Type,
    r: ir.Type,
    left_node: *ast.Node,
    right_node: *ast.Node,
) TypecheckError!ir.Type {
    const lw = numericOpType(l);
    const rw = numericOpType(r);
    if (!ir.isInteger(lw) or !ir.isInteger(rw)) {
        const dl = try ownDisplay(state, l);
        const dr = try ownDisplay(state, r);
        return compiler_errors.compileFailFmt(state, "shift: operands must be integers, got '{s}' and '{s}'", .{ dl, dr });
    }
    const pl = ir.peelDefined(l);
    const pr = ir.peelDefined(r);
    if (pr == .untyped_int) {
        try materializeUntypedExpr(state, right_node, pr, ir.TInt, right_node.loc(), "shift");
    }
    if (pl == .untyped_int or pl == .int_lit or (lw == .i64 and isBareIntLiteral(left_node))) {
        return ir.TUntypedInt;
    }
    return lw;
}

fn isStringLiteralNode(node: *const ast.Node) bool {
    return node.* == .literal and node.literal.literal_type == .string;
}

fn isExternBytePtr(t: ir.Type) bool {
    const p = ir.peelDefined(t);
    return p == .ptr and ir.peelDefined(p.ptr.*) == .u8;
}

fn isByteSequenceSource(got: ir.Type, node: *const ast.Node) bool {
    if (isStringLiteralNode(node)) return true;
    return ir.isByteSlice(got) or ir.peelDefined(got) == .str_lit;
}

fn externOptionalType(ta: ir.TypeAlloc, payload: ir.Type) !ir.Type {
    var arms = [_]ir.Type{ payload, ir.TNull };
    return try ta.unionType(&arms);
}

fn externCTypeToIr(ta: ir.TypeAlloc, ct: state_mod.CType) TypecheckError!ir.Type {
    return switch (ct) {
        .scalar => |t| t,
        .c_str => ir.TCStr,
        .optional_c_str => try externOptionalType(ta, ir.TCStr),
        .ptr => |t| t,
        .optional_ptr => |t| try externOptionalType(ta, t),
        .func_ptr => |t| t,
        .optional_func_ptr => |t| try externOptionalType(ta, t),
    };
}

fn checkExternFixedArg(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    name: []const u8,
    index: usize,
    ct: state_mod.CType,
    arg: *ast.Node,
) TypecheckError!void {
    const got = try inferExpr(state, env, ta, arg);
    var ctx_buf: [128]u8 = undefined;
    const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of extern '{s}'", .{ index + 1, ir.cleanTypeName(name) }) catch "extern argument";
    switch (ct) {
        .scalar => |t| try requireAssignFrom(state, got, t, ctx, arg),
        .c_str => {
            if (isStringLiteralNode(arg) or ir.isSubtype(got, ir.TCStr)) return;
            try requireAssignFrom(state, got, ir.TCStr, ctx, arg);
        },
        .optional_c_str => {
            if (isStringLiteralNode(arg)) return;
            try requireAssignFrom(state, got, try externOptionalType(ta, ir.TCStr), ctx, arg);
        },
        .ptr => |t| {
            if (ir.isSubtype(got, t)) return;
            if (isExternBytePtr(t) and isByteSequenceSource(got, arg)) return;
            try requireAssignFrom(state, got, t, ctx, arg);
        },
        .optional_ptr => |t| {
            if (ir.isSubtype(got, try externOptionalType(ta, t))) return;
            if (isExternBytePtr(t) and isByteSequenceSource(got, arg)) return;
            try requireAssignFrom(state, got, try externOptionalType(ta, t), ctx, arg);
        },
        .func_ptr => |t| try requireAssignFrom(state, got, t, ctx, arg),
        .optional_func_ptr => |t| try requireAssignFrom(state, got, try externOptionalType(ta, t), ctx, arg),
    }
}

fn isSupportedExternVararg(got: ir.Type, node: *const ast.Node) bool {
    if (isStringLiteralNode(node)) return true;
    const p = ir.peelDefined(got);
    return switch (p) {
        .u1, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .f32, .f64, .isize, .usize => true,
        .c_str, .ptr, .func, .null, .str_lit, .bool_lit, .int_lit => true,
        .union_ => if (ir.optionalPayload(p)) |payload| blk: {
            const q = ir.peelDefined(payload);
            break :blk q == .c_str or q == .ptr or q == .func;
        } else false,
        else => false,
    };
}

fn checkExternVararg(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    name: []const u8,
    index: usize,
    arg: *ast.Node,
) TypecheckError!void {
    const got = try inferExpr(state, env, ta, arg);
    if (ir.isUntypedNumeric(got)) {
        const def_t: ir.Type = if (got == .untyped_float) ir.TF64 else ir.TInt;
        try materializeUntypedExpr(state, arg, got, def_t, arg.loc(), "extern variadic argument");
        return;
    }
    if (isSupportedExternVararg(got, arg)) return;
    const shown = try ownDisplay(state, got);
    if (ir.isByteSlice(got)) {
        return compiler_errors.compileFailFmt(
            state,
            "variadic argument {d} of extern '{s}' cannot be a runtime string or slice ('{s}'); pass a string literal or c_str",
            .{ index + 1, ir.cleanTypeName(name), shown },
        );
    }
    return compiler_errors.compileFailFmt(
        state,
        "variadic argument {d} of extern '{s}' has unsupported type '{s}'",
        .{ index + 1, ir.cleanTypeName(name), shown },
    );
}

/// Capture validation for a value flowing into an escaping `@task`
/// parameter of *any* callee (extern, function, or method): the closure's
/// captured environment must be sendable. The parameter's type is the only
/// signal — no callee name or declaration identity is consulted.
pub fn validateEscapingTaskArg(
    state: *state_mod.CompilerState,
    env: *Env,
    arg: *ast.Node,
    arg_type: ir.Type,
) TypecheckError!void {
    try validateTaskCaptures(state, env, arg, arg_type, "escaping task captures a value that is not sendable across a task boundary (pointers and slices may borrow a frame)");
}

/// `@spawn(...)` validation: exactly a zero-parameter, void-returning task
/// whose captured environment is sendable.
pub fn validateSpawnTask(
    state: *state_mod.CompilerState,
    env: *Env,
    arg: *ast.Node,
    arg_type: ir.Type,
) TypecheckError!void {
    // Inside a generic body the task type may still be a type parameter. The
    // instantiated body is checked again, so defer rather than reject here.
    if (ir.involvesUnknown(arg_type)) return;
    const peeled = ir.peelDefined(arg_type);
    if (peeled != .func) {
        const d = try ownDisplay(state, arg_type);
        return compiler_errors.compileFailFmt(
            state,
            "@spawn expects a task function '() -> void', got '{s}'",
            .{d},
        );
    }
    if (peeled.func.params.len != 0) {
        return compiler_errors.compileFailFmt(state, "@spawn task must take no parameters", .{});
    }
    if (ir.peelDefined(peeled.func.ret.*) != .void) {
        const d = try ownDisplay(state, peeled.func.ret.*);
        return compiler_errors.compileFailFmt(
            state,
            "@spawn task must return void, got '{s}'",
            .{d},
        );
    }
    try validateTaskCaptures(state, env, arg, arg_type, "@spawn task captures a value that is not sendable across a task boundary (pointers and slices may borrow a frame)");
}

fn validateTaskCaptures(
    state: *state_mod.CompilerState,
    env: *Env,
    arg: *ast.Node,
    arg_type: ir.Type,
    fail_message: []const u8,
) TypecheckError!void {
    if (ir.involvesUnknown(arg_type)) return;
    // `null` carries no closure, so there is nothing to validate.
    if (arg.* == .literal and arg.literal.literal_type == .null) return;
    // A value already typed `@task` (or `?@task`) was vetted where it was
    // created (its environment is immortal by construction); forwarding it
    // needs no re-check. This is what lets a wrapper pass its `@task`
    // parameter on.
    if (ir.escapingOrNullOnly(arg_type)) return;
    // A value whose type cannot hold a function at all (a plain data arm of
    // the slot's union) carries no closure to validate.
    if (!ir.typeContainsFunc(arg_type)) return;
    // A bare reference to a top-level function is not a closure: it has no
    // captured environment, so there is nothing to send. Anything else (a
    // closure literal or a value that could hold one) goes through the capture
    // check, where a non-literal value is conservatively rejected.
    const named_fn = blk: {
        if (arg.* == .primary) {
            break :blk state.hasFuncExact(arg.primary.name) and !env.isLocalBinding(arg.primary.name);
        }
        // Module-qualified static function (`mod.worker`): exempt when the
        // path resolves to a registered function and the root of the path
        // is not a local binding shadowing the module alias.
        if (path.tryResolveStaticPath(state, arg) catch null) |p| {
            var root = arg;
            while (root.* == .member) root = root.member.object;
            if (root.* == .primary and env.isLocalBinding(root.primary.name)) break :blk false;
            break :blk state.hasFuncExact(p);
        }
        break :blk false;
    };
    if (!named_fn and !sendability.isSpawnArgSendable(state, arg, arg_type, 0)) {
        return compiler_errors.compileFailFmt(state, "{s}", .{fail_message});
    }
}

fn inferExternCall(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    call_node: *ast.Node,
    c: *const ast.Call,
    name: []const u8,
    ext: *const state_mod.ExternInfo,
) TypecheckError!ir.Type {
    if (ext.kind == .data) {
        return compiler_errors.compileFailFmt(state, "extern data symbol '{s}' is not callable", .{ir.cleanTypeName(name)});
    }
    if (ext.is_c_variadic) {
        if (c.args.len < ext.params.len) {
            return compiler_errors.compileFailFmt(
                state,
                "extern function '{s}' expects at least {d} argument(s), got {d}",
                .{ ir.cleanTypeName(name), ext.params.len, c.args.len },
            );
        }
    } else if (c.args.len != ext.params.len) {
        return compiler_errors.compileFailFmt(
            state,
            "extern function '{s}' expects {d} argument(s), got {d}",
            .{ ir.cleanTypeName(name), ext.params.len, c.args.len },
        );
    }

    var i: usize = 0;
    while (i < ext.params.len) : (i += 1) {
        try checkExternFixedArg(state, env, ta, name, i, ext.params[i].ctype, c.args[i]);
    }
    while (i < c.args.len) : (i += 1) {
        try checkExternVararg(state, env, ta, name, i, c.args[i]);
    }

    // Every parameter declared with the escaping `@task` type is a task
    // boundary — for any extern, whatever its name or link symbol. (An
    // unrelated C symbol that happens to be named `spawn` is left alone.)
    const ntaskcheck = @min(ext.params.len, c.args.len);
    for (ext.params[0..ntaskcheck], c.args[0..ntaskcheck]) |param, task_arg| {
        if (!state_mod.ctypeIsEscapingTask(param.ctype)) continue;
        // `checkExternFixedArg` already inferred the argument; reuse that type
        // instead of re-inferring a closure literal (which would register a
        // duplicate closure id and typecheck the body twice).
        const task_type = state.type_ir_of_results.get(task_arg) orelse
            try inferExpr(state, env, ta, task_arg);
        try validateEscapingTaskArg(state, env, task_arg, task_type);
    }

    const xid = state.externIdByName(name) orelse try state.externDeclId(name);
    try state.extern_calls.put(call_node, xid);
    return try externCTypeToIr(ta, ext.ret);
}

fn inferCall(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, call_node: *ast.Node, c: *const ast.Call) TypecheckError!ir.Type {
    if (c.callee.* == .primary and std.mem.startsWith(u8, c.callee.primary.name, "@")) {
        const name = c.callee.primary.name;
        if (intrinsics.match(name)) |i| {
            return try intrinsics.typecheck(state, env, ta, i, call_node, c);
        }
        return compiler_errors.compileFailFmt(state, "Unknown intrinsic '{s}'", .{name});
    }

    // A method call on a local binding must never be mistaken for a module
    // path: `c.send(...)` where `c` is a local value is a method call even when
    // its type IR is not recorded (e.g. non-zeroable element types).
    const local_receiver_method = c.callee.* == .member and c.callee.member.object.* == .primary and
        env.isLocalBinding(c.callee.member.object.primary.name);
    // A primary callee bound in the local environment (parameter, local,
    // capture) is a function-value call. It must not be resolved through
    // the program-wide `fn_aliases` table, where an unrelated same-named
    // local alias in another function would hijack it; without this guard
    // the outcome depends on typecheck order across modules. Declared
    // functions are not env bindings, so they are unaffected.
    const shadowed_primary = c.callee.* == .primary and env.lookup(c.callee.primary.name) != null;
    if (!local_receiver_method and !shadowed_primary) {
    if (resolveCalleeName(state, c)) |callee_name| {
        if (c.callee.* == .member and c.callee.member.property.* == .primary) {
            const mem = &c.callee.member;
            // A method call on a local/parameter must not be read as a module
            // path. `tryResolveStaticPath` only rejects a shadowing value when
            // its IR type was recorded on the identifier node, which is not the
            // case for a parameter reference before its receiver is inferred.
            // Without this guard a nested module's private alias (`$c` from
            // `std/syscall`) makes `c.ping()` fail with "'c' has no export".
            const receiver_is_local = mem.object.* == .primary and env.isLocalBinding(mem.object.primary.name);
            if (!receiver_is_local) {
                if (path.tryResolveStaticPath(state, mem.object) catch null) |mod_path| {
                    if (!path.moduleMemberIsExported(state, mod_path, mem.property.primary.name)) {
                        const mod_display = if (mem.object.* == .primary) mem.object.primary.name else mod_path;
                        return compiler_errors.compileFailFmt(state, "'{s}' has no export '{s}'", .{ mod_display, mem.property.primary.name });
                    }
                }
            }
        }
        if (state.externDefPtrByName(callee_name)) |ext| {
            return try inferExternCall(state, env, ta, call_node, c, callee_name, ext);
        }
        // `Name(T)` — a generic struct used as a type: instantiate it and
        // record the denoted struct for every type position / struct init.
        if (state.structTemplateNodeByName(callee_name)) |template| {
            return try inferGenericStructCall(state, env, ta, call_node, c, callee_name, template);
        }
        if (state.funcTemplateNodeByName(callee_name)) |template| {
            if (generics.returnsType(&template.function_decl)) {
                return try inferTypeFunctionCall(state, env, ta, call_node, c, callee_name, template);
            }
            return try inferGenericCall(state, env, ta, call_node, c, callee_name, template, null);
        }
    }
    }

    // `T(x)` cast sugar ≡ `@as(T, x)` when T is a type and not a function.
    if (try intrinsics.tryTypeCastCall(state, c)) |type_node| {
        return try intrinsics.typecheckCast(state, env, ta, type_node, c.args[0]);
    }

    // Side-effect / noreturn builtins with fixed result types.
    if (c.callee.* == .primary and !state.hasFuncExact(c.callee.primary.name)) {
        const n = c.callee.primary.name;
        if (std.mem.eql(u8, n, "print")) {
            for (c.args) |a| _ = try inferExpr(state, env, ta, a);
            return ir.TVoid;
        }
        if (std.mem.eql(u8, n, "panic")) {
            if (c.args.len != 1) {
                return compiler_errors.compileFailFmt(state, "panic expects exactly 1 argument", .{});
            }
            const msg_t = try inferExpr(state, env, ta, c.args[0]);
            const peeled = ir.peelDefined(msg_t);
            const is_err = switch (peeled) {
                .error_, .error_set, .error_lit => true,
                else => false,
            };
            if (is_err) {
                // Bare error value / set member — message comes from `.message`.
            } else if (ir.isErrorUnion(msg_t)) {
                return compiler_errors.compileFailFmt(
                    state,
                    "panic does not accept an error union; unwrap with '?' or '@isError' first",
                    .{},
                );
            } else {
                try requireAssign(state, msg_t, ir.TString, "panic message");
            }
            return ir.TNever;
        }
        if (std.mem.eql(u8, n, "assert")) {
            if (c.args.len < 1 or c.args.len > 2) {
                return compiler_errors.compileFailFmt(state, "assert expects 1 or 2 arguments", .{});
            }
            const cond_t = try inferExpr(state, env, ta, c.args[0]);
            if (!ir.isSubtype(ir.peelDefined(cond_t), ir.TBool)) {
                const disp = try ownDisplay(state, cond_t);
                return compiler_errors.compileFailFmt(
                    state,
                    "assert condition must be boolean ('bool' or 'u1'), got '{s}'; did you mean 'x != 0'?",
                    .{disp},
                );
            }
            if (c.args.len == 2) {
                const msg_t = try inferExpr(state, env, ta, c.args[1]);
                try requireAssign(state, msg_t, ir.TString, "assert message");
            }
            return ir.TVoid;
        }
        if (std.mem.eql(u8, n, "__exit")) {
            for (c.args) |a| _ = try inferExpr(state, env, ta, a);
            return ir.TNever;
        }
    }

    // `arrayLike.get(i)` → `?T` (null when out of bounds) — Phase 4.4.
    if (c.callee.* == .member and c.callee.member.property.* == .primary and
        std.mem.eql(u8, c.callee.member.property.primary.name, "get") and c.args.len == 1)
    {
        const obj_ty = ir.peelForIndex(try inferExpr(state, env, ta, c.callee.member.object));
        _ = try inferExpr(state, env, ta, c.args[0]);
        const peeled = ir.peelDefined(obj_ty);
        if (peeled == .array and !peeled.array.is_const) {
            var arms = [_]ir.Type{ peeled.array.elem.*, ir.TNull };
            return try ta.unionType(&arms);
        }
    }

    const method = try resolveMethodCallee(state, env, ta, c);
    if (method) |m| try noteInstanceMethodUse(state, m.name);
    const name: ?[]const u8 = if (method) |m| m.name else if (local_receiver_method or shadowed_primary) null else resolveCalleeName(state, c);

    // Generic struct method: `box.get(i64)`. The receiver is an implicit
    // leading argument of the instance, not one of `c.args`.
    if (method) |m| {
        if (state.funcTemplateNodeByName(m.name)) |template| {
            return try inferGenericCall(state, env, ta, call_node, c, m.name, template, m.receiver);
        }
    }
    const named_fn = if (name) |n| state.hasFuncExact(n) else false;
    if (name != null and (method != null or named_fn)) {
        const target: state_mod.CallTarget = .{
            .key = name.?,
            .receiver_mode = if (method != null)
                (if (!methodHasSelfParam(state, name.?))
                    state_mod.ReceiverModeKind.none
                else if (methodSelfIsPointerLike(state, name.?))
                    state_mod.ReceiverModeKind.pointer
                else
                    state_mod.ReceiverModeKind.value)
            else
                state_mod.ReceiverModeKind.none,
            .generic_instance = null,
        };
        try state.call_targets.put(call_node, target);
        try state.call_targets.put(c.callee, target);
        if (state.funcDefByName(name.?)) |def| {
            if (def.return_fn_target) |rft| {
                try state.call_return_targets.put(call_node, rft);
            }
        }
    }
    // A call through a scope-resolved alias binding (`$f = worker; f(i)`)
    // publishes the binding's own static target — resolved from the env,
    // never the bare-name `fn_aliases` table — so spawn analysis
    // (`callMaySpawn`, loop arena watermarks) sees the callee: without it,
    // a loop calling a spawning worker through an alias gets the immortal
    // watermark and the iteration-end rewind can reclaim a pending task's
    // environment. Real closure bindings carry no fn key and publish
    // nothing; generic templates publish through instantiation instead.
    if (shadowed_primary and method == null and c.callee.* == .primary) {
        if (env.lookupFnKey(c.callee.primary.name)) |alias_key| {
            if (state.hasFuncExact(alias_key) and state.funcTemplateNodeByName(alias_key) == null) {
                const target: state_mod.CallTarget = .{
                    .key = alias_key,
                    .receiver_mode = state_mod.ReceiverModeKind.none,
                    .generic_instance = null,
                };
                try state.call_targets.put(call_node, target);
                try state.call_targets.put(c.callee, target);
                if (state.funcDefByName(alias_key)) |def| {
                    if (def.return_fn_target) |rft| {
                        try state.call_return_targets.put(call_node, rft);
                    }
                }
            }
        }
    }
    if (method != null or named_fn) {
        var params: std.ArrayList(ir.Type) = .empty;
        defer params.deinit(ta.allocator);
        var rest: ?ir.Type = null;
        var variadic = false;
        const has_sig = try fnParamTypes(state, ta, name.?, &params, &rest, &variadic);

        if (has_sig) {
            const named_count = params.items.len;
            // Every argument is checked on its own: two bad arguments in one
            // call produce two diagnostics, then the call yields `unknown`
            // instead of a bogus return type. An arity mismatch is reported
            // too, but checking the supplied arguments still continues so one
            // call can explain everything wrong with it.
            var arg_failed = false;
            var arity_failed = false;
            const any_annotated = blk: {
                for (params.items) |p| {
                    if (p != .unknown) break :blk true;
                }
                break :blk false;
            };
            if (method) |m| {
                const has_self = m.receiver != null and methodHasSelfParam(state, name.?);
                // Const-receiver check: a pointer-like self (unannotated or *T)
                // can mutate the receiver. By-value self (T) clones; associated
                // functions have no receiver handle and can't mutate one.
                if (has_self) {
                    if (env.anyConstPlaceRoot(m.receiver.?)) |recv_name| {
                        if (methodSelfIsPointerLike(state, name.?)) {
                            return compiler_errors.compileFailFmt(state, "Method might mutate constant '{s}'", .{recv_name});
                        }
                    }
                }
                const def = state.funcDefByName(name.?) orelse null;
                const param_is_optional = if (def) |d| d.param_is_optional else &[_]bool{};
                // Instance methods prepend the receiver; associated functions
                // take every parameter from the call site.
                const self_skip: usize = if (has_self) 1 else 0;
                var required_user_count: usize = 0;
                for (params.items, 0..) |_, i| {
                    if (i < self_skip) continue;
                    if (i < param_is_optional.len and param_is_optional[i]) {
                        // optional param - doesn't count toward required
                    } else {
                        required_user_count += 1;
                    }
                }
                if (any_annotated and c.args.len < required_user_count) {
                    compiler_errors.compileReportFmt(state, "Function '{s}' expected at least {d} arguments, got {d}", .{ name.?, required_user_count, c.args.len });
                    noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    arity_failed = true;
                }
                const max_user_count = if (named_count > self_skip) named_count - self_skip else 0;
                if (any_annotated and !variadic and rest == null and c.args.len > max_user_count) {
                    compiler_errors.compileReportFmt(state, "Function '{s}' expected at most {d} arguments, got {d}", .{ name.?, max_user_count, c.args.len });
                    noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    arity_failed = true;
                }
                if (has_self and named_count > 0) {
                    const recv = try inferExprRec(state, env, ta, m.receiver.?);
                    if (recv.ok) {
                        if (!try requireMethodReceiver(state, recv.ty, params.items[0], name.?, m.receiver.?)) arg_failed = true;
                    } else arg_failed = true;
                }
                const ncheck = @min(c.args.len, max_user_count);
                var i: usize = 0;
                while (i < ncheck) : (i += 1) {
                    const errors_before = collectedErrorCount();
                    const at = try inferExprRec(state, env, ta, c.args[i]);
                    if (!at.ok or collectedErrorCount() > errors_before) {
                        arg_failed = true;
                        continue;
                    }
                    var ctx_buf: [96]u8 = undefined;
                    const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of '{s}'", .{ i + 1, name.? }) catch "argument";
                    if (!try assignRec(state, at.ty, params.items[i + self_skip], ctx, c.args[i])) {
                        arg_failed = true;
                        noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    }
                    if (ir.unionContainsEscapingFunc(params.items[i + self_skip])) {
                        validateEscapingTaskArg(state, env, c.args[i], at.ty) catch {
                            arg_failed = true;
                        };
                    }
                }
                while (i < c.args.len) : (i += 1) {
                    const errors_before = collectedErrorCount();
                    const at = try inferExprRec(state, env, ta, c.args[i]);
                    if (!at.ok or collectedErrorCount() > errors_before) {
                        arg_failed = true;
                        continue;
                    }
                    if (rest) |r| {
                        if (r == .array and r.array.elem.* != .unknown) {
                            var ctx_buf: [96]u8 = undefined;
                            const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of '{s}'", .{ i + 1, name.? }) catch "argument";
                            if (!try assignRec(state, at.ty, r.array.elem.*, ctx, c.args[i])) {
                                arg_failed = true;
                                noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                            }
                            if (ir.unionContainsEscapingFunc(r.array.elem.*)) {
                                validateEscapingTaskArg(state, env, c.args[i], at.ty) catch {
                                    arg_failed = true;
                                };
                            }
                        }
                    }
                }
            } else {
                const def = state.funcDefByName(name.?) orelse null;
                const param_is_optional = if (def) |d| d.param_is_optional else &[_]bool{};
                // Count required (non-optional) parameters for minimum arity check
                var required_count: usize = 0;
                for (params.items, 0..) |_, i| {
                    if (i < param_is_optional.len and param_is_optional[i]) {
                        // optional param - doesn't count toward required
                    } else {
                        required_count += 1;
                    }
                }
                if (any_annotated and c.args.len < required_count) {
                    compiler_errors.compileReportFmt(state, "Function '{s}' expected at least {d} arguments, got {d}", .{ name.?, required_count, c.args.len });
                    noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    arity_failed = true;
                }
                if (any_annotated and !variadic and rest == null and c.args.len > named_count) {
                    compiler_errors.compileReportFmt(state, "Function '{s}' expected at most {d} arguments, got {d}", .{ name.?, named_count, c.args.len });
                    noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    arity_failed = true;
                }
                const ncheck = @min(c.args.len, named_count);
                var i: usize = 0;
                while (i < ncheck) : (i += 1) {
                    const errors_before = collectedErrorCount();
                    const at = try inferExprRec(state, env, ta, c.args[i]);
                    if (!at.ok or collectedErrorCount() > errors_before) {
                        arg_failed = true;
                        continue;
                    }
                    var ctx_buf: [96]u8 = undefined;
                    const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of '{s}'", .{ i + 1, name.? }) catch "argument";
                    if (!try assignRec(state, at.ty, params.items[i], ctx, c.args[i])) {
                        arg_failed = true;
                        noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                    }
                    if (ir.unionContainsEscapingFunc(params.items[i])) {
                        validateEscapingTaskArg(state, env, c.args[i], at.ty) catch {
                            arg_failed = true;
                        };
                    }
                }
                while (i < c.args.len) : (i += 1) {
                    const errors_before = collectedErrorCount();
                    const at = try inferExprRec(state, env, ta, c.args[i]);
                    if (!at.ok or collectedErrorCount() > errors_before) {
                        arg_failed = true;
                        continue;
                    }
                    if (rest) |r| {
                        if (r == .array and r.array.elem.* != .unknown) {
                            var ctx_buf: [96]u8 = undefined;
                            const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of '{s}'", .{ i + 1, name.? }) catch "argument";
                            if (!try assignRec(state, at.ty, r.array.elem.*, ctx, c.args[i])) {
                                arg_failed = true;
                                noteFnDecl(state, name.?, "'{s}' is declared here", .{name.?});
                            }
                            if (ir.unionContainsEscapingFunc(r.array.elem.*)) {
                                validateEscapingTaskArg(state, env, c.args[i], at.ty) catch {
                                    arg_failed = true;
                                };
                            }
                        }
                    }
                }
            }
            if (arg_failed or arity_failed) return ir.TUnknown;
        } else {
            if (method) |m| {
                if (m.receiver) |recv| _ = try inferExpr(state, env, ta, recv);
            }
            for (c.args) |a| _ = try inferExpr(state, env, ta, a);
        }
        return try fnReturnType(state, ta, name.?);
    }

    // Unresolved plain callee: name it here instead of letting codegen fail
    // later with a vague "cannot infer the type of this expression". Every
    // unresolved call gets its own diagnostic, and its arguments are still
    // checked so nested mistakes surface too.
    if (c.callee.* == .primary and
        (c.callee.primary.kind == .identifier or c.callee.primary.kind == .register))
    {
        const n = c.callee.primary.name;
        // `__`-prefixed names are compiler builtins (e.g. `__args`), resolved
        // later; never report them as unknown functions.
        const known = std.mem.startsWith(u8, n, "__") or
            env.lookup(n) != null or
            state.native_globals.contains(n) or
            state.hasFuncExact(n) or
            state.fn_aliases.contains(n) or
            state.hasFuncTemplateExact(n) or
            state.hasStructExact(n) or
            state.hasEnumExact(n) or
            state.hasErrorSetExact(n) or
            state.hasTypedefExact(n) or
            state.hasExternExact(n) or
            state.global_type_irs.contains(n);
        if (!known) {
            for (c.args) |a| _ = try inferExprRec(state, env, ta, a);
            // Phase D: a bare name declared by several modules is ambiguous,
            // not unknown — and never silently bound to one of them.
            if (state.scopedCandidateCount(.func, n) > 1) {
                return compiler_errors.compileFailFmt(state, "Ambiguous function '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ n, n });
            }
            if (closestKnownName(state, env, n)) |suggestion| {
                return compiler_errors.compileFailFmt(state, "Unknown function '{s}'; did you mean '{s}'?", .{ n, suggestion });
            }
            return compiler_errors.compileFailFmt(state, "Unknown function '{s}'", .{n});
        }
    }

    // First-class / typed function value: `$f(…)` where `$f: @func(…)`.
    const callee_rec = try inferExprRec(state, env, ta, c.callee);
    if (!callee_rec.ok) {
        for (c.args) |a| _ = try inferExprRec(state, env, ta, a);
        return ir.TUnknown;
    }
    const callee_ty = ir.peelDefined(callee_rec.ty);
    if (callee_ty == .func) {
        _ = checkFuncValueCall(state, env, ta, callee_ty, c) catch |err| switch (err) {
            error.CompileError => return ir.TUnknown,
            else => |e| return e,
        };
        return callee_ty.func.ret.*;
    }
    for (c.args) |a| _ = try inferExpr(state, env, ta, a);
    return ir.TUnknown;
}

/// `Name(T, N)` — instantiate a generic struct from its arguments and record
/// the denoted struct (`Name(T, N)`) for the call node. Type arguments are
/// denoted types; value arguments must be compile-time integers.
fn inferGenericStructCall(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    call_node: *ast.Node,
    c: *const ast.Call,
    name: []const u8,
    template: *ast.Node,
) TypecheckError!ir.Type {
    const ps = template.struct_decl.params;
    const shown = ir.cleanTypeName(name);
    if (c.args.len != ps.len) {
        return compiler_errors.compileFailFmt(state, "Struct '{s}' expects {d} argument(s), got {d}", .{ shown, ps.len, c.args.len });
    }
    var qualified: std.ArrayList([]const u8) = .empty;
    defer qualified.deinit(ta.allocator);
    for (ps, c.args, 0..) |p, a, i| {
        noteDiag(state, a);
        if (!generics.isTypeParam(p)) {
            const v = (try constArgValue(a)) orelse {
                return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}' must be a compile-time integer", .{ i + 1, shown });
            };
            try qualified.append(ta.allocator, try std.fmt.allocPrint(ta.allocator, "{d}", .{v}));
            continue;
        }
        if (!intrinsics.isTypeValueNode(state, env, a)) {
            return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}' must be a type", .{ i + 1, shown });
        }
        const t = try intrinsics.denotedType(state, env, ta, a);
        if (ir.involvesUnknown(t)) {
            return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}': the type is not known here", .{ i + 1, shown });
        }
        if (generics.paramRequiresSendable(p) and !sendability.isSendable(state, t, 0)) {
            const d = try ownDisplay(state, t);
            return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}' must be sendable, got '{s}'", .{ i + 1, shown, d });
        }
        try qualified.append(ta.allocator, try ownDisplayQualified(state, t));
    }

    const inst = try generics.instantiateStruct(state, env, ta, name, template, qualified.items, call_node.loc());
    try state.type_call_results.put(call_node, inst);
    try state.type_call_ir_results.put(call_node, .{ .struct_ = try state.structDeclId(inst) });
    return ir.TType;
}

/// Denote the arguments in a template's `type` param positions, and read the
/// compile-time value of a type function's value params (`values`, keyed by
/// param name) so they can be substituted into the instance's `@if`s.
fn collectTypeArgs(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    c: *const ast.Call,
    name: []const u8,
    template: *ast.Node,
    qualified: *std.ArrayList([]const u8),
    clean: *std.ArrayList([]const u8),
    values: ?*std.StringHashMap(i64),
    skip_self: bool,
) TypecheckError!void {
    const all_ps = generics.params(&template.function_decl);
    // A method's receiver is passed implicitly, never among `c.args`.
    const ps = if (skip_self and all_ps.len > 0) all_ps[1..] else all_ps;
    const shown = ir.cleanTypeName(name);
    if (c.args.len != ps.len) {
        // Implicit type arguments: `max(3, 9)` for `max(T: type, a: T, b: T)`.
        if (!generics.returnsType(&template.function_decl) and
            try inferTypeArgsFromValues(state, env, ta, c, name, template, qualified, clean, skip_self))
        {
            return;
        }
        return compiler_errors.compileFailFmt(state, "Function '{s}' expected {d} arguments, got {d}", .{ shown, ps.len, c.args.len });
    }
    for (ps, c.args, 0..) |p, a, i| {
        if (!generics.isTypeParam(p)) {
            if (!generics.isValueParam(&template.function_decl, p)) continue;
            noteDiag(state, a);
            const v = (try constArgValue(a)) orelse {
                return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}' must be a compile-time integer", .{ i + 1, shown });
            };
            const text = try std.fmt.allocPrint(ta.allocator, "{d}", .{v});
            try qualified.append(ta.allocator, text);
            try clean.append(ta.allocator, text);
            if (values) |m| try m.put(p.name, v);
            continue;
        }
        noteDiag(state, a);
        if (!intrinsics.isTypeValueNode(state, env, a)) {
            return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}' must be a type", .{ i + 1, shown });
        }
        const t = try intrinsics.denotedType(state, env, ta, a);
        if (ir.involvesUnknown(t)) {
            return compiler_errors.compileFailFmt(state, "Argument {d} of '{s}': the type is not known here", .{ i + 1, shown });
        }
        if (generics.paramRequiresSendable(p) and !sendability.isSendable(state, t, 0)) {
            const d = try ownDisplay(state, t);
            return compiler_errors.compileFailFmt(state, "Type argument {d} of '{s}' must be sendable, got '{s}'", .{ i + 1, shown, d });
        }
        try qualified.append(ta.allocator, try ownDisplayQualified(state, t));
        try clean.append(ta.allocator, try ownDisplay(state, t));
    }
}

const InferredTypeArg = struct { qualified: []const u8, clean: []const u8 };

/// Bind a generic function's type params from the types of its value arguments
/// (`max(3, 9)` → `T = i64`). A type param is bound from the first value param
/// whose annotation is exactly that type param. Returns false when the argument
/// count does not match the template's value params, so the caller can report
/// the usual arity error.
fn inferTypeArgsFromValues(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    c: *const ast.Call,
    name: []const u8,
    template: *ast.Node,
    qualified: *std.ArrayList([]const u8),
    clean: *std.ArrayList([]const u8),
    skip_self: bool,
) TypecheckError!bool {
    const all_ps = generics.params(&template.function_decl);
    const ps = if (skip_self and all_ps.len > 0) all_ps[1..] else all_ps;
    const shown = ir.cleanTypeName(name);
    var value_params: std.ArrayList(ast.Param) = .empty;
    defer value_params.deinit(ta.allocator);
    for (ps) |p| if (!generics.isTypeParam(p)) try value_params.append(ta.allocator, p);
    if (c.args.len != value_params.items.len) return false;

    var bound = std.StringHashMap(InferredTypeArg).init(ta.allocator);
    defer bound.deinit();
    for (value_params.items, c.args) |p, a| {
        const ann = p.type_annotation orelse continue;
        if (ann.* != .primary or ann.primary.kind != .identifier) continue;
        const pname = ann.primary.name;
        var is_type_param = false;
        var requires_sendable = false;
        for (ps) |tp| {
            if (generics.isTypeParam(tp) and std.mem.eql(u8, tp.name, pname)) {
                is_type_param = true;
                requires_sendable = generics.paramRequiresSendable(tp);
            }
        }
        if (!is_type_param) continue;
        const t = try inferExpr(state, env, ta, a);
        // Every argument bound to a sendable type parameter is checked,
        // not just the one that first binds it: a later runtime string must
        // not ride through on an earlier string literal's exception.
        if (requires_sendable and !ir.involvesUnknown(t) and !sendability.isSendableNode(state, a, t, 0, if (sendability.rootBindingName(a)) |rn| env.isLocalBinding(rn) else false)) {
            const d = try ownDisplay(state, t);
            return compiler_errors.compileFailFmt(state, "Type argument '{s}' of '{s}' must be sendable, got '{s}'", .{ pname, shown, d });
        }
        if (bound.contains(pname)) continue;
        if (ir.involvesUnknown(t)) {
            noteDiag(state, a);
            return compiler_errors.compileFailFmt(state, "Cannot infer type argument '{s}' of '{s}': the argument's type is unknown", .{ pname, shown });
        }
        try bound.put(pname, .{
            .qualified = try ownDisplayQualified(state, t),
            .clean = try ownDisplay(state, t),
        });
    }
    for (ps) |p| {
        if (!generics.isTypeParam(p)) continue;
        const arg = bound.get(p.name) orelse {
            return compiler_errors.compileFailFmt(state, "Cannot infer type argument '{s}' of '{s}': no argument fixes it (pass it explicitly)", .{ p.name, shown });
        };
        try qualified.append(ta.allocator, arg.qualified);
        try clean.append(ta.allocator, arg.clean);
    }
    return true;
}

/// Compile-time integer value of a type function argument: an integer literal,
/// a negated literal, or a `@const` integer known to the checker.
fn constArgValue(node: *ast.Node) TypecheckError!?i64 {
    if (try constIntIndex(node)) |v| return v;
    if (node.* == .unary) {
        const u = node.unary;
        if (std.mem.eql(u8, u.operator, "-")) {
            if (try constIntIndex(u.arg)) |v| return -v;
        }
        return null;
    }
    if (node.* == .literal and node.literal.literal_type == .boolean) {
        return if (std.mem.eql(u8, node.literal.value, "true")) 1 else 0;
    }
    return null;
}

/// `Opt(i64)`: evaluate the type function at compile time (memoized per
/// argument list) and record the resulting type for the call node.
fn inferTypeFunctionCall(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    call_node: *ast.Node,
    c: *const ast.Call,
    name: []const u8,
    template: *ast.Node,
) TypecheckError!ir.Type {
    var qualified: std.ArrayList([]const u8) = .empty;
    defer qualified.deinit(ta.allocator);
    var clean: std.ArrayList([]const u8) = .empty;
    defer clean.deinit(ta.allocator);
    var values = std.StringHashMap(i64).init(ta.allocator);
    defer values.deinit();
    try collectTypeArgs(state, env, ta, c, name, template, &qualified, &clean, &values, false);

    const template_id = try state.funcDeclId(name);
    const key = try generics.instanceKeyBytes(state, template_id, qualified.items);
    var disp: []const u8 = undefined;
    var result_ir: ir.Type = undefined;
    if (state.instances.get(key)) |rec| {
        disp = rec.name;
        result_ir = rec.result_ir orelse ir.TUnknown;
    } else {
        if (state.instance_depth >= generics.max_depth) {
            return compiler_errors.compileFailFmt(state, "Type function instantiation too deep (instantiating '{s}')", .{ir.cleanTypeName(name)});
        }
        const copy = try generics.bindCopy(state, template, name, qualified.items);
        state.instance_depth += 1;
        defer state.instance_depth -= 1;
        var fenv = Env.init(ta.allocator);
        defer fenv.deinit();
        fenv.decl_globals = env.decl_globals;
        fenv.decl_global_fn_keys = env.decl_global_fn_keys;
        var ev = TypeFnEval{ .state = state, .env = &fenv, .ta = ta, .name = name, .values = &values };
        const result = (try ev.body(copy.function_decl.body)) orelse {
            noteDiag(state, template);
            return compiler_errors.compileFailFmt(state, "Type function '{s}' did not return a type", .{ir.cleanTypeName(name)});
        };
        disp = try ownDisplayQualified(state, result);
        result_ir = result;
        const decl_id = try state.decls.intern(.func_instance, key, null);
        state.decls.setTemplate(decl_id, template_id);
        try state.instances.put(state.allocator, key, .{ .decl = decl_id, .name = disp, .result_ir = result });
    }
    try state.type_call_results.put(call_node, disp);
    try state.type_call_ir_results.put(call_node, result_ir);
    return ir.TType;
}

/// One type-function instance being evaluated at compile time: its template
/// name plus the compile-time values of its value params.
const TypeFnEval = struct {
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    name: []const u8,
    values: *const std.StringHashMap(i64),

    fn shown(self: *const TypeFnEval) []const u8 {
        return ir.cleanTypeName(self.name);
    }

    /// Compile-time integer value of `node`: a literal, a negated literal, or a
    /// value param of the instance being evaluated.
    fn constInt(self: *TypeFnEval, node: *ast.Node) TypecheckError!?i64 {
        if (try constArgValue(node)) |v| return v;
        switch (node.*) {
            .primary => |p| if (p.kind == .identifier) return self.values.get(p.name),
            .unary => |u| if (std.mem.eql(u8, u.operator, "-")) {
                const v = (try self.constInt(u.arg)) orelse return null;
                return -v;
            },
            else => {},
        }
        return null;
    }

    /// Fold an `@if` condition at compile time. Handles boolean literals, `!`,
    /// `&&` / `||`, comparisons between types, and comparisons between integer
    /// values known at compile time. Returns null when the condition cannot fold.
    fn cond(self: *TypeFnEval, node: *ast.Node) TypecheckError!?bool {
        switch (node.*) {
            .literal => |l| {
                if (l.literal_type == .boolean) return std.mem.eql(u8, l.value, "true");
                return null;
            },
            .unary => |u| {
                if (!std.mem.eql(u8, u.operator, "!")) return null;
                const v = (try self.cond(u.arg)) orelse return null;
                return !v;
            },
            .binary => |b| {
                if (std.mem.eql(u8, b.operator, "||") or std.mem.eql(u8, b.operator, "&&")) {
                    const l = (try self.cond(b.left)) orelse return null;
                    const r = (try self.cond(b.right)) orelse return null;
                    return if (std.mem.eql(u8, b.operator, "||")) (l or r) else (l and r);
                }
                const op = b.operator;
                const is_cmp = std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=") or
                    std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<=") or
                    std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">=");
                if (!is_cmp) return null;
                if (try self.constInt(b.left)) |l| {
                    const r = (try self.constInt(b.right)) orelse return null;
                    return if (std.mem.eql(u8, op, "==")) l == r else if (std.mem.eql(u8, op, "!=")) l != r else if (std.mem.eql(u8, op, "<")) l < r else if (std.mem.eql(u8, op, "<=")) l <= r else if (std.mem.eql(u8, op, ">")) l > r else l >= r;
                }
                if (!std.mem.eql(u8, op, "==") and !std.mem.eql(u8, op, "!=")) return null;
                // Enum comparisons known at compile time (`@targetArch() == …`).
                if (const_eval.evalExpr(self.state, null, b.left) catch null) |l| {
                    if (const_eval.evalExpr(self.state, null, b.right) catch null) |r| {
                        if (l == .enum_variant and r == .enum_variant) {
                            const eq = const_eval.constValueEql(l, r);
                            return if (std.mem.eql(u8, op, "==")) eq else !eq;
                        }
                    }
                }
                if (!intrinsics.isTypeValueNode(self.state, self.env, b.left) or !intrinsics.isTypeValueNode(self.state, self.env, b.right)) return null;
                try checkTypeComparison(self.state, self.env, self.ta, b);
                return self.state.type_eq_folds.get(b.left);
            },
            else => return null,
        }
    }

    /// First `return` reached in a type function body. Only `return <type>`,
    /// `@if` on folded conditions, `@fail`, and local typedefs are allowed.
    fn body(self: *TypeFnEval, node: *ast.Node) TypecheckError!?ir.Type {
        const state = self.state;
        const env = self.env;
        const ta = self.ta;
        const name = self.shown();
        noteDiag(state, node);
        switch (node.*) {
            .block => |b| {
                for (b.statements) |s| {
                    if (try self.body(s)) |t| return t;
                }
                return null;
            },
            .type_decl => return null,
            .return_expr => |r| {
                const v = r.return_value orelse {
                    return compiler_errors.compileFailFmt(state, "Type function '{s}' must return a type", .{name});
                };
                try intrinsics.resolveTypeExprs(state, env, ta, v);
                if (!intrinsics.isTypeValueNode(state, env, v)) {
                    return compiler_errors.compileFailFmt(state, "Type function '{s}' must return a type", .{name});
                }
                const t = try intrinsics.denotedType(state, env, ta, v);
                if (ir.involvesUnknown(t)) {
                    return compiler_errors.compileFailFmt(state, "Type function '{s}' returned a type that is not known here", .{name});
                }
                return t;
            },
            .if_expr => |i| {
                const go = (try self.cond(i.condition)) orelse {
                    noteDiag(state, i.condition);
                    return compiler_errors.compileFailFmt(state, "Type function '{s}': an @if condition must fold to a compile-time boolean", .{name});
                };
                if (go) return try self.body(i.body);
                if (i.else_body) |e| return try self.body(e);
                return null;
            },
            .call => |c| {
                if (c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "@fail")) {
                    if (c.args.len != 1) {
                        return compiler_errors.compileFailFmt(state, "@fail expects exactly 1 argument", .{});
                    }
                    const arg = c.args[0];
                    if (arg.* != .literal or arg.literal.literal_type != .string) {
                        return compiler_errors.compileFailFmt(state, "@fail expects a string literal", .{});
                    }
                    noteDiag(state, arg);
                    return compiler_errors.compileFailFmt(state, "{s}", .{arg.literal.value});
                }
                return compiler_errors.compileFailFmt(
                    state,
                    "Type function '{s}' may only contain 'return', '@if' on types, '@fail', and '@alias'/'@type'",
                    .{name},
                );
            },
            else => return compiler_errors.compileFailFmt(
                state,
                "Type function '{s}' may only contain 'return', '@if' on types, '@fail', and '@alias'/'@type'",
                .{name},
            ),
        }
    }
};

/// `max(i64, a, b)`: instantiate for the type arguments, then check the value
/// arguments against the instance's signature.
fn inferGenericCall(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    call_node: *ast.Node,
    c: *const ast.Call,
    name: []const u8,
    template: *ast.Node,
    receiver: ?*ast.Node,
) TypecheckError!ir.Type {
    var qualified: std.ArrayList([]const u8) = .empty;
    defer qualified.deinit(ta.allocator);
    var clean: std.ArrayList([]const u8) = .empty;
    defer clean.deinit(ta.allocator);
    try collectTypeArgs(state, env, ta, c, name, template, &qualified, &clean, null, receiver != null);

    const inst = try generics.instantiateFunction(state, name, template, qualified.items, clean.items, call_node.loc());
    // The instance's signature is resolved lazily, but the call's own type is
    // needed right here (`$r = f(x)` with `f(): Name(T)`). Resolve a type-call
    // return now instead of reporting `unknown`.
    if (state.funcDefPtrByName(inst)) |def| {
        const needs_ret = def.return_ir == null or ir.isUnknown(def.return_ir.?);
        if (needs_ret and def.node.* == .function_decl) {
            if (def.node.function_decl.return_type) |rt| {
                if (from_ast.typeNodeHasCall(rt)) {
                    // Resolving the return type can instantiate new functions and
                    // rehash `state.functions`, so `def` must be re-fetched.
                    intrinsics.resolveTypeExprs(state, env, ta, rt) catch {};
                    if (state.funcDefPtrByName(inst)) |def_after| {
                        def_after.return_ir = from_ast.typeFromAst(rt, state, ta) catch null;
                    }
                }
            }
        }
    }
    // Collect the call's *value* arguments. Type params may sit anywhere in the
    // template signature (`create(a, T)` or `create(T, a)`); when the call
    // lists every parameter (explicit type args), skip those positions. When
    // type args are inferred (`max(3, 9)`), every call arg is a value.
    const all_ps = generics.params(&template.function_decl);
    const tmpl_ps = if (receiver != null and all_ps.len > 0) all_ps[1..] else all_ps;
    var value_arg_nodes: std.ArrayList(*ast.Node) = .empty;
    if (c.args.len == tmpl_ps.len) {
        for (tmpl_ps, c.args) |p, a| {
            if (!generics.isTypeParam(p)) try value_arg_nodes.append(ta.allocator, a);
        }
    } else {
        for (c.args) |a| try value_arg_nodes.append(ta.allocator, a);
    }
    const value_args = try value_arg_nodes.toOwnedSlice(ta.allocator);
    try state.generic_calls.put(call_node, .{
        .instance = inst,
        .template = template,
        .value_args = value_args,
        .receiver = receiver != null,
    });
    const target: state_mod.CallTarget = .{
        .key = inst,
        .receiver_mode = if (receiver != null)
            (if (methodSelfIsPointerLike(state, inst))
                state_mod.ReceiverModeKind.pointer
            else
                state_mod.ReceiverModeKind.value)
        else
            state_mod.ReceiverModeKind.none,
        .generic_instance = inst,
    };
    try state.call_targets.put(call_node, target);
    try state.call_targets.put(c.callee, target);

    var params: std.ArrayList(ir.Type) = .empty;
    defer params.deinit(ta.allocator);
    var rest: ?ir.Type = null;
    var variadic = false;
    _ = try fnParamTypes(state, ta, inst, &params, &rest, &variadic);

    // The receiver is the instance's first value param.
    const offset: usize = if (receiver != null) 1 else 0;
    if (receiver) |recv| {
        if (env.anyConstPlaceRoot(recv)) |recv_name| {
            if (methodSelfIsPointerLike(state, inst)) {
                return compiler_errors.compileFailFmt(state, "Method might mutate constant '{s}'", .{recv_name});
            }
        }
        if (params.items.len > 0) {
            const recv_ty = try inferExpr(state, env, ta, recv);
            _ = try requireMethodReceiver(state, recv_ty, params.items[0], inst, recv);
        }
    }
    // Arguments are checked independently, like a non-generic call: two bad
    // arguments report two diagnostics instead of only the first.
    var arg_failed = false;
    for (value_args, 0..) |a, i| {
        const at = try inferExprRec(state, env, ta, a);
        if (!at.ok) {
            arg_failed = true;
            continue;
        }
        if (i + offset < params.items.len) {
            var ctx_buf: [96]u8 = undefined;
            const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d} of '{s}'", .{ i + 1, ir.cleanTypeName(name) }) catch "argument";
            if (!try assignRec(state, at.ty, params.items[i + offset], ctx, a)) {
                arg_failed = true;
                noteFnDecl(state, inst, "'{s}' is declared here", .{ir.cleanTypeName(name)});
            }
            if (ir.unionContainsEscapingFunc(params.items[i + offset])) {
                validateEscapingTaskArg(state, env, a, at.ty) catch {
                    arg_failed = true;
                };
            }
        }
    }
    if (arg_failed) return ir.TUnknown;
    return try fnReturnType(state, ta, inst);
}

fn checkFuncValueCall(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    fn_ty: ir.Type,
    c: *const ast.Call,
) TypecheckError!void {
    const f = fn_ty.func;
    const named_count = f.params.len;
    // A variadic function value carries its rest parameter as a trailing
    // slice parameter; arguments from that slot on are rest elements,
    // checked (and capture-validated) against the slice's element type.
    const rest_elem: ?ir.Type = blk: {
        if (!f.variadic or named_count == 0) break :blk null;
        const last = ir.peelDefined(f.params[named_count - 1]);
        if (last == .array and last.array.length == null) break :blk last.array.elem.*;
        break :blk null;
    };
    const fixed_count = if (rest_elem != null) named_count - 1 else named_count;
    const any_annotated = blk: {
        for (f.params[0..fixed_count]) |p| {
            if (p != .unknown) break :blk true;
        }
        break :blk false;
    };
    // Count required (non-optional) parameters for minimum arity check
    var required_count: usize = 0;
    for (f.params[0..fixed_count], 0..) |_, i| {
        if (f.param_is_optional.len > i and f.param_is_optional[i]) {
            // optional param - doesn't count toward required
        } else {
            required_count += 1;
        }
    }
    if (!f.variadic and any_annotated and c.args.len < required_count) {
        const d = try ownDisplay(state, fn_ty);
        return compiler_errors.compileFailFmt(state, "Function value '{s}' expected at least {d} arguments, got {d}", .{ d, required_count, c.args.len });
    }
    if (!f.variadic and any_annotated and c.args.len > named_count) {
        const d = try ownDisplay(state, fn_ty);
        return compiler_errors.compileFailFmt(state, "Function value '{s}' expected at most {d} arguments, got {d}", .{ d, named_count, c.args.len });
    }
    const ncheck = @min(c.args.len, fixed_count);
    var i: usize = 0;
    while (i < ncheck) : (i += 1) {
        const at = try inferExpr(state, env, ta, c.args[i]);
        var ctx_buf: [96]u8 = undefined;
        const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d}", .{i + 1}) catch "argument";
        try requireAssignFrom(state, at, f.params[i], ctx, c.args[i]);
        if (ir.unionContainsEscapingFunc(f.params[i])) {
            try validateEscapingTaskArg(state, env, c.args[i], at);
        }
    }
    while (i < c.args.len) : (i += 1) {
        const at = try inferExpr(state, env, ta, c.args[i]);
        if (rest_elem) |elem| {
            var ctx_buf: [96]u8 = undefined;
            const ctx = std.fmt.bufPrint(&ctx_buf, "argument {d}", .{i + 1}) catch "argument";
            try requireAssignFrom(state, at, elem, ctx, c.args[i]);
            if (ir.unionContainsEscapingFunc(elem)) {
                try validateEscapingTaskArg(state, env, c.args[i], at);
            }
        }
    }
}

/// For an array/slice display type (`[N]T`, `[]T`), return the element display
/// string. Returns null for tuples (`[A, B]`) and non-array types.
fn arrayElemDisplay(disp: []const u8) ?[]const u8 {
    if (disp.len < 2 or disp[0] != '[') return null;
    const close = std.mem.indexOfScalar(u8, disp, ']') orelse return null;
    const rest = std.mem.trim(u8, disp[close + 1 ..], " \t");
    if (rest.len == 0) return null;
    return rest;
}

fn constIntIndex(node: *ast.Node) !?i64 {
    if (node.* != .literal) return null;
    const lit = node.literal;
    return switch (lit.literal_type) {
        .number => std.fmt.parseInt(i64, lit.value, 10) catch null,
        .hex => std.fmt.parseInt(i64, lit.value[2..], 16) catch null,
        .octal => std.fmt.parseInt(i64, lit.value[2..], 8) catch null,
        .binary => std.fmt.parseInt(i64, lit.value[2..], 2) catch null,
        else => null,
    };
}

fn inferArrayLiteral(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, a: ast.ArrayLiteral) TypecheckError!ir.Type {
    if (a.type_annotation) |ann| {
        const declared = try from_ast.typeFromAst(ann, state, ta);
        var elem_types: std.ArrayList(ir.Type) = .empty;
        defer elem_types.deinit(ta.allocator);
        var elem_failed = false;
        for (a.elements) |el| {
            const rec = try inferExprRec(state, env, ta, el);
            if (!rec.ok) elem_failed = true;
            try elem_types.append(ta.allocator, if (rec.ok) rec.ty else ir.TUnknown);
        }
        if (elem_failed) return ir.TUnknown;
        const peeled = ir.peelDefined(declared);
        if (peeled == .array) {
            if (peeled.array.length) |len| {
                if (len != a.elements.len) {
                    return compiler_errors.compileFailFmt(
                        state,
                        "Typed array literal has {d} elements but its type declares {d}",
                        .{ a.elements.len, len },
                    );
                }
            }
            // The literal *is* the declared type, so each element flows
            // into the declared element slot: check assignability, and
            // validate captures for escaping `@task` elements — otherwise
            // `([1]Task{ closure })[0]` would launder an unchecked closure
            // through the declared type into `@spawn`.
            const elem_ty = peeled.array.elem.*;
            for (a.elements, elem_types.items) |el, et| {
                if (!try assignRec(state, et, elem_ty, "array element", el)) return ir.TUnknown;
                if (ir.unionContainsEscapingFunc(elem_ty)) {
                    validateEscapingTaskArg(state, env, el, et) catch return ir.TUnknown;
                }
            }
        }
        return declared;
    }
    if (a.elements.len == 0) return try ta.arrayType(ir.TUnknown, 0, false);
    var types: std.ArrayList(ir.Type) = .empty;
    defer types.deinit(ta.allocator);
    var elem_failed = false;
    for (a.elements) |el| {
        const rec = try inferExprRec(state, env, ta, el);
        if (!rec.ok) elem_failed = true;
        try types.append(ta.allocator, if (rec.ok) rec.ty else ir.TUnknown);
    }
    // Elements are already diagnosed individually; the literal has no usable
    // element type for its parent to check against.
    if (elem_failed) return ir.TUnknown;

    // `const […]` — always a deep tuple of element types (TS `as const` style).
    if (env.prefer_literals) return try ta.tupleType(types.items);

    // Homogeneous → fixed array; otherwise heterogeneous tuple.
    var elem = types.items[0];
    var homogeneous = true;
    var i: usize = 1;
    while (i < types.items.len) : (i += 1) {
        const ti = types.items[i];
        if (ir.involvesUnknown(elem) or ir.involvesUnknown(ti)) {
            if (elem == .unknown) elem = ti;
            continue;
        }
        if (elem == .array and ti == .array) {
            if (elem.array.length != null and ti.array.length != null and elem.array.length.? != ti.array.length.?) {
                homogeneous = false;
                break;
            }
            if (!ir.isSubtype(ti.array.elem.*, elem.array.elem.*) and !ir.isSubtype(elem.array.elem.*, ti.array.elem.*)) {
                homogeneous = false;
                break;
            }
            const len = if (elem.array.length != null) elem.array.length else ti.array.length;
            const inner = if (ir.isSubtype(ti.array.elem.*, elem.array.elem.*)) elem.array.elem.* else ti.array.elem.*;
            elem = try ta.arrayType(inner, len, elem.array.is_const and ti.array.is_const);
            continue;
        }
        if (ir.isUntypedNumeric(elem) or ir.isUntypedNumeric(ti)) {
            if (ir.isUntypedNumeric(elem) and ir.isUntypedNumeric(ti)) {
                if (elem == .untyped_float or ti == .untyped_float) {
                    elem = ir.TUntypedFloat;
                }
                continue;
            }
            if (ir.isUntypedNumeric(elem) and ir.widthOf(ir.peelDefined(ti)) != null) {
                if (elem == .untyped_float and !ir.isFloat(ti)) {
                    homogeneous = false;
                    break;
                }
                for (a.elements[0..i]) |prev_el| {
                    try materializeUntypedExpr(state, prev_el, elem, ti, prev_el.loc(), "array element");
                }
                elem = ti;
                continue;
            }
            if (ir.isUntypedNumeric(ti) and ir.widthOf(ir.peelDefined(elem)) != null) {
                if (ti == .untyped_float and !ir.isFloat(elem)) {
                    homogeneous = false;
                    break;
                }
                try materializeUntypedExpr(state, a.elements[i], ti, elem, a.elements[i].loc(), "array element");
                continue;
            }
        }
        if (!ir.isSubtype(ti, elem) and !ir.isSubtype(elem, ti)) {
            homogeneous = false;
            break;
        }
        if (!ir.isSubtype(ti, elem)) elem = ti;
    }
    if (homogeneous) return try ta.arrayType(elem, a.elements.len, false);
    for (types.items, 0..) |*ti, idx| {
        if (ir.isUntypedNumeric(ti.*)) {
            const def_t: ir.Type = if (ti.* == .untyped_float) ir.TF64 else ir.TInt;
            try materializeUntypedExpr(state, a.elements[idx], ti.*, def_t, a.elements[idx].loc(), "tuple element");
            ti.* = def_t;
        }
    }
    return try ta.tupleType(types.items);
}

fn inferStructInit(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, init: ast.StructInit) TypecheckError!ir.Type {
    // A call annotation denotes whichever type its callee returns: a shape
    // (`Make(T)`) or an instantiated generic struct (`Name(T)`).
    var denoted_struct: ?[]const u8 = null;
    if (init.type_expr) |te| {
        if (te.* == .shape_type) return inferAnnotatedShapeInit(state, env, ta, te, init);
        if (from_ast.typeNodeHasCall(te)) {
            try intrinsics.resolveTypeExprs(state, env, ta, te);
            const denoted = try from_ast.typeFromAst(te, state, ta);
            const peeled = ir.peelDefined(denoted);
            if (peeled == .shape) return inferAnnotatedShapeInit(state, env, ta, te, init);
            if (peeled != .struct_) {
                const d = try ownDisplay(state, denoted);
                return compiler_errors.compileFailFmt(state, "Cannot initialize a value of type '{s}' with '{{…}}'", .{d});
            }
            denoted_struct = state.declName(peeled.struct_);
        }
    } else {
        return inferInferredShapeInit(state, env, ta, init);
    }
    const struct_name = denoted_struct orelse blk: {
        const sn = from_ast.resolveStructName(state, init.type_expr.?) orelse {
            return compiler_errors.compileFailFmt(state, "Invalid struct initialization type", .{});
        };
        if (std.mem.indexOfScalar(u8, sn, '.') != null) {
            break :blk path.resolveModuleType(state, sn) catch sn;
        }
        try from_ast.checkStructInitExport(state, init.type_expr.?, sn);
        break :blk sn;
    };

    // `lookupStruct` peels `@alias` / `@type` and lazily registers shape
    // layouts, so an alias of an instantiated struct initializes here too.
    const is_typedef = state.hasTypedefExact(struct_name);
    if (from_ast.lookupStruct(state, struct_name) == null) {
        const bare = ir.cleanTypeName(struct_name);
        if (state.hasStructTemplateExact(struct_name)) {
            return compiler_errors.compileFailFmt(state, "Generic struct '{s}' needs type arguments, e.g. '{s}(T)'", .{ bare, bare });
        }
        if (is_typedef) {
            return compiler_errors.compileFailFmt(state, "Type '{s}' is not an object shape (cannot initialize with '{{…}}')", .{bare});
        }
        // Phase D: a name several modules declare is ambiguous, not unknown.
        if (state.scopedCandidateCount(.struct_t, bare) > 1) {
            return compiler_errors.compileFailFmt(state, "Ambiguous type '{s}': declared in multiple modules; qualify it (e.g. 'mod.{s}')", .{ bare, bare });
        }
        return compiler_errors.compileFailFmt(state, "Unknown struct '{s}'", .{bare});
    }

    const fields_ok = try checkInitAgainstStruct(state, env, ta, struct_name, init);
    if (!fields_ok) return ir.TUnknown;
    if (is_typedef) {
        return try from_ast.resolveNamedType(struct_name, state, ta);
    }
    return .{ .struct_ = state.structIdByName(struct_name) orelse try state.structDeclId(struct_name) };
}

/// Check `{ … }` field values against a named struct's fields (and, under
/// `--strict`, that every non-optional field is provided). Returns false when a
/// field was already diagnosed, so the caller can stop trusting the value.
fn checkInitAgainstStruct(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    struct_name: []const u8,
    init: ast.StructInit,
) TypecheckError!bool {
    var failed = false;
    for (init.fields) |field| {
        const expected = try fieldTypeFromStruct(state, ta, struct_name, field.name);
        if (expected == .unknown) {
            if (from_ast.lookupStruct(state, struct_name)) |def| {
                if (def.types.get(field.name) == null) {
                    compiler_errors.compileFailFmt(state, "Unknown field '{s}' on '{s}'", .{ field.name, ir.cleanTypeName(struct_name) }) catch {};
                    noteStructDecl(state, struct_name, "struct '{s}' is declared here", .{ir.cleanTypeName(struct_name)});
                    failed = true;
                    continue;
                }
            }
        }
        // Cross-module literals may only set `pub` fields (same rule as `.` access).
        if (from_ast.lookupStruct(state, struct_name)) |def| {
            checkStructFieldVisibility(state, &def, field.name, env) catch |err| switch (err) {
                error.CompileError => {
                    failed = true;
                    continue;
                },
                else => |e| return e,
            };
        }
        // A nested `{ … }` takes the field's declared type instead of
        // inferring a structural shape of its own.
        const errors_before = collectedErrorCount();
        const contextual = inferInitAgainstType(state, env, ta, field.value, expected) catch |err| switch (err) {
            error.CompileError => {
                failed = true;
                continue;
            },
            else => |e| return e,
        };
        const got = if (contextual) |t| t else blk: {
            const rec = try inferExprRec(state, env, ta, field.value);
            if (!rec.ok) {
                failed = true;
                continue;
            }
            break :blk rec.ty;
        };
        if (collectedErrorCount() > errors_before) {
            failed = true;
            continue;
        }
        var ctx_buf: [128]u8 = undefined;
        const ctx = std.fmt.bufPrint(&ctx_buf, "Field '{s}' of '{s}'", .{ field.name, ir.cleanTypeName(struct_name) }) catch "Field";
        if (!try assignRec(state, got, expected, ctx, field.value)) {
            noteFieldTypeDecl(state, struct_name, field.name, expected);
            failed = true;
        }
        if (ir.unionContainsEscapingFunc(expected)) {
            validateEscapingTaskArg(state, env, field.value, got) catch {
                failed = true;
            };
        }
    }
    if (failed) return false;
    if (from_ast.lookupStruct(state, struct_name)) |def| {
        // Construction outside the declaring struct may not populate private
        // fields — neither by naming them nor by relying on defaults / omission.
        // Use a static factory in the declaring struct.
        if (!inDeclaringStruct(&def, env)) {
            var mit = def.field_metadata.iterator();
            while (mit.next()) |entry| {
                if (entry.value_ptr.is_public) continue;
                const fname = entry.key_ptr.*;
                var provided = false;
                for (init.fields) |f| {
                    if (std.mem.eql(u8, f.name, fname)) {
                        provided = true;
                        break;
                    }
                }
                if (provided) continue; // already diagnosed as private key above
                compiler_errors.compileFailFmt(
                    state,
                    "Cannot initialize '{s}': field '{s}' is private to struct '{s}'; construct it in the declaring struct (e.g. a static factory)",
                    .{ ir.cleanTypeName(struct_name), fname, ir.cleanTypeName(def.name) },
                ) catch {};
                noteStructDecl(state, struct_name, "struct '{s}' is declared here", .{ir.cleanTypeName(struct_name)});
                failed = true;
            }
            if (failed) return false;
        }
        if (state.strict) {
            var it = def.types.iterator();
            while (it.next()) |entry| {
                const required_name = entry.key_ptr.*;
                const has_default = if (def.field_metadata.get(required_name)) |meta| meta.default != null else false;
                if (!has_default) {
                    var provided = false;
                    for (init.fields) |f| {
                        if (std.mem.eql(u8, f.name, required_name)) {
                            provided = true;
                            break;
                        }
                    }
                    if (!provided) {
                        compiler_errors.compileFailFmt(
                            state,
                            "Missing required field '{s}' in initialization of '{s}'; provide it in the initializer, declare the field optional ('?T'), or give it a default value",
                            .{ required_name, ir.cleanTypeName(struct_name) },
                        ) catch {};
                        noteStructDecl(state, struct_name, "struct '{s}' is declared here", .{ir.cleanTypeName(struct_name)});
                        failed = true;
                    }
                }
            }
        }
    }
    return !failed;
}

/// `$p: { x: f64; y: f64; } = { x: 1.0, y: 2.0 };` — check the literal
/// against the annotated anonymous shape and yield that shape as its type.
fn inferAnnotatedShapeInit(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    type_expr: *ast.Node,
    init: ast.StructInit,
) TypecheckError!ir.Type {
    const shape_t = try from_ast.typeFromAst(type_expr, state, ta);
    if (ir.peelDefined(shape_t) != .shape) {
        return compiler_errors.compileFailFmt(state, "Invalid struct initialization type", .{});
    }
    try checkInitAgainstShape(state, env, ta, shape_t, init);
    return shape_t;
}

/// Check `{ … }` field values against an anonymous shape type.
fn checkInitAgainstShape(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    shape_t: ir.Type,
    init: ast.StructInit,
) TypecheckError!void {
    const fields = switch (ir.peelDefined(shape_t)) {
        .shape => |f| f,
        else => return,
    };
    const display = try ownDisplay(state, shape_t);

    for (init.fields) |field| {
        var expected: ?ir.Type = null;
        for (fields) |sf| {
            if (std.mem.eql(u8, sf.name, field.name)) {
                expected = sf.ty;
                break;
            }
        }
        const exp = expected orelse {
            return compiler_errors.compileFailFmt(state, "Unknown field '{s}' on '{s}'", .{ field.name, display });
        };
        const got = (try inferInitAgainstType(state, env, ta, field.value, exp)) orelse
            try inferExpr(state, env, ta, field.value);
        var ctx_buf: [128]u8 = undefined;
        const ctx = std.fmt.bufPrint(&ctx_buf, "Field '{s}' of '{s}'", .{ field.name, display }) catch "Field";
        try requireAssignFrom(state, got, exp, ctx, field.value);
        if (ir.unionContainsEscapingFunc(exp)) {
            try validateEscapingTaskArg(state, env, field.value, got);
        }
    }
    if (state.strict) {
        for (fields) |sf| {
            if (ir.optionalPayload(ir.peelDefined(sf.ty)) != null) continue;
            var provided = false;
            for (init.fields) |f| {
                if (std.mem.eql(u8, f.name, sf.name)) {
                    provided = true;
                    break;
                }
            }
            if (!provided) {
                return compiler_errors.compileFailFmt(
                    state,
                    "Missing required field '{s}' in initialization of '{s}'; provide it in the initializer or declare the field optional ('?T')",
                    .{ sf.name, display },
                );
            }
        }
    }
}

/// `{ x: 1.0, y: 2.0 }` with no type annotation — infer an anonymous shape
/// whose fields follow the literal's spelling and value types.
fn inferInferredShapeInit(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    init: ast.StructInit,
) TypecheckError!ir.Type {
    var fields: std.ArrayList(ir.ShapeField) = .empty;
    defer fields.deinit(ta.allocator);
    for (init.fields) |field| {
        for (fields.items) |sf| {
            if (std.mem.eql(u8, sf.name, field.name)) {
                return compiler_errors.compileFailFmt(state, "Duplicate field '{s}' in object literal", .{field.name});
            }
        }
        const got = try inferExpr(state, env, ta, field.value);
        try fields.append(ta.allocator, .{ .name = field.name, .ty = got });
    }
    return try ta.shapeType(fields.items);
}

/// `return { x: 1, y: 2 };` where the function declares a struct or shape
/// return type — check the literal against that type and give it that type.
/// Returns null when `v` is not a bare object literal, or the function has no
/// concrete struct/shape return type to check against.
fn inferReturnInit(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    v: *ast.Node,
) TypecheckError!?ir.Type {
    const declared = env.expected_return orelse return null;
    return inferInitAgainstType(state, env, ta, v, declared);
}

/// Type a bare `{ … }` literal against the type the context expects — a named
/// struct or an anonymous shape. Used for `return { … }` and for a literal
/// nested in a field, so `pt: { x: 1, y: 2 }` becomes the field's type.
/// Returns null when `v` is not a bare literal or `expected` is neither.
fn inferInitAgainstType(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    v: *ast.Node,
    expected: ir.Type,
) TypecheckError!?ir.Type {
    if (v.* != .struct_init) return null;
    const init = v.struct_init;
    if (init.type_expr != null) return null;
    if (ir.isUnknown(expected) or ir.isNever(expected)) return null;
    const peeled = ir.peelDefined(expected);
    const t: ?ir.Type = switch (peeled) {
        .struct_ => |id| blk: {
            const name = state.declName(id);
            if (from_ast.lookupStruct(state, name) == null) break :blk null;
            _ = try checkInitAgainstStruct(state, env, ta, name, init);
            break :blk peeled;
        },
        .shape => blk: {
            try checkInitAgainstShape(state, env, ta, peeled, init);
            break :blk peeled;
        },
        else => null,
    };
    const result = t orelse return null;
    try recordExprType(state, v, result);
    return result;
}

fn checkStmt(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!?ir.Type {
    noteDiag(state, node);
    // Install the flow snapshot the dataflow pass computed for this
    // statement (statements with no snapshot keep the ambient overlay).
    if (env.flow_results) |fr| {
        if (fr.stmtEnv(node)) |f| env.flow = f;
    }
    switch (node.*) {
        .declaration => |d| {
            if (d.value.* == .call and d.value.call.callee.* == .primary and std.mem.eql(u8, d.value.call.callee.primary.name, "@import")) {
                if (state.global_types.get(d.name)) |mod| {
                    if (std.mem.startsWith(u8, mod, "module:")) {
                        try env.define(d.name, .{ .struct_ = try state.decls.intern(.module, mod, null) });
                    }
                }
                // Also check $name key style
                var key_buf: [256]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buf, "${s}", .{d.name}) catch "";
                if (state.global_types.get(key)) |mod| {
                    if (std.mem.startsWith(u8, mod, "module:")) {
                        try env.define(d.name, .{ .struct_ = try state.decls.intern(.module, mod, null) });
                        try env.putConstName(d.name);
                    }
                }
                if (d.is_const) try env.putConstName(d.name);
                return null;
            }
            try recordFnAliasIfAny(state, d.name, d.value);
            const alias_target = resolveLocalAliasTarget(state, env, d.value);
            const prev_lit = env.prefer_literals;
            // `@const $k = "x"` → `"x"`; arrays/arithmetic keep ordinary inference.
            // Explicit `const expr` still enables deep literal typing.
            if (d.is_const and d.value.* == .literal) env.prefer_literals = true;
            defer env.prefer_literals = prev_lit;
            const errors_before = collectedErrorCount();
            const value_rec = try inferExprRec(state, env, ta, d.value);
            // A nested failure (say a bad field inside a struct literal) already
            // explains itself; checking the annotation against `unknown` would
            // only add a cascade.
            if (!value_rec.ok or collectedErrorCount() > errors_before) {
                // Keep the name bound as `unknown` so later uses do not cascade
                // into bogus "undeclared" diagnostics.
                try env.define(d.name, ir.TUnknown);
                if (d.is_const) try env.putConstName(d.name);
                return null;
            }
            const value_type = value_rec.ty;
            try rejectTypeValue(state, value_type, "a variable's value");
            // Module-level names only: function locals sharing names like `path` / `args`
            // must not clobber `global_types` (breaks multi-module compile / emit).
            // Module-qualified names (`path.lls::cwd`) ARE module globals and must persist
            // so method calls resolve before those decls are emitted.
            // Only genuine module-level declarations persist into `global_types`;
            // declarations inside a nested block (including a `@comptime` block)
            // are scoped to that block and must not leak outward.
            const persist_global = !env.in_function and env.locals.items.len <= 1;
            if (d.type_annotation) |ann| {
                try intrinsics.resolveTypeExprs(state, env, ta, ann);
                const annot = try from_ast.typeFromAst(ann, state, ta);
                try rejectTypeValue(state, annot, "a variable's type");
                // Bind before checking the initializer: a bad initializer must
                // not leave the name undeclared, or later uses cascade into
                // bogus "Unknown identifier" diagnostics.
                try env.define(d.name, annot);
                var ctx_buf: [160]u8 = undefined;
                const ctx = std.fmt.bufPrint(&ctx_buf, "declaration of '{s}'", .{d.name}) catch "declaration";
                var contextually_typed = false;
                if (d.value.* == .array_literal) {
                    const exp = ir.peelDefined(annot);
                    if (exp == .array) {
                        const al = d.value.array_literal;
                        const length_matches = exp.array.length == null or exp.array.length.? == al.elements.len;
                        if (length_matches) {
                            // Contextual typing for array literals:
                            // When an array literal is declared with an explicit array type
                            // (e.g. `$buf: [3]u8 = [72, 105, 10];`), rather than inferring the literal's
                            // element types as default `i64` and subsequently failing assignment,
                            // propagate the expected element type downward so each element is range-checked
                            // against `annot.elem` (e.g. rejecting literals > 255 for `u8` while accepting
                            // in-range integer literals).
                            for (al.elements) |el| {
                                const elem_type = try inferExpr(state, env, ta, el);
                                try requireAssignAt(state, elem_type, exp.array.elem.*, ctx, d.loc, el);
                                if (ir.unionContainsEscapingFunc(exp.array.elem.*)) {
                                    try validateEscapingTaskArg(state, env, el, elem_type);
                                }
                            }
                            contextually_typed = true;
                        }
                    }
                }
                if (!contextually_typed) try requireAssignAt(state, value_type, annot, ctx, d.loc, d.value);
                if (ir.unionContainsEscapingFunc(annot)) {
                    try validateEscapingTaskArg(state, env, d.value, value_type);
                }
                // Contextual typing: initializer / uses see the annotation width for codegen,
                // but when the target is a union, preserve the concrete evaluated type of the RHS.
                if (ir.peelDefined(annot) == .union_) {
                    if (!ir.isUntypedNumeric(value_type) and ir.peelDefined(value_type) != .int_lit) {
                        try recordExprTypeForced(state, d.value, value_type);
                    }
                } else {
                    try recordExprTypeForced(state, d.value, annot);
                }
                if (persist_global) {
                    const disp = try ownDisplayQualified(state, annot);
                    try state.global_types.put(d.name, disp);
                    try state.global_type_irs.put(d.name, annot);
                }
            } else {
                // Statement-form rebind (`$t = …` is a declaration node):
                // rebinding a name previously declared `@task` is a store
                // into an escaping slot, exactly like an annotated decl.
                if (env.lookupDeclared(d.name)) |prev| {
                    if (ir.unionContainsEscapingFunc(prev)) {
                        try validateEscapingTaskArg(state, env, d.value, value_type);
                    }
                }
                if (state.strict) {
                    if (d.value.* == .array_literal and d.value.array_literal.elements.len == 0) {
                        return compiler_errors.compileFailFmt(state, "Cannot infer the type of local '${s}' from an empty array literal; add an explicit type annotation", .{d.name});
                    }
                    if (value_type == .unknown) {
                        return compiler_errors.compileFailFmt(state, "Cannot infer the type of local '${s}'; add an explicit type annotation", .{d.name});
                    }
                }
                if (ir.isUntypedNumeric(value_type)) {
                    const bound_type: ir.Type = if (d.is_const)
                        value_type
                    else if (value_type == .untyped_float)
                        ir.TF64
                    else
                        ir.TInt;
                    if (!d.is_const) {
                        try materializeUntypedExpr(state, d.value, value_type, bound_type, d.loc, "variable declaration");
                    }
                    try env.define(d.name, bound_type);
                    if (persist_global) {
                        const disp = try ownDisplayQualified(state, bound_type);
                        try state.global_types.put(d.name, disp);
                        try state.global_type_irs.put(d.name, bound_type);
                    }
                } else if (!d.is_const and value_type == .array and ir.isUntypedNumeric(value_type.array.elem.*)) {
                    const elem_def: ir.Type = if (value_type.array.elem.* == .untyped_float) ir.TF64 else ir.TInt;
                    const arr_def = try ta.arrayType(elem_def, value_type.array.length, value_type.array.is_const);
                    if (d.value.* == .array_literal) {
                        for (d.value.array_literal.elements) |el| {
                            try materializeUntypedExpr(state, el, value_type.array.elem.*, elem_def, el.loc(), "array element");
                        }
                    }
                    try recordExprTypeForced(state, d.value, arr_def);
                    try env.define(d.name, arr_def);
                    if (persist_global) {
                        const disp = try ownDisplayQualified(state, arr_def);
                        try state.global_types.put(d.name, disp);
                        try state.global_type_irs.put(d.name, arr_def);
                    }
                } else if (value_type == .struct_) {
                    try env.define(d.name, value_type);
                    if (persist_global) {
                        const disp = try ownDisplayQualified(state, value_type);
                        try state.global_types.put(d.name, disp);
                        try state.global_type_irs.put(d.name, value_type);
                    }
                } else if (value_type == .enum_ or value_type == .enum_lit or
                    value_type == .error_set or value_type == .error_lit or
                    value_type == .str_lit or value_type == .int_lit or value_type == .bool_lit or
                    value_type == .tuple or value_type == .defined or value_type == .shape)
                {
                    try env.define(d.name, value_type);
                    // Non-const integer literals store "i64" in global_types so that
                    // cross-module lookups resolve to a parseable type name rather than
                    // the raw literal value ("10", etc.).  @const preserves the literal
                    // display for singleton type matching.
                    if (persist_global) {
                        const disp = if (value_type == .int_lit and !d.is_const)
                            "i64"
                        else
                            try ownDisplayQualified(state, value_type);
                        try state.global_types.put(d.name, disp);
                        try state.global_type_irs.put(d.name, if (value_type == .int_lit and !d.is_const) ir.TInt else value_type);
                    }
                } else {
                    try env.define(d.name, value_type);
                    // Persist every resolved global type (widths, pointers, arrays,
                    // functions, unions, …) so emit can resolve the binding without
                    // re-inferring it. Skip `error` — the builtin `error` struct would
                    // steal LOAD_FIELD from runtime errors — and unit/bottom/type.
                    if (persist_global and
                        value_type != .unknown and value_type != .void and
                        value_type != .never and value_type != .type_ and
                        value_type != .error_)
                    {
                        const disp = try ownDisplayQualified(state, value_type);
                        try state.global_types.put(d.name, disp);
                        try state.global_type_irs.put(d.name, value_type);
                    }
                }
            }
            if (alias_target) |target| try env.setFnKey(d.name, target);
            if (d.is_const) {
                try env.putConstName(d.name);
                const maybe_cval = state.comptime_node_values.get(d.value) orelse
                    (const_eval.evalExpr(state, null, d.value) catch null);
                if (maybe_cval) |cval| {
                    try checkConstFitsDeclaredWidth(state, d.type_annotation, cval);
                    try state.const_values.put(d.name, cval);
                    try state.comptime_node_values.put(d.value, cval);
                    if (persist_global) {
                        try state.ready_global_consts.put(d.name, {});
                    }
                }
            }
            return null;
        },
        .return_expr => |r| {
            // `return { … };` in a typed function is checked against the
            // declared return type, so the literal does not have to repeat it.
            if (r.return_value) |v| {
                if (try inferReturnInit(state, env, ta, v)) |t| {
                    try rejectTypeValue(state, t, "a return value");
                    return t;
                }
            }
            const t = if (r.return_value) |v| try inferExpr(state, env, ta, v) else ir.TVoid;
            try rejectTypeValue(state, t, "a return value");
            if (env.expected_return) |er| {
                if (er == .never) {
                    if (r.return_value == null) {
                        return compiler_errors.compileFailFmt(state, "Cannot 'return;' from a ': never' function; ': never' must not return (call another ': never' function or loop forever)", .{});
                    }
                    if (t != .never) {
                        return compiler_errors.compileFailFmt(state, "Cannot return a value from a ': never' function; ': never' must not return", .{});
                    }
                }
                if (r.return_value) |v| {
                    requireAssignFrom(state, t, er, "return value", v) catch |err| {
                        noteDeclaredReturn(state, env, er);
                        return err;
                    };
                    if (ir.unionContainsEscapingFunc(er)) {
                        try validateEscapingTaskArg(state, env, v, t);
                    }
                } else {
                    requireAssign(state, t, er, "return value") catch |err| {
                        noteDeclaredReturn(state, env, er);
                        return err;
                    };
                }
            }
            return t;
        },
        // `break value` / `continue` feed the enclosing `@switch`/`@for` — not a discard.
        .break_expr => |br| {
            if (br.value) |v| _ = try inferExpr(state, env, ta, v);
            return null;
        },
        .continue_expr => |c| {
            const label = c.label orelse {
                if (c.value != null) {
                    return compiler_errors.compileFailFmt(state, "'continue' with a value requires a label naming an enclosing @switch", .{});
                }
                return null;
            };
            const frame = env.findLabel(label) orelse {
                return compiler_errors.compileFailFmt(state, "Cannot find loop or @switch with label '{s}'", .{label});
            };
            switch (frame.kind) {
                .switch_ => {
                    const val = c.value orelse {
                        return compiler_errors.compileFailFmt(state, "'continue :{s}' targets a @switch; it requires a value ('continue :{s} <value>')", .{ label, label });
                    };
                    const val_t = try inferExpr(state, env, ta, val);
                    const want = frame.cond_type orelse ir.TUnknown;
                    try requireAssignFrom(state, val_t, want, "continue value", val);
                },
                .loop => {
                    if (c.value != null) {
                        return compiler_errors.compileFailFmt(state, "'continue :{s}' targets a loop; loops continue without a value", .{label});
                    }
                },
                .block, .if_ => return compiler_errors.compileFailFmt(state, "'continue :{s}' is only valid for a loop or @switch label", .{label}),
            }
            return null;
        },
        .defer_stmt => |d| {
            _ = try checkStmt(state, env, ta, d.body);
            return null;
        },
        .type_decl => |*td| {
            // Local `@type` / `@alias` are hoisted before the body is checked,
            // so a type-function RHS (`@alias L = Opt(i64)`) could not be
            // evaluated then. Resolve it here, where `env` is live.
            if (state.local_type_decls.contains(td)) try resolveLocalTypeDecl(state, env, ta, td);
            return null;
        },
        .struct_decl, .enum_decl, .error_decl, .extern_decl => return null,
        .function_decl => |*f| {
            const fn_ty = try inferFunctionDeclExpr(state, env, ta, node, f);
            if (f.name.len > 0) {
                try env.define(f.name, fn_ty);
            }
            return null;
        },
        .block => return try inferExpr(state, env, ta, node),
        else => {
            const t = try inferExpr(state, env, ta, node);
            // Bare expression statement discards the value (emit POP). Warn if error-carrying.
            // Assignments bind the value — not a discard.
            if (node.* != .assignment and !ir.involvesUnknown(t) and ir.isErrorUnion(t)) {
                const loc = node.loc();
                const file_path = if (loc.path.len > 0) loc.path else state.file;
                const line = if (loc.line > 0) loc.line else 1;
                const col = if (loc.column > 0) loc.column else 1;
                compiler_errors.compileWarnAt(
                    state,
                    file_path,
                    line,
                    col,
                    "Error-carrying value discarded; handle with '?', '@isError', '@switch', or bind to a variable",
                    .{},
                );
            }
            return null;
        },
    }
}

fn checkFunction(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    f: *ast.FunctionDecl,
    top_consts: *const std.StringHashMap(void),
    decl_globals: *const std.StringHashMap(ir.Type),
    decl_global_fn_keys: *const std.StringHashMap([]const u8),
) TypecheckError!void {
    var env = Env.init(ta.allocator);
    defer env.deinit();
    env.decl_globals = decl_globals;
    env.decl_global_fn_keys = decl_global_fn_keys;

    // Both tables are fixed before the first function is checked and are already
    // reachable through the shared pointers below — copying them per function
    // cost ~2 hash inserts per (function × module-level name) and dominated
    // compile time on any unit that imports the stdlib.
    env.top_consts = top_consts;
    env.current_fn = f.name;
    // Methods inherit the struct that declared them; free functions have none.
    env.current_struct = if (state.funcDefByName(f.name)) |def| def.owner_struct else null;

    if (f.loc.line > 0) state.diag_line = f.loc.line;
    if (f.loc.column > 0) state.diag_column = f.loc.column;
    if (f.loc.path.len > 0) state.diag_path = f.loc.path;

    const annotated: ?ir.Type = if (f.return_type) |rt| blk: {
        noteDiag(state, rt);
        break :blk try from_ast.typeFromAst(rt, state, ta);
    } else null;
    if (annotated) |a| {
        if (a == .null) {
            return compiler_errors.compileFailFmt(state, "Function return type cannot be 'null'; use 'void' for no result, or '?T' / 'T | null' for optional absence", .{});
        }
    }
    // Two different contracts:
    // • `expected_return` (body return checks) uses the refined display from
    //   refineErrorReturns when it widened the annotation — so an annotated `: Box`
    //   function may `return error(...)` and the caller sees `Box | error`.
    // • `annotated_return` (the `?` policy check) uses the raw annotation —
    //   `?` inside `: i64` is rejected even if refinement ran.
    var expected = annotated;
    if (state.funcDefByName(f.name)) |def| {
        if (def.return_type) |rt| {
            if (from_ast.typeAllowsError(rt) and (annotated == null or !ir.allowsError(annotated.?))) {
                if (def.return_ir) |t| {
                    expected = if (ir.allowsError(t)) t else try ta.unionType(&.{ t, ir.TError });
                } else if (annotated) |a| {
                    expected = try ta.unionType(&.{ a, ir.TError });
                } else {
                    expected = try ta.unionType(&.{ ir.TUnknown, ir.TError });
                }
            }
        }
    }
    env.annotated_return = annotated;
    env.expected_return = expected;
    env.in_function = true;

    try env.pushScope();
    defer env.popScope();

    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => &[_]ast.Param{},
    };
    const is_variadic = switch (f.params.*) {
        .params => |p| p.is_variadic,
        else => false,
    };
    var params_buf: std.ArrayList(ir.Type) = .empty;
    defer params_buf.deinit(ta.allocator);
    var param_is_optional_buf: std.ArrayList(bool) = .empty;
    defer param_is_optional_buf.deinit(ta.allocator);
    var rest_ty: ?ir.Type = null;
    for (plist, 0..) |pnode, i| {
        var t: ir.Type = ir.TUnknown;
        if (pnode.type_annotation) |ann| {
            noteDiag(state, ann);
            t = try from_ast.typeFromAst(ann, state, ta);
        } else if (state.strict) {
            var is_method_self = false;
            if (std.mem.lastIndexOf(u8, f.name, "::")) |idx| {
                const sname = f.name[0..idx];
                if (state.hasStructExact(sname) and i == 0 and std.mem.eql(u8, pnode.name, "self")) {
                    is_method_self = true;
                }
            }
            if (!is_method_self) {
                return compiler_errors.compileFailFmt(state, "Parameter '{s}' of function '{s}' must have an explicit type annotation in strict mode; did you mean '{s}: int'?", .{ pnode.name, f.name, pnode.name });
            }
        }
        if (std.mem.lastIndexOf(u8, f.name, "::")) |idx| {
            const sname = f.name[0..idx];
            // Module-qualified free funcs use `path.lls::name`; only struct keys
            // are methods. A first parameter named `self` is the receiver.
            // Type-level methods are marked `static` (not inferred from params).
            if (state.hasStructExact(sname) and i == 0 and std.mem.eql(u8, pnode.name, "self")) {
                if (f.is_static) {
                    return compiler_errors.compileFailFmt(
                        state,
                        "Static method '{s}' cannot take a 'self' parameter",
                        .{f.name},
                    );
                }
                t = try resolveMethodSelfType(state, ta, sname, pnode.type_annotation != null, t);
            }
        }

        const is_rest = pnode.is_rest;
        if (is_rest and i != plist.len - 1) {
            return compiler_errors.compileFailFmt(state, "Rest parameter must be the last parameter", .{});
        }

        if (is_variadic and i == plist.len - 1) {
            const elem = if (t == .array) t.array.elem.* else (if (t == .unknown) ir.TUnknown else t);
            t = try ta.arrayType(elem, null, true);
            rest_ty = t;
            try env.define(pnode.name, t);
            continue;
        }

        if (pnode.is_optional) {
            t = try ta.unionType(&.{ t, ir.TNull });
        }
        try param_is_optional_buf.append(ta.allocator, pnode.is_optional);
        try params_buf.append(ta.allocator, t);
        try env.define(pnode.name, t);
    }
    if (state.funcDefPtrByName(f.name)) |def_ptr| {
        def_ptr.is_variadic = is_variadic;
        def_ptr.rest_ir = rest_ty;
        if (def_ptr.param_irs == null) {
            def_ptr.param_irs = try ta.allocator.dupe(ir.Type, params_buf.items);
        }
        if (def_ptr.param_is_optional.len == 0) {
            def_ptr.param_is_optional = try ta.allocator.dupe(bool, param_is_optional_buf.items);
        }
        if (scanReturnFunctionTarget(state, f.body)) |rft| {
            def_ptr.return_fn_target = rft;
        }
    }

    // Full CFG-based flow analysis: compute per-statement narrowing
    // snapshots before the walker runs.  `checkStmt` / `inferExpr` install
    // them through `env.flow` as the walk reaches each statement / branch.
    // CFG, entry env and results are arena-owned (freed with typecheck).
    if (try cfg_mod.build(ta.allocator, f.body)) |cfg| {
        var entry = flow_mod.FlowEnv.init(ta.allocator);
        defer entry.deinit();
        var flow_ctx = flow_mod.FlowContext.init(ta.allocator);
        defer flow_ctx.deinit();
        // Seed declared bindings so facts extract against real types. Module
        // globals with resolved types live in `decl_globals` (`env.globals` is
        // only populated for top-level statements); mutable ones are dropped
        // again by `FlowContext.globals` when a call can rebind them. Locals
        // come last so a parameter sharing a name wins.
        {
            var git = decl_globals.iterator();
            while (git.next()) |e| {
                if (e.value_ptr.* == .unknown) continue;
                try entry.put(e.key_ptr.*, e.value_ptr.*);
                if (ir.peelDefined(e.value_ptr.*) == .ptr) {
                    try flow_ctx.ptrs.put(e.key_ptr.*, {});
                }
                if (!top_consts.contains(e.key_ptr.*)) {
                    try flow_ctx.globals.put(e.key_ptr.*, {});
                }
            }
            var git2 = env.globals.iterator();
            while (git2.next()) |e| {
                try entry.put(e.key_ptr.*, e.value_ptr.*);
                if (ir.peelDefined(e.value_ptr.*) == .ptr) {
                    try flow_ctx.ptrs.put(e.key_ptr.*, {});
                }
            }
        }
        for (env.locals.items) |*m| {
            var it = m.iterator();
            while (it.next()) |e| {
                try entry.put(e.key_ptr.*, e.value_ptr.*);
                if (ir.peelDefined(e.value_ptr.*) == .ptr) {
                    try flow_ctx.ptrs.put(e.key_ptr.*, {});
                }
            }
        }
        try flow_mod.collectEscapes(f.body, &flow_ctx.escaped);
        const results = try flow_mod.analyze(state, ta, cfg, entry, &flow_ctx);
        const slot = try ta.allocator.create(flow_mod.FlowResults);
        slot.* = results;
        env.flow_results = slot;
    }

    if (f.body.* == .block) {
        // Statement-boundary recovery: one bad statement no longer hides the
        // rest of the function body.
        for (f.body.block.statements) |s| {
            try checkStmtRec(state, &env, ta, s);
        }
    }

    if (expected) |a| {
        if (state.funcDefPtrByName(f.name)) |def| {
            const disp = try ownDisplayQualified(state, a);
            // `unknown` / `unknown | error` from refineErrorReturns — upgrade the
            // success arm from the body.
            const weak_success = ir.hasUnknownSuccessArm(a);
            if (weak_success) {
                if (try inferReturnTypeFromBody(state, f.body)) |better| {
                    var final = better;
                    if (ir.allowsError(a) and !ir.allowsError(final)) {
                        final = try ta.unionType(&.{ final, ir.TError });
                    }
                    def.return_type = try ownDisplayQualified(state, final);
                    def.return_ir = final;
                } else {
                    def.return_type = disp;
                    if (!ir.isUnknown(a) or def.return_ir == null) def.return_ir = a;
                }
            } else {
                def.return_type = disp;
                if (!ir.isUnknown(a) or def.return_ir == null) def.return_ir = a;
            }
        }
    } else if (state.funcDefPtrByName(f.name)) |def| {
        // Unannotated: refine from return-value types recorded while checking the body
        // (`return sc` after `$sc = @new(...)` is invisible to analyzeBody).
        if (try inferReturnTypeFromBody(state, f.body)) |inferred| {
            const cur_ir = def.return_ir;
            const weak = cur_ir == null or ir.hasUnknownSuccessArm(cur_ir.?) or ir.isBareError(cur_ir.?);
            if (weak) {
                // Preserve `| error` when analyzeBody/refineErrorReturns already saw
                // an error path but body walk only found the success arm.
                var final = inferred;
                const cur_allows_error = if (cur_ir) |c|
                    ir.allowsError(c)
                else if (def.return_type) |c|
                    from_ast.typeAllowsError(c)
                else
                    false;
                if (cur_allows_error and !ir.allowsError(final)) {
                    final = try ta.unionType(&.{ final, ir.TError });
                }
                def.return_type = try ownDisplayQualified(state, final);
                def.return_ir = final;
            }
        } else if (!bodyHasValuedReturn(f.body)) {
            // No valued `return expr`: empty body / only bare `return;` → void.
            // If the body *does* `return <expr>` but inference could not refine
            // (e.g. thin wrappers around natives), leave unknown — never stamp void.
            const weak_ret = if (def.return_ir) |t|
                ir.isUnknown(t) or ir.isNull(t) or ir.hasUnknownSuccessArm(t)
            else
                def.return_type == null;
            if (weak_ret) {
                const cur_ir = def.return_ir;
                const cur_allows_error = if (cur_ir) |c|
                    ir.allowsError(c)
                else if (def.return_type) |c|
                    from_ast.typeAllowsError(c)
                else
                    false;
                const final: ir.Type = if (cur_allows_error)
                    try ta.unionType(&.{ ir.TVoid, ir.TError })
                else
                    ir.TVoid;
                def.return_type = try ownDisplayQualified(state, final);
                def.return_ir = final;
            }
        }
    }

    // Flow-based reachability, the way TypeScript reasons about `never`: a
    // call to a `never` function (or `@fail`) terminates the path, so code
    // after it is unreachable and cannot "fall through" the function.
    const end_reachable = !(try computeNodeTerminationFresh(state, f.body));

    if (annotated) |a| {
        if (a == .never and end_reachable) {
            return compiler_errors.compileFailFmt(state, "Function '{s}' is ': never' but can complete normally; every path must call a ': never' function or loop forever", .{f.name});
        }
    }

    if (state.strict and !std.mem.eql(u8, f.name, "main")) {
        var ret_ir: ?ir.Type = expected;
        if (ret_ir == null) {
            if (state.funcDefByName(f.name)) |def| ret_ir = def.return_ir;
        }
        if (ret_ir) |rt| {
            if (!ir.isVoidSuccess(rt) and !ir.isNever(rt) and end_reachable) {
                // Point at the fall-through path: the last statement of the body
                // (or the declaration when the body is empty).
                var end_line: u32 = f.loc.line;
                switch (f.body.*) {
                    .block => |b| {
                        if (b.statements.len > 0) end_line = b.statements[b.statements.len - 1].loc().line;
                    },
                    else => {},
                }
                return compiler_errors.compileFailFmt(
                    state,
                    "Function '{s}' must return a value on all control paths; add a 'return <value>' on the path ending at line {d}",
                    .{ f.name, end_line },
                );
            }
        }
    }
}

fn functionReturnsNever(state: *state_mod.CompilerState, func_name: []const u8) bool {
    if (std.mem.eql(u8, func_name, "__exit")) return true;
    if (std.mem.eql(u8, func_name, "panic")) return true;
    const def = state.funcDefByName(func_name) orelse return false;
    if (def.return_ir) |t| return ir.isNever(t);
    if (def.node.* == .function_decl) {
        if (def.node.function_decl.return_type) |rt_node| {
            if (rt_node.* == .primary and std.mem.eql(u8, rt_node.primary.name, "never")) return true;
        }
    }
    return false;
}

/// True when any `return <expr>` appears. Bare `return;` does not count as valued.
fn bodyHasValuedReturn(node: *ast.Node) bool {
    return switch (node.*) {
        .return_expr => |r| r.return_value != null,
        .block => |b| blk: {
            for (b.statements) |s| {
                if (bodyHasValuedReturn(s)) break :blk true;
            }
            break :blk false;
        },
        .if_expr => |ife| blk: {
            if (bodyHasValuedReturn(ife.body)) break :blk true;
            if (ife.else_body) |eb| break :blk bodyHasValuedReturn(eb);
            break :blk false;
        },
        .switch_expr => |sw| blk: {
            for (sw.prongs) |p| {
                if (bodyHasValuedReturn(p.body)) break :blk true;
            }
            break :blk false;
        },
        .for_expr => |f| bodyHasValuedReturn(f.body),
        else => false,
    };
}

fn isFailCall(node: *ast.Node) bool {
    if (node.* != .call) return false;
    const callee = node.call.callee;
    return callee.* == .primary and std.mem.eql(u8, callee.primary.name, "@fail");
}

fn callReturnsNever(state: *state_mod.CompilerState, node: *ast.Node) bool {
    if (node.* != .call) return false;
    // `@fail` aborts compilation at this point, so no path through it reaches
    // the fall-through check. Treat it as terminal like a `: never` call.
    if (isFailCall(node)) return true;
    if (resolveCalleeName(state, &node.call)) |name| {
        if (functionReturnsNever(state, name)) return true;
    }
    if (state.type_ir_of_results.get(node)) |t| return ir.isNever(t);
    return false;
}

/// Visit every direct child expression/statement of `node`, discarding the
/// result. Facts for each child (and, recursively, its subtree) are recorded
/// by `computeNodeTermination`'s cache write.
fn visitChildren(state: *state_mod.CompilerState, node: *ast.Node) error{OutOfMemory}!void {
    switch (node.*) {
        .return_expr => |r| if (r.return_value) |v| {
            _ = try computeNodeTermination(state, v);
        },
        .break_expr => |br| if (br.value) |v| {
            _ = try computeNodeTermination(state, v);
        },
        .continue_expr => |c| if (c.value) |v| {
            _ = try computeNodeTermination(state, v);
        },
        .try_expr => |t| _ = try computeNodeTermination(state, t.expression),
        .unwrap_expr => |u| _ = try computeNodeTermination(state, u.expression),
        .declaration => |d| _ = try computeNodeTermination(state, d.value),
        .assignment => |a| {
            _ = try computeNodeTermination(state, a.left);
            _ = try computeNodeTermination(state, a.right);
        },
        .call => |c| {
            _ = try computeNodeTermination(state, c.callee);
            for (c.args) |a| _ = try computeNodeTermination(state, a);
        },
        .binary => |b| {
            _ = try computeNodeTermination(state, b.left);
            _ = try computeNodeTermination(state, b.right);
        },
        .unary => |u| _ = try computeNodeTermination(state, u.arg),
        .member => |m| _ = try computeNodeTermination(state, m.object),
        .index => |ix| {
            _ = try computeNodeTermination(state, ix.object);
            if (ix.index) |i| _ = try computeNodeTermination(state, i);
            if (ix.end) |e| _ = try computeNodeTermination(state, e);
        },
        .array_literal => |a| for (a.elements) |el| {
            _ = try computeNodeTermination(state, el);
        },
        .struct_init => |si| for (si.fields) |f| {
            _ = try computeNodeTermination(state, f.value);
        },
        .error_expr => |e| for (e.args) |a| {
            _ = try computeNodeTermination(state, a);
        },
        .comptime_expr => |ce| _ = try computeNodeTermination(state, ce.expr),
        .for_expr => |f| {
            _ = try computeNodeTermination(state, f.expr);
            _ = try computeNodeTermination(state, f.body);
        },
        .defer_stmt => |d| _ = try computeNodeTermination(state, d.body),
        else => {},
    }
}

fn isLiteralTrue(node: *ast.Node) bool {
    return switch (node.*) {
        .literal => |lit| lit.literal_type == .boolean and std.mem.eql(u8, lit.value, "true"),
        else => false,
    };
}

/// True when `body` contains a `break` that can leave the loop labelled
/// `label`. An unlabelled break only leaves the innermost loop/switch, so it
/// counts only outside any nested one.
fn bodyBreaksLoop(body: *ast.Node, label: ?[]const u8) bool {
    return scanBreak(body, label, false);
}

fn scanBreak(node: *ast.Node, label: ?[]const u8, nested: bool) bool {
    switch (node.*) {
        .break_expr => |br| {
            if (br.label) |l| return if (label) |own| std.mem.eql(u8, l, own) else false;
            return !nested;
        },
        .block => |b| {
            for (b.statements) |s| if (scanBreak(s, label, nested)) return true;
            return false;
        },
        .if_expr => |ife| {
            if (scanBreak(ife.body, label, nested)) return true;
            if (ife.else_body) |eb| return scanBreak(eb, label, nested);
            return false;
        },
        // A nested loop/switch captures unlabelled breaks; labelled breaks
        // that name this loop still escape it (handled above).
        .for_expr => |f| return scanBreak(f.body, label, true),
        .switch_expr => |sw| {
            for (sw.prongs) |p| if (scanBreak(p.body, label, true)) return true;
            return false;
        },
        else => return false,
    }
}

pub fn computeNodeTermination(state: *state_mod.CompilerState, node: *ast.Node) error{OutOfMemory}!bool {
    return computeNodeTerminationFrom(state, node, true);
}

/// Recompute termination, ignoring cached facts. A generic body is checked
/// once per instantiation; the fold maps for `@if (T == …)` change between
/// those checks, so the cached answer from another instance must not be reused.
fn computeNodeTerminationFresh(state: *state_mod.CompilerState, node: *ast.Node) error{OutOfMemory}!bool {
    return computeNodeTerminationFrom(state, node, false);
}

fn computeNodeTerminationFrom(state: *state_mod.CompilerState, node: *ast.Node, use_cache: bool) error{OutOfMemory}!bool {
    if (use_cache) {
        if (state.terminates.get(node)) |cached| return cached;
    }

    const is_term = switch (node.*) {
        .return_expr, .break_expr, .continue_expr => blk: {
            try visitChildren(state, node);
            break :blk true;
        },
        .call => blk: {
            try visitChildren(state, node);
            break :blk callReturnsNever(state, node);
        },
        .block => |b| blk: {
            var term = false;
            // No short-circuit: dead code after a terminator still gets facts.
            for (b.statements) |s| {
                if (try computeNodeTerminationFrom(state, s, use_cache)) term = true;
            }
            break :blk term;
        },
        .if_expr => |ife| blk: {
            _ = try computeNodeTerminationFrom(state, ife.condition, use_cache);
            if (ife.pipe_value) |pv| _ = try computeNodeTerminationFrom(state, pv, use_cache);
            if (state.comptime_if_folds.get(node)) |go| {
                if (go) break :blk try computeNodeTerminationFrom(state, ife.body, use_cache);
                if (ife.else_body) |eb| break :blk try computeNodeTerminationFrom(state, eb, use_cache);
                break :blk false;
            }
            const then_term = try computeNodeTerminationFrom(state, ife.body, use_cache);
            const else_term = if (ife.else_body) |eb|
                try computeNodeTerminationFrom(state, eb, use_cache)
            else
                false;
            break :blk then_term and else_term;
        },
        .switch_expr => |sw| blk: {
            _ = try computeNodeTerminationFrom(state, sw.condition, use_cache);
            // Comptime-specialized `@switch`: the live prong decides.
            if (state.comptime_switch_folds.get(node)) |live| {
                if (live >= sw.prongs.len) break :blk false;
                break :blk try computeNodeTerminationFrom(state, sw.prongs[live].body, use_cache);
            }
            var has_else = false;
            var all_term = sw.prongs.len > 0;
            for (sw.prongs) |p| {
                if (p.is_else) has_else = true;
                for (p.patterns) |pat| _ = try computeNodeTerminationFrom(state, pat, use_cache);
                if (!try computeNodeTerminationFrom(state, p.body, use_cache)) all_term = false;
            }
            break :blk has_else and all_term;
        },
        .for_expr => |fe| blk: {
            _ = try computeNodeTerminationFrom(state, fe.expr, use_cache);
            _ = try computeNodeTerminationFrom(state, fe.body, use_cache);
            // `@for (true)` with no `break` that leaves the loop never
            // falls through — the same reasoning as `while (true)`.
            if (!isLiteralTrue(fe.expr) or bodyBreaksLoop(fe.body, fe.label)) break :blk false;
            break :blk true;
        },
        else => blk: {
            try visitChildren(state, node); // for/defer/call-like/leaf nodes
            break :blk false;
        },
    };

    try state.terminates.put(node, is_term);
    return is_term;
}

pub fn recordControlFlowFacts(state: *state_mod.CompilerState, doc: *ast.Document) error{OutOfMemory}!void {
    var it = state.functions.valueIterator();
    while (it.next()) |def| {
        if (def.node.* == .function_decl) {
            _ = try computeNodeTermination(state, def.node.function_decl.body);
        }
    }
    for (doc.statements) |s| {
        switch (s.*) {
            .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => continue,
            else => _ = try computeNodeTermination(state, s),
        }
    }
    for (state.module_docs.items) |mdoc| {
        for (mdoc.statements) |s| {
            switch (s.*) {
                .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => continue,
                else => _ = try computeNodeTermination(state, s),
            }
        }
    }
}

/// Infer a function's return type from the IR recorded for its return
/// expressions. Null means no valued return and no error path.
fn inferReturnTypeFromBody(state: *state_mod.CompilerState, body: *ast.Node) TypecheckError!?ir.Type {
    var success: ?ir.Type = null;
    var has_error = false;
    try walkReturnTypes(state, body, &success, &has_error);
    if (success) |s| {
        if (has_error and !ir.allowsError(s)) {
            return try state.typeAlloc().unionType(&.{ s, ir.TError });
        }
        return s;
    }
    // Keep a success arm open — pure `error` breaks `T = f()?` when f's success
    // type is not yet refined (call-order / mutual recursion).
    // If the function has no valued return statements, normal flow falls
    // through to void, so the return type is `void | error`.
    if (has_error) {
        if (!bodyHasValuedReturn(body)) {
            return try state.typeAlloc().unionType(&.{ ir.TVoid, ir.TError });
        }
        return try state.typeAlloc().unionType(&.{ ir.TUnknown, ir.TError });
    }
    return null;
}

fn walkReturnTypes(
    state: *state_mod.CompilerState,
    node: *ast.Node,
    success: *?ir.Type,
    has_error: *bool,
) TypecheckError!void {
    switch (node.*) {
        .return_expr => |r| {
            if (r.return_value) |v| {
                if (v.* == .error_expr) {
                    has_error.* = true;
                } else if (state.type_ir_of_results.get(v)) |t| {
                    if (ir.allowsError(t)) {
                        has_error.* = true;
                        const payload = try ir.unwrapError(state.typeAlloc(), t);
                        if (!ir.isUnknown(payload) and !ir.isNull(payload) and !ir.isNever(payload)) {
                            if (success.* == null) success.* = payload;
                        }
                    } else if (!ir.isUnknown(t) and !ir.isNull(t)) {
                        if (success.* == null) success.* = t;
                    }
                } else if (v.* == .call) {
                    // Callee already refined to an error-carrying return (e.g. `self.fail`).
                    if (v.call.callee.* == .member and v.call.callee.member.property.* == .primary) {
                        const prop = v.call.callee.member.property.primary.name;
                        const object = v.call.callee.member.object;
                        if (object.* == .primary and std.mem.eql(u8, object.primary.name, "self")) {
                            var it = state.functions.iterator();
                            while (it.next()) |e| {
                                const fname = state.declName(e.key_ptr.*);
                                if (std.mem.endsWith(u8, fname, prop)) {
                                    const prefix_len = fname.len - prop.len;
                                    if (prefix_len >= 2 and std.mem.eql(u8, fname[prefix_len - 2 .. prefix_len], "::")) {
                                        if (e.value_ptr.return_ir) |rt| {
                                            if (ir.allowsError(rt)) has_error.* = true;
                                        } else if (e.value_ptr.return_type) |rt| {
                                            if (from_ast.typeAllowsError(rt)) has_error.* = true;
                                        }
                                    }
                                }
                            }
                        }
                    } else if (v.call.callee.* == .primary) {
                        if (state.funcDefByName(v.call.callee.primary.name)) |def| {
                            if (def.return_ir) |rt| {
                                if (ir.allowsError(rt)) has_error.* = true;
                            } else if (def.return_type) |rt| {
                                if (from_ast.typeAllowsError(rt)) has_error.* = true;
                            }
                        }
                    }
                }
                try walkReturnTypes(state, v, success, has_error);
            }
        },
        // `expr?` propagates error out of the enclosing function.
        .try_expr => |t| {
            has_error.* = true;
            try walkReturnTypes(state, t.expression, success, has_error);
        },
        .declaration => |d| try walkReturnTypes(state, d.value, success, has_error),
        .assignment => |a| {
            try walkReturnTypes(state, a.left, success, has_error);
            try walkReturnTypes(state, a.right, success, has_error);
        },
        .call => |c| {
            try walkReturnTypes(state, c.callee, success, has_error);
            for (c.args) |a| try walkReturnTypes(state, a, success, has_error);
        },
        .binary => |b| {
            try walkReturnTypes(state, b.left, success, has_error);
            try walkReturnTypes(state, b.right, success, has_error);
        },
        .unary => |u| try walkReturnTypes(state, u.arg, success, has_error),
        .member => |m| try walkReturnTypes(state, m.object, success, has_error),
        .index => |ix| {
            try walkReturnTypes(state, ix.object, success, has_error);
            if (ix.index) |i| try walkReturnTypes(state, i, success, has_error);
            if (ix.end) |e| try walkReturnTypes(state, e, success, has_error);
        },
        .block => |b| for (b.statements) |s| try walkReturnTypes(state, s, success, has_error),
        .if_expr => |i| {
            try walkReturnTypes(state, i.condition, success, has_error);
            try walkReturnTypes(state, i.body, success, has_error);
            if (i.else_body) |e| try walkReturnTypes(state, e, success, has_error);
        },
        .switch_expr => |sw| {
            try walkReturnTypes(state, sw.condition, success, has_error);
            for (sw.prongs) |prong| try walkReturnTypes(state, prong.body, success, has_error);
        },
        .for_expr => |f| {
            try walkReturnTypes(state, f.expr, success, has_error);
            try walkReturnTypes(state, f.body, success, has_error);
        },
        .defer_stmt => |d| try walkReturnTypes(state, d.body, success, has_error),
        else => {},
    }
}

fn checkStructFieldTypes(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, s: *const ast.StructDecl) TypecheckError!void {
    const def = state.structDefPtrByName(s.name) orelse return;
    var relayout = false;
    for (s.fields) |field| {
        // Field-boundary recovery: one unresolvable field keeps the rest of
        // the struct (and the compile) going.
        checkOneStructField(state, env, ta, s, def, field, &relayout) catch |err| switch (err) {
            error.CompileError => {
                // Leave the field as `unknown` rather than inheriting a stale
                // or missing entry.
                def.types.put(field.name, "unknown") catch {};
                def.field_irs.put(state.allocator, field.name, ir.TUnknown) catch {};
                continue;
            },
            else => |e| return e,
        };
    }
    // Re-layout with fully-resolved types and C ABI alignment rules.
    var specs: std.ArrayList(layout.FieldSpec) = .empty;
    defer specs.deinit(ta.allocator);
    for (s.fields) |field| {
        try specs.append(ta.allocator, .{ .name = field.name, .type_name = def.types.get(field.name) orelse "int" });
    }
    const laid = try layout.layoutFieldsWithState(state, state.allocator, specs.items);
    def.offsets.deinit();
    def.offsets = laid.offsets;
    def.size = laid.size;
    def.alignment = laid.alignment;
}

/// True when the code being checked is written inside `def`'s body. Field and
/// method privacy is struct-scoped: the declaration's identity is compared,
/// never a module prefix parsed out of a spelled type name.
pub fn inDeclaringStruct(def: *const state_mod.StructDef, env: *const Env) bool {
    // Synthesised layouts (builtin/shape entries) have no declaration to fence.
    const decl = def.id orelse return true;
    const here = env.current_struct orelse return false;
    return decl == here;
}

fn checkStructFieldVisibility(
    state: *state_mod.CompilerState,
    def: *const state_mod.StructDef,
    field_name: []const u8,
    env: *const Env,
) TypecheckError!void {
    const meta = def.field_metadata.get(field_name) orelse return;
    if (meta.is_public or inDeclaringStruct(def, env)) return;
    return compiler_errors.compileFailFmt(
        state,
        "Field '{s}' is private to struct '{s}'",
        .{ field_name, ir.cleanTypeName(def.name) },
    );
}

fn checkOneStructField(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    s: *const ast.StructDecl,
    def: *state_mod.StructDef,
    field: ast.StructField,
    relayout: *bool,
) TypecheckError!void {
    if (field.type_annotation) |ann| {
        const has_call = from_ast.typeNodeHasCall(ann);
        const t = if (has_call) try resolveDeclTypeNode(state, env, ta, ann) else try from_ast.typeFromAst(ann, state, ta);
        try rejectTypeValue(state, t, "a struct field's type");
        const disp = try ownDisplayQualified(state, t);
        try def.types.put(field.name, disp);
        try def.field_irs.put(state.allocator, field.name, t);
        relayout.* = relayout.* or has_call;
    } else if (state.strict) {
        compiler_errors.compileFailFmt(state, "Field '{s}' of struct '{s}' must have an explicit type annotation in strict mode; did you mean '{s}: int'?", .{ field.name, s.name, field.name }) catch {};
    }
    if (field.default) |def_expr| {
        const cval = const_eval.evalExpr(state, null, def_expr) catch null;
        if (cval == null) {
            return compiler_errors.compileFailFmt(state, "Default expression must be constant", .{});
        }
        const got_t = try inferExpr(state, env, ta, def_expr);
        if (field.type_annotation != null) {
            const expected_t = def.field_irs.get(field.name) orelse ir.TUnknown;
            _ = try assignRec(state, got_t, expected_t, "default value of field", def_expr);
        }
    }
    try def.field_metadata.put(state.allocator, field.name, .{
        .is_public = field.is_public or s.is_extern,
        .is_readonly = field.is_readonly,
        .default = field.default,
    });
}

/// Resolve a declaration-level type AST (struct field, signature, typedef) that
/// contains type-returning calls. Their operands must already have known types.
fn resolveDeclTypeNode(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, node: *ast.Node) TypecheckError!ir.Type {
    try intrinsics.resolveTypeExprs(state, env, ta, node);
    const t = try from_ast.typeFromAst(node, state, ta);
    if (ir.involvesUnknown(t)) {
        noteDiag(state, node);
        return compiler_errors.compileFailFmt(state, "Cannot resolve this type here: the '@typeOf' operand has no known type yet; add a type annotation to the declaration it refers to", .{});
    }
    return t;
}

/// Field type of a generic struct instance being laid out (`generics.zig`).
/// Same rules as a declaration-level type: calls are resolved first when the
/// field itself is one (`next: ?*Name(T)` instantiates `Name(T)`).
pub fn resolveStructFieldType(
    state: *state_mod.CompilerState,
    env: *Env,
    ta: ir.TypeAlloc,
    ann: *ast.Node,
) TypecheckError!ir.Type {
    if (from_ast.typeNodeHasCall(ann)) return resolveDeclTypeNode(state, env, ta, ann);
    return from_ast.typeFromAst(ann, state, ta);
}

/// Globals visible to declaration-level type expressions and function bodies:
/// already-typed module globals, plus top-level declarations whose type is
/// statically known (annotated, or initialized with a literal).
fn seedDeclEnv(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, doc: *ast.Document) TypecheckError!void {
    var git = state.global_type_irs.iterator();
    while (git.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.startsWith(u8, k, "$")) continue;
        if (e.value_ptr.* == .unknown) continue;
        try env.globals.put(k, e.value_ptr.*);
    }
    for (doc.statements) |s| {
        if (s.* != .declaration) continue;
        const d = &s.declaration;
        if (env.globals.contains(d.name)) continue;
        noteDiag(state, s);
        if (d.type_annotation) |ann| {
            const t = if (from_ast.typeNodeHasCall(ann)) try resolveDeclTypeNode(state, env, ta, ann) else try from_ast.typeFromAst(ann, state, ta);
            try env.globals.put(d.name, t);
        } else if (d.value.* == .literal) {
            try env.globals.put(d.name, try inferLiteral(ta, d.value.literal, false));
        }
    }
}

/// Infer computed top-level global types before function bodies are checked so
/// a function that reads a global declared later still sees its type. Literal
/// and annotated declarations were already seeded by `seedDeclEnv`; errors are
/// reported by the real top-level pass, so inference failures are skipped here.
fn seedGlobalValueTypes(state: *state_mod.CompilerState, ta: ir.TypeAlloc, doc: *ast.Document, decl_env: *Env) TypecheckError!void {
    var env = Env.init(ta.allocator);
    defer env.deinit();
    try env.pushScope();
    var git = decl_env.globals.iterator();
    while (git.next()) |e| try env.globals.put(e.key_ptr.*, e.value_ptr.*);

    // A value this document declares under a bare name owns that name: a
    // nested module's `$alias` must not shadow it (`$c = 5` vs `$c` inside an
    // imported module).
    var declared: std.StringHashMap(void) = .init(ta.allocator);
    defer declared.deinit();
    for (doc.statements) |s| {
        if (s.* == .declaration) try declared.put(s.declaration.name, {});
    }

    // `$lib = @import(...)` declarations are removed from the statement list by
    // import resolution; the alias lives in `global_type_irs` under a `$` key.
    var mit = state.global_type_irs.iterator();
    while (mit.next()) |e| {
        const key = e.key_ptr.*;
        if (key.len < 2 or key[0] != '$') continue;
        if (!isModuleType(state, e.value_ptr.*)) continue;
        if (declared.contains(key[1..])) continue;
        try decl_env.globals.put(key[1..], e.value_ptr.*);
        try env.globals.put(key[1..], e.value_ptr.*);
    }

    for (doc.statements) |s| {
        if (s.* != .declaration) continue;
        const d = &s.declaration;
        try recordFnAliasIfAny(state, d.name, d.value);
        const alias_target = resolveLocalAliasTarget(state, &env, d.value);
        if (d.is_const) {
            const maybe_cval = state.comptime_node_values.get(d.value) orelse
                (const_eval.evalExpr(state, null, d.value) catch null);
            if (maybe_cval) |cval| {
                try checkConstFitsDeclaredWidth(state, d.type_annotation, cval);
                try state.const_values.put(d.name, cval);
                try state.comptime_node_values.put(d.value, cval);
                try state.ready_global_consts.put(d.name, {});
            }
        }
        const t = env.globals.get(d.name) orelse blk: {
            const inferred = inferExpr(state, &env, ta, d.value) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            break :blk inferred;
        };
        if (t == .unknown or t == .void or t == .never or t == .type_ or t == .error_) continue;
        const disp = try ownDisplayQualified(state, t);
        try state.global_types.put(d.name, disp);
        try state.global_type_irs.put(d.name, t);
        try decl_env.globals.put(d.name, t);
        try env.globals.put(d.name, t);
        if (alias_target) |target| {
            try decl_env.setFnKey(d.name, target);
            try env.setFnKey(d.name, target);
        }
    }
}

/// Top-level `@type` / `@alias` whose RHS is type-returning: the pre-typecheck
/// pass recorded `unknown`; resolve it now and update the typedef.
fn resolveTypeDeclCalls(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, doc: *ast.Document) TypecheckError!void {
    for (doc.statements) |s| {
        if (s.* != .type_decl) continue;
        const td = &s.type_decl;
        if (!from_ast.typeNodeHasCall(td.type_expr)) continue;
        noteDiag(state, s);
        const t = try resolveDeclTypeNode(state, env, ta, td.type_expr);
        try rejectTypeValue(state, t, "a type definition");
        const disp = try ownDisplayQualified(state, t);
        if (state.typedefDefPtrByName(td.name)) |def| {
            def.underlying = disp;
            def.ir = t;
        }
        if (disp.len > 0 and disp[0] == '{') {
            try from_ast.ensureShapeLayoutFromDisplay(state, disp);
            try from_ast.ensureShapeLayoutFromDisplayAs(state, disp, td.name);
        }
    }
}

/// Parameter / return types containing type-returning calls (`b: @typeOf(a)`).
/// Resolved before any body is checked so call sites see the real signature.
fn resolveSignatureTypes(state: *state_mod.CompilerState, env: *Env, ta: ir.TypeAlloc, f: *ast.FunctionDecl) TypecheckError!void {
    const plist = switch (f.params.*) {
        .params => |p| p.params,
        else => &[_]ast.Param{},
    };
    var any_call = from_ast.typeNodeHasCall(f.return_type);
    for (plist) |p| any_call = any_call or from_ast.typeNodeHasCall(p.type_annotation);
    if (!any_call) return;
    // A template's signature only means something once its type params are
    // bound: the declaration is skipped and each instance is resolved below.
    for (plist) |p| if (generics.isTypeParam(p)) return;

    try env.pushScope();
    defer env.popScope();
    for (plist) |p| {
        // `T: type` is a compile-time parameter, not a runtime slot: its
        // annotation is the `type` keyword itself.
        if (generics.isTypeParam(p)) continue;
        var t: ir.Type = ir.TUnknown;
        if (p.type_annotation) |ann| {
            noteDiag(state, ann);
            t = if (from_ast.typeNodeHasCall(ann)) try resolveDeclTypeNode(state, env, ta, ann) else try from_ast.typeFromAst(ann, state, ta);
            try rejectTypeValue(state, t, "a parameter type");
        }
        try env.define(p.name, t);
    }
    if (f.return_type) |rt| {
        noteDiag(state, rt);
        if (from_ast.typeNodeHasCall(rt)) {
            const t = try resolveDeclTypeNode(state, env, ta, rt);
            try rejectTypeValue(state, t, "a return type");
            if (state.funcDefPtrByName(f.name)) |def| {
                def.return_type = try ownDisplayQualified(state, t);
                def.return_ir = t;
            }
        }
    }
}

/// Gradual typecheck: validate annotated returns/params when present; Unknown otherwise.
pub fn typecheck(state: *state_mod.CompilerState, doc: *ast.Document) TypecheckError!void {
    // Recovery reports into the shared collector instead of aborting at the
    // first fault, so a direct caller (tooling, tests) needs one too — the
    // alternative is a silent success after a fault was already printed.
    const collector_mod = @import("../../errors/collector.zig");
    const own_collector = collector_mod.getActive() == null;
    var local_coll: collector_mod.Collector = undefined;
    if (own_collector) {
        local_coll = collector_mod.Collector.init(state.allocator, collector_mod.getDefaultCap());
        collector_mod.setActive(&local_coll);
    }
    const coll = collector_mod.getActive().?;
    defer if (own_collector) {
        collector_mod.clearActive();
        local_coll.deinit();
    };
    errdefer if (own_collector and coll.items.items.len > 0) coll.reportAll();

    // Mirrors the emission gate: unreachable functions are never lowered, so
    // typechecking their bodies only costs time. Signatures, struct fields and
    // top-level statements are still checked in full — they feed callers.
    var reach: ?reachability.Result = null;
    defer if (reach) |*r| r.deinit();
    if (state.typecheck_reachable_only) {
        reach = reachability.compute(state, doc) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.CompileError;
        };
    }
    const ta = state.typeAlloc();

    var decl_env = Env.init(ta.allocator);
    defer decl_env.deinit();
    var nit = state.native_globals.keyIterator();
    while (nit.next()) |n| try decl_env.globals.put(n.*, ir.TUnknown);
    try seedDeclEnv(state, &decl_env, ta, doc);
    try resolveTypeDeclCalls(state, &decl_env, ta, doc);

    for (doc.statements) |s| {
        if (s.* == .struct_decl) {
            checkStructFieldTypes(state, &decl_env, ta, &s.struct_decl) catch |err| switch (err) {
                error.CompileError => continue,
                else => |e| return e,
            };
        }
    }

    for (doc.statements) |s| {
        if (s.* == .function_decl) {
            if (state.hasFuncTemplateExact(s.function_decl.name)) continue;
            resolveSignatureTypes(state, &decl_env, ta, &s.function_decl) catch |err| switch (err) {
                error.CompileError => continue,
                else => |e| return e,
            };
        } else if (s.* == .struct_decl) {
            // A generic struct's methods belong to its instances, not the template.
            if (s.struct_decl.params.len > 0) continue;
            for (s.struct_decl.methods) |m| {
                if (m.* == .function_decl) {
                    resolveSignatureTypes(state, &decl_env, ta, &m.function_decl) catch |err| switch (err) {
                        error.CompileError => continue,
                        else => |e| return e,
                    };
                }
            }
        }
    }

    try seedGlobalValueTypes(state, ta, doc, &decl_env);

    var top_consts = std.StringHashMap(void).init(ta.allocator);
    defer top_consts.deinit();
    for (doc.statements) |s| {
        if (s.* != .declaration) continue;
        const d = &s.declaration;
        const is_imp = (d.value.* == .call and d.value.call.callee.* == .primary and std.mem.eql(u8, d.value.call.callee.primary.name, "@import"));
        if (is_imp or d.is_const) try top_consts.put(d.name, {});
    }

    for (doc.statements) |s| {
        if (s.* == .function_decl) {
            if (state.hasFuncTemplateExact(s.function_decl.name)) continue;
            if (reach) |*r| if (!r.isFunctionReachable(s.function_decl.name)) continue;
            checkFunction(state, ta, &s.function_decl, &top_consts, &decl_env.globals, &decl_env.global_fn_keys) catch |err| switch (err) {
                error.CompileError => continue,
                else => |e| return e,
            };
        } else if (s.* == .struct_decl) {
            if (s.struct_decl.params.len > 0) continue;
            for (s.struct_decl.methods) |m| {
                if (m.* != .function_decl) continue;
                // A method with type params is a template: only its instances
                // are checked, once the params are bound.
                if (generics.isTemplate(&m.function_decl)) continue;
                if (reach) |*r| if (!r.isFunctionReachable(m.function_decl.name)) continue;
                checkFunction(state, ta, &m.function_decl, &top_consts, &decl_env.globals, &decl_env.global_fn_keys) catch |err| switch (err) {
                    error.CompileError => continue,
                    else => |e| return e,
                };
            }
        }
    }

    var env = Env.init(ta.allocator);
    defer env.deinit();

    try env.pushScope();
    var cit = top_consts.keyIterator();

    while (cit.next()) |n| {
        if (state.global_type_irs.get(n.*)) |t| {
            if (isModuleType(state, t)) try env.globals.put(n.*, t);
        }

        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "${s}", .{n.*}) catch continue;

        if (state.global_type_irs.get(key)) |t| {
            if (isModuleType(state, t)) try env.globals.put(n.*, t);
        }

        try env.putConstName(n.*);
    }

    var git = state.global_type_irs.iterator();

    while (git.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.startsWith(u8, k, "$")) {
            const v = e.value_ptr.*;
            if (isModuleType(state, v)) {
                try env.globals.put(k[1..], v);
            }
            continue;
        }
        if (e.value_ptr.* == .unknown) continue;
        try env.globals.put(k, e.value_ptr.*);
    }

    for (doc.statements) |s| {
        switch (s.*) {
            .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .extern_decl => continue,
            else => try checkStmtRec(state, &env, ta, s),
        }
    }

    // Generic instances queued by the calls above (and by each other).
    while (state.pending_instances.items.len > 0) {
        const p = state.pending_instances.orderedRemove(0);
        const f = &state.funcDefByName(p.name).?.node.function_decl;
        const saved_depth = state.instance_depth;
        state.instance_depth = p.depth;
        defer state.instance_depth = saved_depth;
        resolveSignatureTypes(state, &decl_env, ta, f) catch |e| switch (e) {
            error.CompileError => continue,
            else => return instantiationFailed(p, e),
        };
        checkFunction(state, ta, f, &top_consts, &decl_env.globals, &decl_env.global_fn_keys) catch |e| switch (e) {
            error.CompileError => continue,
            else => return instantiationFailed(p, e),
        };
    }

    // Instance methods nobody called were never typechecked; forget them before
    // reachability so a name in the call index cannot pull them in unchecking.
    generics.dropUnusedInstanceMethods(state);

    // Recovered errors leave partially populated caches: the flow/range facts
    // and the cache invariants only hold for a clean typecheck.
    if (coll.hasErrors()) return error.CompileError;

    try recordControlFlowFacts(state, doc);
    try verifyTypeCaches(state);
}

/// Debug invariant: every cached display string is a projection of its IR type.
/// Runs on every typecheck in safety-enabled builds so drift fails loudly.
fn verifyTypeCaches(state: *state_mod.CompilerState) !void {
    if (!std.debug.runtime_safety) return;

    var eit = state.type_ir_of_results.iterator();
    while (eit.next()) |e| {
        const disp = state.type_of_results.get(e.key_ptr.*) orelse
            std.debug.panic("typecheck: expression has IR but no display cache", .{});
        const qualified = try ownDisplayQualified(state, e.value_ptr.*);
        const clean = try ownDisplay(state, e.value_ptr.*);
        if (!std.mem.eql(u8, disp, qualified) and !std.mem.eql(u8, disp, clean)) {
            std.debug.panic("typecheck: expression display '{s}' diverged from IR '{s}'", .{ disp, qualified });
        }
    }

    // Every recorded expression identity must have canonical IR too.
    var rit = state.type_of_results.iterator();
    while (rit.next()) |e| {
        if (!state.type_ir_of_results.contains(e.key_ptr.*)) {
            std.debug.panic("typecheck: expression display '{s}' has no IR record", .{e.value_ptr.*});
        }
    }

    var cit = state.type_call_ir_results.iterator();
    while (cit.next()) |e| {
        const disp = state.type_call_results.get(e.key_ptr.*) orelse
            std.debug.panic("typecheck: type value has IR but no display cache", .{});
        const expected = try ownDisplayQualified(state, e.value_ptr.*);
        if (!std.mem.eql(u8, disp, expected)) {
            std.debug.panic("typecheck: type-value display '{s}' diverged from IR '{s}'", .{ disp, expected });
        }
    }

    // Reverse direction: a display-only identity means a store was written
    // without its canonical IR.
    var rct = state.type_call_results.iterator();
    while (rct.next()) |e| {
        if (!state.type_call_ir_results.contains(e.key_ptr.*)) {
            std.debug.panic("typecheck: type-value display '{s}' has no IR record", .{e.value_ptr.*});
        }
    }

    var git = state.global_type_irs.iterator();
    while (git.next()) |e| {
        const disp = state.global_types.get(e.key_ptr.*) orelse continue;
        const expected = try ownDisplayQualified(state, e.value_ptr.*);
        if (!std.mem.eql(u8, disp, expected)) {
            std.debug.panic("typecheck: global '{s}' display '{s}' diverged from IR '{s}'", .{ e.key_ptr.*, disp, expected });
        }
    }

    var fit = state.functions.iterator();
    while (fit.next()) |e| {
        const def = e.value_ptr;
        if (def.return_ir) |t| {
            const disp = def.return_type orelse
                std.debug.panic("typecheck: function '{s}' has return IR but no display", .{state.declName(e.key_ptr.*)});
            const expected = try ownDisplayQualified(state, t);
            if (!std.mem.eql(u8, disp, expected)) {
                std.debug.panic("typecheck: function '{s}' return display '{s}' diverged from IR '{s}'", .{ state.declName(e.key_ptr.*), disp, expected });
            }
        }
    }

    var tit = state.typedefs.iterator();
    while (tit.next()) |e| {
        const td = e.value_ptr;
        if (td.ir) |t| {
            if (td.stub or td.underlying.len == 0) continue;
            const expected = try ownDisplayQualified(state, t);
            if (!std.mem.eql(u8, td.underlying, expected)) {
                std.debug.panic("typecheck: typedef '{s}' display '{s}' diverged from IR '{s}'", .{ state.declName(e.key_ptr.*), td.underlying, expected });
            }
        }
    }

    var sit = state.structs.iterator();
    while (sit.next()) |e| {
        const def = e.value_ptr;
        var field_it = def.field_irs.iterator();
        while (field_it.next()) |f| {
            const disp = def.types.get(f.key_ptr.*) orelse continue;
            const expected = try ownDisplayQualified(state, f.value_ptr.*);
            if (!std.mem.eql(u8, disp, expected)) {
                std.debug.panic("typecheck: struct '{s}' field '{s}' display '{s}' diverged from IR '{s}'", .{ state.declName(e.key_ptr.*), f.key_ptr.*, disp, expected });
            }
        }
        var disp_it = def.types.iterator();
        while (disp_it.next()) |f| {
            if (!def.field_irs.contains(f.key_ptr.*)) {
                std.debug.panic("typecheck: struct '{s}' field '{s}' display '{s}' has no IR record", .{ state.declName(e.key_ptr.*), f.key_ptr.*, f.value_ptr.* });
            }
        }
    }
}

fn instantiationFailed(p: state_mod.PendingInstance, err: TypecheckError) TypecheckError {
    var buf: [256]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "instantiation of '{s}'", .{p.name}) catch "instantiation";
    report.reportLocationFrameCol(p.site.path, p.site.line, p.site.column, label);
    return err;
}
