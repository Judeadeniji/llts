const std = @import("std");
const zli = @import("zli");

const flags = @import("flags.zig");
const common = @import("common.zig");
const version = @import("version.zig");
const run = @import("run.zig");
const build_cmd = @import("build_cmd.zig");
const emit = @import("emit.zig");
const init_cmd = @import("init.zig");
const test_cmd = @import("test_cmd.zig");

fn showHelp(ctx: zli.CommandContext) !void {
    if (ctx.flag("version", bool)) {
        version.print();
        std.process.exit(0);
    }
    const eval_code = ctx.flag("eval", []const u8);
    if (eval_code.len > 0) {
        return run.execute(ctx);
    }
    common.setLogLevel(ctx);
    try ctx.command.printHelp();
}

pub fn build(init_opts: zli.InitOptions) !*zli.Command {
    const root = try zli.Command.init(init_opts, .{
        .name = "llts",
        .description = "LLTS — a general-purpose language",
        .version = version.VERSION,
    }, showHelp);

    try flags.addRunFlags(root);
    try root.addFlag(flags.version_flag);

    const version_sub = try zli.Command.init(init_opts, .{
        .name = "version",
        .shortcut = "v",
        .description = "Show version information",
    }, version.versionCmd);
    try root.addCommand(version_sub);

    const run_cmd = try zli.Command.init(init_opts, .{
        .name = "run",
        .description = "Compile and run an LLTS source file natively",
    }, run.execute);
    try flags.addRunFlags(run_cmd);
    try run_cmd.addPositionalArg(.{
        .name = "file",
        .description = "Source (.lls) file to run",
        .required = false,
    });
    try run_cmd.addPositionalArg(.{
        .name = "args",
        .description = "Arguments forwarded to the program",
        .required = false,
        .variadic = true,
        .passthrough = false,
    });
    try root.addCommand(run_cmd);

    const build_sub = try zli.Command.init(init_opts, .{
        .name = "build",
        .description = "Compile an LLTS source file to a native binary",
    }, build_cmd.execute);
    try flags.addCompileFlags(build_sub);
    try build_sub.addFlag(.{
        .name = "output",
        .shortcut = "o",
        .description = "Output file path (default: out)",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try build_sub.addPositionalArg(.{
        .name = "file",
        .description = "Source file to compile",
        .required = true,
    });
    try root.addCommand(build_sub);

    const emit_zig_sub = try zli.Command.init(init_opts, .{
        .name = "emit-zig",
        .description = "Emit runtime-driving Zig code from an LLTS source file",
    }, emit.execute);
    try flags.addEmitZigFlags(emit_zig_sub);
    try emit_zig_sub.addFlag(.{
        .name = "output",
        .shortcut = "o",
        .description = "Output file path (default: stdout)",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try emit_zig_sub.addPositionalArg(.{
        .name = "file",
        .description = "Source file to emit",
        .required = true,
    });
    try root.addCommand(emit_zig_sub);

    const test_sub = try zli.Command.init(init_opts, .{
        .name = "test",
        .description = "Run *_test.lls tests in packages",
    }, test_cmd.execute);
    try flags.addCompileFlags(test_sub);
    try test_sub.addFlag(.{
        .name = "run",
        .description = "Run only tests whose name matches this pattern",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try test_sub.addFlag(.{
        .name = "bench",
        .shortcut = "b",
        .description = "Run benchmarks matching this pattern ('.' for all)",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try test_sub.addFlag(.{
        .name = "benchtime",
        .description = "Target benchmark time (default 1s; ns, us, ms, s)",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try test_sub.addFlag(.{
        .name = "count",
        .description = "Run each test and benchmark this many times (default 1)",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try test_sub.addFlag(.{
        .name = "failfast",
        .description = "Stop after the first failing test",
        .type = .Bool,
        .default_value = .{ .Bool = false },
    });
    try test_sub.addFlag(.{
        .name = "short",
        .description = "Tell tests to skip long-running work (test.Short())",
        .type = .Bool,
        .default_value = .{ .Bool = false },
    });
    try test_sub.addFlag(.{
        .name = "list",
        .description = "List tests and benchmarks matching this pattern, then exit",
        .type = .String,
        .default_value = .{ .String = "" },
    });
    try test_sub.addFlag(.{
        .name = "verbose",
        .shortcut = "v",
        .description = "Also print `=== RUN` lines before each test",
        .type = .Bool,
        .default_value = .{ .Bool = false },
    });
    try test_sub.addPositionalArg(.{
        .name = "pattern",
        .description = "Files, directories, or globs (default: the current directory)",
        .required = false,
        .variadic = true,
        .passthrough = false,
    });
    try root.addCommand(test_sub);

    const init_sub = try zli.Command.init(init_opts, .{
        .name = "init",
        .description = "Create a starter llts.mod package manifest",
    }, init_cmd.execute);
    try init_sub.addPositionalArg(.{
        .name = "name",
        .description = "Module name (default: name of the current directory)",
        .required = false,
    });
    try root.addCommand(init_sub);

    return root;
}
