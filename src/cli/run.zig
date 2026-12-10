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
    const eval_code = ctx.flag("eval", []const u8);

    if (flag_emit_zig) {
        common.failExit("`llts run` cannot emit Zig source; use `llts emit-zig`", .{});
    }
    if (flag_emit_asm or (emit_kind.len > 0 and !std.mem.eql(u8, emit_kind, "bin"))) {
        common.failExit("`llts run` only runs a native binary; use `llts build --emit=...` for other artifacts", .{});
    }

    // Strict typing is on by default; pass `--strict false` to opt out.
    const strict = ctx.flag("strict", bool);
    const comptime_iters = common.getComptimeMaxLoopIterations(ctx.allocator, ctx);
    llts.collector.setDefaultCap(common.getMaxErrors(ctx.allocator, ctx));

    const zig_bin = try common.getZigBin(ctx.allocator, ctx);
    errdefer ctx.allocator.free(zig_bin);
    const target = common.getTarget(ctx);
    const native_cpu = common.getNativeCpu(ctx);
    const opt = common.getOptimize(ctx);
    const runtime_path = try common.getRuntimePath(ctx.allocator, ctx);
    errdefer ctx.allocator.free(runtime_path);
    const zig_args = try common.getZigArgsFlagsOnly(ctx.allocator, ctx);
    errdefer {
        for (zig_args) |arg| ctx.allocator.free(arg);
        ctx.allocator.free(zig_args);
    }

    const code = if (eval_code.len > 0) blk: {
        const source = try pipeline.prepareEvalSource(ctx.allocator, eval_code);
        defer ctx.allocator.free(source);
        break :blk try pipeline.runNativeSource(
            ctx.allocator,
            "[eval]",
            source,
            release,
            strict,
            ctx.positional_args,
            comptime_iters,
            zig_bin,
            target,
            native_cpu,
            opt,
            runtime_path,
            zig_args,
            common.wantProgress(ctx),
        );
    } else blk: {
        const maybe_file = ctx.getArg("file");
        if (maybe_file == null or maybe_file.?.len == 0) {
            common.failExit("Missing source file to run; use `llts run <file>` or `llts -e <code>`", .{});
        }
        const file = maybe_file.?;

        var program_args: []const []const u8 = &[_][]const u8{};
        if (ctx.positional_args.len > 1) {
            program_args = ctx.positional_args[1..];
        }
        break :blk try pipeline.runNative(
            ctx.allocator,
            file,
            release,
            strict,
            program_args,
            comptime_iters,
            zig_bin,
            target,
            native_cpu,
            opt,
            runtime_path,
            zig_args,
            common.wantProgress(ctx),
        );
    };

    // Free before process.exit — exit skips `defer` and GPA would report leaks.
    for (zig_args) |arg| ctx.allocator.free(arg);
    ctx.allocator.free(zig_args);
    ctx.allocator.free(runtime_path);
    ctx.allocator.free(zig_bin);
    std.process.exit(code);
}
