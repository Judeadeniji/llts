//! Spawn facts: for every function, record whether it can start a task,
//! directly or through any resolved callee.
//!
//! A spawned closure environment is allocated in the immortal arena. If a loop
//! body calls a helper that spawns, the environment is reachable after the
//! iteration even though the helper itself has returned. The emitter's
//! per-iteration immortal watermark must therefore treat such calls as an
//! escape: rewinding would hand the same address to every task.
//!
//! `CompilerState.spawn_facts` is the result: function name → may spawn.

const std = @import("std");
const ast = @import("../../ast/root.zig");
const state_mod = @import("../state.zig");

const CompilerState = state_mod.CompilerState;

const Scan = struct {
    state: *CompilerState,
    direct: bool = false,
    callees: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Scan) void {
        self.callees.deinit(self.state.allocator);
    }
};

/// Fill `state.spawn_facts`. Must run after typecheck (needs resolved call
/// targets) and before emission.
pub fn analyze(state: *CompilerState) !void {
    var scans = std.StringHashMap(Scan).init(state.allocator);
    defer {
        var it = scans.valueIterator();
        while (it.next()) |scan| scan.deinit();
        scans.deinit();
    }

    var fit = state.functions.iterator();
    while (fit.next()) |entry| {
        var scan = Scan{ .state = state };
        const node = entry.value_ptr.node;
        if (node.* == .function_decl) {
            try scanNode(&scan, node.function_decl.body);
        }
        try scans.put(state.declName(entry.key_ptr.*), scan);
    }

    var facts = std.StringHashMap(bool).init(state.allocator);
    defer facts.deinit();
    var sit = scans.iterator();
    while (sit.next()) |entry| try facts.put(entry.key_ptr.*, entry.value_ptr.direct);

    // Raise any function that reaches a spawning callee. The lattice only
    // moves false → true, so recursion terminates.
    var changed = true;
    while (changed) {
        changed = false;
        var eit = scans.iterator();
        while (eit.next()) |entry| {
            if (facts.get(entry.key_ptr.*).?) continue;
            for (entry.value_ptr.callees.items) |callee| {
                if (facts.get(callee) orelse false) {
                    try facts.put(entry.key_ptr.*, true);
                    changed = true;
                    break;
                }
            }
        }
    }

    var vit = facts.iterator();
    while (vit.next()) |entry| {
        try state.spawn_facts.put(entry.key_ptr.*, entry.value_ptr.*);
    }
}

fn isDirectSpawn(state: *CompilerState, node: *ast.Node, c: *const ast.Call) bool {
    if (c.callee.* == .primary and std.mem.eql(u8, c.callee.primary.name, "@spawn")) return true;
    return externHasTaskParam(state, node) or externHasTaskParam(state, c.callee);
}

/// True when `node` is a call to an extern with an escaping `@task`
/// parameter — a task boundary by type, whatever the extern is named.
fn externHasTaskParam(state: *CompilerState, node: *ast.Node) bool {
    const extern_name = state.extern_calls.get(node) orelse return false;
    const ext = state.externs.get(extern_name) orelse return false;
    return state_mod.externHasEscapingTaskParam(ext);
}

fn recordCallee(scan: *Scan, node: *ast.Node, c: *const ast.Call) !void {
    const target = scan.state.call_targets.get(node) orelse
        scan.state.call_targets.get(c.callee) orelse return;
    try scan.callees.append(scan.state.allocator, target.key);
}

fn scanNode(scan: *Scan, node: *ast.Node) anyerror!void {
    switch (node.*) {
        .call => |c| {
            if (isDirectSpawn(scan.state, node, &c)) scan.direct = true;
            try recordCallee(scan, node, &c);
            try scanNode(scan, c.callee);
            for (c.args) |arg| try scanNode(scan, arg);
        },
        .binary => |b| {
            try scanNode(scan, b.left);
            try scanNode(scan, b.right);
        },
        .unary => |u| try scanNode(scan, u.arg),
        .member => |m| {
            try scanNode(scan, m.object);
            try scanNode(scan, m.property);
        },
        .index => |ix| {
            try scanNode(scan, ix.object);
            if (ix.index) |v| try scanNode(scan, v);
            if (ix.end) |v| try scanNode(scan, v);
        },
        .array_literal => |al| for (al.elements) |el| try scanNode(scan, el),
        .struct_init => |si| {
            if (si.type_expr) |te| try scanNode(scan, te);
            for (si.fields) |field| try scanNode(scan, field.value);
        },
        .try_expr => |t| try scanNode(scan, t.expression),
        .unwrap_expr => |u| try scanNode(scan, u.expression),
        .comptime_expr => |ce| try scanNode(scan, ce.expr),
        .error_expr => |e| for (e.args) |arg| try scanNode(scan, arg),
        .declaration => |d| try scanNode(scan, d.value),
        .return_expr => |r| if (r.return_value) |v| try scanNode(scan, v),
        .break_expr => |b| if (b.value) |v| try scanNode(scan, v),
        .continue_expr => |c| if (c.value) |v| try scanNode(scan, v),
        .block => |b| for (b.statements) |st| try scanNode(scan, st),
        .if_expr => |i| {
            try scanNode(scan, i.condition);
            if (i.pipe_value) |pv| try scanNode(scan, pv);
            try scanNode(scan, i.body);
            if (i.else_body) |e| try scanNode(scan, e);
        },
        .switch_expr => |sw| {
            try scanNode(scan, sw.condition);
            for (sw.prongs) |prong| {
                for (prong.patterns) |p| try scanNode(scan, p);
                try scanNode(scan, prong.body);
            }
        },
        .for_expr => |f| {
            try scanNode(scan, f.expr);
            try scanNode(scan, f.body);
        },
        .defer_stmt => |d| try scanNode(scan, d.body),
        .assignment => |a| {
            try scanNode(scan, a.left);
            try scanNode(scan, a.right);
        },
        // A nested closure body is scanned conservatively with its enclosing
        // function: if it spawns, the enclosing function can start that task.
        .function_decl => |f| try scanNode(scan, f.body),
        else => {},
    }
}
