//! `llts.mod` — package manifest (Go-shaped, Node-short import names).
//!
//! ```
//! module myapp
//!
//! require foo path ./vendor/foo
//! require bar path ../packages/bar
//! ```
//!
//! Path deps are relative to the directory that contains `llts.mod`.
//! Versioned registry deps (`require foo 1.2.3`) are reserved for later.
const std = @import("std");
const sys = @import("../io/sys.zig");

pub const ManifestName = "llts.mod";

pub const DepKind = enum { path };

pub const Dependency = struct {
    name: []const u8,
    kind: DepKind,
    /// Absolute path to a `.lls` file or a package directory.
    path: []const u8,
};

pub const Manifest = struct {
    allocator: std.mem.Allocator,
    /// Absolute directory containing `llts.mod`.
    dir: []u8,
    name: []u8,
    deps: []Dependency,
    /// Backing storage for dep names/paths owned by this manifest.
    store: std.ArrayList([]u8),

    pub fn deinit(self: *Manifest) void {
        for (self.store.items) |s| self.allocator.free(s);
        self.store.deinit(self.allocator);
        self.allocator.free(self.deps);
        self.allocator.free(self.name);
        self.allocator.free(self.dir);
    }

    pub fn findDep(self: *const Manifest, name: []const u8) ?*const Dependency {
        for (self.deps) |*d| {
            if (std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }
};

pub const ParseError = error{
    OutOfMemory,
    InvalidManifest,
    MissingModuleLine,
};

/// Walk `start_dir` and its parents for `llts.mod`. Returns the absolute
/// directory that contains it, or null.
pub fn findPackageDir(allocator: std.mem.Allocator, start_dir: []const u8) !?[]u8 {
    var current: []u8 = try sys.realPathAlloc(allocator, start_dir);
    while (true) {
        const probe = try std.fs.path.join(allocator, &.{ current, ManifestName });
        defer allocator.free(probe);
        if (accessPath(probe)) {
            return current;
        }
        const parent = std.fs.path.dirname(current) orelse {
            allocator.free(current);
            return null;
        };
        if (std.mem.eql(u8, parent, current)) {
            allocator.free(current);
            return null;
        }
        const next = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = next;
    }
}

pub fn loadFromDir(allocator: std.mem.Allocator, dir: []const u8) ParseError!Manifest {
    const abs_dir = sys.realPathAlloc(allocator, dir) catch return error.InvalidManifest;
    errdefer allocator.free(abs_dir);

    const path = try std.fs.path.join(allocator, &.{ abs_dir, ManifestName });
    defer allocator.free(path);
    const source = sys.readFileAlloc(allocator, path, 1024 * 1024) catch return error.InvalidManifest;
    defer allocator.free(source);

    return try parse(allocator, abs_dir, source);
}

fn parse(allocator: std.mem.Allocator, abs_dir: []u8, source: []const u8) ParseError!Manifest {
    var store: std.ArrayList([]u8) = .empty;
    errdefer {
        for (store.items) |s| allocator.free(s);
        store.deinit(allocator);
    }
    var deps_buf: std.ArrayList(Dependency) = .empty;
    errdefer deps_buf.deinit(allocator);

    var name: ?[]u8 = null;
    errdefer if (name) |n| allocator.free(n);

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: u32 = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = stripComment(std.mem.trim(u8, raw, " \t\r"));
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "module ")) {
            const rest = std.mem.trim(u8, line["module ".len..], " \t");
            if (rest.len == 0 or std.mem.indexOfAny(u8, rest, " \t") != null) return error.InvalidManifest;
            if (name != null) return error.InvalidManifest;
            name = try allocator.dupe(u8, rest);
            continue;
        }

        if (std.mem.startsWith(u8, line, "require ")) {
            const rest = std.mem.trim(u8, line["require ".len..], " \t");
            var parts = std.mem.tokenizeAny(u8, rest, " \t");
            const dep_name = parts.next() orelse return error.InvalidManifest;
            const kind_tok = parts.next() orelse return error.InvalidManifest;
            if (!std.mem.eql(u8, kind_tok, "path")) {
                // Versioned deps are not implemented yet.
                return error.InvalidManifest;
            }
            const rel = parts.next() orelse return error.InvalidManifest;
            if (parts.next() != null) return error.InvalidManifest;
            if (dep_name.len == 0 or std.mem.indexOfScalar(u8, dep_name, '/') != null) return error.InvalidManifest;

            const joined = if (std.fs.path.isAbsolute(rel))
                try allocator.dupe(u8, rel)
            else
                try std.fs.path.resolve(allocator, &.{ abs_dir, rel });
            try store.append(allocator, joined);
            const owned_name = try allocator.dupe(u8, dep_name);
            try store.append(allocator, owned_name);
            try deps_buf.append(allocator, .{
                .name = owned_name,
                .kind = .path,
                .path = joined,
            });
            continue;
        }

        return error.InvalidManifest;
    }

    const mod_name = name orelse return error.MissingModuleLine;
    name = null;

    return .{
        .allocator = allocator,
        .dir = abs_dir,
        .name = mod_name,
        .deps = try deps_buf.toOwnedSlice(allocator),
        .store = store,
    };
}

fn stripComment(line: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, line, '#')) |at| {
        return std.mem.trim(u8, line[0..at], " \t");
    }
    return line;
}

fn accessPath(path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        sys.accessAbsolute(path) catch return false;
        return true;
    }
    sys.access(path) catch return false;
    return true;
}

test "parse module and path require" {
    const allocator = std.testing.allocator;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try std.Io.Dir.cwd().realPath(sys.io(), &dir_buf);
    const abs = dir_buf[0..abs_len];
    // `parse` takes ownership of abs_owned (Manifest.dir / errdefer).
    const abs_owned = try allocator.dupe(u8, abs);

    var m = try parse(allocator, abs_owned,
        \\module myapp
        \\
        \\# comment
        \\require greeter path ./vendor/greeter
    );
    defer m.deinit();

    try std.testing.expectEqualStrings("myapp", m.name);
    try std.testing.expect(m.deps.len == 1);
    try std.testing.expectEqualStrings("greeter", m.deps[0].name);
    try std.testing.expect(m.deps[0].kind == .path);
    try std.testing.expect(std.mem.endsWith(u8, m.deps[0].path, "vendor/greeter") or
        std.mem.endsWith(u8, m.deps[0].path, "vendor\\greeter"));
}

test "parse rejects versioned require for now" {
    const allocator = std.testing.allocator;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try std.Io.Dir.cwd().realPath(sys.io(), &dir_buf);
    const abs = dir_buf[0..abs_len];
    const abs_owned = try allocator.dupe(u8, abs);

    try std.testing.expectError(error.InvalidManifest, parse(allocator, abs_owned,
        \\module myapp
        \\require greeter 1.2.3
    ));
}
