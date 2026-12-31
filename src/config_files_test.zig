// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for every function that reads configuration files: links, files that
//! cannot be read, and invalid content.

const std = @import("std");
const config = @import("config.zig");
const async_config = @import("async.zig");
const dotenv = @import("dotenv.zig");
const ini = @import("ini.zig");
const properties = @import("properties.zig");
const watch = @import("watch.zig");
const TmpFile = @import("loader_test.zig").TmpFile;

const testing = std.testing;

const Config = struct {
    name: []const u8 = "default",
    port: u16 = 1,
};

/// A file `name` with a link `link` to it.
fn linkedFile(name: []const u8, link: []const u8, content: []const u8) !TmpFile {
    var file = try TmpFile.init(name, content);
    errdefer file.deinit();
    try file.tmp.dir.symLink(testing.io, name, link, .{});
    return file;
}

test "every reader follows links to configuration files" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    {
        var file = try linkedFile("data", "c.toml", "port = 8080\n");
        defer file.deinit();
        const path = file.path("c.toml");

        var value = try config.parseFile(allocator, path);
        defer value.deinit();
        try testing.expectEqual(8080, value.getInt("port").?);

        var loaded = try async_config.loadParallel(Config, allocator, &.{path});
        defer loaded.deinit();
        try testing.expectEqual(8080, loaded.config.port);

        var loader = async_config.AsyncLoader(Config).init(allocator);
        defer loader.deinit();
        try loader.addFile(path, .auto);
        try loader.startAsync();
        try testing.expectEqual(8080, (try loader.await()).port);
    }
    {
        var file = try linkedFile("data", "c.ini", "port = 8080\n");
        defer file.deinit();
        var doc = try ini.parseFile(allocator, file.path("c.ini"));
        defer doc.deinit();
        try testing.expectEqualStrings("8080", doc.global.get("port").?);
        var props = try properties.parseFile(allocator, file.path("c.ini"));
        defer props.deinit();
        try testing.expectEqualStrings("8080", props.get("port").?);
    }
    {
        var file = try linkedFile("data", ".env", "PORT=8080\n");
        defer file.deinit();
        const entries = try dotenv.load(file.path(".env"), allocator);
        defer dotenv.freeEntries(entries, allocator);
        try testing.expectEqual(1, entries.len);
        var map = try dotenv.loadAndApply(file.path(".env"), allocator);
        defer map.deinit();
        try testing.expectEqualStrings("8080", map.get("PORT").?);
    }
}

fn countChange(_: []const u8, _: watch.ChangeEvent, data: ?*anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(data.?));
    count.* += 1;
}

test "the watcher sees changes of the file behind a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var file = try linkedFile("data", "c.toml", "port = 1\n");
    defer file.deinit();
    var count: usize = 0;
    var watcher = watch.Watcher.init(testing.allocator, .{});
    defer watcher.deinit();
    try watcher.addPathWithData(file.path("c.toml"), countChange, &count);
    watcher.checkNow();
    try testing.expectEqual(0, count);
    try file.tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "port = 8080\n" });
    watcher.checkNow();
    try testing.expectEqual(1, count);
}

fn awaitFile(path: []const u8, format: config.loader.Format) !Config {
    var loader = async_config.AsyncLoader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.addFile(path, format);
    try loader.startAsync();
    var result = try loader.await();
    result.name = ""; // belongs to the loader
    return result;
}

test "asynchronous loading reports what it cannot use" {
    var file = try TmpFile.init("c.toml", "port = 80000\n");
    defer file.deinit();
    try file.tmp.dir.writeFile(testing.io, .{ .sub_path = "broken.toml", .data = "port\n" });
    try file.tmp.dir.createDir(testing.io, "dir.toml", .default_dir);
    try testing.expectError(error.InvalidValue, awaitFile(file.path("c.toml"), .auto));
    try testing.expectError(error.ParseError, awaitFile(file.path("broken.toml"), .auto));
    try testing.expectError(error.IoError, awaitFile(file.path("dir.toml"), .auto));
    try testing.expectEqual(1, (try awaitFile(file.path("missing.toml"), .auto)).port);

    var loader = async_config.AsyncLoader(Config).init(testing.allocator);
    defer loader.deinit();
    loader.on_invalid = .warn;
    try loader.addFile(file.path("c.toml"), .auto);
    try loader.startAsync();
    try testing.expectEqual(1, (try loader.await()).port);
}

test "asynchronous loading uses the format it is given" {
    var file = try TmpFile.init("settings.toml", "port: 8080\n");
    defer file.deinit();
    try testing.expectEqual(8080, (try awaitFile(file.path("settings.toml"), .yaml)).port);
}

test "parallel loading reports what it cannot use" {
    const allocator = testing.allocator;
    var good = try TmpFile.init("c.toml", "port = 8080\n");
    defer good.deinit();
    var bad = try TmpFile.init("c.toml", "port = 80000\n");
    defer bad.deinit();
    try bad.tmp.dir.writeFile(testing.io, .{ .sub_path = "broken.toml", .data = "port\n" });
    const path = good.path("c.toml");
    try testing.expectError(error.InvalidValue, async_config.loadParallel(Config, allocator, &.{ path, bad.path("c.toml") }));
    try testing.expectError(error.ParseError, async_config.loadParallel(Config, allocator, &.{ bad.path("broken.toml"), path }));
    try testing.expectError(error.PathTraversalDetected, async_config.loadParallel(Config, allocator, &.{ path, "../c.toml" }));
    var loaded = try async_config.loadParallel(Config, allocator, &.{ bad.path("missing.toml"), path });
    defer loaded.deinit();
    try testing.expectEqual(8080, loaded.config.port);
}

fn parallelWith(allocator: std.mem.Allocator, paths: []const []const u8) !void {
    var loaded = try async_config.loadParallel(Config, allocator, paths);
    loaded.deinit();
}

test "parallel loading reports a lack of memory" {
    var file = try TmpFile.init("c.toml", "port = 8080\nname = \"n\"\n");
    defer file.deinit();
    const paths = [_][]const u8{file.path("c.toml")};
    try testing.checkAllAllocationFailures(testing.allocator, parallelWith, .{&paths});
}

test "a .env file that cannot be used is an error" {
    const allocator = testing.allocator;
    var file = try TmpFile.init("x", "");
    defer file.deinit();
    try file.tmp.dir.createDir(testing.io, ".env", .default_dir);
    try testing.expectError(error.ReadFailed, dotenv.load(file.path(".env"), allocator));
    try testing.expectError(error.ReadFailed, dotenv.loadAndApply(file.path(".env"), allocator));
    try testing.expectError(error.PathTraversalDetected, dotenv.load("../.env", allocator));
    try testing.expectError(error.PathTraversalDetected, dotenv.loadAndApply("../.env", allocator));
}

test "a repeated variable has its last value" {
    const allocator = testing.allocator;
    var map = dotenv.EnvMap.init(allocator);
    defer map.deinit();
    try dotenv.applyContent(&map, "A=1\nA=2\n");
    try testing.expectEqualStrings("2", map.get("A").?);
    const entries = [_]dotenv.EnvEntry{ .{ .key = "A", .value = "1" }, .{ .key = "A", .value = "2" } };
    var applied = try dotenv.apply(&entries, allocator);
    defer applied.deinit();
    try testing.expectEqualStrings("2", applied.get("A").?);
}

fn applyWith(allocator: std.mem.Allocator) !void {
    const entries = [_]dotenv.EnvEntry{ .{ .key = "A", .value = "1" }, .{ .key = "A", .value = "2" }, .{ .key = "B", .value = "3" } };
    var map = try dotenv.apply(&entries, allocator);
    defer map.deinit();
    try dotenv.applyContent(&map, "A=1\nC=2\n");
}

test "applying variables frees everything when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, applyWith, .{});
}

fn decodeNothing(_: std.mem.Allocator, _: []const u8) anyerror!@FieldType(config.Value, "data") {
    return .null;
}

test "registered formats have the same path rules" {
    var registry = config.FormatRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(".custom", decodeNothing);
    try testing.expectError(error.PathTraversalDetected, registry.parseFile(testing.allocator, "../c.custom"));
}

test "values keep what the file says" {
    const allocator = testing.allocator;
    {
        var value = try config.parseContent(allocator, "a = 2024-01-02T03:04:05+02:00\nb = 2024-01-02T03:04:05.5Z\nc = 2024-01-02\nd = 03:04:05\n", .toml);
        defer value.deinit();
        try testing.expectEqualStrings("2024-01-02T03:04:05+02:00", value.getString("a").?);
        try testing.expectEqualStrings("2024-01-02T03:04:05.5Z", value.getString("b").?);
        try testing.expectEqualStrings("2024-01-02", value.getString("c").?);
        try testing.expectEqualStrings("03:04:05", value.getString("d").?);
    }
    {
        var value = try config.parseContent(allocator, "a: \"null\"\nb: '123'\nc: \"true\"\nd: null\n1: x\ntrue: y\n", .yaml);
        defer value.deinit();
        try testing.expectEqualStrings("null", value.getString("a").?);
        try testing.expectEqualStrings("123", value.getString("b").?);
        try testing.expectEqualStrings("true", value.getString("c").?);
        try testing.expect(value.getPath("d").?.isNull());
        try testing.expectEqualStrings("x", value.getString("1").?);
        try testing.expectEqualStrings("y", value.getString("true").?);
    }
}

test "values have a limit on nesting" {
    const allocator = testing.allocator;
    const deep = try allocator.alloc(u8, 1 << 19);
    defer allocator.free(deep);
    @memset(deep[0 .. deep.len / 2], '[');
    @memset(deep[deep.len / 2 ..], ']');
    try testing.expectError(error.ParseError, config.parseContent(allocator, deep, .json));
    var value = try config.parseContent(allocator, "[" ** 100 ++ "]" ** 100, .json);
    value.deinit();
}

fn parseWith(allocator: std.mem.Allocator, content: []const u8, format: config.Format) !void {
    var value = try config.parseContent(allocator, content, format);
    value.deinit();
}

test "a lack of memory is not a parse error" {
    const allocator = testing.allocator;
    try testing.checkAllAllocationFailures(allocator, parseWith, .{ "a: [1, x]\nb: {c: d}\n", .yaml });
    try testing.checkAllAllocationFailures(allocator, parseWith, .{ "a = [1, 2]\n[b]\nc = \"d\"\n", .toml });
    try testing.checkAllAllocationFailures(allocator, parseWith, .{ "a = 1\n[b]\nc = d\n", .ini });
    try testing.checkAllAllocationFailures(allocator, parseWith, .{ "a = 1\nb.c = d\n", .properties });
    try testing.checkAllAllocationFailures(allocator, parseWith, .{ "{\"a\": [1, \"x\"]}", .json });
}
