// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! # Config Loader Module
//!
//! Configuration loading with XDG support, precedence rules,
//! and multiple format support. Provides Viper-like features including:
//! - Runtime Set() and SetDefault()
//! - Key aliases
//! - Case-insensitive key access
//! - Environment variable binding (BindEnv, AutomaticEnv)
//! - IsSet() to check explicit values
//!
//! ## Security Considerations
//!
//! **Parser Limits (CWE-400):** This module imposes the following limits to
//! prevent resource exhaustion from malicious configuration files:
//!
//! - **File size limit:** 1 MB maximum per configuration file
//! - **Nesting depth:** 128 levels (TOML, YAML, JSON)
//! - **String length:** No explicit limit; bounded by file size limit
//! - **Array elements:** No explicit limit; bounded by memory allocation
//!
//! The underlying Zig standard library parsers (std.json) have their own
//! recursion limits. For untrusted configuration sources, consider:
//!
//! - Validating file sizes before loading
//! - Using schema validation after parsing
//! - Running config loading in a separate process with resource limits
//!
//! This limitation is documented per security review (#54).

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const xdg = @import("xdg.zig");
const environ = @import("environ.zig");
const provenance = @import("provenance.zig");
const flags_mod = @import("flags.zig");
const ini_mod = @import("ini.zig");
const properties_mod = @import("properties.zig");
const secret = @import("secret.zig");
const limits = @import("limits.zig");
const dotenv_mod = @import("dotenv.zig");
const toml = @import("toml");
const yaml = @import("yaml");

const Source = provenance.Source;
const ProvenanceTracker = provenance.ProvenanceTracker;

// Re-export flags types
pub const FlagParser = flags_mod.FlagParser;
pub const Flag = flags_mod.Flag;
pub const FlagValue = flags_mod.FlagValue;
pub const FlagError = flags_mod.FlagError;

/// Configuration loading errors
pub const LoadError = error{
    FileNotFound,
    ParseError,
    InvalidValue,
    MissingRequired,
    IoError,
    OutOfMemory,
    /// The path contains `..`
    PathTraversalDetected,
};

/// What to do about files that cannot be read and values that do not fit
/// their field. There is a warning in the log either way; it names the file
/// and the key, never the value.
pub const OnInvalid = enum {
    /// Return the error.
    fail,
    /// Go on without the file or the value.
    warn,
};

/// Supported configuration formats
pub const Format = enum {
    json,
    toml,
    yaml,
    ini,
    properties,
    auto,

    pub fn fromExtension(path: []const u8) Format {
        if (mem.endsWith(u8, path, ".json")) return .json;
        if (mem.endsWith(u8, path, ".toml")) return .toml;
        if (mem.endsWith(u8, path, ".yaml") or mem.endsWith(u8, path, ".yml")) return .yaml;
        if (mem.endsWith(u8, path, ".ini")) return .ini;
        if (mem.endsWith(u8, path, ".properties")) return .properties;
        return .auto; // Unknown extension: use auto-detection rather than silent .toml default
    }
};

/// Configuration loading options
pub const LoadOptions = struct {
    /// Application name (for XDG paths)
    app_name: []const u8,
    /// Configuration filename (e.g., "config.toml")
    filename: []const u8 = "config.toml",
    /// Environment variable prefix (e.g., "MYAPP_")
    env_prefix: []const u8 = "",
    /// Whether to use XDG directories
    use_xdg: bool = true,
    /// Whether missing config files are allowed. If not, there must be at
    /// least one of those that are looked for.
    optional: bool = true,
    /// Specific config file. It must exist, and its values take precedence
    /// over those of the files that are found.
    config_path: ?[]const u8 = null,
    /// Whether to read `filename` (if there are no search paths) and `.env`
    /// in the working directory
    use_cwd: bool = true,
    /// Unreadable files and invalid values. A missing file is neither.
    on_invalid: OnInvalid = .fail,
    /// Enable case-insensitive key access (Viper-like)
    case_insensitive: bool = false,
    /// Key delimiter for nested keys (default: ".")
    /// Set to null to disable nested key support (#40)
    key_delimiter: ?[]const u8 = ".",
    /// Try loading extensionless config file (#44)
    /// If true, will try to detect format from content
    allow_extensionless: bool = false,
};

/// Environment key replacement rule
pub const KeyReplacement = struct {
    from: []const u8,
    to: []const u8,
};

/// Environment key replacer configuration
pub const EnvKeyReplacer = struct {
    /// Replacement rules (e.g., "." -> "_")
    replacements: []const KeyReplacement = &.{},
    /// Convert to uppercase
    to_upper: bool = true,
};

/// Configuration loader with Viper-like features.
///
/// `T` must be a struct type where every field has a default value.  The loader
/// populates fields from configuration files, environment variables, flags, and
/// runtime overrides. Whatever the order in which they are applied, the source
/// with the highest precedence wins: overrides > flags > environment > `.env` >
/// project file (also `config_path`) > user file > system file > `setDefault` >
/// defaults in `T`; of two values of the same source, the later one.
///
/// Field types supported: `bool`, integer types, float types, enums,
/// `[]const u8` (strings), and `?T` optionals wrapping any of these.  Other
/// field types and fields without defaults cause a compile error when the
/// loader is instantiated.  A nested value sets the field whose name is its
/// path, such as `@"server.port"`; keys without a field are ignored.
pub fn Loader(comptime T: type) type {
    for (@typeInfo(T).@"struct".fields) |field| {
        if (!isSupportedType(field.type)) @compileError("config.Loader: field '" ++ field.name ++ "' of " ++ @typeName(T) ++ " has the unsupported type " ++ @typeName(field.type));
    }
    return struct {
        allocator: Allocator,
        tracker: ProvenanceTracker,
        config: T,
        /// Whether case-insensitive mode is enabled
        case_insensitive: bool = false,
        /// Key aliases (alias -> canonical key)
        aliases: std.StringHashMap([]const u8),
        /// Explicit env bindings (key -> env var names)
        env_bindings: std.StringHashMap([]const []const u8),
        /// Whether automatic env discovery is enabled
        automatic_env_enabled: bool = false,
        /// Prefix for automatic env discovery
        automatic_env_prefix: []const u8 = "",
        /// Environment key replacer
        env_key_replacer: ?EnvKeyReplacer = null,
        /// Runtime overrides (Set values)
        overrides: std.StringHashMap([]const u8),
        /// Runtime defaults (SetDefault values)
        runtime_defaults: std.StringHashMap([]const u8),
        /// Arena for string allocations
        arena: std.heap.ArenaAllocator,
        /// Strings of the settings that `reset` keeps
        settings_arena: std.heap.ArenaAllocator,
        /// Search paths for config files (Viper's AddConfigPath)
        search_paths: std.ArrayListUnmanaged([]const u8),
        /// Config file name without extension (Viper's SetConfigName)
        config_name: ?[]const u8 = null,
        /// Key delimiter for nested keys (#40)
        key_delimiter: []const u8 = ".",
        /// Set by `load`; for the other functions it can be set directly
        on_invalid: OnInvalid = .fail,

        const Self = @This();

        /// Initialize a new loader
        pub fn init(allocator: Allocator) Self {
            return .{
                .allocator = allocator,
                .tracker = ProvenanceTracker.init(allocator),
                .config = .{},
                .aliases = std.StringHashMap([]const u8).init(allocator),
                .env_bindings = std.StringHashMap([]const []const u8).init(allocator),
                .overrides = std.StringHashMap([]const u8).init(allocator),
                .runtime_defaults = std.StringHashMap([]const u8).init(allocator),
                .arena = std.heap.ArenaAllocator.init(allocator),
                .settings_arena = std.heap.ArenaAllocator.init(allocator),
                .search_paths = .empty,
            };
        }

        /// Deinitialize the loader
        pub fn deinit(self: *Self) void {
            self.tracker.deinit();
            self.aliases.deinit();
            self.env_bindings.deinit();
            self.overrides.deinit();
            self.runtime_defaults.deinit();
            self.search_paths.deinit(self.allocator);
            self.arena.deinit();
            self.settings_arena.deinit();
        }

        /// Reset the loader to initial state, freeing all loaded values
        /// This allows reloading configuration without creating a new loader
        pub fn reset(self: *Self) void {
            // Free arena memory and reinitialize
            _ = self.arena.reset(.free_all);
            // Clear tracker
            self.tracker.values.clearAndFree();
            // Reset config to defaults
            self.config = .{};
            // Clear overrides and defaults (they used arena memory)
            self.overrides.clearRetainingCapacity();
            self.runtime_defaults.clearRetainingCapacity();
            // Clear search paths (they used arena memory)
            self.search_paths.clearRetainingCapacity();
            self.config_name = null;
            // Aliases, env bindings, automatic env and the key delimiter are
            // settings and stay (their strings are in `settings_arena`).
        }

        /// A new loader with the same settings: aliases, bindings, search
        /// paths, and what `set`, `setDefault` and flags have set. Values
        /// from files and the environment are not copied.
        pub fn cloneSettings(self: *const Self, allocator: Allocator) LoadError!Self {
            var copy = Self.init(allocator);
            errdefer copy.deinit();
            copy.case_insensitive = self.case_insensitive;
            copy.on_invalid = self.on_invalid;
            copy.env_key_replacer = self.env_key_replacer;

            var aliases = self.aliases.iterator();
            while (aliases.next()) |entry| try copy.registerAlias(entry.key_ptr.*, entry.value_ptr.*);
            var bindings = self.env_bindings.iterator();
            while (bindings.next()) |entry| try copy.bindEnv(entry.key_ptr.*, entry.value_ptr.*);
            if (self.automatic_env_enabled) try copy.automaticEnv(self.automatic_env_prefix);
            try copy.setKeyDelimiter(self.key_delimiter);
            for (self.search_paths.items) |path| try copy.addConfigPath(path);
            if (self.config_name) |name| try copy.setConfigName(name);

            var defaults = self.runtime_defaults.iterator();
            while (defaults.next()) |entry| try copy.setDefault(entry.key_ptr.*, entry.value_ptr.*);
            var overrides = self.overrides.iterator();
            while (overrides.next()) |entry| try copy.set(entry.key_ptr.*, entry.value_ptr.*);
            var values = self.tracker.values.iterator();
            while (values.next()) |entry| {
                const value = entry.value_ptr;
                if (value.source == .flag) try copy.setField(entry.key_ptr.*, value.value, .flag, value.source_path orelse "");
            }
            return copy;
        }

        // =====================================================================
        // Viper-like Value Management
        // =====================================================================

        /// Set a value explicitly (highest precedence - like Viper's Set)
        /// This value will override all other sources including flags and env vars.
        pub fn set(self: *Self, key: []const u8, value: []const u8) !void {
            const norm_key = try self.ownKey(&self.arena, key);
            const owned_value = try self.arena.allocator().dupe(u8, value);
            try self.overrides.put(norm_key, owned_value);
            try self.track(norm_key, owned_value, .override, "set()");
        }

        /// Set a default value at runtime (lowest precedence - like Viper's SetDefault)
        /// This is lower precedence than struct defaults and will only apply
        /// if no other source provides a value.
        pub fn setDefault(self: *Self, key: []const u8, value: []const u8) !void {
            const norm_key = try self.ownKey(&self.arena, key);
            const owned_value = try self.arena.allocator().dupe(u8, value);
            try self.runtime_defaults.put(norm_key, owned_value);
            // Only set in tracker if no value exists yet
            if (self.tracker.get(norm_key) == null) {
                try self.tracker.set(norm_key, owned_value, .runtime_default, "setDefault()");
            }
        }

        /// Register a key alias (like Viper's RegisterAlias)
        /// After registration, both keys reference the same value.
        pub fn registerAlias(self: *Self, alias: []const u8, canonical: []const u8) !void {
            const owned_alias = try self.ownKey(&self.settings_arena, alias);
            const owned_canonical = try self.ownKey(&self.settings_arena, canonical);
            try self.aliases.put(owned_alias, owned_canonical);
        }

        /// Check if a key has been explicitly set (not just default)
        /// Returns true if the key was set from any source other than default.
        pub fn isSet(self: *const Self, key: []const u8) bool {
            var nbuf: [256]u8 = undefined;
            const norm_key = self.normalizeKeyTransient(key, &nbuf);
            const resolved_key = self.resolveAlias(norm_key);

            if (self.tracker.get(resolved_key)) |tracked| {
                return tracked.source != .default and tracked.source != .runtime_default;
            }
            return false;
        }

        /// Check if a key exists (including defaults)
        pub fn has(self: *const Self, key: []const u8) bool {
            var nbuf: [256]u8 = undefined;
            const norm_key = self.normalizeKeyTransient(key, &nbuf);
            const resolved_key = self.resolveAlias(norm_key);
            return self.tracker.get(resolved_key) != null;
        }

        /// Get a string value by key
        pub fn get(self: *const Self, key: []const u8) ?[]const u8 {
            var nbuf: [256]u8 = undefined;
            const norm_key = self.normalizeKeyTransient(key, &nbuf);
            const resolved_key = self.resolveAlias(norm_key);

            if (self.tracker.get(resolved_key)) |tracked| {
                return tracked.value;
            }
            return null;
        }

        /// Look up a configuration value by a dot-delimited or bracket-notation path.
        ///
        /// Supports two notations:
        ///   - Dot-delimited:  `"servers.0.host"` (native storage format)
        ///   - Bracket:        `"servers[0].host"` (normalized to dot form before lookup)
        ///
        /// Returns `null` if the path does not match any stored key. Paths longer
        /// than 512 bytes in bracket notation also return `null`.
        ///
        /// GAP-0041: JSON arrays are flattened into dot-delimited numeric-index
        /// keys by applyJsonValue (e.g., "ports.0", "servers.1.host"), so a
        /// direct `get()` call already matches the stored format.
        pub fn getPath(self: *const Self, path: []const u8) ?[]const u8 {
            // Direct lookup (handles dot-delimited paths natively)
            if (self.get(path)) |value| {
                return value;
            }

            // Normalize bracket notation: "a[0].b" -> "a.0.b"
            if (mem.indexOf(u8, path, "[")) |_| {
                var norm_buf: [512]u8 = undefined;
                var len: usize = 0;
                for (path) |c| {
                    if (len >= norm_buf.len) return null; // Path too long
                    if (c == '[') {
                        norm_buf[len] = '.';
                        len += 1;
                    } else if (c == ']') {
                        // skip closing bracket
                    } else {
                        norm_buf[len] = c;
                        len += 1;
                    }
                }
                return self.get(norm_buf[0..len]);
            }

            return null;
        }

        /// Get all keys that have been set (Viper's AllKeys)
        /// Returns a slice of all configuration keys
        pub fn allKeys(self: *const Self) ![]const []const u8 {
            var keys: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer keys.deinit(self.allocator);
            // INFO-5: Pre-allocate capacity since tracker value count is known
            try keys.ensureTotalCapacity(self.allocator, @intCast(self.tracker.values.count()));

            // Get keys from tracker
            var iter = self.tracker.values.keyIterator();
            while (iter.next()) |key| {
                try keys.append(self.allocator, key.*);
            }

            return keys.toOwnedSlice(self.allocator);
        }

        /// Get all settings as a string hashmap (Viper's AllSettings)
        /// Returns all configuration key-value pairs
        pub fn allSettings(self: *const Self) !std.StringHashMap([]const u8) {
            var settings = std.StringHashMap([]const u8).init(self.allocator);
            errdefer settings.deinit();
            // INFO-5: Pre-allocate capacity since tracker value count is known
            try settings.ensureTotalCapacity(@intCast(self.tracker.values.count()));

            var iter = self.tracker.values.iterator();
            while (iter.next()) |entry| {
                try settings.put(entry.key_ptr.*, entry.value_ptr.value);
            }

            return settings;
        }

        /// Extract a sub-configuration by prefix (Viper's Sub)
        /// Returns a new map containing only keys with the given prefix,
        /// with the prefix stripped from key names
        pub fn sub(self: *const Self, prefix: []const u8) !std.StringHashMap([]const u8) {
            var result = std.StringHashMap([]const u8).init(self.allocator);
            errdefer result.deinit();

            // R-06: Use shared buildPrefixWithDot helper (stack buffer + heap fallback)
            var dot_buf: [256]u8 = undefined;
            const pwd = try buildPrefixWithDot(self.allocator, &dot_buf, prefix);
            defer if (pwd.heap_alloc) |h| self.allocator.free(h);
            const prefix_with_dot = pwd.slice;

            var iter = self.tracker.values.iterator();
            while (iter.next()) |entry| {
                const key = entry.key_ptr.*;
                if (mem.startsWith(u8, key, prefix_with_dot)) {
                    const sub_key = key[prefix_with_dot.len..];
                    if (sub_key.len > 0) {
                        try result.put(sub_key, entry.value_ptr.value);
                    }
                }
            }

            return result;
        }

        /// Check if a sub-configuration exists
        pub fn hasSub(self: *const Self, prefix: []const u8) bool {
            // R-06: Use shared buildPrefixWithDot helper (stack buffer + heap fallback)
            var dot_buf: [256]u8 = undefined;
            const pwd = buildPrefixWithDot(self.allocator, &dot_buf, prefix) catch return false;
            defer if (pwd.heap_alloc) |h| self.allocator.free(h);
            const prefix_with_dot = pwd.slice;

            var iter = self.tracker.values.keyIterator();
            while (iter.next()) |key| {
                if (mem.startsWith(u8, key.*, prefix_with_dot)) {
                    return true;
                }
            }
            return false;
        }

        // =====================================================================
        // Config Path Management (Viper's AddConfigPath/SetConfigName)
        // =====================================================================

        /// Add a path to search for config files (Viper's AddConfigPath)
        /// Paths are searched in the order they are added.
        pub fn addConfigPath(self: *Self, path: []const u8) !void {
            const owned_path = try self.arena.allocator().dupe(u8, path);
            try self.search_paths.append(self.allocator, owned_path);
        }

        /// Set the config file name without extension (Viper's SetConfigName)
        /// When searching, the loader will try this name with supported extensions
        /// (.json, .yaml, .yml, .toml)
        pub fn setConfigName(self: *Self, name: []const u8) !void {
            self.config_name = try self.arena.allocator().dupe(u8, name);
        }

        /// Set the key delimiter for nested keys (#40)
        /// Use "/" for path-like keys, ":" for namespace-style, etc.
        /// Set to "" to disable nested key parsing
        pub fn setKeyDelimiter(self: *Self, delimiter: []const u8) !void {
            self.key_delimiter = try self.settings_arena.allocator().dupe(u8, delimiter);
        }

        /// Get current key delimiter
        pub fn getKeyDelimiter(self: *const Self) []const u8 {
            return self.key_delimiter;
        }

        /// Get all configured search paths
        pub fn getSearchPaths(self: *const Self) []const []const u8 {
            return self.search_paths.items;
        }

        /// Check file existence using a stack buffer for path construction (T-04),
        /// falling back to heap only when the path exceeds the buffer size.
        fn tryAccessPath(self: *Self, comptime fmt: []const u8, args: anytype) LoadError!?[]const u8 {
            var path_buf: [1024]u8 = undefined;
            var heap_path: ?[]u8 = null;
            defer if (heap_path) |h| self.allocator.free(h);
            const full_path = std.fmt.bufPrint(&path_buf, fmt, args) catch blk: {
                const h = std.fmt.allocPrint(self.allocator, fmt, args) catch return LoadError.OutOfMemory;
                heap_path = h;
                break :blk h;
            };
            std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), full_path, .{}) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => {
                    std.log.warn("config: cannot look for {s}: {t}", .{ full_path, err });
                    return if (self.on_invalid == .warn) null else LoadError.IoError;
                },
            };
            return self.arena.allocator().dupe(u8, full_path) catch return LoadError.OutOfMemory;
        }

        /// The first config file in the search paths, or null if there is
        /// none; also without an extension if allowed (#44).
        fn findConfigFile(self: *Self, filename: []const u8, allow_extensionless: bool) LoadError!?[]const u8 {
            const extensions = [_][]const u8{ ".toml", ".yaml", ".yml", ".json", ".ini", ".properties" };

            // If we have a config name set, use it with extensions
            if (self.config_name) |name| {
                for (self.search_paths.items) |search_path| {
                    // Try with extensions first
                    for (extensions) |ext| {
                        if (try self.tryAccessPath("{s}/{s}{s}", .{ search_path, name, ext })) |p| return p;
                    }

                    // Try extensionless if allowed (#44)
                    if (allow_extensionless) {
                        if (try self.tryAccessPath("{s}/{s}", .{ search_path, name })) |p| return p;
                    }
                }
            }

            // Otherwise, use the provided filename
            for (self.search_paths.items) |search_path| {
                if (try self.tryAccessPath("{s}/{s}", .{ search_path, filename })) |p| return p;
            }

            // Try extensionless in search paths (#44)
            if (allow_extensionless) {
                // Extract base name without extension from filename
                const base_name = getBaseName(filename);
                for (self.search_paths.items) |search_path| {
                    if (try self.tryAccessPath("{s}/{s}", .{ search_path, base_name })) |p| return p;
                }
            }

            return null;
        }

        // =====================================================================
        // Environment Variable Binding (Viper-like)
        // =====================================================================

        /// Bind a config key to specific environment variable(s)
        /// Like Viper's BindEnv - explicitly maps a key to env vars.
        pub fn bindEnv(self: *Self, key: []const u8, env_vars: []const []const u8) !void {
            const settings = self.settings_arena.allocator();
            const norm_key = try self.ownKey(&self.settings_arena, key);

            // Copy env var names
            const owned_vars = try settings.alloc([]const u8, env_vars.len);
            for (env_vars, 0..) |env_var, i| {
                owned_vars[i] = try settings.dupe(u8, env_var);
            }

            try self.env_bindings.put(norm_key, owned_vars);
        }

        /// Bind a config key to a single environment variable
        pub fn bindEnvSingle(self: *Self, key: []const u8, env_var: []const u8) !void {
            try self.bindEnv(key, &.{env_var});
        }

        /// Enable automatic environment variable discovery with prefix
        /// Like Viper's AutomaticEnv - auto-discovers all prefixed env vars.
        pub fn automaticEnv(self: *Self, prefix: []const u8) !void {
            self.automatic_env_enabled = true;
            self.automatic_env_prefix = try self.settings_arena.allocator().dupe(u8, prefix);
        }

        /// Set the environment key replacer
        /// Like Viper's SetEnvKeyReplacer - transforms key names for env lookup.
        pub fn setEnvKeyReplacer(self: *Self, replacer: EnvKeyReplacer) void {
            self.env_key_replacer = replacer;
        }

        // =====================================================================
        // Command-Line Flag Integration (Viper-like BindPFlag)
        // =====================================================================

        /// Apply parsed flags to configuration
        /// Flags have second-highest precedence (after override/set)
        pub fn applyFlags(self: *Self, parser: *const FlagParser) LoadError!void {
            for (parser.getValues()) |fv| {
                try self.setField(fv.key, fv.value, .flag, fv.from_flag);
            }
        }

        /// Create a flag parser pre-configured for this config type
        /// Returns a parser with flags for each struct field
        pub fn createFlagParser(self: *Self) !FlagParser {
            var parser = FlagParser.init(self.allocator);
            errdefer parser.deinit();

            const info = @typeInfo(T);
            inline for (info.@"struct".fields) |field| {
                if (field.type == bool) {
                    try parser.boolean(field.name, null, "");
                } else {
                    try parser.string(field.name, null, "", null);
                }
            }

            return parser;
        }

        // =====================================================================
        // Key Normalization and Alias Resolution
        // =====================================================================

        /// A copy of `key` in `arena`, in lower case when case_insensitive
        /// is true: for keys that are stored.
        fn ownKey(self: *const Self, arena: *std.heap.ArenaAllocator, key: []const u8) Allocator.Error![]const u8 {
            if (self.case_insensitive) return std.ascii.allocLowerString(arena.allocator(), key);
            return arena.allocator().dupe(u8, key);
        }

        /// Normalize a key based on case sensitivity setting.
        /// When case_insensitive is true, converts the key to lowercase
        /// using the arena allocator so the normalized key outlives the call.
        /// Returns the original key unchanged when case_insensitive is false.
        ///
        /// The result may be `key` itself, so it is not for keys that are
        /// stored (`ownKey`). Lookups use `normalizeKeyTransient` to avoid
        /// leaking arena memory every time (P-NEW-01 / PERF-20).
        pub fn normalizeKey(self: *const Self, key: []const u8) []const u8 {
            if (!self.case_insensitive) {
                return key;
            }

            // Check if the key is already lowercase to avoid unnecessary allocation
            var needs_lower = false;
            for (key) |c| {
                if (c >= 'A' and c <= 'Z') {
                    needs_lower = true;
                    break;
                }
            }
            if (!needs_lower) {
                return key;
            }

            // Allocate a lowercase copy on the arena.
            // Safety: The Loader is always created as `var`, so the arena is
            // inherently mutable. The *const Self is just a calling-convention
            // restriction for read-only methods, not a true const object.
            const arena_ptr = @constCast(&self.arena);
            const lower = arena_ptr.allocator().alloc(u8, key.len) catch return key;
            for (key, 0..) |c, i| {
                lower[i] = std.ascii.toLower(c);
            }
            return lower;
        }

        /// Normalize a key for READ-only lookups without arena allocation.
        ///
        /// The normalized key produced here is purely TRANSIENT: it is used for
        /// an alias + tracker lookup and then discarded, so it must not outlive
        /// the call. To avoid the unbounded arena growth that an arena copy
        /// would cause on a load-once/read-many workload (P-NEW-01, the
        /// regression of PERF-20), this lowercases into the caller-provided
        /// stack buffer instead.
        ///
        /// Fast paths (no allocation, no copy): case-sensitive mode, or a key
        /// that is already lowercase, returns `key` unchanged. When a mixed-case
        /// key fits in `buf` it is lowercased there. Only oversized keys
        /// (`key.len > buf.len`, rare) fall back to the arena-allocating
        /// `normalizeKey`. This mirrors the stack-buffer-with-fallback idiom
        /// used by `buildPrefixWithDot` and `tryAccessPath`.
        fn normalizeKeyTransient(self: *const Self, key: []const u8, buf: []u8) []const u8 {
            if (!self.case_insensitive) {
                return key;
            }

            // Check if the key is already lowercase to avoid unnecessary work.
            var needs_lower = false;
            for (key) |c| {
                if (c >= 'A' and c <= 'Z') {
                    needs_lower = true;
                    break;
                }
            }
            if (!needs_lower) {
                return key;
            }

            // Oversized keys fall back to the arena variant (rare).
            if (key.len > buf.len) {
                return self.normalizeKey(key);
            }

            // Lowercase into the caller-provided stack buffer (zero allocation).
            for (key, 0..) |c, i| {
                buf[i] = std.ascii.toLower(c);
            }
            return buf[0..key.len];
        }

        /// Resolve an alias to its canonical key
        pub fn resolveAlias(self: *const Self, key: []const u8) []const u8 {
            return self.aliases.get(key) orelse key;
        }

        // =====================================================================
        // Configuration Loading
        // =====================================================================

        /// Load configuration with the given options
        pub fn load(self: *Self, options: LoadOptions) LoadError!T {
            self.case_insensitive = options.case_insensitive;
            self.on_invalid = options.on_invalid;

            // Precedence is up to `setField`; the order here only matters
            // within a source.
            try self.applyRuntimeDefaults();
            try self.applyDefaults();

            var found = false;
            if (options.use_xdg) {
                // System config (/etc/APP)
                const system_path = std.fmt.allocPrint(self.allocator, "/etc/{s}/{s}", .{ options.app_name, options.filename }) catch return LoadError.OutOfMemory;
                defer self.allocator.free(system_path);
                if (try self.loadIfPresent(system_path, .system)) found = true;

                // User config (~/.config/APP)
                if (xdg.getConfigDir(self.allocator, options.app_name)) |dir| {
                    defer self.allocator.free(dir);
                    const path = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir, options.filename }) catch return LoadError.OutOfMemory;
                    defer self.allocator.free(path);
                    if (try self.loadIfPresent(path, .user)) found = true;
                } else |err| {
                    // On some platforms the directory may be unknown, which
                    // is not an error.
                    if (@as(anyerror, err) == error.OutOfMemory) return LoadError.OutOfMemory;
                }
            }

            // Project config: from the search paths (AddConfigPath), or else
            // the working directory
            if (self.search_paths.items.len > 0) {
                if (try self.findConfigFile(options.filename, options.allow_extensionless)) |found_path| {
                    if (try self.loadIfPresent(found_path, .project)) found = true;
                }
            } else if (options.use_cwd) {
                if (try self.loadIfPresent(options.filename, .project)) found = true;
            }
            if (options.config_path) |path| {
                try self.loadFromPath(path, .project);
                found = true;
            }
            if (!found and !options.optional) {
                std.log.warn("config: there is no {s} for {s}", .{ options.filename, options.app_name });
                return LoadError.FileNotFound;
            }

            // .env file (non-secret values only)
            if (options.use_cwd) {
                self.loadDotEnv(".env", .dotenv) catch |err| try self.tolerate(err);
            }

            try self.applyBoundEnvVars();
            if (self.automatic_env_enabled) {
                try self.applyAutomaticEnv(self.automatic_env_prefix);
            }
            try self.applyEnv(options.env_prefix);

            // Runtime overrides (highest precedence)
            try self.applyOverrides();

            return self.config;
        }

        /// False if there is no such file, or it cannot be used and that is
        /// tolerated.
        fn loadIfPresent(self: *Self, path: []const u8, source: Source) LoadError!bool {
            self.loadFromPath(path, source) catch |err| {
                try self.tolerate(err);
                return false;
            };
            return true;
        }

        /// Returns `err` unless loading goes on without the file.
        fn tolerate(self: *const Self, err: LoadError) LoadError!void {
            switch (err) {
                LoadError.FileNotFound => {},
                LoadError.OutOfMemory => return err,
                else => if (self.on_invalid == .fail) return err,
            }
        }

        fn applyRuntimeDefaults(self: *Self) LoadError!void {
            var iter = self.runtime_defaults.iterator();
            while (iter.next()) |entry| {
                try self.setField(entry.key_ptr.*, entry.value_ptr.*, .runtime_default, "setDefault()");
            }
        }

        fn applyDefaults(self: *Self) LoadError!void {
            const info = @typeInfo(T);
            inline for (info.@"struct".fields) |field| {
                if (field.default_value_ptr != null) {
                    // Set provenance for default value
                    self.tracker.set(
                        self.ownKey(&self.arena, field.name) catch return LoadError.OutOfMemory,
                        "(default)",
                        .default,
                        null,
                    ) catch return LoadError.OutOfMemory;
                }
            }
        }

        fn applyOverrides(self: *Self) LoadError!void {
            var iter = self.overrides.iterator();
            while (iter.next()) |entry| {
                try self.setField(entry.key_ptr.*, entry.value_ptr.*, .override, "set()");
            }
        }

        fn applyBoundEnvVars(self: *Self) LoadError!void {
            var iter = self.env_bindings.iterator();
            while (iter.next()) |entry| {
                const key = entry.key_ptr.*;
                const env_vars = entry.value_ptr.*;

                // Try each bound env var in order
                for (env_vars) |env_var| {
                    if (environ.getenv(env_var)) |value| {
                        try self.setField(key, value, .env, env_var);
                        break;
                    }
                }
            }
        }

        fn applyAutomaticEnv(self: *Self, prefix: []const u8) LoadError!void {
            // Get all environment variables and find ones with our prefix
            const info = @typeInfo(T);
            inline for (info.@"struct".fields) |field| {
                // A-02: Build env var name with heap fallback for long names
                var env_name_buf: [256]u8 = undefined;
                var heap_env_name: ?[]u8 = null;
                defer if (heap_env_name) |h| self.allocator.free(h);
                const env_name = buildEnvVarNameAlloc(&env_name_buf, prefix, field.name, self.env_key_replacer, self.allocator, &heap_env_name);

                if (environ.getenv(env_name)) |value| {
                    try self.setField(field.name, value, .env, env_name);
                }
            }
        }

        /// Load one file. Returns `FileNotFound` if there is none, and an error
        /// for everything else that keeps it from being read.
        pub fn loadFromPath(self: *Self, path: []const u8, source: Source) LoadError!void {
            return self.loadFromPathAs(path, .auto, source);
        }

        /// Like `loadFromPath`; `.auto` takes the format from the extension.
        pub fn loadFromPathAs(self: *Self, path: []const u8, format: Format, source: Source) LoadError!void {
            const content = try self.readFile(path, limits.MAX_CONFIG_FILE_SIZE);
            defer self.allocator.free(content);

            try self.parseContent(content, if (format == .auto) Format.fromExtension(path) else format, source, path);
        }

        fn readFile(self: *Self, path: []const u8, max_size: usize) LoadError![]u8 {
            // Security: Validate path does not contain traversal sequences (CWE-22, #107, #108)
            if (!secret.isPathSafe(path)) {
                std.log.warn("config: the path {s} is not allowed", .{path});
                return LoadError.PathTraversalDetected;
            }
            const file = secret.openConfigFile(path) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return LoadError.FileNotFound,
                else => {
                    std.log.warn("config: cannot open {s}: {t}", .{ path, err });
                    return LoadError.IoError;
                },
            };
            defer file.close(std.Io.Threaded.global_single_threaded.io());
            return secret.readFileToEnd(file, self.allocator, max_size) catch |err| {
                if (err == error.OutOfMemory) return LoadError.OutOfMemory;
                std.log.warn("config: cannot read {s}: {t}", .{ path, err });
                return LoadError.IoError;
            };
        }

        /// Parse raw configuration content in the given format and apply the
        /// resulting key/value pairs to this loader's field store.
        ///
        /// **Parameters**
        /// - `content` -- Raw bytes to parse (e.g. the body of a config file).
        /// - `format`  -- `Format` enum that selects the parser:
        ///     - `.json`       -> `std.json` (via `parseSimpleJson`)
        ///     - `.toml`       -> `parseToml`
        ///     - `.yaml`       -> `parseYaml`
        ///     - `.ini`        -> `parseIni`
        ///     - `.properties` -> `parseProperties`
        ///     - `.auto`       -> calls `detectFormatFromContent` and recurses
        /// - `source`  -- `ConfigSource` tag used for provenance tracking.
        /// - `path`    -- File path (or identifier) used in error messages.
        ///
        /// **Errors**
        /// Returns `LoadError.OutOfMemory` on allocation failure, `ParseError` if
        /// `content` is not in that format, and `InvalidValue` if a value does not
        /// fit its field (unless `on_invalid` is `.warn`).
        pub fn parseContent(self: *Self, content: []const u8, format: Format, source: Source, path: []const u8) LoadError!void {
            switch (format) {
                .json => try self.parseSimpleJson(content, source, path),
                .toml => try self.parseToml(content, source, path),
                .yaml => try self.parseYaml(content, source, path),
                .ini => try self.parseIni(content, source, path),
                .properties => try self.parseProperties(content, source, path),
                .auto => {
                    const detected = detectFormatFromContent(content);
                    return self.parseContent(content, detected, source, path);
                },
            }
        }

        fn parseSimpleJson(self: *Self, content: []const u8, source: Source, path: []const u8) LoadError!void {
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, content, .{}) catch |err| switch (err) {
                error.OutOfMemory => return LoadError.OutOfMemory,
                else => return notParsed(path, null, @errorName(err)),
            };
            defer parsed.deinit();

            switch (parsed.value) {
                .object, .array => {},
                else => return notParsed(path, null, "there is no object"),
            }
            try self.applyJsonValue("", parsed.value, source, path, 0);
        }

        /// Logs why `path` cannot be parsed and returns the error.
        fn notParsed(path: []const u8, line: ?u32, reason: []const u8) LoadError {
            if (line) |l| {
                std.log.warn("config: {s}, line {d}: {s}", .{ path, l, reason });
            } else {
                std.log.warn("config: {s}: {s}", .{ path, reason });
            }
            return LoadError.ParseError;
        }

        /// The key of `name` in `prefix`, in `buf` if it fits, else in `heap`,
        /// which the caller frees (PERF-26).
        fn joinKey(self: *Self, buf: []u8, heap: *?[]u8, prefix: []const u8, name: []const u8) LoadError![]const u8 {
            if (prefix.len == 0) return name;
            return std.fmt.bufPrint(buf, "{s}.{s}", .{ prefix, name }) catch {
                heap.* = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ prefix, name }) catch return LoadError.OutOfMemory;
                return heap.*.?;
            };
        }

        fn applyJsonValue(self: *Self, prefix: []const u8, value: std.json.Value, source: Source, path: []const u8, depth: usize) LoadError!void {
            if (depth > limits.MAX_NESTING_DEPTH) return notParsed(path, null, "too many levels");
            switch (value) {
                .object => |obj| {
                    var iter = obj.iterator();
                    while (iter.next()) |entry| {
                        var key_buf: [512]u8 = undefined;
                        var heap_key: ?[]u8 = null;
                        defer if (heap_key) |h| self.allocator.free(h);
                        const full_key = try self.joinKey(&key_buf, &heap_key, prefix, entry.key_ptr.*);
                        try self.applyJsonValue(full_key, entry.value_ptr.*, source, path, depth + 1);
                    }
                },
                // GAP-0042: Flatten JSON arrays into dot-delimited numeric-index keys
                // e.g. {"ports":[80,443]} -> "ports.0" = "80", "ports.1" = "443"
                .array => |arr| {
                    for (arr.items, 0..) |elem, idx| {
                        var idx_buf: [20]u8 = undefined;
                        const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{idx}) catch unreachable;
                        var key_buf: [512]u8 = undefined;
                        var heap_key: ?[]u8 = null;
                        defer if (heap_key) |h| self.allocator.free(h);
                        const full_key = try self.joinKey(&key_buf, &heap_key, prefix, idx_str);
                        try self.applyJsonValue(full_key, elem, source, path, depth + 1);
                    }
                },
                .string => |s| try self.setField(prefix, s, source, path),
                // An integer that does not fit an i64
                .number_string => |s| try self.setField(prefix, s, source, path),
                .integer => |i| {
                    var buf: [32]u8 = undefined;
                    try self.setField(prefix, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable, source, path);
                },
                .float => |f| try self.setFloat(prefix, f, source, path),
                .bool => |b| try self.setField(prefix, if (b) "true" else "false", source, path),
                .null => try self.setFieldAs(prefix, null, source, path, self.case_insensitive),
            }
        }

        fn setFloat(self: *Self, name: []const u8, value: f64, source: Source, path: []const u8) LoadError!void {
            // Q-NEW-15: a large-magnitude f64 (e.g. 1e308 has ~309 digits)
            // needs more than a small stack buffer.
            var buf: [512]u8 = undefined;
            var heap_str: ?[]u8 = null;
            defer if (heap_str) |h| self.allocator.free(h);
            const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch blk: {
                heap_str = std.fmt.allocPrint(self.allocator, "{d}", .{value}) catch return LoadError.OutOfMemory;
                break :blk heap_str.?;
            };
            try self.setField(name, str, source, path);
        }

        fn parseToml(self: *Self, content: []const u8, source: Source, path: []const u8) LoadError!void {
            var parser = toml.parser_mod.Parser.init(self.allocator, content, .{ .max_depth = limits.MAX_NESTING_DEPTH });
            const doc = parser.parse() catch |err| {
                if (err == error.OutOfMemory) return LoadError.OutOfMemory;
                const parse_error = parser.parse_error orelse return notParsed(path, null, @errorName(err));
                return notParsed(path, parse_error.line, parse_error.message);
            };
            defer doc.deinit();
            try self.applyTomlValue("", doc.root, source, path);
        }

        /// The depth of `value` is limited by the parser.
        fn applyTomlValue(self: *Self, prefix: []const u8, value: *const toml.Value, source: Source, path: []const u8) LoadError!void {
            var key_buf: [512]u8 = undefined;
            var heap_key: ?[]u8 = null;
            defer if (heap_key) |h| self.allocator.free(h);
            var buf: [64]u8 = undefined;
            var text: std.Io.Writer = .fixed(&buf);
            switch (value.*) {
                .table => |table| {
                    var iter = table.map.iterator();
                    while (iter.next()) |entry| {
                        const full_key = try self.joinKey(&key_buf, &heap_key, prefix, entry.key_ptr.*);
                        defer if (heap_key) |h| {
                            self.allocator.free(h);
                            heap_key = null;
                        };
                        try self.applyTomlValue(full_key, entry.value_ptr.*, source, path);
                    }
                    return;
                },
                .array => |array| {
                    for (array.items.items, 0..) |*item, idx| {
                        const idx_str = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch unreachable;
                        const full_key = try self.joinKey(&key_buf, &heap_key, prefix, idx_str);
                        defer if (heap_key) |h| {
                            self.allocator.free(h);
                            heap_key = null;
                        };
                        try self.applyTomlValue(full_key, item, source, path);
                    }
                    return;
                },
                .string => |s| return self.setField(prefix, s, source, path),
                .float => |f| {
                    // `version = 1.10` would become "1.1".
                    if (self.isStringField(prefix)) return self.invalidValue(prefix, path, "string (put it in quotes)");
                    return self.setFloat(prefix, f, source, path);
                },
                .bool => |b| return self.setField(prefix, if (b) "true" else "false", source, path),
                .integer => |i| text.print("{d}", .{i}) catch unreachable,
                inline .datetime, .datetime_local, .date_local, .time_local => |t| t.format(&text) catch unreachable,
            }
            try self.setField(prefix, text.buffered(), source, path);
        }

        fn parseYaml(self: *Self, content: []const u8, source: Source, path: []const u8) LoadError!void {
            const limited: yaml.ParseOptions = .{ .max_depth = limits.MAX_NESTING_DEPTH, .max_nodes = limits.MAX_YAML_NODES };
            const docs = yaml.loadAll(self.allocator, content, limited) catch |err| {
                if (err == error.OutOfMemory) return LoadError.OutOfMemory;
                // Again, for the line.
                var details = yaml.loadAllWithDetails(self.allocator, content, limited);
                defer details.deinit(self.allocator);
                const parse_error = details.parse_error orelse return notParsed(path, null, @errorName(err));
                return notParsed(path, parse_error.line, parse_error.message());
            };
            defer {
                for (docs) |*doc| doc.deinit();
                self.allocator.free(docs);
            }
            if (docs.len == 0) return;
            if (docs.len > 1) return notParsed(path, null, "there is more than one document");
            var walk: YamlWalk = .{ .doc = &docs[0].inner, .source = source, .path = path };
            try self.applyYamlNode("", walk.doc.root, &walk, 0);
        }

        const YamlWalk = struct {
            doc: *const @FieldType(yaml.Document, "inner"),
            source: Source,
            path: []const u8,
            /// Aliases count as often as they are used.
            nodes: usize = 0,
        };

        fn applyYamlNode(self: *Self, prefix: []const u8, id: yaml.NodeId, walk: *YamlWalk, depth: usize) LoadError!void {
            const path = walk.path;
            walk.nodes += 1;
            if (depth > limits.MAX_NESTING_DEPTH) return notParsed(path, null, "too many levels");
            if (walk.nodes > limits.MAX_YAML_NODES) return notParsed(path, null, "too many values");
            var key_buf: [512]u8 = undefined;
            switch (walk.doc.node(id).*) {
                .s => |scalar| {
                    const is_null = scalar.style == .plain and mem.eql(u8, scalar.meta.tag, "?") and
                        (scalar.v.len == 0 or mem.eql(u8, scalar.v, "~") or std.ascii.eqlIgnoreCase(scalar.v, "null"));
                    if (depth == 0 and !is_null) return notParsed(path, null, "there is no mapping");
                    self.warnOfNestedKey(prefix, path);
                    try self.setFieldAs(prefix, if (is_null) null else scalar.v, walk.source, path, self.case_insensitive);
                },
                .q => |sequence| for (sequence.items, 0..) |item, idx| {
                    var idx_buf: [20]u8 = undefined;
                    const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{idx}) catch unreachable;
                    var heap_key: ?[]u8 = null;
                    defer if (heap_key) |h| self.allocator.free(h);
                    try self.applyYamlNode(try self.joinKey(&key_buf, &heap_key, prefix, idx_str), item, walk, depth + 1);
                },
                .m => |mapping| for (mapping.items) |pair| {
                    const key = switch (walk.doc.node(pair.k).*) {
                        .s => |scalar| scalar,
                        else => return notParsed(path, null, "a key is not a string"),
                    };
                    if (key.style == .plain and mem.eql(u8, key.v, "<<")) return notParsed(path, null, "merge keys (<<) are not supported");
                    var heap_key: ?[]u8 = null;
                    defer if (heap_key) |h| self.allocator.free(h);
                    try self.applyYamlNode(try self.joinKey(&key_buf, &heap_key, prefix, key.v), pair.v, walk, depth + 1);
                },
                .a => |anchor| {
                    const target = walk.doc.resolveAnchor(anchor) orelse return notParsed(path, null, "there is no such anchor");
                    try self.applyYamlNode(prefix, target, walk, depth + 1);
                },
            }
        }

        /// Nested keys once set the field of the last part of their name.
        fn warnOfNestedKey(self: *const Self, key: []const u8, path: []const u8) void {
            const dot = mem.lastIndexOfScalar(u8, key, '.') orelse return;
            if (self.hasField(key) or !self.hasField(key[dot + 1 ..])) return;
            std.log.warn("config: {s} in {s} has no field; it does not set {s}", .{ key, path, key[dot + 1 ..] });
        }

        fn hasField(self: *const Self, key: []const u8) bool {
            const name = self.resolveAlias(key);
            inline for (@typeInfo(T).@"struct".fields) |field| {
                if (matchFieldName(field.name, name, self.case_insensitive)) return true;
            }
            return false;
        }

        fn isStringField(self: *const Self, key: []const u8) bool {
            const name = self.resolveAlias(key);
            inline for (@typeInfo(T).@"struct".fields) |field| {
                if (matchFieldName(field.name, name, self.case_insensitive)) {
                    return field.type == []const u8 or field.type == ?[]const u8;
                }
            }
            return false;
        }

        fn parseIni(self: *Self, content: []const u8, source: Source, path: []const u8) LoadError!void {
            var doc = ini_mod.parse(self.allocator, content) catch |err| switch (err) {
                error.OutOfMemory => return LoadError.OutOfMemory,
                else => return notParsed(path, null, @errorName(err)),
            };
            defer doc.deinit();

            // Apply global values
            var global_iter = doc.global.iterator();
            while (global_iter.next()) |entry| {
                try self.setField(entry.key_ptr.*, entry.value_ptr.*, source, path);
            }

            // Apply section values with "section.key" format
            var section_iter = doc.sections.iterator();
            while (section_iter.next()) |section_entry| {
                const section_name = section_entry.key_ptr.*;
                var value_iter = section_entry.value_ptr.values.iterator();
                while (value_iter.next()) |value_entry| {
                    var key_buf: [512]u8 = undefined;
                    var heap_key: ?[]u8 = null;
                    defer if (heap_key) |h| self.allocator.free(h);
                    const full_key = try self.joinKey(&key_buf, &heap_key, section_name, value_entry.key_ptr.*);
                    try self.setField(full_key, value_entry.value_ptr.*, source, path);
                }
            }
        }

        fn parseProperties(self: *Self, content: []const u8, source: Source, path: []const u8) LoadError!void {
            var props = properties_mod.parse(self.allocator, content) catch |err| switch (err) {
                error.OutOfMemory => return LoadError.OutOfMemory,
                else => return notParsed(path, null, @errorName(err)),
            };
            defer props.deinit();

            // Apply all properties
            var iter = props.values.iterator();
            while (iter.next()) |entry| {
                try self.setField(entry.key_ptr.*, entry.value_ptr.*, source, path);
            }
        }

        /// Load a `.env` file, usually with the source `.dotenv`. Returns
        /// `FileNotFound` if there is none.
        pub fn loadDotEnv(self: *Self, path: []const u8, source: Source) LoadError!void {
            const content = try self.readFile(path, limits.MAX_DOTENV_FILE_SIZE);
            defer self.allocator.free(content);

            // QUAL-12: Delegate to dotenv.zig's canonical parser which handles
            // export prefixes, quoted values, and whitespace around '='.
            const entries = dotenv_mod.parseContent(content, self.allocator) catch return LoadError.OutOfMemory;
            defer self.allocator.free(entries);

            // GAP-0067: these keys are conventionally UPPERCASE while struct
            // fields are lowercase, so their case never matters.
            for (entries) |entry| {
                const value = entry.dupeValue(self.allocator) catch return LoadError.OutOfMemory;
                defer self.allocator.free(value);
                try self.setFieldAs(entry.key, value, source, path, true);
            }
        }

        fn applyEnv(self: *Self, prefix: []const u8) LoadError!void {
            const info = @typeInfo(T);
            inline for (info.@"struct".fields) |field| {
                // A-02: Build env var name with heap fallback for long names
                var env_name_buf: [256]u8 = undefined;
                var heap_env_name: ?[]u8 = null;
                defer if (heap_env_name) |h| self.allocator.free(h);
                const env_name = buildEnvVarNameAlloc(&env_name_buf, prefix, field.name, self.env_key_replacer, self.allocator, &heap_env_name);

                if (environ.getenv(env_name)) |value| {
                    try self.setField(field.name, value, .env, env_name);
                }
            }
        }

        fn setField(self: *Self, name: []const u8, value: []const u8, source: Source, path: []const u8) LoadError!void {
            return self.setFieldAs(name, value, source, path, self.case_insensitive);
        }

        /// Set the field `name`, if there is one, unless it has a value from a
        /// source with higher precedence. A null value empties an optional
        /// field and does nothing to others.
        fn setFieldAs(self: *Self, name: []const u8, value: ?[]const u8, source: Source, path: []const u8, case_insensitive: bool) LoadError!void {
            const resolved_name = self.resolveAlias(name);
            inline for (@typeInfo(T).@"struct".fields) |field| {
                if (matchFieldName(field.name, resolved_name, case_insensitive)) {
                    if (value == null and @typeInfo(field.type) != .optional) return;
                    // Always under the name of the field, however the source
                    // spells it.
                    var nbuf: [256]u8 = undefined;
                    if (self.tracker.get(self.normalizeKeyTransient(field.name, &nbuf))) |existing| {
                        if (existing.source.precedence() < source.precedence()) return;
                    }
                    self.setFieldValue(field.type, field.name, value orelse "") catch |err| switch (err) {
                        LoadError.InvalidValue => return self.invalidValue(field.name, path, @typeName(field.type)),
                        else => return err,
                    };
                    // T-02: strings are in the arena already.
                    const text: []const u8 = if (field.type == []const u8)
                        @field(self.config, field.name)
                    else if (field.type == ?[]const u8)
                        @field(self.config, field.name) orelse ""
                    else
                        self.arena.allocator().dupe(u8, value orelse "") catch return LoadError.OutOfMemory;
                    const owned_key = self.ownKey(&self.arena, field.name) catch return LoadError.OutOfMemory;
                    const owned_path = self.arena.allocator().dupe(u8, path) catch return LoadError.OutOfMemory;
                    try self.track(owned_key, text, source, owned_path);
                    return;
                }
            }
        }

        /// Unlike `tracker.set`, replaces a value of the same source, as the
        /// field gets the later one, too.
        fn track(self: *Self, key: []const u8, value: []const u8, source: Source, path: []const u8) error{OutOfMemory}!void {
            try self.tracker.values.put(key, .{ .key = key, .value = value, .source = source, .source_path = path });
        }

        fn invalidValue(self: *const Self, name: []const u8, path: []const u8, expected: []const u8) LoadError!void {
            std.log.warn("config: the value of {s} from {s} is not a valid {s}", .{ name, path, expected });
            if (self.on_invalid == .fail) return LoadError.InvalidValue;
        }

        /// Set a field value with proper type conversion
        fn setFieldValue(self: *Self, comptime FieldType: type, comptime field_name: []const u8, value: []const u8) LoadError!void {
            if (@typeInfo(FieldType) == .optional) {
                // Empty value means null for optionals
                @field(self.config, field_name) = if (value.len == 0) null else try self.parseValue(@typeInfo(FieldType).optional.child, value);
            } else {
                @field(self.config, field_name) = try self.parseValue(FieldType, value);
            }
        }

        fn parseValue(self: *Self, comptime V: type, value: []const u8) LoadError!V {
            // Copy string into arena to outlive the source buffer
            if (V == []const u8) return self.arena.allocator().dupe(u8, value) catch return LoadError.OutOfMemory;
            const trimmed = mem.trim(u8, value, " \t\r\n");
            if (V == bool) return parseBool(trimmed);
            return switch (@typeInfo(V)) {
                // Also 0x, 0o and 0b, which YAML and TOML have
                .int => std.fmt.parseInt(V, trimmed, 0) catch LoadError.InvalidValue,
                .float => std.fmt.parseFloat(V, withoutYamlDot(trimmed)) catch LoadError.InvalidValue,
                .@"enum" => std.meta.stringToEnum(V, trimmed) orelse LoadError.InvalidValue,
                else => comptime unreachable, // see isSupportedType
            };
        }

        /// Get provenance tracker for reporting
        pub fn getTracker(self: *const Self) *const ProvenanceTracker {
            return &self.tracker;
        }

        /// Get the current configuration
        pub fn getConfig(self: *const Self) T {
            return self.config;
        }
    };
}

fn isSupportedType(comptime V: type) bool {
    return switch (@typeInfo(V)) {
        .bool, .int, .float, .@"enum" => true,
        .optional => |optional| @typeInfo(optional.child) != .optional and isSupportedType(optional.child),
        else => V == []const u8,
    };
}

/// YAML writes `.inf`, `-.inf` and `.nan`; the std library reads only `inf`,
/// `-inf` and `nan`.
fn withoutYamlDot(text: []const u8) []const u8 {
    for ([_][2][]const u8{ .{ ".inf", "inf" }, .{ "+.inf", "inf" }, .{ "-.inf", "-inf" }, .{ ".nan", "nan" } }) |pair| {
        if (std.ascii.eqlIgnoreCase(text, pair[0])) return pair[1];
    }
    return text;
}

/// Match field name with optional case insensitivity
pub fn matchFieldName(field_name: []const u8, key: []const u8, case_insensitive: bool) bool {
    if (case_insensitive) {
        return std.ascii.eqlIgnoreCase(field_name, key);
    }
    return mem.eql(u8, field_name, key);
}

/// R-06: Build "prefix." string using stack buffer with heap fallback.
/// Returns the prefix-with-dot slice and an optional heap allocation
/// that the caller must free. If `prefix` already ends with '.', it
/// is returned as-is (no allocation).
const PrefixWithDot = struct {
    slice: []const u8,
    heap_alloc: ?[]u8,
};

fn buildPrefixWithDot(allocator: Allocator, buf: []u8, prefix: []const u8) error{OutOfMemory}!PrefixWithDot {
    if (prefix.len > 0 and prefix[prefix.len - 1] == '.') {
        return .{ .slice = prefix, .heap_alloc = null };
    }
    const result = std.fmt.bufPrint(buf, "{s}.", .{prefix}) catch {
        const h = try allocator.alloc(u8, prefix.len + 1);
        @memcpy(h[0..prefix.len], prefix);
        h[prefix.len] = '.';
        return .{ .slice = h, .heap_alloc = h };
    };
    return .{ .slice = result, .heap_alloc = null };
}

/// Build environment variable name from prefix and field name
/// Produces PREFIX_FIELD format (e.g., "MYAPP" + "host" = "MYAPP_HOST")
///
/// Writes into `buf` when the result fits. The caller may pass a separate
/// allocator via `buildEnvVarNameAlloc` when the name could exceed the
/// buffer (A-02 fix).
pub fn buildEnvVarName(buf: []u8, prefix: []const u8, field: []const u8, replacer: ?EnvKeyReplacer) []const u8 {
    return buildEnvVarNameInto(buf, prefix, field, replacer) orelse buf[0..0];
}

/// Build environment variable name with heap fallback for long names (A-02).
/// Returns the name in `buf` when it fits, or heap-allocated memory otherwise.
/// Caller must free the heap slice (returned via `heap_out`) if non-null.
pub fn buildEnvVarNameAlloc(
    buf: []u8,
    prefix: []const u8,
    field: []const u8,
    replacer: ?EnvKeyReplacer,
    allocator: Allocator,
    heap_out: *?[]u8,
) []const u8 {
    if (buildEnvVarNameInto(buf, prefix, field, replacer)) |result| {
        return result;
    }
    // A-02: Stack buffer too small -- fall back to heap
    const sep: usize = if (prefix.len > 0 and prefix[prefix.len - 1] != '_') 1 else 0;
    const total = prefix.len + sep + field.len;
    const heap_buf = allocator.alloc(u8, total) catch return buf[0..0];
    _ = buildEnvVarNameInto(heap_buf, prefix, field, replacer);
    heap_out.* = heap_buf;
    return heap_buf[0..total];
}

/// Internal: build env var name into the given buffer.
/// Returns null if the buffer is too small to hold the full result.
fn buildEnvVarNameInto(buf: []u8, prefix: []const u8, field: []const u8, replacer: ?EnvKeyReplacer) ?[]u8 {
    var pos: usize = 0;

    // Add prefix (converted to uppercase)
    for (prefix) |c| {
        if (pos >= buf.len) return null;
        buf[pos] = std.ascii.toUpper(c);
        pos += 1;
    }

    // Add underscore separator if prefix is non-empty and doesn't end with underscore
    if (prefix.len > 0 and prefix[prefix.len - 1] != '_') {
        if (pos >= buf.len) return null;
        buf[pos] = '_';
        pos += 1;
    }

    // Add field name with transformations
    for (field) |c| {
        if (pos >= buf.len) return null;

        var char_to_add = c;

        // Apply replacements if configured
        if (replacer) |r| {
            for (r.replacements) |replacement| {
                if (replacement.from.len == 1 and replacement.from[0] == c) {
                    if (replacement.to.len > 0) {
                        char_to_add = replacement.to[0];
                    }
                    break;
                }
            }

            if (r.to_upper) {
                char_to_add = std.ascii.toUpper(char_to_add);
            }
        } else {
            char_to_add = std.ascii.toUpper(c);
        }

        buf[pos] = char_to_add;
        pos += 1;
    }

    return buf[0..pos];
}

/// Parse a boolean: true/false, yes/no, on/off or 1/0, in any case.
/// Everything else is an error.
pub fn parseBool(value: []const u8) error{InvalidValue}!bool {
    for ([_][]const u8{ "true", "yes", "on", "1" }) |text| {
        if (std.ascii.eqlIgnoreCase(value, text)) return true;
    }
    for ([_][]const u8{ "false", "no", "off", "0" }) |text| {
        if (std.ascii.eqlIgnoreCase(value, text)) return false;
    }
    return error.InvalidValue;
}

/// Get base name without extension (#44)
pub fn getBaseName(filename: []const u8) []const u8 {
    if (mem.lastIndexOfScalar(u8, filename, '.')) |dot| {
        return filename[0..dot];
    }
    return filename;
}

/// Detect format from file content for extensionless files (#44)
pub fn detectFormatFromContent(content: []const u8) Format {
    const trimmed = mem.trimStart(u8, content, " \t\r\n");
    if (trimmed.len == 0) return .toml;

    // JSON starts with { or [
    if (trimmed[0] == '{' or trimmed[0] == '[') return .json;

    // Check for YAML indicators
    if (mem.startsWith(u8, trimmed, "---")) return .yaml;
    if (mem.startsWith(u8, trimmed, "%YAML")) return .yaml;

    // Check for INI section [section]
    if (trimmed[0] == '[') {
        // Could be JSON array or INI section
        if (mem.indexOf(u8, trimmed, "]")) |end| {
            const bracket_content = trimmed[1..end];
            // If it contains =, it's more likely INI
            if (mem.indexOf(u8, bracket_content, "=") == null and
                mem.indexOf(u8, bracket_content, ":") == null)
            {
                // Check if next non-whitespace after ] is a newline (INI style)
                const after_bracket = trimmed[end + 1 ..];
                const after_trimmed = mem.trimStart(u8, after_bracket, " \t");
                if (after_trimmed.len == 0 or after_trimmed[0] == '\n' or after_trimmed[0] == '\r') {
                    return .ini;
                }
            }
        }
    }

    // Check for Properties-style (key=value without sections, and special escapes)
    var lines = mem.splitScalar(u8, trimmed, '\n');
    var yaml_indicators: u32 = 0;
    var toml_indicators: u32 = 0;
    var properties_indicators: u32 = 0;

    while (lines.next()) |line| {
        const line_trimmed = mem.trim(u8, line, " \t\r");
        if (line_trimmed.len == 0) continue;
        if (line_trimmed[0] == '#' or line_trimmed[0] == ';') continue;

        // YAML uses colon with space
        if (mem.indexOf(u8, line_trimmed, ": ")) |_| yaml_indicators += 1;

        // TOML uses = with quotes
        if (mem.indexOf(u8, line_trimmed, " = \"")) |_| toml_indicators += 1;
        if (mem.indexOf(u8, line_trimmed, "= \"")) |_| toml_indicators += 1;

        // Properties uses = or : without quotes typically
        if (mem.indexOf(u8, line_trimmed, "=")) |_| {
            if (mem.indexOf(u8, line_trimmed, "\"") == null) properties_indicators += 1;
        }

        // Only check first 10 lines
        if (yaml_indicators + toml_indicators + properties_indicators > 10) break;
    }

    if (yaml_indicators > toml_indicators and yaml_indicators > properties_indicators) return .yaml;
    if (toml_indicators > yaml_indicators and toml_indicators > properties_indicators) return .toml;
    if (properties_indicators > 3) return .properties;

    // Default to TOML
    return .toml;
}

/// A loaded configuration together with the memory of its strings.
///
/// `[]const u8` and `?[]const u8` fields of `config` point into an arena of
/// this handle. Call `deinit` when done, and do not use `config` or any of its
/// strings after that.
pub fn OwnedConfig(comptime T: type) type {
    return struct {
        config: T,
        /// Its arena holds the strings of `config`.
        loader: Loader(T),

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.loader.deinit();
        }
    };
}

/// Load configuration with options. The caller owns the result and must
/// `deinit` it; the strings in it are valid until then.
pub fn load(comptime T: type, options: LoadOptions, allocator: Allocator) LoadError!OwnedConfig(T) {
    var loader = Loader(T).init(allocator);
    errdefer loader.deinit();
    const config = try loader.load(options);
    return .{ .config = config, .loader = loader };
}

test {
    _ = @import("loader_test.zig");
    _ = @import("loader_load_test.zig");
}
