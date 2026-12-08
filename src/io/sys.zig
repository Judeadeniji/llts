const std = @import("std");
const builtin = @import("builtin");

var threaded_instance: std.Io.Threaded = undefined;
/// 0 = uninitialized, 1 = initializing, 2 = ready.
var threaded_state = std.atomic.Value(u8).init(0);

/// Process-wide blocking I/O implementation used for filesystem and process
/// work. `global_single_threaded` is not usable here: it has a failing
/// allocator, and 0.17 allocates argv/environ blocks through the `Io` when
/// spawning a child. Initialize a threaded instance over the C allocator
/// lazily instead (the compiler is already libc-linked).
fn initOptions() std.Io.Threaded.InitOptions {
    // The hosted startup path normally hands the environment to `Threaded`.
    // We construct our instance outside it, so pass libc's environment block
    // along; otherwise spawned children see an empty environment (no HOME,
    // PATH, LLTS_ZIG_BIN) and zig cannot find its cache directory.
    if (comptime @hasField(std.process.Environ.Block, "slice")) {
        return .{ .environ = .{ .block = .{ .slice = std.c.environ[0..std.mem.len(std.c.environ) :null] } } };
    }
    return .{};
}

pub fn io() std.Io {
    if (threaded_state.load(.acquire) != 2) {
        if (threaded_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            threaded_instance = std.Io.Threaded.init(std.heap.c_allocator, initOptions());
            threaded_state.store(2, .release);
        } else {
            while (threaded_state.load(.acquire) != 2) std.atomic.spinLoopHint();
        }
    }
    return threaded_instance.io();
}

pub const fd_t = std.c.fd_t;
pub const pollfd = std.c.pollfd;
pub const POLL = std.c.POLL;

pub const STDIN_FILENO: fd_t = 0;
pub const STDOUT_FILENO: fd_t = 1;
pub const STDERR_FILENO: fd_t = 2;

fn libcAvailable() bool {
    return builtin.link_libc;
}

pub fn isatty(fd: fd_t) bool {
    if (!libcAvailable()) return false;
    return std.c.isatty(fd) != 0;
}

pub fn getenv(name: []const u8) ?[]const u8 {
    if (!libcAvailable()) return null;
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const e = std.mem.span(entry);
        if (e.len > name.len and e[name.len] == '=' and std.mem.eql(u8, e[0..name.len], name)) {
            return e[name.len + 1 ..];
        }
    }
    return null;
}

/// Write all of `bytes`. Returns the number of bytes written.
pub fn write(fd: fd_t, bytes: []const u8) !usize {
    var total: usize = 0;
    while (total < bytes.len) {
        const rc = std.c.write(fd, bytes.ptr + total, bytes.len - total);
        if (rc < 0) return error.WriteFailed;
        if (rc == 0) return error.WriteFailed;
        total += @intCast(rc);
    }
    return total;
}

/// Read into `buf`. Returns the number of bytes read (0 means end of stream).
pub fn read(fd: fd_t, buf: []u8) !usize {
    const rc = std.c.read(fd, buf.ptr, buf.len);
    if (rc < 0) return error.ReadFailed;
    return @intCast(rc);
}

pub fn poll(fds: []pollfd, timeout_ms: i32) !usize {
    const rc = std.c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    if (rc < 0) return error.PollFailed;
    return @intCast(rc);
}

pub fn exit(code: u8) noreturn {
    std.c.exit(code);
}

pub const now_ns: i128 = 0;

pub fn nanoTimestamp() i128 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn milliTimestamp() i64 {
    return @intCast(@divTrunc(nanoTimestamp(), std.time.ns_per_ms));
}

fn monotonicNow() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @intCast(@as(i128, ts.sec) * @as(i128, @intCast(std.time.ns_per_s)) + ts.nsec);
}

/// Monotonic stopwatch with the same read-resets-previous semantics as the
/// removed `std.time.Timer`.
pub const Timer = struct {
    previous: u64,

    pub fn start() !Timer {
        return .{ .previous = monotonicNow() };
    }

    pub fn read(self: *Timer) u64 {
        const now = monotonicNow();
        const elapsed = now -| self.previous;
        self.previous = now;
        return elapsed;
    }
};

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(limit));
}

/// Real path as a plain slice. `realPathFileAlloc` allocates a sentinel slice;
/// freeing it through the coerced `[]u8` would mismatch the allocation length,
/// so copy it into an exactly-sized buffer.
pub fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io(), path, allocator);
    defer allocator.free(real);
    return try allocator.dupe(u8, real);
}

pub fn access(path: []const u8) !void {
    return std.Io.Dir.cwd().access(io(), path, .{});
}

pub fn accessAbsolute(path: []const u8) !void {
    return std.Io.Dir.accessAbsolute(io(), path, .{});
}

pub fn makePath(path: []const u8) !void {
    return std.Io.Dir.cwd().createDirPath(io(), path);
}

pub fn deleteTreeAbsolute(path: []const u8) !void {
    return std.Io.Dir.cwd().deleteTree(io(), path);
}

pub fn createFileAbsolute(path: []const u8) !std.Io.File {
    return std.Io.Dir.createFileAbsolute(io(), path, .{});
}

pub fn selfExePathAlloc(allocator: std.mem.Allocator) ![]u8 {
    const exe = try std.process.executablePathAlloc(io(), allocator);
    defer allocator.free(exe);
    return try allocator.dupe(u8, exe);
}

pub fn randomInt(comptime T: type) T {
    const mix: u64 = @truncate(@as(u128, @bitCast(nanoTimestamp())));
    const addr: u64 = @intFromPtr(&mix);
    return @truncate(mix ^ (addr *% 0x9e3779b97f4a7c15));
}
