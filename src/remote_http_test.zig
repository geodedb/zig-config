// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Companion tests for remote.zig that talk to a loopback HTTP server.
//! They check who owns the response body and the returned values.

const std = @import("std");
const remote = @import("remote.zig");
const testing = std.testing;
const net = std.Io.net;
const Consul = remote.Consul;
const Etcd = remote.Etcd;
const RemoteError = remote.RemoteError;

const loopback_security: remote.SecurityOptions = .{
    .allow_insecure_http = true,
    .block_private_ips = false,
};

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A complete HTTP response with a correct Content-Length.
fn reply(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status, body.len, body },
    );
}

/// Answers one connection per entry of `replies`, in order, on 127.0.0.1.
const ReplyServer = struct {
    listener: net.Server,
    thread: std.Thread = undefined,
    replies: []const []const u8,
    url_buf: [64]u8 = undefined,
    head_buf: [2048]u8 = undefined,
    head_len: std.atomic.Value(usize) = .init(0),

    /// The head of the last request
    fn request(self: *const ReplyServer) []const u8 {
        return self.head_buf[0..self.head_len.load(.acquire)];
    }

    fn start(self: *ReplyServer, replies: []const []const u8) ![]const u8 {
        var address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        self.* = .{ .listener = try address.listen(testIo(), .{}), .replies = replies };
        errdefer self.listener.deinit(testIo());
        const url = try std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}", .{
            self.listener.socket.address.getPort(),
        });
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return url;
    }

    fn stop(self: *ReplyServer) void {
        // Wakes accept() when a test failed before it used every reply.
        const as_stream: net.Stream = .{ .socket = self.listener.socket };
        as_stream.shutdown(testIo(), .both) catch {};
        self.thread.join();
        self.listener.deinit(testIo());
    }

    fn serve(self: *ReplyServer) void {
        for (self.replies) |bytes| {
            const conn = self.listener.accept(testIo()) catch return;
            defer conn.close(testIo());
            self.readRequest(conn) catch continue;
            var write_buf: [1024]u8 = undefined;
            var writer = conn.writer(testIo(), &write_buf);
            writer.interface.writeAll(bytes) catch continue;
            writer.interface.flush() catch continue;
        }
    }

    /// Reads the head and the Content-Length body, so that close() does not
    /// reset a connection with unread data.
    fn readRequest(self: *ReplyServer, conn: net.Stream) !void {
        var head: std.Io.Writer = .fixed(&self.head_buf);
        var read_buf: [4096]u8 = undefined;
        var reader = conn.reader(testIo(), &read_buf);
        var content_length: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            try head.print("{s}\n", .{line});
            const name = "content-length:";
            if (std.ascii.startsWithIgnoreCase(line, name)) {
                content_length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " "), 10);
            }
        }
        try reader.interface.discardAll(content_length);
        self.head_len.store(head.end, .release);
    }
};

fn testConsul(url: []const u8) !Consul {
    return Consul.init(testing.allocator, .{ .address = url, .security = loopback_security });
}

fn testEtcd(endpoints: []const []const u8) !Etcd {
    return Etcd.init(testing.allocator, .{ .endpoints = endpoints, .security = loopback_security });
}

test "Consul.get returns null for a missing key" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{reply("404 Not Found", "no such key")});
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    try testing.expectEqual(null, try consul.get("app/missing"));
}

test "Consul requests report error statuses" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("401 Unauthorized", "denied"),
        reply("500 Internal Server Error", "failed"),
        reply("404 Not Found", "none"),
        reply("404 Not Found", "none"),
        reply("500 Internal Server Error", "failed"),
        reply("403 Forbidden", "denied"),
    });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    try testing.expectError(RemoteError.Unauthorized, consul.get("app/key"));
    try testing.expectError(RemoteError.RequestFailed, consul.get("app/key"));
    try testing.expectError(RemoteError.KeyNotFound, consul.getPrefix("app"));
    try testing.expectError(RemoteError.KeyNotFound, consul.listKeys("app"));
    try testing.expectError(RemoteError.RequestFailed, consul.put("app/key", "v"));
    try testing.expectError(RemoteError.Unauthorized, consul.delete("app/key"));
}

test "Consul.get value stays valid until the client is released" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{ reply("200 OK", "first"), reply("200 OK", "second") });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    const first = (try consul.get("app/a")).?;
    const second = (try consul.get("app/b")).?;
    try testing.expectEqualStrings("first", first);
    try testing.expectEqualStrings("second", second);
}

test "Consul.put and Consul.delete release the response body" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{ reply("200 OK", "true"), reply("200 OK", "true") });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    try consul.put("app/key", "value");
    try consul.delete("app/key");
}

test "Consul.listKeys keys stay valid after the response is released" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{reply("200 OK", "[\"app/host\",\"app/port\",\"app/\\u0061\"]")});
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    const keys = try consul.listKeys("app");
    defer testing.allocator.free(keys);
    try testing.expectEqual(3, keys.len);
    try testing.expectEqualStrings("app/host", keys[0]);
    try testing.expectEqualStrings("app/port", keys[1]);
    try testing.expectEqualStrings("app/a", keys[2]);
}

test "Consul.listKeys handles empty and malformed lists" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("200 OK", "[]"),
        reply("200 OK", "[\"app/host\","),
        reply("200 OK", ""),
    });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    const keys = try consul.listKeys("app");
    defer testing.allocator.free(keys);
    try testing.expectEqual(0, keys.len);
    try testing.expectError(RemoteError.InvalidResponse, consul.listKeys("app"));
    try testing.expectError(RemoteError.InvalidResponse, consul.listKeys("app"));
}

test "Consul.getPrefix entries stay valid after the response is released" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("200 OK", "[{\"Key\":\"app/host\",\"Value\":\"ZGI=\"},{\"Key\":\"app/dir\",\"Value\":null}]"),
        reply("200 OK", "[]"),
        reply("200 OK", "[{\"Key\":"),
    });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();

    var entries = try consul.getPrefix("app");
    defer entries.deinit();
    try testing.expectEqual(2, entries.count());
    try testing.expectEqualStrings("db", entries.get("app/host").?);
    try testing.expectEqualStrings("", entries.get("app/dir").?);

    var none = try consul.getPrefix("app");
    defer none.deinit();
    try testing.expectEqual(0, none.count());
    try testing.expectError(RemoteError.InvalidResponse, consul.getPrefix("app"));
}

test "Etcd requests report error statuses" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("401 Unauthorized", "denied"),
        reply("404 Not Found", "none"),
        reply("500 Internal Server Error", "failed"),
        reply("403 Forbidden", "denied"),
        reply("500 Internal Server Error", "failed"),
    });
    defer server.stop();
    var etcd = try testEtcd(&.{url});
    defer etcd.deinit();

    try testing.expectError(RemoteError.Unauthorized, etcd.get("app/key"));
    try testing.expectError(RemoteError.RequestFailed, etcd.get("app/key"));
    try testing.expectError(RemoteError.RequestFailed, etcd.getPrefix("app"));
    try testing.expectError(RemoteError.Unauthorized, etcd.put("app/key", "v"));
    try testing.expectError(RemoteError.RequestFailed, etcd.delete("app/key"));
}

test "Etcd values stay valid after the response is released" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("200 OK", "{\"kvs\":[{\"key\":\"YQ==\",\"value\":\"ZGI=\"}]}"),
        reply("200 OK", "{\"header\":{}}"),
        reply("200 OK", "{\"kvs\":[]}"),
        reply("200 OK", "{\"kvs\":["),
        reply("200 OK", "{\"kvs\":[{\"key\":\"YQ==\",\"value\":\"ZGI=\"}]}"),
        reply("200 OK", "{\"kvs\":[]}"),
        reply("200 OK", "{\"kvs\":["),
        reply("200 OK", "{}"),
        reply("200 OK", "{}"),
    });
    defer server.stop();
    var etcd = try testEtcd(&.{url});
    defer etcd.deinit();

    const value = (try etcd.get("a")).?;
    try testing.expectEqual(null, try etcd.get("missing"));
    try testing.expectEqual(null, try etcd.get("missing"));
    try testing.expectError(RemoteError.InvalidResponse, etcd.get("a"));
    try testing.expectEqualStrings("db", value);

    var entries = try etcd.getPrefix("a");
    defer entries.deinit();
    try testing.expectEqualStrings("db", entries.get("a").?);
    var none = try etcd.getPrefix("a");
    defer none.deinit();
    try testing.expectEqual(0, none.count());
    try testing.expectError(RemoteError.InvalidResponse, etcd.getPrefix("a"));

    try etcd.put("a", "v");
    try etcd.delete("a");
}

test "Etcd.init releases everything when an allocation fails" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var etcd = try Etcd.init(allocator, .{
                .endpoints = &.{"http://127.0.0.1:1"},
                .username = "user",
                .password = .init("password"),
                .security = loopback_security,
            });
            etcd.deinit();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "a compressed response is not taken for the value" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\nConnection: close\r\n\r\n\x1f\x8b\x08\x00",
    });
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();
    try testing.expectError(RemoteError.InvalidResponse, consul.get("app/key"));
    try testing.expect(std.ascii.indexOfIgnoreCase(server.request(), "accept-encoding: identity") != null);
}

test "an invalid response is not a missing key" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{
        reply("200 OK", "{\"kvs\":["),
        reply("200 OK", "{\"kvs\":[{\"key\":\"YQ==\",\"value\":\"*\"}]}"),
        // etcd leaves an empty value out.
        reply("200 OK", "{\"kvs\":[{\"key\":\"YQ==\"}]}"),
        reply("200 OK", "{\"kvs\":[{\"key\":\"YQ==\",\"value\":\"*\"}]}"),
        reply("200 OK", "{\"kvs\":[{\"key\":\"*\",\"value\":\"ZGI=\"}]}"),
    });
    defer server.stop();
    var etcd = try testEtcd(&.{url});
    defer etcd.deinit();
    try testing.expectError(RemoteError.InvalidResponse, etcd.get("a"));
    try testing.expectError(RemoteError.InvalidResponse, etcd.get("a"));
    try testing.expectEqualStrings("", (try etcd.get("a")).?);
    try testing.expectError(RemoteError.InvalidResponse, etcd.getPrefix("a"));
    try testing.expectError(RemoteError.InvalidResponse, etcd.getPrefix("a"));
}

test "Consul.getPrefix reports values that cannot be decoded" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{reply("200 OK", "[{\"Key\":\"app/a\",\"Value\":\"*\"}]")});
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();
    try testing.expectError(RemoteError.InvalidResponse, consul.getPrefix("app"));
}

test "Etcd.init needs an endpoint" {
    try testing.expectError(RemoteError.InvalidConfiguration, testEtcd(&.{}));
}

/// Listens on 127.0.0.1 and never accepts: the kernel completes connections
/// until the backlog is full.
const SilentServer = struct {
    listener: net.Server,
    url_buf: [64]u8 = undefined,

    fn start(self: *SilentServer, scheme: []const u8, backlog: u31) ![]const u8 {
        var address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        self.* = .{ .listener = try address.listen(testIo(), .{ .kernel_backlog = backlog }) };
        return std.fmt.bufPrint(&self.url_buf, "{s}://127.0.0.1:{d}", .{ scheme, self.listener.socket.address.getPort() });
    }

    fn stop(self: *SilentServer) void {
        self.listener.deinit(testIo());
    }
};

fn expectTimeout(url: []const u8) !void {
    var consul = try Consul.init(testing.allocator, .{ .address = url, .security = loopback_security, .timeout_ms = 200 });
    defer consul.deinit();
    try testing.expectError(RemoteError.Timeout, consul.get("app/key"));
    var etcd = try Etcd.init(testing.allocator, .{ .endpoints = &.{url}, .security = loopback_security, .timeout_ms = 200 });
    defer etcd.deinit();
    try testing.expectError(RemoteError.Timeout, etcd.get("app/key"));
}

test "the timeout covers a response that does not come" {
    var server: SilentServer = undefined;
    const url = try server.start("http", 16);
    defer server.stop();
    try expectTimeout(url);
}

test "the timeout covers a TLS handshake that does not end" {
    var server: SilentServer = undefined;
    const url = try server.start("https", 16);
    defer server.stop();
    try expectTimeout(url);
}

test "the timeout covers a connection that is not accepted" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var server: SilentServer = undefined;
    const url = try server.start("http", 0);
    defer server.stop();
    // Fills the backlog: Linux drops further connection requests.
    const first = try server.listener.socket.address.connect(testIo(), .{ .mode = .stream });
    defer first.close(testIo());
    try expectTimeout(url);
}

test "a large value is written while the server reads" {
    var server: ReplyServer = undefined;
    const url = try server.start(&.{reply("200 OK", "true")});
    defer server.stop();
    var consul = try testConsul(url);
    defer consul.deinit();
    const value = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(value);
    @memset(value, 'v');
    try consul.put("app/key", value);
}

test "the timeout covers a request that is not read" {
    var server: SilentServer = undefined;
    const url = try server.start("http", 16);
    defer server.stop();
    var consul = try Consul.init(testing.allocator, .{ .address = url, .security = loopback_security, .timeout_ms = 200 });
    defer consul.deinit();
    const value = try testing.allocator.alloc(u8, 32 << 20);
    defer testing.allocator.free(value);
    @memset(value, 'v');
    try testing.expectError(RemoteError.Timeout, consul.put("app/key", value));
}
