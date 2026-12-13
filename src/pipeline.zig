const std = @import("std");
const scanner = @import("scanner/root.zig");
const parser = @import("parser/root.zig");
const compiler = @import("compiler/root.zig");
const zig_backend = @import("compiler/codegen/root.zig");
const report = @import("errors/report.zig");
const diag = @import("errors/diag.zig");
const collector_mod = @import("errors/collector.zig");
const io = @import("io/root.zig");
const ast = @import("ast/root.zig");
const resources = @import("resources.zig");

pub const EmitZigOptions = struct {
    debug: bool = true,
    /// Native emission typechecks under strict soundness **by default**
    /// (native-backend Core Principle #1: "Strict by Default"). Callers may
    /// pass `false` explicitly to opt out during the transition.
    strict: bool = true,
    comptime_max_loop_iterations: ?usize = null,
    /// Path to the LLTS runtime root (`root.zig`). Emitted code imports it as
    /// the Zig module `rt`; compilation passes this path as `-Mrt`.
    runtime_path: []const u8 = "src/runtime/root.zig",
    /// Path to zig compiler executable (defaults to "zig", or env LLTS_ZIG_BIN).
    zig_bin: []const u8 = "zig",
    /// Target triple for native compilation (e.g. x86_64-linux, aarch64-macos).
    target: ?[]const u8 = null,
    /// Tune for the build host (`-mcpu=native`). Only valid without a target.
    native_cpu: bool = false,
    /// Optimization mode passed to `zig build-exe` (e.g. "ReleaseFast", "ReleaseSmall", "Debug").
    zig_optimize: ?[]const u8 = null,
    /// What output format to emit.
    emit_mode: EmitMode = .bin,
    /// Additional arguments/options forwarded directly to `zig build-exe`.
    zig_args: []const []const u8 = &.{},
    /// Maximum diagnostics collected before suppression (0 = unlimited).
    /// `null` uses the process default (`--max-errors` / `LLTS_MAX_ERRORS`).
    max_errors: ?usize = null,
    /// Optional stage progress reporter (CLI). Null keeps library/tests silent.
    progress: ?*io.Progress = null,
    /// When set, the compiled program's stdout is appended here instead of being
    /// written through. Parallel test runs use it to keep one block per file.
    capture_stdout: ?*std.ArrayList(u8) = null,
    /// Optional out-parameter for the Zig compile time (ns).
    compile_ns: ?*u64 = null,
    /// Optional out-parameter for the program run time (ns).
    run_ns: ?*u64 = null,

    pub const EmitMode = enum {
        bin,
        asm_code,
        llvm_ir,
        llvm_bc,
        c_header,
        docs,
        implib,
        zig_source,
    };
};

fn progressBegin(options: EmitZigOptions, name: []const u8) void {
    if (options.progress) |p| p.begin(name);
}

fn progressBeginWaiting(options: EmitZigOptions, name: []const u8) void {
    if (options.progress) |p| p.beginWaiting(name);
}

fn progressEnd(options: EmitZigOptions) void {
    if (options.progress) |p| p.end();
}

fn progressDone(options: EmitZigOptions) void {
    if (options.progress) |p| p.done();
}

/// Emit a source file as runtime-driving Zig code (the native backend output).
/// Pass any `std.io` writer; the result is a monolithic `.zig` compilation unit.
pub fn emitZigCode(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    writer: *std.Io.Writer,
    options: EmitZigOptions,
) !void {
    var coll = collector_mod.Collector.init(allocator, options.max_errors orelse collector_mod.getDefaultCap());
    defer coll.deinit();
    diag.reset();
    collector_mod.setActive(&coll);
    defer collector_mod.clearActive();

    if (options.progress) |p| {
        if (p.path == null) p.path = path;
    }

    progressBegin(options, "scanning");
    var scan_result = scanner.scan(allocator, source, path) catch |err| {
        progressEnd(options);
        return err;
    };
    progressEnd(options);
    defer scanner.deinitScanResult(&scan_result);
    if (coll.hasErrors()) {
        coll.reportAll();
        return error.CompilationFailed;
    }

    var parse_diags: std.ArrayList(ast.Diagnostic) = .empty;
    defer parse_diags.deinit(allocator);
    progressBegin(options, "parsing");
    var doc = parser.parse(allocator, scan_result.tokens.items, path, source, &parse_diags) catch |err| {
        progressEnd(options);
        return err;
    };
    progressEnd(options);
    defer doc.deinit();

    for (doc.diagnostics) |d| {
        _ = coll.add(doc.path, doc.source, d.line, d.column, d.message, .err);
    }
    if (coll.hasErrors()) {
        coll.reportAll();
        return error.CompilationFailed;
    }

    progressBegin(options, "analyzing");
    var state = compiler.analyze(allocator, &doc, .{
        .debug = options.debug,
        .strict = options.strict,
        .comptime_max_loop_iterations = options.comptime_max_loop_iterations,
        .target = options.target,
    }) catch |err| {
        progressEnd(options);
        if (coll.hasErrors()) coll.reportAll();
        return err;
    };
    progressEnd(options);

    if (coll.hasErrors()) {
        compiler.state_mod.deinit(&state);
        coll.reportAll();
        return error.CompilationFailed;
    }

    progressBegin(options, "emitting");
    zig_backend.emitRuntimeZig(allocator, &doc, &state, writer, .{
        .release = !options.debug,
        .runtime_path = options.runtime_path,
    }) catch |err| {
        progressEnd(options);
        compiler.state_mod.deinit(&state);
        if (coll.items.items.len > 0) coll.reportAll();
        return err;
    };
    progressEnd(options);
    compiler.state_mod.deinit(&state);

    // The emitter recovers per declaration, so it can return success while
    // diagnostics are pending. Flush them, and never let a caller write the
    // (now partial) Zig unit or invoke `zig`.
    if (coll.items.items.len > 0) coll.reportAll();
    if (coll.hasErrors()) return error.CompilationFailed;
}

/// Directory for zig's local cache when compiling a native unit.
///
/// The project's own `.zig-cache` holds every `zig build` artifact and grows
/// into gigabytes; measured on this repo, a cache miss there costs roughly
/// three times a miss in a small dedicated cache. Native runs are almost
/// always misses (each program's text is different, so zig re-analyzes the
/// runtime every time), which makes that gap the dominant per-run cost.
/// Keeping the two caches apart stops native builds from feeding the project
/// cache. The default lives on the system temp filesystem (`TMPDIR`, else
/// `/tmp`), which measured ~1.5x faster than a cache under `$HOME` for the same
/// work; `LLTS_NATIVE_CACHE_DIR` relocates it, and `XDG_CACHE_HOME`/`HOME` pick
/// a persistent location when no temp directory exists.
fn resolveNativeCacheDir(allocator: std.mem.Allocator) !?[]u8 {
    const dir = blk: {
        if (try nonEmptyEnv(allocator, "LLTS_NATIVE_CACHE_DIR")) |dir| break :blk dir;
        if (try nonEmptyEnv(allocator, "TMPDIR")) |base| {
            defer allocator.free(base);
            break :blk try std.fs.path.join(allocator, &.{ base, "llts-native-cache" });
        }
        if (io.sys.accessAbsolute("/tmp")) |_| {
            break :blk try std.fs.path.join(allocator, &.{ "/tmp", "llts-native-cache" });
        } else |_| {}
        if (try nonEmptyEnv(allocator, "XDG_CACHE_HOME")) |base| {
            defer allocator.free(base);
            break :blk try std.fs.path.join(allocator, &.{ base, "llts", "native" });
        }
        if (try nonEmptyEnv(allocator, "HOME")) |home| {
            defer allocator.free(home);
            break :blk try std.fs.path.join(allocator, &.{ home, ".cache", "llts", "native" });
        }
        return null;
    };
    errdefer allocator.free(dir);
    io.sys.makePath(dir) catch {};
    return dir;
}

/// Read an environment variable, treating unset and empty alike (`TMPDIR=` must
/// not turn the cache path into a relative directory inside the cwd).
fn nonEmptyEnv(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const value = io.sys.getenv(name) orelse return null;
    if (value.len == 0) return null;
    return try allocator.dupe(u8, value);
}

/// Whether the caller already chose a cache directory through `zig_args`.
fn zigArgsSetCacheDir(zig_args: []const []const u8) bool {
    for (zig_args) |arg| {
        if (std.mem.eql(u8, arg, "--cache-dir") or std.mem.startsWith(u8, arg, "--cache-dir=")) return true;
    }
    return false;
}

/// A generated Zig unit written under the native cache, deleted after zig exits.
const StagedUnit = struct {
    dir: []u8,
    path: []u8,
    /// Exclusive lock on `<dir>/.lock`, held for the build's lifetime. The OS
    /// releases it if the process dies, which is how a later run tells an
    /// abandoned unit from one an active build is still using.
    lock: ?std.Io.File = null,

    fn cleanup(self: @This(), allocator: std.mem.Allocator) void {
        // Close the lock before deleting: Windows refuses to remove an open file.
        if (self.lock) |file| file.close(io.sys.io());
        io.sys.deleteTreeAbsolute(self.dir) catch {};
        allocator.free(self.path);
        allocator.free(self.dir);
    }
};

/// Age after which a unit without a usable lock file is considered abandoned.
/// Only leftovers from a crash between `makePath` and locking, or filesystems
/// without file locks, reach this path; a live build is seconds to minutes old.
const STALE_UNIT_NS: i128 = 24 * std.time.ns_per_hour;

/// Remove staged units that no build is using.
///
/// A live build holds an exclusive lock on `<unit>/.lock`, so a successful
/// non-blocking lock proves the owner is gone. Units without a lock file fall
/// back to age, because another process may be between `makePath` and creating
/// its lock file. Any error (permissions, races with cleanup) skips the entry:
/// leaving one directory behind is always better than deleting a live one.
fn sweepAbandonedUnits(abs_cache: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io.sys.io(), abs_cache, .{ .iterate = true }) catch return;
    defer dir.close(io.sys.io());

    var it = dir.iterate();
    while (it.next(io.sys.io()) catch return) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "unit-")) continue;

        var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
        const lock_sub = std.fmt.bufPrint(&sub_buf, "{s}/.lock", .{entry.name}) catch continue;

        const abandoned = blk: {
            const lock = dir.openFile(io.sys.io(), lock_sub, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => break :blk unitOlderThan(dir, entry.name),
                else => break :blk false,
            };
            defer lock.close(io.sys.io());

            const acquired = lock.tryLock(io.sys.io(), .exclusive) catch |err| switch (err) {
                // No lock support on this filesystem: fall back to age.
                error.FileLocksUnsupported => break :blk unitOlderThan(dir, entry.name),
                else => break :blk false,
            };
            if (!acquired) break :blk false; // an active build holds it
            lock.unlock(io.sys.io());
            break :blk true;
        };
        if (abandoned) dir.deleteTree(io.sys.io(), entry.name) catch {};
    }
}

fn unitOlderThan(dir: std.Io.Dir, name: []const u8) bool {
    const stat = dir.statFile(io.sys.io(), name, .{}) catch return false;
    const mtime: i128 = @as(i128, stat.mtime.nanoseconds);
    if (mtime == 0) return false;
    return io.sys.nanoTimestamp() - mtime > STALE_UNIT_NS;
}

/// Write `source` to a unique directory under the native cache.
///
/// The unit must not live in the working directory: a read-only cwd cannot
/// host it, and a crash used to leave `.llts_native_*.zig` behind. The runtime
/// is a separate Zig module (`-Mrt`), so the unit's directory no longer has to
/// contain the runtime.
fn stageNativeUnit(allocator: std.mem.Allocator, source: []const u8) !StagedUnit {
    const cache = try resolveNativeCacheDir(allocator) orelse {
        std.debug.print("error: no directory for native build files (set TMPDIR or LLTS_NATIVE_CACHE_DIR)\n", .{});
        diag.markEmitted();
        return error.NativeBuildFailed;
    };
    defer allocator.free(cache);

    const abs_cache = io.sys.realPathAlloc(allocator, cache) catch |err| {
        std.debug.print("error: cannot resolve native build directory '{s}': {s}\n", .{ cache, @errorName(err) });
        diag.markEmitted();
        return error.NativeBuildFailed;
    };
    defer allocator.free(abs_cache);

    // Reclaim units left behind by interrupted runs before adding another.
    sweepAbandonedUnits(abs_cache);

    const dir = try std.fmt.allocPrint(allocator, "{s}/unit-{x}", .{ abs_cache, io.sys.randomInt(u64) });
    errdefer allocator.free(dir);
    io.sys.makePath(dir) catch |err| {
        std.debug.print("error: cannot create native build directory '{s}': {s}\n", .{ dir, @errorName(err) });
        diag.markEmitted();
        return error.NativeBuildFailed;
    };

    const path = try std.fmt.allocPrint(allocator, "{s}/unit.zig", .{dir});
    errdefer allocator.free(path);
    const file = io.sys.createFileAbsolute(path) catch |err| {
        io.sys.deleteTreeAbsolute(dir) catch {};
        std.debug.print("error: cannot write native build file '{s}': {s}\n", .{ path, @errorName(err) });
        diag.markEmitted();
        return error.NativeBuildFailed;
    };
    file.writeStreamingAll(io.sys.io(), source) catch |err| {
        file.close(io.sys.io());
        io.sys.deleteTreeAbsolute(dir) catch {};
        std.debug.print("error: cannot write native build file '{s}': {s}\n", .{ path, @errorName(err) });
        diag.markEmitted();
        return error.NativeBuildFailed;
    };
    file.close(io.sys.io());

    // Publish liveness last: a sweep that sees no lock file uses the age
    // fallback, so it cannot delete this unit while it is being set up.
    var lock_file: ?std.Io.File = null;
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/.lock", .{dir});
    defer allocator.free(lock_path);
    if (std.Io.Dir.createFileAbsolute(io.sys.io(), lock_path, .{ .read = true })) |lock| {
        if (lock.tryLock(io.sys.io(), .exclusive)) |held| {
            if (held) {
                lock_file = lock;
            } else {
                lock.close(io.sys.io());
                // No lock of our own: drop the marker so a sweep falls back to
                // the age check instead of deleting this live unit.
                std.Io.Dir.deleteFileAbsolute(io.sys.io(), lock_path) catch {};
            }
        } else |_| {
            lock.close(io.sys.io());
            // A transient lock error must not leave an unheld `.lock` behind:
            // a sweep that can lock it would treat the unit as abandoned.
            std.Io.Dir.deleteFileAbsolute(io.sys.io(), lock_path) catch {};
        }
    } else |_| {}

    return .{ .dir = dir, .path = path, .lock = lock_file };
}

/// Absolute path of the runtime root file. Zig's `-Mrt` needs a path that does
/// not depend on the directory the generated unit happens to occupy.
fn resolveRuntimeFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (io.sys.realPathAlloc(allocator, path)) |abs| {
        return abs;
    } else |_| {}
    // Default relative path when the compiler is invoked outside the checkout.
    if (resources.resolveRuntimePath(allocator)) |abs| {
        return abs;
    } else |_| {}
    std.debug.print("error: runtime path '{s}' not found (pass --runtime-path or set LLTS_HOME)\n", .{path});
    diag.markEmitted();
    return error.NativeBuildFailed;
}

/// `-target`, `-O`, and `-lc` apply to the next `-M` only. Zig resets them
/// after each module, so both the generated root and the runtime need a copy.
fn appendModuleSettings(
    allocator: std.mem.Allocator,
    args: *std.ArrayList([]const u8),
    options: EmitZigOptions,
) !void {
    if (options.target) |target| {
        try args.append(allocator, "-target");
        try args.append(allocator, target);
    }
    if (options.zig_optimize) |mode| {
        try args.append(allocator, "-O");
        try args.append(allocator, mode);
    }
    if (options.native_cpu and options.target == null) {
        try args.append(allocator, "-mcpu");
        try args.append(allocator, "native");
    }
    try args.append(allocator, "-lc");
}

/// Root module `root` imports module `rt`. The first `-M` is the main module.
/// `zig_args` stay on the root module, matching the single-file invocation.
fn appendZigModules(
    allocator: std.mem.Allocator,
    args: *std.ArrayList([]const u8),
    options: EmitZigOptions,
    root_flag: []const u8,
    rt_flag: []const u8,
) !void {
    try appendModuleSettings(allocator, args, options);
    for (options.zig_args) |extra| try args.append(allocator, extra);
    try args.append(allocator, "--dep");
    try args.append(allocator, "rt");
    try args.append(allocator, root_flag);
    try appendModuleSettings(allocator, args, options);
    try args.append(allocator, rt_flag);
}

/// Compile an LLTS source file to a native binary by emitting runtime Zig and
/// invoking `zig build-exe`.
///
/// The full front half (scan → parse → strict typecheck → emit) runs here, so
/// soundness is enforced at the native entry point before LLVM is invoked.
///
/// The emitted unit is staged under the native cache and deleted after the
/// build. The runtime is a named Zig module (`@import("rt")`, `-Mrt`), so it
/// can live outside the generated file's directory.
///
/// Every `emit_mode` maps one-to-one onto a `zig build-exe` `-femit-*`
/// artifact flag (bin, asm, llvm-ir, llvm-bc, h, docs, implib). `zig_source`
/// never reaches here (`build --emit-zig` handles source output without
/// invoking zig).
pub fn compileNativeBinary(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    out_binary_path: []const u8,
    options: EmitZigOptions,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try emitZigCode(allocator, path, source, &out.writer, options);

    switch (options.emit_mode) {
        .bin, .asm_code, .llvm_ir, .llvm_bc, .c_header, .docs, .implib => {},
        .zig_source => {
            std.debug.print("error: native compilation cannot output Zig source; use `llts emit-zig`\n", .{});
            diag.markEmitted();
            return error.UnsupportedEmitMode;
        },
    }

    var staged = try stageNativeUnit(allocator, out.writer.buffer[0..out.writer.end]);
    defer staged.cleanup(allocator);
    const runtime_path = try resolveRuntimeFile(allocator, options.runtime_path);
    defer allocator.free(runtime_path);

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);

    var out_flag_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    var root_flag_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    var rt_flag_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const root_flag = try std.fmt.bufPrint(&root_flag_buf, "-Mroot={s}", .{staged.path});
    const rt_flag = try std.fmt.bufPrint(&rt_flag_buf, "-Mrt={s}", .{runtime_path});

    try args.append(allocator, options.zig_bin);
    try args.append(allocator, "build-exe");
    // Per-unit Zig cache: a shared --cache-dir races under concurrent `llts run`.
    const unit_zig_cache = if (zigArgsSetCacheDir(options.zig_args)) null else try std.fmt.allocPrint(allocator, "{s}/zcache", .{staged.dir});
    defer if (unit_zig_cache) |dir| allocator.free(dir);
    if (unit_zig_cache) |dir| {
        try args.append(allocator, "--cache-dir");
        try args.append(allocator, dir);
    }
    // One artifact per invocation. `-fllvm` is required where the default
    // self-hosted x86 backend has no printer (asm) and for the artifacts
    // that zig documents as requiring LLVM extensions (llvm-ir, llvm-bc).
    const Spec = struct { kind: []const u8, no_bin: bool, llvm: bool };
    const spec: Spec = switch (options.emit_mode) {
        .bin => .{ .kind = "emit-bin", .no_bin = false, .llvm = false },
        .asm_code => .{ .kind = "emit-asm", .no_bin = true, .llvm = true },
        .llvm_ir => .{ .kind = "emit-llvm-ir", .no_bin = true, .llvm = true },
        .llvm_bc => .{ .kind = "emit-llvm-bc", .no_bin = true, .llvm = true },
        .c_header => .{ .kind = "emit-h", .no_bin = true, .llvm = false },
        .docs => .{ .kind = "emit-docs", .no_bin = true, .llvm = false },
        .implib => .{ .kind = "emit-implib", .no_bin = true, .llvm = false },
        .zig_source => unreachable,
    };
    if (spec.no_bin) try args.append(allocator, "-fno-emit-bin");
    if (spec.llvm) try args.append(allocator, "-fllvm");
    try args.append(allocator, try std.fmt.bufPrint(&out_flag_buf, "-f{s}={s}", .{ spec.kind, out_binary_path }));
    try appendZigModules(allocator, &args, options, root_flag, rt_flag);

    const zig_ok = blk: {
        progressBeginWaiting(options, "compiling");
        defer progressEnd(options);

        var child = std.process.spawn(io.sys.io(), .{
            .argv = args.items,
            .stdin = .inherit,
            .stdout = .ignore,
            .stderr = .pipe,
        }) catch |err| {
            progressEnd(options);
            std.debug.print("error: failed to run '{s}': {s} (set --zig-bin or LLTS_ZIG_BIN)\n", .{
                options.zig_bin,
                @errorName(err),
            });
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        var zig_stderr_buf: [8192]u8 = undefined;
        var zig_stderr_reader = child.stderr.?.readerStreaming(io.sys.io(), &zig_stderr_buf);
        const zig_stderr = zig_stderr_reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024)) catch {
            _ = child.wait(io.sys.io()) catch {};
            progressEnd(options);
            std.debug.print("error: failed to read zig build output\n", .{});
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        defer allocator.free(zig_stderr);
        const term = child.wait(io.sys.io()) catch |err| {
            progressEnd(options);
            std.debug.print("error: waiting for zig failed: {s}\n", .{@errorName(err)});
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        switch (term) {
            .exited => |code| if (code == 0) break :blk true,
            else => {},
        }
        progressEnd(options);
        try reportNativeBuildFailure(allocator, path, source, out.writer.buffer[0..out.writer.end], staged.path, zig_stderr);
        diag.markEmitted();
        break :blk false;
    };
    if (!zig_ok) return error.NativeBuildFailed;
    progressDone(options);
}

/// Compile to a temp binary via `zig build-exe`, then exec it with piped
/// stdio so the live `… running` line can clear before any program output.
pub fn runNativeBinary(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    script_args: []const []const u8,
    options: EmitZigOptions,
) !u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try emitZigCode(allocator, path, source, &out.writer, options);

    var staged = try stageNativeUnit(allocator, out.writer.buffer[0..out.writer.end]);
    defer staged.cleanup(allocator);
    const runtime_path = try resolveRuntimeFile(allocator, options.runtime_path);
    defer allocator.free(runtime_path);

    const bin_path = try std.fmt.allocPrint(allocator, "{s}/llts-run", .{staged.dir});
    defer allocator.free(bin_path);

    var build_args: std.ArrayList([]const u8) = .empty;
    defer build_args.deinit(allocator);

    var out_flag_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    var root_flag_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    var rt_flag_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const root_flag = try std.fmt.bufPrint(&root_flag_buf, "-Mroot={s}", .{staged.path});
    const rt_flag = try std.fmt.bufPrint(&rt_flag_buf, "-Mrt={s}", .{runtime_path});

    try build_args.append(allocator, options.zig_bin);
    try build_args.append(allocator, "build-exe");
    // Per-unit Zig cache: a shared --cache-dir races under concurrent `llts run`.
    const unit_zig_cache = if (zigArgsSetCacheDir(options.zig_args)) null else try std.fmt.allocPrint(allocator, "{s}/zcache", .{staged.dir});
    defer if (unit_zig_cache) |dir| allocator.free(dir);
    if (unit_zig_cache) |dir| {
        try build_args.append(allocator, "--cache-dir");
        try build_args.append(allocator, dir);
    }
    try build_args.append(allocator, try std.fmt.bufPrint(&out_flag_buf, "-femit-bin={s}", .{bin_path}));
    try appendZigModules(allocator, &build_args, options, root_flag, rt_flag);

    const compile_start = io.sys.nanoTimestamp();
    const built = blk: {
        progressBeginWaiting(options, "compiling");
        defer progressEnd(options);

        var child = std.process.spawn(io.sys.io(), .{
            .argv = build_args.items,
            .stdin = .inherit,
            .stdout = .ignore,
            .stderr = .pipe,
        }) catch |err| {
            progressEnd(options);
            std.debug.print("error: failed to run '{s}': {s} (set --zig-bin or LLTS_ZIG_BIN)\n", .{
                options.zig_bin,
                @errorName(err),
            });
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        var zig_stderr_buf: [8192]u8 = undefined;
        var zig_stderr_reader = child.stderr.?.readerStreaming(io.sys.io(), &zig_stderr_buf);
        const zig_stderr = zig_stderr_reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024)) catch {
            _ = child.wait(io.sys.io()) catch {};
            progressEnd(options);
            std.debug.print("error: failed to read zig build output\n", .{});
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        defer allocator.free(zig_stderr);
        const term = child.wait(io.sys.io()) catch |err| {
            progressEnd(options);
            std.debug.print("error: waiting for zig failed: {s}\n", .{@errorName(err)});
            diag.markEmitted();
            return error.NativeBuildFailed;
        };
        switch (term) {
            .exited => |c| if (c == 0) break :blk true,
            else => {},
        }
        progressEnd(options);
        try reportNativeBuildFailure(allocator, path, source, out.writer.buffer[0..out.writer.end], staged.path, zig_stderr);
        diag.markEmitted();
        break :blk false;
    };
    if (!built) return error.NativeBuildFailed;
    if (options.compile_ns) |p| p.* = @intCast(io.sys.nanoTimestamp() - compile_start);

    const run_start = io.sys.nanoTimestamp();
    progressBeginWaiting(options, "running");
    const code: u8 = blk: {
        defer progressEnd(options);

        var run_argv: std.ArrayList([]const u8) = .empty;
        defer run_argv.deinit(allocator);
        try run_argv.append(allocator, bin_path);
        for (script_args) |arg| try run_argv.append(allocator, arg);

        // Always pipe both streams so INFO/print cannot glue onto `… running`
        // (`zig run` used to let the program inherit the real tty).
        var child = std.process.spawn(io.sys.io(), .{
            .argv = run_argv.items,
            .stdin = .inherit,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| {
            std.debug.print("error: failed to exec '{s}': {s}\n", .{ bin_path, @errorName(err) });
            diag.markEmitted();
            return error.NativeBuildFailed;
        };

        const stdout_thread = std.Thread.spawn(.{}, forwardProgramStream, .{ allocator, options.progress, child.stdout.?, true, options.capture_stdout }) catch null;
        const stderr_thread = std.Thread.spawn(.{}, forwardProgramStream, .{ allocator, options.progress, child.stderr.?, false, null }) catch null;

        // Drain both pipes to EOF *before* reaping. `Child.wait` closes the
        // pipe handles, so joining after it could hand the reader threads a
        // closed fd: a read then fails with EBADF and drops whatever the
        // program had buffered (e.g. only `INFO` surviving from a log line).
        // The child closes its write ends on exit, which is what ends these
        // reads, so draining first also guarantees no output is lost.
        if (stdout_thread) |t| t.join();
        if (stderr_thread) |t| t.join();

        const term = child.wait(io.sys.io()) catch |err| {
            std.debug.print("error: waiting for program failed: {s}\n", .{@errorName(err)});
            diag.markEmitted();
            return error.NativeBuildFailed;
        };

        break :blk switch (term) {
            .exited => |c| c,
            .signal => |sig| sig: {
                io.printStderr("Error: native program terminated by signal {d}\n", .{sig});
                break :sig 1;
            },
            .stopped => |sig| sig: {
                io.printStderr("Error: native program stopped by signal {d}\n", .{sig});
                break :sig 1;
            },
            .unknown => |c| unk: {
                io.printStderr("Error: native program ended with status {d}\n", .{c});
                break :unk 1;
            },
        };
    };
    if (options.run_ns) |p| p.* = @intCast(io.sys.nanoTimestamp() - run_start);
    if (code == 0 and options.compile_ns == null) progressDone(options);
    return code;
}

fn forwardProgramStream(
    allocator: std.mem.Allocator,
    progress: ?*io.Progress,
    file: std.Io.File,
    to_stdout: bool,
    capture: ?*std.ArrayList(u8),
) void {
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io.sys.io(), &.{buf[0..]}) catch break;
        if (n == 0) break;
        if (progress) |p| p.noteProgramOutput();
        if (!to_stdout) {
            io.writeStderr(buf[0..n]);
        } else if (capture) |into| {
            into.appendSlice(allocator, buf[0..n]) catch {};
        } else {
            io.writeStdout(buf[0..n]);
        }
    }
}

const GeneratedSite = struct {
    line: u32,
    column: u32,
    file: []const u8,
};

const ZigDiagnostic = struct {
    line: u32,
    message: []const u8,
};

/// Parse the first `path:line:col: error: …` line that names the staged file.
fn firstZigDiagnostic(stderr: []const u8, tmp_name: []const u8) ?ZigDiagnostic {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, tmp_name) orelse continue;
        const rest = line[at + tmp_name.len ..];
        if (rest.len == 0 or rest[0] != ':') continue;
        var parts = std.mem.splitScalar(u8, rest[1..], ':');
        const line_text = parts.next() orelse continue;
        _ = parts.next() orelse continue; // column
        const line_no = std.fmt.parseInt(u32, line_text, 10) catch continue;
        const msg_at = std.mem.indexOf(u8, line, "error: ") orelse continue;
        return .{ .line = line_no, .message = line[msg_at + "error: ".len ..] };
    }
    return null;
}

/// Find the last `// llts-site <line> <column> <file>` marker at or before
/// `zig_line` in the emitted Zig source.
fn findGeneratedSite(zig_source: []const u8, zig_line: u32) ?GeneratedSite {
    const prefix = "// llts-site ";
    var found: ?GeneratedSite = null;
    var lines = std.mem.splitScalar(u8, zig_source, '\n');
    var n: u32 = 0;
    while (lines.next()) |raw| {
        n += 1;
        if (n > zig_line) break;
        const line = std.mem.trimStart(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const body = line[prefix.len..];
        const first = std.mem.indexOfScalar(u8, body, ' ') orelse continue;
        const second_rel = std.mem.indexOfScalar(u8, body[first + 1 ..], ' ') orelse continue;
        const second = first + 1 + second_rel;
        const line_no = std.fmt.parseInt(u32, body[0..first], 10) catch continue;
        const col_no = std.fmt.parseInt(u32, body[first + 1 .. second], 10) catch continue;
        const file = std.mem.trimEnd(u8, body[second + 1 ..], " \t\r");
        if (file.len == 0) continue;
        found = .{ .line = line_no, .column = col_no, .file = file };
    }
    return found;
}

/// Check whether a Zig diagnostic message originates from an inline assembly block or constraint.
fn looksLikeAsmError(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "asm") != null or
        std.mem.indexOf(u8, message, "assembly") != null or
        std.mem.indexOf(u8, message, "Clobber") != null;
}

/// Fallback printer that sanitizes temporary generated Zig filenames from compiler stderr.
fn printWithoutStagedPath(stderr: []const u8, tmp_name: []const u8) void {
    var rest = stderr;
    while (std.mem.indexOf(u8, rest, tmp_name)) |at| {
        std.debug.print("{s}<generated>", .{rest[0..at]});
        rest = rest[at + tmp_name.len ..];
    }
    std.debug.print("{s}", .{rest});
}

/// Map a native Zig compilation failure back to the original LLTS source location.
/// Finds the nearest `// llts-site` marker in generated Zig code corresponding to the failure line,
/// formats the error with an LLTS source frame, and prevents the staged unit path from leaking.
fn reportNativeBuildFailure(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    zig_source: []const u8,
    tmp_name: []const u8,
    stderr: []const u8,
) !void {
    const diagnostic = firstZigDiagnostic(stderr, tmp_name) orelse {
        printWithoutStagedPath(stderr, tmp_name);
        return;
    };
    const site = findGeneratedSite(zig_source, diagnostic.line) orelse {
        printWithoutStagedPath(stderr, tmp_name);
        return;
    };
    const asm_error = looksLikeAsmError(diagnostic.message);
    const message = if (asm_error)
        try std.fmt.allocPrint(allocator, "inline assembly failed to compile: {s}", .{diagnostic.message})
    else
        try std.fmt.allocPrint(allocator, "native code generation failed: {s}", .{diagnostic.message});
    defer allocator.free(message);

    if (std.mem.eql(u8, site.file, path)) {
        report.reportSourceErrorWithFrame(path, source, site.line, site.column, message, if (asm_error) "@asm" else "<native>");
        return;
    }
    const site_source = io.sys.readFileAlloc(allocator, site.file, 1024 * 1024) catch "";
    defer if (site_source.len > 0) allocator.free(site_source);
    report.reportSourceErrorWithFrame(site.file, site_source, site.line, site.column, message, if (asm_error) "@asm" else "<native>");
}
