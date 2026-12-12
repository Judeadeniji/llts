//! Typed channels for Go-style CSP (Phase 3).
//!
//! A channel is a bounded queue of fixed-size elements. Blocking send/recv
//! spin with yield; signaling is done by storing state and broadcasting via
//! the atomic lock. Simpler than condvars but correct.
const std = @import("std");

const allocator = std.heap.c_allocator;

pub const Channel = struct {
    elem_size: usize,
    capacity: usize,
    buf: []u8,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    closed: bool = false,
    lock: std.atomic.Value(u32) = .init(0),
};

fn acquire(ch: *Channel) void {
    while (ch.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.Thread.yield() catch {};
    }
}

fn release(ch: *Channel) void {
    ch.lock.store(0, .release);
}

pub fn create(elem_size: usize, capacity: usize) ?*Channel {
    const cap = if (capacity == 0) @as(usize, 1) else capacity;
    const ch = allocator.create(Channel) catch return null;
    const buf = allocator.alloc(u8, cap * elem_size) catch {
        allocator.destroy(ch);
        return null;
    };
    ch.* = .{ .elem_size = elem_size, .capacity = cap, .buf = buf };
    return ch;
}

pub fn destroy(ch: *Channel) void {
    allocator.free(ch.buf);
    allocator.destroy(ch);
}

fn slotPtr(ch: *Channel, index: usize) [*]u8 {
    return ch.buf.ptr + index * ch.elem_size;
}

pub fn send(ch: *Channel, data: [*]const u8) bool {
    while (true) {
        acquire(ch);
        if (ch.closed) {
            release(ch);
            return false;
        }
        if (ch.count < ch.capacity) {
            @memcpy(slotPtr(ch, ch.tail)[0..ch.elem_size], data[0..ch.elem_size]);
            ch.tail = (ch.tail + 1) % ch.capacity;
            ch.count += 1;
            release(ch);
            return true;
        }
        release(ch);
        std.Thread.yield() catch {};
    }
}

pub fn recv(ch: *Channel, out: [*]u8) bool {
    while (true) {
        acquire(ch);
        if (ch.count > 0) {
            @memcpy(out[0..ch.elem_size], slotPtr(ch, ch.head)[0..ch.elem_size]);
            ch.head = (ch.head + 1) % ch.capacity;
            ch.count -= 1;
            release(ch);
            return true;
        }
        if (ch.closed) {
            release(ch);
            return false;
        }
        release(ch);
        std.Thread.yield() catch {};
    }
}

pub fn trySend(ch: *Channel, data: [*]const u8) bool {
    acquire(ch);
    defer release(ch);
    if (ch.closed or ch.count == ch.capacity) return false;
    @memcpy(slotPtr(ch, ch.tail)[0..ch.elem_size], data[0..ch.elem_size]);
    ch.tail = (ch.tail + 1) % ch.capacity;
    ch.count += 1;
    return true;
}

pub fn tryRecv(ch: *Channel, out: [*]u8) bool {
    acquire(ch);
    defer release(ch);
    if (ch.count == 0) return false;
    @memcpy(out[0..ch.elem_size], slotPtr(ch, ch.head)[0..ch.elem_size]);
    ch.head = (ch.head + 1) % ch.capacity;
    ch.count -= 1;
    return true;
}

pub fn close(ch: *Channel) void {
    acquire(ch);
    ch.closed = true;
    release(ch);
}

const io_mod = @import("io.zig");

pub export fn llts_chan_create(elem_size: usize, capacity: usize) *u8 {
    const ch = create(elem_size, capacity) orelse {
        _ = io_mod.failMsg("channel alloc failed") catch {};
        io_mod.exitProcess(1);
        unreachable;
    };
    return @ptrCast(ch);
}

pub export fn llts_chan_destroy(ch: *u8) void {
    destroy(@ptrCast(@alignCast(ch)));
}

pub export fn llts_chan_send(ch: *u8, data: *u8) i64 {
    const c: *Channel = @ptrCast(@alignCast(ch));
    const d: [*]const u8 = @ptrCast(data);
    return if (send(c, d)) 1 else 0;
}

pub export fn llts_chan_recv(ch: *u8, out: *u8) i64 {
    const c: *Channel = @ptrCast(@alignCast(ch));
    const o: [*]u8 = @ptrCast(out);
    return if (recv(c, o)) 1 else 0;
}

pub export fn llts_chan_try_send(ch: *u8, data: *u8) i64 {
    const c: *Channel = @ptrCast(@alignCast(ch));
    const d: [*]const u8 = @ptrCast(data);
    return if (trySend(c, d)) 1 else 0;
}

pub export fn llts_chan_try_recv(ch: *u8, out: *u8) i64 {
    const c: *Channel = @ptrCast(@alignCast(ch));
    const o: [*]u8 = @ptrCast(out);
    return if (tryRecv(c, o)) 1 else 0;
}

pub export fn llts_chan_close(ch: *u8) void {
    close(@ptrCast(@alignCast(ch)));
}

// --- select (Phase 4) ------------------------------------------------------

/// Block until at least one of `channels[0..n]` has data or is closed.
/// Returns the index of a ready channel, or -1 if all are closed/empty.
pub fn selectRecv(channels: [*]*u8, n: usize, out_index: *i64) void {
    while (true) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const ch: *Channel = @ptrCast(@alignCast(channels[i]));
            acquire(ch);
            const ready = ch.count > 0 or ch.closed;
            release(ch);
            if (ready) {
                out_index.* = @intCast(i);
                return;
            }
        }
        std.Thread.yield() catch {};
    }
}

pub export fn llts_chan_select_recv(channels: [*]*u8, n: usize, out_index: *i64) void {
    selectRecv(channels, n, out_index);
}
