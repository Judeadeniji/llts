//! Resolve bare `@import` names through the current package graph.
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
/// - First segment matching a `require` → that dependency
/// - Otherwise → file under the current package directory
pub fn resolveBare(
    allocator: std.mem.Allocator,
    pkg: *const manifest_mod.Manifest,
    import_path: []const u8,
) ResolveError![]u8 {
    const slash = std.mem.indexOfScalar(u8, import_path, '/');
    const head = if (slash) |at| import_path[0..at] else import_path;
    const rest = if (slash) |at| import_path[at + 1 ..] else null;

    if (pkg.findDep(head)) |dep| {
        return resolveInDependency(allocator, dep.path, rest);
    }

    // Same-package path (e.g. tests/fixtures/math under the app package).
    const with_ext = try withLls(allocator, import_path);
    defer allocator.free(with_ext);
    const joined = try std.fs.path.join(allocator, &.{ pkg.dir, with_ext });
    errdefer allocator.free(joined);
    if (!accessPath(joined)) {
        // Single-segment unknown names are almost certainly missing requires.
        if (rest == null) return error.UndeclaredDependency;
        return error.NotFound;
    }
    return canonicalizeOwned(allocator, joined);
}

/// Package root with no `llts.mod`: bare imports are files under `dir` only.
pub fn resolveBareInDir(
    allocator: std.mem.Allocator,
    dir: []const u8,
    import_path: []const u8,
) ResolveError![]u8 {
    const with_ext = try withLls(allocator, import_path);
    defer allocator.free(with_ext);
    const joined = try std.fs.path.join(allocator, &.{ dir, with_ext });
    errdefer allocator.free(joined);
    if (!accessPath(joined)) {
        return error.NotFound;
    }
    return canonicalizeOwned(allocator, joined);
}

fn resolveInDependency(allocator: std.mem.Allocator, dep_path: []const u8, rest: ?[]const u8) ResolveError![]u8 {
    if (std.mem.endsWith(u8, dep_path, ".lls")) {
        if (rest != null) return error.NotFound;
        if (!accessPath(dep_path)) return error.NotFound;
        return canonicalize(allocator, dep_path) catch try allocator.dupe(u8, dep_path);
    }

    // Directory package: `foo` → root.lls; `foo/x` → x.lls
    const rel = if (rest) |r| r else "root";
    const with_ext = try withLls(allocator, rel);
    defer allocator.free(with_ext);
    const joined = try std.fs.path.join(allocator, &.{ dep_path, with_ext });
    errdefer allocator.free(joined);
    if (!accessPath(joined)) {
        return error.NotFound;
    }
    return canonicalizeOwned(allocator, joined);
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
