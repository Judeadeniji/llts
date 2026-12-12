//! LLTS shadow call stack and trap-frame formatting for native programs.
//!
//! Runtime traps show `at fn (file:line:col)` for every active LLTS call.
//! Native code runs on Zig's real call stack, which knows nothing about LLTS
//! names or source locations, so this module mirrors LLTS calls in a fixed
//! array. LLTS owns the failure report end to end: Zig panics and Zig error
//! traces are never user-visible.
//!
//! Emitted functions push on entry and pop on exit (`Context.enterFunction` /
//! `Context.leaveFunction`); debug builds update the innermost frame at
//! statement boundaries (`Context.setSite`). Traps still return
//! `error.RuntimeError` internally as the unwind signal — the emitted `main`
//! glue is the single sink and exits 1 after the trace has been printed.

const std = @import("std");

/// Maximum captured frames. Deeper calls still run, but traces stop here.
pub const MAX_FRAMES: usize = 256;

pub const Site = struct {
    func_name: []const u8 = "<anonymous>",
    file: []const u8 = "",
    line: u32 = 0,
    column: u32 = 0,
};

pub const Frame = Site;

/// Format one frame as `    at name (file:line:col)\n`, or `?:?` while the
/// location is unknown. The location is unknown in release builds, which omit
/// line updates.
pub fn formatFrame(buf: []u8, frame: Site) []const u8 {
    const file = if (frame.file.len > 0) frame.file else "<anonymous>";
    return if (frame.line > 0)
        std.fmt.bufPrint(buf, "    at {s} ({s}:{d}:{d})\n", .{ frame.func_name, file, frame.line, frame.column }) catch buf[0..0]
    else
        std.fmt.bufPrint(buf, "    at {s} ({s}:?:?)\n", .{ frame.func_name, file }) catch buf[0..0];
}

pub const ShadowStack = struct {
    site_ids: [MAX_FRAMES]u32 = undefined,
    count: usize = 0,
    table: []const Site = &.{},

    pub fn setSites(self: *ShadowStack, table: []const Site) void {
        self.table = table;
    }

    /// Record a call using its static function-entry site.
    pub inline fn push(self: *ShadowStack, site_id: u32) error{StackOverflow}!void {
        if (self.count >= MAX_FRAMES) return error.StackOverflow;
        self.site_ids[self.count] = site_id;
        self.count += 1;
    }

    pub inline fn pop(self: *ShadowStack) void {
        if (self.count > 0) self.count -= 1;
    }

    /// Move the innermost frame to a static source site.
    pub inline fn setSite(self: *ShadowStack, site_id: u32) void {
        if (self.count == 0) return;
        self.site_ids[self.count - 1] = site_id;
    }

    pub fn current(self: *const ShadowStack) Site {
        if (self.count == 0) return .{};
        return self.site(self.site_ids[self.count - 1]);
    }

    pub fn site(self: *const ShadowStack, site_id: u32) Site {
        const index: usize = @intCast(site_id);
        return if (index < self.table.len) self.table[index] else .{};
    }
};

/// The active context's shadow stack (the runtime is single-threaded). Set by
/// `Context.activate`; the trap path reads it even from ctx-less op helpers.
pub threadlocal var active: ?*ShadowStack = null;

fn siteAt(skip: u32) ?Site {
    const stack = active orelse return null;
    if (stack.count == 0) return null;
    if (skip + 1 > stack.count) return null;
    return stack.site(stack.site_ids[stack.count - 1 - skip]);
}

/// C ABI accessors used by `std/test` to report the caller's source position.
/// `skip == 0` is the innermost frame; `skip == 1` is its caller. Release
/// builds omit `setSite`, so the line is 0 and only the message is printed.
pub export fn llts_site_file_ptr(skip: u32) ?[*]const u8 {
    const site = siteAt(skip) orelse return null;
    if (site.file.len == 0) return null;
    return site.file.ptr;
}

pub export fn llts_site_file_len(skip: u32) usize {
    const site = siteAt(skip) orelse return 0;
    return site.file.len;
}

pub export fn llts_site_line(skip: u32) u32 {
    const site = siteAt(skip) orelse return 0;
    return site.line;
}

/// Print the active trace innermost-first.
pub fn printActive(sink: *const fn ([]const u8) void) void {
    const stack = active orelse return;
    var buf: [320]u8 = undefined;
    var i: usize = stack.count;
    while (i > 0) {
        i -= 1;
        const line = formatFrame(&buf, stack.site(stack.site_ids[i]));
        if (line.len > 0) sink(line);
    }
}
