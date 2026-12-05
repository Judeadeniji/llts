//! Package resolution tests (`llts.mod` path deps and undeclared bare imports).
//!
//! Drives the installed `llts` binary against fixture trees under
//! `tests/fixtures/packages/`.

const std = @import("std");

const CliResult = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,

    fn deinit(self: *CliResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn runCliOnFile(allocator: std.mem.Allocator, file: []const u8, argv: []const []const u8) !CliResult {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.append(allocator, "zig-out/bin/llts");
    try args.appendSlice(allocator, argv);
    try args.append(allocator, file);

    var child = std.process.Child.init(args.items, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();

    const stdout = try child.stdout.?.readToEndAlloc(allocator, 1024 * 1024);
    errdefer allocator.free(stdout);
    const stderr = try child.stderr.?.readToEndAlloc(allocator, 1024 * 1024);
    errdefer allocator.free(stderr);

    const term = try child.wait();
    const code: u8 = switch (term) {
        .Exited => |c| @intCast(c),
        else => 1,
    };
    return .{ .stdout = stdout, .stderr = stderr, .code = code };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("Expected output to contain '{s}'. Got:\n{s}\n", .{ needle, haystack });
        return error.OutputMismatch;
    }
}

test "package: path dep bare import resolves greeter root" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "hi");
}

test "package: path dep nested bare import greeter/extra" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/app/extra_main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "HI");
}

test "package: undeclared bare import hints at llts.mod require" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/app/undeclared.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 1), res.code);
    try expectContains(res.stderr, "Unknown module 'missing'");
    try expectContains(res.stderr, "not a dependency of 'app'");
    try expectContains(res.stderr, "llts.mod");
}
