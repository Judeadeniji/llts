//! Typed channels for Go-style CSP.
//!
//! A channel is a bounded MPMC queue. Capacity 0 is an *unbuffered* channel:
//! a send completes only when a receiver takes the value (rendezvous), while a
//! buffered send completes once the value is enqueued.
//!
//! Closing is idempotent. Buffered values remain receivable after close; once
//! the buffer is drained, blocking receives report failure and send/try-send
//! fail because the channel is closed.
//!
//! Blocking operations currently spin with `yield`; the runtime pool and the
//! rest of the runtime use the same cooperative strategy. Correctness does not
//! depend on timing: all state transitions happen under the channel lock.
const std = @import("std");

const allocator = std.heap.c_allocator;

pub const Channel = struct {
    elem_size: usize,
    /// Requested capacity. `0` means unbuffered (single-value rendezvous slot).
    capacity: usize,
    buf: []u8,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    closed: bool = false,
    /// Receivers currently parked waiting for a value. Guarded by `lock`.
    waiting_receivers: usize = 0,
    /// Blocking unbuffered senders whose value currently sits in the
    /// rendezvous slot. Guarded by `lock`.
    parked_senders: usize = 0,
    /// Rendezvous handoff tickets (capacity 0 only), guarded by `lock`:
    /// every enqueue into the slot increments `send_seq`, every dequeue
    /// (receive) increments `recv_seq`. A blocking sender owns ticket
    /// `my_seq` and completes exactly when `recv_seq >= my_seq` — this
    /// attributes completion to the right sender even after the slot is
    /// reused by a later send, which a shared `count` cannot express.
    send_seq: u64 = 0,
    recv_seq: u64 = 0,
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

fn backoff() void {
    std.Thread.yield() catch {};
}

/// Number of values the channel can hold. Unbuffered channels use one slot for
/// the in-flight handoff value, but a blocking sender does not return until
/// that value is received.
fn slotCount(ch: *const Channel) usize {
    return if (ch.capacity == 0) 1 else ch.capacity;
}

fn slotPtr(ch: *Channel, index: usize) [*]u8 {
    return ch.buf.ptr + index * ch.elem_size;
}

fn enqueueLocked(ch: *Channel, data: [*]const u8) void {
    @memcpy(slotPtr(ch, ch.tail)[0..ch.elem_size], data[0..ch.elem_size]);
    ch.tail = (ch.tail + 1) % slotCount(ch);
    ch.count += 1;
    if (ch.capacity == 0) ch.send_seq += 1;
}

fn dequeueLocked(ch: *Channel, out: [*]u8) void {
    @memcpy(out[0..ch.elem_size], slotPtr(ch, ch.head)[0..ch.elem_size]);
    ch.head = (ch.head + 1) % slotCount(ch);
    ch.count -= 1;
    if (ch.capacity == 0) ch.recv_seq += 1;
}

/// Drop the oldest queued value without copying it out.
fn discardHeadLocked(ch: *Channel) void {
    ch.head = (ch.head + 1) % slotCount(ch);
    ch.count -= 1;
}

pub fn create(elem_size: usize, capacity: usize) ?*Channel {
    const slots = if (capacity == 0) @as(usize, 1) else capacity;
    const ch = allocator.create(Channel) catch return null;
    const buf = allocator.alloc(u8, slots * elem_size) catch {
        allocator.destroy(ch);
        return null;
    };
    ch.* = .{ .elem_size = elem_size, .capacity = capacity, .buf = buf };
    return ch;
}

pub fn destroy(ch: *Channel) void {
    allocator.free(ch.buf);
    allocator.destroy(ch);
}

pub fn send(ch: *Channel, data: [*]const u8) bool {
    while (true) {
        acquire(ch);
        if (ch.closed) {
            release(ch);
            return false;
        }
        if (ch.count < slotCount(ch)) {
            enqueueLocked(ch, data);
            if (ch.capacity != 0) {
                release(ch);
                return true;
            }
            const my_seq = ch.send_seq;
            ch.parked_senders += 1;
            release(ch);
            // Unbuffered: the send completes only after a receiver consumes
            // *this* value — tracked by rendezvous ticket, not the shared
            // slot count, so slot reuse by a later send cannot misattribute
            // completion (or a close-withdrawal) to the wrong sender.
            while (true) {
                acquire(ch);
                if (ch.recv_seq >= my_seq) {
                    ch.parked_senders -= 1;
                    release(ch);
                    return true;
                }
                if (ch.closed) {
                    // Closing unblocks a waiting sender, mirroring Go (where
                    // the send would panic). Withdraw the value only if it
                    // is still ours in the slot, so a later receive cannot
                    // observe a send that reported failure — and never
                    // discard a later sender's value on our behalf.
                    if (ch.send_seq == my_seq and ch.count > 0) discardHeadLocked(ch);
                    ch.parked_senders -= 1;
                    release(ch);
                    return false;
                }
                release(ch);
                backoff();
            }
        }
        release(ch);
        backoff();
    }
}

pub fn recv(ch: *Channel, out: [*]u8) bool {
    while (true) {
        acquire(ch);
        if (ch.count > 0) {
            dequeueLocked(ch, out);
            release(ch);
            return true;
        }
        if (ch.closed) {
            release(ch);
            return false;
        }
        // Advertise a parked receiver so a non-blocking unbuffered send can
        // complete a rendezvous without waiting.
        ch.waiting_receivers += 1;
        release(ch);

        while (true) {
            acquire(ch);
            if (ch.count > 0) {
                ch.waiting_receivers -= 1;
                dequeueLocked(ch, out);
                release(ch);
                return true;
            }
            if (ch.closed) {
                ch.waiting_receivers -= 1;
                release(ch);
                return false;
            }
            release(ch);
            backoff();
        }
    }
}

pub fn trySend(ch: *Channel, data: [*]const u8) bool {
    acquire(ch);
    defer release(ch);
    if (ch.closed) return false;
    if (ch.capacity == 0) {
        // A non-blocking unbuffered send succeeds only when a receiver is
        // already parked; it never leaves a value behind for a future recv.
        if (ch.count != 0 or ch.waiting_receivers == 0) return false;
        enqueueLocked(ch, data);
        return true;
    }
    if (ch.count == ch.capacity) return false;
    enqueueLocked(ch, data);
    return true;
}

pub fn tryRecv(ch: *Channel, out: [*]u8) bool {
    acquire(ch);
    defer release(ch);
    if (ch.count == 0) return false;
    dequeueLocked(ch, out);
    return true;
}

pub fn close(ch: *Channel) void {
    acquire(ch);
    ch.closed = true;
    release(ch);
}

pub fn isClosed(ch: *Channel) bool {
    acquire(ch);
    defer release(ch);
    return ch.closed;
}

/// Number of buffered values currently available. An unbuffered channel
/// has no buffer: a value in the rendezvous slot is in-flight, not
/// buffered, so the length is always 0 (as in Go). Use `parkedSenders` to
/// observe a sender waiting in the slot instead.
pub fn len(ch: *Channel) usize {
    acquire(ch);
    defer release(ch);
    return if (ch.capacity == 0) 0 else ch.count;
}

/// Requested channel capacity (0 for unbuffered).
pub fn capacityOf(ch: *Channel) usize {
    acquire(ch);
    defer release(ch);
    return ch.capacity;
}

/// Receivers currently parked waiting for a value. Exposed so tests can
/// synchronize with the rendezvous slot without sleeping.
pub fn waitingReceivers(ch: *Channel) usize {
    acquire(ch);
    defer release(ch);
    return ch.waiting_receivers;
}

/// Blocking unbuffered senders whose value currently sits in the
/// rendezvous slot. Exposed so tests can synchronize with the slot
/// without sleeping (unbuffered `len` is always 0).
pub fn parkedSenders(ch: *Channel) usize {
    acquire(ch);
    defer release(ch);
    return ch.parked_senders;
}

// --- select -----------------------------------------------------------------

/// Monotonic per-process cursor so concurrent selectors start scanning at
/// different channels instead of always favoring index 0.
var select_cursor: std.atomic.Value(usize) = .init(0);

fn scanRecv(channels: [*]*u8, n: usize) i64 {
    if (n == 0) return -1;
    const start = select_cursor.fetchAdd(1, .monotonic);
    var offset: usize = 0;
    while (offset < n) : (offset += 1) {
        const i = (start + offset) % n;
        const ch: *Channel = @ptrCast(@alignCast(channels[i]));
        acquire(ch);
        const ready = ch.count > 0 or ch.closed;
        release(ch);
        if (ready) return @intCast(i);
    }
    return -1;
}

/// Block until at least one of `channels[0..n]` has data or is closed.
/// Returns the index of a ready channel, or -1 when `n == 0`.
pub fn selectRecv(channels: [*]*u8, n: usize, out_index: *i64) void {
    if (n == 0) {
        // Documented empty-input guarantee: report -1 instead of
        // retrying forever (there is no channel that could become ready).
        out_index.* = -1;
        return;
    }
    while (true) {
        const index = scanRecv(channels, n);
        if (index >= 0) {
            out_index.* = index;
            return;
        }
        backoff();
    }
}

/// Non-blocking select: returns a ready index, or -1 if none is ready.
pub fn selectRecvTry(channels: [*]*u8, n: usize) i64 {
    return scanRecv(channels, n);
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

pub export fn llts_chan_is_closed(ch: *u8) i64 {
    return if (isClosed(@ptrCast(@alignCast(ch)))) 1 else 0;
}

pub export fn llts_chan_len(ch: *u8) usize {
    return len(@ptrCast(@alignCast(ch)));
}

pub export fn llts_chan_cap(ch: *u8) usize {
    return capacityOf(@ptrCast(@alignCast(ch)));
}

pub export fn llts_chan_select_recv(channels: [*]*u8, n: usize, out_index: *i64) void {
    selectRecv(channels, n, out_index);
}

pub export fn llts_chan_select_recv_try(channels: [*]*u8, n: usize) i64 {
    return selectRecvTry(channels, n);
}
