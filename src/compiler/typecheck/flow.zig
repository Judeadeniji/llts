const std = @import("std");
const ast = @import("../../ast/root.zig");
const ir = @import("ir.zig");
const from_ast = @import("from_ast.zig");
const state_mod = @import("../state.zig");
const cfg_mod = @import("cfg.zig");

pub const BlockId = cfg_mod.BlockId;

/// Errors raised by the flow pass — a subset of `root.TypecheckError`, so
/// callers can propagate them unchanged. Declared explicitly because the
/// fact-extraction helpers are mutually recursive and Zig cannot infer a
/// single error set across that cycle.
pub const FlowError = error{ OutOfMemory, CompileError, Overflow, InvalidCharacter };

/// Per-variable type state at a program point. Only locals that have been
/// narrowed or reassigned appear; anything absent falls back to the declared
/// type in the typechecker's `Env`.
pub const FlowEnv = struct {
    allocator: std.mem.Allocator,
    /// Variable name → current (possibly narrowed) type.
    types: std.StringHashMap(ir.Type),

    pub fn init(allocator: std.mem.Allocator) FlowEnv {
        return .{ .allocator = allocator, .types = std.StringHashMap(ir.Type).init(allocator) };
    }

    pub fn deinit(self: *FlowEnv) void {
        self.types.deinit();
    }

    pub fn clone(self: *const FlowEnv) !FlowEnv {
        var out = FlowEnv.init(self.allocator);
        errdefer out.deinit();
        var it = self.types.iterator();
        while (it.next()) |e| {
            try out.types.put(e.key_ptr.*, e.value_ptr.*);
        }
        return out;
    }

    pub fn get(self: *const FlowEnv, name: []const u8) ?ir.Type {
        return self.types.get(name);
    }

    pub fn put(self: *FlowEnv, name: []const u8, t: ir.Type) !void {
        try self.types.put(name, t);
    }

    /// Drop every `name.field…` entry, keeping `name` itself. Used when the
    /// binding is rebound: facts about its fields no longer describe it.
    pub fn removeSubPaths(self: *FlowEnv, name: []const u8) void {
        var it = self.types.keyIterator();
        var dead: std.ArrayList([]const u8) = .empty;
        defer dead.deinit(self.allocator);
        while (it.next()) |k| {
            if (hasPathPrefix(k.*, name)) dead.append(self.allocator, k.*) catch {};
        }
        for (dead.items) |k| _ = self.types.remove(k);
    }

    /// Drop `name` and every `name.field…` entry.
    pub fn removePath(self: *FlowEnv, name: []const u8) void {
        _ = self.types.remove(name);
        self.removeSubPaths(name);
    }

    /// Drop all `a.b…` entries, keeping plain binding entries.
    pub fn clearPaths(self: *FlowEnv) void {
        var it = self.types.keyIterator();
        var dead: std.ArrayList([]const u8) = .empty;
        defer dead.deinit(self.allocator);
        while (it.next()) |k| {
            if (std.mem.indexOfScalar(u8, k.*, '.') != null) dead.append(self.allocator, k.*) catch {};
        }
        for (dead.items) |k| _ = self.types.remove(k);
    }

    /// Clear `name` and its sub-paths for each key in `names`.
    pub fn clearNames(self: *FlowEnv, names: *const std.StringHashMap(void)) void {
        var it = names.keyIterator();
        while (it.next()) |n| self.removePath(n.*);
    }

    /// Structural equality of the narrowed-type maps.
    pub fn eql(self: *const FlowEnv, other: *const FlowEnv) bool {
        if (self.types.count() != other.types.count()) return false;
        var it = self.types.iterator();
        while (it.next()) |e| {
            const ov = other.types.get(e.key_ptr.*) orelse return false;
            if (!ir.typeEquals(e.value_ptr.*, ov)) return false;
        }
        return true;
    }
};

/// Prefix check for flow keys: `h.u` has path prefix `h`, `h.u.name` has
/// prefix `h.u`.
fn hasPathPrefix(key: []const u8, root: []const u8) bool {
    if (key.len <= root.len) return false;
    if (!std.mem.eql(u8, key[0..root.len], root)) return false;
    return key[root.len] == '.';
}

/// Flow key for a place expression: a binding name (`h`) or a member chain
/// (`h.u`, `self.head.next`). Index/deref places have no stable key.
pub fn pathKey(allocator: std.mem.Allocator, node: *ast.Node) !?[]const u8 {
    return switch (node.*) {
        .primary => |p| blk: {
            if (p.kind != .identifier and p.kind != .register) break :blk null;
            break :blk p.name;
        },
        .member => |m| blk: {
            if (m.property.* != .primary) break :blk null;
            const base = (try pathKey(allocator, m.object)) orelse break :blk null;
            break :blk try std.fmt.allocPrint(allocator, "{s}.{s}", .{ base, m.property.primary.name });
        },
        .try_expr => |t| try pathKey(allocator, t.expression),
        .unwrap_expr => |u| try pathKey(allocator, u.expression),
        else => null,
    };
}

/// Root binding name of a place expression (`h` for `h.u.name`).
pub fn pathRoot(node: *ast.Node) ?[]const u8 {
    return switch (node.*) {
        .primary => |p| if (p.kind == .identifier or p.kind == .register) p.name else null,
        .member => |m| pathRoot(m.object),
        .try_expr => |t| pathRoot(t.expression),
        .unwrap_expr => |u| pathRoot(u.expression),
        else => null,
    };
}

/// Names whose narrowed type can change without passing through a
/// `declaration`/`assignment` statement. Built once per function body.
pub const FlowContext = struct {
    /// Mutable module globals: any call into LLTS code may assign them.
    globals: std.StringHashMap(void),
    /// Locals whose address escapes (`&x`, `&h.field`) or that a closure
    /// captures. A call may write them through the saved reference.
    escaped: std.StringHashMap(void),
    /// Pointer-typed bindings: a call may write through them, so facts about
    /// `p.field` do not survive calls even though `&p` was never taken.
    ptrs: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) FlowContext {
        return .{
            .globals = std.StringHashMap(void).init(allocator),
            .escaped = std.StringHashMap(void).init(allocator),
            .ptrs = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *FlowContext) void {
        self.globals.deinit();
        self.escaped.deinit();
        self.ptrs.deinit();
    }
};

/// Record the names a call may write behind flow analysis's back: the root
/// binding of every address-of expression and every name a nested closure
/// references. Captures are over-approximated on purpose — a false positive
/// only drops a narrowing, never keeps a stale one.
pub fn collectEscapes(body: *ast.Node, out: *std.StringHashMap(void)) !void {
    try scanEscapes(body, out, false);
}

fn scanEscapes(node: *ast.Node, out: *std.StringHashMap(void), in_closure: bool) !void {
    switch (node.*) {
        .primary => |p| {
            if (in_closure and (p.kind == .identifier or p.kind == .register)) {
                try out.put(p.name, {});
            }
        },
        .unary => |u| {
            if (std.mem.eql(u8, u.operator, "&")) {
                if (addrRoot(u.arg)) |name| try out.put(name, {});
            }
            try scanEscapes(u.arg, out, in_closure);
        },
        .function_decl => |f| try scanEscapes(f.body, out, true),
        .declaration => |d| try scanEscapes(d.value, out, in_closure),
        .assignment => |a| {
            try scanEscapes(a.left, out, in_closure);
            try scanEscapes(a.right, out, in_closure);
        },
        .call => |c| {
            // `@addrOf(x)` exposes the same storage as `&x`.
            if (c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "@addrOf") and
                c.args.len >= 1)
            {
                if (addrRoot(c.args[0])) |name| try out.put(name, {});
            }
            try scanEscapes(c.callee, out, in_closure);
            for (c.args) |a| try scanEscapes(a, out, in_closure);
        },
        .binary => |b| {
            try scanEscapes(b.left, out, in_closure);
            try scanEscapes(b.right, out, in_closure);
        },
        .member => |m| try scanEscapes(m.object, out, in_closure),
        .index => |ix| {
            try scanEscapes(ix.object, out, in_closure);
            if (ix.index) |i| try scanEscapes(i, out, in_closure);
            if (ix.end) |e| try scanEscapes(e, out, in_closure);
        },
        .array_literal => |a| for (a.elements) |el| try scanEscapes(el, out, in_closure),
        .struct_init => |si| for (si.fields) |f| try scanEscapes(f.value, out, in_closure),
        .error_expr => |e| for (e.args) |a| try scanEscapes(a, out, in_closure),
        .comptime_expr => |ce| try scanEscapes(ce.expr, out, in_closure),
        .try_expr => |t| try scanEscapes(t.expression, out, in_closure),
        .unwrap_expr => |u| try scanEscapes(u.expression, out, in_closure),
        .return_expr => |r| if (r.return_value) |v| try scanEscapes(v, out, in_closure),
        .break_expr => |br| if (br.value) |v| try scanEscapes(v, out, in_closure),
        .continue_expr => |c| if (c.value) |v| try scanEscapes(v, out, in_closure),
        .block => |b| for (b.statements) |s| try scanEscapes(s, out, in_closure),
        .if_expr => |i| {
            try scanEscapes(i.condition, out, in_closure);
            if (i.pipe_value) |pv| try scanEscapes(pv, out, in_closure);
            try scanEscapes(i.body, out, in_closure);
            if (i.else_body) |eb| try scanEscapes(eb, out, in_closure);
        },
        .for_expr => |f| {
            try scanEscapes(f.expr, out, in_closure);
            try scanEscapes(f.body, out, in_closure);
        },
        .switch_expr => |sw| {
            try scanEscapes(sw.condition, out, in_closure);
            for (sw.prongs) |p| {
                for (p.patterns) |pat| try scanEscapes(pat, out, in_closure);
                try scanEscapes(p.body, out, in_closure);
            }
        },
        .defer_stmt => |d| try scanEscapes(d.body, out, in_closure),
        else => {},
    }
}

/// Root binding of an address-of operand: `&x`, `&h.field`, `&arr[i]` all
/// expose the storage of `x` / `h` / `arr`.
fn addrRoot(node: *ast.Node) ?[]const u8 {
    return switch (node.*) {
        .primary => |p| if (p.kind == .identifier or p.kind == .register) p.name else null,
        .member => |m| addrRoot(m.object),
        .index => |ix| addrRoot(ix.object),
        .try_expr => |t| addrRoot(t.expression),
        .unwrap_expr => |u| addrRoot(u.expression),
        else => null,
    };
}

const CallInfo = struct {
    any: bool = false,
    user: bool = false,
};

fn combineCalls(a: CallInfo, b: CallInfo) CallInfo {
    return .{ .any = a.any or b.any, .user = a.user or b.user };
}

/// Whether a statement contains a call, and whether any of those calls can
/// reach LLTS code. Control-flow bodies are separate CFG blocks and are not
/// scanned here; only the part evaluated in this block is.
fn scanCalls(state: *state_mod.CompilerState, node: *ast.Node) CallInfo {
    switch (node.*) {
        .call => |c| {
            var info = CallInfo{ .any = true, .user = callReachesUserCode(state, &c) };
            info = combineCalls(info, scanCalls(state, c.callee));
            for (c.args) |a| info = combineCalls(info, scanCalls(state, a));
            return info;
        },
        .declaration => |d| return scanCalls(state, d.value),
        .assignment => |a| return combineCalls(scanCalls(state, a.left), scanCalls(state, a.right)),
        .binary => |b| return combineCalls(scanCalls(state, b.left), scanCalls(state, b.right)),
        .unary => |u| return scanCalls(state, u.arg),
        .member => |m| return scanCalls(state, m.object),
        .index => |ix| {
            var info = scanCalls(state, ix.object);
            if (ix.index) |i| info = combineCalls(info, scanCalls(state, i));
            if (ix.end) |e| info = combineCalls(info, scanCalls(state, e));
            return info;
        },
        .array_literal => |a| {
            var info = CallInfo{};
            for (a.elements) |el| info = combineCalls(info, scanCalls(state, el));
            return info;
        },
        .struct_init => |si| {
            var info = CallInfo{};
            for (si.fields) |f| info = combineCalls(info, scanCalls(state, f.value));
            return info;
        },
        .error_expr => |e| {
            var info = CallInfo{};
            for (e.args) |a| info = combineCalls(info, scanCalls(state, a));
            return info;
        },
        .comptime_expr => |ce| return scanCalls(state, ce.expr),
        .try_expr => |t| return scanCalls(state, t.expression),
        .unwrap_expr => |u| return scanCalls(state, u.expression),
        .return_expr => |r| return if (r.return_value) |v| scanCalls(state, v) else .{},
        .break_expr => |br| return if (br.value) |v| scanCalls(state, v) else .{},
        .continue_expr => |c| return if (c.value) |v| scanCalls(state, v) else .{},
        .if_expr => |i| {
            var info = scanCalls(state, i.condition);
            if (i.pipe_value) |pv| info = combineCalls(info, scanCalls(state, pv));
            return info;
        },
        .for_expr => |f| return scanCalls(state, f.expr),
        .switch_expr => |sw| {
            var info = scanCalls(state, sw.condition);
            for (sw.prongs) |p| {
                for (p.patterns) |pat| info = combineCalls(info, scanCalls(state, pat));
            }
            return info;
        },
        .block => |b| {
            var info = CallInfo{};
            for (b.statements) |s| info = combineCalls(info, scanCalls(state, s));
            return info;
        },
        // A closure literal is not called by creating it. A deferred body
        // runs at scope exit, before any read that follows the scope, so its
        // calls count here (clearing early only loses precision).
        .defer_stmt => |d| return scanCalls(state, d.body),
        .function_decl => return .{},
        else => return .{},
    }
}

fn callReachesUserCode(state: *state_mod.CompilerState, c: *const ast.Call) bool {
    if (c.inline_asm != null) return false;
    const name = switch (c.callee.*) {
        .primary => |p| p.name,
        else => return true,
    };
    // Intrinsics and the runtime builtins cannot touch LLTS bindings except
    // through pointers handed to them (covered by `escaped`).
    if (name.len > 0 and name[0] == '@') return false;
    if (std.mem.eql(u8, name, "len")) return false;
    if (std.mem.eql(u8, name, "__exit")) return false;
    return !state.isNativeCallable(name);
}

/// True when an assignment target writes the whole pointee (`*p = v`,
/// `**pp = v`): the pointee storage may be any escaped local or global.
fn isDerefWrite(node: *ast.Node) bool {
    return switch (node.*) {
        .unary => |u| std.mem.eql(u8, u.operator, "*"),
        .try_expr => |t| isDerefWrite(t.expression),
        .unwrap_expr => |u| isDerefWrite(u.expression),
        else => false,
    };
}

fn isAssertCall(c: *const ast.Call) bool {
    return c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "assert");
}

/// Lattice join of two types at a control-flow merge:
///   • equal → that type
///   • one ⊑ other → the supertype
///   • null ∪ T → ?T
///   • error ∪ T → T|error
///   • otherwise → union of both arms (deduped via `ta.unionType`)
pub fn joinTypes(ta: ir.TypeAlloc, a: ir.Type, b: ir.Type) !ir.Type {
    if (ir.typeEquals(a, b)) return a;
    if (ir.involvesUnknown(a) or ir.involvesUnknown(b)) return ir.TUnknown;
    if (ir.isSubtype(a, b)) return b;
    if (ir.isSubtype(b, a)) return a;
    // Optional folding: T ∪ null → ?T (represented as union with null).
    if (a == .null and b != .null) {
        if (ir.optionalPayload(b)) |p| {
            _ = p;
            return b; // already optional
        }
        var arms = [_]ir.Type{ a, b };
        return try ta.unionType(&arms);
    }
    if (b == .null and a != .null) {
        if (ir.optionalPayload(a)) |p| {
            _ = p;
            return a;
        }
        var arms = [_]ir.Type{ b, a };
        return try ta.unionType(&arms);
    }
    // Error folding: error ∪ T → T|error.
    if ((a == .error_ or ir.isErrorArm(a)) and b != .error_ and !ir.isErrorArm(b)) {
        var arms = [_]ir.Type{ b, ir.TError };
        return try ta.unionType(&arms);
    }
    if ((b == .error_ or ir.isErrorArm(b)) and a != .error_ and !ir.isErrorArm(a)) {
        var arms = [_]ir.Type{ a, ir.TError };
        return try ta.unionType(&arms);
    }
    var arms = [_]ir.Type{ a, b };
    return try ta.unionType(&arms);
}

/// Join two flow environments: for each variable present in either side,
/// merge the types.  A variable narrowed on only one incoming edge loses
/// its narrowing (the other edge still sees the wide type) unless the
/// wide type equals the narrowed one — handled by only tracking deltas.
pub fn joinFlowEnvs(ta: ir.TypeAlloc, a: *const FlowEnv, b: *const FlowEnv) !FlowEnv {
    var out = FlowEnv.init(ta.allocator);
    errdefer out.deinit();

    var it = a.types.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const ta_ = e.value_ptr.*;
        if (b.types.get(name)) |tb| {
            const j = try joinTypes(ta, ta_, tb);
            try out.types.put(name, j);
        } else {
            // Narrowed only on `a`'s path; `b` still has the declared type.
            // We don't know the declared type here, so drop the narrowing.
            // (Declared-type recovery is the typechecker Env's job.)
        }
    }
    var itb = b.types.iterator();
    while (itb.next()) |e| {
        // Narrowed only on b's path — drop (same rationale as above).
        _ = e;
    }
    return out;
}

/// One narrowing fact extracted from a condition.
pub const NarrowFact = struct {
    /// Variable being narrowed (primary name, no `$`).
    name: []const u8,
    /// Type on the true edge (null = no fact).
    true_type: ?ir.Type,
    /// Type on the false edge (null = no fact).
    false_type: ?ir.Type,
};

/// Extract narrowing facts from a boolean condition expression.
/// Returns facts into `out` (cleared first).  Never fails hard — unknown
/// shapes simply produce no facts.
pub fn extractFacts(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    cond: *ast.Node,
    out: *std.ArrayList(NarrowFact),
) FlowError!void {
    out.clearRetainingCapacity();
    try extractFactsInner(state, ta, env, cond, out, false);
}

fn extractFactsInner(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    cond: *ast.Node,
    out: *std.ArrayList(NarrowFact),
    negated: bool,
) from_ast.FromAstError!void {
    switch (cond.*) {
        .binary => |b| try extractBinaryFacts(state, ta, env, &b, out, negated),
        .unary => |u| {
            if (std.mem.eql(u8, u.operator, "!")) {
                try extractFactsInner(state, ta, env, u.arg, out, !negated);
            }
        },
        .call => |c| try extractCallFacts(state, ta, env, &c, out, negated),
        .primary, .member => {
            // Bare optional in boolean position (`@if (x)`, `@if (h.u)`):
            // true edge means non-null.
            try truthinessFact(state, ta, env, cond, negated, out);
        },
        else => {},
    }
}

/// Bare optional in boolean position: true edge → payload, false edge → null.
/// `negated` (`@if (!x)`) swaps the edges.
fn truthinessFact(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    subject: *ast.Node,
    negated: bool,
    out: *std.ArrayList(NarrowFact),
) FlowError!void {
    const key = (try pathKey(ta.allocator, subject)) orelse return;
    const cur = placeType(state, ta, env, subject) orelse return;
    const payload = ir.optionalPayload(ir.peelDefined(cur)) orelse return;
    try out.append(ta.allocator, .{
        .name = key,
        .true_type = if (negated) ir.TNull else payload,
        .false_type = if (negated) payload else ir.TNull,
    });
}

/// Current type of a place (`x`, `h.u`): the flow entry if one exists,
/// otherwise the declared type derived by walking struct fields from the
/// root binding's flow/declared type.
fn placeType(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    node: *ast.Node,
) ?ir.Type {
    const key = (pathKey(ta.allocator, node) catch null) orelse return null;
    if (env.get(key)) |t| return t;
    const t = inferRhsType(state, ta, env, node);
    return if (t == .unknown) null else t;
}

fn extractBinaryFacts(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    b: *const ast.Binary,
    out: *std.ArrayList(NarrowFact),
    negated: bool,
) from_ast.FromAstError!void {
    const op = b.operator;

    // `a && b` — facts from `a` on the true edge also hold when `a` is
    // evaluated on the path to `b`; on the false edge nothing precise.
    if (std.mem.eql(u8, op, "&&")) {
        if (!negated) {
            try extractFactsInner(state, ta, env, b.left, out, false);
            // Right-side facts are computed in a context where left is true,
            // but our FlowEnv is the entry state — approximate by also
            // extracting from the right (sound: we only add facts that are
            // conjunctions the checker will re-verify).
            var right_facts: std.ArrayList(NarrowFact) = .empty;
            defer right_facts.deinit(ta.allocator);
            try extractFactsInner(state, ta, env, b.right, &right_facts, false);
            for (right_facts.items) |f| try out.append(ta.allocator, f);
        } else {
            // !(a && b) ≡ !a || !b — no single-edge fact without knowing which.
        }
        return;
    }
    // `a || b` — dual.
    if (std.mem.eql(u8, op, "||")) {
        if (negated) {
            try extractFactsInner(state, ta, env, b.left, out, true);
            var right_facts: std.ArrayList(NarrowFact) = .empty;
            defer right_facts.deinit(ta.allocator);
            try extractFactsInner(state, ta, env, b.right, &right_facts, true);
            for (right_facts.items) |f| try out.append(ta.allocator, f);
        }
        return;
    }

    const is_eq = std.mem.eql(u8, op, "==");
    const is_ne = std.mem.eql(u8, op, "!=");
    if (!is_eq and !is_ne) return;

    // Effective polarity: `x != null` under negation behaves like `==`.
    const eq_means_true = is_eq;
    const ne_means_true = is_ne;

    // `x == null` / `x != null`
    if (isNullLiteral(b.right)) {
        if (try nullCheckFact(state, ta, env, b.left, eq_means_true, negated, out)) return;
    }
    if (isNullLiteral(b.left)) {
        if (try nullCheckFact(state, ta, env, b.right, eq_means_true, negated, out)) return;
    }

    // `x.kind == Enum.Variant` (and reversed)
    if (try kindDiscrimFact(state, ta, env, b, eq_means_true, negated, out)) return;

    // `@isError(x) == true/false` — rare but legal.
    _ = ne_means_true;
}

fn isNullLiteral(node: *ast.Node) bool {
    return node.* == .literal and node.literal.literal_type == .null;
}

/// `x == null` / `x != null` (also `h.u == null`) where the place's current
/// type is optional (`?T` or `T | null`).
fn nullCheckFact(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    subject: *ast.Node,
    eq_on_true: bool,
    negated: bool,
    out: *std.ArrayList(NarrowFact),
) !bool {
    const key = (try pathKey(ta.allocator, subject)) orelse return false;
    const cur = placeType(state, ta, env, subject) orelse return false;
    const payload = ir.optionalPayload(ir.peelDefined(cur)) orelse return false;

    // When the condition is true: `== null` → payload is null; `!= null` → payload type.
    // When false: the opposite.  Apply negation by swapping which edge is "true".
    const true_is_null = if (negated) !eq_on_true else eq_on_true;
    const true_type: ?ir.Type = if (true_is_null) ir.TNull else payload;
    const false_type: ?ir.Type = if (true_is_null) payload else ir.TNull;
    try out.append(ta.allocator, .{
        .name = key,
        .true_type = true_type,
        .false_type = false_type,
    });
    return true;
}

/// `subject.kind == Enum.Variant` on a discriminated struct union.
fn kindDiscrimFact(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    b: *const ast.Binary,
    eq_on_true: bool,
    negated: bool,
    out: *std.ArrayList(NarrowFact),
) !bool {
    // Identify subject.kind on the left and Enum.Variant on the right (or swapped).
    var subject_node: ?*ast.Node = null;
    var variant_node: ?*ast.Node = null;
    if (isKindMember(b.left)) {
        subject_node = b.left.member.object;
        variant_node = b.right;
    } else if (isKindMember(b.right)) {
        subject_node = b.right.member.object;
        variant_node = b.left;
    } else return false;

    const subject = subject_node.?;
    const key = (try pathKey(ta.allocator, subject)) orelse return false;

    const cur = placeType(state, ta, env, subject) orelse return false;
    const peeled = ir.peelDefined(cur);
    if (peeled != .union_) return false;

    // Resolve enum variant name from the pattern node.
    const vname = resolveVariantName(variant_node.?) orelse return false;
    const ename = resolveVariantEnum(state, variant_node.?) orelse return false;

    // Build variant → struct map for the union.
    const disp = try ir.displayTypeQualifiedAlloc(ta.allocator, &state.decls, peeled);
    var info = (try from_ast.discrimVariantMap(state, ta.allocator, disp)) orelse return false;
    defer info.map.deinit();

    const arm_struct = info.map.get(vname) orelse return false;
    if (!std.mem.eql(u8, info.enum_name, ename)) return false;

    // True edge: subject is the matching struct arm.
    // False edge: remaining arms (if any).
    const true_is_match = if (negated) !eq_on_true else eq_on_true;
    const match_type: ir.Type = .{ .struct_ = try state.structDeclId(arm_struct) };

    var remaining: std.ArrayList(ir.Type) = .empty;
    defer remaining.deinit(ta.allocator);
    var it = info.map.iterator();
    while (it.next()) |e| {
        if (!std.mem.eql(u8, e.key_ptr.*, vname)) {
            try remaining.append(ta.allocator, .{ .struct_ = try state.structDeclId(e.value_ptr.*) });
        }
    }
    const else_type: ?ir.Type = if (remaining.items.len == 0)
        ir.TNever
    else if (remaining.items.len == 1)
        remaining.items[0]
    else
        try ta.unionType(remaining.items);

    try out.append(ta.allocator, .{
        .name = key,
        .true_type = if (true_is_match) match_type else else_type,
        .false_type = if (true_is_match) else_type else match_type,
    });
    return true;
}

/// True for an error-set variant pattern (`E.A`) in a `@switch` prong.
fn isErrorVariantPattern(state: *state_mod.CompilerState, node: *ast.Node) bool {
    if (node.* != .member) return false;
    const m = node.member;
    if (m.property.* != .primary) return false;
    return from_ast.resolveErrorSetName(state, m.object) != null;
}

fn isKindMember(node: *ast.Node) bool {
    if (node.* != .member) return false;
    const m = node.member;
    return m.property.* == .primary and std.mem.eql(u8, m.property.primary.name, "kind");
}

fn resolveVariantName(node: *ast.Node) ?[]const u8 {
    if (node.* != .member) return null;
    const m = node.member;
    if (m.property.* != .primary) return null;
    return m.property.primary.name;
}

fn resolveVariantEnum(state: *state_mod.CompilerState, node: *ast.Node) ?[]const u8 {
    if (node.* != .member) return null;
    const m = node.member;
    return from_ast.resolveEnumName(state, m.object);
}

/// `@isError(x)` — narrow `x` to `error` on true, success arm on false.
fn extractCallFacts(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    c: *const ast.Call,
    out: *std.ArrayList(NarrowFact),
    negated: bool,
) from_ast.FromAstError!void {
    if (c.callee.* != .primary) return;
    if (!std.mem.eql(u8, c.callee.primary.name, "@isError")) return;
    if (c.args.len != 1) return;
    const key = (try pathKey(ta.allocator, c.args[0])) orelse return;

    const cur = placeType(state, ta, env, c.args[0]) orelse return;
    const peeled = ir.peelDefined(cur);
    if (!ir.isErrorUnion(peeled) and !ir.isErrorArm(peeled)) return;

    const success = try ir.unwrapError(ta, peeled);
    const true_is_error = !negated;
    try out.append(ta.allocator, .{
        .name = key,
        .true_type = if (true_is_error) ir.TError else success,
        .false_type = if (true_is_error) success else ir.TError,
    });
}

/// Transfer function: apply a statement to a flow env.
/// Declarations and simple assignments refine variable types.
pub fn transferStmt(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *FlowEnv,
    node: *ast.Node,
    ctx: *const FlowContext,
) FlowError!void {
    // A call can write bindings without a visible assignment: through a
    // pointer whose address escaped, a closure capture, or a module global.
    // Pointer-typed roots lose their field facts on any call too.
    const calls = scanCalls(state, node);
    if (calls.any) {
        env.clearNames(&ctx.escaped);
        env.clearNames(&ctx.ptrs);
    }
    if (calls.user) env.clearNames(&ctx.globals);

    switch (node.*) {
        // `assert(cond)` aborts on the false edge, so everything after it
        // runs only when `cond` held: apply the condition's true-edge facts.
        // Skip when the condition itself calls code, since a mutation there
        // may invalidate a fact that was true earlier in the expression.
        .call => |c| {
            if (isAssertCall(&c) and c.args.len >= 1 and !scanCalls(state, c.args[0]).any) {
                var facts: std.ArrayList(NarrowFact) = .empty;
                defer facts.deinit(ta.allocator);
                try extractFacts(state, ta, env, c.args[0], &facts);
                for (facts.items) |f| {
                    if (f.true_type) |tt| try env.put(f.name, tt);
                }
            }
        },
        .declaration => |d| {
            // `$x: T = v` / `$x = v` — a fresh binding replaces any facts
            // (including `x.field…`) recorded for an earlier same-named one.
            env.removeSubPaths(d.name);
            var t: ir.Type = ir.TUnknown;
            if (d.type_annotation) |ann| {
                t = from_ast.typeFromAst(ann, state, ta) catch ir.TUnknown;
            } else {
                t = inferRhsType(state, ta, env, d.value);
            }
            if (t != .unknown) try env.put(d.name, t);
        },
        .assignment => |a| {
            // Writing through a pointer can rebind any escaped local or
            // module global the pointer may alias.
            if (isDerefWrite(a.left)) {
                env.clearNames(&ctx.escaped);
                env.clearNames(&ctx.globals);
                env.clearNames(&ctx.ptrs);
                env.clearPaths();
            }
            if (a.left.* == .primary) {
                const p = a.left.primary;
                if (p.kind == .identifier or p.kind == .register) {
                    // Rebinding `x` invalidates facts about `x.field…`.
                    env.removeSubPaths(p.name);
                    const t = inferRhsType(state, ta, env, a.right);
                    // Only refine when we learned something concrete;
                    // otherwise keep the previous (possibly declared) state.
                    if (t != .unknown) try env.put(p.name, t);
                }
            } else if (try pathKey(ta.allocator, a.left)) |key| {
                // `h.u = v`: the write may alias any other tracked place, so
                // drop every path fact, then record this place's new type.
                env.clearPaths();
                const t = inferRhsType(state, ta, env, a.right);
                if (t != .unknown) try env.put(key, t);
            } else if (addrRoot(a.left) != null) {
                // Index/deref write through some root: tracked places may
                // have changed underneath their roots.
                env.clearPaths();
            }
        },
        else => {},
    }
}

/// Best-effort RHS type for flow refinement.  Returns `unknown` when the
/// expression shape is not one we model — the caller keeps the prior type.
/// Display parsing passes `state = null`: diagnostics must never fire from
/// the pre-pass (the walker reports them), and unresolvable names merely
/// degrade to `unknown` / a non-subtype that the `lookup` guard rejects.
fn inferRhsType(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    env: *const FlowEnv,
    node: *ast.Node,
) ir.Type {
    switch (node.*) {
        .literal => |lit| switch (lit.literal_type) {
            .null => return ir.TNull,
            .boolean => return ir.TBool,
            .string => return ir.TString,
            .number, .hex, .octal, .binary => {
                if (std.mem.indexOfScalar(u8, lit.value, '.') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'e') != null or
                    std.mem.indexOfScalar(u8, lit.value, 'E') != null)
                    return ir.TF64;
                return ir.TInt;
            },
        },
        .primary => |p| {
            if (p.kind == .identifier or p.kind == .register) {
                if (env.get(p.name)) |t| return t;
            }
            return ir.TUnknown;
        },
        .call => |c| {
            if (c.callee.* != .primary) return ir.TUnknown;
            const callee_name = c.callee.primary.name;
            // `@as(T, v)` → T. The qualified display round-trips through
            // `parseDisplayType` without losing `a.Foo` behind a bare
            // (potentially ambiguous) `Foo` reparse.
            if (std.mem.eql(u8, callee_name, "@as") and c.args.len == 2) {
                const disp = (from_ast.typeAstToDisplayQualified(c.args[0], state) catch return ir.TUnknown) orelse return ir.TUnknown;
                return from_ast.parseDisplayType(state, ta, disp, null) catch ir.TUnknown;
            }
            // Named function → its declared return type.
            if (state.funcDefByName(callee_name)) |def| {
                if (def.return_ir) |t| return t;
                if (def.return_type) |rt| {
                    return from_ast.parseDisplayType(state, ta, rt, null) catch ir.TUnknown;
                }
            }
            return ir.TUnknown;
        },
        .error_expr => return ir.TError,
        // `obj.field` — needed so `$cur = self.head;` seeds a real type and
        // `@for (cur != null)` can narrow the loop body.
        .member => |m| {
            if (m.property.* != .primary) return ir.TUnknown;
            const sid = ir.structIdOf(inferRhsType(state, ta, env, m.object)) orelse return ir.TUnknown;
            const named = state.declName(sid);
            const sd = from_ast.lookupStruct(state, named) orelse return ir.TUnknown;
            const field_disp = sd.types.get(m.property.primary.name) orelse return ir.TUnknown;
            return from_ast.parseDisplayType(state, ta, field_disp, null) catch ir.TUnknown;
        },
        .struct_init => |si| {
            // `User { … }` → `User` (resolveStructName never emits diagnostics).
            if (si.type_expr) |te| {
                if (from_ast.resolveStructName(state, te)) |sn| {
                    const sid = state.structIdByName(sn) orelse (state.structDeclId(sn) catch return ir.TUnknown);
                    return .{ .struct_ = sid };
                }
            }
            return ir.TUnknown;
        },
        else => return ir.TUnknown,
    }
}

/// Per-block dataflow results: the flow env at block entry.
pub const FlowResults = struct {
    allocator: std.mem.Allocator,
    /// Entry env for each reachable block (absent = unreachable).
    block_in: std.AutoHashMap(BlockId, FlowEnv),
    /// Flow env at the start of each statement node (for narrowing during
    /// the typechecker's AST walk).
    stmt_in: std.AutoHashMap(*ast.Node, FlowEnv),

    pub fn init(allocator: std.mem.Allocator) FlowResults {
        return .{
            .allocator = allocator,
            .block_in = std.AutoHashMap(BlockId, FlowEnv).init(allocator),
            .stmt_in = std.AutoHashMap(*ast.Node, FlowEnv).init(allocator),
        };
    }

    pub fn deinit(self: *FlowResults) void {
        var it = self.block_in.valueIterator();
        while (it.next()) |v| v.deinit();
        self.block_in.deinit();
        var sit = self.stmt_in.valueIterator();
        while (sit.next()) |v| v.deinit();
        self.stmt_in.deinit();
    }

    /// Snapshot of the flow env for a statement, if analyzed.
    pub fn stmtEnv(self: *const FlowResults, node: *ast.Node) ?*const FlowEnv {
        return self.stmt_in.getPtr(node);
    }
};

/// Maximum fixpoint iterations before widening loop-carried types to unknown.
const MAX_ITER = 8;

/// Run forward dataflow over `cfg` starting from `entry_env`.
/// `declared` provides the declared type of locals for join fallback.
pub fn analyze(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    cfg: *const cfg_mod.CFG,
    entry_env: FlowEnv,
    ctx: *const FlowContext,
) FlowError!FlowResults {
    var results = FlowResults.init(ta.allocator);
    errdefer results.deinit();

    // in[entry] = entry_env
    const entry_copy = try entry_env.clone();
    try results.block_in.put(cfg.entry, entry_copy);

    var worklist: std.ArrayList(BlockId) = .empty;
    defer worklist.deinit(ta.allocator);
    try worklist.append(ta.allocator, cfg.entry);

    var iter_count = std.AutoHashMap(BlockId, u32).init(ta.allocator);
    defer iter_count.deinit();

    var facts: std.ArrayList(NarrowFact) = .empty;
    defer facts.deinit(ta.allocator);

    while (worklist.items.len > 0) {
        const bid = worklist.items[worklist.items.len - 1];
        _ = worklist.pop();

        const in_ptr = results.block_in.getPtr(bid) orelse continue;
        // Work on a local copy so we don't mutate the stored in-state.
        var cur = try in_ptr.clone();
        defer cur.deinit();

        const block = &cfg.blocks.items[bid];

        // Transfer each statement.
        for (block.stmts.items) |s| {
            // Record the env at the start of this statement.
            const snap = try cur.clone();
            // Put takes ownership of the map contents (shallow type copies).
            const gop = try results.stmt_in.getOrPut(s);
            if (gop.found_existing) {
                gop.value_ptr.deinit();
            }
            gop.value_ptr.* = snap;

            try transferStmt(state, ta, &cur, s, ctx);
        }

        // Terminator: compute successor envs.
        switch (block.term) {
            .goto => |t| {
                try propagate(&results, &worklist, &iter_count, t, &cur, cfg, ta);
            },
            .br => |br| {
                var true_env = try cur.clone();
                defer true_env.deinit();
                var false_env = try cur.clone();
                defer false_env.deinit();

                try applyBranchFacts(state, ta, &true_env, &false_env, br.cond);

                try propagate(&results, &worklist, &iter_count, br.true_bb, &true_env, cfg, ta);
                try propagate(&results, &worklist, &iter_count, br.false_bb, &false_env, cfg, ta);
            },
            .switch_ => |sw| {
                // For each arm, narrow the switch subject when possible.
                var covered = std.StringHashMap(void).init(ta.allocator);
                defer covered.deinit();

                // Detect `subject.kind` discriminant switch.
                var subject_name: ?[]const u8 = null;
                var enum_name: ?[]const u8 = null;
                if (sw.cond.* == .member) {
                    const m = sw.cond.member;
                    if (m.property.* == .primary and std.mem.eql(u8, m.property.primary.name, "kind") and
                        m.object.* == .primary)
                    {
                        subject_name = m.object.primary.name;
                    }
                }

                // Optional/error-union subject: a `null` prong narrows to
                // `null`, an error-variant prong to `error`, and `@else`
                // to the payload/success arm once those are covered.
                var place_key: ?[]const u8 = null;
                var opt_payload: ?ir.Type = null;
                var err_success: ?ir.Type = null;
                if (try pathKey(ta.allocator, sw.cond)) |k| {
                    if (placeType(state, ta, &cur, sw.cond)) |st| {
                        const peeled = ir.peelDefined(st);
                        if (ir.optionalPayload(peeled)) |pl| {
                            place_key = k;
                            opt_payload = pl;
                        } else if (ir.isErrorUnion(peeled)) {
                            place_key = k;
                            err_success = try ir.unwrapError(ta, peeled);
                        }
                    }
                }
                var null_covered = false;
                var err_covered = false;

                for (sw.arms) |arm| {
                    var arm_env = try cur.clone();
                    defer arm_env.deinit();

                    if (place_key) |k| {
                        if (arm.is_else) {
                            if (opt_payload) |pl| {
                                if (null_covered) try arm_env.put(k, pl);
                            }
                            if (err_success) |ok| {
                                if (err_covered) try arm_env.put(k, ok);
                            }
                        } else {
                            for (arm.patterns) |pat| {
                                if (isNullLiteral(pat)) {
                                    null_covered = true;
                                    try arm_env.put(k, ir.TNull);
                                }
                                if (isErrorVariantPattern(state, pat)) {
                                    err_covered = true;
                                    try arm_env.put(k, ir.TError);
                                }
                            }
                        }
                    }

                    if (subject_name) |sn| {
                        if (cur.get(sn)) |subj_t| {
                            const peeled = ir.peelDefined(subj_t);
                            if (peeled == .union_) {
                                const disp = try ir.displayTypeQualifiedAlloc(ta.allocator, &state.decls, peeled);
                                if (try from_ast.discrimVariantMap(state, ta.allocator, disp)) |found| {
                                    var info = found;
                                    defer info.map.deinit();
                                    enum_name = info.enum_name;
                                    if (arm.is_else) {
                                        // Remaining arms after `covered`.
                                        var remaining: std.ArrayList(ir.Type) = .empty;
                                        defer remaining.deinit(ta.allocator);
                                        var it = info.map.iterator();
                                        while (it.next()) |e| {
                                            if (!covered.contains(e.key_ptr.*)) {
                                                try remaining.append(ta.allocator, .{ .struct_ = try state.structDeclId(e.value_ptr.*) });
                                            }
                                        }
                                        if (remaining.items.len == 1) {
                                            try arm_env.put(sn, remaining.items[0]);
                                        } else if (remaining.items.len > 1) {
                                            try arm_env.put(sn, try ta.unionType(remaining.items));
                                        }
                                    } else if (arm.patterns.len == 1) {
                                        if (resolveVariantName(arm.patterns[0])) |vn| {
                                            try covered.put(vn, {});
                                            if (info.map.get(vn)) |sname| {
                                                try arm_env.put(sn, .{ .struct_ = try state.structDeclId(sname) });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    try propagate(&results, &worklist, &iter_count, arm.bb, &arm_env, cfg, ta);
                }
                try propagate(&results, &worklist, &iter_count, sw.else_bb, &cur, cfg, ta);
            },
            .ret => {},
            .jump => |t| {
                try propagate(&results, &worklist, &iter_count, t, &cur, cfg, ta);
            },
            .loop => |t| {
                try propagate(&results, &worklist, &iter_count, t, &cur, cfg, ta);
            },
            .unreachable_ => {},
        }
    }

    return results;
}

fn propagate(
    results: *FlowResults,
    worklist: *std.ArrayList(BlockId),
    iter_count: *std.AutoHashMap(BlockId, u32),
    target: BlockId,
    out_env: *const FlowEnv,
    cfg: *const cfg_mod.CFG,
    ta: ir.TypeAlloc,
) FlowError!void {
    _ = cfg;
    const gop = try results.block_in.getOrPut(target);
    if (!gop.found_existing) {
        gop.value_ptr.* = try out_env.clone();
        try worklist.append(ta.allocator, target);
        try iter_count.put(target, 1);
        return;
    }
    // Join with existing.
    const joined = try joinFlowEnvs(ta, gop.value_ptr, out_env);
    const changed = !gop.value_ptr.eql(&joined);
    // Free old, install joined.
    gop.value_ptr.deinit();
    gop.value_ptr.* = joined;
    if (changed) {
        const n = (iter_count.get(target) orelse 0) + 1;
        try iter_count.put(target, n);
        if (n <= MAX_ITER) {
            try worklist.append(ta.allocator, target);
        } else {
            // Widening: drop all narrowings at this block so types revert to
            // the declared types from the typechecker Env.  Guarantees
            // termination in the presence of recursive type growth.
            var it = gop.value_ptr.types.keyIterator();
            var to_remove: std.ArrayList([]const u8) = .empty;
            defer to_remove.deinit(ta.allocator);
            while (it.next()) |k| try to_remove.append(ta.allocator, k.*);
            for (to_remove.items) |k| _ = gop.value_ptr.types.remove(k);
        }
    }
}

/// Apply condition-derived facts to true/false envs.
fn applyBranchFacts(
    state: *state_mod.CompilerState,
    ta: ir.TypeAlloc,
    true_env: *FlowEnv,
    false_env: *FlowEnv,
    cond: *ast.Node,
) FlowError!void {
    var facts: std.ArrayList(NarrowFact) = .empty;
    defer facts.deinit(ta.allocator);
    try extractFacts(state, ta, true_env, cond, &facts);
    for (facts.items) |f| {
        if (f.true_type) |tt| try true_env.put(f.name, tt);
        if (f.false_type) |ft| try false_env.put(f.name, ft);
    }
}
