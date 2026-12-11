const std = @import("std");
const zli = @import("zli");

pub const log_level = zli.Flag{
    .name = "log-level",
    .description = "Set log level (err, warn, info, debug)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const quiet = zli.Flag{
    .name = "quiet",
    .shortcut = "q",
    .description = "Hide compiler stage progress timings",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const release = zli.Flag{
    .name = "release",
    .shortcut = "r",
    .description = "Build with ReleaseFast and no debug tracing (default is Debug)",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const optimize = zli.Flag{
    .name = "optimize",
    .shortcut = "O",
    .description = "Optimization mode for native compilation (Debug, ReleaseFast, ReleaseSafe, ReleaseSmall); default Debug",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const target = zli.Flag{
    .name = "target",
    .description = "Target triple for native compilation (e.g. x86_64-linux, aarch64-macos)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const native_cpu = zli.Flag{
    .name = "native-cpu",
    .description = "Tune codegen for the host CPU (-mcpu=native); ignored with --target",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const strict = zli.Flag{
    .name = "strict",
    .shortcut = "s",
    .description = "Enforce sound type system (mandatory parameter types, strict null/union safety); on by default",
    .type = .Bool,
    .default_value = .{ .Bool = true },
};

pub const emit_zig = zli.Flag{
    .name = "emit-zig",
    .description = "Emit runtime-driving Zig code (for inspection or compilation)",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const emit_bin = zli.Flag{
    .name = "emit-bin",
    .description = "Emit a native machine code binary (native is the default)",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const emit_asm = zli.Flag{
    .name = "emit-asm",
    .description = "Emit target assembly (.s)",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const emit = zli.Flag{
    .name = "emit",
    .description = "Native artifact kind to emit: bin, asm, llvm-ir, llvm-bc, h, docs, implib (native emission)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const zig_args = zli.Flag{
    .name = "zig-args",
    .description = "Options forwarded to the zig cli (e.g. --zig-args=\"-fstrip -flto\", env LLTS_ZIG_ARGS)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const zig_bin = zli.Flag{
    .name = "zig-bin",
    .description = "Path to the zig compiler executable (default 'zig', env LLTS_ZIG_BIN)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const runtime_path = zli.Flag{
    .name = "runtime-path",
    .description = "Path to the LLTS runtime module for the emitted code (default 'src/runtime/root.zig')",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const max_errors = zli.Flag{
    .name = "max-errors",
    .description = "Max collected compile errors before suppressing the rest (default 100, 0 = unlimited, env LLTS_MAX_ERRORS)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const comptime_max_loop_iterations = zli.Flag{
    .name = "comptime-max-loop-iterations",
    .description = "Max loop iterations in constant evaluation (default 100000, env LLTS_COMPTIME_MAX_LOOP_ITERATIONS)",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub const version_flag = zli.Flag{
    .name = "version",
    .shortcut = "V",
    .description = "Show version information and exit",
    .type = .Bool,
    .default_value = .{ .Bool = false },
};

pub const eval = zli.Flag{
    .name = "eval",
    .shortcut = "e",
    .description = "Evaluate inline source code",
    .type = .String,
    .default_value = .{ .String = "" },
};

pub fn addCompileFlags(cmd: *zli.Command) !void {
    try cmd.addFlag(log_level);
    try cmd.addFlag(quiet);
    try cmd.addFlag(release);
    try cmd.addFlag(optimize);
    try cmd.addFlag(target);
    try cmd.addFlag(native_cpu);
    try cmd.addFlag(strict);
    try cmd.addFlag(emit_zig);
    try cmd.addFlag(emit_bin);
    try cmd.addFlag(emit_asm);
    try cmd.addFlag(emit);
    try cmd.addFlag(zig_args);
    try cmd.addFlag(zig_bin);
    try cmd.addFlag(runtime_path);
    try cmd.addFlag(comptime_max_loop_iterations);
    try cmd.addFlag(max_errors);
}

pub fn addRunFlags(cmd: *zli.Command) !void {
    try addCompileFlags(cmd);
    try cmd.addFlag(eval);
}

pub fn addEmitZigFlags(cmd: *zli.Command) !void {
    try cmd.addFlag(log_level);
    try cmd.addFlag(quiet);
    try cmd.addFlag(release);
    // `getDebug` reads `optimize` to decide whether to emit the traced
    // lowering, so the flag must exist even though emit-zig does not compile.
    try cmd.addFlag(optimize);
    try cmd.addFlag(strict);
    try cmd.addFlag(target);
    try cmd.addFlag(runtime_path);
    try cmd.addFlag(comptime_max_loop_iterations);
    try cmd.addFlag(max_errors);
}
