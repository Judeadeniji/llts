const std = @import("std");
const llts = @import("llts");
const io = llts.io;
const common = @import("common.zig");

fn hasMain(allocator: std.mem.Allocator, source: []const u8) bool {
    var scan_res = llts.scanner.scan(allocator, source, "[eval]") catch return false;
    defer llts.scanner.deinitScanResult(&scan_res);

    var i: usize = 0;
    while (i + 1 < scan_res.tokens.items.len) : (i += 1) {
        const tok = scan_res.tokens.items[i];
        if (std.mem.eql(u8, tok.value, "func")) {
            const next_tok = scan_res.tokens.items[i + 1];
            if (next_tok.type == .identifier and std.mem.eql(u8, next_tok.value, "main")) {
                return true;
            }
        }
    }
    return false;
}

pub fn prepareEvalSource(allocator: std.mem.Allocator, code: []const u8) ![]u8 {
    if (hasMain(allocator, code)) {
        return try allocator.dupe(u8, code);
    }
    const trimmed = std.mem.trim(u8, code, " \t\r\n");
    const needs_semi = trimmed.len > 0 and trimmed[trimmed.len - 1] != ';' and trimmed[trimmed.len - 1] != '}';
    if (needs_semi) {
        return try std.fmt.allocPrint(allocator, "{s};\npub @func main() {{}}\n", .{code});
    } else {
        return try std.fmt.allocPrint(allocator, "{s}\npub @func main() {{}}\n", .{code});
    }
}

fn progressPtr(progress: *io.Progress) ?*io.Progress {
    return if (progress.enabled) progress else null;
}

pub fn emitZig(
    allocator: std.mem.Allocator,
    path: []const u8,
    release: bool,
    strict: bool,
    output_path: ?[]const u8,
    comptime_max_loop_iterations: ?usize,
    target: ?[]const u8,
    runtime_path: ?[]const u8,
    progress_enabled: bool,
) !void {
    llts.diag.reset();
    const source = common.readSourceOrExit(allocator, path);
    defer allocator.free(source);

    var progress: io.Progress = .{
        .enabled = progress_enabled,
        .summary = "emitted",
        .path = path,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    llts.pipeline.emitZigCode(allocator, path, source, &out.writer, .{
        .debug = !release,
        .strict = strict,
        .comptime_max_loop_iterations = comptime_max_loop_iterations,
        .target = target,
        .runtime_path = runtime_path orelse "src/runtime/root.zig",
        .progress = progressPtr(&progress),
    }) catch |err| {
        if (!llts.diag.wasEmitted()) {
            common.failExit("Zig emit failed: {s}", .{common.reason(err)});
        }
        std.process.exit(1);
    };
    if (progress_enabled) progress.done();

    const generated = out.writer.buffer[0..out.writer.end];
    if (output_path) |out_path| {
        std.Io.Dir.cwd().writeFile(io.sys.io(), .{ .sub_path = out_path, .data = generated }) catch |err| {
            common.failExit("Cannot write \"{s}\": {s}", .{ out_path, common.reason(err) });
        };
    } else {
        io.writeStdout(generated);
    }
}

pub fn compileNativeSource(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    release: bool,
    strict: bool,
    out_path: []const u8,
    comptime_max_loop_iterations: ?usize,
    zig_bin: []const u8,
    target: ?[]const u8,
    native_cpu: bool,
    zig_opt: ?[]const u8,
    emit_mode: llts.pipeline.EmitZigOptions.EmitMode,
    runtime_path: ?[]const u8,
    zig_args: []const []const u8,
    progress_enabled: bool,
) !void {
    llts.diag.reset();
    var progress: io.Progress = .{
        .enabled = progress_enabled,
        .summary = "built",
        .path = path,
    };
    llts.pipeline.compileNativeBinary(allocator, path, source, out_path, .{
        .debug = !release,
        .strict = strict,
        .comptime_max_loop_iterations = comptime_max_loop_iterations,
        .zig_bin = zig_bin,
        .target = target,
        .native_cpu = native_cpu,
        .zig_optimize = zig_opt,
        .emit_mode = emit_mode,
        .runtime_path = runtime_path orelse "src/runtime/root.zig",
        .zig_args = zig_args,
        .progress = progressPtr(&progress),
    }) catch |err| {
        if (!llts.diag.wasEmitted()) {
            common.failExit("Native compile failed: {s}", .{common.reason(err)});
        }
        std.process.exit(1);
    };
}

/// Compile an LLTS source file to a native binary via the native backend.
/// Strict mode is on by default for native targets.
pub fn compileNative(
    allocator: std.mem.Allocator,
    path: []const u8,
    release: bool,
    strict: bool,
    out_path: []const u8,
    comptime_max_loop_iterations: ?usize,
    zig_bin: []const u8,
    target: ?[]const u8,
    native_cpu: bool,
    zig_opt: ?[]const u8,
    emit_mode: llts.pipeline.EmitZigOptions.EmitMode,
    runtime_path: ?[]const u8,
    zig_args: []const []const u8,
    progress_enabled: bool,
) !void {
    const source = common.readSourceOrExit(allocator, path);
    defer allocator.free(source);
    try compileNativeSource(
        allocator,
        path,
        source,
        release,
        strict,
        out_path,
        comptime_max_loop_iterations,
        zig_bin,
        target,
        native_cpu,
        zig_opt,
        emit_mode,
        runtime_path,
        zig_args,
        progress_enabled,
    );
}

pub fn runNativeSource(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    release: bool,
    strict: bool,
    script_args: []const []const u8,
    comptime_max_loop_iterations: ?usize,
    zig_bin: []const u8,
    target: ?[]const u8,
    native_cpu: bool,
    zig_opt: ?[]const u8,
    runtime_path: ?[]const u8,
    zig_args: []const []const u8,
    progress_enabled: bool,
) !u8 {
    return runNativeSourceCaptured(allocator, path, source, release, strict, script_args, comptime_max_loop_iterations, zig_bin, target, native_cpu, zig_opt, runtime_path, zig_args, progress_enabled, null) catch |err| {
        if (!llts.diag.wasEmitted()) {
            common.failExit("Native run failed: {s}", .{common.reason(err)});
        }
        std.process.exit(1);
    };
}

/// Like `runNativeSource`, but returns the failure instead of exiting so
/// parallel callers can report it, and can redirect the program's stdout into
/// `capture` instead of the terminal.
pub fn runNativeSourceCaptured(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    release: bool,
    strict: bool,
    script_args: []const []const u8,
    comptime_max_loop_iterations: ?usize,
    zig_bin: []const u8,
    target: ?[]const u8,
    native_cpu: bool,
    zig_opt: ?[]const u8,
    runtime_path: ?[]const u8,
    zig_args: []const []const u8,
    progress_enabled: bool,
    capture: ?*std.ArrayList(u8),
) !u8 {
    llts.diag.reset();
    var progress: io.Progress = .{
        .enabled = progress_enabled,
        .summary = "ran",
        .path = path,
    };
    return llts.pipeline.runNativeBinary(allocator, path, source, script_args, .{
        .debug = !release,
        .strict = strict,
        .comptime_max_loop_iterations = comptime_max_loop_iterations,
        .zig_bin = zig_bin,
        .target = target,
        .native_cpu = native_cpu,
        .zig_optimize = zig_opt,
        .runtime_path = runtime_path orelse "src/runtime/root.zig",
        .zig_args = zig_args,
        .progress = progressPtr(&progress),
        .capture_stdout = capture,
    });
}

/// Compile source with the native backend to a temporary binary, run it with
/// `script_args`, then delete the binary. Returns the program's exit status so
/// callers can free owned resources before exiting (GPA detects leaks on exit).
pub fn runNative(
    allocator: std.mem.Allocator,
    path: []const u8,
    release: bool,
    strict: bool,
    script_args: []const []const u8,
    comptime_max_loop_iterations: ?usize,
    zig_bin: []const u8,
    target: ?[]const u8,
    native_cpu: bool,
    zig_opt: ?[]const u8,
    runtime_path: ?[]const u8,
    zig_args: []const []const u8,
    progress_enabled: bool,
) !u8 {
    const source = common.readSourceOrExit(allocator, path);
    defer allocator.free(source);
    return try runNativeSource(
        allocator,
        path,
        source,
        release,
        strict,
        script_args,
        comptime_max_loop_iterations,
        zig_bin,
        target,
        native_cpu,
        zig_opt,
        runtime_path,
        zig_args,
        progress_enabled,
    );
}
