//! Zig code emitter — entry point for lowering LLTS to host Zig.
//!
//! Lowers an analyzed, typed LLTS AST into a monolithic runtime-driving Zig
//! source file. The emitted file imports the runtime as the Zig module `rt`
//! and calls its ops directly, so LLVM (via zig build-exe -O ReleaseFast) can
//! inline and optimize the hot paths without LLTS maintaining its own LLVM backend.
const std = @import("std");
const ast = @import("../../ast/root.zig");
const state_mod = @import("../state.zig");
const emitter = @import("emitter/root.zig");

pub const EmitOptions = struct {
    release: bool = false,
    /// Path to the LLTS runtime root. Emitted code imports it as the Zig module
    /// `rt`; `llts run` / `llts build` pass this path to zig with `-Mrt`.
    runtime_path: []const u8 = "src/runtime/root.zig",
};

pub fn emitRuntimeZig(
    allocator: std.mem.Allocator,
    doc: *ast.Document,
    state: *state_mod.CompilerState,
    writer: *std.Io.Writer,
    options: EmitOptions,
) !void {
    var emit_ctx = try emitter.Emitter.init(allocator, doc, state, writer, options);
    defer emit_ctx.deinit();
    try emit_ctx.emit();
}
