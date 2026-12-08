const std = @import("std");
const zli = @import("zli");
const llts = @import("llts");
const io = llts.io;

pub fn setLogLevel(ctx: zli.CommandContext) void {
    const str = ctx.flag("log-level", []const u8);
    if (str.len > 0) {
        if (io.Level.parse(str)) |l| {
            io.log.setLevel(l);
        } else {
            failExit("Invalid log level \"{s}\"; expected trace, debug, info, warn, or error", .{str});
        }
    }
}

/// Stage progress is on by default; `--quiet` / `-q` silences it.
pub fn wantProgress(ctx: zli.CommandContext) bool {
    return !ctx.flag("quiet", bool);
}

/// Maximum collected compile errors before suppressing the rest.
/// `0` means unlimited; defaults to 100.
pub fn getMaxErrors(allocator: std.mem.Allocator, ctx: zli.CommandContext) usize {
    const flag_val = ctx.flag("max-errors", []const u8);
    if (flag_val.len > 0) {
        if (std.fmt.parseInt(usize, flag_val, 10)) |v| return v else |_| {}
    }
    if (std.process.getEnvVarOwned(allocator, "LLTS_MAX_ERRORS")) |env_val| {
        defer allocator.free(env_val);
        if (std.fmt.parseInt(usize, env_val, 10)) |v| return v else |_| {}
    } else |_| {}
    return 100;
}

pub fn getComptimeMaxLoopIterations(allocator: std.mem.Allocator, ctx: zli.CommandContext) ?usize {
    const flag_val = ctx.flag("comptime-max-loop-iterations", []const u8);
    if (flag_val.len > 0) {
        if (std.fmt.parseInt(usize, flag_val, 10)) |v| return v else |_| {}
    }
    if (std.process.getEnvVarOwned(allocator, "LLTS_COMPTIME_MAX_LOOP_ITERATIONS")) |env_val| {
        defer allocator.free(env_val);
        if (std.fmt.parseInt(usize, env_val, 10)) |v| return v else |_| {}
    } else |_| {}
    return null;
}

/// Resolve the zig compiler path from `--zig-bin`, `LLTS_ZIG_BIN`, or `"zig"`.
/// Caller owns the returned slice and must free it.
pub fn getZigBin(allocator: std.mem.Allocator, ctx: zli.CommandContext) ![]u8 {
    const flag_val = ctx.flag("zig-bin", []const u8);
    if (flag_val.len > 0) return try allocator.dupe(u8, flag_val);
    if (std.process.getEnvVarOwned(allocator, "LLTS_ZIG_BIN")) |env_val| {
        return env_val;
    } else |_| {}
    return try allocator.dupe(u8, "zig");
}

/// `null` leaves Zig's own default, which is `Debug`. Development builds keep
/// the traced debug lowering; opt into an optimized mode for shipping.
pub fn getOptimize(ctx: zli.CommandContext) ?[]const u8 {
    const opt_val = ctx.flag("optimize", []const u8);
    if (opt_val.len > 0) return opt_val;
    if (ctx.flag("release", bool)) return "ReleaseFast";
    return null;
}

/// Whether to emit the debug lowering (line tracing, site markers). This is
/// the default; it is disabled by `--release` and by any non-`Debug` `-O` mode.
pub fn getDebug(ctx: zli.CommandContext) bool {
    if (ctx.flag("release", bool)) return false;
    const opt_val = ctx.flag("optimize", []const u8);
    if (opt_val.len > 0) return std.mem.eql(u8, opt_val, "Debug");
    return true;
}

pub fn getTarget(ctx: zli.CommandContext) ?[]const u8 {
    const flag_val = ctx.flag("target", []const u8);
    if (flag_val.len > 0) return flag_val;
    return null;
}

/// `--native-cpu` asks Zig to tune for the build host. It cannot be combined
/// with a cross-compilation target, where "native" would be the wrong CPU.
pub fn getNativeCpu(ctx: zli.CommandContext) bool {
    const enabled = ctx.flag("native-cpu", bool);
    if (enabled and getTarget(ctx) != null) {
        failExit("--native-cpu cannot be combined with --target", .{});
    }
    return enabled;
}

/// Path to the runtime root. Prefer `--runtime-path`, else locate it from
/// `LLTS_HOME` / the executable / the working directory. Caller owns the slice.
pub fn getRuntimePath(allocator: std.mem.Allocator, ctx: zli.CommandContext) ![]u8 {
    const flag_val = ctx.flag("runtime-path", []const u8);
    if (flag_val.len > 0) return try allocator.dupe(u8, flag_val);
    return llts.resources.resolveRuntimePath(allocator) catch {
        failExit("runtime not found (pass --runtime-path or set LLTS_HOME)", .{});
    };
}

fn appendSplitTokens(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) : (i += 1) {}
        if (i >= text.len) break;

        var token: std.ArrayList(u8) = .empty;
        defer token.deinit(allocator);
        var in_quote: ?u8 = null;
        while (i < text.len) {
            const c = text[i];
            if (in_quote) |q| {
                if (c == q) {
                    in_quote = null;
                } else if (c == '\\' and i + 1 < text.len) {
                    i += 1;
                    try token.append(allocator, text[i]);
                } else {
                    try token.append(allocator, c);
                }
            } else {
                if (c == '"' or c == '\'') {
                    in_quote = c;
                } else if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                    break;
                } else if (c == '\\' and i + 1 < text.len) {
                    i += 1;
                    try token.append(allocator, text[i]);
                } else {
                    try token.append(allocator, c);
                }
            }
            i += 1;
        }
        try list.append(allocator, try token.toOwnedSlice(allocator));
    }
}

pub fn getZigArgs(allocator: std.mem.Allocator, ctx: zli.CommandContext) ![]const []const u8 {
    return collectZigArgs(allocator, ctx, true);
}

/// Like `getZigArgs`, but never treats trailing positionals as zig args.
/// Use for `llts run`, where positionals after the file are program argv.
pub fn getZigArgsFlagsOnly(allocator: std.mem.Allocator, ctx: zli.CommandContext) ![]const []const u8 {
    return collectZigArgs(allocator, ctx, false);
}

fn collectZigArgs(allocator: std.mem.Allocator, ctx: zli.CommandContext, include_positionals: bool) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (args.items) |arg| allocator.free(arg);
        args.deinit(allocator);
    }

    if (std.process.getEnvVarOwned(allocator, "LLTS_ZIG_ARGS")) |env_val| {
        defer allocator.free(env_val);
        try appendSplitTokens(allocator, &args, env_val);
    } else |_| {}

    const flag_val = ctx.flag("zig-args", []const u8);
    if (flag_val.len > 0) {
        try appendSplitTokens(allocator, &args, flag_val);
    }

    if (include_positionals and ctx.positional_args.len > 1) {
        for (ctx.positional_args[1..]) |arg| {
            try args.append(allocator, try allocator.dupe(u8, arg));
        }
    }

    return try args.toOwnedSlice(allocator);
}

/// Print a fatal CLI error and exit 1.
/// The `Error:` label and trailing newline belong to this helper: callers pass
/// the body only, with no `\n`.
pub fn failExit(comptime format: []const u8, args: anytype) noreturn {
    io.printStderr("Error: " ++ format ++ "\n", args);
    std.process.exit(1);
}

/// Human-readable reason for a host error: `error.FileNotFound` → `file not found`.
/// Anything unmapped keeps its Zig error name.
pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "file not found",
        error.AccessDenied => "permission denied",
        error.NotDir => "not a directory",
        error.IsDir => "is a directory",
        error.NoSpaceLeft => "no space left on device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.NameTooLong => "path too long",
        else => @errorName(err),
    };
}

pub fn readSourceOrExit(allocator: std.mem.Allocator, path: []const u8) []const u8 {
    return std.fs.cwd().readFileAlloc(allocator, path, 16 * 1024 * 1024) catch |err| {
        failExit("Cannot read \"{s}\": {s}", .{ path, reason(err) });
    };
}
