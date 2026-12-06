//! Execution context — the memory model and call stack for emitted code.
//!
//! Two bump arenas hand out pointer-stable storage (emitted code keeps raw
//! slices/pointers across calls, so backing memory never moves):
//!   * `frame`    — per-call-frame scratch; rewound by `leaveFrame`.
//!   * `immortal` — program-lifetime values (escaping boxes and closure
//!     environments); never rewound.
//!
//! Each arena allocates nothing at init and starts with a single page on the
//! first allocation. It grows by appending chunks (geometric, capped at
//! `DEFAULT_MAX_CHUNK_CAPACITY` per chunk). There is no total cap: only the
//! backing allocator's failure (and, eventually, the OS) stops it. Rewinding a
//! frame releases the chunks above its watermark and keeps at most one spare
//! chunk for immediate reuse, so a loop that allocates transiently does not
//! ratchet the resident set.
//!
//! The same context owns the LLTS shadow call stack used for trap
//! diagnostics: emitted functions use `enterFunction` / `leaveFunction`
//! around their body and `setSite` at statement boundaries (debug builds).
//! That is what lets the runtime print `at fn (file:line:col)` traces instead
//! of relying on Zig's panic or error-return traces.

const std = @import("std");
const io = @import("io.zig");
const trace = @import("trace.zig");

/// Default initial frame chunk: one page. This is a starting size, not a cap.
pub const DEFAULT_FRAME_CAPACITY: usize = 4 * 1024;
/// Default initial immortal chunk: one page. This is a starting size, not a cap.
pub const DEFAULT_IMMORTAL_CAPACITY: usize = 4 * 1024;
/// Chunks grow geometrically up to this size; larger requests get their own
/// chunk. 0 disables the per-chunk cap.
pub const DEFAULT_MAX_CHUNK_CAPACITY: usize = 64 * 1024;

/// A chunked bump arena. Pointers handed out remain valid as long as the
/// chunk lives; growing the arena appends a new chunk and never moves old
/// storage.
const Arena = struct {
    const Chunk = struct {
        /// Owned allocation; `base` points somewhere inside it.
        raw: []u8,
        /// Aligned start of the usable region.
        base: []u8,
    };

    /// A position in the arena. `chunk == NO_CHUNK` means "empty arena".
    const Mark = struct {
        chunk: usize,
        offset: usize,
    };

    const NO_CHUNK: usize = std.math.maxInt(usize);

    allocator: std.mem.Allocator,
    chunks: std.ArrayList(Chunk) = .empty,
    /// One freed chunk kept for the next iteration that spills out of the
    /// current chunk. More than one is not worth the retained memory.
    spare: ?Chunk = null,
    initial_chunk: usize,
    max_chunk: usize,
    /// Hot fields for the newest chunk, cached directly in the arena. Reading
    /// them here avoids chasing a pointer into `chunks` on every allocation;
    /// they are refreshed whenever the chunk list changes.
    cur_base: []u8 = &.{},
    cur_used: usize = 0,
    cur_index: usize = NO_CHUNK,
    /// Bytes currently owned (chunks + spare). Peak is monotonic.
    committed_bytes: usize = 0,
    peak_bytes: usize = 0,

    fn init(allocator: std.mem.Allocator, initial_chunk: usize, max_chunk: usize) Arena {
        return .{
            .allocator = allocator,
            .initial_chunk = initial_chunk,
            .max_chunk = max_chunk,
        };
    }

    fn deinit(self: *Arena) void {
        for (self.chunks.items) |chunk| self.allocator.free(chunk.raw);
        if (self.spare) |chunk| self.allocator.free(chunk.raw);
        self.chunks.deinit(self.allocator);
        self.* = undefined;
    }

    /// Point the cached hot fields at the newest chunk. Callers set
    /// `cur_used` themselves, since a rewind and a fresh chunk start from
    /// different offsets.
    fn refreshCurrent(self: *Arena) void {
        const n = self.chunks.items.len;
        if (n == 0) {
            self.cur_index = NO_CHUNK;
            self.cur_base = &.{};
        } else {
            self.cur_index = n - 1;
            self.cur_base = self.chunks.items[n - 1].base;
        }
    }

    inline fn mark(self: *const Arena) Mark {
        return .{ .chunk = self.cur_index, .offset = self.cur_used };
    }

    /// Common case: the mark is in the newest chunk, so rewinding is a single
    /// store. Anything else (released chunks, empty watermark) goes through
    /// `releaseSlow`.
    inline fn rewindFast(self: *Arena, m: Mark) bool {
        if (m.chunk == NO_CHUNK or m.chunk != self.cur_index) return false;
        self.cur_used = m.offset;
        return true;
    }

    /// Rewind to `m`, releasing every chunk above it. The chunk containing the
    /// mark stays alive (an outer mark can never be above an inner one).
    fn releaseSlow(self: *Arena, m: Mark) void {
        if (m.chunk == NO_CHUNK) {
            // Empty watermark (e.g. a loop that is the first allocator in its
            // function). Keep one small base chunk zeroed for immediate reuse;
            // freeing it here would turn every iteration into malloc/free.
            // A one-off huge chunk is returned instead of retained.
            while (self.chunks.items.len > 1) {
                const chunk = self.chunks.pop().?;
                self.allocator.free(chunk.raw);
                self.committed_bytes -= chunk.raw.len;
            }
            if (self.chunks.items.len == 1) {
                const base = &self.chunks.items[0];
                if (self.max_chunk != 0 and base.raw.len > self.max_chunk) {
                    self.allocator.free(base.raw);
                    self.committed_bytes -= base.raw.len;
                    self.chunks.items.len = 0;
                }
            }
            self.cur_used = 0;
            self.refreshCurrent();
            return;
        }

        const keep: usize = m.chunk + 1;
        if (keep > self.chunks.items.len) {
            // Stale or foreign mark; fall back to a full reset rather than
            // corrupting the arena.
            self.releaseSlow(.{ .chunk = NO_CHUNK, .offset = 0 });
            return;
        }

        while (self.chunks.items.len > keep) {
            const chunk = self.chunks.pop().?;
            // Keep at most one chunk for the next iteration; anything larger
            // than the growth ceiling is not worth holding.
            if (self.spare == null and (self.max_chunk == 0 or chunk.raw.len <= self.max_chunk)) {
                self.spare = chunk;
                continue;
            }
            self.allocator.free(chunk.raw);
            self.committed_bytes -= chunk.raw.len;
        }
        self.cur_used = m.offset;
        self.refreshCurrent();
    }

    /// Byte offset of the next `align`-aligned address at or after `used`.
    /// Alignment is measured from the real address, not from the offset: chunk
    /// bases have mixed alignment because each one was sized for the request
    /// that created it.
    fn alignedOffset(base: []const u8, used: usize, alignment: usize) usize {
        const addr = @intFromPtr(base.ptr);
        return std.mem.alignForward(usize, addr + used, alignment) - addr;
    }

    /// A dangling pointer aligned for `alignment`. Zero-length allocations do
    /// not touch memory, but their pointer must still satisfy the caller's
    /// `@alignCast` (e.g. `allocArray(0, elem_size, elem_align)`); an empty
    /// literal is only alignment 1. Zig's allocator uses the same trick.
    fn emptyPtr(alignment: usize) [*]u8 {
        const a = if (alignment == 0) 1 else alignment;
        return @ptrFromInt(std.mem.alignBackward(usize, std.math.maxInt(usize), a));
    }

    /// Inlineable common case: the request fits in the newest chunk.
    ///
    /// Returns a pointer, not a slice: the caller slices it with its own
    /// `len`. Keeping the length out of the returned value lets LLVM see a
    /// constant length across the fast/slow join, which is what allows a
    /// `cloneBytes` of a literal to fold into stores instead of a `memcpy`
    /// call on every loop iteration.
    inline fn allocFast(self: *Arena, len: usize, alignment: usize) ?[*]u8 {
        const a = if (alignment == 0) 1 else alignment;
        if (len == 0) return emptyPtr(a);
        const base = self.cur_base;
        if (base.len == 0) return null;
        const start = alignedOffset(base, self.cur_used, a);
        if (start > base.len or len > base.len - start) return null;
        self.cur_used = start + len;
        return base[start..].ptr;
    }

    fn allocSlow(self: *Arena, len: usize, alignment: usize) error{OutOfMemory}![*]u8 {
        const a = if (alignment == 0) 1 else alignment;
        if (len == 0) return emptyPtr(a);
        try self.grow(len, a);
        const base = self.cur_base;
        const start = alignedOffset(base, self.cur_used, a);
        self.cur_used = start + len;
        return base[start..].ptr;
    }

    fn grow(self: *Arena, len: usize, alignment: usize) error{OutOfMemory}!void {
        // Raw bytes needed so that an `alignment`-aligned base can still hold
        // `len` bytes (worst-case leading padding is `alignment - 1`).
        const need = std.math.add(usize, len, alignment - 1) catch return error.OutOfMemory;

        // Grow geometrically from the previous chunk, but never below the
        // initial chunk or the request, and never above the per-chunk ceiling.
        const prev_cap = self.cur_base.len;
        var target = @max(@max(self.initial_chunk, len), prev_cap *| 2);
        if (self.max_chunk != 0 and target > self.max_chunk) {
            target = @max(self.max_chunk, len);
        }
        var cap = std.math.ceilPowerOfTwo(usize, @max(target, 1)) catch target;
        if (cap < target) cap = target;

        // Reuse the cached chunk when its backing store can satisfy the
        // request. Re-derive `base` because this request may need stronger
        // alignment than the one that created the chunk.
        if (self.spare) |spare| {
            if (spare.raw.len >= need) {
                self.spare = null;
                var chunk = spare;
                const off = std.mem.alignForward(usize, @intFromPtr(chunk.raw.ptr), alignment) - @intFromPtr(chunk.raw.ptr);
                chunk.base = chunk.raw[off..];
                self.chunks.append(self.allocator, chunk) catch {
                    self.allocator.free(chunk.raw);
                    self.committed_bytes -= chunk.raw.len;
                    return error.OutOfMemory;
                };
                self.refreshCurrent();
                self.cur_used = 0;
                return;
            }
        }

        const raw_len = std.math.add(usize, cap, alignment - 1) catch return error.OutOfMemory;
        const raw = try self.allocator.alloc(u8, raw_len);
        errdefer self.allocator.free(raw);

        const off = std.mem.alignForward(usize, @intFromPtr(raw.ptr), alignment) - @intFromPtr(raw.ptr);
        const base = raw[off..];
        try self.chunks.append(self.allocator, .{ .raw = raw, .base = base });
        self.refreshCurrent();
        self.cur_used = 0;

        self.committed_bytes += raw_len;
        if (self.committed_bytes > self.peak_bytes) self.peak_bytes = self.committed_bytes;
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    frame: Arena,
    immortal: Arena,
    /// LLTS call frames for trap stack traces.
    trace_stack: trace.ShadowStack = .{},

    pub const Options = struct {
        allocator: ?std.mem.Allocator = null,
        /// Initial frame chunk size. This is not a cap; the arena grows.
        frame_capacity: usize = DEFAULT_FRAME_CAPACITY,
        /// Initial immortal chunk size. This is not a cap; the arena grows.
        immortal_capacity: usize = DEFAULT_IMMORTAL_CAPACITY,
        /// Per-chunk growth ceiling. 0 means "no ceiling".
        max_chunk_capacity: usize = DEFAULT_MAX_CHUNK_CAPACITY,
    };

    /// Watermark saved by `enterFrame`; only the frame arena rewinds.
    pub const FrameMark = Arena.Mark;

    pub const FunctionMark = FrameMark;

    pub const MemoryStats = struct {
        frame_committed: usize,
        frame_peak: usize,
        immortal_committed: usize,
        immortal_peak: usize,
    };

    pub fn init(opts: Options) error{OutOfMemory}!Context {
        const alloc = opts.allocator orelse std.heap.page_allocator;
        return .{
            .allocator = alloc,
            .frame = Arena.init(alloc, opts.frame_capacity, opts.max_chunk_capacity),
            .immortal = Arena.init(alloc, opts.immortal_capacity, opts.max_chunk_capacity),
        };
    }

    pub fn deinit(self: *Context) void {
        self.deactivate();
        self.frame.deinit();
        self.immortal.deinit();
        self.* = undefined;
    }

    /// Register this context as the active one for trap diagnostics. The
    /// emitted `main` glue calls this immediately after `init` — the address
    /// cannot be taken inside `init` because the returned Context is still a
    /// local copy there.
    pub fn activate(self: *Context) void {
        trace.active = &self.trace_stack;
    }

    pub fn deactivate(self: *Context) void {
        if (trace.active == &self.trace_stack) trace.active = null;
    }

    pub fn stats(self: *const Context) MemoryStats {
        return .{
            .frame_committed = self.frame.committed_bytes,
            .frame_peak = self.frame.peak_bytes,
            .immortal_committed = self.immortal.committed_bytes,
            .immortal_peak = self.immortal.peak_bytes,
        };
    }

    // --- Call frames --------------------------------------------------------

    pub fn setTraceSites(self: *Context, sites: []const trace.Site) void {
        self.trace_stack.setSites(sites);
    }

    /// Prologue: watermark + compact shadow-stack site push. Traps when the
    /// call-depth cap is hit (`TooManyFrames`, one clear message).
    pub inline fn enterFunction(self: *Context, entry_site: u32) error{RuntimeError}!FunctionMark {
        const frame = self.enterFrame();
        self.trace_stack.push(entry_site) catch {
            self.leaveFrame(frame);
            return io.fail("Maximum call stack depth exceeded ({d} frames)", .{trace.MAX_FRAMES});
        };
        return frame;
    }

    /// Epilogue: mirror of `enterFunction`; safe on every exit path.
    pub inline fn leaveFunction(self: *Context, mark: FunctionMark) void {
        self.trace_stack.pop();
        self.leaveFrame(mark);
    }

    /// Keep the innermost frame's location current. Release builds omit these
    /// calls.
    pub fn setSite(self: *Context, site_id: u32) void {
        self.trace_stack.setSite(site_id);
    }

    // --- Frame watermarks ---------------------------------------------------

    /// Save the current frame watermark before entering a new call frame.
    pub inline fn enterFrame(self: *Context) FrameMark {
        return self.frame.mark();
    }

    /// Rewind the frame arena on function exit. The immortal arena is
    /// append-only for the life of the program and is never touched here.
    /// The common "mark is in the newest chunk" case is a single store.
    pub inline fn leaveFrame(self: *Context, mark: FrameMark) void {
        if (self.frame.rewindFast(mark)) return;
        self.frame.releaseSlow(mark);
    }

    /// Bump-allocate `len` bytes with `alignment` in the frame arena.
    ///
    /// The slice is built here, after the fast/slow join, so its length stays
    /// a compile-time constant at inlined call sites.
    pub inline fn allocFrame(self: *Context, len: usize, alignment: usize) error{OutOfMemory}![]u8 {
        const ptr = self.frame.allocFast(len, alignment) orelse
            try self.frame.allocSlow(len, alignment);
        return ptr[0..len];
    }

    /// Bump-allocate `len` bytes with `alignment` in the immortal arena.
    pub inline fn allocImmortal(self: *Context, len: usize, alignment: usize) error{OutOfMemory}![]u8 {
        const ptr = self.immortal.allocFast(len, alignment) orelse
            try self.immortal.allocSlow(len, alignment);
        return ptr[0..len];
    }
};

/// Process exit for emitted `main` glue (re-exported at the runtime root).
pub const exitProcess = io.exitProcess;
