const std = @import("std");
const zli = @import("zli");
const glob = @import("glob.zig");
const llts = @import("llts");
const io = llts.io;
const common = @import("common.zig");
const pipeline = @import("pipeline.zig");
const ast = llts.ast;

const skipped_dirs = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "zig-pkg",
    "node_modules",
    ".tmpdir",
};

const FoundFile = struct {
    path: []u8,
    display: []u8,
};

const Decl = struct {
    name: []u8,
    file: []u8,
    line: i64,
    module: usize,
};

const Package = struct {
    dir: []u8,
    display: []u8,
    files: std.ArrayList(FoundFile) = .empty,
    tests: std.ArrayList(Decl) = .empty,
    benches: std.ArrayList(Decl) = .empty,
    test_main: ?Decl = null,

    fn deinit(self: *Package, allocator: std.mem.Allocator) void {
        for (self.files.items) |f| {
            allocator.free(f.path);
            allocator.free(f.display);
        }
        self.files.deinit(allocator);
        for (self.tests.items) |d| {
            allocator.free(d.name);
            allocator.free(d.file);
        }
        self.tests.deinit(allocator);
        for (self.benches.items) |d| {
            allocator.free(d.name);
            allocator.free(d.file);
        }
        self.benches.deinit(allocator);
        if (self.test_main) |d| {
            allocator.free(d.name);
            allocator.free(d.file);
        }
        allocator.free(self.dir);
        allocator.free(self.display);
    }
};

/// One compiled test binary. Tests are grouped by file, so each `*_test.lls`
/// file is its own unit and runs in parallel with the others.
const Unit = struct {
    display: []const u8,
    files: []const FoundFile,
    tests: []const Decl,
    benches: []const Decl,
    test_main: ?Decl,
};

const Discovery = struct {
    allocator: std.mem.Allocator,
    cwd: []u8,
    packages: std.ArrayList(Package) = .empty,

    fn deinit(self: *Discovery) void {
        for (self.packages.items) |*p| p.deinit(self.allocator);
        self.packages.deinit(self.allocator);
        self.allocator.free(self.cwd);
    }
};

fn isTestFile(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "_") or std.mem.startsWith(u8, name, ".")) return false;
    return std.mem.endsWith(u8, name, "_test.lls");
}

fn skipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    for (skipped_dirs) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

fn displayPath(allocator: std.mem.Allocator, cwd: []const u8, abs: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, abs, cwd)) {
        const rest = abs[cwd.len..];
        if (rest.len > 1 and rest[0] == '/') return try allocator.dupe(u8, rest[1..]);
    }
    return try allocator.dupe(u8, abs);
}

fn packageFor(alloc: std.mem.Allocator, out: *Discovery, dir_abs: []const u8) !*Package {
    for (out.packages.items) |*p| {
        if (std.mem.eql(u8, p.dir, dir_abs)) return p;
    }
    const display = if (std.mem.eql(u8, dir_abs, out.cwd))
        try alloc.dupe(u8, ".")
    else
        try displayPath(alloc, out.cwd, dir_abs);
    try out.packages.append(alloc, .{
        .dir = try alloc.dupe(u8, dir_abs),
        .display = display,
    });
    return &out.packages.items[out.packages.items.len - 1];
}

fn addTestFile(alloc: std.mem.Allocator, out: *Discovery, dir_abs: []const u8, name: []const u8) !void {
    const pkg = try packageFor(alloc, out, dir_abs);
    const abs = try std.fs.path.join(alloc, &.{ dir_abs, name });
    defer alloc.free(abs);
    for (pkg.files.items) |f| {
        if (std.mem.eql(u8, f.path, abs)) return;
    }
    try pkg.files.append(alloc, .{
        .path = try alloc.dupe(u8, abs),
        .display = try displayPath(alloc, out.cwd, abs),
    });
}

/// Adds every `*_test.lls` file under `dir_abs`, including subdirectories.
fn collectRecursive(alloc: std.mem.Allocator, out: *Discovery, dir_abs: []const u8, depth: usize) !void {
    if (depth > 64) return;
    var dir = std.Io.Dir.openDirAbsolute(io.sys.io(), dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io.sys.io());
    var it = dir.iterate();
    while (try it.next(io.sys.io())) |entry| {
        switch (entry.kind) {
            .file => if (isTestFile(entry.name)) try addTestFile(alloc, out, dir_abs, entry.name),
            .directory => {
                if (skipDir(entry.name)) continue;
                const child = try std.fs.path.join(alloc, &.{ dir_abs, entry.name });
                defer alloc.free(child);
                try collectRecursive(alloc, out, child, depth + 1);
            },
            else => {},
        }
    }
}

fn collectDirect(alloc: std.mem.Allocator, out: *Discovery, dir_abs: []const u8) !void {
    var dir = std.Io.Dir.openDirAbsolute(io.sys.io(), dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io.sys.io());
    var it = dir.iterate();
    while (try it.next(io.sys.io())) |entry| {
        if (entry.kind != .file) continue;
        if (!isTestFile(entry.name)) continue;
        try addTestFile(alloc, out, dir_abs, entry.name);
    }
}

fn hasWildcard(part: []const u8) bool {
    return std.mem.indexOfAny(u8, part, "*?[\\") != null;
}

/// One path segment is one glob pattern (`*`, `?`, `[a-z]`, `\*`).
/// `**` is handled across segments by `matchParts`.
fn matchPart(pat: []const u8, name: []const u8) bool {
    return glob.match(pat, name, .{}) catch false;
}

fn matchParts(pat: []const []const u8, parts: []const []const u8) bool {
    if (pat.len == 0) return parts.len == 0;
    if (std.mem.eql(u8, pat[0], "**")) {
        if (matchParts(pat[1..], parts)) return true;
        if (parts.len == 0) return false;
        return matchParts(pat, parts[1..]);
    }
    if (parts.len == 0) return false;
    if (!matchPart(pat[0], parts[0])) return false;
    return matchParts(pat[1..], parts[1..]);
}

const WalkState = struct {
    alloc: std.mem.Allocator,
    out: *Discovery,
    pat: []const []const u8,
    parts: std.ArrayList([]const u8) = .empty,
    dir_parts: usize = 0,

    fn deinit(self: *WalkState) void {
        self.parts.deinit(self.alloc);
    }

    fn walk(self: *WalkState, abs_dir: []const u8, depth: usize) !void {
        if (depth > 64) return;
        const matched = matchParts(self.pat, self.parts.items);
        if (matched) {
            try collectDirect(self.alloc, self.out, abs_dir);
        }
        var dir = std.Io.Dir.openDirAbsolute(io.sys.io(), abs_dir, .{ .iterate = true }) catch return;
        defer dir.close(io.sys.io());
        var it = dir.iterate();
        while (try it.next(io.sys.io())) |entry| {
            switch (entry.kind) {
                .directory => {
                    if (skipDir(entry.name)) continue;
                    const child = try std.fs.path.join(self.alloc, &.{ abs_dir, entry.name });
                    defer self.alloc.free(child);
                    try self.parts.append(self.alloc, entry.name);
                    try self.walk(child, depth + 1);
                    _ = self.parts.pop();
                },
                .file => {
                    if (!isTestFile(entry.name)) continue;
                    try self.parts.append(self.alloc, entry.name);
                    if (matchParts(self.pat, self.parts.items)) {
                        try addTestFile(self.alloc, self.out, abs_dir, entry.name);
                    }
                    _ = self.parts.pop();
                },
                else => {},
            }
        }
    }
};

fn collectGlob(alloc: std.mem.Allocator, out: *Discovery, pattern: []const u8) !void {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var rest = pattern;
    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const piece = if (slash) |at| rest[0..at] else rest;
        if (piece.len > 0) try parts.append(alloc, piece);
        if (slash == null) break;
        rest = rest[slash.? + 1 ..];
    }

    for (parts.items) |piece| {
        if (std.mem.eql(u8, piece, "**")) continue;
        _ = glob.match(piece, "", .{}) catch |err| {
            common.failExit("Invalid glob pattern \"{s}\": {s}", .{ pattern, @errorName(err) });
        };
    }

    var literal: usize = 0;
    while (literal < parts.items.len and !hasWildcard(parts.items[literal]) and
        !std.mem.eql(u8, parts.items[literal], "**")) : (literal += 1)
    {}

    var root: []u8 = undefined;
    if (literal == 0) {
        root = try alloc.dupe(u8, out.cwd);
    } else {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(alloc);
        for (parts.items[0..literal], 0..) |p, i| {
            if (i > 0) try joined.append(alloc, '/');
            try joined.appendSlice(alloc, p);
        }
        const rel = try alloc.dupe(u8, joined.items);
        defer alloc.free(rel);
        root = io.sys.realPathAlloc(alloc, rel) catch {
            common.failExit("No files match \"{s}\"", .{pattern});
        };
    }
    defer alloc.free(root);

    var state = WalkState{
        .alloc = alloc,
        .out = out,
        .pat = parts.items[literal..],
    };
    defer state.deinit();
    try state.walk(root, 0);
}

fn collectPattern(alloc: std.mem.Allocator, out: *Discovery, pattern: []const u8) !void {
    const real = io.sys.realPathAlloc(alloc, pattern) catch {
        try collectGlob(alloc, out, pattern);
        return;
    };
    defer alloc.free(real);

    var dir = std.Io.Dir.openDirAbsolute(io.sys.io(), real, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            const name = std.fs.path.basename(real);
            // A shell-expanded glob such as `llts test ./*` also hands us READMEs,
            // build scripts and shipped library files. None of them can contain
            // tests, so ignore them instead of failing the whole run.
            if (!isTestFile(name)) return;
            const parent = std.fs.path.dirname(real) orelse ".";
            try addTestFile(alloc, out, parent, name);
            return;
        },
        else => common.failExit("Cannot read \"{s}\": {s}", .{ pattern, common.reason(err) }),
    };
    defer dir.close(io.sys.io());

    // A directory stands for everything below it, the way `bun test <dir>` and
    // `go test ./...` discover packages.
    try collectRecursive(alloc, out, real, 0);
}

fn lessThanPackage(_: void, a: Package, b: Package) bool {
    return std.mem.lessThan(u8, a.display, b.display);
}

fn lessThanFile(_: void, a: FoundFile, b: FoundFile) bool {
    return std.mem.lessThan(u8, a.display, b.display);
}

fn writeLiteral(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn startsWithUpper(name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    if (name.len == prefix.len) return true;
    return !std.ascii.isLower(name[prefix.len]);
}

fn scanPackage(pkg: *Package, alloc: std.mem.Allocator) !void {
    var seen_tests = std.StringHashMap(void).init(alloc);
    defer seen_tests.deinit();
    var seen_benches = std.StringHashMap(void).init(alloc);
    defer seen_benches.deinit();

    for (pkg.files.items, 0..) |file, module| {
        const source = io.sys.readFileAlloc(alloc, file.path, 16 * 1024 * 1024) catch |err| {
            common.failExit("Cannot read \"{s}\": {s}", .{ file.path, common.reason(err) });
        };
        defer alloc.free(source);

        var scan = llts.scanner.scan(alloc, source, file.path) catch |err| {
            common.failExit("Cannot scan \"{s}\": {s}", .{ file.path, @errorName(err) });
        };
        defer llts.scanner.deinitScanResult(&scan);

        var diags: std.ArrayList(ast.Diagnostic) = .empty;
        defer diags.deinit(alloc);
        var doc = llts.parser.parse(alloc, scan.tokens.items, file.path, source, &diags) catch |err| {
            common.failExit("Cannot parse \"{s}\": {s}", .{ file.path, @errorName(err) });
        };
        defer doc.deinit();
        if (diags.items.len > 0) {
            const d = diags.items[0];
            common.failExit("{s}:{d}:{d}: {s}", .{ file.path, d.line, d.column, d.message });
        }

        for (doc.statements) |stmt| {
            if (stmt.* != .function_decl) continue;
            const f = &stmt.function_decl;
            const name = f.name;
            const is_test = startsWithUpper(name, "Test");
            const is_bench = startsWithUpper(name, "Benchmark");
            const is_main = std.mem.eql(u8, name, "TestMain");
            if (!is_test and !is_bench and !is_main) continue;

            if (is_main) {
                if (pkg.test_main != null) {
                    common.failExit("duplicate TestMain in {s}", .{pkg.display});
                }
                pkg.test_main = .{
                    .name = try alloc.dupe(u8, name),
                    .file = try alloc.dupe(u8, file.display),
                    .line = @intCast(f.loc.line),
                    .module = module,
                };
                continue;
            }

            if (!f.is_public) {
                common.failExit("{s}:{d}: test function {s} must be exported (pub)", .{ file.path, f.loc.line, name });
            }
            const params = if (f.params.* == .params) f.params.params.params else &.{};
            if (params.len != 1 or f.return_type != null) {
                common.failExit(
                    "wrong signature for {s}, must be: pub @func {s}(t: *test.{s})",
                    .{ name, name, if (is_bench) "B" else "T" },
                );
            }
            if (is_bench) {
                if (seen_benches.contains(name)) {
                    common.failExit("duplicate benchmark {s} in {s}", .{ name, pkg.display });
                }
                try seen_benches.put(try alloc.dupe(u8, name), {});
                try pkg.benches.append(alloc, .{
                    .name = try alloc.dupe(u8, name),
                    .file = try alloc.dupe(u8, file.display),
                    .line = @intCast(f.loc.line),
                    .module = module,
                });
            } else {
                if (seen_tests.contains(name)) {
                    common.failExit("duplicate test {s} in {s}", .{ name, pkg.display });
                }
                try seen_tests.put(try alloc.dupe(u8, name), {});
                try pkg.tests.append(alloc, .{
                    .name = try alloc.dupe(u8, name),
                    .file = try alloc.dupe(u8, file.display),
                    .line = @intCast(f.loc.line),
                    .module = module,
                });
            }
        }
    }
}

fn buildHarness(
    alloc: std.mem.Allocator,
    unit: Unit,
    run_pattern: []const u8,
    bench_pattern: []const u8,
    verbose: bool,
    count: i64,
    failfast: bool,
    short: bool,
    bench_ns: i64,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("# Generated by llts test; do not edit.\n");
    try w.writeAll("@const $test = @import(\"test\");\n");
    for (unit.files, 0..) |f, i| {
        try w.print("@const $m{d} = @import(", .{i});
        try writeLiteral(w, f.path);
        try w.writeAll(");\n");
    }
    try w.writeAll("\n@func run_suite(): i64 {\n");
    for (unit.tests) |d| {
        try w.writeAll("    test.RunOne(test.Case{ name: ");
        try writeLiteral(w, d.name);
        try w.writeAll(", file: ");
        try writeLiteral(w, d.file);
        try w.print(", line: {d}, run: m{d}.", .{ d.line, d.module });
        try w.writeAll(d.name);
        try w.writeAll(" });\n");
    }
    for (unit.benches) |d| {
        try w.writeAll("    test.RunBench(test.BenchCase{ name: ");
        try writeLiteral(w, d.name);
        try w.writeAll(", file: ");
        try writeLiteral(w, d.file);
        try w.print(", line: {d}, run: m{d}.", .{ d.line, d.module });
        try w.writeAll(d.name);
        try w.writeAll(" });\n");
    }
    try w.writeAll("    return test.FinishAll();\n}\n\npub @func main() {\n");
    try w.writeAll("    $s = test.Suite{ run: run_suite };\n");
    try w.writeAll("    test.SetSuite(&s);\n    test.Configure(");
    try writeLiteral(w, run_pattern);
    try w.writeAll(", ");
    try writeLiteral(w, bench_pattern);
    try w.print(", {}, {d}, {}, {}, {d});\n", .{ verbose, count, failfast, short, bench_ns });
    if (unit.test_main) |tm| {
        try w.writeAll("    $m = test.M{};\n");
        try w.print("    m{d}.TestMain(&m);\n", .{tm.module});
        try w.writeAll("    test.Exit(0);\n");
    } else {
        try w.writeAll("    test.Exit(test.RunAll());\n");
    }
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn parseSize(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    var unit: i64 = 1;
    var digits = text;
    if (std.mem.endsWith(u8, text, "ns")) {
        digits = text[0 .. text.len - 2];
    } else if (std.mem.endsWith(u8, text, "us")) {
        unit = 1000;
        digits = text[0 .. text.len - 2];
    } else if (std.mem.endsWith(u8, text, "ms")) {
        unit = 1000 * 1000;
        digits = text[0 .. text.len - 2];
    } else if (std.mem.endsWith(u8, text, "s")) {
        unit = 1000 * 1000 * 1000;
        digits = text[0 .. text.len - 1];
    }
    const value = std.fmt.parseInt(i64, digits, 10) catch return null;
    return value * unit;
}

fn formatSeconds(alloc: std.mem.Allocator, ns: u64) ![]u8 {
    const secs: u64 = ns / std.time.ns_per_s;
    const millis: u64 = (ns % std.time.ns_per_s) / std.time.ns_per_ms;
    return std.fmt.allocPrint(alloc, "{d}.{d:0>3}s", .{ secs, millis });
}

pub fn execute(ctx: zli.CommandContext) !void {
    common.setLogLevel(ctx);
    const alloc = ctx.allocator;

    const run_pattern = ctx.flag("run", []const u8);
    const bench_pattern = ctx.flag("bench", []const u8);
    const list_pattern = ctx.flag("list", []const u8);
    const verbose = ctx.flag("verbose", bool);
    const failfast = ctx.flag("failfast", bool);
    const short = ctx.flag("short", bool);

    const count_text = ctx.flag("count", []const u8);
    var count: i64 = 1;
    if (count_text.len > 0) {
        count = std.fmt.parseInt(i64, count_text, 10) catch {
            common.failExit("Invalid --count \"{s}\"", .{count_text});
        };
        if (count < 1) common.failExit("--count must be at least 1", .{});
    }

    const benchtime_text = ctx.flag("benchtime", []const u8);
    var bench_ns: i64 = std.time.ns_per_s;
    if (benchtime_text.len > 0) {
        bench_ns = parseSize(benchtime_text) orelse {
            common.failExit("Invalid --benchtime \"{s}\" (use ns, us, ms, or s)", .{benchtime_text});
        };
    }

    var discovery: Discovery = .{
        .allocator = alloc,
        .cwd = io.sys.realPathAlloc(alloc, ".") catch try alloc.dupe(u8, "."),
    };
    defer discovery.deinit();

    if (ctx.positional_args.len == 0) {
        try collectPattern(alloc, &discovery, ".");
    } else {
        for (ctx.positional_args) |pattern| {
            try collectPattern(alloc, &discovery, pattern);
        }
    }

    std.mem.sort(Package, discovery.packages.items, {}, lessThanPackage);
    for (discovery.packages.items) |*pkg| {
        std.mem.sort(FoundFile, pkg.files.items, {}, lessThanFile);
    }

    for (discovery.packages.items) |*pkg| {
        try scanPackage(pkg, alloc);
    }

    if (list_pattern.len > 0) {
        for (discovery.packages.items) |pkg| {
            for (pkg.tests.items) |d| {
                if (llts_test_match(list_pattern, d.name)) {
                    io.printStdout("{s}\n", .{d.name});
                }
            }
            for (pkg.benches.items) |d| {
                if (llts_test_match(list_pattern, d.name)) {
                    io.printStdout("{s}\n", .{d.name});
                }
            }
        }
        std.process.exit(0);
    }

    const release = !common.getDebug(ctx);
    const strict = ctx.flag("strict", bool);
    const comptime_iters = common.getComptimeMaxLoopIterations(alloc, ctx);
    const max_errors = common.getMaxErrors(alloc, ctx);
    llts.collector.setDefaultCap(max_errors);
    const zig_bin = try common.getZigBin(alloc, ctx);
    defer alloc.free(zig_bin);
    const target = common.getTarget(ctx);
    const native_cpu = common.getNativeCpu(ctx);
    const opt = common.getOptimize(ctx);
    const runtime_path = try common.getRuntimePath(alloc, ctx);
    defer alloc.free(runtime_path);
    const zig_args = try common.getZigArgsFlagsOnly(alloc, ctx);
    defer {
        for (zig_args) |arg| alloc.free(arg);
        alloc.free(zig_args);
    }

    // Everything discovered in this invocation compiles into one native
    // program, so a run pays for one build no matter how many files it covers.
    // Files remain the grouping unit in the output: the harness prints a header
    // each time the running test belongs to a different file.
    var all_files: std.ArrayList(FoundFile) = .empty;
    var all_tests: std.ArrayList(Decl) = .empty;
    var all_benches: std.ArrayList(Decl) = .empty;
    var all_test_main: ?Decl = null;
    for (discovery.packages.items) |*pkg| {
        const base = all_files.items.len;
        for (pkg.files.items) |f| try all_files.append(alloc, f);
        for (pkg.tests.items) |d| {
            var copy = d;
            copy.module += base;
            try all_tests.append(alloc, copy);
        }
        for (pkg.benches.items) |d| {
            var copy = d;
            copy.module += base;
            try all_benches.append(alloc, copy);
        }
        if (pkg.test_main) |tm| {
            if (all_test_main) |prev| {
                common.failExit("duplicate TestMain in {s} and {s}", .{ prev.file, tm.file });
            }
            var copy = tm;
            copy.module += base;
            all_test_main = copy;
        }
    }

    // Discovery is complete before anything compiles. A directory without tests
    // is not an event of its own: report `[no test files]` once, and only when the
    // whole invocation found no runnable test.
    if (all_tests.items.len == 0 and all_benches.items.len == 0 and all_test_main == null) {
        const target_label = if (ctx.positional_args.len == 1) ctx.positional_args[0] else ".";
        io.printStdout("?   \t{s}\t[no test files]\n", .{target_label});
        std.process.exit(0);
    }

    // Only files that contribute a test count as test files: a `*_test.lls`
    // file can still be empty once its declarations are filtered.
    var contributing: usize = 0;
    for (all_files.items, 0..) |_, module| {
        const has_test = for (all_tests.items) |d| {
            if (d.module == module) break true;
        } else false;
        const has_bench = for (all_benches.items) |d| {
            if (d.module == module) break true;
        } else false;
        if (has_test or has_bench) contributing += 1;
    }

    const total_cases = all_tests.items.len + all_benches.items.len + @intFromBool(all_test_main != null);
    io.printStdout("testing: {d} test files, {d} tests\n", .{ contributing, total_cases });

    const target_label = if (ctx.positional_args.len == 1) ctx.positional_args[0] else ".";
    const unit: Unit = .{
        .display = target_label,
        .files = all_files.items,
        .tests = all_tests.items,
        .benches = all_benches.items,
        .test_main = all_test_main,
    };

    llts.collector.setDefaultCap(max_errors);
    const source = buildHarness(
        alloc,
        unit,
        run_pattern,
        bench_pattern,
        verbose,
        count,
        failfast,
        short,
        bench_ns,
    ) catch std.process.exit(1);

    // Compilation is the long, silent part of a run, so it reports its stages
    // (with a live timer on a TTY). The program's own output is not captured:
    // tests stream their lines as they finish, which is what tells the user a
    // slow suite is still moving.
    var progress: io.Progress = .{
        .enabled = true,
        .summary = "ran",
        .path = target_label,
    };
    var compile_ns: u64 = 0;
    var run_ns: u64 = 0;
    const code = llts.pipeline.runNativeBinary(alloc, "test", source, &.{}, .{
        .debug = !release,
        .strict = strict,
        .comptime_max_loop_iterations = comptime_iters,
        .zig_bin = zig_bin,
        .target = target,
        .native_cpu = native_cpu,
        .zig_optimize = opt,
        .runtime_path = runtime_path,
        .zig_args = zig_args,
        .progress = if (progress.enabled) &progress else null,
        .capture_stdout = null,
        .compile_ns = &compile_ns,
        .run_ns = &run_ns,
    }) catch 1;
    const compile_elapsed = formatSeconds(alloc, compile_ns) catch "";
    defer if (compile_elapsed.len > 0) alloc.free(compile_elapsed);
    const run_elapsed = formatSeconds(alloc, run_ns) catch "";
    defer if (run_elapsed.len > 0) alloc.free(run_elapsed);

    if (code == 0) {
        io.printStdout("ok  \t{s}\tcompile {s}, run {s}\n", .{ target_label, compile_elapsed, run_elapsed });
    } else {
        io.printStdout("FAIL\t{s}\tcompile {s}, run {s}\n", .{ target_label, compile_elapsed, run_elapsed });
    }
    std.process.exit(if (code == 0) 0 else 1);
}

fn llts_test_match(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0 or std.mem.eql(u8, pattern, ".") or std.mem.eql(u8, pattern, "*")) return true;
    return std.mem.indexOf(u8, name, pattern) != null;
}
