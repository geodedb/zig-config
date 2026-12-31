# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- `watch.watchFile` returns `*Watcher` instead of `Watcher`; `deinit` frees it (SONNY-8461).
- `load` returns `OwnedConfig(T)` like `loadParallel`: the configuration is in `.config`, and `deinit` frees its strings (SONNY-8461).
- `Loader` returns an error for files that cannot be read or parsed (`IoError`, `ParseError`) and for values that do not fit their field (`InvalidValue`), from every source; the log names the file and the key. `on_invalid = .warn` goes on without them. Missing files are still allowed, except the one in `config_path`, and with `optional = false` one must exist (SONNY-8461).
- `Loader` reads TOML and YAML with the libraries that `parseFile` uses: strings in TOML need quotes, comments are not part of a value, and a nested key sets the field named by its path (`@"server.port"`), no longer the field of the same last name (SONNY-8461).
- `Loader` applies the documented precedence in any order of loading: override, flags, environment, `.env` (new `Source.dotenv`), project file and `config_path`, user, system. `config_path` had the precedence of a flag before and now yields to the environment and `.env` (SONNY-8461).
- All functions that read configuration files (`Loader`, `AsyncLoader`, `loadParallel`, `parallelFileLoad`, `parseFile` of every format, `.env`) follow symbolic links, and `Watcher` sees changes of the file behind a link; files that are written and secrets still must not be links (SONNY-8461).
- `AsyncLoader` and `loadParallel` return an error for files that cannot be read or parsed and for invalid values (`AsyncLoader.on_invalid = .warn` goes on without them); missing files are still allowed. `AsyncLoader` uses the format given to `addFile` and no longer reads files in the working directory that were not added (SONNY-8461).
- `ConfigReloader` loads a changed file into a new configuration and uses it only if it is complete and valid. `init` takes the options for `load`, readers use `acquire` and `release`, and the callback gets the new configuration (SONNY-8461).
- `Etcd` and `Consul` return what went wrong (`Timeout`, `ConnectionFailed`, `Unauthorized`, `ResponseTooLarge`, `OutOfMemory`) instead of `RequestFailed`, `InvalidResponse` for responses that cannot be decoded instead of null or fewer entries, and `KeyNotFound` when Consul has no key with a prefix. `Etcd.get` returns an empty value as such, not as null, and `Etcd.init` needs an endpoint (SONNY-8461).
- A version in a secret reference selects that version of a Vault secret; it must be a number. For other providers, which have no versions, it is `InvalidConfiguration`. Before, versions were ignored (SONNY-8461).
- The error output of a provider command is logged at debug level (SONNY-8461).
- `formatDiff`, `formatDiffWithOptions` and `ProvenanceTracker.printJson` mask the values of sensitive keys; `.redact = false` prints them (SONNY-8461).
- Expansion takes the values of variables as they are and expands only default and alternate values; `strict` also applies to `$VAR` (SONNY-8461).
- `\n`, `\r`, `\t`, `\b`, `\f`, `\"`, `\\`, `\$` and `\uXXXX` in double-quoted values of `.env` files stand for the characters; `parseDotenvContent` marks such values as `escaped`, and `EnvEntry.dupeValue` resolves them (SONNY-8461).
- Written TOML leaves out fields that are null, and `serialize` returns `UnsupportedValue` for lists in `.env` output (SONNY-8461).
- `loadDotenv` and `loadAndApplyDotenv` return an error for a file that exists but cannot be read, and `PathTraversalDetected` for a path with `..` (SONNY-8461).
- `Loader`: a path with `..` gives `PathTraversalDetected` instead of `FileNotFound` (SONNY-8461).
- `parseBool` accepts any case and returns `InvalidValue` for everything that is not a boolean (SONNY-8461).
- A struct with a field type that `Loader` cannot set no longer compiles; before, such fields were ignored (SONNY-8461).

### Added

- `Loader` sets enum fields by name; `null` empties an optional field; integers may be written as `0x`, `0o` and `0b` (SONNY-8461).
- `ConfigReloader.reload` and `setValidator`, `Loader.cloneSettings` (SONNY-8461).
- `LoadOptions.use_cwd`: whether to read the working directory (SONNY-8461).

### Fixed

- Ownership of response bodies, listed keys, temp files and watchers on all paths (SONNY-8461).
- `Watcher.start` can be called again after it failed, and a callback can call `Watcher.stop` (SONNY-8461).
- Parallel functions process every item, also when the pool takes only a part (SONNY-8461).
- `parallelValidate` checks `pattern` and `range` rules (parameter `min..max`); a rule with a missing or malformed parameter makes the field invalid (SONNY-8461).
- Aliases, environment bindings, the prefix of `automaticEnv` and the key delimiter stay valid after `Loader.reset`, and the loader copies the keys it is given (SONNY-8461).
- `FormatRegistry.parseFile` applies the path rules of `parseFile` to registered formats, too (SONNY-8461).
- `Etcd` and `Consul` ask for uncompressed responses and refuse others (SONNY-8461).
- `timeout_ms` of `Etcd` and `Consul` also covers connecting (on Linux) and the TLS handshake, and a timeout is reported as `Timeout` in all build modes (SONNY-8461).
- Provider commands end in time also when they write too much or close their output, and relative directories in `PATH` are skipped (SONNY-8461).
- `matchPattern` handles escapes in classes, quantifiers followed by the same characters, runs of more than 100 characters, and anchors inside a pattern (SONNY-8461).
- `.properties`: a value may end in an escaped backslash, the last line may be continued, keys may contain escaped separators, a key without a separator has an empty value, and `\u` escapes may form surrogate pairs (SONNY-8461).
- `parseFile` and `parseContent`: quoted values of YAML are always strings, dates and times of TOML keep their offset and fraction, keys of YAML that are numbers or booleans are kept, JSON has a limit of 128 levels, and a lack of memory is not reported as `ParseError` (SONNY-8461).
- `serialize`: every string reads back the same from YAML, TOML and `.env`; lists are written to YAML and TOML; structs can be nested in TOML and `.env` output (SONNY-8461).
- Repeated variables in `.env` files and failed allocations while they are read no longer leak memory (SONNY-8461).
- `Loader` limits the nesting of values to 128 levels in all formats (SONNY-8461).

## [0.1.20] - 2026-12-21

### Changed

- Align yaml v0.1.12, toml v0.1.17, json v0.1.23, thread-pool v0.2.12 for Geode (SONNY-6477).

## [0.1.19] - 2026-11-15

### Changed

- yaml v0.1.10 -> v0.1.11, toml v0.1.15 -> v0.1.16, json v0.1.20 -> v0.1.21 and
  thread-pool v0.2.9 -> v0.2.11, so config and its consumers resolve a single
  thread-pool (SONNY-6630).

## [0.1.17] - 2026-10-11

### Changed

- yaml v0.1.9, toml v0.1.14, json v0.1.19 and thread-pool v0.2.8 (single thread-pool in the graph).
- CI: create GitLab Releases with the job token.

## [0.1.16] - 2026-09-25

### Changed

- Bump json pin to v0.1.18 (`\u` escapes take exactly 4 hex digits) so downstream consumers (cli -> config -> json) converge with policy on a single json version (SONNY-2768).

## [0.1.15] - 2026-09-24

### Fixed

- CI: restrict jobs to Linux runners so release pipelines are not picked up by the Hosted Windows runner (SONNY-2608). No library changes from 0.1.14.

## [0.1.14] - 2026-09-24

### Changed

- Bump json pin to v0.1.17 so downstream consumers (cli -> config -> json) converge with policy on a single json version (SONNY-2608 diamond fix).

## [0.1.13] - 2026-09-12

### Changed

- Converge json v0.1.15, yaml v0.1.8, toml v0.1.13 sibling pins (GAP-0838 diamond sync); includes the allocation-failure fixes from d6a6399.

## [0.1.6] - 2026-06-12

Security, correctness, and migration-completeness release closing a full appsec +
codebase audit (Wave 15). The 0.15→0.16 migration was completed across cold
public-API paths that had never been compile-checked, and a `refAllInRepo` compile
guard plus `zig build check` coverage of examples and the benchmark were added so
the issue cannot recur. Test count grew from 415 to 1036.

### Security

- Fail-closed SSRF host validation for non-literal hostnames under
  `block_private_ips`, with a new `SecurityOptions.allowed_hosts` allowlist (AS-01).
- Fixed a use-after-free in the async/parallel loaders by transferring arena
  ownership to the caller via the new `OwnedConfig(T)` (`loadParallel` now returns
  `OwnedConfig(T)`) (S-NEW-01).
- Added a mutex to `Watcher` to remove a data race on the watch list (S-NEW-02).
- Subprocess secret providers: drain stderr concurrently and use a
  futex-wakeable watchdog with process-group SIGKILL; close child descriptors only
  after reader threads are joined (AS-04 / Q-NEW-04 / F-01).
- Symlink guard on the config backup path (AS-02); empty-argv panic fix (AS-03);
  thread-safe allocator for parallel workers (S-NEW-03).
- Opt-in, backward-compatible controls: `ExpandOptions.allowed_vars` /
  `denied_vars` / `deny_secret_looking` for environment expansion (S-NEW-04), and
  redaction for diff/provenance output via `formatDiffWithOptions` /
  `printJsonRedacted` (S-NEW-05).

### Fixed

- Completed Zig 0.16 migration of cold paths (serialization, `parseArgs`, XDG path
  helpers, diff formatting, parallel ops, secret stdin, benchmark, examples).
- Implemented real parallel file load/serialize (were stubs returning null).
- Memory/secret-hygiene fixes: temp-path leaks on error, `Consul.get` /
  `mergeMaps` leaks, `secureZero` before free on OOM paths.
- Error-handling: propagate real `parseFile`/`dotenv.load` errors instead of
  masking; format large floats without dropping fields.
- Performance: transient stack-buffer key normalization on read paths (no per-read
  arena growth), INI section-pointer caching, hoisted properties scratch buffers.

### Changed

- `minimum_zig_version` is now `0.16.0`. **Breaking:** `FlagParser.parseArgs` now
  takes the process args slice (Zig 0.16 no longer exposes argv globally), and
  `loadParallel` returns `OwnedConfig(T)` (call `.deinit()`).

### Documentation

- Corrected version references (0.15.2 → 0.16.0), the `config.validate` alias, and
  drifted API/example snippets in README, API.md, and VIPER_COMPARISON.md.

## [0.1.0] - 2026-01-24

Initial open source release under Apache-2.0 license. This release consolidates all previous development work.

### Added
- Integration tests now run as part of `zig build test`
- `zig build test-integration` build step for integration fixtures

### Changed
- Updated yaml, toml, and json dependencies to use GitLab archive URLs

### Development History (pre-release)

### Added
- **INI format support** ([#24])
  - ini.zig module with section and key-value parsing
  - Comment support (# and ;)
  - Section headers ([section])
- **Java Properties format support** ([#25])
  - properties.zig module for .properties files
  - Key=value and key:value syntax
  - Continuation lines with backslash
- **File watching and hot-reload** ([#15])
  - watch.zig module with polling-based file watcher
  - Watcher struct with addPath/removePath/start/stop
  - ChangeEvent enum (modified, deleted, created)
  - ConfigReloader for automatic config refresh
- **Remote configuration support** ([#27])
  - remote.zig with etcd v3 API client
  - remote.zig with Consul KV client
  - RemoteProvider unified interface
  - get/put/delete/getPrefix operations
- **Async/parallel configuration loading** ([#16])
  - async.zig with AsyncLoader for background loading
  - loadParallel() for concurrent file loading
  - AsyncLoaderWithCallback for completion callbacks
- **Configuration diffing and comparison** ([#20])
  - diff.zig with compare/compareWithOptions
  - ChangeType enum (added, removed, modified, unchanged)
  - DiffResult with change counts
  - formatDiff() for human-readable reports
  - merge() with configurable strategies
- **Advanced validation patterns** ([#10], [#11])
  - validation.zig with regex-like pattern matching
  - isEmail, isUrl, isIPv4, isPort, isHostname validators
  - matchPattern for custom patterns
- **Safe file writing utilities**
  - safeWriteToFile() - atomic write with temp file + rename
  - writeToFileIfNotExists() - create only if missing
  - writeToFileWithBackup() - backup before overwrite
- Dotenv EnvMap with get/getOrEnv/has/count/iterator ([#6])
- Dotenv loadAndApply() and applyContent() functions
- Loader memory management improvements ([#9])
  - Arena allocator for all string allocations
  - Strings properly copied to outlive source buffers
  - reset() method to clear and reload configuration
  - Support for float types (f32, f64)
  - Support for optional types (?T)
- Windows and macOS platform-specific paths ([#12])
  - Platform enum for cross-platform path detection
  - macOS: ~/Library/Preferences, ~/Library/Application Support, ~/Library/Caches
  - Windows: %APPDATA%, %LOCALAPPDATA%, %PROGRAMDATA%
  - Platform-specific getConfigDirForPlatform, getDataDirForPlatform, getCacheDirForPlatform
- Configuration merging utilities ([#17])
  - merge.zig module with mergeStructs, mergeMany, mergePreferOverlay
  - MergeStrategy and MergeOptions for conflict resolution
  - Smart default detection (overlay defaults don't override base values)
- Encrypted secrets support with multiple providers ([#18])
  - SecretManager with provider abstraction
  - AWS KMS provider configuration
  - HashiCorp Vault provider with kv get support
  - 1Password CLI (op) provider support
  - Encrypted file provider with AES-256-GCM
  - Secret reference parsing (provider://path#field@version)
- Configuration serialization/write support ([#19])
  - serialize.zig module with JSON, YAML, TOML, ENV output
  - Pretty-printed and compact JSON options
  - writeToFile() for direct file output
- Environment variable expansion ([#22])
  - expand.zig module with ${VAR} and $VAR syntax
- Multiple config search paths ([#28])
  - addConfigPath() to add search directories
  - setConfigName() to set filename without extension
  - Automatic extension detection (.toml, .yaml, .yml, .json)
  - getSearchPaths() to retrieve configured paths
- Array indexing support ([#35])
  - getPath() for dot-notation with numeric indices (servers.0.host)
- Sub-configuration extraction ([#36])
  - sub() to extract config subset by prefix (Viper's Sub)
  - hasSub() to check if sub-configuration exists
- Configuration export utilities ([#37])
  - allSettings() returns all key-value pairs as HashMap
- All keys enumeration ([#43])
  - allKeys() returns list of all configuration keys
- Command-line flag parsing integration ([#8])
  - `FlagParser` for parsing command-line arguments
  - Support for long flags (`--config`), short flags (`-c`), boolean flags
  - Flag binding to configuration keys
  - Integration with Loader via `applyFlags()`
- Integration tests with file fixtures ([#13])
  - Test fixtures for YAML, JSON, TOML, and dotenv formats
  - Cross-format consistency tests
  - Loader integration tests with flag parsing
- API documentation generation ([#21])
  - `zig build docs` generates HTML autodocs
  - Quick reference in docs/API.md
- Examples directory with usage examples ([#3])
  - basic_parsing.zig - Multi-format parsing
  - typed_loader.zig - Type-safe loader with Viper features
  - flag_parsing.zig - Command-line integration
  - secret_handling.zig - Secure secrets
  - validation.zig - Configuration validation
  - xdg_paths.zig - XDG directories
  - dotenv_loading.zig - Dotenv parsing
- Build system improvements
  - `zig build examples` to build all examples
  - `zig build run-<example>` to run specific examples
- CHANGELOG.md following Keep a Changelog format ([#2])

### Fixed
- `buildEnvVarName()` now properly adds underscore separator between prefix and field ([#7])
  - `MYAPP` + `host` now correctly produces `MYAPP_HOST`
- Memory leak in loader when loading XDG config paths

[#2]: https://gitlab.com/devnw/zig/config/-/issues/2
[#3]: https://gitlab.com/devnw/zig/config/-/issues/3
[#6]: https://gitlab.com/devnw/zig/config/-/issues/6
[#7]: https://gitlab.com/devnw/zig/config/-/issues/7
[#8]: https://gitlab.com/devnw/zig/config/-/issues/8
[#9]: https://gitlab.com/devnw/zig/config/-/issues/9
[#10]: https://gitlab.com/devnw/zig/config/-/issues/10
[#11]: https://gitlab.com/devnw/zig/config/-/issues/11
[#12]: https://gitlab.com/devnw/zig/config/-/issues/12
[#13]: https://gitlab.com/devnw/zig/config/-/issues/13
[#15]: https://gitlab.com/devnw/zig/config/-/issues/15
[#16]: https://gitlab.com/devnw/zig/config/-/issues/16
[#17]: https://gitlab.com/devnw/zig/config/-/issues/17
[#18]: https://gitlab.com/devnw/zig/config/-/issues/18
[#19]: https://gitlab.com/devnw/zig/config/-/issues/19
[#20]: https://gitlab.com/devnw/zig/config/-/issues/20
[#21]: https://gitlab.com/devnw/zig/config/-/issues/21
[#22]: https://gitlab.com/devnw/zig/config/-/issues/22
[#24]: https://gitlab.com/devnw/zig/config/-/issues/24
[#25]: https://gitlab.com/devnw/zig/config/-/issues/25
[#27]: https://gitlab.com/devnw/zig/config/-/issues/27
[#28]: https://gitlab.com/devnw/zig/config/-/issues/28
[#35]: https://gitlab.com/devnw/zig/config/-/issues/35
[#36]: https://gitlab.com/devnw/zig/config/-/issues/36
[#37]: https://gitlab.com/devnw/zig/config/-/issues/37
[#43]: https://gitlab.com/devnw/zig/config/-/issues/43

## [0.1.0] - 2024-12-31

### Added
- Multi-format configuration parsing (YAML, JSON, TOML)
- Unified Value API with dot notation path access
- Type-safe generic Loader with compile-time struct validation
- XDG Base Directory Specification compliance
- Configuration precedence system (override > flag > env > project > user > system > runtime_default > default)
- Provenance tracking to identify value sources
- Secure secret handling (file/stdin only, never from flags/env)
- Built-in validation utilities (required, minLength, maxLength, port, hostname, url, email, intRange, oneOf)
- Dotenv file parsing
- Runtime Set() for explicit value overrides ([#26])
- SetDefault() for runtime default values ([#41])
- BindEnv() for explicit environment variable binding ([#30])
- AutomaticEnv() for prefix-based env discovery ([#31])
- SetEnvKeyReplacer() for environment key transformation ([#32])
- Key aliases support via registerAlias() ([#33])
- Case-insensitive key access option ([#34])
- IsSet() to check if key was explicitly set ([#42])
- has() and get() methods for value checking

### Infrastructure
- GitLab CI/CD pipeline with SAST and Secret Detection
- External YAML, TOML, and JSON parsing libraries

## [0.0.1] - 2024-12-30

### Added
- Initial project structure
- Basic configuration parsing framework

[Unreleased]: https://gitlab.com/devnw/zig/config/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/config/-/releases/v0.1.0

[#26]: https://gitlab.com/devnw/zig/config/-/issues/26
[#30]: https://gitlab.com/devnw/zig/config/-/issues/30
[#31]: https://gitlab.com/devnw/zig/config/-/issues/31
[#32]: https://gitlab.com/devnw/zig/config/-/issues/32
[#33]: https://gitlab.com/devnw/zig/config/-/issues/33
[#34]: https://gitlab.com/devnw/zig/config/-/issues/34
[#41]: https://gitlab.com/devnw/zig/config/-/issues/41
[#42]: https://gitlab.com/devnw/zig/config/-/issues/42
