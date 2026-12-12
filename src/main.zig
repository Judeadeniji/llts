const std = @import("std");
const builtin = @import("builtin");
const llts = @import("llts");
const io = llts.io;
const cli = @import("cli/root.zig");

pub const std_options: std.Options = .{
    .logFn = zigLogFn,
};

fn zigLogFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const level: io.Level = switch (message_level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .debug,
    };
    const scope_name = @tagName(scope);
    io.log.log(level, scope_name, format, args);
}

/// zli 7 boolean flags never consume a value, but the documented CLI (and
/// existing scripts) use `--strict false`. Rewrite that form to `--no-strict`
/// before handing the arguments to zli; `--strict` and `--strict true` still
/// work unchanged.
fn normalizeArgs(allocator: std.mem.Allocator, original: std.process.Args) !std.process.Args {
    if (comptime builtin.os.tag == .windows) return original;

    var src = original.iterate();
    var list: std.ArrayList([*:0]const u8) = .empty;
    errdefer list.deinit(allocator);
    var after_terminator = false;
    while (src.next()) |arg| {
        if (after_terminator) {
            try list.append(allocator, arg.ptr);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            after_terminator = true;
            try list.append(allocator, arg.ptr);
            continue;
        }
        if (std.mem.eql(u8, arg, "--strict")) {
            if (src.next()) |value| {
                if (std.mem.eql(u8, value, "false")) {
                    try list.append(allocator, "--no-strict");
                    continue;
                }
                if (std.mem.eql(u8, value, "true")) {
                    try list.append(allocator, "--strict");
                    continue;
                }
                try list.append(allocator, arg.ptr);
                try list.append(allocator, value.ptr);
                continue;
            }
        }
        try list.append(allocator, arg.ptr);
    }
    return .{ .vector = try list.toOwnedSlice(allocator) };
}

pub fn main(init: std.process.Init) !void {
    io.color.initFromEnv();
    io.log.initFromEnv();

    // Use a 0-byte buffer for stdout to make it unbuffered.
    // This ensures zli's built-in exit(0) on --help prints immediately without needing a deferred flush.
    // Commands with bulk output buffer manually and issue single large writes, so performance is fine.
    var wbuf: [0]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &wbuf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    var rbuf: [1024]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(init.io, &rbuf);
    const stdin = &stdin_reader.interface;

    const root = try cli.build(.{
        .io = init.io,
        .writer = stdout,
        .reader = stdin,
        .allocator = init.gpa,
        .environ_map = init.environ_map,
    });
    defer root.deinit();

    const result = if (comptime builtin.os.tag == .windows) blk: {
        var args = init.minimal.args.iterate();
        break :blk root.execute(&args, .{});
    } else blk: {
        const normalized = try normalizeArgs(init.gpa, init.minimal.args);
        defer init.gpa.free(normalized.vector);
        var args = normalized.iterate();
        break :blk root.execute(&args, .{});
    };

    // zli prints its own message for parse errors; a raw Zig error trace on top of
    // "Unknown command" is noise. `std.process.exit` skips the deferred flush.
    result catch |err| {
        stdout.flush() catch {};
        switch (err) {
            error.UnknownCommand,
            error.UnknownFlag,
            error.MissingFlagValue,
            error.InvalidFlagValue,
            error.InvalidBooleanValue,
            error.InvalidFlagNegation,
            error.MissingArgs,
            error.TooManyArgs,
            error.CommandDeprecated,
            => {},
            else => io.printStderr("error: {s}\n", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
}
