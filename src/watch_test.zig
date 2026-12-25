// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for watch.zig: reloading, and stopping from a callback.

const std = @import("std");
const loader_mod = @import("loader.zig");
const watch = @import("watch.zig");
const TmpFile = @import("loader_test.zig").TmpFile;
const testing = std.testing;
const Config = struct { name: []const u8 = "default", port: u16 = 1 };

const Reloader = watch.ConfigReloader(Config);

fn expectConfig(reloader: *Reloader, name: []const u8, port: u16) !void {
    const snapshot = reloader.acquire().?;
    defer snapshot.release();
    try testing.expectEqualStrings(name, snapshot.config.name);
    try testing.expectEqual(port, snapshot.config.port);
}

fn optionsFor(path: []const u8) loader_mod.LoadOptions {
    return .{ .app_name = "zigconfig-test", .env_prefix = "ZIGCONFIG_TEST_", .use_xdg = false, .use_cwd = false, .config_path = path };
}

fn write(file: *TmpFile, content: []const u8) !void {
    try file.tmp.dir.writeFile(testing.io, .{ .sub_path = "c.toml", .data = content });
}

test "a changed file is loaded, and readers keep what they have" {
    var file = try TmpFile.init("c.toml", "name = \"one\"\nport = 80\n");
    defer file.deinit();
    const path = file.path("c.toml");
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    var reloader = Reloader.init(testing.allocator, &loader, optionsFor(path), .{});
    defer reloader.deinit();
    try testing.expectEqual(null, reloader.acquire());
    try reloader.watchConfig(path);
    try reloader.reload();
    const first = reloader.acquire().?;
    defer first.release();

    try write(&file, "name = \"another\"\nport = 8080\n");
    reloader.watcher.checkNow();
    try expectConfig(&reloader, "another", 8080);
    try testing.expectEqualStrings("one", first.config.name);
    try testing.expectEqual(80, first.config.port);
}

fn portIsHigh(config: *const Config) anyerror!void {
    if (config.port < 1024) return error.PortTooLow;
}

test "a configuration that cannot be used does not replace the current one" {
    var file = try TmpFile.init("c.toml", "port = 8080\n");
    defer file.deinit();
    const path = file.path("c.toml");
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    var reloader = Reloader.init(testing.allocator, &loader, optionsFor(path), .{});
    defer reloader.deinit();
    reloader.setValidator(portIsHigh);
    try reloader.watchConfig(path);
    try reloader.reload();
    for ([_][]const u8{ "port = 80000\n", "port\n", "port = 443\n" }) |content| {
        try write(&file, content);
        reloader.watcher.checkNow();
        try expectConfig(&reloader, "default", 8080);
    }
    try file.tmp.dir.deleteFile(testing.io, "c.toml");
    reloader.watcher.checkNow();
    try expectConfig(&reloader, "default", 8080);
    try write(&file, "port = 9090\n");
    reloader.watcher.checkNow();
    try expectConfig(&reloader, "default", 9090);
}

test "settings stay in effect when a file is loaded again" {
    var file = try TmpFile.init("c.toml", "label = \"file\"\nport = 80\n");
    defer file.deinit();
    const path = file.path("c.toml");
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.registerAlias("label", "name");
    try loader.set("port", "7");
    var reloader = Reloader.init(testing.allocator, &loader, optionsFor(path), .{});
    defer reloader.deinit();
    try reloader.watchConfig(path);
    try reloader.reload();
    try expectConfig(&reloader, "file", 7);
    try write(&file, "label = \"changed\"\nport = 80\n");
    reloader.watcher.checkNow();
    try expectConfig(&reloader, "changed", 7);
}

test "flags stay in effect when a file is loaded again" {
    var file = try TmpFile.init("c.toml", "port = 80\n");
    defer file.deinit();
    var parser = loader_mod.FlagParser.init(testing.allocator);
    defer parser.deinit();
    try parser.string("port", null, "", null);
    try parser.parse(&.{ "--port", "9" });
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.applyFlags(&parser);
    var reloader = Reloader.init(testing.allocator, &loader, optionsFor(file.path("c.toml")), .{});
    defer reloader.deinit();
    try reloader.reload();
    try expectConfig(&reloader, "default", 9);
}

fn reloadWith(allocator: std.mem.Allocator, path: []const u8) !void {
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.registerAlias("label", "name");
    try loader.bindEnvSingle("port", "ZIGCONFIG_TEST_PORT");
    try loader.set("name", "n");
    try loader.setDefault("port", "3");
    var reloader = Reloader.init(allocator, &loader, optionsFor(path), .{});
    defer reloader.deinit();
    try reloader.reload();
    try reloader.reload();
}

test "reloading frees everything when memory runs out" {
    var file = try TmpFile.init("c.toml", "port = 80\n");
    defer file.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, reloadWith, .{file.path("c.toml")});
}

const Reader = struct {
    reloader: *Reloader,
    done: *std.atomic.Value(bool),
    failed: bool = false,

    fn run(self: *Reader) void {
        while (!self.done.load(.acquire)) {
            const snapshot = self.reloader.acquire().?;
            defer snapshot.release();
            // Both values are from the same load.
            if (snapshot.config.name.len != snapshot.config.port) self.failed = true;
        }
    }
};

test "readers and reloads do not disturb each other" {
    var file = try TmpFile.init("c.toml", "name = \"1\"\nport = 1\n");
    defer file.deinit();
    var loader = loader_mod.Loader(Config).init(testing.allocator);
    defer loader.deinit();
    var reloader = Reloader.init(testing.allocator, &loader, optionsFor(file.path("c.toml")), .{});
    defer reloader.deinit();
    try reloader.reload();

    var done: std.atomic.Value(bool) = .init(false);
    var readers: [3]Reader = @splat(.{ .reloader = &reloader, .done = &done });
    var threads: [3]std.Thread = undefined;
    var started: usize = 0;
    defer {
        done.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&threads, &readers) |*thread, *reader| {
        thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
        started += 1;
    }
    for (0..100) |i| {
        try write(&file, if (i % 2 == 0) "name = \"4444\"\nport = 4\n" else "name = \"1\"\nport = 1\n");
        try reloader.reload();
    }
    done.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (readers) |reader| try testing.expect(!reader.failed);
}

const Stopper = struct {
    var watcher: ?*watch.Watcher = null;
    var stopped: std.atomic.Value(bool) = .init(false);
    fn stop(_: []const u8, _: watch.ChangeEvent, _: ?*anyopaque) void {
        watcher.?.stop();
        stopped.store(true, .release);
    }
};

test "a callback can stop the watcher" {
    var file = try TmpFile.init("c.toml", "");
    defer file.deinit();
    var watcher = watch.Watcher.init(testing.allocator, .{ .poll_interval_ms = 1 });
    defer watcher.deinit();
    Stopper.watcher = &watcher;
    Stopper.stopped.store(false, .release);
    try watcher.addPath(file.path("c.toml"), Stopper.stop);
    try watcher.start();
    try file.tmp.dir.writeFile(testing.io, .{ .sub_path = "c.toml", .data = "port = 8080\n" });
    var waited_ms: usize = 0;
    while (!Stopper.stopped.load(.acquire) and waited_ms < 30_000) : (waited_ms += 1) {
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(Stopper.stopped.load(.acquire));
    try testing.expect(!watcher.isRunning());
    // Starting again waits for the old thread.
    try watcher.start();
    try testing.expect(watcher.isRunning());
}
