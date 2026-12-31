// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for serialize.zig: what is written must read back the same.

const std = @import("std");
const loader_mod = @import("loader.zig");
const serialize = @import("serialize.zig");
const config = @import("config.zig");
const dotenv = @import("dotenv.zig");

const testing = std.testing;

const Level = enum { info, debug };

const Settings = struct {
    name: []const u8 = "",
    note: ?[]const u8 = null,
    count: ?u32 = null,
    ratio: f64 = 0,
    level: Level = .info,
    last: []const u8 = "",
};

const strings = [_][]const u8{
    "",           "plain",           "null", "~",    "true",       "No",       "0123",   "1e3",  ".5",
    "0x1f",       "-",               "- a",  "a: b", "a #b",       "#a",       "[a]",    "{a}",  "&a",
    "*a",         "!a",              "%a",   "@a",   "`a",         "|",        ">",      "? a",  "a:",
    " a ",        "\"a\"",           "'a'",  "it's", "C:\\new\\t", "a\nb",     "a\r\nb", "a\tb", "a\x00\x07\x1b\x7fb",
    "a\nEVIL=1",  "a\\",             "\\",   "\"",   "$HOME ${X}", "=",        "a=b",    "a,b",  "---",
    "2024-01-02", "\u{e4}\u{1F600}", ".inf", "<<",   "a\"b # c",   "export a", "nan",    "y",    "...",
};

fn expectSame(want: Settings, comptime output: serialize.OutputFormat, format: loader_mod.Format) !void {
    const text = try serialize.serialize(Settings, want, testing.allocator, .{ .format = output });
    defer testing.allocator.free(text);
    errdefer std.debug.print("{s}\n", .{text});
    var loader = loader_mod.Loader(Settings).init(testing.allocator);
    defer loader.deinit();
    try loader.parseContent(text, format, .project, "test");
    try testing.expectEqualDeep(want, loader.config);
}

test "strings read back the same" {
    for (strings) |text| {
        // An empty optional is null for the loader.
        const want: Settings = .{ .name = text, .note = if (text.len > 0) text else null, .last = "last" };
        try expectSame(want, .json, .json);
        try expectSame(want, .json_pretty, .json);
        try expectSame(want, .toml, .toml);
        try expectSame(want, .yaml, .yaml);
    }
}

test "other values read back the same" {
    for ([_]Settings{
        .{ .count = 7, .ratio = 0.25, .level = .debug },
        .{ .ratio = 3 },
        .{ .ratio = 1e300 },
        .{ .ratio = -1e-300 },
    }) |want| {
        try expectSame(want, .json, .json);
        try expectSame(want, .toml, .toml);
        try expectSame(want, .yaml, .yaml);
    }
    try expectSame(.{ .ratio = std.math.inf(f64) }, .toml, .toml);
    try expectSame(.{ .ratio = -std.math.inf(f64) }, .yaml, .yaml);
}

test "strings in .env files read back the same" {
    for (strings) |text| {
        const written = try serialize.serialize(Settings, .{ .name = text, .last = "last" }, testing.allocator, .{ .format = .env, .env_prefix = "P_" });
        defer testing.allocator.free(written);
        errdefer std.debug.print("{s}\n", .{written});
        var map = dotenv.EnvMap.init(testing.allocator);
        defer map.deinit();
        try dotenv.applyContent(&map, written);
        try testing.expectEqualStrings(text, map.get("P_NAME").?);
        try testing.expectEqualStrings("last", map.get("P_LAST").?);
        // No value can add a variable.
        try testing.expectEqual(@typeInfo(Settings).@"struct".fields.len, map.count());
    }
}

test "every reader of .env files resolves escapes" {
    const TmpFile = @import("loader_test.zig").TmpFile;
    var file = try TmpFile.init(".env", "NAME=\"a\\n\\\"b\\\\\"\nLAST='a\\n'\nNOTE=a\\n\n");
    defer file.deinit();
    const path = file.path(".env");
    const entries = try dotenv.load(path, testing.allocator);
    defer dotenv.freeEntries(entries, testing.allocator);
    try testing.expectEqualStrings("a\n\"b\\", entries[0].value);
    try testing.expectEqualStrings("a\\n", entries[1].value);
    try testing.expectEqualStrings("a\\n", entries[2].value);
    var loader = loader_mod.Loader(Settings).init(testing.allocator);
    defer loader.deinit();
    try loader.loadDotEnv(path, .dotenv);
    try testing.expectEqualStrings("a\n\"b\\", loader.config.name);
    try testing.expectEqualStrings("a\\n", loader.config.last);
}

const Server = struct { host: []const u8, port: u16 = 0 };
const Lists = struct {
    ports: []const u16 = &.{},
    names: []const []const u8 = &.{},
    servers: []const Server = &.{},
    after: u8 = 1,
    nested: struct { tags: []const []const u8 = &.{}, inner: struct { on: bool = true } = .{} } = .{},
};

test "lists and nested structs are written" {
    const want: Lists = .{
        .ports = &.{ 80, 443 },
        .names = &.{ "a, b", "null", "c" },
        .servers = &.{ .{ .host = "x: y", .port = 1 }, .{ .host = "z" } },
        .nested = .{ .tags = &.{"t]"} },
    };
    inline for (.{ .{ serialize.OutputFormat.yaml, config.Format.yaml }, .{ serialize.OutputFormat.toml, config.Format.toml }, .{ serialize.OutputFormat.json, config.Format.json } }) |formats| {
        const text = try serialize.serialize(Lists, want, testing.allocator, .{ .format = formats[0] });
        defer testing.allocator.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        var value = try config.parseContent(testing.allocator, text, formats[1]);
        defer value.deinit();
        try testing.expectEqual(443, value.getList("ports").?[1].data.int);
        try testing.expectEqualStrings("a, b", value.getList("names").?[0].data.string);
        try testing.expectEqualStrings("null", value.getList("names").?[1].data.string);
        try testing.expectEqualStrings("x: y", value.getList("servers").?[0].getString("host").?);
        try testing.expectEqual(0, value.getList("servers").?[1].getInt("port").?);
        try testing.expectEqual(1, value.getInt("after").?);
        try testing.expectEqualStrings("t]", value.getList("nested.tags").?[0].data.string);
        try testing.expectEqual(true, value.getBool("nested.inner.on").?);
    }
    // Variables cannot hold lists.
    try testing.expectError(error.UnsupportedValue, serialize.serialize(Lists, want, testing.allocator, .{ .format = .env }));
}
