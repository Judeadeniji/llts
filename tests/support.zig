//! Shared helpers for the Zig 0.17 host-side test code.

const std = @import("std");
const llts = @import("llts");

pub const sys = llts.io.sys;

pub fn io() std.Io {
    return sys.io();
}

pub const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,
};

/// Run a child process, capturing stdout/stderr and normalizing its exit code.
/// The caller owns `stdout` and `stderr`.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8) !RunResult {
    return runCwd(allocator, null, argv);
}

pub fn runCwd(allocator: std.mem.Allocator, cwd: ?[]const u8, argv: []const []const u8) !RunResult {
    const result = try std.process.run(allocator, io(), .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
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

pub fn writeFileAbsolute(path: []const u8, bytes: []const u8) !void {
    const file = try sys.createFileAbsolute(path);
    defer file.close(io());
    try file.writeStreamingAll(io(), bytes);
}

pub fn deleteFileAbsolute(path: []const u8) void {
    std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    return sys.readFileAlloc(allocator, path, limit);
}

pub fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return sys.realPathAlloc(allocator, path);
}

pub fn makePath(path: []const u8) !void {
    return sys.makePath(path);
}

pub fn randomInt(comptime T: type) T {
    return sys.randomInt(T);
}

pub fn openDir(path: []const u8) !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
}

pub fn dirReadFileAlloc(dir: std.Io.Dir, allocator: std.mem.Allocator, name: []const u8, limit: usize) ![]u8 {
    return dir.readFileAlloc(io(), name, allocator, .limited(limit));
}
