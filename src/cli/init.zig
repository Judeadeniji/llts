const std = @import("std");
const zli = @import("zli");
const llts = @import("llts");
const io = llts.io;
const common = @import("common.zig");

/// Writes `module <name>` into a new `llts.mod` in the current directory.
/// Existing manifests are never touched; the parse/resolve side lives in
/// `src/package/manifest.zig`.
pub fn execute(ctx: zli.CommandContext) !void {
    const allocator = ctx.allocator;

    if (io.sys.access(llts.package.ManifestName)) |_| {
        common.failExit("\"{s}\" already exists in this directory", .{llts.package.ManifestName});
    } else |_| {}

    const name = try moduleName(allocator, ctx);
    defer allocator.free(name);

    const text = try std.fmt.allocPrint(allocator, "module {s}\n", .{name});
    defer allocator.free(text);

    std.Io.Dir.cwd().writeFile(io.sys.io(), .{
        .sub_path = llts.package.ManifestName,
        .data = text,
    }) catch |err| {
        common.failExit("Cannot write \"{s}\": {s}", .{ llts.package.ManifestName, common.reason(err) });
    };

    io.printStdout("Created {s} (module {s})\n", .{ llts.package.ManifestName, name });
}

/// The positional `name` argument, else the current directory's base name.
/// The caller owns the returned slice.
fn moduleName(allocator: std.mem.Allocator, ctx: zli.CommandContext) ![]u8 {
    if (ctx.getArg("name")) |given| {
        if (given.len > 0) {
            try validate(given);
            return allocator.dupe(u8, given);
        }
    }

    const cwd = io.sys.realPathAlloc(allocator, ".") catch {
        common.failExit("Cannot read the current directory; pass a module name", .{});
    };
    defer allocator.free(cwd);

    const base = std.fs.path.basename(cwd);
    if (base.len == 0 or std.mem.eql(u8, base, "/") or std.mem.eql(u8, base, ".")) {
        common.failExit("Cannot derive a module name from \"{s}\"; pass one explicitly", .{cwd});
    }
    try validate(base);
    return allocator.dupe(u8, base);
}

/// The manifest grammar reads the module name as a single token, so anything
/// with whitespace (or a path separator) would produce an unparsable file.
fn validate(name: []const u8) !void {
    if (std.mem.indexOfAny(u8, name, " \t\r\n") != null or std.mem.indexOfScalar(u8, name, '/') != null) {
        common.failExit("Invalid module name \"{s}\": use a single token without spaces or '/'", .{name});
    }
}
