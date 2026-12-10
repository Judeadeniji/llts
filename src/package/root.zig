//! LLTS packages: short bare imports, declared graph, no node_modules walk.
const std = @import("std");
const manifest_mod = @import("manifest.zig");
const resolve_mod = @import("resolve.zig");
const toolchain_mod = @import("toolchain.zig");

pub const Manifest = manifest_mod.Manifest;
pub const ManifestName = manifest_mod.ManifestName;
pub const Dependency = manifest_mod.Dependency;
pub const findPackageDir = manifest_mod.findPackageDir;
pub const loadFromDir = manifest_mod.loadFromDir;
pub const resolveBare = resolve_mod.resolveBare;
pub const resolveBareInDir = resolve_mod.resolveBareInDir;
pub const resolveUnderRoot = resolve_mod.resolveUnderRoot;
pub const ResolveError = resolve_mod.ResolveError;
pub const Toolchain = toolchain_mod.Toolchain;
pub const loadToolchain = toolchain_mod.load;
pub const findLibrary = toolchain_mod.findLibrary;
pub const libraryForFile = toolchain_mod.libraryForFile;

/// Cache of loaded manifests keyed by absolute package directory.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    by_dir: std.StringHashMap(*Manifest),

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{
            .allocator = allocator,
            .by_dir = std.StringHashMap(*Manifest).init(allocator),
        };
    }

    pub fn deinit(self: *Cache) void {
        var it = self.by_dir.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.deinit();
            self.allocator.destroy(e.value_ptr.*);
            self.allocator.free(e.key_ptr.*);
        }
        self.by_dir.deinit();
    }

    /// Manifest for the package that owns `file_path`, or null if none.
    pub fn forFile(self: *Cache, file_path: []const u8) !?*Manifest {
        const start = std.fs.path.dirname(file_path) orelse ".";
        const dir = try findPackageDir(self.allocator, start) orelse return null;
        defer self.allocator.free(dir);

        if (self.by_dir.get(dir)) |m| return m;

        const m = try self.allocator.create(Manifest);
        errdefer self.allocator.destroy(m);
        m.* = try loadFromDir(self.allocator, dir);
        errdefer m.deinit();
        const key = try self.allocator.dupe(u8, m.dir);
        errdefer self.allocator.free(key);
        try self.by_dir.put(key, m);
        return m;
    }
};
