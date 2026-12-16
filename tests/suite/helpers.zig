const std = @import("std");
const support = @import("support");
const llts = @import("llts");

pub const scanner = llts.scanner;
pub const parser = llts.parser;
pub const ast = llts.ast;
pub const compiler = llts.compiler;
pub const pipeline = llts.pipeline;
pub const collector = llts.collector;

/// Scan source into tokens. Caller must call `deinitScanResult(&result)`.
pub fn scanSource(allocator: std.mem.Allocator, source: []const u8, filename: ?[]const u8) !scanner.ScanResult {
    return scanner.scan(allocator, source, filename orelse "test.lls");
}

/// Parse source into an AST document. Caller must call `doc.deinit()`.
pub fn parseSource(allocator: std.mem.Allocator, source: []const u8, filename: ?[]const u8) !ast.Document {
    var scan_res = try scanSource(allocator, source, filename);
    defer scanner.deinitScanResult(&scan_res);
    return parser.parse(allocator, scan_res.tokens.items, filename orelse "test.lls", source, null);
}

/// Parse source while collecting recoverable parser diagnostics instead of
/// failing on the first error. Caller must call `deinit`.
pub const Parsed = struct {
    doc: ast.Document,
    diagnostics: std.ArrayList(ast.Diagnostic),

    pub fn deinit(self: *Parsed, allocator: std.mem.Allocator) void {
        self.doc.deinit();
        self.diagnostics.deinit(allocator);
    }
};

pub fn parseSourceDetailed(allocator: std.mem.Allocator, source: []const u8) !Parsed {
    var result: Parsed = .{
        .doc = undefined,
        .diagnostics = .empty,
    };
    errdefer result.diagnostics.deinit(allocator);

    var scan_res = try scanSource(allocator, source, null);
    defer scanner.deinitScanResult(&scan_res);

    result.doc = try parser.parse(allocator, scan_res.tokens.items, "test.lls", source, &result.diagnostics);
    return result;
}

/// Extract `# expect: <needle>` from fixture source (compile_fails / syntax fail).
pub fn parseExpectLine(source: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# expect:")) {
            return std.mem.trim(u8, line["# expect:".len..], " \t\r");
        }
    }
    return null;
}

/// Collect `# cover: id, id, …` tokens from fixture comments.
pub fn parseCoverIds(allocator: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |id| allocator.free(id);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "# cover:")) continue;
        const rest = std.mem.trim(u8, trimmed["# cover:".len..], " \t");
        var parts = std.mem.splitScalar(u8, rest, ',');
        while (parts.next()) |part| {
            const id = std.mem.trim(u8, part, " \t");
            if (id.len == 0) continue;
            try out.append(allocator, try allocator.dupe(u8, id));
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn freeCoverIds(allocator: std.mem.Allocator, ids: []const []const u8) void {
    for (ids) |id| allocator.free(id);
    allocator.free(ids);
}

/// Scan must succeed with no diagnostics recorded on an active collector.
pub fn expectScanOk(allocator: std.mem.Allocator, source: []const u8) !void {
    var col = collector.Collector.init(allocator, 100);
    defer col.deinit();
    collector.setActive(&col);
    defer collector.setActive(null);

    var res = try scanSource(allocator, source, null);
    defer scanner.deinitScanResult(&res);
    if (col.hasErrors()) {
        std.debug.print("Expected clean scan, got {d} diagnostic(s)\n", .{col.errorCount()});
        return error.UnexpectedScanDiagnostic;
    }
}

/// Scan must report a diagnostic containing `needle` (scanner recovers; check collector).
pub fn expectScanFail(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    var col = collector.Collector.init(allocator, 100);
    defer col.deinit();
    collector.setActive(&col);
    defer collector.setActive(null);

    var res = scanSource(allocator, source, null) catch |err| {
        if (err == error.OutOfMemory) return err;
        // Some scan paths return errors after reporting.
        if (col.errorCount() == 0) return error.ExpectedScanDiagnostic;
        return expectCollectorNeedle(&col, needle);
    };
    defer scanner.deinitScanResult(&res);
    if (col.errorCount() == 0) {
        std.debug.print("Expected scan diagnostic containing '{s}', got none\n", .{needle});
        return error.ExpectedScanDiagnostic;
    }
    try expectCollectorNeedle(&col, needle);
}

fn expectCollectorNeedle(col: *collector.Collector, needle: []const u8) !void {
    for (col.items.items) |d| {
        if (std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    std.debug.print("Expected diagnostic containing '{s}', got:\n", .{needle});
    for (col.items.items) |d| {
        std.debug.print("  {d}:{d}: {s}\n", .{ d.line, d.column, d.message });
    }
    return error.ExpectedDiagnosticMissing;
}

/// Token types must match `expected` in order.
///
/// The scanner always appends an EOF token. Callers may either omit it from
/// `expected` (the common case) or include it explicitly — required to assert
/// the token stream for empty source, which is just `[.eof]`.
pub fn expectTokenTypes(
    allocator: std.mem.Allocator,
    source: []const u8,
    expected: []const scanner.TokenType,
) !void {
    var res = try scanSource(allocator, source, null);
    defer scanner.deinitScanResult(&res);
    const tokens = res.tokens.items;
    var end = tokens.len;
    const expects_eof = expected.len > 0 and expected[expected.len - 1] == .eof;
    if (end > 0 and tokens[end - 1].type == .eof and !expects_eof) end -= 1;
    try std.testing.expectEqual(expected.len, end);
    for (expected, 0..) |typ, i| {
        try std.testing.expectEqual(typ, tokens[i].type);
    }
}

/// Parse must succeed with zero recoverable diagnostics.
pub fn expectParseOk(allocator: std.mem.Allocator, source: []const u8) !void {
    // Scanning can report recoverable diagnostics (invalid escape, unexpected
    // character, …) while still returning tokens. Without an active collector
    // those go to stderr and the parse can still look clean, so mirror
    // `expectScanOk` and fail on either scanner or parser diagnostics.
    var col = collector.Collector.init(allocator, 100);
    defer col.deinit();
    collector.setActive(&col);
    defer collector.setActive(null);

    var parsed = try parseSourceDetailed(allocator, source);
    defer parsed.deinit(allocator);
    if (col.hasErrors()) {
        std.debug.print("Expected clean parse, got {d} scanner diagnostic(s)\n", .{col.errorCount()});
        return error.UnexpectedScanDiagnostic;
    }
    if (parsed.diagnostics.items.len != 0) {
        std.debug.print("Expected clean parse, got {d} diagnostic(s):\n", .{parsed.diagnostics.items.len});
        for (parsed.diagnostics.items) |d| {
            std.debug.print("  {d}:{d}: {s}\n", .{ d.line, d.column, d.message });
        }
        return error.UnexpectedParseDiagnostic;
    }
}

/// Parse must produce a recoverable diagnostic containing `needle`.
/// (Uses a diag sink so recovery stays in-process — no CLI / emit / analyze.)
pub fn expectParseFail(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    var parsed = try parseSourceDetailed(allocator, source);
    defer parsed.deinit(allocator);
    if (parsed.diagnostics.items.len == 0) {
        std.debug.print("Expected parse diagnostic containing '{s}', got clean AST\n", .{needle});
        return error.ExpectedParseFailure;
    }
    for (parsed.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    std.debug.print("Expected a diagnostic containing '{s}', got:\n", .{needle});
    for (parsed.diagnostics.items) |d| {
        std.debug.print("  {d}:{d}: {s}\n", .{ d.line, d.column, d.message });
    }
    return error.ExpectedDiagnosticMissing;
}

/// Front-end failure: try scan first, then parse. Still no analyze/emit/run.
pub fn expectScanOrParseFail(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    if (scanFailsWithNeedle(allocator, source, needle)) return;
    try expectParseFail(allocator, source, needle);
}

/// Quiet scan probe — no stderr on miss (used by `expectScanOrParseFail`).
fn scanFailsWithNeedle(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) bool {
    var col = collector.Collector.init(allocator, 100);
    defer col.deinit();
    collector.setActive(&col);
    defer collector.setActive(null);

    var res = scanSource(allocator, source, null) catch {
        if (col.errorCount() == 0) return false;
        for (col.items.items) |d| {
            if (std.mem.indexOf(u8, d.message, needle) != null) return true;
        }
        return false;
    };
    defer scanner.deinitScanResult(&res);
    if (col.errorCount() == 0) return false;
    for (col.items.items) |d| {
        if (std.mem.indexOf(u8, d.message, needle) != null) return true;
    }
    return false;
}

/// Top-level statement tags must match `kinds` in order.
pub fn expectTopLevelKinds(
    allocator: std.mem.Allocator,
    source: []const u8,
    kinds: []const std.meta.Tag(ast.Node),
) !void {
    var doc = try parseSource(allocator, source, null);
    defer doc.deinit();
    try std.testing.expectEqual(kinds.len, doc.statements.len);
    for (kinds, doc.statements) |want, stmt| {
        try std.testing.expectEqual(want, std.meta.activeTag(stmt.*));
    }
}

pub const Analyzed = struct {
    doc: ast.Document,
    state: compiler.state_mod.CompilerState,

    pub fn deinit(self: *Analyzed) void {
        compiler.state_mod.deinit(&self.state);
        self.doc.deinit();
    }
};

/// Run compiler frontend analysis (typecheck, reachability, binding facts).
/// Caller must call `analyzed.deinit()`.
pub fn analyzeSource(allocator: std.mem.Allocator, source: []const u8, filename: ?[]const u8, strict: bool) !Analyzed {
    return analyzeSourceWithTarget(allocator, source, filename, strict, null);
}

/// Run analysis for an explicit target triple (`--target` equivalent), driving
/// `@targetArch()` / `@targetOs()`.
pub fn analyzeSourceWithTarget(allocator: std.mem.Allocator, source: []const u8, filename: ?[]const u8, strict: bool, target: ?[]const u8) !Analyzed {
    var doc = try parseSource(allocator, source, filename);
    errdefer doc.deinit();

    const state = try compiler.analyze(allocator, &doc, .{
        .debug = true,
        .strict = strict,
        .target = target,
    });
    return .{ .doc = doc, .state = state };
}

/// Verify that analyzing this source produces a compiler / typecheck error.
pub fn expectCompileFail(allocator: std.mem.Allocator, source: []const u8) !void {
    var doc = parseSource(allocator, source, null) catch {
        // Parsing failed — that is also a valid compile-time rejection
        return;
    };
    defer doc.deinit();

    var state = compiler.analyze(allocator, &doc, .{
        .debug = true,
        .strict = true,
    }) catch {
        // Compile/typecheck failed as expected
        return;
    };
    defer compiler.state_mod.deinit(&state);

    return error.ExpectedCompileFailure;
}

/// Emit Zig code from LLTS source and return the emitted string.
pub fn emitZigString(allocator: std.mem.Allocator, source: []const u8, strict: bool) ![]u8 {
    return emitZigStringWithTarget(allocator, source, strict, null);
}

/// Emit Zig for an explicit target triple (`--target` equivalent).
pub fn emitZigStringWithTarget(allocator: std.mem.Allocator, source: []const u8, strict: bool, target: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    try pipeline.emitZigCode(allocator, "test.lls", source, &out.writer, .{
        .strict = strict,
        .target = target,
        .runtime_path = "src/runtime/root.zig",
    });

    return out.toOwnedSlice();
}

/// Assert that the emitted Zig code contains the given needle.
pub fn expectEmitContains(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    const emitted = try emitZigString(allocator, source, true);
    defer allocator.free(emitted);

    if (std.mem.indexOf(u8, emitted, needle) == null) {
        std.debug.print("Expected emitted Zig to contain: '{s}'\nGot:\n{s}\n", .{ needle, emitted });
        return error.EmittedCodeMismatch;
    }
}

/// Assert that the emitted Zig code does not contain the given needle.
pub fn expectEmitOmits(allocator: std.mem.Allocator, source: []const u8, needle: []const u8) !void {
    const emitted = try emitZigString(allocator, source, true);
    defer allocator.free(emitted);

    if (std.mem.indexOf(u8, emitted, needle)) |at| {
        std.debug.print("Expected emitted Zig to omit '{s}', found at byte {d}:\n{s}\n", .{ needle, at, emitted });
        return error.EmittedCodeUnexpected;
    }
}

/// End-to-end execution of LLTS code through the native backend.
pub fn runNativeSource(allocator: std.mem.Allocator, source: []const u8) !support.RunResult {
    var prng = std.Random.DefaultPrng.init(@intCast(support.sys.milliTimestamp()));
    const rand_id = prng.random().int(u64);
    var tmp_path_buf: [128]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "/tmp/llts_suite_test_{x}.lls", .{rand_id});

    try support.writeFileAbsolute(tmp_path, source);
    defer support.deleteFileAbsolute(tmp_path);

    return support.run(allocator, &.{ "zig-out/bin/llts", "run", tmp_path });
}

/// Assert that executing the native binary produces the expected stdout.
pub fn expectNativeStdout(allocator: std.mem.Allocator, source: []const u8, expected_stdout: []const u8) !void {
    const res = try runNativeSource(allocator, source);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.code != 0) {
        std.debug.print("Native run failed with code {d}:\n{s}\n", .{ res.code, res.stderr });
        return error.NativeRunFailed;
    }
    try std.testing.expectEqualStrings(expected_stdout, res.stdout);
}
