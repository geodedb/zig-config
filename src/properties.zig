// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! # Java Properties Format Parser
//!
//! Parses Java .properties configuration files with support for:
//! - Key-value pairs: key=value or key:value or key value
//! - Comments: # comment or ! comment
//! - Multiline values with backslash continuation
//! - Unicode escapes: \uXXXX
//! - Special character escapes: \t, \n, \r, \\
//!
//! Example .properties file:
//! ```properties
//! # Database configuration
//! database.host=localhost
//! database.port=5432
//! database.name=myapp
//!
//! # Server settings
//! server.host=0.0.0.0
//! server.port=8080
//! server.message=Hello \
//!     World
//! ```

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const secret = @import("secret.zig");
const limits = @import("limits.zig");

// Security: Import helpers for symlink and path traversal protection (CWE-59, CWE-22, #72, #74)
const isPathSafe = secret.isPathSafe;

/// Properties parsing errors
pub const PropertiesError = error{
    InvalidSyntax,
    InvalidEscape,
    InvalidUnicodeEscape,
    OutOfMemory,
};

/// Parsed properties document
pub const Properties = struct {
    allocator: Allocator,
    /// Key-value pairs
    values: std.StringHashMap([]const u8),
    /// Arena for string storage
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: Allocator) Properties {
        return .{
            .allocator = allocator,
            .values = std.StringHashMap([]const u8).init(allocator),
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *Properties) void {
        self.values.deinit();
        self.arena.deinit();
    }

    /// Get a value by key
    pub fn get(self: *const Properties, key: []const u8) ?[]const u8 {
        return self.values.get(key);
    }

    /// Check if a key exists
    pub fn has(self: *const Properties, key: []const u8) bool {
        return self.values.contains(key);
    }

    /// Get all keys
    pub fn keys(self: *const Properties) ![]const []const u8 {
        var result: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer result.deinit(self.allocator);

        var iter = self.values.keyIterator();
        while (iter.next()) |key| {
            try result.append(self.allocator, key.*);
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Get number of properties
    pub fn count(self: *const Properties) usize {
        return self.values.count();
    }

    /// Iterator over key-value pairs
    pub fn iterator(self: *const Properties) std.StringHashMap([]const u8).Iterator {
        return self.values.iterator();
    }
};

/// Parse properties content from a string
pub fn parse(allocator: Allocator, content: []const u8) PropertiesError!Properties {
    var props = Properties.init(allocator);
    errdefer props.deinit();

    var lines = mem.splitScalar(u8, content, '\n');
    var pending_key: ?[]const u8 = null;
    var pending_value: std.ArrayListUnmanaged(u8) = .empty;
    defer pending_value.deinit(allocator);

    // P-NEW-03: Hoist the per-line scratch buffers out of the loop and reuse
    // their capacity (`clearRetainingCapacity`) instead of allocating and
    // freeing a fresh ArrayList for every key/value on every line.
    var key_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer key_buf.deinit(allocator);
    var value_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer value_buf.deinit(allocator);

    while (lines.next()) |raw_line| {
        var line = mem.trimEnd(u8, raw_line, "\r");

        // Handle line continuation
        if (pending_key != null) {
            // Continue previous line - trim leading whitespace
            line = mem.trimStart(u8, line, " \t");
            const continues = isContinued(line);
            const line_content = if (continues) line[0 .. line.len - 1] else line;

            try appendUnescaped(allocator, &pending_value, line_content);

            if (!continues) {
                // End of multiline value
                const owned_value = props.arena.allocator().dupe(u8, pending_value.items) catch return PropertiesError.OutOfMemory;
                props.values.put(pending_key.?, owned_value) catch return PropertiesError.OutOfMemory;
                pending_key = null;
                pending_value.clearRetainingCapacity();
            }
            continue;
        }

        // Skip leading whitespace
        const trimmed = mem.trimStart(u8, line, " \t");

        // Skip empty lines and comments
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#' or trimmed[0] == '!') continue;

        // Find separator (=, :, or first whitespace)
        var key_end: usize = 0;
        while (key_end < trimmed.len) : (key_end += 1) {
            switch (trimmed[key_end]) {
                '=', ':', ' ', '\t' => break,
                '\\' => key_end += 1, // skip the escaped character
                else => {},
            }
        }
        key_end = @min(key_end, trimmed.len);

        {
            const raw_key = trimmed[0..key_end];
            var raw_value = mem.trimStart(u8, trimmed[key_end..], " \t");
            if (raw_value.len > 0 and (raw_value[0] == '=' or raw_value[0] == ':')) {
                raw_value = mem.trimStart(u8, raw_value[1..], " \t");
            }

            // Unescape key
            key_buf.clearRetainingCapacity();
            try appendUnescaped(allocator, &key_buf, raw_key);
            const owned_key = props.arena.allocator().dupe(u8, key_buf.items) catch return PropertiesError.OutOfMemory;

            // Check for line continuation
            const continues = isContinued(raw_value);
            const value_content = if (continues) raw_value[0 .. raw_value.len - 1] else raw_value;

            if (continues) {
                pending_key = owned_key;
                try appendUnescaped(allocator, &pending_value, value_content);
            } else {
                value_buf.clearRetainingCapacity();
                try appendUnescaped(allocator, &value_buf, value_content);
                const owned_value = props.arena.allocator().dupe(u8, value_buf.items) catch return PropertiesError.OutOfMemory;
                props.values.put(owned_key, owned_value) catch return PropertiesError.OutOfMemory;
            }
        }
    }

    // The last line ended in a backslash.
    if (pending_key) |key| {
        const owned_value = props.arena.allocator().dupe(u8, pending_value.items) catch return PropertiesError.OutOfMemory;
        props.values.put(key, owned_value) catch return PropertiesError.OutOfMemory;
    }

    return props;
}

/// Whether the line ends in a backslash that is not escaped itself.
fn isContinued(line: []const u8) bool {
    const without = mem.trimEnd(u8, line, "\\");
    return (line.len - without.len) % 2 == 1;
}

/// The code unit after `\u` at `pos`
fn parseCodeUnit(input: []const u8, pos: usize) PropertiesError!u16 {
    if (pos + 6 > input.len) return PropertiesError.InvalidUnicodeEscape;
    const hex = input[pos + 2 ..][0..4];
    for (hex) |c| {
        if (!std.ascii.isHex(c)) return PropertiesError.InvalidUnicodeEscape;
    }
    return std.fmt.parseInt(u16, hex, 16) catch return PropertiesError.InvalidUnicodeEscape;
}

/// Append string with escape sequence processing
fn appendUnescaped(allocator: Allocator, buf: *std.ArrayListUnmanaged(u8), input: []const u8) PropertiesError!void {
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '\\' and i + 1 < input.len) {
            const next = input[i + 1];
            switch (next) {
                't' => {
                    buf.append(allocator, '\t') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                'n' => {
                    buf.append(allocator, '\n') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                'r' => {
                    buf.append(allocator, '\r') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                '\\' => {
                    buf.append(allocator, '\\') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                '=' => {
                    buf.append(allocator, '=') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                ':' => {
                    buf.append(allocator, ':') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                ' ' => {
                    buf.append(allocator, ' ') catch return PropertiesError.OutOfMemory;
                    i += 2;
                },
                'u' => {
                    // Unicode escape \uXXXX, two of them for a surrogate pair
                    var units = [2]u16{ try parseCodeUnit(input, i), 0 };
                    var codepoint: u21 = units[0];
                    i += 6;
                    if (std.unicode.utf16IsHighSurrogate(units[0])) {
                        if (!mem.startsWith(u8, input[i..], "\\u")) return PropertiesError.InvalidUnicodeEscape;
                        units[1] = try parseCodeUnit(input, i);
                        codepoint = std.unicode.utf16DecodeSurrogatePair(&units) catch return PropertiesError.InvalidUnicodeEscape;
                        i += 6;
                    }
                    var utf8_buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch return PropertiesError.InvalidUnicodeEscape;
                    buf.appendSlice(allocator, utf8_buf[0..len]) catch return PropertiesError.OutOfMemory;
                },
                else => {
                    // Unknown escape, keep as-is
                    buf.append(allocator, input[i]) catch return PropertiesError.OutOfMemory;
                    i += 1;
                },
            }
        } else {
            buf.append(allocator, input[i]) catch return PropertiesError.OutOfMemory;
            i += 1;
        }
    }
}

/// Parse properties from a file
/// Security: Validates path (CWE-22, #74); follows symbolic links
pub fn parseFile(allocator: Allocator, path: []const u8) !Properties {
    // Security: Validate path does not contain traversal sequences (CWE-22, #74)
    if (!isPathSafe(path)) {
        return error.PathTraversalDetected;
    }

    const file = try secret.openConfigFile(path);
    const pio = std.Io.Threaded.global_single_threaded.io();
    defer file.close(pio);

    const content = try secret.readFileToEnd(file, allocator, limits.MAX_CONFIG_FILE_SIZE);
    defer allocator.free(content);

    return parse(allocator, content);
}

/// Serialize properties to string format
pub fn serialize(props: *const Properties, allocator: Allocator) ![]u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);

    var iter = props.values.iterator();
    while (iter.next()) |entry| {
        try result.appendSlice(allocator, entry.key_ptr.*);
        try result.append(allocator, '=');
        try result.appendSlice(allocator, entry.value_ptr.*);
        try result.append(allocator, '\n');
    }

    return result.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

test "parse simple properties" {
    const content =
        \\database.host=localhost
        \\database.port=5432
        \\server.host=0.0.0.0
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("localhost", props.get("database.host").?);
    try std.testing.expectEqualStrings("5432", props.get("database.port").?);
    try std.testing.expectEqualStrings("0.0.0.0", props.get("server.host").?);
}

test "parse properties with colon separator" {
    const content =
        \\key1:value1
        \\key2 : value2
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("value1", props.get("key1").?);
    try std.testing.expectEqualStrings("value2", props.get("key2").?);
}

test "parse properties with comments" {
    const content =
        \\# This is a comment
        \\! This is also a comment
        \\key=value
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqual(@as(usize, 1), props.count());
    try std.testing.expectEqualStrings("value", props.get("key").?);
}

test "parse properties with escape sequences" {
    const content =
        \\path=C:\\Users\\test
        \\message=Hello\tWorld
        \\newline=Line1\nLine2
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("C:\\Users\\test", props.get("path").?);
    try std.testing.expectEqualStrings("Hello\tWorld", props.get("message").?);
    try std.testing.expectEqualStrings("Line1\nLine2", props.get("newline").?);
}

test "parse properties with unicode escape" {
    const content =
        \\greeting=Hello \u0057orld
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("Hello World", props.get("greeting").?);
}

test "parse multiline properties" {
    const content =
        \\message=Hello \
        \\    World
        \\other=value
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("Hello World", props.get("message").?);
    try std.testing.expectEqualStrings("value", props.get("other").?);
}

test "properties keys" {
    const content =
        \\key1=value1
        \\key2=value2
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    const all_keys = try props.keys();
    defer std.testing.allocator.free(all_keys);

    try std.testing.expectEqual(@as(usize, 2), all_keys.len);
}

test "properties has" {
    const content =
        \\existing=value
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expect(props.has("existing"));
    try std.testing.expect(!props.has("nonexistent"));
}

test "parse empty value" {
    const content =
        \\empty=
        \\novalue
    ;

    var props = try parse(std.testing.allocator, content);
    defer props.deinit();

    try std.testing.expectEqualStrings("", props.get("empty").?);
}

fn expectProperty(want: ?[]const u8, content: []const u8) !void {
    var props = try parse(std.testing.allocator, content);
    defer props.deinit();
    if (want) |w| try std.testing.expectEqualStrings(w, props.get("a") orelse return error.TestUnexpectedResult) else try std.testing.expectEqual(null, props.get("a"));
}

test "an escaped backslash at the end of a line does not continue it" {
    var props = try parse(std.testing.allocator, "a=C:\\\\\nb=2\n");
    defer props.deinit();
    try std.testing.expectEqualStrings("C:\\", props.get("a").?);
    try std.testing.expectEqualStrings("2", props.get("b").?);
    try expectProperty("x\\y", "a=x\\\\\\\n  y\n");
}

test "the last line may be continued" {
    try expectProperty("x", "a=x\\");
}

test "separators after an escaped backslash" {
    var props = try parse(std.testing.allocator, "k\\\\=v\nx\\ y=z\n");
    defer props.deinit();
    try std.testing.expectEqualStrings("v", props.get("k\\").?);
    try std.testing.expectEqualStrings("z", props.get("x y").?);
    var trailing = try parse(std.testing.allocator, "x\\ = z\n");
    defer trailing.deinit();
    try std.testing.expectEqualStrings("z", trailing.get("x ").?);
}

test "a key without a separator has an empty value" {
    try expectProperty("", "a\n");
}

test "surrogate pairs" {
    try expectProperty("\u{1F600}!", "a=\\uD83D\\uDE00!\n");
    for ([_][]const u8{ "a=\\uD83D\n", "a=\\uD83Dx\n", "a=\\uDE00\n", "a=\\u+12F\n", "a=\\u12\n" }) |content| {
        try std.testing.expectError(PropertiesError.InvalidUnicodeEscape, parse(std.testing.allocator, content));
    }
}
