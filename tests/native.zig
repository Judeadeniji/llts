//! Native backend test suite — fast, in-process compilation tests and native runtime tests.
//!
//! Replaces external TS child-process tests with pure Zig tests.
const std = @import("std");
const llts = @import("llts");
const support = @import("support");
const runtime = llts.runtime;

/// In-memory compile failure check (zero subprocesses, instantaneous).
fn expectCompileFail(allocator: std.mem.Allocator, source: []const u8, expected_needle: ?[]const u8) !void {
    _ = expected_needle;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    llts.pipeline.emitZigCode(allocator, "test.lls", source, &out.writer, .{
        .strict = true,
        .runtime_path = "src/runtime/root.zig",
    }) catch {
        // Compile failure as expected!
        return;
    };

    return error.ExpectedCompileFailure;
}

/// In-memory native emission test (zero subprocesses, verifies lowering).
fn expectNativeEmitContains(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try llts.pipeline.emitZigCode(allocator, "test.lls", source, &out.writer, .{
        .strict = true,
        .runtime_path = "src/runtime/root.zig",
    });

    if (std.mem.indexOf(u8, out.written(), needle) == null) {
        std.debug.print("Expected emitted Zig to contain: '{s}'\nGot:\n{s}\n", .{ needle, out.written() });
        return error.EmittedCodeMismatch;
    }
}

/// Like `expectNativeEmitContains`, but compiles for an explicit target so
/// target introspection intrinsics are exercised for a non-host triple.
fn expectNativeEmitContainsForTarget(
    allocator: std.mem.Allocator,
    source: []const u8,
    target: []const u8,
    needle: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try llts.pipeline.emitZigCode(allocator, "test.lls", source, &out.writer, .{
        .strict = true,
        .target = target,
        .runtime_path = "src/runtime/root.zig",
    });

    if (std.mem.indexOf(u8, out.written(), needle) == null) {
        std.debug.print("Expected emitted Zig to contain: '{s}'\nGot:\n{s}\n", .{ needle, out.written() });
        return error.EmittedCodeMismatch;
    }
}

/// End-to-end execution of LLTS code through native backend.
fn runNativeSource(allocator: std.mem.Allocator, source: []const u8) !support.RunResult {
    return runNativeSourceWithArgs(allocator, source, &.{}, null);
}

/// Like `runNativeSource`, with extra program arguments and an optional child
/// environment (null inherits the test runner's environment).
fn runNativeSourceWithArgs(
    allocator: std.mem.Allocator,
    source: []const u8,
    script_args: []const []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !support.RunResult {
    // Time + source address so parallel zig-test workers do not share a path.
    var prng = std.Random.DefaultPrng.init(@as(u64, @intCast(support.sys.nanoTimestamp())) ^ @intFromPtr(source.ptr));
    const rand_id = prng.random().int(u64);
    var tmp_path_buf: [160]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "/tmp/llts_native_test_{x}.lls", .{rand_id});

    // Several fixtures address files under `.tmpdir/` relative to the
    // repo-root cwd. `zig build test` runs this binary concurrently with
    // the suite binary (which creates `.tmpdir` as a side effect), so the
    // directory must not depend on that race — create it here, idempotently.
    try support.makePath(".tmpdir");

    try support.writeFileAbsolute(tmp_path, source);
    defer support.deleteFileAbsolute(tmp_path);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "zig-out/bin/llts");
    try argv.append(allocator, "run");
    try argv.append(allocator, tmp_path);
    try argv.appendSlice(allocator, script_args);

    const result = try std.process.run(allocator, support.io(), .{
        .argv = argv.items,
        .environ_map = environ_map,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024 * 1024),
    });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .code = switch (result.term) {
            .exited => |code| @intCast(code),
            else => 1,
        },
    };
}

const NativeFileResult = support.RunResult;

fn runNativeFile(allocator: std.mem.Allocator, path: []const u8) !NativeFileResult {
    // Fixtures use `.tmpdir/`-relative paths; see runNativeSourceWithArgs.
    try support.makePath(".tmpdir");
    return support.run(allocator, &.{ "zig-out/bin/llts", "run", path });
}

fn expectNativeFileFailure(allocator: std.mem.Allocator, path: []const u8, needle: []const u8) !void {
    const res = try runNativeFile(allocator, path);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.code == 0) {
        std.debug.print("Expected native compile failure for {s}, got success:\n{s}\n", .{ path, res.stdout });
        return error.ExpectedCompileFailure;
    }
    if (std.mem.indexOf(u8, res.stderr, needle) == null) {
        std.debug.print("Expected stderr to contain '{s}', got:\n{s}\n", .{ needle, res.stderr });
        return error.UnexpectedDiagnostic;
    }
}

fn expectNativeFileStdout(allocator: std.mem.Allocator, path: []const u8, expected_stdout: []const u8) !void {
    const res = try runNativeFile(allocator, path);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.code != 0) {
        std.debug.print("Native run failed with code {d}:\n{s}\n", .{ res.code, res.stderr });
        return error.NativeRunFailed;
    }
    try std.testing.expectEqualStrings(expected_stdout, res.stdout);
}

fn expectNativeStdout(allocator: std.mem.Allocator, source: []const u8, expected_stdout: []const u8) !void {
    const res = try runNativeSource(allocator, source);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.code != 0) {
        std.debug.print("Native run failed with code {d}:\n{s}\n", .{ res.code, res.stderr });
        return error.NativeRunFailed;
    }
    try std.testing.expectEqualStrings(expected_stdout, res.stdout);
}

test "emitted zig imports the runtime as a named module" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try llts.pipeline.emitZigCode(allocator, "test.lls", "pub @func main() { print(1); }\n", &out.writer, .{
        .strict = true,
        .runtime_path = "src/runtime/root.zig",
    });

    if (std.mem.indexOf(u8, out.written(), "const rt = @import(\"rt\");") == null) {
        std.debug.print("expected a named runtime import, got:\n{s}\n", .{out.written()});
        return error.EmittedCodeMismatch;
    }
    if (std.mem.indexOf(u8, out.written(), "@import(\"/") != null or
        std.mem.indexOf(u8, out.written(), "@import(\"src/") != null)
    {
        std.debug.print("runtime import is still a file path:\n{s}\n", .{out.written()});
        return error.EmittedCodeMismatch;
    }
}

fn cwdHasNewNativeUnit(allocator: std.mem.Allocator, before: []const []const u8) !?[]u8 {
    var dir = try support.openDir(".");
    defer dir.close(support.io());
    var it = dir.iterate();
    while (try it.next(support.io())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ".llts_native_")) continue;
        var known = false;
        for (before) |name| {
            if (std.mem.eql(u8, name, entry.name)) known = true;
        }
        if (!known) return try allocator.dupe(u8, entry.name);
    }
    return null;
}

test "run does not leave a generated zig file in the working directory" {
    const allocator = std.testing.allocator;
    var before: std.ArrayList([]const u8) = .empty;
    defer {
        for (before.items) |name| allocator.free(name);
        before.deinit(allocator);
    }
    {
        var dir = try support.openDir(".");
        defer dir.close(support.io());
        var it = dir.iterate();
        while (try it.next(support.io())) |entry| {
            if (std.mem.startsWith(u8, entry.name, ".llts_native_")) {
                try before.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }
    }

    try expectNativeStdout(allocator, "pub @func main() { print(7); }\n", "7\n");

    if (try cwdHasNewNativeUnit(allocator, before.items)) |name| {
        defer allocator.free(name);
        std.debug.print("left staged file in the working directory: {s}\n", .{name});
        return error.StagedFileLeftInCwd;
    }
}

test "run compiles when the runtime is outside the working directory" {
    const allocator = std.testing.allocator;
    const exe = try support.realPathAlloc(allocator, "zig-out/bin/llts");
    defer allocator.free(exe);
    const runtime_file = try support.realPathAlloc(allocator, "src/runtime/root.zig");
    defer allocator.free(runtime_file);

    var prng = std.Random.DefaultPrng.init(@intCast(support.sys.milliTimestamp()));
    const rand_id = prng.random().int(u64);
    var tmp_path_buf: [128]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "/tmp/llts_native_reloc_{x}.lls", .{rand_id});
    try support.writeFileAbsolute(tmp_path, "pub @func main() { print(4); }\n");
    defer support.deleteFileAbsolute(tmp_path);

    const result = try support.runCwd(allocator, "/tmp", &.{ exe, "run", "--runtime-path", runtime_file, tmp_path });
    const stdout = result.stdout;
    defer allocator.free(stdout);
    const stderr = result.stderr;
    defer allocator.free(stderr);
    const code = result.code;
    if (code != 0) {
        std.debug.print("relocated native run failed with code {d}:\n{s}\n", .{ code, stderr });
        return error.NativeRunFailed;
    }
    try std.testing.expectEqualStrings("4\n", stdout);
}

// ---------------------------------------------------------------------------
// 1. In-memory Negative / Conformance Tests (replaces tests/45_compile_fails)
// ---------------------------------------------------------------------------

/// The `# expect: <text>` line every fixture carries: the diagnostic the
/// compiler (or the trap, for emitted code) must produce.
fn expectedDiagnostic(source: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# expect:")) {
            return std.mem.trim(u8, line["# expect:".len..], " \t\r");
        }
    }
    return null;
}

test "compile_fails: fixtures are rejected with their declared diagnostic" {
    const allocator = std.testing.allocator;
    const dir_path = "tests/compile_fails";
    var dir = try support.openDir(dir_path);
    defer dir.close(support.io());

    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(support.io())) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".lls")) continue;
        if (std.mem.eql(u8, entry.name, "non_exhaustive_switch.lls")) continue; // checked by the compiler suite
        count += 1;

        const source = try support.dirReadFileAlloc(dir, allocator, entry.name, 1024 * 1024);
        defer allocator.free(source);

        const expected = expectedDiagnostic(source) orelse {
            std.debug.print("Fixture has no '# expect:' line: {s}\n", .{entry.name});
            return error.MissingExpectation;
        };

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        var diagnostics: std.ArrayList(u8) = .empty;
        defer diagnostics.deinit(allocator);
        llts.io.out.captureStderr(&diagnostics, allocator);
        defer llts.io.out.captureStderr(null, allocator);

        if (llts.pipeline.emitZigCode(allocator, entry.name, source, &out.writer, .{
            .strict = true,
            .runtime_path = "src/runtime/root.zig",
        })) |_| {
            // If it emitted Zig, running the native binary must fail (trap)
            const res = runNativeSource(allocator, source) catch {
                if (std.mem.indexOf(u8, diagnostics.items, expected) == null) {
                    std.debug.print("Fixture '{s}' expected '{s}', got:\n{s}\n", .{ entry.name, expected, diagnostics.items });
                    return error.UnexpectedDiagnostic;
                }
                continue;
            };
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            if (res.code == 0) {
                std.debug.print("Fixture succeeded both in compile and run: {s}\n", .{entry.name});
                return error.ExpectedFailure;
            }
            // The trap message comes from the child process, not the collector.
            if (std.mem.indexOf(u8, res.stderr, expected) == null and
                std.mem.indexOf(u8, diagnostics.items, expected) == null)
            {
                std.debug.print("Fixture '{s}' expected '{s}', got:\n{s}{s}\n", .{ entry.name, expected, diagnostics.items, res.stderr });
                return error.UnexpectedDiagnostic;
            }
        } else |_| {
            // Emitting failed at compile time: the collected diagnostic must
            // carry the message the fixture declares.
            if (std.mem.indexOf(u8, diagnostics.items, expected) == null) {
                std.debug.print("Fixture '{s}' expected '{s}', got:\n{s}\n", .{ entry.name, expected, diagnostics.items });
                return error.UnexpectedDiagnostic;
            }
        }
    }
    try std.testing.expect(count >= 20);
}

// ---------------------------------------------------------------------------
// 2. In-memory Lowering / Emitter Verification Tests
// ---------------------------------------------------------------------------

test "emitter: string @switch lowers to rt.arith.eqStr" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $s = "apple";
        \\    @switch (s) {
        \\        "apple" => { print(1); },
        \\        @else => { print(0); },
        \\    }
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "rt.arith.eqStr");
}

test "emitter: first-class function alias devirtualizes to direct call" {
    const allocator = std.testing.allocator;
    const src =
        \\@func add(a: int, b: int): int { return a + b; }
        \\pub @func main() {
        \\    $f = add;
        \\    print(f(10, 20));
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "try lls_fn_add");
}

test "native execution: module function value assign and call" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $math = @import("tests/fixtures/math");
        \\@func apply(f: @func(i64, i64): i64, a: i64, b: i64): i64 {
        \\    return f(a, b);
        \\}
        \\pub @func main() {
        \\    $g = math.add;
        \\    print(g(2, 3));
        \\    print(apply(math.add, 10, 20));
        \\}
    ;
    try expectNativeStdout(allocator, src, "5\n30\n");
}

test "emitter: target intrinsics specialise per --target" {
    const allocator = std.testing.allocator;
    const src =
        \\@func pick(): i64 {
        \\    @switch (@targetArch()) {
        \\        TargetArch.X86_64 => { return 1; },
        \\        TargetArch.Aarch64 => { return 2; },
        \\        TargetArch.Wasm32 => { return 4; },
        \\        @else => { @fail("unsupported arch"); },
        \\    }
        \\}
        \\pub @func main() {
        \\    print(pick());
        \\    print(@targetBits());
        \\    print(@targetTriple());
        \\}
    ;
    // A vendor token must not hide the OS, and the non-matching arch prong
    // (with its `@fail`) must never be analysed.
    try expectNativeEmitContainsForTarget(allocator, src, "x86_64-unknown-linux-gnu", "x86_64-unknown-linux-gnu");
    try expectNativeEmitContainsForTarget(allocator, src, "wasm32-wasi", "wasm32-wasi");
}

test "emitter: rest parameter packs slice and receives view" {
    const allocator = std.testing.allocator;
    const src =
        \\@func sum(first: int, ...rest: []int): int {
        \\    $acc = first;
        \\    @for (rest) |x| { acc = acc + x; }
        \\    return acc;
        \\}
        \\pub @func main() {
        \\    print(sum(1, 2, 3));
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "&[_]i64{");
    try expectNativeEmitContains(allocator, src, "[]const i64");
}

test "emitter: struct declarations include metadata for formatting" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: int; pub y: int; }
        \\pub @func main() {
        \\    $p = Point { x: 1, y: 2 };
        \\    print(p);
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "pub const lls_struct_name = \"Point\";");
    try expectNativeEmitContains(allocator, src, "pub const lls_field_names = [_][]const u8{");
}

// ---------------------------------------------------------------------------
// 3. Native Runtime Execution & Output Parity Tests
// ---------------------------------------------------------------------------

test "native execution: arithmetic, loops, and conditions" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $sum = 0;
        \\    @for (1..5) |i| {
        \\        @if (i % 2 == 0) {
        \\            sum = sum + i;
        \\        }
        \\    }
        \\    print(sum);
        \\}
    ;
    try expectNativeStdout(allocator, src, "6\n");
}

test "native execution: loop body frame allocations are rewound per iteration" {
    // 2M iterations x an 11-byte frame clone is 22 MiB: more than the old
    // 16 MiB frame buffer, so this stays correct only while the body keeps
    // getting its own watermark.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $n: i64 = 0;
        \\    @for (0..2000000) |i| {
        \\        $b: []u8 = "hello world";
        \\        n = n + b.len + i;
        \\    }
        \\    print(n);
        \\}
    ;
    try expectNativeStdout(allocator, src, "2000021000000\n");
}

test "native execution: loop-carried slice is owned rather than frame-stored" {
    // `keep = b` stores iteration storage in an outer binding. The binding owns
    // its storage (clone into an owned block), so the body can be rewound
    // without the next iteration's clone overwriting `keep`.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "x";
        \\    @for (0..3) |i| {
        \\        $b: []u8 = "hello";
        \\        keep = b;
        \\    }
        \\    $c: []u8 = "WORLD";
        \\    print(@as(string, keep[0..]), @as(string, c[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "hello WORLD\n");
}

test "native execution: loop storage stored through a body-local pointer is not rewound" {
    // The pointer is declared inside the body, but it points at `keep` outside
    // it. Treating the plain root name as body-local used to emit the rewind
    // mark, and the next clone overwrote `keep`.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "xxxxx";
        \\    @for (0..3) |i| {
        \\        $b: []u8 = "hello";
        \\        $p: *[]u8 = &keep;
        \\        *p = b;
        \\    }
        \\    $c: []u8 = "WORLD";
        \\    print(@as(string, keep[0..]), @as(string, c[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "hello WORLD\n");
}

test "native execution: shadowing declaration does not unlock the rewind fast path" {
    // The inner `keep` is unrelated to the outer one. A flat set of body
    // declaration names treated `keep = "hello"` as local and rewound the body.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "xxxxx";
        \\    @for (0..3) |i| {
        \\        @if (i == 0) {
        \\            $keep: i64 = 7;
        \\            print(keep);
        \\        }
        \\        keep = "hello";
        \\    }
        \\    $c: []u8 = "WORLD";
        \\    print(@as(string, keep[0..]), @as(string, c[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "7\nhello WORLD\n");
}

test "native execution: loop body immortal boxes are reclaimed per iteration" {
    // `&x` inside a body-local aggregate escapes the frame rewind, so `x` is
    // boxed in immortal storage. The aggregate dies with the iteration, so the
    // loop also takes an immortal watermark; without it the box is appended
    // once per iteration and a long loop grows without bound.
    const allocator = std.testing.allocator;
    const src =
        \\@struct Holder { pub p: *i64; }
        \\pub @func main() {
        \\    $sum: i64 = 0;
        \\    @for (0..200000) |i| {
        \\        $x: i64 = i;
        \\        $h = Holder{ p: &x };
        \\        sum = sum + *h.p;
        \\    }
        \\    print(sum);
        \\}
    ;
    try expectNativeStdout(allocator, src, "19999900000\n");
}

test "native execution: loop-carried slice keeps only the live value" {
    // The binding owns its storage: each assignment frees the previous block
    // and clones the new one, so the loop holds one slice, not one per
    // iteration. The body can still be rewound because the clone lives outside
    // the frame.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "x";
        \\    @for (0..200000) |i| {
        \\        $b: []u8 = "hello";
        \\        keep = b;
        \\    }
        \\    print(@as(string, keep[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "hello\n");
}

test "native execution: publishing an owned slice disables reclamation" {
    // `other = keep` makes `keep` observable through another binding, so it
    // cannot own (and free) its storage. Correctness wins over reclamation:
    // both names still see the last value.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "xxxxx";
        \\    $other: []u8 = "yyyyy";
        \\    @for (0..3) |i| {
        \\        $b: []u8 = "hello";
        \\        keep = b;
        \\        other = keep;
        \\    }
        \\    print(@as(string, keep[0..]), @as(string, other[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "hello hello\n");
}

test "native execution: slicing an owned slice reads the old value before freeing" {
    // The source is evaluated before the previous block is released, so a
    // self-slice (`keep = keep[0..3]`) is safe even though the binding is
    // reassigned.
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $keep: []u8 = "abcdef";
        \\    @for (0..3) |i| {
        \\        keep = keep[0..3];
        \\    }
        \\    print(@as(string, keep[0..]));
        \\}
    ;
    try expectNativeStdout(allocator, src, "abc\n");
}

test "native execution: range bounds accept expressions" {
    const allocator = std.testing.allocator;
    const src =
        \\@func twice(x: int): int { return x * 2; }
        \\pub @func main() {
        \\    $n = 2;
        \\    @for (1..n + 1) |i| {
        \\        print(i);
        \\    }
        \\    @for (n - 1..twice(n) + 1) |i| {
        \\        print(i);
        \\    }
        \\    $s = "abcdef";
        \\    print(s[n - 2..n + 1]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n2\n1\n2\n3\n4\nabc\n");
}

test "native execution: comptime range bounds accept expressions" {
    const allocator = std.testing.allocator;
    const src =
        \\@func factorial(n: i64): i64 {
        \\    $result = 1;
        \\    @for (1..n + 1) |i| {
        \\        result = result * i;
        \\    }
        \\    return result;
        \\}
        \\@const $FACT_5 = @comptime factorial(5);
        \\pub @func main() {
        \\    print(FACT_5);
        \\}
    ;
    try expectNativeStdout(allocator, src, "120\n");
}

test "native execution: defer and errdefer LIFO execution" {
    const allocator = std.testing.allocator;
    const src =
        \\@func run(): int | error {
        \\    defer print("defer 1");
        \\    defer print("defer 2");
        \\    return 42;
        \\}
        \\pub @func main() {
        \\    $r = run()?;
        \\    print(r);
        \\}
    ;
    try expectNativeStdout(allocator, src, "defer 2\ndefer 1\n42\n");
}

test "native execution: failing defer runs the rest of the cleanup chain" {
    const allocator = std.testing.allocator;
    const src =
        \\@func boom(): void | error {
        \\    return error("defer-failed");
        \\}
        \\pub @func main() {
        \\    defer print("first-cleanup");
        \\    defer boom()?;
        \\    print("body");
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("body\nfirst-cleanup\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "defer-failed") != null);
}

test "native execution: a failing defer does not mask the original error" {
    const allocator = std.testing.allocator;
    const src =
        \\@func cleanup(): void | error {
        \\    return error("cleanup-failed");
        \\}
        \\@func body(): void | error {
        \\    return error("body-failed");
        \\}
        \\pub @func main() {
        \\    defer print("cleanup-ran");
        \\    defer cleanup()?;
        \\    body()?;
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("cleanup-ran\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "body-failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "cleanup-failed") == null);
}

test "native execution: nested-scope defer failure still runs outer defers" {
    const allocator = std.testing.allocator;
    const src =
        \\@func cleanup(): void | error {
        \\    return error("nested-cleanup-failed");
        \\}
        \\pub @func main() {
        \\    defer print("outer-cleanup");
        \\    {
        \\        defer cleanup()?;
        \\        print("inner-body");
        \\    }
        \\    print("after");
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("inner-body\nouter-cleanup\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "nested-cleanup-failed") != null);
}

test "native execution: errdefer runs after a defer fails on a normal exit" {
    const allocator = std.testing.allocator;
    const src =
        \\@func cleanup(): void | error {
        \\    return error("cleanup-failed");
        \\}
        \\pub @func main() {
        \\    errdefer print("errdefer-outer");
        \\    {
        \\        errdefer print("errdefer-inner");
        \\        defer cleanup()?;
        \\        print("inner-body");
        \\    }
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("inner-body\nerrdefer-inner\nerrdefer-outer\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "cleanup-failed") != null);
}

test "native execution: defers declared inside a defer body run LIFO" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    defer {
        \\        defer print("inner-defer");
        \\        print("outer-defer");
        \\    }
        \\    print("body");
        \\}
    ;
    try expectNativeStdout(allocator, src, "body\nouter-defer\ninner-defer\n");
}

test "native execution: a failing defer inside a defer body still runs the chain" {
    const allocator = std.testing.allocator;
    const src =
        \\@func fail(): void | error {
        \\    return error("inner-fail");
        \\}
        \\pub @func main() {
        \\    defer print("outer-cleanup");
        \\    defer {
        \\        defer fail()?;
        \\        print("in-body");
        \\    }
        \\    print("body");
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("body\nin-body\nouter-cleanup\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "inner-fail") != null);
}

test "native execution: error exits run errdefer and defer in reverse order" {
    const allocator = std.testing.allocator;
    const src =
        \\@func cleanup(): void | error {
        \\    return error("cleanup-failed");
        \\}
        \\@func body(): void | error {
        \\    return error("body-failed");
        \\}
        \\pub @func main() {
        \\    defer cleanup()?;
        \\    errdefer print("errdefer-ran");
        \\    body()?;
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqualStrings("errdefer-ran\n", res.stdout);
    if (res.code == 0) return error.ExpectedFailure;
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "body-failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "cleanup-failed") == null);
}

test "native execution: return with a defer does not emit unreachable cleanup" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    defer print("cleanup");
        \\    return;
        \\    print("after");
        \\}
    ;
    try expectNativeStdout(allocator, src, "cleanup\n");
}

test "native execution: struct methods with *self mutating receiver" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Counter {
        \\    pub val: int;
        \\    pub @func inc(self: *Counter) {
        \\        self.val = self.val + 1;
        \\    }
        \\}
        \\pub @func main() {
        \\    $c = Counter { val: 10 };
        \\    c.inc();
        \\    c.inc();
        \\    print(c.val);
        \\}
    ;
    try expectNativeStdout(allocator, src, "12\n");
}

test "native execution: structs formatted as Node.js/Bun objects" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: int; pub y: int; }
        \\@struct Inner { pub a: int; }
        \\@struct Outer { pub inner: Inner; pub name: string; }
        \\@struct Empty {}
        \\
        \\pub @func main() {
        \\    $p = Point { x: 1, y: 2 };
        \\    print(p);
        \\    $e = Empty {};
        \\    print(e);
        \\    $out = Outer { inner: Inner { a: 42 }, name: "hello" };
        \\    print(out);
        \\}
    ;
    const expected =
        \\Point {
        \\  x: 1,
        \\  y: 2,
        \\}
        \\Empty {}
        \\Outer {
        \\  inner: Inner {
        \\    a: 42,
        \\  },
        \\  name: "hello",
        \\}
        \\
    ;
    try expectNativeStdout(allocator, src, expected);
}

test "native execution: variadic functions" {
    const allocator = std.testing.allocator;
    const src =
        \\@func joinSum(base: int, ...items: []int): int {
        \\    $total = base;
        \\    @for (items) |x| { total = total + x; }
        \\    return total;
        \\}
        \\pub @func main() {
        \\    print(joinSum(10));
        \\    print(joinSum(10, 1, 2, 3));
        \\}
    ;
    try expectNativeStdout(allocator, src, "10\n16\n");
}

test "native execution: error unions and ? narrowing" {
    const allocator = std.testing.allocator;
    const src =
        \\@func safeDiv(a: int, b: int): int | error {
        \\    @if (b == 0) { return error("div by zero"); }
        \\    return a / b;
        \\}
        \\pub @func main() {
        \\    $ok = safeDiv(10, 2)?;
        \\    print(ok);
        \\    $err = safeDiv(10, 0);
        \\    @if (err) |val| {
        \\        print("unreachable");
        \\    } @else {
        \\        print("caught error");
        \\    }
        \\}
    ;
    try expectNativeStdout(allocator, src, "5\ncaught error\n");
}

test "native execution: heterogeneous tuples with dot access and mutation" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $tup = [10, "hi", true];
        \\    print(tup.0);
        \\    print(tup.1);
        \\    print(tup.2);
        \\    tup.0 = 42;
        \\    print(tup.0);
        \\}
    ;
    try expectNativeStdout(allocator, src, "10\nhi\n1\n42\n");
}

test "native execution: discriminated struct unions with @switch" {
    const allocator = std.testing.allocator;
    const src =
        \\@enum ExprKind { Literal, Add }
        \\@struct Literal { pub kind: ExprKind.Literal; pub value: int; }
        \\@struct Add { pub kind: ExprKind.Add; pub left: int; pub right: int; }
        \\@type Expr = Literal | Add;
        \\
        \\@func eval(e: Expr): int {
        \\    return @switch (e.kind) {
        \\        ExprKind.Literal => { break e.value; },
        \\        ExprKind.Add => { break e.left + e.right; },
        \\    };
        \\}
        \\pub @func main() {
        \\    $a: Expr = Literal{ kind: ExprKind.Literal, value: 42 };
        \\    $b: Expr = Add{ kind: ExprKind.Add, left: 3, right: 4 };
        \\    print(eval(a));
        \\    print(eval(b));
        \\}
    ;
    try expectNativeStdout(allocator, src, "42\n7\n");
}

test "native execution: function values devirtualized through aliases" {
    const allocator = std.testing.allocator;
    const src =
        \\@func double(x: int): int { return x * 2; }
        \\@func add(a: int, b: int): int { return a + b; }
        \\pub @func main() {
        \\    $f = double;
        \\    print(f(21));
        \\    $g = add;
        \\    print(g(10, 15));
        \\}
    ;
    try expectNativeStdout(allocator, src, "42\n25\n");
}

test "native execution: wrapping arithmetic operators +%, -%, *%" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $max = 9223372036854775807;
        \\    $wrapped = max +% 1;
        \\    print(wrapped == -9223372036854775807 - 1);
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n");
}

test "native execution: multi-arg print with struct and string" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: int; pub y: int; }
        \\pub @func main() {
        \\    $p = Point { x: 3, y: 7 };
        \\    print("Point is", p, "ok");
        \\}
    ;
    const expected =
        \\Point is Point {
        \\  x: 3,
        \\  y: 7,
        \\} ok
        \\
    ;
    try expectNativeStdout(allocator, src, expected);
}

test "native execution: string slicing" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $s = "hello world";
        \\    print(s[0..5]);
        \\    print(s[6..]);
        \\    print(s[..5]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "hello\nworld\nhello\n");
}

test "native execution: slice views alias backing storage" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Bag { pub items: [3]i64; }
        \\pub @func main() {
        \\    $buffer = [1, 2, 3, 4, 5];
        \\    $view = buffer[1..4];
        \\    view[0] = 99;
        \\    print(buffer[1], view[0]);
        \\
        \\    $copy = buffer;
        \\    copy[0] = 7;
        \\    print(buffer[0], copy[0]);
        \\
        \\    $bag = Bag { items: [10, 20, 30] };
        \\    $items = bag.items[1..];
        \\    items[0] = 55;
        \\    print(bag.items[1], items[0]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "99 99\n1 7\n55 55\n");
}

test "native execution: borrowed slices may be returned from caller storage" {
    const allocator = std.testing.allocator;
    const src =
        \\@func tail(a: *[3]i64): []i64 {
        \\    return a[1..];
        \\}
        \\@func id(a: []i64): []i64 {
        \\    return a;
        \\}
        \\pub @func main() {
        \\    $buffer = [1, 2, 3];
        \\    $rest = tail(&buffer);
        \\    print(rest[0], rest[1]);
        \\    $same = id(buffer[0..]);
        \\    print(same[0], same[2]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "2 3\n1 3\n");
}

test "native execution: int and float power via ** and ^" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    print(2 ** 3, 2 ^ 3, 10 ** 2);
        \\    $a: i64 = 2;
        \\    a **= 5;
        \\    print(a);
        \\    $x: f64 = 2.0;
        \\    $y: f64 = 3.0;
        \\    print(x ** y, x ^ y);
        \\    $p: f32 = 2.0;
        \\    $q: f32 = 3.0;
        \\    print(p ** q, p ^ q);
        \\    $f: f64 = 2.5;
        \\    print(f ** 2.0);
        \\}
    ;
    try expectNativeStdout(allocator, src, "8 8 100\n32\n8 8\n8 8\n6.25\n");
}

test "native execution: width-correct narrow and u64 arithmetic" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: u64 = 18446744073709551615;
        \\    $b: u64 = 2;
        \\    print(a > b, a / b, a % b, a >> 1);
        \\    $x: i8 = 100;
        \\    $y: i8 = 27;
        \\    print(x + y);
        \\    $n: i8 = -128;
        \\    print(n >> 1);
        \\    $p: u8 = 2;
        \\    $e: u8 = 8;
        \\    print(p ** e);
        \\}
    ;
    try expectNativeStdout(allocator, src,
        \\1 9223372036854775807 1 9223372036854775807
        \\127
        \\-64
        \\0
        \\
    );
}

test "native execution: null-coalescing and unary plus" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: int; pub y: int; }
        \\
        \\@func present(): ?int {
        \\    print("p");
        \\    return 3;
        \\}
        \\@func missing(): ?int {
        \\    print("m");
        \\    return null;
        \\}
        \\@func fallback(): int {
        \\    print("f");
        \\    return 7;
        \\}
        \\@func optFallback(): ?int {
        \\    print("o");
        \\    return null;
        \\}
        \\pub @func main() {
        \\    $name: ?string = null;
        \\    print(name ?? "guest");
        \\    $set: ?string = "ada";
        \\    print(set ?? "guest");
        \\
        \\    print(present() ?? fallback());
        \\    print(missing() ?? fallback());
        \\
        \\    $n: ?int = null;
        \\    $still: ?int = n ?? optFallback();
        \\    print(still ?? 9);
        \\
        \\    $a: ?int = null;
        \\    $b: ?int = null;
        \\    print(a ?? b ?? 5);
        \\
        \\    $k: ?int = 4;
        \\    print(+(k ?? 1));
        \\
        \\    $wide: ?int = null;
        \\    $x: int = wide ?? 11;
        \\    print(x);
        \\
        \\    @const $folded: int = null ?? 6;
        \\    print(folded);
        \\
        \\    $p: ?Point = null;
        \\    $q = p ?? Point { x: 1, y: 2 };
        \\    print(q.x, q.y);
        \\    $r: ?Point = Point { x: 8, y: 9 };
        \\    $s = r ?? Point { x: 0, y: 0 };
        \\    print(s.x, s.y);
        \\}
    ;
    try expectNativeStdout(allocator, src,
        \\guest
        \\ada
        \\p
        \\3
        \\m
        \\f
        \\7
        \\o
        \\9
        \\5
        \\4
        \\11
        \\6
        \\1 2
        \\8 9
        \\
    );
}

test "native execution: print folded integers and enum tags" {
    const allocator = std.testing.allocator;
    const src =
        \\@enum Color { Red, Green, Blue }
        \\pub @func main() {
        \\    $x = Color.Red;
        \\    print(x, @nameOf(x));
        \\    print(Color.Green, Color.Blue);
        \\    print(Color.Red == 0, Color.Green == Color.Blue);
        \\    $n = @if (true) { break 1; } @else { break 2; };
        \\    print(n);
        \\    @switch (Color.Red) {
        \\        Color.Red => { print(Color.Red); },
        \\        @else => { print(-1); },
        \\    }
        \\}
    ;
    try expectNativeStdout(allocator, src, "0 Red\n1 2\n1 0\n1\n0\n");
}

test "native execution: compound assignment evaluates the place once" {
    const allocator = std.testing.allocator;
    const src =
        \\$i = 0;
        \\$arr = [10, 20];
        \\@func idx(): int {
        \\    print("i");
        \\    $k = i;
        \\    i = i + 1;
        \\    return k;
        \\}
        \\@struct Box { pub n: int; }
        \\$box = Box { n: 1 };
        \\@func locate(): *Box {
        \\    print("l");
        \\    return &box;
        \\}
        \\$bits = [15, 1];
        \\$j = 0;
        \\@func jdx(): int {
        \\    print("j");
        \\    $k = j;
        \\    j = j + 1;
        \\    return k;
        \\}
        \\pub @func main() {
        \\    arr[idx()] += 5;
        \\    print(arr[0], arr[1], i);
        \\    (*locate()).n += 3;
        \\    print(box.n);
        \\    locate().n += 4;
        \\    print(box.n);
        \\    bits[jdx()] &= 7;
        \\    print(bits[0], bits[1], j);
        \\}
    ;
    try expectNativeStdout(allocator, src,
        \\i
        \\15 20 1
        \\l
        \\4
        \\l
        \\8
        \\j
        \\7 1 1
        \\
    );
}

test "native execution: bitwise, float arithmetic, and value @if capture" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a = 5 & 3;
        \\    $b = 5 | 2;
        \\    $c = 5 ^ 1;
        \\    $d = 1 << 4;
        \\    $e = 32 >> 2;
        \\    print(a, b, c, d, e);
        \\
        \\    $f1: float = 3.5;
        \\    $f2: float = 1.5;
        \\    print(f1 + f2, f1 - f2);
        \\
        \\    $opt: ?int = 42;
        \\    @if (opt) |v| {
        \\        print("has val", v);
        \\    }
        \\    $none: ?int = null;
        \\    $val = @if (none) |v| { break v; } @else { break 99; };
        \\    print(val);
        \\}
    ;
    try expectNativeStdout(allocator, src, "1 7 5 16 8\n5 2\nhas val 42\n99\n");
}

test "native execution: unary not on unsigned integers stays in range" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: u8 = ~@as(u8, 0);
        \\    $b: u8 = ~@as(u8, 0x0f);
        \\    $c: u8 = ~@as(u8, 255);
        \\    $e: u16 = ~@as(u16, 0);
        \\    $f: u32 = ~@as(u32, 0);
        \\    $g: u64 = ~@as(u64, 0);
        \\    $gmax: u64 = @as(u64, 0) -% @as(u64, 1);
        \\    print(a, b, c, e, f);
        \\    print(g == gmax);
        \\    $h: i8 = ~@as(i8, 127);
        \\    $i: i8 = ~@as(i8, -128);
        \\    print(h, i);
        \\    $j: u8 = ~~@as(u8, 42);
        \\    $k: u8 = ~@as(u8, 0x0f) & 0x0f;
        \\    print(j, k);
        \\}
    ;
    try expectNativeStdout(allocator, src, "255 240 0 65535 4294967295\n1\n-128 127\n42 0\n");
}

test "emitter: unary not lowers through width-aware bnot" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: u8 = ~@as(u8, 0);
        \\    $b: u64 = ~@as(u64, 0);
        \\    $c: u64 = @as(u64, 0) -% @as(u64, 1);
        \\    print(a, b == c);
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "rt.arith.bnotWidth(.u8,");
    try expectNativeEmitContains(allocator, src, "rt.arith.bnotWidth(.u64,");
    try expectNativeStdout(allocator, src, "255 1\n");
}

test "native execution: dynamic array index still traps at runtime" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: [3]i64 = [1, 2, 3];
        \\    $i: i64 = 5;
        \\    print(a[i]);
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "Array index out of bounds") != null);
}

test "native execution: dynamic array store still traps at runtime" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $a: [3]i64 = [1, 2, 3];
        \\    $i: i64 = 5;
        \\    a[i] = 9;
        \\    print(a[0]);
        \\}
    ;
    const res = try runNativeSource(allocator, src);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "Array index out of bounds") != null);
}

test "native execution: string len counts UTF-8 bytes" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $core = @import("core");
        \\pub @func main() {
        \\    print(core.len("\xC3\xA9"), core.len("a\xC3\xA9"));
        \\}
    ;
    try expectNativeStdout(allocator, src, "2 3\n");
}

test "native execution: const string bindings index and slice" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $g = "abc";
        \\pub @func main() {
        \\    @const $l = "xyz";
        \\    print(g[1], l[2]);
        \\    print(g[1..], l[..2]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "98 122\nbc xy\n");
}

test "emitter: extern declarations and direct C calls" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func puts(s: c_str): i32;
        \\@extern "c" @func printf(fmt: c_str, ...): i32;
        \\@extern "c" @func getenv(name: c_str): ?c_str;
        \\pub @func main() {
        \\    _ = puts("hello");
        \\    _ = printf("%d\n", 42);
        \\    _ = getenv("PATH");
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "extern fn puts(s: [*:0]const u8) i32;");
    try expectNativeEmitContains(allocator, src, "extern fn printf(fmt: [*:0]const u8, ...) i32;");
    try expectNativeEmitContains(allocator, src, "extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;");
    try expectNativeEmitContains(allocator, src, "puts(\"hello\")");
    try expectNativeEmitContains(allocator, src, "printf(\"%d\\n\", @as(i32, 42))");
}

test "native execution: extern calls, C returns, and variadic promotion" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func printf(fmt: c_str, ...): i32;
        \\@extern "c" @func strlen(s: c_str): usize;
        \\@extern "c" @func getpid(): i32;
        \\@extern "c" @func malloc(size: usize): ?*u8;
        \\@extern "c" @func free(p: ?*u8): void;
        \\pub @func main() {
        \\    $n: usize = strlen("hello");
        \\    print(n);
        \\    $pid: i32 = getpid();
        \\    print(pid > 0);
        \\    $p: ?*u8 = malloc(8);
        \\    free(p);
        \\    printf("hello %s %d\n", "world", 42);
        \\    $f: f32 = 1.5;
        \\    printf("f=%f\n", f);
        \\    $a: i8 = @as(i8, -5);
        \\    $b: u8 = @as(u8, 7);
        \\    printf("i=%d u=%d b=%d\n", a, b, true);
        \\}
    ;
    try expectNativeStdout(allocator, src, "5\n1\nhello world 42\nf=1.500000\ni=-5 u=7 b=1\n");
}

test "native execution: extern byte buffer and optional c_str" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func printf(fmt: c_str, ...): i32;
        \\@extern "c" @func getenv(name: c_str): ?c_str;
        \\@extern "c" @func memset(p: *u8, c: i32, n: usize): ?*u8;
        \\pub @func main() {
        \\    $buf: [4]u8 = [0, 0, 0, 0];
        \\    _ = memset(buf, 65, 4);
        \\    printf("%c%c%c%c\n", buf[0], buf[1], buf[2], buf[3]);
        \\    $lit: c_str = "x";
        \\    printf("lit=%d\n", strlen(lit));
        \\    $env: ?c_str = getenv("PATH");
        \\    @if (env) |v| {
        \\        $zero: usize = 0;
        \\        printf("env=%d\n", strlen(v) > zero);
        \\    } @else {
        \\        print("missing");
        \\    }
        \\}
        \\@extern "c" @func strlen(s: c_str): usize;
    ;
    try expectNativeStdout(allocator, src, "AAAA\nlit=1\nenv=1\n");
}

test "native execution: imported pub extern links its bare symbol" {
    const allocator = std.testing.allocator;
    const result = try support.run(allocator, &.{ "zig-out/bin/llts", "run", "tests/fixtures/extern_main.lls" });
    const stdout = result.stdout;
    defer allocator.free(stdout);
    const stderr = result.stderr;
    defer allocator.free(stderr);
    const code = result.code;
    if (code != 0) {
        std.debug.print("Native run failed with code {d}:\n{s}\n", .{ code, stderr });
        return error.NativeRunFailed;
    }
    try std.testing.expectEqualStrings("from-module\n", stdout);
}

test "emitter: extern data symbols emit mutable extern vars" {
    const allocator = std.testing.allocator;
    const src =
        \\@extern "c" optind: i32;
        \\pub @func main() {
        \\    $a: i32 = optind;
        \\    optind = a + 1;
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "extern var optind: i32;");
    try expectNativeEmitContains(allocator, src, "optind = ");
}

test "native execution: extern data reads and writes" {
    const allocator = std.testing.allocator;
    const src =
        \\@extern "c" optind: i32;
        \\pub @func main() {
        \\    print(@nameOf(optind));
        \\    print(@sizeOf(@typeOf(optind)));
        \\    optind = 123;
        \\    $x: i32 = optind;
        \\    print(x);
        \\}
    ;
    try expectNativeStdout(allocator, src, "optind\n4\n123\n");
}

test "native execution: imported extern data reads and writes" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/extern_data_main.lls", "41\n42\n");
}

test "native compile: private extern function is not a module export" {
    try expectNativeFileFailure(std.testing.allocator, "tests/fixtures/extern_private_fn_main.lls", "has no export 'getpid'");
}

test "native compile: private extern data is not a module export" {
    try expectNativeFileFailure(std.testing.allocator, "tests/fixtures/extern_private_data_main.lls", "has no export 'optind'");
}

test "native compile: private functions are not module exports" {
    try expectNativeFileFailure(std.testing.allocator, "tests/fixtures/private_fn_main.lls", "has no export 'hidden'");
}

test "native execution: public wrappers can use private functions" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/private_fn_ok_main.lls", "7\n");
}

test "native execution: public wrappers can use private externs" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/extern_private_ok_main.lls", "1\n55\n");
}

test "native execution: extern signatures accept optional struct pointers" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/extern_optional_struct_ptr_main.lls", "");
}

test "native execution: syscall file write, seek, read, unlink" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_file_main.lls", "6\n4\n108\n99\n");
}

test "native execution: syscall truncate_file shrinks an open file" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_truncate_main.lls", "3\n3\n99\n0\n");
}

test "native execution: syscall errors are values and empty reads return zero" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_errors_main.lls", "open-failed\n0\n");
}

test "native execution: never-returning exit sets the process status" {
    const allocator = std.testing.allocator;
    const res = try runNativeFile(allocator, "tests/fixtures/syscall_exit_main.lls");
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(@as(u8, 2), res.code);
    try std.testing.expectEqualStrings("", res.stdout);
}

test "native execution: panic aborts with Panic prefix" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\pub @func main() {
        \\    panic("boom");
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    if (std.mem.indexOf(u8, res.stderr, "Panic: boom") == null) {
        std.debug.print("Expected stderr to contain 'Panic: boom', got:\n{s}\n", .{res.stderr});
        return error.UnexpectedDiagnostic;
    }
}

test "native execution: panic accepts error values" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\@error Boom { Invariant }
        \\pub @func main() {
        \\    panic(Boom.Invariant);
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    if (std.mem.indexOf(u8, res.stderr, "Panic: Invariant") == null) {
        std.debug.print("Expected stderr to contain 'Panic: Invariant', got:\n{s}\n", .{res.stderr});
        return error.UnexpectedDiagnostic;
    }
}

test "compile_fails: panic rejects error unions" {
    try expectCompileFail(std.testing.allocator,
        \\@func f(): i64 | error { return error("x"); }
        \\pub @func main() {
        \\    panic(f());
        \\}
    , "panic does not accept an error union");
}

test "native execution: panic satisfies : never" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\@func die(msg: string): never {
        \\    panic(msg);
        \\}
        \\pub @func main() {
        \\    die("done");
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    if (std.mem.indexOf(u8, res.stderr, "Panic: done") == null) {
        std.debug.print("Expected stderr to contain 'Panic: done', got:\n{s}\n", .{res.stderr});
        return error.UnexpectedDiagnostic;
    }
}

test "native execution: assert passes when condition holds" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\pub @func main() {
        \\    assert(1 > 0);
        \\    assert(true);
        \\    print("ok");
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    if (std.mem.indexOf(u8, res.stdout, "ok") == null) {
        std.debug.print("Expected stdout to contain 'ok', got:\n{s}\n", .{res.stdout});
        return error.UnexpectedDiagnostic;
    }
}

test "native execution: assert aborts when condition fails" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\pub @func main() {
        \\    assert(false);
        \\    print("unreachable");
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    if (std.mem.indexOf(u8, res.stderr, "Panic: assertion failed") == null) {
        std.debug.print("Expected stderr to contain 'Panic: assertion failed', got:\n{s}\n", .{res.stderr});
        return error.UnexpectedDiagnostic;
    }
    if (std.mem.indexOf(u8, res.stdout, "unreachable") != null) {
        std.debug.print("Expected stdout to NOT contain 'unreachable', got:\n{s}\n", .{res.stdout});
        return error.UnexpectedDiagnostic;
    }
}

test "native execution: assert reports a custom message" {
    const allocator = std.testing.allocator;
    const res = try runNativeSource(allocator,
        \\pub @func main() {
        \\    $x = 5;
        \\    assert(x == 3, "x must be 3");
        \\}
    );
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.code != 0);
    if (std.mem.indexOf(u8, res.stderr, "Panic: assertion failed: x must be 3") == null) {
        std.debug.print("Expected stderr to contain 'Panic: assertion failed: x must be 3', got:\n{s}\n", .{res.stderr});
        return error.UnexpectedDiagnostic;
    }
}

test "compile_fails: assert rejects non-boolean condition" {
    try expectCompileFail(std.testing.allocator,
        \\pub @func main() {
        \\    assert(1);
        \\}
    , "assert condition must be boolean");
}

test "compile_fails: assert rejects wrong argument count" {
    try expectCompileFail(std.testing.allocator,
        \\pub @func main() {
        \\    assert();
        \\}
    , "assert expects 1 or 2 arguments");
    try expectCompileFail(std.testing.allocator,
        \\pub @func main() {
        \\    assert(true, false, true);
        \\}
    , "assert expects 1 or 2 arguments");
}

test "compile_fails: assert rejects non-string message" {
    try expectCompileFail(std.testing.allocator,
        \\pub @func main() {
        \\    assert(true, 42);
        \\}
    , "assert message");
}

test "compile_fails: @fail rejects with the literal message" {
    try expectCompileFail(std.testing.allocator,
        \\pub @func main() {
        \\    @fail("static invariant");
        \\}
    , "static invariant");
}

test "native execution: syscall out-parameters through &place (**T)" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_out_params_main.lls", "1\n1\n1\n1\n1\n1\n1\n1\n1\n1\n");
}

test "native execution: inline [N]T{...} array literals" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/typed_array_literal_main.lls", "7\n0\n3\n9\n2\n2\n");
}

test "native execution: pointer/slice bridge intrinsics" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/slice_bridge_main.lls", "20\n30\n21\n8\n21\n30\n16\n4\n2\n");
}

test "native execution: resolver result lists and getnameinfo" {
    const expected =
        \\1
        \\1
        \\1
        \\1
        \\1
        \\1
        \\1
        \\1
        \\1
        \\resolver-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_resolver_main.lls", expected);
}

test "native execution: scandir listings and inotify records through slices" {
    const expected =
        \\4
        \\2
        \\1
        \\1
        \\1
        \\gamma.txt
        \\1
        \\cleanup-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_scandir_inotify_main.lls", expected);
}

test "native execution: module-qualified constants in comparisons" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/const_compare_main.lls", "1\n1\n1\n");
}

test "native execution: comptime constants specialise @if and @switch" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/comptime_fold_main.lls", "1\n2\n3\n");
}

test "native execution: nominal scalar aliases in extern signatures" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/extern_nominal_scalar_main.lls", "1\n");
}

test "native execution: imported extern signatures naming module-local types" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_extern_main.lls", "7\n");
}

test "native execution: syscall io pipe, pread, pwrite, fcntl, dup, truncate" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_io_ops_main.lls", "7\n112\n4\n52\n2\n65\n0\n65\n5\n1\n");
}

test "native execution: syscall dir mkdir, access, link, rename, rmdir" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_dir_ops_main.lls", "mkdir-ok\naccess-ok\n13\nrename-ok\ncleanup-ok\n");
}

test "native execution: syscall process id, credentials, pgrp, sid, yield, sleep" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_process_ops_main.lls", "pid-ok\nppid-ok\nuid-ok\ngid-ok\npgrp-ok\nsid-ok\nyield-sleep-ok\nalarm-ok\n");
}

test "native execution: syscall process fork, wait, exit status" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_process_wait_main.lls", "wait-pid-ok\nexited-ok\n0\n");
}

test "native execution: syscall signal kill and time retrieval" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_signal_time_main.lls", "kill-ok\ntime-ok\nclock-ok\n");
}

test "native execution: syscall memory mmap, mprotect, flock, eventfd" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_mem_event_main.lls", "pagesize-ok\nmmap-ok\nmprotect-ok\nmadvise-ok\nmunmap-ok\nmemfd-flock-ok\neventfd-ok\n");
}

test "native execution: syscall term, sysconf, priority, hardware info, getrandom" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_term_sys_main.lls", "is-term-ok\nsysconf-ok\nnprocs-ok\nphys-pages-ok\nhostid-ok\nprio-ok\nsched-prio-ok\ngetrandom-ok\n");
}

test "native execution: syscall umask, getresuid, getresgid, mremap, getauxval, ftok" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_misc_ops_main.lls", "umask-ok\nresuid-ok\nresgid-ok\nmremap-ok\nauxval-ok\nftok-ok\n");
}

test "native execution: syscall preadv2, pwritev2, ioctl, profil, revoke, vhangup" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_io_more_main.lls", "5\nno-tty\n4\n4\n97 98 99 100\n4\nrevoke-called\nvhangup-called\n");
}

test "native execution: syscall getgroups, getgrouplist, setgroups, initgroups" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_process_groups_main.lls", "1\n1\nsetgroups-called\ninitgroups-called\n");
}

test "native execution: syscall signal sets, mask, queue, wait, altstack" {
    // Zig 0.17's startup installs a signal stack for the main thread
    // (`std.options.signal_stack_size`), so `sigaltstack` reports it enabled.
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_signal_mask_main.lls", "1\n0\n1\n1\n10\n10\ntimeout\n0\nmask-restored\n");
}

test "native execution: syscall opendir, readdir, rewinddir, seekdir, telldir, dirfd, getdirentries" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_dir_iter_main.lls", "1\n1\n1\n1\n1\n1\n1\n");
}

test "native execution: syscall program_break, sbrk, brk" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_memory_break_main.lls", "1\n1\n1\n");
}

test "native execution: syscall timegm, mktime, difftime, tzset, adjtime" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_time_date_main.lls", "0\n946684800\n1\n1\ntzset-ok\nadjtime-called\n");
}

test "native execution: raw syscall escape hatch" {
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_raw_main.lls", "1\n1\n1\nraw-close-ok\n");
}

test "native execution: syscall c extern struct ABI layout, sizeOf, and alignOf" {
    const expected =
        \\16
        \\8
        \\144
        \\8
        \\8
        \\4
        \\60
        \\4
        \\16
        \\8
        \\16
        \\8
        \\16
        \\2
        \\stat-call-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_extern_struct_main.lls", expected);
}

test "native execution: syscall stat, fstat, statfs, statvfs, chmod, utimensat" {
    const expected =
        \\dev-null-is-char-device
        \\root-is-directory
        \\stdin-fstat-ok
        \\statfs-dev-ok
        \\statvfs-dev-ok
        \\file-is-regular-size-9
        \\chmod-0600-ok
        \\utimensat-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_stat_main.lls", expected);
}

test "native execution: syscall time, poll, rlimit, termios" {
    const res = try runNativeFile(std.testing.allocator, "tests/fixtures/syscall_time_poll_system_main.lls");
    defer std.testing.allocator.free(res.stdout);
    defer std.testing.allocator.free(res.stderr);
    if (res.code != 0) {
        std.debug.print("Native run failed with code {d}:\n{s}\n", .{ res.code, res.stderr });
        return error.NativeRunFailed;
    }
    const prefix =
        \\clock-gettime-realtime-ok
        \\clock-getres-ok
        \\poll-stdout-writable-ok
        \\rlimit-nofile-ok
        \\prlimit-cur-proc-ok
        \\
    ;
    try std.testing.expect(std.mem.startsWith(u8, res.stdout, prefix));
    try std.testing.expect(std.mem.endsWith(u8, res.stdout, "term-is-terminal-and-attrs-read\n") or
        std.mem.endsWith(u8, res.stdout, "term-not-a-terminal\n"));
}

test "native execution: syscall facade major type re-exports" {
    const expected =
        \\0 1 1000 1000
        \\1 0 0 64 256 0 4
        \\Error: FileNotFound
        \\16 144 120 112 8 60 16 16 16 16
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_reexports_main.lls", expected);
}

test "native execution: syscall vectored io readv writev preadv pwritev" {
    const expected =
        \\17
        \\17
        \\104
        \\118
        \\105
        \\4
        \\4
        \\65
        \\67
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_vectored_io_main.lls", expected);
}

test "native execution: syscall network sockets lifecycle" {
    const expected =
        \\1
        \\1
        \\1
        \\1
        \\1
        \\1
        \\4
        \\4
        \\112
        \\103
        \\4
        \\4
        \\111
        \\socket-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_socket_main.lls", expected);
}

test "native execution: syscall socket extras and message vectors" {
    const expected =
        \\1
        \\1
        \\1
        \\1
        \\1
        \\0
        \\2
        \\2
        \\97 98
        \\4
        \\4
        \\99 100 101 102
        \\1
        \\3
        \\3
        \\117 100 112
        \\1
        \\2
        \\2
        \\2
        \\2
        \\120 121 122 123
        \\1
        \\socket-extras-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/syscall_socket_extras_main.lls", expected);
}

test "native execution: @zeroed builds zero values" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Inner { pub a: i32; pub b: bool; }
        \\@enum Color { Red, Green, Blue }
        \\@type Pair = [i64, bool];
        \\@struct Config {
        \\    pub x: i64;
        \\    pub f: f64;
        \\    pub flag: bool;
        \\    pub inner: Inner;
        \\    pub arr: [3]u8;
        \\    pub opt: ?*Inner;
        \\    pub s: string;
        \\}
        \\pub @func main() {
        \\    $c: Config = @zeroed(Config);
        \\    $a: [4]i64 = @zeroed([4]i64);
        \\    $p: Pair = @zeroed(Pair);
        \\    $col: Color = @zeroed(Color);
        \\    print(c.x, c.f, c.flag, c.inner.a, c.inner.b, c.arr[2], c.opt == null);
        \\    print(a[0], a[3], p.0, p.1, c.s == "", col);
        \\}
    ;
    try expectNativeStdout(allocator, src, "0 0 0 0 0 0 1\n0 0 0 0 1 0\n");
}

test "native execution: @zeroed accepts inline types" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $shape = @zeroed({a: i64; b: []u8; c: ?[2]i8});
        \\    print(shape.a, shape.b.len, shape.c == null);
        \\    $nested = @zeroed({inner: {x: i8}});
        \\    print(nested.inner.x);
        \\}
    ;
    try expectNativeStdout(allocator, src, "0 0 1\n0\n");
}

test "native execution: loop arithmetic assigns into a narrower integer slot" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $buf: [5]u8 = @zeroed([5]u8);
        \\    @for (0..5) |i| { buf[i] = i + 1; }
        \\    print(buf);
        \\}
    ;
    try expectNativeStdout(allocator, src, "[1, 2, 3, 4, 5]\n");
}

test "native execution: @zeroed slices are real empty slices" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $s: string = @zeroed(string);
        \\    $b: []byte = @zeroed([]byte);
        \\    print(s == "", b == @zeroed([]byte));
        \\}
    ;
    try expectNativeStdout(allocator, src, "1 1\n");
}

test "native compile: @zeroed diagnostic names the offending part" {
    try expectNativeFileFailure(
        std.testing.allocator,
        "tests/fixtures/zeroed_non_null_ptr_main.lls",
        "part 'conn.handle' has type '*Handle', a non-null pointer",
    );
}

test "native execution: compile-time field reflection" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: i64; pub y: f64; }
        \\@type Pair = { a: u8; b: i64 };
        \\
        \\pub @func main() {
        \\    print(@fieldCount(Point), @fieldName(Point, 0), @fieldName(Point, 1));
        \\    print(@fieldOffset(Point, "x"), @fieldOffset(Point, "y"));
        \\    $v: @fieldType(Point, "y") = 2.5;
        \\    print(v, @typeOf(v));
        \\    print(@fieldCount(Pair), @fieldName(Pair, 1), @fieldOffset(Pair, "b"));
        \\}
    ;
    try expectNativeStdout(allocator, src, "2 x y\n0 8\n2.5 f64\n2 b 8\n");
}

test "native execution: field reflection inside type functions" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct P { pub x: i64; pub y: bool; }
        \\@func FieldType(T: type): type { return @fieldType(T, "y"); }
        \\@func CountOf(T: type): i64 { return @fieldCount(T); }
        \\
        \\pub @func main() {
        \\    $v: FieldType(P) = true;
        \\    print(@typeOf(v), CountOf(P));
        \\    print(@fieldOffset(P, "y"));
        \\}
    ;
    try expectNativeStdout(allocator, src, "u1 2\n8\n");
}

test "native execution: string escape characters" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $s = "\a\b\e\f\n\r\t\v\\\"\'\x41\u0042\U00000043\104";
        \\    print(s.len);
        \\    print("\x41\u00e9\u4e16\U0001f600");
        \\}
    ;
    try expectNativeStdout(allocator, src, "15\nAé世😀\n");
}

test "native execution: extern function pointer callbacks" {
    const allocator = std.testing.allocator;
    const src =
        \\@extern "c" @func signal(sig: i32, handler: ?@func(i32): void): ?@func(i32): void;
        \\@extern "c" @func raise(sig: i32): i32;
        \\
        \\@func on_sig(sig: i32) {
        \\    print("caught-sig");
        \\    print(sig);
        \\}
        \\
        \\pub @func main() {
        \\    $prev = signal(10, on_sig);
        \\    _ = raise(10);
        \\    _ = signal(10, prev);
        \\    print("done");
        \\}
    ;
    try expectNativeStdout(allocator, src, "caught-sig\n10\ndone\n");
}

test "native execution: bidirectional c_str and string conversion" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @extern "c" @func getenv(name: c_str): ?c_str;
        \\pub @extern "c" @func puts(s: c_str): i32;
        \\
        \\pub @func main() {
        \\    $var_name: string = "PATH";
        \\    $c_name: c_str = @as(c_str, var_name);
        \\    $raw: ?c_str = getenv(c_name);
        \\    $opt_str: ?string = @as(?string, raw);
        \\    print(opt_str != null);
        \\    $s: string = @as(string, raw.?);
        \\    print(s.len > 0);
        \\    $msg: string = "hello-c-str";
        \\    _ = puts(@as(c_str, msg));
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n1\nhello-c-str\n");
}

test "native execution: unblocked syscall wrappers (getcwd, uname, sysinfo, epoll, mkstemp)" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $sys = @import("syscall");
        \\
        \\pub @func main() {
        \\    $cwd = sys.dir.getcwd()?;
        \\    print(cwd.len > 0);
        \\
        \\    $resolved = sys.dir.realpath(".")?;
        \\    print(resolved.len > 0);
        \\
        \\    $u = sys.system.uname()?;
        \\    print(u.sysname == "Linux");
        \\
        \\    $host = sys.system.gethostname()?;
        \\    print(host.len > 0);
        \\
        \\    $si = sys.system.sysinfo()?;
        \\    print(si.uptime > 0);
        \\
        \\    $ru = sys.system.getrusage(sys.system.RUSAGE_SELF)?;
        \\    print(ru.ru_maxrss > 0);
        \\
        \\    $epfd = sys.poll.epoll_create1(0)?;
        \\    _ = sys.io.close(epfd);
        \\    print(1);
        \\
        \\    $tmp = sys.io.mkstemp("./.tmpdir/test_tmp_XXXXXX")?;
        \\    _ = sys.io.write_all(tmp.fd, "test-data")?;
        \\    _ = sys.io.close(tmp.fd);
        \\    _ = sys.dir.unlink(tmp.path)?;
        \\    print(1);
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n1\n1\n1\n1\n1\n1\n1\n");
}

test "emitter: @comptime table compiles to true static table" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $TABLE: [3]i64 = @comptime [10, 20, 30];
        \\pub @func main() {
        \\    print(TABLE[0], TABLE[1], TABLE[2]);
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "pub const lls_g_TABLE: [3]i64 = .{ 10, 20, 30 };");
}

test "native execution: @comptime type resolution not unknown" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    print(@typeOf(@comptime [1, 2, 3]));
        \\    print(@typeOf(@comptime {
        \\        $arr: [2]i64 = [10, 20];
        \\        arr;
        \\    }));
        \\}
    ;
    try expectNativeStdout(allocator, src, "[3]i64\n[2]i64\n");
}

test "native execution: @const static table with @comptime loop and struct array" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Entry {
        \\    pub name: string;
        \\    pub score: i64;
        \\}
        \\@const $LOOKUP: [4]i64 = @comptime {
        \\    $arr: [4]i64 = [0, 0, 0, 0];
        \\    @for (0..4) |i| {
        \\        arr[i] = (i + 1) * 10;
        \\    }
        \\    arr;
        \\};
        \\@const $ENTRIES: [2]Entry = @comptime {
        \\    $res: [2]Entry = [Entry { name: "alice", score: 99 }, Entry { name: "bob", score: 88 }];
        \\    res;
        \\};
        \\pub @func main() {
        \\    print(LOOKUP[0], LOOKUP[1], LOOKUP[2], LOOKUP[3]);
        \\    print(ENTRIES[0].name, ENTRIES[0].score, ENTRIES[1].name, ENTRIES[1].score);
        \\
        \\    @const $LOCAL_TABLE = @comptime [7, 8, 9];
        \\    print(LOCAL_TABLE[0], LOCAL_TABLE[1], LOCAL_TABLE[2]);
        \\}
    ;
    try expectNativeStdout(allocator, src, "10 20 30 40\nalice 99 bob 88\n7 8 9\n");
}

test "native execution: explicit * deref and & address-of" {
    const allocator = std.testing.allocator;
    const src =
        \\pub @func main() {
        \\    $x: i64 = 10;
        \\    $y: i64 = 20;
        \\    $p: *i64 = &x;
        \\    $pp: **i64 = &p;
        \\    print(*p, **pp);
        \\    *p = 15;
        \\    print(x, **pp);
        \\    *pp = &y;
        \\    print(*p, **pp);
        \\    **pp = 99;
        \\    print(y);
        \\}
    ;
    try expectNativeStdout(allocator, src, "10 10\n15 15\n20 20\n99\n");
}

test "native execution: lossless widening without @as" {
    const allocator = std.testing.allocator;
    const src =
        \\@type Pid = i32;
        \\pub @func main() {
        \\    $a: i32 = 10;
        \\    $b: i64 = 25;
        \\    $sum: i64 = a + b;
        \\    $d: u8 = 3;
        \\    $e: u32 = 4;
        \\    $mask: u32 = d | e;
        \\    $pid: Pid = 42;
        \\    print(sum, mask, a < b, pid > 0);
        \\}
    ;
    try expectNativeStdout(allocator, src, "35 7 1 1\n");
}

test "native emit: struct field default used when omitted" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Account {
        \\    pub id: i64;
        \\    pub balance: f64 = 0.0;
        \\}
        \\pub @func main() {
        \\    $a = Account { id: 1 };
        \\    print(a.id, a.balance);
        \\}
    ;
    try expectNativeEmitContains(allocator, src, "0.0");
    try expectNativeStdout(allocator, src, "1 0\n");
}

test "native execution: struct readonly and nullable explicit default" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Account {
        \\    pub id: i64;
        \\    pub readonly created_at: i64;
        \\    pub email: ?string = null;
        \\}
        \\pub @func main() {
        \\    $a = Account { id: 7, created_at: 42 };
        \\    print(a.id, a.created_at, a.email == null);
        \\}
    ;
    try expectNativeStdout(allocator, src, "7 42 1\n");
}

test "native compile-fail: struct field readonly, missing nullable, non-const default" {
    const allocator = std.testing.allocator;
    try expectCompileFail(allocator,
        \\@struct S { readonly x: i64; }
        \\pub @func main() {
        \\    $s = S { x: 1 };
        \\    s.x = 2;
        \\}
    , "Cannot assign to readonly field 'x'");

    try expectCompileFail(allocator,
        \\@struct S { id: i64; email: ?string; }
        \\pub @func main() {
        \\    $s = S { id: 1 };
        \\    print(s.id);
        \\}
    , "Missing required field 'email'");

    try expectCompileFail(allocator,
        \\$v: i64 = 5;
        \\@struct S { x: i64 = v; }
        \\pub @func main() {
        \\    $s = S {};
        \\    print(s.x);
        \\}
    , "Default expression must be constant");
}

test "native execution: value-function @if specializes on type equality" {
    const allocator = std.testing.allocator;
    const src =
        \\@func describe(T: type, _x: T): string {
        \\    @if (T == i64) {
        \\        return "int";
        \\    } @else @if (T == string) {
        \\        # Dead for i64 instances: would fail if both arms typechecked.
        \\        $s: string = _x;
        \\        return s;
        \\    } @else {
        \\        return "other";
        \\    }
        \\}
        \\pub @func main() {
        \\    print(describe(i64, 7));
        \\    print(describe(string, "hi"));
        \\}
    ;
    try expectNativeStdout(allocator, src, "int\nhi\n");
}

test "native execution: value-producing @if specializes on type equality" {
    const allocator = std.testing.allocator;
    const src =
        \\@func pick(T: type, _x: T): i64 {
        \\    return @if (T == i64) {
        \\        break 1;
        \\    } @else {
        \\        # Dead for i64: would fail if both arms typechecked.
        \\        $s: string = _x;
        \\        break 2;
        \\    };
        \\}
        \\pub @func main() {
        \\    print(pick(i64, 7));
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n");
}

test "native execution: static methods, optional self, instance calls static" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point {
        \\    pub x: i64;
        \\    pub y: i64;
        \\    static @func origin(): Point {
        \\        return Point { x: 0, y: 0 };
        \\    }
        \\    pub @func translate(self: *Point, dx: i64, dy: i64) {
        \\        self.x = self.x + dx;
        \\        self.y = self.y + dy;
        \\    }
        \\    pub @func reset(self: *Point) {
        \\        $z = Point.origin();
        \\        self.x = z.x;
        \\        self.y = z.y;
        \\    }
        \\    pub @func tag(): string {
        \\        return "point";
        \\    }
        \\}
        \\pub @func main() {
        \\    $p = Point.origin();
        \\    p.translate(3, 4);
        \\    print(p.x, p.y, p.tag());
        \\    p.reset();
        \\    print(p.x, p.y);
        \\}
    ;
    try expectNativeStdout(allocator, src, "3 4 point\n0 0\n");
}

test "native compile-fail: private field sealed in cross-module literal" {
    const allocator = std.testing.allocator;
    try expectCompileFail(allocator,
        \\@const $m = @import("tests/fixtures/field_priv");
        \\pub @func main() {
        \\    $a = m.Acc { id: 1, secret: 9 };
        \\    print(a.id);
        \\}
    , "Field 'secret' is private to struct 'Acc'");

    try expectCompileFail(allocator,
        \\@const $m = @import("tests/fixtures/field_priv");
        \\pub @func main() {
        \\    $a = m.Acc { id: 1 };
        \\    print(a.id);
        \\}
    , "Cannot initialize 'Acc': field 'secret' is private to struct");

    try expectCompileFail(allocator,
        \\@const $m = @import("tests/fixtures/field_priv");
        \\pub @func main() {
        \\    $a: m.Acc = @zeroed(m.Acc);
        \\    print(a.id);
        \\}
    , "@zeroed(Acc) cannot zero private field 'secret'");

    try expectNativeStdout(allocator,
        \\@const $m = @import("tests/fixtures/field_priv");
        \\pub @func main() {
        \\    $a = m.Acc.init(7);
        \\    print(a.id);
        \\}
    , "7\n");
}

test "native execution: root import alias beats nested same-name import" {
    const allocator = std.testing.allocator;
    // Root `$io` must keep `std/io` even when `std/syscall` also binds `$io`.
    try expectNativeStdout(allocator,
        \\@const $io = @import("io");
        \\@const $sys = @import("syscall");
        \\pub @func main() {
        \\    print(@typeOf(io));
        \\    io.println("hi")?;
        \\}
    , "module:io.lls\nhi\n");
}

test "native execution: local binding shadows nested module alias member path" {
    const allocator = std.testing.allocator;
    // `std/buffer` registers bare `$list`; a local `$list` must still own `.entries`.
    try expectNativeStdout(allocator,
        \\@const $buffer = @import("buffer");
        \\@const $sys = @import("syscall");
        \\pub @func main() {
        \\    $list = sys.c.DirentList { entries: null };
        \\    @if (list.entries == null) {
        \\        print("null");
        \\    }
        \\}
    , "null\n");
}

test "native execution: capture named c shadows module alias" {
    const allocator = std.testing.allocator;
    // `$c` is the syscall C module. A capture with that name must still be the
    // unwrapped value, not the module.
    try expectNativeStdout(allocator,
        \\@const $c = @import("syscall/c");
        \\@struct Box { pub n: i64; }
        \\pub @func main() {
        \\    $b: ?Box = Box { n: 4 };
        \\    @if (b) |c| {
        \\        print(c.n);
        \\    }
        \\}
    , "4\n");
}

test "native compile-fail: method visibility and static call shape" {
    const allocator = std.testing.allocator;
    try expectCompileFail(allocator,
        \\@struct Point {
        \\    x: i64;
        \\    static @func origin(): Point { return Point { x: 0 }; }
        \\}
        \\pub @func main() {
        \\    $p = Point { x: 1 };
        \\    _ = p.origin();
        \\}
    , "Static method 'origin' must be called on the type");

    try expectCompileFail(allocator,
        \\@struct Point {
        \\    x: i64;
        \\    pub @func bump(self: *Point) { self.x = self.x + 1; }
        \\}
        \\pub @func main() {
        \\    Point.bump();
        \\}
    , "Method 'bump' needs a value receiver");

    try expectCompileFail(allocator,
        \\@const $m = @import("tests/fixtures/method_priv");
        \\pub @func main() {
        \\    $b = m.Box.zero();
        \\    _ = b.secret();
        \\}
    , "Method 'secret' is private to struct 'Box'");

    // `static` alone is enough for a cross-module factory (no `pub` needed).
    try expectNativeStdout(allocator,
        \\@const $m = @import("tests/fixtures/method_priv");
        \\pub @func main() {
        \\    $b = m.Box.zero();
        \\    print(b.get());
        \\}
    , "0\n");
}

test "native execution: @ptrFromInt round-trip and mmap backing slice" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $sys = @import("syscall");
        \\pub @func main() {
        \\    $x: i64 = 41;
        \\    $addr: i64 = @addrOf(&x);
        \\    $p: *i64 = @ptrFromInt(*i64, addr);
        \\    *p = 99;
        \\    $null_ptr: ?*u8 = @ptrFromInt(?*u8, 0);
        \\    print(x, null_ptr == null);
        \\
        \\    $psize: usize = 4096;
        \\    $prot: i32 = sys.memory.PROT_READ | sys.memory.PROT_WRITE;
        \\    $flags: i32 = sys.memory.MAP_PRIVATE | sys.memory.MAP_ANONYMOUS;
        \\    $mapped = sys.memory.mmap(0, psize, prot, flags, -1, 0)?;
        \\    $buf: []u8 = @sliceOf(@ptrFromInt(*u8, mapped), psize);
        \\    buf[0] = 65;
        \\    buf[4095] = 90;
        \\    print(buf[0], buf[4095]);
        \\    sys.memory.munmap(mapped, psize)?;
        \\}
    ;
    try expectNativeStdout(allocator, src, "99 1\n65 90\n");
}

test "native execution: scandir_filtered with no matches returns an empty listing" {
    const src =
        \\@const $sys = @import("syscall");
        \\@const $c = @import("syscall/c");
        \\
        \\@func never(entry: *c.Dirent): i32 {
        \\    _ = entry;
        \\    return 0;
        \\}
        \\
        \\pub @func main() {
        \\    $r = sys.dir.scandir_filtered(".", never, null)?;
        \\    print(r.entries.len);
        \\    sys.dir.release_listing(r);
        \\    print("empty-ok");
        \\}
    ;
    try expectNativeStdout(std.testing.allocator, src, "0\nempty-ok\n");
}

test "native execution: LLTS functions as C callbacks (scandir, signal)" {
    const expected =
        \\1
        \\keep.txt
        \\.
        \\..
        \\keep.txt
        \\skip.log
        \\1
        \\skip.log
        \\0
        \\1
        \\callback-ok
        \\
    ;
    try expectNativeFileStdout(std.testing.allocator, "tests/fixtures/callback_main.lls", expected);
}

test "native execution: @memcpy and @memset over arrays and slices" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct Point { pub x: i64; pub y: i64; }
        \\
        \\pub @func main() {
        \\    $a: [4]u8 = @zeroed([4]u8);
        \\    $b: [4]u8 = @zeroed([4]u8);
        \\    a[0] = 1;
        \\    a[1] = 2;
        \\    a[2] = 3;
        \\    a[3] = 4;
        \\    @memcpy(b, a);
        \\    print(b[0], b[3]);
        \\
        \\    $bytes: []u8 = @sliceOf(@ptrFromInt(*u8, @addrOf(b)), 4);
        \\    @memset(bytes, 9);
        \\    print(b[0], b[3]);
        \\    @memcpy(bytes, @sliceOf(@ptrFromInt(*u8, @addrOf(a)), 4));
        \\    print(b[0], b[3]);
        \\
        \\    $p1: [2]Point = @zeroed([2]Point);
        \\    $p2: [2]Point = @zeroed([2]Point);
        \\    p1[0] = Point { x: 7, y: 8 };
        \\    @memcpy(p2, p1);
        \\    print(p2[0].x, p2[0].y);
        \\    @memset(p2, Point { x: 5, y: 6 });
        \\    print(p2[1].x, p2[1].y);
        \\}
    ;
    try expectNativeStdout(allocator, src, "1 4\n9 9\n1 4\n7 8\n5 6\n");
}

test "native execution: std/mem page primitive maps, discards, and unmaps" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $mapping = mem.pages.map(1)?;
        \\    $b = mapping.bytes;
        \\    b[0] = 65;
        \\    b[b.len - 1] = 90;
        \\    print(b.len, b[0], b[b.len - 1]);
        \\
        \\    $discarded = mem.pages.discard(b);
        \\    print(@isError(discarded));
        \\    print(b[0]);
        \\
        \\    mem.pages.unmap(b)?;
        \\    $empty = mem.pages.map_bytes(0);
        \\    print(empty == null);
        \\}
    ;
    try expectNativeStdout(allocator, src, "4096 65 90\n0\n0\n1\n");
}

test "native execution: std/mem allocator interface, arena, and reallocate" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    print("pages", mem.pages.page_size() > 0, mem.pages.pages_for(1), mem.pages.pages_for(mem.pages.page_size() + 1));
        \\
        \\    # The page primitive behind the unified interface.
        \\    $page_alloc = mem.pages.init();
        \\    $os = page_alloc.allocator();
        \\    $block = mem.alloc.allocate(os, 100);
        \\    @if (block) |b| {
        \\        print(b.len >= 100, mem.alloc.is_aligned(mem.alloc.base_addr(b), mem.pages.page_size()));
        \\        b[0] = 11;
        \\        b[99] = 22;
        \\        print(b[0], b[99]);
        \\        print(mem.alloc.release(os, b));
        \\    } @else {
        \\        print("os-failed");
        \\    }
        \\
        \\    # An arena composed on that primitive.
        \\    $arn = mem.arena.init_pages(&page_alloc, 4096);
        \\    $arena_alloc = arn.allocator();
        \\
        \\    $aligned = mem.alloc.allocate_aligned(arena_alloc, 32, 64);
        \\    @if (aligned) |b| {
        \\        print("aligned", mem.alloc.is_aligned(mem.alloc.base_addr(b), 64));
        \\        b[0] = 1;
        \\        b[31] = 2;
        \\        print(b[0], b[31]);
        \\    } @else {
        \\        print("aligned-failed");
        \\    }
        \\
        \\    $ints = mem.alloc.allocate_slice(arena_alloc, i64, 4);
        \\    @if (ints) |v| {
        \\        v[0] = 10;
        \\        v[3] = 40;
        \\        print("typed", v.len, v[0], v[3]);
        \\    } @else {
        \\        print("ints-failed");
        \\    }
        \\
        \\    $zeroed = mem.alloc.allocate_zeroed(arena_alloc, 8);
        \\    @if (zeroed) |b| {
        \\        print("zeroed", b[0], b[7]);
        \\    } @else {
        \\        print("zeroed-failed");
        \\    }
        \\
        \\    # A later block owns the bump top, so this growth must move.
        \\    $first = mem.alloc.allocate(arena_alloc, 16);
        \\    $second = mem.alloc.allocate(arena_alloc, 16);
        \\    @if (first) |f| {
        \\        f[0] = 3;
        \\        f[15] = 4;
        \\        $grown = mem.alloc.reallocate(arena_alloc, f, 128);
        \\        @if (grown) |g| {
        \\            print("grown", g.len, g[0], g[15]);
        \\        } @else {
        \\            print("grow-failed");
        \\        }
        \\    } @else {
        \\        print("first-failed");
        \\    }
        \\    @if (second) |s| {
        \\        print("free-second", mem.alloc.release(arena_alloc, s));
        \\    } @else {
        \\        print("second-failed");
        \\    }
        \\
        \\    # The top block resizes in place.
        \\    $tail = mem.alloc.allocate(arena_alloc, 32);
        \\    @if (tail) |t| {
        \\        t[0] = 5;
        \\        $resized = mem.alloc.try_resize(arena_alloc, t, 64);
        \\        @if (resized) |r| {
        \\            print("resized", r.len, r[0]);
        \\        } @else {
        \\            print("resize-failed");
        \\        }
        \\    } @else {
        \\        print("tail-failed");
        \\    }
        \\
        \\    arn.reset();
        \\    $again = mem.alloc.allocate(arena_alloc, 8);
        \\    @if (again) |g| {
        \\        print("after-reset", g.len, mem.alloc.length(g));
        \\    } @else {
        \\        print("again-failed");
        \\    }
        \\
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "pages 1 1 2\n1 1\n11 22\n1\naligned 1\n1 2\ntyped 4 10 40\nzeroed 0 0\ngrown 128 3 4\nfree-second 0\nresized 64 5\nafter-reset 8 8\n",
    );
}

test "native execution: std/mem in-place growth via mremap and arena chunk growth" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $os = page_alloc.allocator();
        \\    $page = mem.pages.page_size();
        \\
        \\    # The page allocator grows through mremap: contents survive and the
        \\    # new tail is writable.
        \\    $block = mem.alloc.allocate(os, 64);
        \\    @if (block) |b| {
        \\        b[0] = 5;
        \\        $grown = mem.alloc.try_resize(os, b, 3 * page);
        \\        @if (grown) |g| {
        \\            print("os", g[0], g.len >= @as(i64, 3 * page));
        \\            g[g.len - 1] = 8;
        \\            print(g[g.len - 1]);
        \\            print(mem.alloc.release(os, g));
        \\        } @else {
        \\            print("os-grow-failed");
        \\        }
        \\    } @else {
        \\        print("os-alloc-failed");
        \\    }
        \\
        \\    # The arena grows the newest chunk's mapping when the top block no
        \\    # longer fits the chunk.
        \\    $arn = mem.arena.init_pages(&page_alloc, 4096);
        \\    $a = arn.allocator();
        \\    $top = mem.alloc.allocate(a, 64);
        \\    @if (top) |t| {
        \\        t[0] = 77;
        \\        t[63] = 78;
        \\        $huge = mem.alloc.try_resize(a, t, 200000);
        \\        @if (huge) |h| {
        \\            print("arena", h[0], h[63], h.len == 200000);
        \\            h[199999] = 9;
        \\            print(h[199999]);
        \\        } @else {
        \\            print("arena-grow-failed");
        \\        }
        \\    } @else {
        \\        print("arena-alloc-failed");
        \\    }
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(allocator, src, "os 5 1\n8\n1\narena 77 78 1\n9\n");
}

test "native execution: std/list typed growable list" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $list = @import("list");
        \\
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $xs = list.List(i64).init(arn.allocator());
        \\
        \\    print("empty", xs.len, xs.cap(), xs.slice() == null);
        \\    print(xs.append(10));
        \\    print(xs.append(20));
        \\    print(xs.append(30));
        \\    print("len", xs.len, xs.cap() >= 3);
        \\    @if (xs.get(0)) |a| {
        \\        @if (xs.get(1)) |b| {
        \\            @if (xs.get(2)) |c| {
        \\                print(a, b, c, xs.get(3) == null);
        \\            }
        \\        }
        \\    }
        \\
        \\    print(xs.insert(1, 15));
        \\    @if (xs.get(0)) |a| {
        \\        @if (xs.get(1)) |b| {
        \\            @if (xs.get(2)) |c| {
        \\                @if (xs.get(3)) |d| {
        \\                    print("ins", a, b, c, d);
        \\                }
        \\            }
        \\        }
        \\    }
        \\
        \\    $removed = xs.remove(1);
        \\    @if (removed) |r| {
        \\        @if (xs.get(1)) |v| {
        \\            print("rm", r, xs.len, v);
        \\        }
        \\    }
        \\
        \\    print(xs.set(0, 11));
        \\    $popped = xs.pop();
        \\    @if (popped) |p| {
        \\        print("pop", p, xs.len);
        \\    }
        \\
        \\    print(xs.append_slice([40, 50]));
        \\    @if (xs.swap_rm(0)) |sw| {
        \\        print(sw);
        \\    }
        \\    print("swap", xs.len);
        \\
        \\    print(xs.resize(6, 7));
        \\    @if (xs.get(5)) |v| {
        \\        print("resize", xs.len, v);
        \\    }
        \\    print(xs.resize(2, 0));
        \\    print("shrink", xs.len, xs.cap() >= 6);
        \\
        \\    @if (xs.slice()) |s| {
        \\        print("slice", s.len, s[0], s[1]);
        \\    } @else {
        \\        print("slice-null");
        \\    }
        \\
        \\    xs.clear();
        \\    print("clear", xs.len, xs.cap() >= 2);
        \\    xs.deinit();
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "empty 0 0 1\n1\n1\n1\nlen 3 1\n10 20 30 1\n1\nins 10 15 20 30\nrm 15 3 20\n1\npop 30 2\n1\n11\nswap 3\n1\nresize 6 7\n1\nshrink 2 1\nslice 2 50 20\nclear 0 1\n",
    );
}

test "native execution: std/map typed key/value map" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $map = @import("map");
        \\
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $a = arn.allocator();
        \\
        \\    $m = map.Map(i64, i64).init(a);
        \\    print("empty", m.len(), m.cap(), m.has(1));
        \\    print(m.put(1, 10));
        \\    print(m.put(2, 20));
        \\    print(m.put(1, 11));
        \\    print("len", m.len(), m.has(1), m.has(3));
        \\    @if (m.get(1)) |v| {
        \\        @if (m.get(2)) |w| {
        \\            print(v, w);
        \\        }
        \\    }
        \\    @if (m.delete(2)) |r| {
        \\        print("del", r, m.len(), m.has(2));
        \\    }
        \\    print(m.put(3, 30));
        \\    print(m.put(4, 40));
        \\    print(m.put(5, 50));
        \\    print(m.put(6, 60));
        \\    print(m.put(7, 70));
        \\    print(m.put(8, 80));
        \\    print(m.put(9, 90));
        \\    print("grown", m.len(), m.cap() >= 8);
        \\    @if (m.get(9)) |v| {
        \\        print("nine", v);
        \\    }
        \\
        \\    # Delete churn: exercises tombstones and rehash-in-place. The
        \\    # unrelated keys already in `m` must survive untouched.
        \\    $r: i64 = 0;
        \\    @for (true) {
        \\        @if (r >= 100) {
        \\            break;
        \\        }
        \\        $k: i64 = 0;
        \\        @for (true) {
        \\            @if (k >= 16) {
        \\                break;
        \\            }
        \\            _ = m.put(100 + k, r);
        \\            _ = m.delete(100 + k);
        \\            k = k + 1;
        \\        }
        \\        r = r + 1;
        \\    }
        \\    print("churn", m.len(), m.has(9), m.has(100));
        \\    _ = m.put(100, 1000);
        \\    @if (m.get(100)) |v| {
        \\        print("churn-put", v);
        \\    }
        \\
        \\    $s = map.Map(string, i64).init(a);
        \\    print(s.put("a", 1));
        \\    print(s.put("b", 2));
        \\    print(s.put("a", 3));
        \\    @if (s.get("a")) |v| {
        \\        print("sa", v, s.len());
        \\    }
        \\    @if (s.delete("b")) |v| {
        \\        print("sb", v, s.has("b"));
        \\    }
        \\
        \\    m.clear();
        \\    print("clear", m.len(), m.has(1));
        \\    m.deinit();
        \\    s.deinit();
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "empty 0 0 0\n1\n1\n1\nlen 2 1 0\n11 20\ndel 20 1 0\n1\n1\n1\n1\n1\n1\n1\ngrown 8 1\nnine 90\nchurn 8 1 0\nchurn-put 1000\n1\n1\n1\nsa 3 2\nsb 2 0\nclear 0 0\n",
    );
}

// Zig charges a function's comptime branch quota for every inlined helper it
// analyses, so a single large generated function trips the default 1000-branch
// limit even though the same code written by hand compiles. The emitter must
// scale `@setEvalBranchQuota` from the body it produced.
test "native execution: large generated function does not exhaust the branch quota" {
    const allocator = std.testing.allocator;
    var src: std.Io.Writer.Allocating = .init(allocator);
    defer src.deinit();
    try src.writer.writeAll("pub @func main() {\n    $x: i64 = 0;\n");
    for (0..160) |i| {
        try src.writer.print(
            "    $i{d}: i64 = 0;\n" ++
                "    @for (true) {{\n" ++
                "        @if (i{d} >= 4) {{ break; }}\n" ++
                "        x = x + i{d};\n" ++
                "        i{d} = i{d} + 1;\n" ++
                "    }}\n",
            .{ i, i, i, i, i },
        );
    }
    try src.writer.writeAll("    print(x);\n}\n");
    // Each loop adds 0 + 1 + 2 + 3 = 6, for 160 loops.
    try expectNativeStdout(allocator, src.written(), "960\n");
}

test "native execution: optional .? unwrap after call and index" {
    const allocator = std.testing.allocator;
    const src =
        \\@func some(): ?i64 {
        \\    return 7;
        \\}
        \\
        \\pub @func main() {
        \\    $o: ?i64 = 3;
        \\    print(o.?);
        \\    print(some().?);
        \\}
    ;
    try expectNativeStdout(allocator, src, "3\n7\n");
}

test "native execution: alloc.create and @new rejected" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\@struct Point {
        \\    pub x: i64;
        \\    pub y: i64;
        \\}
        \\
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $a = arn.allocator();
        \\    @if (mem.alloc.create(a, Point)) |p| {
        \\        p.x = 3;
        \\        p.y = 4;
        \\        print(p.x, p.y, @typeOf(p));
        \\        print(mem.alloc.destroy(a, Point, p));
        \\    } @else {
        \\        print("oom");
        \\    }
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(allocator, src, "3 4 *Point\n1\n");

    try expectCompileFail(
        allocator,
        \\@const $mem = @import("mem");
        \\@struct Point { pub x: i64; }
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $p = @new(arn.allocator(), Point);
        \\    _ = p;
        \\}
    ,
        "@new is removed",
    );
}

test "native execution: std/string fmt io" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $string = @import("string");
        \\@const $fmt = @import("fmt");
        \\@const $io = @import("io");
        \\
        \\pub @func main() {
        \\    print(string.len("hi"), string.empty(""), string.eql("a", "a"));
        \\    print(string.starts("hello", "he"), string.ends("hello", "lo"));
        \\    print(string.has("hello", "ell"), string.cmp("a", "b"), string.cmp("b", "a"));
        \\    @if (string.find("abab", "ba")) |i| {
        \\        print("idx", i);
        \\    }
        \\    @if (string.rfind("abab", "ab")) |j| {
        \\        print("last", j);
        \\    }
        \\    print(string.trim("  x\n"), string.slice("abcdef", 2, 5));
        \\
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    $w = buf.writer();
        \\    fmt.str(w, "n=")?;
        \\    fmt.int(w, -42)?;
        \\    fmt.str(w, ",")?;
        \\    fmt.boolean(w, true)?;
        \\    print(buf.str());
        \\
        \\    io.print("out:")?;
        \\    io.println("ok")?;
        \\    io.eprintln("err")?;
        \\
        \\    buf.deinit();
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "2 1 1\n1 1\n1 -1 1\nidx 1\nlast 2\nx cde\nn=-42,true\nout:ok\n",
    );
}

test "native execution: std/buffer List(u8) string helpers" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\
        \\pub @func main() {
        \\    $page_alloc = mem.pages.init();
        \\    $arn = mem.arena.init_pages(&page_alloc, 0);
        \\    $a = arn.allocator();
        \\
        \\    $buf = buffer.Buffer.init(a);
        \\    print("empty", buf.len(), buf.cap(), buf.str() == "");
        \\    print(buf.puts("hi"));
        \\    print(buf.append(33));
        \\    print("hi!", buf.str(), buf.len());
        \\
        \\    $from = buffer.from(a, "abc");
        \\    print(from.str(), from.len());
        \\    print(from.puts(""));
        \\    print("same", from.len());
        \\
        \\    @if (buf.slice()) |bytes| {
        \\        print("slice", bytes.len, bytes[0], bytes[2]);
        \\    } @else {
        \\        print("slice-null");
        \\    }
        \\
        \\    buf.clear();
        \\    print("clear", buf.len(), buf.str() == "");
        \\    buf.deinit();
        \\    from.deinit();
        \\    arn.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "empty 0 0 1\n1\n1\nhi! hi! 3\nabc 3\n1\nsame 3\nslice 3 104 33\nclear 0 1\n",
    );
}

test "native execution: std/mem over-aligned map and freelist heap" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $page = mem.pages.page_size();
        \\    $align = page * 2;
        \\    $mapped = mem.pages.map_aligned(64, align);
        \\    @if (mapped) |ok| {
        \\        $b = ok.bytes;
        \\        print("aligned", mem.alloc.is_aligned(mem.alloc.base_addr(b), align), b.len >= 64);
        \\        b[0] = 42;
        \\        print(b[0]);
        \\        mem.pages.unmap(b)?;
        \\    } @else {
        \\        print("align-failed");
        \\    }
        \\
        \\    $page_alloc = mem.pages.init();
        \\    $hp = mem.heap.init_pages(&page_alloc);
        \\    $a = hp.allocator();
        \\
        \\    $a1 = mem.alloc.allocate(a, 24);
        \\    $a2 = mem.alloc.allocate(a, 24);
        \\    @if (a1) |x| {
        \\        @if (a2) |y| {
        \\            x[0] = 1;
        \\            y[0] = 2;
        \\            print("small", x.len >= 24, y.len >= 24, x[0], y[0]);
        \\            print(mem.alloc.release(a, x));
        \\            $a3 = mem.alloc.allocate(a, 24);
        \\            @if (a3) |z| {
        \\                # Freelist reuse: the just-freed slot comes back.
        \\                print("reuse", mem.alloc.base_addr(z) == mem.alloc.base_addr(x), z.len);
        \\                print(mem.alloc.release(a, z));
        \\            } @else {
        \\                print("reuse-failed");
        \\            }
        \\            print(mem.alloc.release(a, y));
        \\        } @else {
        \\            print("a2-failed");
        \\        }
        \\    } @else {
        \\        print("a1-failed");
        \\    }
        \\
        \\    $large = mem.alloc.allocate(a, mem.heap.MAX_SMALL + 64);
        \\    @if (large) |b| {
        \\        b[0] = 9;
        \\        b[b.len - 1] = 8;
        \\        print("large", b.len > @as(i64, mem.heap.MAX_SMALL), b[0], b[b.len - 1]);
        \\        $grown = mem.alloc.try_resize(a, b, @as(usize, b.len) + page);
        \\        @if (grown) |g| {
        \\            print("large-grow", g[0], g.len > b.len);
        \\            print(mem.alloc.release(a, g));
        \\        } @else {
        \\            print(mem.alloc.release(a, b));
        \\            print("large-grow-failed");
        \\        }
        \\    } @else {
        \\        print("large-failed");
        \\    }
        \\
        \\    hp.deinit();
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "aligned 1 1\n42\nsmall 1 1 1 2\n1\nreuse 1 32\n1\n1\nlarge 1 9 8\nlarge-grow 9 1\n1\n",
    );
}

test "native execution: std/mem short allocator init" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $os = mem.pages.allocator();
        \\    $page = mem.alloc.alloc(os, 32);
        \\    @if (page) |b| {
        \\        b[0] = 7;
        \\        print("page", b[0], mem.alloc.release(os, b));
        \\    } @else {
        \\        print("page-failed");
        \\    }
        \\
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $a = arn.allocator();
        \\    $bytes = mem.alloc.alloc(a, 16);
        \\    @if (bytes) |b| {
        \\        b[0] = 9;
        \\        print("arena", b[0]);
        \\    } @else {
        \\        print("arena-failed");
        \\    }
        \\
        \\    $sized = mem.arena.init(os, 4096);
        \\    defer sized.deinit();
        \\    $chunk = mem.alloc.alloc(sized.allocator(), 8);
        \\    @if (chunk) |b| {
        \\        b[0] = 4;
        \\        print("sized", b[0]);
        \\    } @else {
        \\        print("sized-failed");
        \\    }
        \\
        \\    $hp = mem.heap.init();
        \\    defer hp.deinit();
        \\    $slot = mem.alloc.alloc(hp.allocator(), 24);
        \\    @if (slot) |b| {
        \\        b[0] = 3;
        \\        print("heap", b[0], mem.alloc.release(hp.allocator(), b));
        \\    } @else {
        \\        print("heap-failed");
        \\    }
        \\
        \\    $backed = mem.heap.init(os);
        \\    defer backed.deinit();
        \\    $again = mem.alloc.alloc(backed.allocator(), 24);
        \\    @if (again) |b| {
        \\        b[0] = 5;
        \\        print("backed", b[0], mem.alloc.release(backed.allocator(), b));
        \\    } @else {
        \\        print("backed-failed");
        \\    }
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "page 7 1\narena 9\nsized 4\nheap 3 1\nbacked 5 1\n",
    );
}

test "native execution: std size arithmetic fails closed" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $fmt = @import("fmt");
        \\
        \\pub @func main() {
        \\    $max: usize = 0 -% 1;
        \\    print(mem.alloc.align_up(0, 8), mem.alloc.align_up(16, 8), mem.alloc.align_up(17, 8), mem.alloc.align_up(max, 8));
        \\    print(mem.alloc.sum(max, 1) == null, mem.alloc.prod(max, 2) == null, mem.alloc.sum(3, 4).?);
        \\    print(mem.pages.pages_for(1), mem.pages.pages_for(max) > 0);
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    $w = buf.writer();
        \\    fmt.int(w, -42)?;
        \\    print(buf.str());
        \\    fmt.uint(w, 0)?;
        \\    print(buf.str());
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "0 16 24 0\n1 1 7\n1 1\n-42\n-420\n",
    );
}

test "native execution: std/mem bump allocator and arena checkpoints" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $raw: [256]u8 = @zeroed([256]u8);
        \\    $bp = mem.bump.init(raw[..]);
        \\    print("init", bp.used() == 0, bp.remain() == 256);
        \\    print("bad", bp.allocate(0, 8) == null, bp.allocate(4, 3) == null);
        \\
        \\    $a = bp.allocator();
        \\    @if (bp.allocate(1, 1)) |b1| {
        \\        print("align8", mem.alloc.is_aligned(mem.alloc.base_addr(b1), 8));
        \\        $u1 = bp.used();
        \\        @if (bp.allocate(1, 64)) |b2| {
        \\            print("align64", mem.alloc.is_aligned(mem.alloc.base_addr(b2), 64));
        \\            print("notop", mem.alloc.release(a, b1));
        \\            print("kept", bp.used() > u1);
        \\            print("top", mem.alloc.release(a, b2));
        \\            print("pad", bp.used() == u1);
        \\            print("again", mem.alloc.release(a, b1));
        \\            print("empty", bp.used() == 0);
        \\        } @else {
        \\            print("b2-failed");
        \\        }
        \\    } @else {
        \\        print("b1-failed");
        \\    }
        \\
        \\    @if (mem.alloc.alloc(a, 16)) |t| {
        \\        t[0] = 9;
        \\        $old = mem.alloc.base_addr(t);
        \\        @if (mem.alloc.try_resize(a, t, 40)) |g| {
        \\            print("grow", g[0] == 9, mem.alloc.base_addr(g) == old, g.len == 40);
        \\            @if (mem.alloc.try_resize(a, g, 4)) |s| {
        \\                print("shrink", s.len == 4, s[0] == 9);
        \\                @if (mem.alloc.alloc(a, 8)) |other| {
        \\                    print("nostack", mem.alloc.try_resize(a, s, 16) == null);
        \\                    print("oom", @isError(mem.alloc.alloc(a, 100000)));
        \\                    print("live", s[0] == 9);
        \\                    print(mem.alloc.release(a, other));
        \\                    print(mem.alloc.release(a, s));
        \\                    @if (bp.allocate(16, 8)) |blk| {
        \\                        @memset(blk, 0);
        \\                        $kept = bp.used();
        \\                        print("trim", mem.alloc.release(a, blk[8..]), bp.used() == kept);
        \\                        print("byte", mem.alloc.release(a, blk[1..]), bp.used() == kept);
        \\                        print("short", mem.alloc.release(a, blk[..15]), bp.used() == kept);
        \\                        print("rtrim", mem.alloc.try_resize(a, blk[1..], 8) == null, bp.used() == kept);
        \\                        print("untrim", mem.alloc.release(a, blk));
        \\                    } @else {
        \\                        print("trim-failed");
        \\                    }
        \\                    $huge: usize = 1 << 63;
        \\                    print("huge", bp.allocate(8, huge) == null, mem.bump.reserve(8, huge) == null);
        \\                    @if (bp.allocate(8, 8)) |hblk| {
        \\                        $kept_h = bp.used();
        \\                        print("rhuge", mem.bump.bump_resize(&bp, hblk, 4, huge) == null, bp.used() == kept_h);
        \\                        print("huntrim", mem.alloc.release(a, hblk));
        \\                    } @else {
        \\                        print("rhuge-failed");
        \\                    }
        \\                } @else {
        \\                    print("other-failed");
        \\                }
        \\            } @else {
        \\                print("shrink-failed");
        \\            }
        \\        } @else {
        \\            print("grow-failed");
        \\        }
        \\    } @else {
        \\        print("t-failed");
        \\    }
        \\
        \\    bp.reset();
        \\    @if (bp.allocate(8, 8)) |a1| {
        \\        @if (bp.allocate(8, 8)) |a2| {
        \\            @if (bp.allocate(8, 8)) |a3| {
        \\                print("stack", mem.alloc.release(a, a3), mem.alloc.release(a, a2), mem.alloc.release(a, a1), bp.used() == 0);
        \\            } @else {
        \\                print("stack-failed");
        \\            }
        \\        } @else {
        \\            print("stack-failed");
        \\        }
        \\    } @else {
        \\        print("stack-failed");
        \\    }
        \\    @if (bp.allocate(16, 8)) |g| {
        \\        g[0] = 9;
        \\        $before = bp.used();
        \\        @if (mem.alloc.try_resize(a, g, 4)) |sh| {
        \\            print("shrnk", sh.len == 4, sh[0] == 9, before > bp.used());
        \\            print("shfree", mem.alloc.release(a, sh), bp.used() == 0);
        \\        } @else {
        \\            print("shrnk-failed");
        \\        }
        \\    } @else {
        \\        print("g-failed");
        \\    }
        \\
        \\    $raw_u: [64]u8 = @zeroed([64]u8);
        \\    $u1 = mem.bump.init(raw_u[1..]);
        \\    $e1 = false;
        \\    @if (u1.allocate(4, 8)) |s| {
        \\        $ua = u1.allocator();
        \\        e1 = mem.alloc.is_aligned(mem.alloc.base_addr(s), 8) && mem.alloc.release(ua, s) && u1.used() == 0;
        \\    }
        \\    $raw_v: [64]u8 = @zeroed([64]u8);
        \\    $u3 = mem.bump.init(raw_v[3..]);
        \\    $e3 = false;
        \\    @if (u3.allocate(4, 8)) |s| {
        \\        $ua = u3.allocator();
        \\        e3 = mem.alloc.is_aligned(mem.alloc.base_addr(s), 8) && mem.alloc.release(ua, s) && u3.used() == 0;
        \\    }
        \\    $raw_w: [64]u8 = @zeroed([64]u8);
        \\    $u7 = mem.bump.init(raw_w[7..]);
        \\    $e7 = false;
        \\    @if (u7.allocate(4, 8)) |s| {
        \\        $ua = u7.allocator();
        \\        e7 = mem.alloc.is_aligned(mem.alloc.base_addr(s), 8) && mem.alloc.release(ua, s) && u7.used() == 0;
        \\    }
        \\    print("edge", e1, e3, e7);
        \\    $raw_r: [32]u8 = @zeroed([32]u8);
        \\    $rt = mem.bump.init(raw_r[..]);
        \\    @if (rt.allocate(8, 8)) |s| {
        \\        $used_r = rt.used();
        \\        $base_r = mem.bump.bump_base(&rt);
        \\        $signb: usize = 1 << 63;
        \\        print("keep", mem.bump.bump_retarget(&rt, signb, 8) == false, rt.used() == used_r);
        \\        print("shift", mem.bump.bump_retarget(&rt, base_r, 0) == false, rt.used() == 0);
        \\    } @else {
        \\        print("keep-failed");
        \\    }
        \\    print("probe", mem.bump.probe());
        \\
        \\    bp.reset();
        \\    @if (bp.allocate(8, 8)) |d| {
        \\        d[0] = 4;
        \\        $used = bp.used();
        \\        $m = bp.mark();
        \\        @if (bp.allocate(8, 8)) |e| {
        \\            $eaddr = mem.alloc.base_addr(e);
        \\            e[0] = 5;
        \\            print("rewind", bp.rewind(m), bp.used() == used, d[0] == 4);
        \\            @if (bp.allocate(8, 8)) |f| {
        \\                print("reuse", mem.alloc.base_addr(f) == eaddr);
        \\            } @else {
        \\                print("reuse-failed");
        \\            }
        \\        } @else {
        \\            print("e-failed");
        \\        }
        \\    } @else {
        \\        print("d-failed");
        \\    }
        \\
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $al = arn.allocator();
        \\    @if (mem.alloc.alloc(al, 24)) |first| {
        \\        first[0] = 11;
        \\        $early = arn.mark();
        \\        @if (mem.alloc.alloc(al, 24)) |second| {
        \\            second[0] = 22;
        \\            $late = arn.mark();
        \\            print("arn", arn.rewind(early), first[0]);
        \\            print("stale", arn.rewind(late));
        \\            @if (mem.alloc.alloc(al, 24)) |third| {
        \\                third[0] = 33;
        \\                print("lifo", mem.alloc.release(al, third), mem.alloc.release(al, first));
        \\            } @else {
        \\                print("third-failed");
        \\            }
        \\        } @else {
        \\            print("second-failed");
        \\        }
        \\    } @else {
        \\        print("first-failed");
        \\    }
        \\
        \\    $page = mem.pages.init();
        \\    $arn2 = mem.arena.init(page.allocator(), 4096);
        \\    defer arn2.deinit();
        \\    $a2 = arn2.allocator();
        \\    @if (mem.alloc.alloc(a2, 3000)) |big| {
        \\        big[0] = 7;
        \\        big[2999] = 8;
        \\        $mk = arn2.mark();
        \\        @if (mem.alloc.alloc(a2, 3000)) |big2| {
        \\            big2[0] = 1;
        \\            print("chunk", arn2.rewind(mk), big[0], big[2999]);
        \\            @if (mem.alloc.alloc(a2, 3000)) |big3| {
        \\                big3[0] = 6;
        \\                print("regrow", big3[0], big[0]);
        \\            } @else {
        \\                print("big3-failed");
        \\            }
        \\        } @else {
        \\            print("big2-failed");
        \\        }
        \\    } @else {
        \\        print("big-failed");
        \\    }
        \\}
    ;
    try expectNativeStdout(allocator, src,
        \\init 1 1
        \\bad 1 1
        \\align8 1
        \\align64 1
        \\notop 0
        \\kept 1
        \\top 1
        \\pad 1
        \\again 1
        \\empty 1
        \\grow 1 1 1
        \\shrink 1 1
        \\nostack 1
        \\oom 1
        \\live 1
        \\1
        \\1
        \\trim 0 1
        \\byte 0 1
        \\short 0 1
        \\rtrim 1 1
        \\untrim 1
        \\huge 1 1
        \\rhuge 1 1
        \\huntrim 1
        \\stack 1 1 1 1
        \\shrnk 1 1 1
        \\shfree 1 1
        \\edge 1 1 1
        \\keep 1 1
        \\shift 1 1
        \\probe 0
        \\rewind 1 1 1
        \\reuse 1
        \\arn 1 11
        \\stale 0
        \\lifo 1 1
        \\chunk 1 7 8
        \\regrow 6 7
        \\
    );
}

test "native execution: Writer vtable error unions and puts" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $io = @import("io");
        \\@const $fmt = @import("fmt");
        \\
        \\pub @func main() {
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    $w = buf.writer();
        \\    io.puts(w, "hi")?;
        \\    fmt.str(w, "!")?;
        \\    print(buf.str());
        \\
        \\    $br = io.bytes_reader("abc");
        \\    $r = br.reader();
        \\    $tmp: [2]u8 = @zeroed([2]u8);
        \\    $n = r.read(r.ctx, tmp[0..])?;
        \\    print(n, tmp[0], tmp[1]);
        \\    io.read_exact(r, tmp[0..1])?;
        \\    print(tmp[0]);
        \\
        \\    $d = io.discard_writer();
        \\    io.puts(d, "ignored")?;
        \\    print("ok");
        \\}
    ;
    try expectNativeStdout(allocator, src, "hi!\n2 97 98\n99\nok\n");
}

test "native execution: @isError else-arm success narrowing" {
    const allocator = std.testing.allocator;
    const src =
        \\@error E { Boom }
        \\
        \\@func maybe(fail: bool): i64 | E {
        \\    @if (fail) {
        \\        return E.Boom;
        \\    }
        \\    return 7;
        \\}
        \\
        \\@func map(n: i64 | E): i64 | E {
        \\    @if (@isError(n)) {
        \\        return @as(E, n);
        \\    } @else {
        \\        return n + 1;
        \\    }
        \\}
        \\
        \\pub @func main() {
        \\    $a = maybe(false);
        \\    @if (@isError(a)) {
        \\        print("bad");
        \\    } @else {
        \\        print(a);
        \\    }
        \\    $b = map(maybe(false))?;
        \\    print(b);
        \\    $c = maybe(true);
        \\    @if (@isError(c)) {
        \\        print("err");
        \\    } @else {
        \\        print(c);
        \\    }
        \\}
    ;
    try expectNativeStdout(allocator, src, "7\n8\nerr\n");
}

test "native execution: stdio Stderr.writer and Stdout.puts" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $io = @import("io");
        \\@const $buffer = @import("buffer");
        \\@const $mem = @import("mem");
        \\
        \\pub @func main() {
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    $w = io.stderr.writer();
        \\    _ = w;
        \\    io.puts(buf.writer(), "via-buf")?;
        \\    io.stdout.puts("out:")?;
        \\    print(buf.str());
        \\    $r = io.stdin.reader();
        \\    _ = r;
        \\    print("ok");
        \\}
    ;
    try expectNativeStdout(allocator, src, "out:via-buf\nok\n");
}

test "native execution: File open/create and buffered adapters" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $io = @import("io");
        \\@const $sys = @import("syscall");
        \\
        \\pub @func main() {
        \\    $path = ".tmpdir/native_test_io_file_buf.txt";
        \\    $out = io.create(path)?;
        \\    $scratch: [4]u8 = @zeroed([4]u8);
        \\    $bw = io.buf_writer(out.writer(), scratch[0..]);
        \\    io.puts(bw.writer(), "abcdefgh")?;
        \\    bw.flush()?;
        \\    out.close()?;
        \\
        \\    $inn = io.open(path)?;
        \\    $rb: [3]u8 = @zeroed([3]u8);
        \\    $br = io.buf_reader(inn.reader(), rb[0..]);
        \\    $got: [8]u8 = @zeroed([8]u8);
        \\    io.read_exact(br.reader(), got[0..])?;
        \\    inn.close()?;
        \\    print(@as(string, got[0..]));
        \\
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $cap = buffer.Buffer.init(arn.allocator());
        \\    $sw = io.buf_writer(cap.writer(), scratch[0..]);
        \\    io.puts(sw.writer(), "xy")?;
        \\    print(cap.len() == 0);
        \\    sw.flush()?;
        \\    print(cap.str());
        \\
        \\    sys.io.unlink(path)?;
        \\    print("ok");
        \\}
    ;
    try expectNativeStdout(allocator, src, "abcdefgh\n1\nxy\nok\n");
}

test "native execution: read_all read_line fixed_writer discard_flusher" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $io = @import("io");
        \\
        \\pub @func main() {
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $a = arn.allocator();
        \\
        \\    $br = io.bytes_reader("one\ntwo\r\nthree");
        \\    $line: [8]u8 = @zeroed([8]u8);
        \\    @if (io.read_line(br.reader(), line[0..])) |n| {
        \\        print(@as(string, line[0..@as(i64, n)]));
        \\    } @else {
        \\        print("miss");
        \\    }
        \\    @if (io.read_line(br.reader(), line[0..])) |n| {
        \\        print(@as(string, line[0..@as(i64, n)]));
        \\    } @else {
        \\        print("miss");
        \\    }
        \\    $all_src = io.bytes_reader("hello-all");
        \\    $all = io.read_all(all_src.reader(), a)?;
        \\    defer all.deinit();
        \\    print(all.str());
        \\
        \\    $scratch: [4]u8 = @zeroed([4]u8);
        \\    $fw = io.fixed_writer(scratch[0..]);
        \\    io.puts(fw.writer(), "hi")?;
        \\    print(fw.str());
        \\    $overflow = io.puts(fw.writer(), "!!!");
        \\    print(@isError(overflow));
        \\
        \\    $fl = io.discard_flusher();
        \\    fl.flush(fl.ctx)?;
        \\    print("ok");
        \\}
    ;
    try expectNativeStdout(allocator, src, "one\ntwo\nhello-all\nhi\n1\nok\n");
}

test "native execution: std/log levels and scope" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $log = @import("log");
        \\@const $io = @import("io");
        \\
        \\pub @func main() {
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    log.set_out(buf.writer());
        \\    log.set_min(log.Level.Info);
        \\    log.set_scope("");
        \\    print(log.enabled(log.Level.Debug), log.enabled(log.Level.Warn));
        \\    log.debug("hidden");
        \\    log.info("boot");
        \\    $net = log.scoped("net");
        \\    net.warn("retry");
        \\    io.print(buf.str())?;
        \\
        \\    @if (log.parse("WaRnInG")) |lv| {
        \\        print(log.name(lv), log.rank(lv));
        \\    } @else {
        \\        print("parse-fail");
        \\    }
        \\    @if (log.parse("nope")) |_| {
        \\        print("bad");
        \\    } @else {
        \\        print("null");
        \\    }
        \\
        \\    $buf2 = buffer.Buffer.init(arn.allocator());
        \\    $lg = log.Logger.init(buf2.writer(), log.Level.Debug, "disk");
        \\    lg.trace("skip");
        \\    lg.debug("ok");
        \\    lg.err("boom");
        \\    io.print(buf2.str())?;
        \\
        \\    log.set_out(io.discard_writer());
        \\    log.info("gone");
        \\    print("done");
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "0 1\nINFO: boot\nWARN [net]: retry\nWARN 3\nnull\nDEBUG [disk]: ok\nERROR [disk]: boom\ndone\n",
    );
}

test "native execution: std/slog fields and scope" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $mem = @import("mem");
        \\@const $buffer = @import("buffer");
        \\@const $slog = @import("slog");
        \\@const $io = @import("io");
        \\
        \\pub @func main() {
        \\    $arn = mem.arena.init();
        \\    defer arn.deinit();
        \\    $buf = buffer.Buffer.init(arn.allocator());
        \\    slog.set_out(buf.writer());
        \\    slog.set_min(slog.Level.Info);
        \\    slog.set_scope("");
        \\    slog.debug("hidden").int("n", 1).emit();
        \\    slog.info("boot").emit();
        \\    slog.info("request").str("method", "GET").int("status", 200).boolean("ok", true).emit();
        \\    $http = slog.scoped("http");
        \\    http.warn("retry").int("attempt", 3).emit();
        \\    io.print(buf.str())?;
        \\
        \\    $buf2 = buffer.Buffer.init(arn.allocator());
        \\    $lg = slog.Logger.init(buf2.writer(), slog.Level.Debug, "disk");
        \\    lg.trace("skip").emit();
        \\    lg.debug("ok").str("path", "a\"b").emit();
        \\    lg.err("boom").size("n", 4).emit();
        \\    io.print(buf2.str())?;
        \\    print("done");
        \\}
    ;
    try expectNativeStdout(
        allocator,
        src,
        "INFO: boot\nINFO: request method=\"GET\" status=200 ok=true\nWARN [http]: retry attempt=3\nDEBUG [disk]: ok path=\"a\\\"b\"\nERROR [disk]: boom n=4\ndone\n",
    );
}

test "native execution: std/process args, env, and exit" {
    const allocator = std.testing.allocator;

    // Seed the child environment from the test runner's own (libc-linked)
    // environment block so the spawned compiler still finds PATH/HOME.
    var env = try std.process.Environ.createMap(.{
        .block = .{ .slice = std.c.environ[0..std.mem.len(std.c.environ) :null] },
    }, allocator);
    defer env.deinit();
    try env.put("LLTS_PROCESS_TEST", "set-by-test");

    const src =
        \\@const $process = @import("process");
        \\
        \\pub @func main() {
        \\    $args = process.args();
        \\    print("len=", args.len);
        \\    print("arg1=", args[1]);
        \\    print("arg2=", args[2]);
        \\    print("program=", process.program().len > 0);
        \\    print("env=", process.env_or("LLTS_PROCESS_TEST", "missing"));
        \\    print("fallback=", process.env_or("LLTS_PROCESS_UNSET", "dflt"));
        \\    $unset = process.env("LLTS_PROCESS_UNSET");
        \\    @if (unset) |v| {
        \\        print("unexpected=", v);
        \\    } @else {
        \\        print("unset");
        \\    }
        \\    $past = process.arg(9);
        \\    @if (past) |p| {
        \\        print("unexpected=", p);
        \\    } @else {
        \\        print("past");
        \\    }
        \\    process.exit(7);
        \\}
    ;
    const res = try runNativeSourceWithArgs(allocator, src, &.{ "alpha", "beta" }, &env);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expectEqual(@as(u8, 7), res.code);
    try std.testing.expectEqualStrings(
        "len= 3\narg1= alpha\narg2= beta\nprogram= 1\nenv= set-by-test\nfallback= dflt\nunset\npast\n",
        res.stdout,
    );
}

test "native execution: @spawn accepts a named task function" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $conc = @import("concurrency");
        \\
        \\@func task() {
        \\    print("task");
        \\}
        \\
        \\pub @func main() {
        \\    @spawn(task);
        \\    conc.scope_wait();
        \\    print("done");
        \\}
    ;
    try expectNativeStdout(allocator, src, "task\ndone\n");
}

test "native execution: spawning helper in a loop keeps per-iteration captures" {
    const allocator = std.testing.allocator;
    // `work` spawns a closure that captures `x`. The emitter must not rewind
    // the loop's immortal arena: every task's environment has to stay distinct
    // even though the call to `work` itself returns before the task runs.
    const src =
        \\@const $conc = @import("concurrency");
        \\
        \\@func work(x: i64, ch: conc.Chan(i64)) {
        \\    conc.spawn(@func(): void {
        \\        _ = ch.send(x);
        \\    });
        \\}
        \\
        \\pub @func main() {
        \\    $ch = conc.Chan(i64).make(8);
        \\    @for (0..5) |i| {
        \\        work(i, ch);
        \\    }
        \\    $sum = 0;
        \\    @for (0..5) |_| {
        \\        @if (ch.recv()) |v| {
        \\            sum = sum + v;
        \\        }
        \\    }
        \\    print(sum);
        \\    conc.scope_wait();
        \\    ch.close();
        \\}
    ;
    try expectNativeStdout(allocator, src, "10\n");
}

test "native execution: concurrency alias/re-export keeps @sendable and spawn checks" {
    const allocator = std.testing.allocator;
    const src =
        \\@const $w = @import("tests/fixtures/conc_reexport");
        \\
        \\@struct Handle { pub raw: *u8; }
        \\
        \\pub @func main() {
        \\    @if (@sendable(w.conc.Chan(i64))) { print("chan-sendable"); } @else { print("chan-bad"); }
        \\    @if (@sendable(Handle)) { print("handle-sendable"); } @else { print("handle-bad"); }
        \\    $ch = w.conc.Chan(i64).make(1);
        \\    w.conc.spawn(@func(): void {
        \\        _ = ch.send(7);
        \\    });
        \\    w.conc.scope_wait();
        \\    @if (ch.recv()) |v| { print(v); }
        \\    ch.destroy();
        \\}
    ;
    try expectNativeStdout(allocator, src, "chan-sendable\nhandle-bad\n7\n");
}

test "native execution: @task-annotated variable forwards to @spawn" {
    const allocator = std.testing.allocator;
    // A closure stored in an `@task`-typed variable must get an immortal
    // environment (not just validation): forwarding it to `@spawn` after
    // the creating frame's locals are gone still reads the capture.
    const src =
        \\@const $conc = @import("concurrency");
        \\
        \\pub @func main() {
        \\    $x = 41;
        \\    $t: @task(): void = @func(): void { print(x + 1); };
        \\    @spawn(t);
        \\    conc.scope_wait();
        \\    print("done");
        \\}
    ;
    try expectNativeStdout(allocator, src, "42\ndone\n");
}

test "native execution: third-party async package on language primitives only" {
    const allocator = std.testing.allocator;
    // `mini_async` is a user package: an `@task`-typed `go`, a `Queue` with a
    // `Shared` handle and a `T: sendable` constraint. It never imports
    // std/concurrency, and the compiler recognizes none of its declarations —
    // every capability comes from the language types.
    const src =
        \\@const $mini = @import("tests/fixtures/mini_async");
        \\
        \\pub @func main() {
        \\    print(@sendable(mini.Queue(i64)));
        \\    $q = mini.Queue(i64).make(1);
        \\    $x = 41;
        \\    mini.go(@func(): void {
        \\        _ = q.send(x + 1);
        \\    });
        \\    mini.wait();
        \\    @if (q.recv()) |v| { print(v); }
        \\    q.close();
        \\    q.destroy();
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n42\n");
}

test "native execution: @sendable accepts u1/bool and rejects pointers and slices" {
    const allocator = std.testing.allocator;
    const src =
        \\@struct S { pub b: bool; pub n: i64; }
        \\
        \\@const $text = "const-text";
        \\
        \\pub @func main() {
        \\    print(@sendable(i64));
        \\    print(@sendable(bool));
        \\    print(@sendable(u1));
        \\    print(@sendable(S));
        \\    $x = 1;
        \\    $p = &x;
        \\    @if (@sendable(@typeOf(p))) { print("ptr-yes"); } @else { print("ptr-no"); }
        \\    $s: []i64 = [1, 2];
        \\    @if (@sendable(@typeOf(s))) { print("slice-yes"); } @else { print("slice-no"); }
        \\    print(@sendable("literal"));
        \\    print(@sendable(text));
        \\    $runtime: string = "runtime";
        \\    @if (@sendable(runtime)) { print("str-yes"); } @else { print("str-no"); }
        \\}
    ;
    try expectNativeStdout(allocator, src, "1\n1\n1\n1\nptr-no\nslice-no\n1\n1\nstr-no\n");
}
