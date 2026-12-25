// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for loader.zig: what is taken from a source, what is an error, and
//! which source wins.

const std = @import("std");
const loader_mod = @import("loader.zig");
const TmpFile = @import("loader_test.zig").TmpFile;

const testing = std.testing;
const Loader = loader_mod.Loader;
const LoadError = loader_mod.LoadError;
const Format = loader_mod.Format;

const Level = enum { info, debug };

const Config = struct {
    name: []const u8 = "default",
    port: u16 = 1,
    ratio: f32 = 0.5,
    verify: bool = true,
    level: Level = .info,
    limit: ?u16 = 7,
    opt_level: ?Level = null,
    big: u64 = 0,
    @"server.port": u16 = 2,
};

const options: loader_mod.LoadOptions = .{
    .app_name = "zigconfig-test",
    .env_prefix = "ZIGCONFIG_TEST_",
    .use_xdg = false,
};

fn parse(content: []const u8, format: Format) !Config {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.parseContent(content, format, .project, "test");
    var config = loader.config;
    config.name = "";
    return config;
}

fn expectName(want: []const u8, content: []const u8, format: Format) !void {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.parseContent(content, format, .project, "test");
    try testing.expectEqualStrings(want, loader.config.name);
}

// ============================================================================
// Settings
// ============================================================================

test "aliases and bindings stay valid after reset" {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    {
        // The caller's strings need not live on.
        var alias = "label".*;
        var canonical = "name".*;
        var prefix = "ZIGCONFIG_TEST_".*;
        var delimiter = "/".*;
        try loader.registerAlias(&alias, &canonical);
        try loader.bindEnv(&canonical, &.{&prefix});
        try loader.automaticEnv(&prefix);
        try loader.setKeyDelimiter(&delimiter);
        for ([_][]u8{ &alias, &canonical, &prefix, &delimiter }) |s| @memset(s, 'x');
    }
    loader.reset();
    try loader.set("name", "n");
    try testing.expectEqualStrings("n", loader.get("label").?);
    try testing.expectEqualStrings("ZIGCONFIG_TEST_", loader.env_bindings.get("name").?[0]);
    try testing.expectEqualStrings("ZIGCONFIG_TEST_", loader.automatic_env_prefix);
    try testing.expectEqualStrings("/", loader.getKeyDelimiter());
}

test "set keeps its key and the last value" {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    var key = "name".*;
    try loader.set(&key, "first");
    @memset(&key, 'x');
    try loader.set("name", "second");
    try testing.expectEqualStrings("second", loader.get("name").?);
    try testing.expectEqualStrings("second", (try loader.load(options)).name);
}

// ============================================================================
// Values
// ============================================================================

test "enums are parsed" {
    const config = try parse("{\"level\":\"debug\",\"opt_level\":\"debug\"}", .json);
    try testing.expectEqual(.debug, config.level);
    try testing.expectEqual(.debug, config.opt_level);
}

test "booleans are read in every usual spelling" {
    for ([_][]const u8{ "false", "False", "FALSE", "no", "No", "off", "OFF", "0" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        var buf: [64]u8 = undefined;
        const ini = try std.fmt.bufPrint(&buf, "verify = {s}", .{text});
        try testing.expect(!(try parse(ini, .ini)).verify);
    }
    for ([_][]const u8{ "true", "True", "TRUE", "yes", "YES", "on", "On", "1" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        var buf: [64]u8 = undefined;
        const ini = try std.fmt.bufPrint(&buf, "verify = {s}", .{text});
        try testing.expect((try parse(ini, .ini)).verify);
    }
}

test "comments are not part of a value" {
    try testing.expectEqual(8080, (try parse("port = 8080 # comment\n", .toml)).port);
    try testing.expect((try parse("verify = true # keep on\n", .toml)).verify);
    try testing.expectEqual(8080, (try parse("port: 8080 # comment\n", .yaml)).port);
    try testing.expect((try parse("verify: True # keep on\n", .yaml)).verify);
    try expectName("a # b", "name = \"a # b\" # c\n", .toml);
    try expectName("a # b", "name: \"a # b\" # c\n", .yaml);
}

test "what is not a value is an error" {
    for ([_]struct { []const u8, Format }{
        .{ "port = 65536\n", .toml },
        .{ "port = \"x\"\n", .toml },
        .{ "verify = \"maybe\"\n", .toml },
        .{ "level = \"loud\"\n", .toml },
        .{ "opt_level = \"loud\"\n", .toml },
        .{ "limit = -1\n", .toml },
        .{ "port: x\n", .yaml },
        .{ "verify: maybe\n", .yaml },
        .{ "{\"port\":65536}", .json },
        .{ "{\"verify\":\"\"}", .json },
        .{ "port = x\n", .ini },
        .{ "port=x\n", .properties },
    }) |case| {
        errdefer std.debug.print("{s}", .{case[0]});
        try testing.expectError(LoadError.InvalidValue, parse(case[0], case[1]));
    }
}

test "what a format does not define is an error" {
    for ([_]struct { []const u8, Format }{
        .{ "port 8080\n", .toml },
        .{ "name = a b\n", .toml },
        .{ "port = 1\nport = 2\n", .toml },
        .{ "just text\n", .yaml },
        .{ "port: 1\nport: 2\n", .yaml },
        .{ "name: \"a\n", .yaml },
        .{ "base: &b {port: 1}\n<<: *b\n", .yaml },
        .{ "a: &a [*a]\n", .yaml },
        .{ "\"text\"", .json },
        .{ "{\"port\":1", .json },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(LoadError.ParseError, parse(case[0], case[1]));
    }
}

test "nested keys do not set fields of the same name" {
    for ([_]struct { []const u8, Format }{
        .{ "port: 1000\nserver:\n  port: 2000\n", .yaml },
        .{ "port = 1000\n[server]\nport = 2000\n", .toml },
        .{ "port = 1000\nserver.port = 2000\n", .toml },
        .{ "{\"port\":1000,\"server\":{\"port\":2000}}", .json },
        .{ "port = 1000\n[server]\nport = 2000\n", .ini },
    }) |case| {
        const config = try parse(case[0], case[1]);
        try testing.expectEqual(1000, config.port);
        try testing.expectEqual(2000, config.@"server.port");
    }
}

test "strings keep their text" {
    try expectName("1.10", "name: 1.10\n", .yaml);
    try expectName("0123", "name: 0123\n", .yaml);
    try expectName("null", "name: \"null\"\n", .yaml);
    try expectName("True", "name: True\n", .yaml);
    try expectName("a: b", "name: 'a: b'\n", .yaml);
    try expectName("a\nb", "name: |-\n  a\n  b\n", .yaml);
    try expectName("a\"b\\c", "name = \"a\\\"b\\\\c\"\n", .toml);
    try expectName("1979-05-27T07:32:00+02:00", "name = 1979-05-27T07:32:00+02:00\n", .toml);
    try expectName("1979-05-27T07:32:00.5Z", "name = 1979-05-27T07:32:00.5Z\n", .toml);
}

test "null empties an optional and leaves others alone" {
    for ([_]struct { []const u8, Format }{
        .{ "limit: null\nport:\n", .yaml },
        .{ "limit: ~\nport: ~\n", .yaml },
        .{ "{\"limit\":null,\"port\":null}", .json },
    }) |case| {
        const config = try parse(case[0], case[1]);
        try testing.expectEqual(null, config.limit);
        try testing.expectEqual(1, config.port);
    }
}

test "large integers are read" {
    const max = std.math.maxInt(u64);
    try testing.expectEqual(max, (try parse("{\"big\":18446744073709551615}", .json)).big);
    try testing.expectEqual(max, (try parse("big: 18446744073709551615\n", .yaml)).big);
    try testing.expectError(LoadError.InvalidValue, parse("{\"big\":18446744073709551616}", .json));
}

test "nesting has a limit" {
    const deep = "[" ** 200_000 ++ "]" ** 200_000;
    try testing.expectError(LoadError.ParseError, parse(deep, .json));
    try testing.expectEqual(3, (try parse("{\"a\":" ++ "[" ** 50 ++ "]" ** 50 ++ ",\"port\":3}", .json)).port);
}

// ============================================================================
// Files
// ============================================================================

fn loadFile(name: []const u8, content: []const u8) !Config {
    var file = try TmpFile.init(name, content);
    defer file.deinit();
    var opts = options;
    opts.config_path = file.path(name);
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    var config = try loader.load(opts);
    config.name = "";
    return config;
}

test "a file that cannot be used is an error" {
    try testing.expectEqual(80, (try loadFile("c.toml", "port = 80\n")).port);
    try testing.expectError(LoadError.InvalidValue, loadFile("c.toml", "port = 80000\n"));
    try testing.expectError(LoadError.ParseError, loadFile("c.toml", "port = \n"));

    // Also one that was found in a search path.
    var file = try TmpFile.init("config.toml", "port = 80000\n");
    defer file.deinit();
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.addConfigPath(file.path(""));
    try testing.expectError(LoadError.InvalidValue, loader.load(options));
}

test "a directory in place of a file is an error" {
    var file = try TmpFile.init("x", "");
    defer file.deinit();
    try file.tmp.dir.createDirPath(testing.io, "config.toml");
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.addConfigPath(file.path(""));
    try testing.expectError(LoadError.IoError, loader.load(options));
}

test "a missing file is an error when it is not optional" {
    var file = try TmpFile.init("other", "");
    defer file.deinit();
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.addConfigPath(file.path(""));
    var opts = options;
    _ = try loader.load(opts);
    opts.optional = false;
    try testing.expectError(LoadError.FileNotFound, loader.load(opts));
}

test "configuration files may be symbolic links" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var file = try TmpFile.init("target", "port = 80\n");
    defer file.deinit();
    try file.tmp.dir.symLink(testing.io, "target", "config.toml", .{});
    try file.tmp.dir.writeFile(testing.io, .{ .sub_path = "env", .data = "PORT=81\n" });
    try file.tmp.dir.symLink(testing.io, "env", ".env", .{});
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.loadFromPath(file.path("config.toml"), .system);
    try testing.expectEqual(80, loader.config.port);
    try loader.loadDotEnv(file.path(".env"), .project);
    try testing.expectEqual(81, loader.config.port);
}

// ============================================================================
// Precedence
// ============================================================================

fn applyPortFlag(loader: *Loader(Config), port: []const u8) !void {
    var parser = loader_mod.FlagParser.init(testing.allocator);
    defer parser.deinit();
    try parser.string("port", null, "", null);
    try parser.parse(&.{ "--port", port });
    try loader.applyFlags(&parser);
}

test "flags win over files, whenever they are applied" {
    var file = try TmpFile.init("c.toml", "port = 80\nratio = 0.25\n");
    defer file.deinit();
    var opts = options;
    opts.config_path = file.path("c.toml");
    for ([_]bool{ true, false }) |first| {
        var loader = Loader(Config).init(testing.allocator);
        defer loader.deinit();
        if (first) try applyPortFlag(&loader, "90");
        _ = try loader.load(opts);
        if (!first) try applyPortFlag(&loader, "90");
        try testing.expectEqual(90, loader.config.port);
        try testing.expectEqualStrings("90", loader.get("port").?);
        try testing.expectEqual(0.25, loader.config.ratio);
    }
}

test "a flag that is not a value is an error" {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try testing.expectError(LoadError.InvalidValue, applyPortFlag(&loader, "x"));
}

test "the order of loading does not matter between sources" {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.parseContent("port = 1000\n", .toml, .user, "user");
    try loader.parseContent("port = 2000\n", .toml, .system, "system");
    try testing.expectEqual(1000, loader.config.port);
    try testing.expectEqualStrings("1000", loader.get("port").?);
    // Of two files of the same source, the last one counts.
    try loader.parseContent("port = 3000\n", .toml, .user, "other");
    try testing.expectEqual(3000, loader.config.port);
    try testing.expectEqualStrings("3000", loader.get("port").?);
}

test "get finds values whatever the case of their source" {
    var file = try TmpFile.init(".env", "PORT=81\n");
    defer file.deinit();
    for ([_]bool{ false, true }) |case_insensitive| {
        var loader = Loader(Config).init(testing.allocator);
        defer loader.deinit();
        loader.case_insensitive = case_insensitive;
        try loader.parseContent("port = 80\n", .toml, .system, "c.toml");
        try loader.loadDotEnv(file.path(".env"), .project);
        try testing.expectEqual(81, loader.config.port);
        try testing.expectEqualStrings("81", loader.get("port").?);
    }
}

test "a .env file wins over a project file and loses to the environment" {
    var file = try TmpFile.init(".env", "PORT=81\n");
    defer file.deinit();
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.loadDotEnv(file.path(".env"), .dotenv);
    try loader.parseContent("port = 80\n", .toml, .project, "config.toml");
    try testing.expectEqual(81, loader.config.port);
    try testing.expectEqualStrings("81", loader.get("port").?);
    try loader.parseContent("port = 82\n", .toml, .env, "environment");
    try testing.expectEqual(82, loader.config.port);
}

test "an environment variable that is not a value is an error" {
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.bindEnvSingle("port", "PATH");
    try testing.expectError(LoadError.InvalidValue, loader.load(options));
}

test "what is invalid can be left out" {
    var file = try TmpFile.init("config.toml", "port = 80000\nratio = 0.25\nlimit = 9\n");
    defer file.deinit();
    var opts = options;
    opts.on_invalid = .warn;
    var loader = Loader(Config).init(testing.allocator);
    defer loader.deinit();
    try loader.addConfigPath(file.path(""));
    const config = try loader.load(opts);
    try testing.expectEqual(1, config.port);
    try testing.expectEqual(0.25, config.ratio);
    try testing.expectEqual(9, config.limit);
    // The file named by the caller must be readable in any case.
    opts.config_path = file.path("other.toml");
    try testing.expectError(LoadError.FileNotFound, loader.load(opts));
}

test "the working directory can be left out" {
    // `zig build test` runs in the directory of the package.
    var loader = Loader(struct { version: []const u8 = "" }).init(testing.allocator);
    defer loader.deinit();
    var opts = options;
    opts.filename = "test/fixtures/config.toml";
    opts.optional = false;
    _ = try loader.load(opts);
    opts.use_cwd = false;
    try testing.expectError(LoadError.FileNotFound, loader.load(opts));
}
