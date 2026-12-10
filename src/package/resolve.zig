//! Resolve bare `@import` names through the current package graph.
//!
//! A directory with its own `llts.mod` is a package boundary and is
//! importable by path (e.g. `@import("sub")` → `sub/root.lls`,
//! `@import("sub/util")` → `sub/util.lls`).  Probing stays limited to the
//! path segments actually written — there is no tree scanning.
//!
//! Precedence:
//!   shipped library > declared dependency > nested package/file > cwd fallback
const std = @import("std");
const manifest_mod = @import("manifest.zig");
const sys = @import("../io/sys.zig");

pub const ResolveError = error{
    OutOfMemory,
    NotFound,
    UndeclaredDependency,
};

/// Map a bare import (`foo` or `foo/bar`) to an absolute `.lls` path.
///
/// - First segment matching a `require` → that dependency (package-root probe)
/// - Otherwise → package-root probe under the current package directory
pub fn resolveBare(
    allocator: std.mem.Allocator,
    pkg: *const manifest_mod.Manifest,
    import_path: []const u8,
) ResolveError![]u8 {
    const slash = std.mem.indexOfScalar(u8, import_path, '/');
    const head = if (slash) |at| import_path[0..at] else import_path;
    const rest = if (slash) |at| import_path[at + 1 ..] else null;

    if (pkg.findDep(head)) |dep| {
        const rel = if (rest) |r| r else "root";
        return resolveUnderRoot(allocator, dep.path, rel) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.UndeclaredDependency => return error.NotFound,
        };
    }

    // Same-package path with package-root probe (e.g. tests/fixtures/math under the app package).
    return resolveUnderRoot(allocator, pkg.dir, import_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => {
            // Single-segment unknown names are almost certainly missing requires.
            if (std.mem.indexOfScalar(u8, import_path, '/') == null) return error.UndeclaredDependency;
            return error.NotFound;
        },
        error.UndeclaredDependency => return error.UndeclaredDependency,
    };
}

/// Package root with no `llts.mod`: bare imports are files under `dir` only.
pub fn resolveBareInDir(
    allocator: std.mem.Allocator,
    dir: []const u8,
    import_path: []const u8,
) ResolveError![]u8 {
    return resolveUnderRoot(allocator, dir, import_path);
}

/// Resolve `import_path` under a package root `root`, probing for nested
/// package directories (`llts.mod`) along the way.
///
///   root/a          → root/a/root.lls  (if root/a/llts.mod exists)
///   root/a/b        → root/a/b.lls     (a is not a package)
///   root/a/b/c      → root/a/b/c.lls   (a/b is not a package)
///   root/a/b        → root/a/b/root.lls (if root/a/b/llts.mod exists)
///
/// A directory package wins over a sibling `<name>.lls`.
pub fn resolveUnderRoot(
    allocator: std.mem.Allocator,
    root: []const u8,
    import_path: []const u8,
) ResolveError![]u8 {
    var cursor: []u8 = try allocator.dupe(u8, root);
    defer allocator.free(cursor);
    var remaining: []const u8 = import_path;

    // Walk down segments while each names a directory with its own llts.mod.
    while (true) {
        const slash = std.mem.indexOfScalar(u8, remaining, '/');
        const head = if (slash) |at| remaining[0..at] else remaining;
        if (head.len == 0) break;
        const probe = try std.fs.path.join(allocator, &.{ cursor, head });
        defer allocator.free(probe);
        const probe_mod = try std.fs.path.join(allocator, &.{ probe, manifest_mod.ManifestName });
        defer allocator.free(probe_mod);
        if (!accessPath(probe_mod)) break;
        // Descend into the nested package.
        const next = try allocator.dupe(u8, probe);
        allocator.free(cursor);
        cursor = next;
        remaining = if (slash) |at| remaining[at + 1 ..] else "";
        if (remaining.len == 0) break;
    }

    // Resolve the remainder under the deepest package root found.
    const rel = if (remaining.len > 0) remaining else "root";
    const with_ext = try withLls(allocator, rel);
    defer allocator.free(with_ext);
    const joined = try std.fs.path.join(allocator, &.{ cursor, with_ext });
    errdefer allocator.free(joined);
    if (!accessPath(joined)) {
        return error.NotFound;
    }
    return canonicalizeOwned(allocator, joined);
}

fn resolveInDependency(allocator: std.mem.Allocator, dep_path: []const u8, rest: ?[]const u8) ResolveError![]u8 {
    const rel = if (rest) |r| r else "root";
    return resolveUnderRoot(allocator, dep_path, rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound, error.UndeclaredDependency => return error.NotFound,
    };
}

/// Canonicalize `joined`, transferring ownership: success frees the input,
/// failure returns the allocated input unchanged for the caller to own.
fn canonicalizeOwned(allocator: std.mem.Allocator, joined: []u8) []u8 {
    const canon = canonicalize(allocator, joined) catch return joined;
    allocator.free(joined);
    return canon;
}

fn withLls(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, path, ".lls")) return try allocator.dupe(u8, path);
    return try std.fmt.allocPrint(allocator, "{s}.lls", .{path});
}

fn accessPath(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        sys.accessAbsolute(path) catch return false;
        return true;
    }
    sys.access(path) catch return false;
    return true;
}

fn canonicalize(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return sys.realPathAlloc(allocator, path);
}
