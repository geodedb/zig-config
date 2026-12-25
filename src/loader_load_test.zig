// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for loader.zig: what is taken from a source, what is an error, and
//! which source wins.

const std = @import("std");
const loader_mod = @import("loader.zig");

const testing = std.testing;
const Loader = loader_mod.Loader;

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
