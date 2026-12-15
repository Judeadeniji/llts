//! Declaration identity substrate (design: docs/design/declaration-identity.md,
//! phase A).
//!
//! Every source declaration (struct, enum, typedef, error set, function,
//! extern, module) gets a stable `DeclId` when it is registered. Semantic
//! questions — type equality, sendability capabilities, spawn/transfer
//! effects, call targets — must be answered from these IDs, never by parsing
//! or comparing mangled display names. Names live here for diagnostics and
//! for the one-way printer only.
//!
//! The table interns one `Decl` record per (kind, name) at binding time.
//! That binder lookup is the single place a spelling becomes an identity;
//! everything downstream compares `DeclId`s. Phase B threads the IDs into
//! `ir.Type`; phase D re-keys name resolution through scopes.
const std = @import("std");
const ast = @import("../ast/root.zig");

/// Stable identity of one source declaration. Assigned by `DeclTable` at
/// registration time; never derived from a spelling by analyses.
pub const DeclId = enum(u32) { _ };

pub const DeclKind = enum {
    struct_t,
    struct_instance,
    enum_t,
    func_instance,
    union_t,
    typedef_t,
    error_set_t,
    func,
    extern_fn,
    extern_data,
    module,
    enum_variant,
    error_variant,
};

/// Internal semantic facts recorded on a declaration. Capabilities and
/// effects are *not* declaration flags: they come from language types
/// (`@task` escaping parameters, `Shared` handles, `sendable` constraints)
/// so any package gets them equally. This table only records compiler
/// bookkeeping facts, read by analyses through `DeclId`.
pub const DeclFlags = packed struct {
    is_entry: bool = false,
};

pub const Decl = struct {
    id: DeclId,
    kind: DeclKind,
    /// Display name only (diagnostics, `@nameOf`, the type printer). Never
    /// compared semantically outside the binder.
    name: []const u8,
    /// Declaration site, when registration had the node.
    node: ?*ast.Node = null,
    /// Enclosing declaration (module for top-level decls, struct template for
    /// an instance), once qualification is recorded.
    parent: ?DeclId = null,
    /// Generic template this instance was produced from (null for source
    /// declarations). Analyses that need the originating declaration follow
    /// this link.
    template: ?DeclId = null,
    flags: DeclFlags = .{},
};

/// Interning table of declarations. `Decl` records are arena-allocated one
/// by one so `*Decl` pointers stay stable while the table grows.
pub const DeclTable = struct {
    allocator: std.mem.Allocator,
    /// All declarations, indexed by id (pointer-stable records).
    items: std.ArrayList(*Decl) = .empty,
    /// Binder: "{kind}\0{name}" -> DeclId. Used only at registration time to
    /// attach a name to an identity.
    by_key: std.StringHashMapUnmanaged(DeclId) = .{},

    pub fn init(allocator: std.mem.Allocator) DeclTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DeclTable) void {
        for (self.items.items) |d| self.allocator.destroy(d);
        self.items.deinit(self.allocator);
        var kit = self.by_key.keyIterator();
        while (kit.next()) |k| self.allocator.free(k.*);
        self.by_key.deinit(self.allocator);
    }

    pub fn count(self: *const DeclTable) usize {
        return self.items.items.len;
    }

    pub fn get(self: *const DeclTable, id: DeclId) ?*Decl {
        const idx: usize = @intCast(@intFromEnum(id));
        if (idx >= self.items.items.len) return null;
        return self.items.items[idx];
    }

    fn keyOf(self: *const DeclTable, kind: DeclKind, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ @tagName(kind), name });
    }

    /// Return the identity for `(kind, name)`, allocating the declaration on
    /// first sight. Registration sites call this — and only they may turn a
    /// name into an identity.
    pub fn intern(self: *DeclTable, kind: DeclKind, name: []const u8, node: ?*ast.Node) !DeclId {
        const key = try self.keyOf(kind, name);
        errdefer self.allocator.free(key);
        if (self.by_key.get(key)) |id| {
            self.allocator.free(key);
            if (node != null) {
                if (self.get(id)) |d| {
                    if (d.node == null) d.node = node;
                }
            }
            return id;
        }
        const id: DeclId = @fromBackingInt(@intCast(self.items.items.len));
        const decl = try self.allocator.create(Decl);
        errdefer self.allocator.destroy(decl);
        decl.* = .{ .id = id, .kind = kind, .name = name, .node = node };
        try self.items.append(self.allocator, decl);
        errdefer _ = self.items.pop();
        try self.by_key.put(self.allocator, key, id);
        return id;
    }

    /// Record that `id` was instantiated from `template` (generic instance
    /// linking). No-op for unknown ids.
    pub fn setTemplate(self: *DeclTable, id: DeclId, template: DeclId) void {
        if (self.get(id)) |d| d.template = template;
    }

    pub fn setParent(self: *DeclTable, id: DeclId, parent: DeclId) void {
        if (self.get(id)) |d| d.parent = parent;
    }

    /// Binder lookup: identity for `(kind, name)` if already interned.
    /// Registration sites only.
    pub fn lookup(self: *const DeclTable, kind: DeclKind, name: []const u8) ?DeclId {
        const key = self.keyOf(kind, name) catch return null;
        defer self.allocator.free(key);
        return self.by_key.get(key);
    }

    pub fn setFlags(self: *DeclTable, id: DeclId, flags: DeclFlags) void {
        if (self.get(id)) |d| d.flags = flags;
    }

    /// Display name for an identity; empty for unknown ids.
    pub fn displayName(self: *const DeclTable, id: DeclId) []const u8 {
        const d = self.get(id) orelse return "";
        return d.name;
    }
};

test "DeclTable interns one identity per (kind, name)" {
    const allocator = std.testing.allocator;
    var table = DeclTable.init(allocator);
    defer table.deinit();

    const a = try table.intern(.struct_t, "mod::Foo", null);
    const b = try table.intern(.struct_t, "mod::Foo", null);
    const c = try table.intern(.enum_t, "mod::Foo", null);
    const d = try table.intern(.struct_t, "mod::Bar", null);

    try std.testing.expectEqual(a, b);
    try std.testing.expect(a != c); // same spelling, different kind: different decl
    try std.testing.expect(a != d);
    try std.testing.expectEqualStrings("mod::Foo", table.displayName(a));
    try std.testing.expectEqualStrings("", table.displayName(@fromBackingInt(9999)));
    try std.testing.expectEqual(@as(usize, 3), table.count());
}

test "DeclTable instance inherits through template link" {
    const allocator = std.testing.allocator;
    var table = DeclTable.init(allocator);
    defer table.deinit();

    const tmpl = try table.intern(.struct_t, "chanpkg::Queue", null);
    table.setFlags(tmpl, .{ .is_entry = true });
    const inst = try table.intern(.struct_instance, "chanpkg::Queue(i64)", null);
    table.setTemplate(inst, tmpl);

    const d = table.get(inst).?;
    try std.testing.expectEqual(tmpl, d.template.?);
    try std.testing.expect(table.get(d.template.?).?.flags.is_entry);
}
