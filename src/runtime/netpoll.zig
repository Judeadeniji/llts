//! Async readiness poller (Phase 5 start): thin wrapper over Linux epoll.
//! Targets the native Linux backend only. Not yet wired into the language or
//! the thread-pool scheduler.
const std = @import("std");
const linux = std.os.linux;

pub const EPOLLIN: u32 = 0x001;
pub const EPOLLOUT: u32 = 0x004;
pub const EPOLLERR: u32 = 0x008;
pub const EPOLLHUP: u32 = 0x010;
pub const EPOLLET: u32 = 1 << 31;

pub const EPOLL_CTL_ADD: u32 = 1;
pub const EPOLL_CTL_MOD: u32 = 3;
pub const EPOLL_CTL_DEL: u32 = 2;

const MAX_EVENTS: usize = 64;
var events: [MAX_EVENTS]linux.epoll_event = undefined;
var last_count: usize = 0;

pub fn create() i32 {
    const fd = linux.epoll_create1(0);
    if (@as(isize, @bitCast(fd)) < 0) return -1;
    return @intCast(fd);
}

pub fn close(epfd: i32) void {
    _ = linux.close(@intCast(epfd));
}

pub fn add(epfd: i32, fd: i32, mask: u32) i32 {
    var ev = linux.epoll_event{ .events = mask, .data = .{ .fd = fd } };
    const r = linux.epoll_ctl(@intCast(epfd), EPOLL_CTL_ADD, @intCast(fd), &ev);
    if (@as(isize, @bitCast(r)) < 0) return -1;
    return 0;
}

pub fn del(epfd: i32, fd: i32) i32 {
    const r = linux.epoll_ctl(@intCast(epfd), EPOLL_CTL_DEL, @intCast(fd), null);
    if (@as(isize, @bitCast(r)) < 0) return -1;
    return 0;
}

pub fn wait(epfd: i32, timeout_ms: i32) i32 {
    const n = linux.epoll_wait(@intCast(epfd), &events, MAX_EVENTS, timeout_ms);
    if (@as(isize, @bitCast(n)) < 0) return -1;
    last_count = n;
    return @intCast(n);
}

pub fn eventFd(i: usize) i32 {
    if (i >= last_count) return -1;
    return events[i].data.fd;
}

pub fn eventMask(i: usize) u32 {
    if (i >= last_count) return 0;
    return events[i].events;
}

pub export fn llts_netpoll_create() i32 {
    return create();
}

pub export fn llts_netpoll_close(epfd: i32) void {
    close(epfd);
}

pub export fn llts_netpoll_add(epfd: i32, fd: i32, mask: u32) i32 {
    return add(epfd, fd, mask);
}

pub export fn llts_netpoll_del(epfd: i32, fd: i32) i32 {
    return del(epfd, fd);
}

pub export fn llts_netpoll_wait(epfd: i32, timeout_ms: i32) i32 {
    return wait(epfd, timeout_ms);
}

pub export fn llts_netpoll_event_fd(i: usize) i32 {
    return eventFd(i);
}

pub export fn llts_netpoll_event_mask(i: usize) u32 {
    return eventMask(i);
}

test "netpoll: create and close" {
    const fd = create();
    try @import("std").testing.expect(fd >= 0);
    close(fd);
}

test "netpoll: pipe readiness" {
    const stdt = @import("std");
    var fds: [2]std.os.linux.fd_t = undefined;
    const pr = std.os.linux.pipe(&fds);
    try stdt.testing.expectEqual(@as(usize, 0), pr);
    const ep = create();
    defer close(ep);
    try stdt.testing.expect(ep >= 0);
    _ = add(ep, fds[0], EPOLLIN);
    // write to trigger readability
    const msg = "x";
    _ = std.os.linux.write(fds[1], msg.ptr, msg.len);
    const n = wait(ep, 100);
    try stdt.testing.expect(n >= 1);
    try stdt.testing.expectEqual(fds[0], eventFd(0));
    _ = std.os.linux.close(fds[0]);
    _ = std.os.linux.close(fds[1]);
}
