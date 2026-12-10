//! The toolchain library set: shipped libraries expressed as `llts.mod`
//! dependencies, loaded once per `CompilerState`.
//!
//! The toolchain root (`<prefix>/lib/llts`) contains its own `llts.mod`
//! listing each shipped library (`mem`, `io`, `syscall`, …).  Bare imports
//! from inside a toolchain file resolve against this set first, so shipped
//! libraries always win over same-named project files.
//!
//! Layout:
//!
//!   <prefix>/lib/llts/
//!     llts.mod              # module llts; require mem path ./mem; ...
//!     core/{llts.mod,root.lls}
//!     mem/{llts.mod,root.lls,alloc.lls,...}
//!     io/{llts.mod,root.lls,stream.lls,...}
//!     ...
//!     runtime/root.zig
const std = @import("std");
const manifest_mod = @import("manifest.zig");

/// A loaded toolchain library set.
pub const Toolchain = struct {
    allocator: std.mem.Allocator,
    /// Absolute directory containing the toolchain `llts.mod` (the library root).
    root: []u8,
    manifest: manifest_mod.Manifest,

    pub fn deinit(self: *Toolchain) void {
        // `manifest.dir`/`name` are owned by the manifest; freeing them here
        // would double-free what `Manifest.deinit` already released.
        self.manifest.deinit();
        self.allocator.free(self.root);
    }
};

/// Load `<home>/llts.mod` as the toolchain manifest. Returns null when no
/// toolchain root is available (e.g. no LLTS_HOME and no discoverable install).
pub fn load(allocator: std.mem.Allocator, home: []const u8) !?Toolchain {
    const manifest = manifest_mod.loadFromDir(allocator, home) catch return null;
    return .{
        .allocator = allocator,
        .root = try allocator.dupe(u8, home),
        .manifest = manifest,
    };
}

/// Find a shipped library by name (first segment of an import path).
/// Returns the library's absolute directory, or null.
pub fn findLibrary(tc: *const Toolchain, name: []const u8) ?[]const u8 {
    if (tc.manifest.findDep(name)) |dep| {
        return dep.path;
    }
    return null;
}

/// Longest top-level library path prefix match for a resolved file path.
/// Returns the library name when `path` lives inside a shipped library, else null.
pub fn libraryForFile(tc: *const Toolchain, path: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_len: usize = 0;
    for (tc.manifest.deps) |dep| {
        // dep.path is the library directory; path must be strictly under it.
        if (pathIsUnderStrict(path, dep.path)) {
            if (dep.path.len > best_len) {
                best = dep.path;
                best_len = dep.path.len;
            }
        }
    }
    return best;
}

fn pathIsUnderStrict(path: []const u8, root: []const u8) bool {
    if (path.len <= root.len) return false;
    if (!std.mem.startsWith(u8, path, root)) return false;
    const next = path[root.len];
    return next == '/' or next == '\\';
}
