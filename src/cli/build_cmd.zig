const std = @import("std");
const zli = @import("zli");
const llts = @import("llts");
const common = @import("common.zig");
const pipeline = @import("pipeline.zig");

pub fn execute(ctx: zli.CommandContext) !void {
    common.setLogLevel(ctx);
    const release = !common.getDebug(ctx);
    const flag_emit_zig = ctx.flag("emit-zig", bool);
    const flag_emit_asm = ctx.flag("emit-asm", bool);
    const emit_kind = ctx.flag("emit", []const u8);

    // Strict typing is on by default; pass `--strict false` to opt out.
    const strict = ctx.flag("strict", bool);

    const file = ctx.getArg("file").?;
    const out_val = ctx.flag("output", []const u8);
    const comptime_iters = common.getComptimeMaxLoopIterations(ctx.allocator, ctx);
    llts.collector.setDefaultCap(common.getMaxErrors(ctx.allocator, ctx));

    if (flag_emit_zig) {
        const out_path = if (out_val.len > 0) out_val else null;
        const runtime_path = try common.getRuntimePath(ctx.allocator, ctx);
        defer ctx.allocator.free(runtime_path);
        try pipeline.emitZig(ctx.allocator, file, release, strict, out_path, comptime_iters, common.getTarget(ctx), runtime_path, common.wantProgress(ctx));
        return;
    }

    const out_path = if (out_val.len > 0) out_val else std.fs.path.stem(file);
    const zig_bin = try common.getZigBin(ctx.allocator, ctx);
    defer ctx.allocator.free(zig_bin);
    const target = common.getTarget(ctx);
    const native_cpu = common.getNativeCpu(ctx);
    const opt = common.getOptimize(ctx);
    const runtime_path = try common.getRuntimePath(ctx.allocator, ctx);
    defer ctx.allocator.free(runtime_path);
    const zig_args = try common.getZigArgs(ctx.allocator, ctx);
    defer {
        for (zig_args) |arg| ctx.allocator.free(arg);
        ctx.allocator.free(zig_args);
    }

    const emit_mode: llts.pipeline.EmitZigOptions.EmitMode = if (emit_kind.len > 0)
        parseEmitKind(emit_kind) orelse common.failExit(
            "Unknown --emit kind '{s}' (expected bin, asm, llvm-ir, llvm-bc, h, docs, implib)",
            .{emit_kind},
        )
    else if (flag_emit_asm)
        .asm_code
    else
        .bin;

    try pipeline.compileNative(
        ctx.allocator,
        file,
        release,
        strict,
        out_path,
        comptime_iters,
        zig_bin,
        target,
        native_cpu,
        opt,
        emit_mode,
        runtime_path,
        zig_args,
        common.wantProgress(ctx),
    );
}

fn parseEmitKind(kind: []const u8) ?llts.pipeline.EmitZigOptions.EmitMode {
    const Mode = llts.pipeline.EmitZigOptions.EmitMode;
    const entry = struct {
        name: []const u8,
        mode: Mode,
    };
    const kinds = [_]entry{
        .{ .name = "bin", .mode = .bin },
        .{ .name = "asm", .mode = .asm_code },
        .{ .name = "llvm-ir", .mode = .llvm_ir },
        .{ .name = "llvm-bc", .mode = .llvm_bc },
        .{ .name = "h", .mode = .c_header },
        .{ .name = "docs", .mode = .docs },
        .{ .name = "implib", .mode = .implib },
    };
    for (kinds) |k| {
        if (std.mem.eql(u8, kind, k.name)) return k.mode;
    }
    return null;
}
