const std = @import("std");
const zli = @import("zli");
const llts = @import("llts");
const common = @import("common.zig");
const pipeline = @import("pipeline.zig");

pub fn execute(ctx: zli.CommandContext) !void {
    common.setLogLevel(ctx);
    const release = !common.getDebug(ctx);
    const strict = ctx.flag("strict", bool);
    const file = ctx.getArg("file").?;
    const out_val = ctx.flag("output", []const u8);
    const out_path: ?[]const u8 = if (out_val.len > 0) out_val else null;
    const runtime_path = try common.getRuntimePath(ctx.allocator, ctx);
    defer ctx.allocator.free(runtime_path);
    const comptime_iters = common.getComptimeMaxLoopIterations(ctx.allocator, ctx);
    llts.collector.setDefaultCap(common.getMaxErrors(ctx.allocator, ctx));

    try pipeline.emitZig(ctx.allocator, file, release, strict, out_path, comptime_iters, common.getTarget(ctx), runtime_path, common.wantProgress(ctx));
}
