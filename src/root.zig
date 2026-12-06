const std = @import("std");

pub const scanner = @import("scanner/root.zig");
pub const ast = @import("ast/root.zig");
pub const parser = @import("parser/root.zig");
pub const pipeline = @import("pipeline.zig");
pub const io = @import("io/root.zig");
pub const diag = @import("errors/diag.zig");
pub const collector = @import("errors/collector.zig");
pub const zig_backend = @import("compiler/codegen/root.zig");
pub const runtime = @import("runtime/root.zig");
pub const resources = @import("resources.zig");
pub const package = @import("package/root.zig");
pub const compiler = @import("compiler/root.zig");

pub const Document = ast.Document;
pub const EmitZigOptions = pipeline.EmitZigOptions;

test {
    _ = scanner;
    _ = ast;
    _ = parser;
    _ = pipeline;
    _ = io;
    _ = runtime;
    _ = zig_backend;
    _ = package;
}
