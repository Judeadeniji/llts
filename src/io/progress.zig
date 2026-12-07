const std = @import("std");
const out = @import("out.zig");
const color = @import("color.zig");

const tick_ns: u64 = 50 * std.time.ns_per_ms;
const name_width: usize = 11;
const max_stages: usize = 8;

const StageRecord = struct {
    name: []const u8,
    ns: u64,
};

/// Optional stage reporter for `llts build` / `llts run` / `llts emit-zig`.
/// Library and test callers leave `enabled` false (or pass null) so stderr stays quiet.
pub const Progress = struct {
    enabled: bool = false,
    /// Final summary verb: "built", "ran", "emitted".
    summary: []const u8 = "done",
    /// Source path shown in the header (basename only).
    path: ?[]const u8 = null,
    total_timer: ?std.time.Timer = null,
    stage_timer: ?std.time.Timer = null,
    current: ?[]const u8 = null,
    /// True when a live timer line is open on a TTY (no trailing newline yet).
    live_open: bool = false,
    /// Skip the `✓ stage` line (used for `running` — only `✓ ran in` should remain).
    suppress_stage_line: bool = false,
    header_printed: bool = false,
    /// 0 = running, 1 = stop. `Futex` waits on the raw value so `stopTicker`
    /// can wake a sleeping ticker instead of waiting out the full tick.
    ticker_stop: std.atomic.Value(u32) = .init(1),
    ticker: ?std.Thread = null,
    /// Stable name for the ticker thread (not mutated until after join).
    ticker_name: []const u8 = "",
    /// Completed compile stages (for collapse on `running`).
    stages: [max_stages]StageRecord = undefined,
    stage_count: usize = 0,
    collapsed: bool = false,
    program_output_seen: bool = false,

    pub fn interactive(self: *const Progress) bool {
        _ = self;
        // Live in-place timers need a real TTY; skip in CI/pipes/tests even if color is forced.
        return color.enabled() and std.posix.isatty(std.posix.STDERR_FILENO);
    }

    fn ensureHeader(self: *Progress) void {
        if (self.header_printed) return;
        self.header_printed = true;
        if (self.total_timer == null) {
            self.total_timer = std.time.Timer.start() catch null;
        }
        const bold = color.paint(color.bold);
        const dim = color.paint(color.dim);
        const r = color.r();
        if (self.path) |p| {
            const base = std.fs.path.basename(p);
            out.printStderr("{s}llts{s} {s}·{s} {s}\n", .{ bold, r, dim, r, base });
        } else {
            out.printStderr("{s}llts{s}\n", .{ bold, r });
        }
    }

    fn renderLive(self: *Progress, ns: u64) void {
        var dur_buf: [32]u8 = undefined;
        const dur = formatDuration(&dur_buf, ns) catch return;
        var pad: [16]u8 = undefined;
        const pad_len = if (self.ticker_name.len < name_width) name_width - self.ticker_name.len else 0;
        @memset(pad[0..pad_len], ' ');
        const dim = color.paint(color.dim);
        const r = color.r();
        out.writeStderr("\r\x1b[2K");
        out.printStderr("  {s}…{s} {s}{s} {s}{s}{s}", .{ dim, r, self.ticker_name, pad[0..pad_len], dim, dur, r });
    }

    fn tickerLoop(self: *Progress, timer_opt: ?std.time.Timer) void {
        // The ticker reads its own copy: `Timer.read` mutates `previous`, so
        // sharing the stage timer would race with `end()`'s final read.
        var timer = timer_opt;
        while (true) {
            // Interruptible sleep: wakes immediately on `stopTicker`, otherwise
            // refreshes the live line once per tick.
            std.Thread.Futex.timedWait(&self.ticker_stop, 0, tick_ns) catch {};
            if (self.ticker_stop.load(.acquire) != 0) return;
            const ns = if (timer) |*t| t.read() else 0;
            self.renderLive(ns);
        }
    }

    fn stopTicker(self: *Progress) void {
        self.ticker_stop.store(1, .release);
        std.Thread.Futex.wake(&self.ticker_stop, 1);
        if (self.ticker) |t| {
            t.join();
            self.ticker = null;
        }
    }

    fn startLive(self: *Progress, name: []const u8) void {
        self.stopTicker();
        self.ticker_name = name;
        self.ticker_stop.store(0, .release);
        self.live_open = true;
        self.renderLive(0);
        self.ticker = std.Thread.spawn(.{}, tickerLoop, .{ self, self.stage_timer }) catch null;
    }

    fn recordStage(self: *Progress, name: []const u8, ns: u64) void {
        if (self.stage_count >= max_stages) return;
        self.stages[self.stage_count] = .{ .name = name, .ns = ns };
        self.stage_count += 1;
    }

    /// Replace printed ✓ stage rows with one `✓ compiled` summary (TTY only).
    fn collapseCompileStages(self: *Progress) void {
        if (self.collapsed or self.stage_count == 0) return;
        if (!self.interactive()) return;

        const n = self.stage_count;
        out.printStderr("\x1b[{d}A", .{n});
        out.writeStderr("\x1b[0J");
        printCompiledLine(self.stages[0..self.stage_count]);
        self.collapsed = true;
    }

    /// Start a stage. On a TTY, shows a live elapsed timer from 0 that ticks in place.
    pub fn begin(self: *Progress, name: []const u8) void {
        if (!self.enabled) return;
        self.ensureHeader();
        const is_running = std.mem.eql(u8, name, "running");
        if (is_running) self.collapseCompileStages();
        self.current = name;
        self.live_open = false;
        self.suppress_stage_line = is_running;
        self.stage_timer = std.time.Timer.start() catch null;
        if (self.interactive()) self.startLive(name);
    }

    /// Same as `begin` — kept for call sites that mark a long native stage.
    pub fn beginWaiting(self: *Progress, name: []const u8) void {
        self.begin(name);
    }

    /// Clear the live `… running` line when the program starts writing
    /// stdout/stderr, so program output is not glued onto the timer.
    pub fn noteProgramOutput(self: *Progress) void {
        if (!self.enabled) return;
        self.stopTicker();
        if (self.live_open) {
            out.writeStderr("\r\x1b[2K");
            self.live_open = false;
        }
        self.suppress_stage_line = true;
        if (!self.program_output_seen) {
            out.writeStderr("\n");
            self.program_output_seen = true;
        }
    }

    /// Finish the current stage and print its final duration with a checkmark.
    /// The `running` stage stays silent — only `done()` (`✓ ran in`) reports it.
    pub fn end(self: *Progress) void {
        if (!self.enabled) return;
        const name = self.current orelse return;
        // Measure before joining the ticker: the join is reporting overhead,
        // not part of the stage, and used to floor every stage at one tick
        // (50ms) on a TTY.
        const ns = if (self.stage_timer) |*t| t.read() else 0;
        self.stage_timer = null;
        self.current = null;
        self.stopTicker();
        const skip = self.suppress_stage_line or std.mem.eql(u8, name, "running");
        self.suppress_stage_line = false;
        if (self.live_open) {
            out.writeStderr("\r\x1b[2K");
            self.live_open = false;
        }
        if (!skip) {
            self.recordStage(name, ns);
            printStageLine(name, ns);
        }
    }

    /// Print the final summary (`✓ built in 12.3ms`). Ends an open stage first.
    pub fn done(self: *Progress) void {
        if (!self.enabled) return;
        if (self.current != null) self.end();
        if (self.program_output_seen) out.writeStderr("\n");
        const ns = if (self.total_timer) |*t| t.read() else 0;
        var dur_buf: [32]u8 = undefined;
        const dur = formatDuration(&dur_buf, ns) catch return;
        const g = color.paint(color.green);
        const bold = color.paint(color.bold);
        const dim = color.paint(color.dim);
        const r = color.r();
        out.printStderr("{s}✓{s} {s}{s}{s} {s}in {s}{s}\n", .{ g, r, bold, self.summary, r, dim, dur, r });
    }
};

/// Format a duration for progress lines: ns / µs / ms / s.
pub fn formatDuration(buf: []u8, ns: u64) error{NoSpaceLeft}![]const u8 {
    if (ns < 1_000) {
        return std.fmt.bufPrint(buf, "{d}ns", .{ns});
    }
    if (ns < 1_000_000) {
        return std.fmt.bufPrint(buf, "{d}µs", .{ns / 1_000});
    }
    if (ns < 1_000_000_000) {
        const tenths = ns / 100_000;
        if (tenths % 10 == 0) {
            return std.fmt.bufPrint(buf, "{d}ms", .{tenths / 10});
        }
        return std.fmt.bufPrint(buf, "{d}.{d}ms", .{ tenths / 10, tenths % 10 });
    }
    const hundredths = ns / 10_000_000;
    if (hundredths % 100 == 0) {
        return std.fmt.bufPrint(buf, "{d}s", .{hundredths / 100});
    }
    if (hundredths % 10 == 0) {
        return std.fmt.bufPrint(buf, "{d}.{d}s", .{ hundredths / 100, (hundredths / 10) % 10 });
    }
    return std.fmt.bufPrint(buf, "{d}.{d:0>2}s", .{ hundredths / 100, hundredths % 100 });
}

fn shortStageName(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "scanning")) return "scan";
    if (std.mem.eql(u8, name, "parsing")) return "parse";
    if (std.mem.eql(u8, name, "analyzing")) return "analyze";
    if (std.mem.eql(u8, name, "emitting")) return "emit";
    if (std.mem.eql(u8, name, "compiling")) return "compile";
    return name;
}

/// Build the parenthetical breakdown: `scan 1ms · parse 2ms`.
fn formatCompiledBreakdown(buf: []u8, stages: []const StageRecord) error{NoSpaceLeft}![]const u8 {
    var pos: usize = 0;
    for (stages, 0..) |stage, i| {
        if (i != 0) {
            const sep = " · ";
            if (pos + sep.len > buf.len) return error.NoSpaceLeft;
            @memcpy(buf[pos..][0..sep.len], sep);
            pos += sep.len;
        }
        var dur_buf: [32]u8 = undefined;
        const dur = try formatDuration(&dur_buf, stage.ns);
        const piece = try std.fmt.bufPrint(buf[pos..], "{s} {s}", .{ shortStageName(stage.name), dur });
        pos += piece.len;
    }
    return buf[0..pos];
}

fn printStageLine(name: []const u8, ns: u64) void {
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, ns) catch return;
    var pad: [16]u8 = undefined;
    const pad_len = if (name.len < name_width) name_width - name.len else 0;
    @memset(pad[0..pad_len], ' ');
    const g = color.paint(color.green);
    const dim = color.paint(color.dim);
    const r = color.r();
    out.printStderr("  {s}✓{s} {s}{s} {s}{s}{s}\n", .{ g, r, name, pad[0..pad_len], dim, dur, r });
}

fn printCompiledLine(stages: []const StageRecord) void {
    var total: u64 = 0;
    for (stages) |s| total += s.ns;

    var total_buf: [32]u8 = undefined;
    const total_dur = formatDuration(&total_buf, total) catch return;

    var breakdown_buf: [256]u8 = undefined;
    const breakdown = formatCompiledBreakdown(&breakdown_buf, stages) catch return;

    const compiled = "compiled";
    var pad: [16]u8 = undefined;
    const pad_len = if (compiled.len < name_width) name_width - compiled.len else 0;
    @memset(pad[0..pad_len], ' ');

    const g = color.paint(color.green);
    const dim = color.paint(color.dim);
    const r = color.r();
    out.printStderr("  {s}✓{s} {s}{s} {s}{s}{s}  {s}({s}){s}\n", .{
        g,         r,
        compiled,  pad[0..pad_len],
        dim,       total_dur,
        r,         dim,
        breakdown, r,
    });
}

test "formatDuration scales" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("500ns", try formatDuration(&buf, 500));
    try std.testing.expectEqualStrings("12µs", try formatDuration(&buf, 12_000));
    try std.testing.expectEqualStrings("1.5ms", try formatDuration(&buf, 1_500_000));
    try std.testing.expectEqualStrings("45ms", try formatDuration(&buf, 45_000_000));
    try std.testing.expectEqualStrings("2.5s", try formatDuration(&buf, 2_500_000_000));
    try std.testing.expectEqualStrings("2.05s", try formatDuration(&buf, 2_050_000_000));
    try std.testing.expectEqualStrings("3s", try formatDuration(&buf, 3_000_000_000));
}

test "shortStageName maps gerunds" {
    try std.testing.expectEqualStrings("scan", shortStageName("scanning"));
    try std.testing.expectEqualStrings("parse", shortStageName("parsing"));
    try std.testing.expectEqualStrings("analyze", shortStageName("analyzing"));
    try std.testing.expectEqualStrings("emit", shortStageName("emitting"));
    try std.testing.expectEqualStrings("compile", shortStageName("compiling"));
}

test "formatCompiledBreakdown joins stages" {
    const stages = [_]StageRecord{
        .{ .name = "scanning", .ns = 800_000 },
        .{ .name = "parsing", .ns = 2_100_000 },
        .{ .name = "compiling", .ns = 890_000_000 },
    };
    var buf: [128]u8 = undefined;
    const got = try formatCompiledBreakdown(&buf, &stages);
    try std.testing.expectEqualStrings("scan 800µs · parse 2.1ms · compile 890ms", got);
}

test "Progress quiet when disabled" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    out.captureStderr(&sink, std.testing.allocator);
    defer out.captureStderr(null, std.testing.allocator);

    var p: Progress = .{ .enabled = false };
    p.begin("scanning");
    p.end();
    p.done();
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
}

test "Progress emits header, stages, and summary" {
    color.setEnabled(false);
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    out.captureStderr(&sink, std.testing.allocator);
    defer out.captureStderr(null, std.testing.allocator);

    var p: Progress = .{
        .enabled = true,
        .summary = "built",
        .path = "src/main.lls",
    };
    p.begin("scanning");
    p.end();
    p.beginWaiting("compiling"); // non-interactive: no live timer
    p.end();
    p.done();

    try std.testing.expect(std.mem.indexOf(u8, sink.items, "llts") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "main.lls") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "scanning") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "compiling") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "built in") != null);
    // No live timer chatter when color/TTY is off.
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "…") == null);
}

test "Progress running stage only reports ran summary" {
    color.setEnabled(false);
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    out.captureStderr(&sink, std.testing.allocator);
    defer out.captureStderr(null, std.testing.allocator);

    var p: Progress = .{
        .enabled = true,
        .summary = "ran",
        .path = "app.lls",
    };
    p.begin("emitting");
    p.end();
    p.beginWaiting("running");
    p.noteProgramOutput();
    p.end();
    p.done();

    try std.testing.expect(std.mem.indexOf(u8, sink.items, "emitting") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "ran in") != null);
    // No completed `✓ running` row — only the final summary.
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "running") == null);
    // Non-interactive: stages stay expanded (no collapse).
    try std.testing.expect(std.mem.indexOf(u8, sink.items, "compiled") == null);
    const emit_end = std.mem.indexOf(u8, sink.items, "emitting").?;
    const after_emit = sink.items[emit_end..];
    // After the stage line there is a blank line (from noteProgramOutput) before done's blank.
    try std.testing.expect(std.mem.indexOf(u8, after_emit, "\n\n") != null);
}

test "Progress frames program output with blank lines" {
    color.setEnabled(false);
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    out.captureStderr(&sink, std.testing.allocator);
    defer out.captureStderr(null, std.testing.allocator);

    var p: Progress = .{
        .enabled = true,
        .summary = "ran",
        .path = "hi.lls",
    };
    p.begin("compiling");
    p.end();
    p.begin("running");
    p.noteProgramOutput();
    p.end();
    p.done();

    try std.testing.expect(std.mem.indexOf(u8, sink.items, "ran in") != null);
    // noteProgramOutput + done each insert a blank line → at least two `\n\n` pairs.
    var blank_pairs: usize = 0;
    var i: usize = 0;
    while (i + 1 < sink.items.len) : (i += 1) {
        if (sink.items[i] == '\n' and sink.items[i + 1] == '\n') blank_pairs += 1;
    }
    try std.testing.expect(blank_pairs >= 2);
}
