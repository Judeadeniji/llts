const std = @import("std");
const ast = @import("../ast/root.zig");
const state_mod = @import("state.zig");
const compile_errors = @import("../errors/compile.zig");

pub const DeclKind = enum {
    variable,
    constant,
    parameter,
    import,
    function,
    struct_type,
    enum_type,
    error_set,
    type_alias,
};

fn kindName(kind: DeclKind) []const u8 {
    return switch (kind) {
        .variable => "variable",
        .constant => "constant",
        .parameter => "parameter",
        .import => "import",
        .function => "function",
        .struct_type => "struct",
        .enum_type => "enum",
        .error_set => "error set",
        .type_alias => "type",
    };
}

pub const UnusedDecl = struct {
    name: []const u8,
    kind: DeclKind,
    loc: ast.Location,

    pub fn formatMessage(self: UnusedDecl, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "unused {s} '{s}'", .{ kindName(self.kind), self.name }) catch "unused declaration";
    }
};

/// A local declaration that hides an outer binding of the same name
/// (outer local, parameter, or top-level declaration).
pub const ShadowDecl = struct {
    name: []const u8,
    shadowed_kind: DeclKind,
    shadowed_line: u32,
    loc: ast.Location,

    pub fn formatMessage(self: ShadowDecl, buf: []u8) []const u8 {
        if (self.shadowed_line > 0) {
            return std.fmt.bufPrint(
                buf,
                "'{s}' shadows {s} '{s}' declared at line {d}",
                .{ self.name, kindName(self.shadowed_kind), self.name, self.shadowed_line },
            ) catch "shadows an earlier declaration";
        }
        return std.fmt.bufPrint(
            buf,
            "'{s}' shadows {s} '{s}'",
            .{ self.name, kindName(self.shadowed_kind), self.name },
        ) catch "shadows an earlier declaration";
    }
};

const TopDecl = struct {
    name: []const u8,
    kind: DeclKind,
    loc: ast.Location,
    is_public: bool,
    node: *ast.Node,
    is_used: bool = false,
};

const LocalVar = struct {
    name: []const u8,
    kind: DeclKind,
    loc: ast.Location,
    is_used: bool = false,
};

const Scope = struct {
    vars: std.ArrayList(LocalVar) = .empty,
};

const Context = struct {
    allocator: std.mem.Allocator,
    doc_path: []const u8,
    /// Optional folds from typecheck; when set, dead `@if` arms are skipped.
    comptime_if_folds: ?*const std.AutoHashMap(*ast.Node, bool) = null,
    /// Optional folds from typecheck; when set, dead `@switch` prongs are skipped.
    comptime_switch_folds: ?*const std.AutoHashMap(*ast.Node, usize) = null,
    top_decls: std.ArrayList(TopDecl) = .empty,
    top_map: std.StringHashMap(usize),
    scopes: std.ArrayList(Scope) = .empty,
    unused_list: std.ArrayList(UnusedDecl) = .empty,
    shadow_list: std.ArrayList(ShadowDecl) = .empty,
    collect_unused: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        doc_path: []const u8,
        folds: ?*const std.AutoHashMap(*ast.Node, bool),
        switch_folds: ?*const std.AutoHashMap(*ast.Node, usize),
    ) Context {
        return .{
            .allocator = allocator,
            .doc_path = doc_path,
            .comptime_if_folds = folds,
            .comptime_switch_folds = switch_folds,
            .top_decls = .empty,
            .top_map = std.StringHashMap(usize).init(allocator),
            .scopes = .empty,
            .unused_list = .empty,
            .shadow_list = .empty,
            .collect_unused = false,
        };
    }

    fn deinit(self: *Context) void {
        self.top_decls.deinit(self.allocator);
        self.top_map.deinit();
        for (self.scopes.items) |*s| s.vars.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        self.unused_list.deinit(self.allocator);
        self.shadow_list.deinit(self.allocator);
    }

    fn isFromDoc(self: *const Context, loc: ast.Location) bool {
        if (loc.path.len == 0) return true;
        return std.mem.eql(u8, loc.path, self.doc_path);
    }

    fn addTopDecl(self: *Context, name: []const u8, kind: DeclKind, loc: ast.Location, is_pub: bool, node: *ast.Node) !void {
        const idx = self.top_decls.items.len;
        try self.top_decls.append(self.allocator, .{
            .name = name,
            .kind = kind,
            .loc = loc,
            .is_public = is_pub,
            .node = node,
            .is_used = false,
        });
        try self.top_map.put(name, idx);
    }

    fn pushScope(self: *Context) !void {
        try self.scopes.append(self.allocator, .{ .vars = .empty });
    }

    fn popScope(self: *Context) !void {
        if (self.scopes.items.len == 0) return;
        var scope = self.scopes.pop().?;
        if (self.collect_unused) {
            for (scope.vars.items) |v| {
                if (!v.is_used) {
                    try self.unused_list.append(self.allocator, .{
                        .name = v.name,
                        .kind = v.kind,
                        .loc = v.loc,
                    });
                }
            }
        }
        scope.vars.deinit(self.allocator);
    }

    fn addLocal(
        self: *Context,
        name: []const u8,
        kind: DeclKind,
        loc: ast.Location,
        worklist: ?*std.ArrayList(usize),
    ) !void {
        if (name.len == 0 or name[0] == '_') return;
        if (self.scopes.items.len == 0) return;

        // Shadowing: an outer local/param or a top-level decl with the same
        // name. Mark the shadowed binding used (the shadow explains why it
        // looks unread — a wrong "unused" warning helps nobody) and record a
        // shadow warning at the hiding declaration instead.
        var shadowed_kind: ?DeclKind = null;
        var shadowed_line: u32 = 0;
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &self.scopes.items[i];
            var j = scope.vars.items.len;
            while (j > 0) {
                j -= 1;
                const v = &scope.vars.items[j];
                if (std.mem.eql(u8, v.name, name)) {
                    v.is_used = true;
                    shadowed_kind = v.kind;
                    shadowed_line = v.loc.line;
                    break;
                }
            }
            if (shadowed_kind != null) break;
        }
        if (shadowed_kind == null) {
            if (self.top_map.get(name)) |top_idx| {
                const decl = &self.top_decls.items[top_idx];
                if (!decl.is_used) {
                    decl.is_used = true;
                    if (worklist) |wl| {
                        wl.append(self.allocator, top_idx) catch {};
                    }
                }
                shadowed_kind = decl.kind;
                shadowed_line = decl.loc.line;
            }
        }
        if (shadowed_kind != null and self.collect_unused) {
            try self.shadow_list.append(self.allocator, .{
                .name = name,
                .shadowed_kind = shadowed_kind.?,
                .shadowed_line = shadowed_line,
                .loc = loc,
            });
        }

        const current = &self.scopes.items[self.scopes.items.len - 1];
        try current.vars.append(self.allocator, .{
            .name = name,
            .kind = kind,
            .loc = loc,
            .is_used = false,
        });
    }

    fn referenceIdentifier(self: *Context, name: []const u8, worklist: ?*std.ArrayList(usize)) void {
        if (name.len == 0) return;
        // 1. Search local scopes from innermost to outermost
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            const scope = &self.scopes.items[i];
            var j = scope.vars.items.len;
            while (j > 0) {
                j -= 1;
                const v = &scope.vars.items[j];
                if (std.mem.eql(u8, v.name, name)) {
                    v.is_used = true;
                    return; // Local shadows outer/top-level!
                }
            }
        }

        // 2. If not found in any local scope, check top-level declarations
        if (self.top_map.get(name)) |top_idx| {
            const decl = &self.top_decls.items[top_idx];
            if (!decl.is_used) {
                decl.is_used = true;
                if (worklist) |wl| {
                    wl.append(self.allocator, top_idx) catch {};
                }
            }
        }
    }
};

fn walkTypeNode(ctx: *Context, node: *ast.Node, worklist: ?*std.ArrayList(usize)) void {
    switch (node.*) {
        .primary => |p| {
            if (p.kind == .identifier or p.kind == .register) {
                ctx.referenceIdentifier(p.name, worklist);
            }
        },
        .pointer_type => |pt| walkTypeNode(ctx, pt.elem, worklist),
        .array_type => |at| walkTypeNode(ctx, at.elem, worklist),
        .union_type => |ut| {
            walkTypeNode(ctx, ut.left, worklist);
            walkTypeNode(ctx, ut.right, worklist);
        },
        .intersection_type => |it| {
            walkTypeNode(ctx, it.left, worklist);
            walkTypeNode(ctx, it.right, worklist);
        },
        .tuple_type => |tt| {
            for (tt.elems) |el| walkTypeNode(ctx, el, worklist);
        },
        .func_type => |ft| {
            for (ft.params) |p| walkTypeNode(ctx, p, worklist);
            if (ft.return_type) |rt| walkTypeNode(ctx, rt, worklist);
        },
        .shape_type => |st| {
            for (st.fields) |f| {
                if (f.type_annotation) |ta| walkTypeNode(ctx, ta, worklist);
            }
        },
        .member => |m| {
            // E.g. mod.Type: object is the module name
            walkNode(ctx, m.object, worklist);
        },
        else => walkNode(ctx, node, worklist),
    }
}

fn walkNode(ctx: *Context, node: *ast.Node, worklist: ?*std.ArrayList(usize)) void {
    switch (node.*) {
        .literal => {},
        .primary => |p| {
            if (p.kind == .identifier or p.kind == .register) {
                ctx.referenceIdentifier(p.name, worklist);
            }
        },
        .binary => |b| {
            walkNode(ctx, b.left, worklist);
            walkNode(ctx, b.right, worklist);
        },
        .unary => |u| walkNode(ctx, u.arg, worklist),
        .assignment => |a| {
            // Plain assignment `x = expr` does not read `x` if `x` is a primary identifier.
            // Compound assignment (e.g. `x += expr`) reads `x`.
            // Field or index assignment (e.g. `x.f = expr`, `x[0] = expr`) reads `x`.
            if (a.operator.len == 1 and a.operator[0] == '=') {
                if (a.left.* != .primary or (a.left.primary.kind != .identifier and a.left.primary.kind != .register)) {
                    walkNode(ctx, a.left, worklist);
                }
            } else {
                walkNode(ctx, a.left, worklist);
            }
            walkNode(ctx, a.right, worklist);
        },
        .call => |c| {
            walkNode(ctx, c.callee, worklist);
            for (c.args, 0..) |arg, ai| {
                // For `@as(Type, val)`, `@sizeOf(Type)`, `@new(a, Type, ...)`
                // the type argument may be an AST node representing a type.
                if (c.callee.* == .primary and std.mem.startsWith(u8, c.callee.primary.name, "@")) {
                    const intr = c.callee.primary.name;
                    // `@fromBytes(T, bytes)` / `@ptrFromInt(T, addr)`: only the leading argument is a type.
                    if (std.mem.eql(u8, intr, "@fromBytes") or std.mem.eql(u8, intr, "@ptrFromInt")) {
                        if (ai == 0) walkTypeNode(ctx, arg, worklist) else walkNode(ctx, arg, worklist);
                        continue;
                    }
                    if (std.mem.eql(u8, intr, "@as") or std.mem.eql(u8, intr, "@sizeOf") or std.mem.eql(u8, intr, "@alignOf") or std.mem.eql(u8, intr, "@zeroed") or std.mem.eql(u8, intr, "@new") or
                        std.mem.eql(u8, intr, "@fieldCount") or std.mem.eql(u8, intr, "@fieldName") or std.mem.eql(u8, intr, "@fieldType") or std.mem.eql(u8, intr, "@fieldOffset"))
                    {
                        walkTypeNode(ctx, arg, worklist);
                        continue;
                    }
                }
                walkNode(ctx, arg, worklist);
            }
        },
        .member => |m| {
            // In member access `obj.prop`, only `obj` is evaluated as an expression.
            walkNode(ctx, m.object, worklist);
        },
        .index => |ix| {
            walkNode(ctx, ix.object, worklist);
            if (ix.index) |start| walkNode(ctx, start, worklist);
            if (ix.end) |end| walkNode(ctx, end, worklist);
        },
        .array_literal => |al| {
            for (al.elements) |el| walkNode(ctx, el, worklist);
        },
        .struct_init => |si| {
            if (si.type_expr) |te| walkTypeNode(ctx, te, worklist);
            for (si.fields) |f| walkNode(ctx, f.value, worklist);
        },
        .try_expr => |te| walkNode(ctx, te.expression, worklist),
        .unwrap_expr => |ue| walkNode(ctx, ue.expression, worklist),
        .error_expr => |ee| {
            for (ee.args) |arg| walkNode(ctx, arg, worklist);
        },
        .declaration => |d| {
            if (d.type_annotation) |ta| walkTypeNode(ctx, ta, worklist);
            walkNode(ctx, d.value, worklist);
            // Local variable added to current scope
            ctx.addLocal(d.name, if (d.is_const) .constant else .variable, d.loc, worklist) catch {};
        },
        .block => |b| {
            ctx.pushScope() catch return;
            for (b.statements) |s| walkNode(ctx, s, worklist);
            ctx.popScope() catch return;
        },
        .return_expr => |r| {
            if (r.return_value) |rv| walkNode(ctx, rv, worklist);
        },
        .break_expr => |br| {
            if (br.value) |bv| walkNode(ctx, bv, worklist);
        },
        .continue_expr => |c| {
            if (c.value) |cv| walkNode(ctx, cv, worklist);
        },
        .defer_stmt => |d| walkNode(ctx, d.body, worklist),
        .if_expr => |i| {
            walkNode(ctx, i.condition, worklist);
            if (i.pipe_value) |pv| walkNode(ctx, pv, worklist);
            // Comptime-specialized `@if`: only the live arm can use bindings.
            if (ctx.comptime_if_folds) |folds| {
                if (folds.get(node)) |go| {
                    if (go) {
                        walkNode(ctx, i.body, worklist);
                    } else if (i.else_body) |eb| {
                        walkNode(ctx, eb, worklist);
                    }
                    return;
                }
            }
            walkNode(ctx, i.body, worklist);
            if (i.else_body) |eb| walkNode(ctx, eb, worklist);
        },
        .switch_expr => |sw| {
            walkNode(ctx, sw.condition, worklist);
            // Comptime-specialized `@switch`: only the live prong can use bindings.
            if (ctx.comptime_switch_folds) |folds| {
                if (folds.get(node)) |live| {
                    if (live < sw.prongs.len) walkNode(ctx, sw.prongs[live].body, worklist);
                    return;
                }
            }
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| walkNode(ctx, pat, worklist);
                walkNode(ctx, prong.body, worklist);
            }
        },
        .for_expr => |f| {
            walkNode(ctx, f.expr, worklist);
            ctx.pushScope() catch return;
            for (f.captures) |c| {
                ctx.addLocal(c.name, .variable, f.loc, worklist) catch {};
            }
            walkNode(ctx, f.body, worklist);
            ctx.popScope() catch return;
        },
        .function_decl => |f| {
            // Function inside another statement or method
            walkFunctionDecl(ctx, f, false, worklist);
        },
        .struct_decl => |s| {
            for (s.fields) |f| {
                if (f.type_annotation) |ta| walkTypeNode(ctx, ta, worklist);
            }
            for (s.methods) |m| {
                if (m.* == .function_decl) {
                    walkFunctionDecl(ctx, m.function_decl, true, worklist);
                }
            }
        },
        .enum_decl => {},
        .error_decl => {},
        .type_decl => |t| walkTypeNode(ctx, t.type_expr, worklist),
        .comptime_expr => |ce| walkNode(ctx, ce.expr, worklist),
        .pointer_type, .array_type, .union_type, .intersection_type, .tuple_type, .func_type, .shape_type => walkTypeNode(ctx, node, worklist),
        else => {},
    }
}

fn walkFunctionDecl(ctx: *Context, f: ast.FunctionDecl, is_struct_method: bool, worklist: ?*std.ArrayList(usize)) void {
    if (f.return_type) |rt| walkTypeNode(ctx, rt, worklist);

    ctx.pushScope() catch return;

    if (f.params.* == .params) {
        for (f.params.params.params, 0..) |p, idx| {
            if (p.type_annotation) |ta| walkTypeNode(ctx, ta, worklist);
            // Skip `self` receiver in struct methods
            if (is_struct_method and idx == 0 and std.mem.eql(u8, p.name, "self")) continue;
            // A `type` parameter is compile-time only: it is never bound at
            // runtime, so "unused" does not apply.
            if (p.type_annotation) |ta| {
                if (ta.* == .primary and (std.mem.eql(u8, ta.primary.name, "type") or std.mem.eql(u8, ta.primary.name, "sendable"))) continue;
            }
            ctx.addLocal(p.name, .parameter, p.loc, worklist) catch {};
        }
    }

    if (f.body.* == .block) {
        for (f.body.block.statements) |s| walkNode(ctx, s, worklist);
    } else {
        walkNode(ctx, f.body, worklist);
    }

    ctx.popScope() catch return;
}

fn lessThan(_: void, a: UnusedDecl, b: UnusedDecl) bool {
    if (a.loc.line != b.loc.line) return a.loc.line < b.loc.line;
    return a.loc.column < b.loc.column;
}

fn lessThanShadow(_: void, a: ShadowDecl, b: ShadowDecl) bool {
    if (a.loc.line != b.loc.line) return a.loc.line < b.loc.line;
    return a.loc.column < b.loc.column;
}

pub const DetectResult = struct {
    unused: []UnusedDecl,
    shadows: []ShadowDecl,
};

pub fn detect(allocator: std.mem.Allocator, doc: *const ast.Document) !DetectResult {
    return detectWithFolds(allocator, doc, null, null);
}

pub fn detectWithFolds(
    allocator: std.mem.Allocator,
    doc: *const ast.Document,
    folds: ?*const std.AutoHashMap(*ast.Node, bool),
    switch_folds: ?*const std.AutoHashMap(*ast.Node, usize),
) !DetectResult {
    var ctx = Context.init(allocator, doc.path, folds, switch_folds);
    defer ctx.deinit();

    // 1. Collect all top-level declarations that belong to this document
    for (doc.statements) |s| {
        if (!ctx.isFromDoc(s.loc())) continue;
        switch (s.*) {
            .declaration => |d| {
                const is_import = d.value.* == .call and d.value.call.callee.* == .primary and std.mem.eql(u8, d.value.call.callee.primary.name, "@import");
                const kind: DeclKind = if (is_import) .import else if (d.is_const) .constant else .variable;
                try ctx.addTopDecl(d.name, kind, d.loc, d.is_public, s);
            },
            .function_decl => |f| {
                try ctx.addTopDecl(f.name, .function, f.loc, f.is_public, s);
            },
            .struct_decl => |sdecl| {
                try ctx.addTopDecl(sdecl.name, .struct_type, sdecl.loc, sdecl.is_public, s);
            },
            .enum_decl => |e| {
                try ctx.addTopDecl(e.name, .enum_type, e.loc, e.is_public, s);
            },
            .error_decl => |e| {
                try ctx.addTopDecl(e.name, .error_set, e.loc, e.is_public, s);
            },
            .type_decl => |t| {
                try ctx.addTopDecl(t.name, .type_alias, t.loc, t.is_public, s);
            },
            else => {},
        }
    }

    // 2. Mark roots (initially reachable top-level declarations)
    var worklist: std.ArrayList(usize) = .empty;
    defer worklist.deinit(allocator);

    for (ctx.top_decls.items, 0..) |*td, i| {
        if (td.is_public or (td.kind == .function and std.mem.eql(u8, td.name, "main"))) {
            td.is_used = true;
            try worklist.append(allocator, i);
        }
    }

    // Top-level executable statements run at startup and act as roots
    for (doc.statements) |s| {
        if (!ctx.isFromDoc(s.loc())) continue;
        switch (s.*) {
            .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .declaration => continue,
            else => {
                // Top-level executable statement (e.g. print, loop, call)
                walkNode(&ctx, s, &worklist);
            },
        }
    }

    // 3. Process worklist transitively
    while (worklist.items.len > 0) {
        const idx = worklist.pop().?;
        const td = &ctx.top_decls.items[idx];
        switch (td.node.*) {
            .function_decl => |f| {
                walkFunctionDecl(&ctx, f, false, &worklist);
            },
            .struct_decl => |s| {
                for (s.fields) |f| {
                    if (f.type_annotation) |ta| walkTypeNode(&ctx, ta, &worklist);
                }
                for (s.methods) |m| {
                    if (m.* == .function_decl) {
                        walkFunctionDecl(&ctx, m.function_decl, true, &worklist);
                    }
                }
            },
            .type_decl => |t| {
                walkTypeNode(&ctx, t.type_expr, &worklist);
            },
            .declaration => |d| {
                if (d.type_annotation) |ta| walkTypeNode(&ctx, ta, &worklist);
                walkNode(&ctx, d.value, &worklist);
            },
            else => {},
        }
    }

    // 4. Any top-level declaration not marked is_used is unused (if not _ prefixed)
    for (ctx.top_decls.items) |td| {
        if (!td.is_used) {
            if (td.name.len > 0 and td.name[0] == '_') continue;
            try ctx.unused_list.append(allocator, .{
                .name = td.name,
                .kind = td.kind,
                .loc = td.loc,
            });
        }
    }

    // 5. Analyze alive functions and methods for unused parameters and local variables
    ctx.collect_unused = true;
    for (ctx.top_decls.items) |td| {
        if (!td.is_used) continue;
        switch (td.node.*) {
            .function_decl => |f| {
                walkFunctionDecl(&ctx, f, false, null);
            },
            .struct_decl => |s| {
                for (s.methods) |m| {
                    if (m.* == .function_decl) {
                        walkFunctionDecl(&ctx, m.function_decl, true, null);
                    }
                }
            },
            else => {},
        }
    }

    for (doc.statements) |s| {
        if (!ctx.isFromDoc(s.loc())) continue;
        switch (s.*) {
            .function_decl, .struct_decl, .enum_decl, .error_decl, .type_decl, .declaration => continue,
            else => {
                walkNode(&ctx, s, null);
            },
        }
    }

    // Sort results deterministically by source location (line, column)
    std.mem.sort(UnusedDecl, ctx.unused_list.items, {}, lessThan);
    std.mem.sort(ShadowDecl, ctx.shadow_list.items, {}, lessThanShadow);

    return .{
        .unused = try allocator.dupe(UnusedDecl, ctx.unused_list.items),
        .shadows = try allocator.dupe(ShadowDecl, ctx.shadow_list.items),
    };
}

pub fn detectAndWarn(state: *state_mod.CompilerState, doc: *const ast.Document) void {
    const result = detectWithFolds(state.allocator, doc, &state.comptime_if_folds, &state.comptime_switch_folds) catch return;
    defer state.allocator.free(result.unused);
    defer state.allocator.free(result.shadows);

    for (result.shadows) |shadow| {
        var msg_buf: [256]u8 = undefined;
        const msg = shadow.formatMessage(&msg_buf);
        const file_path = if (shadow.loc.path.len > 0) shadow.loc.path else doc.path;
        const line = if (shadow.loc.line > 0) shadow.loc.line else 1;
        const col = if (shadow.loc.column > 0) shadow.loc.column else 1;
        compile_errors.compileWarnAt(state, file_path, line, col, "{s}", .{msg});
    }

    for (result.unused) |unused| {
        var msg_buf: [256]u8 = undefined;
        const msg = unused.formatMessage(&msg_buf);
        const file_path = if (unused.loc.path.len > 0) unused.loc.path else doc.path;
        const line = if (unused.loc.line > 0) unused.loc.line else 1;
        const col = if (unused.loc.column > 0) unused.loc.column else 1;
        compile_errors.compileWarnAt(state, file_path, line, col, "{s}", .{msg});
    }
}
