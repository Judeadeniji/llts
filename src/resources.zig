//! Locate the LLTS library root the way Go does: from the executable (and an
//! explicit override), never from a path baked on the build machine.
//!
//! Install / `zig-out` layout (rustc-style prefix; flat Go-style packages):
//!   <prefix>/bin/llts
//!   <prefix>/lib/llts/mem.lls, io/…, std.lls, …
//!   <prefix>/lib/llts/runtime/root.zig
//!
//! Resolution order (first hit wins), mirroring Go's findGOROOT:
//! 1. `LLTS_HOME` — library root (`…/lib/llts`), or install prefix containing it
//! 2. `<selfExe>/../lib/llts` when the executable lives in a `bin/` directory
//! 3. same check after resolving symlinks on the executable
//!
//! A candidate is accepted only when it contains `runtime/root.zig` (layout
//! validation of a derived path, not a filesystem search for std sources).
const std = @import("std");
const sys = @import("io/sys.zig");

const runtime_marker = "runtime" ++ std.fs.path.sep_str ++ "root.zig";

fn accessPath(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        sys.accessAbsolute(path) catch return false;
        return true;
    }
    sys.access(path) catch return false;
    return true;
}

fn canonicalize(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return sys.realPathAlloc(allocator, path) catch try allocator.dupe(u8, path);
}

fn hasRuntime(allocator: std.mem.Allocator, lib_root: []const u8) bool {
    const marker = std.fs.path.join(allocator, &.{ lib_root, runtime_marker }) catch return false;
    defer allocator.free(marker);
    return accessPath(marker);
}

fn acceptLibRoot(allocator: std.mem.Allocator, candidate: []const u8) !?[]u8 {
    const abs = canonicalize(allocator, candidate) catch return null;
    errdefer allocator.free(abs);
    if (!hasRuntime(allocator, abs)) {
        allocator.free(abs);
        return null;
    }
    return abs;
}

/// `<exe_dir>/../lib/llts` when `exe` is `…/bin/<name>`.
fn libRootFromExe(allocator: std.mem.Allocator, exe: []const u8) !?[]u8 {
    const exe_dir = std.fs.path.dirname(exe) orelse return null;
    const parent_name = std.fs.path.basename(exe_dir);
    if (!std.mem.eql(u8, parent_name, "bin")) return null;
    const candidate = try std.fs.path.join(allocator, &.{ exe_dir, "..", "lib", "llts" });
    defer allocator.free(candidate);
    return acceptLibRoot(allocator, candidate);
}

fn libRootFromSelfExe(allocator: std.mem.Allocator) !?[]u8 {
    const exe = sys.selfExePathAlloc(allocator) catch return null;
    defer allocator.free(exe);

    if (try libRootFromExe(allocator, exe)) |root| return root;

    // Go: if the binary is a symlink (e.g. /usr/local/bin/llts → real prefix),
    // resolve and try again.
    const real = sys.realPathAlloc(allocator, exe) catch return null;
    defer allocator.free(real);
    if (std.mem.eql(u8, real, exe)) return null;
    return libRootFromExe(allocator, real);
}

fn collectSearched(allocator: std.mem.Allocator, out: *std.ArrayList([]u8)) !void {
    if (sys.getenv("LLTS_HOME")) |home_env| {
        const home = try allocator.dupe(u8, home_env);
        try out.append(allocator, home);
        try out.append(allocator, try std.fs.path.join(allocator, &.{ home, "lib", "llts" }));
    }

    if (sys.selfExePathAlloc(allocator)) |exe| {
        defer allocator.free(exe);
        if (std.fs.path.dirname(exe)) |exe_dir| {
            if (std.mem.eql(u8, std.fs.path.basename(exe_dir), "bin")) {
                try out.append(allocator, try std.fs.path.join(allocator, &.{ exe_dir, "..", "lib", "llts" }));
            }
        }
    } else |_| {}
}

/// Absolute library root (`…/lib/llts`), or null if none of the derived paths work.
pub fn findHome(allocator: std.mem.Allocator) !?[]u8 {
    if (sys.getenv("LLTS_HOME")) |home_env| {
        const home = try allocator.dupe(u8, home_env);
        defer allocator.free(home);
        if (try acceptLibRoot(allocator, home)) |root| return root;
        const nested = try std.fs.path.join(allocator, &.{ home, "lib", "llts" });
        defer allocator.free(nested);
        if (try acceptLibRoot(allocator, nested)) |root| return root;
    }

    if (try libRootFromSelfExe(allocator)) |root| return root;
    return null;
}

/// Derived candidates, for diagnostics. Caller frees each entry and the slice.
pub fn searchRoots(allocator: std.mem.Allocator) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    try collectSearched(allocator, &out);
    return try out.toOwnedSlice(allocator);
}

/// `relative` under the library root when that path exists. Caller owns the result.
pub fn resolveInHome(allocator: std.mem.Allocator, relative: []const u8) !?[]u8 {
    const home = try findHome(allocator) orelse return null;
    defer allocator.free(home);
    const joined = try std.fs.path.join(allocator, &.{ home, relative });
    defer allocator.free(joined);
    if (!accessPath(joined)) return null;
    return try canonicalize(allocator, joined);
}

/// Absolute path to `runtime/root.zig` under the library root.
pub fn resolveRuntimePath(allocator: std.mem.Allocator) ![]u8 {
    const home = try findHome(allocator) orelse return error.RuntimeNotFound;
    defer allocator.free(home);
    const path = try std.fs.path.join(allocator, &.{ home, runtime_marker });
    defer allocator.free(path);
    if (!accessPath(path)) return error.RuntimeNotFound;
    return try canonicalize(allocator, path);
}

/// Format the derived search list for diagnostics. Caller frees.
pub fn formatSearchRoots(allocator: std.mem.Allocator) ![]u8 {
    const roots = try searchRoots(allocator);
    defer {
        for (roots) |r| allocator.free(r);
        allocator.free(roots);
    }
    if (roots.len == 0) return try allocator.dupe(u8, "(no search paths)");
    return try std.mem.join(allocator, ", ", roots);
}
