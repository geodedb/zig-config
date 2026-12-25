// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Timeouts for the blocking sockets of `std.http.Client`.
//!
//! The client of Zig 0.16 has no timeouts, and its `Io` takes the EAGAIN that
//! SO_RCVTIMEO causes for a programming error (a panic in Debug builds). The
//! `Io` of this file waits with poll(2) instead, before it connects, reads or
//! writes, so the TLS handshake is covered, too.
//!
//! The timeout belongs to the thread: it applies to everything that is done
//! with this `Io` between `begin` and the next `begin`. Looking up host names
//! has the timeouts of the system's resolver. On Windows this is the `Io` of
//! std, without timeouts; on systems other than Linux, connecting has the
//! timeout of the system.

const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const posix = std.posix;

pub const is_supported = builtin.os.tag != .windows;

threadlocal var timeout_ms: u32 = 0;
threadlocal var expired: bool = false;

const base = std.Io.Threaded.global_single_threaded;

pub fn io() std.Io {
    if (!is_supported) return base.io();
    return .{ .userdata = base, .vtable = &vtable };
}

/// Sets the time that each connection attempt, read or write may wait on this
/// thread; 0 means forever.
pub fn begin(new_timeout_ms: u32) void {
    timeout_ms = new_timeout_ms;
    expired = false;
}

/// Whether something has timed out since `begin`. `Io` errors do not always
/// say so.
pub fn hasExpired() bool {
    return expired;
}

const vtable: std.Io.VTable = blk: {
    var table = base.io().vtable.*;
    table.netRead = read;
    table.netWrite = write;
    if (builtin.os.tag == .linux) table.netConnectIp = connect;
    break :blk table;
};

/// False if the time is over before `fd` is ready or has an error.
fn wait(fd: posix.fd_t, events: i16) (posix.UnexpectedError || error{ NetworkDown, SystemResources })!bool {
    if (timeout_ms == 0) return true;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const milliseconds = std.math.cast(i32, timeout_ms) orelse std.math.maxInt(i32);
    if (try posix.poll(&fds, milliseconds) > 0) return true;
    expired = true;
    return false;
}

fn read(userdata: ?*anyopaque, fd: net.Socket.Handle, data: [][]u8) net.Stream.Reader.Error!usize {
    if (!try wait(fd, posix.POLL.IN)) return error.Timeout;
    return base.io().vtable.netRead(userdata, fd, data);
}

/// Writes less than asked for rather than blocking.
fn write(userdata: ?*anyopaque, fd: net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) net.Stream.Writer.Error!usize {
    if (timeout_ms == 0) return base.io().vtable.netWrite(userdata, fd, header, data, splat);
    const bytes = firstBytes(header, data, splat);
    if (bytes.len == 0) return 0;
    while (true) {
        if (!try wait(fd, posix.POLL.OUT)) return error.Unexpected; // see `hasExpired`
        const rc = posix.system.sendto(fd, bytes.ptr, bytes.len, posix.MSG.NOSIGNAL | posix.MSG.DONTWAIT, null, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR, .AGAIN => {},
            .CONNRESET => return error.ConnectionResetByPeer,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .NETDOWN => return error.NetworkDown,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn firstBytes(header: []const u8, data: []const []const u8, splat: usize) []const u8 {
    if (header.len > 0) return header;
    for (data[0 .. data.len - 1]) |bytes| {
        if (bytes.len > 0) return bytes;
    }
    return if (splat > 0) data[data.len - 1] else "";
}

/// Linux only
fn connect(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
    if (timeout_ms == 0 or options.mode != .stream) return base.io().vtable.netConnectIp(userdata, address, options);

    const linux = std.os.linux;
    const family: u32 = if (address.* == .ip4) linux.AF.INET else linux.AF.INET6;
    const socket_rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    switch (linux.errno(socket_rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .ACCES => return error.AccessDenied,
        else => |err| return posix.unexpectedErrno(err),
    }
    const fd: posix.fd_t = @intCast(socket_rc);
    errdefer _ = linux.close(fd);

    const connect_rc = switch (address.*) {
        .ip4 => |ip4| linux.connect(fd, &linux.sockaddr.in{
            .port = std.mem.nativeToBig(u16, ip4.port),
            .addr = @bitCast(ip4.bytes),
        }, @sizeOf(linux.sockaddr.in)),
        .ip6 => |ip6| linux.connect(fd, &linux.sockaddr.in6{
            .port = std.mem.nativeToBig(u16, ip6.port),
            .flowinfo = ip6.flow,
            .addr = ip6.bytes,
            .scope_id = ip6.interface.index,
        }, @sizeOf(linux.sockaddr.in6)),
    };
    switch (linux.errno(connect_rc)) {
        .SUCCESS => {},
        .INPROGRESS, .INTR => {
            if (!try wait(fd, posix.POLL.OUT)) return error.Timeout;
            var code: i32 = 0;
            var code_len: linux.socklen_t = @sizeOf(i32);
            const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&code), &code_len);
            if (linux.errno(rc) != .SUCCESS) return posix.unexpectedErrno(linux.errno(rc));
            if (code != 0) return connectError(@enumFromInt(code));
        },
        else => |err| return connectError(err),
    }

    // The functions of std need a blocking socket.
    const nonblocking: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return posix.unexpectedErrno(linux.errno(flags));
    const set_rc = linux.fcntl(fd, linux.F.SETFL, flags & ~nonblocking);
    if (linux.errno(set_rc) != .SUCCESS) return posix.unexpectedErrno(linux.errno(set_rc));

    // An earlier address of the same host may have timed out.
    expired = false;
    // The local address, which the HTTP client does not use
    return .{ .handle = fd, .address = .{ .ip4 = .unspecified(0) } };
}

fn connectError(err: posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .NETDOWN => error.NetworkDown,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ACCES, .PERM => error.AccessDenied,
        .TIMEDOUT => blk: {
            expired = true;
            break :blk error.Timeout;
        },
        else => posix.unexpectedErrno(err),
    };
}
