//! Package resolution tests (`llts.mod` path deps and undeclared bare imports).
//!
//! Drives the installed `llts` binary against fixture trees under
//! `tests/fixtures/packages/`.

const std = @import("std");
const support = @import("support");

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

    const res = try support.run(allocator, args.items);
    return .{ .stdout = res.stdout, .stderr = res.stderr, .code = res.code };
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

test "package: shipped library wins over same-named local file" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/shadow_app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "shipped mem wins");
}

test "package: nested package root import without require" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/nested_app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "nested: from sub from deep");
}

test "package: subpackage does not see parent deps" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/subpkg_app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "sub: from parent_dep dep: from parent_dep");
}

test "package: internal fence allows same-package import" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/internal_app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.code);
    try expectContains(res.stdout, "allowed: internal secret");
}

test "package: internal fence denies external package import" {
    const allocator = std.testing.allocator;
    var res = try runCliOnFile(allocator, "tests/fixtures/packages/external_app/main.lls", &.{"run"});
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 1), res.code);
    try expectContains(res.stderr, "Cannot import internal module");
}
