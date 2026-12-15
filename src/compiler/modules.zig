const std = @import("std");
const state_mod = @import("state.zig");
const ir = @import("typecheck/ir.zig");
const ast = @import("../ast/root.zig");
const scanner = @import("../scanner/root.zig");
const parser = @import("../parser/root.zig");
const resources = @import("../resources.zig");
const package_mod = @import("../package/root.zig");
const sys = @import("../io/sys.zig");

const CompilerState = state_mod.CompilerState;
const ModuleError = error{ OutOfMemory, CompileError };
const report = @import("../errors/report.zig");
const compile_err = @import("../errors/compile.zig");
const collector_mod = @import("../errors/collector.zig");

/// Errors recorded so far, used to tell "this import failed" apart from
/// diagnostics inherited from earlier modules.
fn collectedErrorCount() usize {
    if (collector_mod.getActive()) |c| return c.errorCount();
    return 0;
}

fn reportImportStack(state: *CompilerState) void {
    // Print outermost → innermost so the `@import` chain reads like a call stack
    // after the faulting scan/parse frame (already printed).
    var visited: [64][]const u8 = undefined;
    var count: usize = 0;
    var i: isize = @intCast(state.import_stack.items.len);
    i -= 1;
    while (i >= 0) : (i -= 1) {
        const f = state.import_stack.items[@intCast(i)];
        var seen = false;
        for (visited[0..count]) |v| {
            if (std.mem.eql(u8, v, f.path)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        if (count < 64) {
            visited[count] = f.path;
            count += 1;
        }
        var name_buf: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "@import(\"{s}\")", .{f.import_path}) catch "@import";
        report.reportLocationFrameCol(f.path, f.line, f.column, name);
    }
}

/// Resolve `@import` nodes: load, parse, and qualify public decls into `doc`.
pub fn resolveImports(state: *CompilerState, doc: *ast.Document) ModuleError!void {
    var visited = std.StringHashMap(void).init(state.allocator);
    defer visited.deinit();
    if (doc.path.len > 0) {
        const root_norm = std.fs.path.resolve(state.allocator, &.{doc.path}) catch null;
        if (root_norm) |rn| {
            try state.owned.append(state.allocator, rn);
            try visited.put(rn, {});
        }
        try visited.put(doc.path, {});
    }
    try resolveImportsInner(state, doc, null, &visited);
}

pub const ImportSite = struct {
    path: []const u8,
    loc: ast.Location,
};

pub fn getImportSite(node: *ast.Node) ?ImportSite {
    if (node.* == .call) {
        const callee = node.call.callee;
        if (callee.* == .primary and std.mem.eql(u8, callee.primary.name, "@import")) {
            if (node.call.args.len == 1 and node.call.args[0].* == .literal and node.call.args[0].literal.literal_type == .string) {
                return .{
                    .path = node.call.args[0].literal.value,
                    // Point at the path argument, not `@import`: diagnostics and
                    // import-chain frames should underline the module name.
                    .loc = node.call.args[0].loc(),
                };
            }
        }
    }
    return null;
}

/// Resolve an `@import("path")` string to the module key used in qualified names.
pub fn resolveImportKey(state: *CompilerState, from_path: []const u8, import_path: []const u8) ModuleError![]const u8 {
    const resolved = try resolvePath(state, from_path, import_path);
    try state.owned.append(state.allocator, resolved.path);
    return moduleKeyForImport(state, import_path, resolved.path);
}

/// Module keys identify a file in diagnostics and qualified names. Shipped
/// library files use their path relative to the toolchain root (Go-style:
/// import path, not the absolute install location) so output does not depend
/// on where LLTS lives — e.g. `mem.lls`, `io/stream.lls`, `syscall/core.lls`,
/// with `root.lls` collapsed (`mem/root.lls` → `mem.lls`). User/package files
/// keep their absolute path as the key.
pub fn moduleKeyForImport(state: *CompilerState, import_path: []const u8, resolved: []const u8) ModuleError![]const u8 {
    _ = import_path;
    // Shipped library file: derive key from library name + relative path.
    if (try shippedFileKey(state, resolved)) |key| {
        try state.owned.append(state.allocator, key);
        return key;
    }
    return moduleKey(resolved);
}

/// Key for a shipped library file: `<lib_name>/<relative path>` with
/// `root.lls` collapsed (`mem/root.lls` → `mem.lls`). Returns null for
/// non-shipped files.
fn shippedFileKey(state: *CompilerState, resolved: []const u8) ModuleError!?[]const u8 {
    const tc = try state.getToolchain() orelse return null;
    const lib_dir = package_mod.libraryForFile(tc, resolved) orelse return null;
    if (resolved.len <= lib_dir.len) return null;
    if (!std.mem.startsWith(u8, resolved, lib_dir)) return null;
    var rel = resolved[lib_dir.len..];
    if (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) rel = rel[1..];

    // Library name from the manifest dep whose path matches lib_dir.
    var lib_name: ?[]const u8 = null;
    for (tc.manifest.deps) |dep| {
        if (std.mem.eql(u8, dep.path, lib_dir)) {
            lib_name = dep.name;
            break;
        }
    }
    const name = lib_name orelse return null;

    if (rel.len == 0 or std.mem.eql(u8, rel, "root.lls")) {
        const key = try std.fmt.allocPrint(state.allocator, "{s}.lls", .{name});
        return key;
    }
    // Diagnostics always use `/`, matching `@import` spelling.
    if (std.fs.path.sep == '/') {
        return try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{name, rel});
    }
    var buf: []u8 = try state.allocator.alloc(u8, rel.len);
    for (rel, 0..) |c, i| {
        buf[i] = if (c == std.fs.path.sep) '/' else c;
    }
    const key = try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{name, buf});
    state.allocator.free(buf);
    return key;
}

fn treeContainsImport(node: *ast.Node) bool {
    if (getImportSite(node) != null) return true;
    switch (node.*) {
        .function_decl => |f| {
            if (f.return_type) |rt| if (treeContainsImport(rt)) return true;
            return treeContainsImport(f.body);
        },
        .struct_decl => |st| {
            for (st.fields) |field| {
                if (field.type_annotation) |ta| if (treeContainsImport(ta)) return true;
            }
            for (st.methods) |m| if (treeContainsImport(m)) return true;
            return false;
        },
        .enum_decl => {},
        .error_decl => {},
        .block => |b| {
            for (b.statements) |s| if (treeContainsImport(s)) return true;
            return false;
        },
        .declaration => |d| {
            if (d.type_annotation) |ta| if (treeContainsImport(ta)) return true;
            return treeContainsImport(d.value);
        },
        .struct_init => |init| {
            if (init.type_expr) |te| if (treeContainsImport(te)) return true;
            for (init.fields) |f| if (treeContainsImport(f.value)) return true;
            return false;
        },
        .for_expr => |f| {
            if (treeContainsImport(f.expr)) return true;
            return treeContainsImport(f.body);
        },
        .if_expr => |i| {
            if (treeContainsImport(i.condition)) return true;
            if (i.pipe_value) |pv| if (treeContainsImport(pv)) return true;
            if (treeContainsImport(i.body)) return true;
            if (i.else_body) |e| if (treeContainsImport(e)) return true;
            return false;
        },
        .switch_expr => |sw| {
            if (treeContainsImport(sw.condition)) return true;
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| if (treeContainsImport(pat)) return true;
                if (treeContainsImport(prong.body)) return true;
            }
            return false;
        },
        .break_expr => |br| {
            if (br.value) |v| return treeContainsImport(v);
            return false;
        },
        .binary => |b| return treeContainsImport(b.left) or treeContainsImport(b.right),
        .unary => |u| return treeContainsImport(u.arg),
        .assignment => |a| return treeContainsImport(a.left) or treeContainsImport(a.right),
        .call => |c| {
            if (treeContainsImport(c.callee)) return true;
            for (c.args) |a| if (treeContainsImport(a)) return true;
            return false;
        },
        .member => |m| return treeContainsImport(m.object),
        .index => |ix| {
            if (treeContainsImport(ix.object)) return true;
            if (ix.index) |start| if (treeContainsImport(start)) return true;
            if (ix.end) |end| if (treeContainsImport(end)) return true;
            if (ix.type_annotation) |ta| if (treeContainsImport(ta)) return true;
            return false;
        },
        .array_literal => |a| {
            for (a.elements) |e| if (treeContainsImport(e)) return true;
            return false;
        },
        .return_expr => |r| {
            if (r.return_value) |v| return treeContainsImport(v);
            return false;
        },
        .defer_stmt => |d| return treeContainsImport(d.body),
        .try_expr => |t| return treeContainsImport(t.expression),
        .error_expr => |e| return treeContainsImport(e.args[0]),
        .params => |p| {
            for (p.params) |param| {
                if (param.type_annotation) |ta| if (treeContainsImport(ta)) return true;
            }
            return false;
        },
        .array_type => |a| return treeContainsImport(a.elem),
        .tuple_type => |t| {
            for (t.elems) |e| if (treeContainsImport(e)) return true;
            return false;
        },
        .shape_type => |s| {
            for (s.fields) |f| {
                if (f.type_annotation) |ta| if (treeContainsImport(ta)) return true;
            }
            return false;
        },
        .pointer_type => |p| return treeContainsImport(p.elem),
        .union_type => |u| return treeContainsImport(u.left) or treeContainsImport(u.right),
        .intersection_type => |ix| return treeContainsImport(ix.left) or treeContainsImport(ix.right),
        .func_type => |f| {
            for (f.params) |p| if (treeContainsImport(p)) return true;
            if (f.return_type) |rt| return treeContainsImport(rt);
            return false;
        },
        else => {},
    }
    return false;
}

fn loadImportsInTree(
    state: *CompilerState,
    doc: *ast.Document,
    node: *ast.Node,
    current_module: ?[]const u8,
    out: *std.ArrayList(*ast.Node),
    visited: *std.StringHashMap(void),
) ModuleError!void {
    switch (node.*) {
        .function_decl => |f| {
            if (f.return_type) |rt| try loadImportsInTree(state, doc, rt, current_module, out, visited);
            try loadImportsInTree(state, doc, f.body, current_module, out, visited);
        },
        .struct_decl => |st| {
            for (st.fields) |field| {
                if (field.type_annotation) |ta| try loadImportsInTree(state, doc, ta, current_module, out, visited);
            }
            for (st.methods) |m| try loadImportsInTree(state, doc, m, current_module, out, visited);
        },
        .enum_decl => {},
        .error_decl => {},
        .block => |b| {
            for (b.statements) |s| try loadImportsInTree(state, doc, s, current_module, out, visited);
        },
        .declaration => |d| {
            if (getImportSite(d.value)) |imp| {
                // A broken import is already recorded; keep resolving the rest.
                loadModule(state, doc, imp.path, d.name, current_module, out, visited, imp.loc) catch |err| switch (err) {
                    error.CompileError => return,
                    else => |e| return e,
                };
                // A public import re-exports the module under the importing
                // module's namespace (`@const $file = @import(...)`).
                if (d.is_public) {
                    if (current_module) |parent| {
                        const exp_key = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ parent, d.name });
                        try state.owned.append(state.allocator, exp_key);
                        try state.exports.put(exp_key, {});
                    }
                }
            } else {
                if (d.type_annotation) |ta| try loadImportsInTree(state, doc, ta, current_module, out, visited);
                try loadImportsInTree(state, doc, d.value, current_module, out, visited);
            }
        },
        .struct_init => |init| {
            if (init.type_expr) |te| try loadImportsInTree(state, doc, te, current_module, out, visited);
            for (init.fields) |f| try loadImportsInTree(state, doc, f.value, current_module, out, visited);
        },
        .for_expr => |f| {
            try loadImportsInTree(state, doc, f.expr, current_module, out, visited);
            try loadImportsInTree(state, doc, f.body, current_module, out, visited);
        },
        .if_expr => |i| {
            try loadImportsInTree(state, doc, i.condition, current_module, out, visited);
            if (i.pipe_value) |pv| try loadImportsInTree(state, doc, pv, current_module, out, visited);
            try loadImportsInTree(state, doc, i.body, current_module, out, visited);
            if (i.else_body) |e| try loadImportsInTree(state, doc, e, current_module, out, visited);
        },
        .switch_expr => |sw| {
            try loadImportsInTree(state, doc, sw.condition, current_module, out, visited);
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| try loadImportsInTree(state, doc, pat, current_module, out, visited);
                try loadImportsInTree(state, doc, prong.body, current_module, out, visited);
            }
        },
        .break_expr => |br| {
            if (br.value) |v| try loadImportsInTree(state, doc, v, current_module, out, visited);
        },
        .binary => |b| {
            try loadImportsInTree(state, doc, b.left, current_module, out, visited);
            try loadImportsInTree(state, doc, b.right, current_module, out, visited);
        },
        .unary => |u| try loadImportsInTree(state, doc, u.arg, current_module, out, visited),
        .assignment => |a| {
            try loadImportsInTree(state, doc, a.left, current_module, out, visited);
            try loadImportsInTree(state, doc, a.right, current_module, out, visited);
        },
        .call => |c| {
            if (getImportSite(node)) |imp| {
                // A broken import is already recorded; keep resolving the rest.
                loadModule(state, doc, imp.path, null, current_module, out, visited, imp.loc) catch |err| switch (err) {
                    error.CompileError => return,
                    else => |e| return e,
                };
            } else {
                try loadImportsInTree(state, doc, c.callee, current_module, out, visited);
                for (c.args) |a| try loadImportsInTree(state, doc, a, current_module, out, visited);
            }
        },
        .member => |m| try loadImportsInTree(state, doc, m.object, current_module, out, visited),
        .index => |ix| {
            try loadImportsInTree(state, doc, ix.object, current_module, out, visited);
            if (ix.index) |start| try loadImportsInTree(state, doc, start, current_module, out, visited);
            if (ix.end) |end| try loadImportsInTree(state, doc, end, current_module, out, visited);
            if (ix.type_annotation) |ta| try loadImportsInTree(state, doc, ta, current_module, out, visited);
        },
        .array_literal => |a| {
            for (a.elements) |e| try loadImportsInTree(state, doc, e, current_module, out, visited);
        },
        .return_expr => |r| {
            if (r.return_value) |v| try loadImportsInTree(state, doc, v, current_module, out, visited);
        },
        .defer_stmt => |d| try loadImportsInTree(state, doc, d.body, current_module, out, visited),
        .try_expr => |t| try loadImportsInTree(state, doc, t.expression, current_module, out, visited),
        .error_expr => |e| try loadImportsInTree(state, doc, e.args[0], current_module, out, visited),
        .params => |p| {
            for (p.params) |param| {
                if (param.type_annotation) |ta| try loadImportsInTree(state, doc, ta, current_module, out, visited);
            }
        },
        .array_type => |a| {
            try loadImportsInTree(state, doc, a.elem, current_module, out, visited);
        },
        .tuple_type => |t| {
            for (t.elems) |e| try loadImportsInTree(state, doc, e, current_module, out, visited);
        },
        .shape_type => |s| {
            for (s.fields) |f| {
                if (f.type_annotation) |ta| try loadImportsInTree(state, doc, ta, current_module, out, visited);
            }
        },
        .pointer_type => |p| {
            try loadImportsInTree(state, doc, p.elem, current_module, out, visited);
        },
        .union_type => |u| {
            try loadImportsInTree(state, doc, u.left, current_module, out, visited);
            try loadImportsInTree(state, doc, u.right, current_module, out, visited);
        },
        .intersection_type => |ix| {
            try loadImportsInTree(state, doc, ix.left, current_module, out, visited);
            try loadImportsInTree(state, doc, ix.right, current_module, out, visited);
        },
        .func_type => |f| {
            for (f.params) |p| try loadImportsInTree(state, doc, p, current_module, out, visited);
            if (f.return_type) |rt| try loadImportsInTree(state, doc, rt, current_module, out, visited);
        },
        else => {},
    }
}

fn resolveImportsInner(
    state: *CompilerState,
    doc: *ast.Document,
    current_module: ?[]const u8,
    visited: *std.StringHashMap(void),
) ModuleError!void {
    var has_import = false;
    for (doc.statements) |s| {
        if (treeContainsImport(s)) {
            has_import = true;
            break;
        }
    }
    if (!has_import) return;

    var out: std.ArrayList(*ast.Node) = .empty;
    defer out.deinit(state.allocator);

    for (doc.statements) |s| {
        const is_bound_import = s.* == .declaration and getImportSite(s.declaration.value) != null;
        const is_side_effect_import = getImportSite(s) != null;
        if (!is_bound_import and !is_side_effect_import) {
            try out.append(state.allocator, s);
        }
        try loadImportsInTree(state, doc, s, current_module, &out, visited);
    }

    doc.statements = try doc.arena.allocator().dupe(*ast.Node, out.items);
}

fn loadModule(
    state: *CompilerState,
    doc: *ast.Document,
    import_path: []const u8,
    bind_name: ?[]const u8,
    current_module: ?[]const u8,
    out: *std.ArrayList(*ast.Node),
    visited: *std.StringHashMap(void),
    import_loc: ast.Location,
) ModuleError!void {
    const resolved = resolvePath(state, doc.path, import_path) catch {
        const hint = try unresolvedImportHint(state, doc.path, import_path);
        defer state.allocator.free(hint);
        return compile_err.compileFailAt(
            state,
            doc.path,
            import_loc.line,
            import_loc.column,
            "Unknown module '{s}'{s}",
            .{ import_path, hint },
        );
    };
    try state.owned.append(state.allocator, resolved.path);

    // `internal` fence: a directory component named `internal` creates a
    // privacy boundary only code under that directory may cross.
    try checkInternalFence(state, doc.path, resolved.path);

    const key = try moduleKeyForImport(state, import_path, resolved.path);
    if (bind_name) |name| {
        const mod_val = try std.fmt.allocPrint(state.allocator, "module:{s}", .{key});
        try state.owned.append(state.allocator, mod_val);
        const owned_key = try std.fmt.allocPrint(state.allocator, "${s}", .{name});
        try state.owned.append(state.allocator, owned_key);
        // Modules are pseudo-types: interned under the `module` kind so
        // identity checks never parse the `module:` marker spelling.
        const mod_id = try state.decls.intern(.module, mod_val, null);
        // Root-document imports always own the bare `$alias`. Nested imports
        // still register a bare key when free (modules resolve `core.Fd` etc.
        // through it) but must not clobber a binding the root already set —
        // e.g. `$io = @import("io")` vs `std/syscall`'s `pub $io = …`.
        if (current_module == null or !state.global_type_irs.contains(owned_key)) {
            try state.global_types.put(owned_key, mod_val);
            try state.global_type_irs.put(owned_key, .{ .struct_ = mod_id });
        }

        if (current_module) |parent| {
            const owned_pkey = try std.fmt.allocPrint(state.allocator, "${s}::{s}", .{ parent, name });
            try state.owned.append(state.allocator, owned_pkey);
            try state.global_types.put(owned_pkey, mod_val);
            try state.global_type_irs.put(owned_pkey, .{ .struct_ = mod_id });
        }
    }

    if (visited.contains(resolved.path)) return;
    try visited.put(resolved.path, {});

    try state.import_stack.append(state.allocator, .{
        .path = doc.path,
        .line = if (import_loc.line > 0) import_loc.line else 1,
        .column = if (import_loc.column > 0) import_loc.column else 1,
        .import_path = import_path,
    });
    defer _ = state.import_stack.pop();

    // Persist edge so later compile failures in this file can still print the import chain.
    if (!state.import_from.contains(key)) {
        try state.import_from.put(key, state.import_stack.items[state.import_stack.items.len - 1]);
    }

    // A module that cannot be read is recorded and treated as an empty
    // namespace: the remaining imports still resolve.
    const source = sys.readFileAlloc(state.allocator, resolved.path, 16 * 1024 * 1024) catch {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Cannot read import '{s}'", .{resolved.path}) catch "Cannot read import";
        const line = if (import_loc.line > 0) import_loc.line else 1;
        const col = if (import_loc.column > 0) import_loc.column else 1;
        report.reportSourceErrorWithFrame(doc.path, doc.source, line, col, msg, "<compile>");
        reportImportStack(state);
        return;
    };
    try state.owned.append(state.allocator, source);

    _ = state.addSource(key, source) catch {};

    const errors_before = collectedErrorCount();
    var scan_result = scanner.scan(state.allocator, source, key) catch |err| {
        // Only OOM reaches here: the scanner recovers from lexical errors.
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return;
    };
    defer scanner.deinitScanResult(&scan_result);
    if (collectedErrorCount() > errors_before) {
        reportImportStack(state);
        return;
    }

    var parse_diags: std.ArrayList(ast.Diagnostic) = .empty;
    defer parse_diags.deinit(state.allocator);
    var mod_doc = parser.parse(state.allocator, scan_result.tokens.items, key, source, &parse_diags) catch {
        reportImportStack(state);
        return;
    };
    if (mod_doc.diagnostics.len > 0) {
        // Match the scan-error path: report, then skip nested imports /
        // qualify / rewrite. A broken module is an empty namespace for the
        // rest of the compile.
        for (mod_doc.diagnostics) |d| {
            report.reportSourceErrorWithFrame(key, source, d.line, d.column, d.message, "<parse>");
            reportImportStack(state);
        }
        mod_doc.deinit();
        return;
    }
    const owned_doc = try state.allocator.create(ast.Document);
    owned_doc.* = mod_doc;
    // Keep module arenas alive until compile finishes (nodes are referenced from `doc`).
    try state.module_docs.append(state.allocator, owned_doc);

    try resolveImportsInner(state, owned_doc, key, visited);

    var local_map = try collectLocalBindings(state, owned_doc.statements, key);
    defer local_map.deinit();

    for (owned_doc.statements) |ms| {
        try qualifyNode(state, ms, key, &local_map);
    }
    for (owned_doc.statements) |ms| {
        if (isOwnDecl(ms, key)) {
            var bound: std.ArrayList([]const u8) = .empty;
            defer bound.deinit(state.allocator);
            try rewriteModuleRefs(state, ms, &local_map, &bound);
        }
        try out.append(state.allocator, ms);
    }
}

fn isPathImport(import_path: []const u8) bool {
    return std.mem.startsWith(u8, import_path, "./") or std.mem.startsWith(u8, import_path, "../");
}

fn isAbsoluteImport(import_path: []const u8) bool {
    return std.fs.path.isAbsolute(import_path);
}

fn pathExists(path: []const u8) bool {
    sys.access(path) catch return false;
    return true;
}

/// Result of path resolution: the resolved absolute path plus the resolution
/// base root (used for `internal` fence checks).
pub const ResolvedImport = struct {
    path: []const u8,
    base: []const u8,
};

fn unresolvedImportHint(state: *CompilerState, from: []const u8, import_path: []const u8) error{OutOfMemory}![]u8 {
    if (isPathImport(import_path)) {
        return try state.allocator.dupe(u8, " (path imports resolve relative to the importing file)");
    }
    if (isAbsoluteImport(import_path)) {
        return try state.allocator.dupe(u8, " (absolute import path not found)");
    }
    const tc = state.getToolchain() catch null;
    if (tc) |toolchain| {
        const head = if (std.mem.indexOfScalar(u8, import_path, '/')) |at| import_path[0..at] else import_path;
        if (package_mod.findLibrary(toolchain, head) != null) {
            return try std.fmt.allocPrint(
                state.allocator,
                " (shipped library '{s}' exists but '{s}' was not found under it)",
                .{ head, import_path },
            );
        }
    }
    // Bare name: package/project first, then the shipped library set.
    if (state.packages.forFile(from) catch null) |pkg| {
        const head = if (std.mem.indexOfScalar(u8, import_path, '/')) |at| import_path[0..at] else import_path;
        if (pkg.findDep(head) == null and std.mem.indexOfScalar(u8, import_path, '/') == null) {
            return try std.fmt.allocPrint(
                state.allocator,
                " (not a dependency of '{s}' and not a shipped library; add `require {s} path …` to {s} or use ./)",
                .{ pkg.name, import_path, package_mod.ManifestName },
            );
        }
        return try std.fmt.allocPrint(state.allocator, " (looked in package '{s}' at {s})", .{ pkg.name, pkg.dir });
    }
    const roots = resources.formatSearchRoots(state.allocator) catch {
        return try state.allocator.dupe(u8, " (looked under the project root and the LLTS library root)");
    };
    defer state.allocator.free(roots);
    const root = sys.realPathAlloc(state.allocator, ".") catch {
        return try std.fmt.allocPrint(state.allocator, " (looked under the project root and {s})", .{roots});
    };
    defer state.allocator.free(root);
    return try std.fmt.allocPrint(state.allocator, " (looked under project root {s} and {s})", .{ root, roots });
}

/// Resolve an `@import` path.
///
/// - `./x` / `../x` — relative to the importing file
/// - absolute path — as given (optional `.lls` appended)
/// - bare `name` / `name/path` — shipped library set first (library always
///   wins), then declared dependency of the enclosing package, then
///   package-root probe under the enclosing package, then cwd fallback only
///   for files outside the toolchain root
fn resolvePath(state: *CompilerState, from: []const u8, import_path: []const u8) ModuleError!ResolvedImport {
    if (isPathImport(import_path)) {
        const dir = std.fs.path.dirname(from) orelse ".";
        // Directory package: ./sub resolves to sub/root.lls
        const joined_dir = try std.fs.path.join(state.allocator, &.{ dir, import_path, "root.lls" });
        if (pathExists(joined_dir)) {
            const canon = try normalizePath(state, joined_dir);
            return .{ .path = canon, .base = dir };
        }
        state.allocator.free(joined_dir);

        const with_ext = if (std.mem.endsWith(u8, import_path, ".lls"))
            try state.allocator.dupe(u8, import_path)
        else
            try std.fmt.allocPrint(state.allocator, "{s}.lls", .{import_path});
        const joined_file = try std.fs.path.join(state.allocator, &.{ dir, with_ext });
        state.allocator.free(with_ext);
        if (pathExists(joined_file)) {
            const canon = try normalizePath(state, joined_file);
            return .{ .path = canon, .base = dir };
        }
        state.allocator.free(joined_file);
        return error.CompileError;
    }

    if (isAbsoluteImport(import_path)) {
        const with_ext = if (std.mem.endsWith(u8, import_path, ".lls"))
            try state.allocator.dupe(u8, import_path)
        else
            try std.fmt.allocPrint(state.allocator, "{s}.lls", .{import_path});
        sys.accessAbsolute(with_ext) catch {
            state.allocator.free(with_ext);
            return error.CompileError;
        };
        const canon = try normalizePath(state, with_ext);
        return .{ .path = canon, .base = canon };
    }

    // 1. Shipped library set: first segment matches a library in <home>/llts.mod.
    const tc = try state.getToolchain() orelse null;
    if (tc) |toolchain| {
        const slash = std.mem.indexOfScalar(u8, import_path, '/');
        var head = if (slash) |at| import_path[0..at] else import_path;
        const rest = if (slash) |at| import_path[at + 1 ..] else null;
        if (std.mem.endsWith(u8, head, ".lls")) head = head[0 .. head.len - 4];
        if (package_mod.findLibrary(toolchain, head)) |lib_dir| {
            const rel = if (rest) |r| r else "root";
            const path = package_mod.resolveUnderRoot(state.allocator, lib_dir, rel) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.UndeclaredDependency => return error.CompileError,
            };
            return .{ .path = path, .base = lib_dir };
        }
    }

    // 2. Enclosing package: declared dependency, then package-root probe.
    if (state.packages.forFile(from) catch null) |pkg| {
        const path = package_mod.resolveBare(state.allocator, pkg, import_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UndeclaredDependency, error.NotFound => return error.CompileError,
        };
        return .{ .path = path, .base = pkg.dir };
    }

    // 3. No package: cwd-relative fallback, but only outside the toolchain root.
    if (!isUnderToolchainRoot(state, from)) {
        const project = sys.realPathAlloc(state.allocator, ".") catch return error.CompileError;
        defer state.allocator.free(project);
        const path = package_mod.resolveBareInDir(state.allocator, project, import_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.UndeclaredDependency => return error.CompileError,
        };
        return .{ .path = path, .base = project };
    }

    return error.CompileError;
}

/// `internal` fence check. Walking up from the resolved file's directory,
/// each directory component named `internal` requires the importer to be
/// under that directory's parent. This prevents code outside `app/` from
/// importing `app/internal/...`, while allowing code under `app/` (including
/// `app/sub/`) to import it. Public re-exports are allowed: the re-exporting
/// module loads the internal file, consumers use the re-exported symbol
/// without importing the internal path directly.
fn checkInternalFence(state: *CompilerState, importer: []const u8, resolved: []const u8) !void {
    var dir: ?[]const u8 = std.fs.path.dirname(resolved);
    while (dir) |d| {
        const base_name = std.fs.path.basename(d);
        if (std.mem.eql(u8, base_name, "internal")) {
            const parent = std.fs.path.dirname(d) orelse "";
            if (!pathIsUnder(importer, parent)) {
                const hint = try std.fmt.allocPrint(
                    state.allocator,
                    " (internal module '{s}' is only importable by code under '{s}')",
                    .{ resolved, parent },
                );
                defer state.allocator.free(hint);
                return compile_err.compileFailAt(
                    state,
                    importer,
                    0,
                    0,
                    "Cannot import internal module '{s}'{s}",
                    .{ resolved, hint },
                );
            }
        }
        const next = std.fs.path.dirname(d) orelse null;
        if (next == null or std.mem.eql(u8, next orelse "", d)) break;
        dir = next;
    }
}

/// True when `path` lives inside the toolchain library root (so it must not
/// fall through to the cwd fallback).
fn isUnderToolchainRoot(state: *CompilerState, path: []const u8) bool {
    const tc = state.getToolchain() catch null orelse return false;
    return pathIsUnder(path, tc.root);
}

fn pathIsUnder(path: []const u8, root: []const u8) bool {
    if (path.len < root.len) return false;
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    const next = path[root.len];
    return next == '/' or next == '\\';
}

/// Collapse `.` / `..` so diagnostics show `dir/leaf.lls` instead of `dir/././leaf.lls`.
fn normalizePath(state: *CompilerState, path: []const u8) ModuleError![]const u8 {
    const cleaned = try std.fs.path.resolve(state.allocator, &.{path});
    state.allocator.free(path);
    return cleaned;
}

fn collectLocalBindings(
    state: *CompilerState,
    statements: []*ast.Node,
    module_path: []const u8,
) ModuleError!std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(state.allocator);
    errdefer map.deinit();
    for (statements) |s| {
        const name: ?[]const u8 = switch (s.*) {
            .struct_decl => |st| st.name,
            .enum_decl => |e| e.name,
            .error_decl => |e| e.name,
            .type_decl => |t| t.name,
            .function_decl => |f| f.name,
            .declaration => |d| d.name,
            .extern_decl => |e| e.name,
            else => null,
        };
        if (name) |n| {
            if (std.mem.indexOf(u8, n, "::") != null) continue;
            const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ module_path, n });
            try state.owned.append(state.allocator, q);
            try map.put(n, q);
        }
    }
    return map;
}

fn isOwnDecl(node: *ast.Node, mod_key: []const u8) bool {
    const name: ?[]const u8 = switch (node.*) {
        .struct_decl => |st| st.name,
        .enum_decl => |e| e.name,
        .error_decl => |e| e.name,
        .type_decl => |t| t.name,
        .function_decl => |f| f.name,
        .declaration => |d| d.name,
        .extern_decl => |e| e.name,
        else => null,
    };
    if (name) |n| {
        if (!std.mem.startsWith(u8, n, mod_key)) return false;
        if (n.len <= mod_key.len) return false;
        return n[mod_key.len] == ':' and n[mod_key.len + 1] == ':';
    }
    return false;
}

fn qualifyNode(
    state: *CompilerState,
    node: *ast.Node,
    mod_key: []const u8,
    local_map: *std.StringHashMap([]const u8),
) ModuleError!void {
    switch (node.*) {
        .function_decl => |*f| {
            if (std.mem.indexOf(u8, f.name, "::") != null) return;
            f.name = local_map.get(f.name) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, f.name });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (f.is_public) try state.exports.put(f.name, {});
        },
        .declaration => |*d| {
            if (std.mem.indexOf(u8, d.name, "::") != null) return;
            d.name = local_map.get(d.name) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, d.name });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (d.is_public) try state.exports.put(d.name, {});
        },
        .extern_decl => |*e| {
            if (std.mem.indexOf(u8, e.name, "::") != null) return;
            e.name = local_map.get(e.name) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, e.name });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            // Signature types may name module-local types (`*CBuffer`).
            for (e.params) |*p| {
                if (p.type_annotation) |ta| rewriteRefs(ta, local_map);
            }
            if (e.return_type) |rt| rewriteRefs(rt, local_map);
            if (e.data_type) |dt| rewriteRefs(dt, local_map);
            if (e.is_public) try state.exports.put(e.name, {});
        },
        .struct_decl => |*st| {
            if (std.mem.indexOf(u8, st.name, "::") != null) return;
            const short = st.name;
            st.name = local_map.get(short) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, short });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (st.is_public) try state.exports.put(st.name, {});
            for (st.methods) |m| {
                if (m.* != .function_decl) continue;
                const mn = m.function_decl.name;
                // Parser pre-mangles to `Arena::alloc`; requalify under module key.
                if (std.mem.indexOf(u8, mn, "::")) |idx| {
                    const method_short = mn[idx + 2 ..];
                    const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ st.name, method_short });
                    try state.owned.append(state.allocator, q);
                    m.function_decl.name = q;
                    if (st.is_public and m.function_decl.is_public) try state.exports.put(q, {});
                } else {
                    const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ st.name, mn });
                    try state.owned.append(state.allocator, q);
                    m.function_decl.name = q;
                    if (st.is_public and m.function_decl.is_public) try state.exports.put(q, {});
                }
            }
        },
        .enum_decl => |*en| {
            if (std.mem.indexOf(u8, en.name, "::") != null) return;
            const short = en.name;
            en.name = local_map.get(short) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, short });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (en.is_public) try state.exports.put(en.name, {});
        },
        .error_decl => |*ed| {
            if (std.mem.indexOf(u8, ed.name, "::") != null) return;
            const short = ed.name;
            ed.name = local_map.get(short) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, short });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (ed.is_public) try state.exports.put(ed.name, {});
        },
        .type_decl => |*td| {
            if (std.mem.indexOf(u8, td.name, "::") != null) return;
            const short = td.name;
            td.name = local_map.get(short) orelse blk: {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, short });
                try state.owned.append(state.allocator, q);
                break :blk q;
            };
            if (td.is_public) try state.exports.put(td.name, {});
            rewriteRefs(td.type_expr, local_map);
        },
        else => {},
    }
}

fn boundContains(bound: *std.ArrayList([]const u8), name: []const u8) bool {
    for (bound.items) |b| {
        if (std.mem.eql(u8, b, name)) return true;
    }
    return false;
}

fn rewriteModuleRefs(
    state: *CompilerState,
    node: *ast.Node,
    local_map: *std.StringHashMap([]const u8),
    bound: *std.ArrayList([]const u8),
) ModuleError!void {
    switch (node.*) {
        .function_decl => |*f| {
            const mark = bound.items.len;
            if (f.params.* == .params) {
                for (f.params.params.params) |*param| {
                    // Qualify param types before binding names so a param named like a
                    // local type (unlikely) cannot block rewriting the annotation.
                    if (param.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
                    try bound.append(state.allocator, param.name);
                }
            }
            if (f.return_type) |rt| try rewriteModuleRefs(state, rt, local_map, bound);
            try rewriteModuleRefs(state, f.body, local_map, bound);
            bound.shrinkRetainingCapacity(mark);
        },
        .struct_decl => |*st| {
            for (st.fields) |field| {
                if (field.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
            }
            for (st.methods) |m| try rewriteModuleRefs(state, m, local_map, bound);
        },
        .enum_decl => {},
        .error_decl => {},
        .block => |*b| {
            const mark = bound.items.len;
            for (b.statements) |s| try rewriteModuleRefs(state, s, local_map, bound);
            bound.shrinkRetainingCapacity(mark);
        },
        .declaration => |*d| {
            if (d.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
            try rewriteModuleRefs(state, d.value, local_map, bound);
            try bound.append(state.allocator, d.name);
        },
        .primary => |*p| {
            if (p.kind == .identifier) {
                if (local_map.get(p.name)) |q| {
                    if (!boundContains(bound, p.name)) p.name = q;
                }
            }
        },
        .struct_init => |*init| {
            if (init.type_expr) |te| try rewriteModuleRefs(state, te, local_map, bound);
            for (init.fields) |*f| {
                try rewriteModuleRefs(state, f.value, local_map, bound);
            }
        },
        .for_expr => |*f| {
            try rewriteModuleRefs(state, f.expr, local_map, bound);
            const mark = bound.items.len;
            for (f.captures) |c| try bound.append(state.allocator, c.name);
            try rewriteModuleRefs(state, f.body, local_map, bound);
            bound.shrinkRetainingCapacity(mark);
        },
        .if_expr => |*i| {
            try rewriteModuleRefs(state, i.condition, local_map, bound);
            if (i.pipe_value) |pv| try rewriteModuleRefs(state, pv, local_map, bound);
            try rewriteModuleRefs(state, i.body, local_map, bound);
            if (i.else_body) |e| try rewriteModuleRefs(state, e, local_map, bound);
        },
        .switch_expr => |*sw| {
            try rewriteModuleRefs(state, sw.condition, local_map, bound);
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| try rewriteModuleRefs(state, pat, local_map, bound);
                try rewriteModuleRefs(state, prong.body, local_map, bound);
            }
        },
        .break_expr => |*br| {
            if (br.value) |v| try rewriteModuleRefs(state, v, local_map, bound);
        },
        .binary => |*b| {
            try rewriteModuleRefs(state, b.left, local_map, bound);
            try rewriteModuleRefs(state, b.right, local_map, bound);
        },
        .unary => |*u| try rewriteModuleRefs(state, u.arg, local_map, bound),
        .assignment => |*a| {
            try rewriteModuleRefs(state, a.left, local_map, bound);
            try rewriteModuleRefs(state, a.right, local_map, bound);
        },
        .call => |*c| {
            try rewriteModuleRefs(state, c.callee, local_map, bound);
            for (c.args) |a| try rewriteModuleRefs(state, a, local_map, bound);
        },
        .member => |*m| {
            try rewriteModuleRefs(state, m.object, local_map, bound);
            // Keep property short names (`syscall.mkdir` must not become `syscall.mod::mkdir`).
        },
        .index => |*ix| {
            try rewriteModuleRefs(state, ix.object, local_map, bound);
            if (ix.index) |start| try rewriteModuleRefs(state, start, local_map, bound);
            if (ix.end) |end| try rewriteModuleRefs(state, end, local_map, bound);
            if (ix.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
        },
        .array_literal => |*a| {
            for (a.elements) |e| try rewriteModuleRefs(state, e, local_map, bound);
        },
        .return_expr => |*r| {
            if (r.return_value) |v| try rewriteModuleRefs(state, v, local_map, bound);
        },
        .defer_stmt => |*d| try rewriteModuleRefs(state, d.body, local_map, bound),
        .comptime_expr => |*ce| try rewriteModuleRefs(state, ce.expr, local_map, bound),
        .try_expr => |*t| try rewriteModuleRefs(state, t.expression, local_map, bound),
        .error_expr => |*e| try rewriteModuleRefs(state, e.args[0], local_map, bound),
        .params => |*p| {
            for (p.params) |*param| {
                if (param.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
            }
        },
        .array_type => |*a| try rewriteModuleRefs(state, a.elem, local_map, bound),
        .tuple_type => |*t| {
            for (t.elems) |e| try rewriteModuleRefs(state, e, local_map, bound);
        },
        .shape_type => |*s| {
            for (s.fields) |f| {
                if (f.type_annotation) |ta| try rewriteModuleRefs(state, ta, local_map, bound);
            }
        },
        .pointer_type => |*p| try rewriteModuleRefs(state, p.elem, local_map, bound),
        .union_type => |*u| {
            try rewriteModuleRefs(state, u.left, local_map, bound);
            try rewriteModuleRefs(state, u.right, local_map, bound);
        },
        .intersection_type => |*ix| {
            try rewriteModuleRefs(state, ix.left, local_map, bound);
            try rewriteModuleRefs(state, ix.right, local_map, bound);
        },
        .func_type => |*f| {
            for (f.params) |p| try rewriteModuleRefs(state, p, local_map, bound);
            if (f.return_type) |rt| try rewriteModuleRefs(state, rt, local_map, bound);
        },
        else => {},
    }
}

fn moduleKey(path: []const u8) []const u8 {
    // Match TS: module keys keep the `.lls` suffix (used to distinguish modules from globals).
    return path;
}

fn collectLocal(state: *CompilerState, node: *ast.Node, mod_key: []const u8, map: *std.StringHashMap([]const u8)) ModuleError!void {
    switch (node.*) {
        .function_decl => |f| {
            if (std.mem.indexOf(u8, f.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, f.name });
                try state.owned.append(state.allocator, q);
                try map.put(f.name, q);
            }
        },
        .declaration => |d| {
            if (std.mem.indexOf(u8, d.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, d.name });
                try state.owned.append(state.allocator, q);
                try map.put(d.name, q);
            }
        },
        .struct_decl => |st| {
            if (std.mem.indexOf(u8, st.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, st.name });
                try state.owned.append(state.allocator, q);
                try map.put(st.name, q);
            }
        },
        .enum_decl => |en| {
            if (std.mem.indexOf(u8, en.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, en.name });
                try state.owned.append(state.allocator, q);
                try map.put(en.name, q);
            }
        },
        .error_decl => |ed| {
            if (std.mem.indexOf(u8, ed.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, ed.name });
                try state.owned.append(state.allocator, q);
                try map.put(ed.name, q);
            }
        },
        .type_decl => |td| {
            if (std.mem.indexOf(u8, td.name, "::") == null) {
                const q = try std.fmt.allocPrint(state.allocator, "{s}::{s}", .{ mod_key, td.name });
                try state.owned.append(state.allocator, q);
                try map.put(td.name, q);
            }
        },
        else => {},
    }
}

fn rewriteRefs(node: *ast.Node, local_map: *std.StringHashMap([]const u8)) void {
    switch (node.*) {
        .struct_init => |*s| {
            if (s.type_expr) |te| rewriteRefs(te, local_map);
            for (s.fields) |f| rewriteRefs(f.value, local_map);
        },
        .primary => |*p| {
            if (p.kind == .identifier) {
                if (local_map.get(p.name)) |q| p.name = q;
            }
        },
        .binary => |b| {
            rewriteRefs(b.left, local_map);
            rewriteRefs(b.right, local_map);
        },
        .unary => |u| rewriteRefs(u.arg, local_map),
        .call => |c| {
            rewriteRefs(c.callee, local_map);
            for (c.args) |a| rewriteRefs(a, local_map);
        },
        .assignment => |a| {
            rewriteRefs(a.left, local_map);
            rewriteRefs(a.right, local_map);
        },
        .member => |m| {
            rewriteRefs(m.object, local_map);
            // Same as rewriteModuleRefs: do not rewrite member property identifiers.
        },
        .index => |ix| {
            rewriteRefs(ix.object, local_map);
            if (ix.index) |start| rewriteRefs(start, local_map);
            if (ix.end) |end| rewriteRefs(end, local_map);
        },
        .array_literal => |a| {
            for (a.elements) |e| rewriteRefs(e, local_map);
        },
        .block => |b| {
            for (b.statements) |s| rewriteRefs(s, local_map);
        },
        .function_decl => |f| {
            rewriteRefs(f.body, local_map);
        },
        .declaration => |d| rewriteRefs(d.value, local_map),
        .return_expr => |r| {
            if (r.return_value) |v| rewriteRefs(v, local_map);
        },
        .if_expr => |i| {
            rewriteRefs(i.condition, local_map);
            rewriteRefs(i.body, local_map);
            if (i.else_body) |e| rewriteRefs(e, local_map);
        },
        .switch_expr => |sw| {
            rewriteRefs(sw.condition, local_map);
            for (sw.prongs) |prong| {
                for (prong.patterns) |pat| rewriteRefs(pat, local_map);
                rewriteRefs(prong.body, local_map);
            }
        },
        .break_expr => |br| {
            if (br.value) |v| rewriteRefs(v, local_map);
        },
        .for_expr => |f| {
            rewriteRefs(f.expr, local_map);
            rewriteRefs(f.body, local_map);
        },
        .struct_decl => |st| {
            for (st.methods) |m| rewriteRefs(m, local_map);
        },
        .enum_decl => {},
        .error_decl => {},
        .try_expr => |t| rewriteRefs(t.expression, local_map),
        .error_expr => |e| rewriteRefs(e.args[0], local_map),
        .comptime_expr => |ce| rewriteRefs(ce.expr, local_map),
        // Type positions (e.g. `@type Node = Lit | Bin`, field `*Node`).
        .pointer_type => |p| rewriteRefs(p.elem, local_map),
        .array_type => |a| rewriteRefs(a.elem, local_map),
        .tuple_type => |t| {
            for (t.elems) |e| rewriteRefs(e, local_map);
        },
        .union_type => |u| {
            rewriteRefs(u.left, local_map);
            rewriteRefs(u.right, local_map);
        },
        .intersection_type => |ix| {
            rewriteRefs(ix.left, local_map);
            rewriteRefs(ix.right, local_map);
        },
        .func_type => |f| {
            for (f.params) |p| rewriteRefs(p, local_map);
            if (f.return_type) |rt| rewriteRefs(rt, local_map);
        },
        .shape_type => |s| {
            for (s.fields) |f| {
                if (f.type_annotation) |ta| rewriteRefs(ta, local_map);
            }
        },
        else => {},
    }
}
