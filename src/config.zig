//! Configuration: providers, defaults, the config file, and the environment.
//!
//! The file is `$XDG_CONFIG_HOME/sual/config`, or `~/.config/sual/config`
//! when `XDG_CONFIG_HOME` is not set. It holds `key = value` lines. Lines
//! that start with `#` are comments. When the file is missing, sual writes
//! `default_file` there.

const std = @import("std");
const Allocator = std.mem.Allocator;
const chat = @import("chat.zig");

/// An API key in this variable wins over every other source, for any
/// provider.
pub const generic_key_env = "SUAL_API_KEY";

/// A service that serves an OpenAI-compatible chat completions endpoint.
pub const Provider = struct {
    name: []const u8,
    /// Null when the provider has no fixed endpoint: `base_url` must be set.
    base_url: ?[]const u8,
    /// The environment variable that holds the API key, if the provider
    /// has a usual one.
    key_env: ?[]const u8,
    /// Whether a request needs an API key. Local servers do not.
    needs_key: bool,
    /// How a request asks for a thinking effort.
    thinking_style: chat.ThinkingStyle,
    /// The thinking effort when the config does not set one.
    thinking: Thinking,
    /// The model when the config does not set one.
    model: ?[]const u8 = null,
};

pub const providers = [_]Provider{
    .{
        .name = "groq",
        .base_url = "https://api.groq.com/openai/v1",
        .key_env = "GROQ_API_KEY",
        .needs_key = true,
        .thinking_style = .groq,
        .thinking = .low,
        .model = "qwen/qwen3.8-27b",
    },
    .{
        .name = "openai",
        .base_url = "https://api.openai.com/v1",
        .key_env = "OPENAI_API_KEY",
        .needs_key = true,
        .thinking_style = .reasoning_effort,
        .thinking = .default,
    },
    .{
        .name = "openrouter",
        .base_url = "https://openrouter.ai/api/v1",
        .key_env = "OPENROUTER_API_KEY",
        .needs_key = true,
        .thinking_style = .openrouter,
        .thinking = .default,
    },
    .{
        .name = "anthropic",
        .base_url = "https://api.anthropic.com/v1",
        .key_env = "ANTHROPIC_API_KEY",
        .needs_key = true,
        .thinking_style = .none,
        .thinking = .default,
    },
    .{
        .name = "gemini",
        .base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
        .key_env = "GEMINI_API_KEY",
        .needs_key = true,
        .thinking_style = .reasoning_effort,
        .thinking = .default,
    },
    .{
        .name = "mistral",
        .base_url = "https://api.mistral.ai/v1",
        .key_env = "MISTRAL_API_KEY",
        .needs_key = true,
        .thinking_style = .none,
        .thinking = .default,
    },
    .{
        .name = "deepseek",
        .base_url = "https://api.deepseek.com/v1",
        .key_env = "DEEPSEEK_API_KEY",
        .needs_key = true,
        .thinking_style = .none,
        .thinking = .default,
    },
    .{
        .name = "ollama",
        .base_url = "http://localhost:11434/v1",
        .key_env = null,
        .needs_key = false,
        .thinking_style = .reasoning_effort,
        .thinking = .default,
    },
    .{
        .name = "lmstudio",
        .base_url = "http://localhost:1234/v1",
        .key_env = null,
        .needs_key = false,
        .thinking_style = .reasoning_effort,
        .thinking = .default,
    },
    .{
        .name = "custom",
        .base_url = null,
        .key_env = null,
        .needs_key = false,
        .thinking_style = .reasoning_effort,
        .thinking = .default,
    },
};

pub const default_provider: *const Provider = &providers[0];

pub fn findProvider(name: []const u8) ?*const Provider {
    for (&providers) |*p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

const provider_names = blk: {
    var names: []const u8 = "";
    for (providers, 0..) |p, i| {
        names = names ++ (if (i == 0) "" else ", ") ++ p.name;
    }
    break :blk names;
};

pub const Thinking = enum {
    off,
    default,
    low,
    medium,
    high,

    /// The effort to ask for, or null to leave it to the provider.
    pub fn effort(t: Thinking) ?[]const u8 {
        return switch (t) {
            .off => "none",
            .default => null,
            .low => "low",
            .medium => "medium",
            .high => "high",
        };
    }
};

pub const Config = struct {
    provider: *const Provider = default_provider,
    api_key: ?[]const u8 = null,
    model: []const u8 = default_provider.model.?,
    thinking: Thinking = default_provider.thinking,
    /// Piped input keeps this many lines from the start and this many from
    /// the end.
    pipe_lines: usize = 200,
    /// Piped input is cut to at most this many bytes, from the middle.
    pipe_bytes: usize = 32 * 1024,
    /// How many lines of the answer the UI shows.
    answer_lines: usize = 6,
    base_url: []const u8 = default_provider.base_url.?,
    /// Tell the model the working directory, the distribution, and the
    /// previous command with its exit status.
    context: bool = true,
    /// The keys the file set. The others take the provider's values in
    /// `resolve`.
    set: struct { model: bool = false, thinking: bool = false, base_url: bool = false } = .{},

    /// What a request asks for, apart from the tool.
    pub fn requestOptions(c: *const Config, with_tool: bool) chat.RequestOptions {
        return .{
            .model = c.model,
            .effort = c.thinking.effort(),
            .thinking_style = c.provider.thinking_style,
            .with_tool = with_tool,
        };
    }
};

/// The file sual writes when there is none. Every key in it is optional.
pub const default_file =
    \\# sual config. Lines are `key = value`; `#` starts a comment.
    \\# Every key is optional. The README lists them all.
    \\
    \\# Where requests go: groq, openai, openrouter, anthropic, gemini, mistral,
    \\# deepseek, ollama, lmstudio, or custom (any OpenAI-compatible endpoint,
    \\# set with base_url). Qwen 3.8 27B on Groq is the recommended setup.
    \\provider = groq
    \\model = qwen/qwen3.8-27b
    \\
    \\# The thinking effort: off, low, medium, high, or default (the
    \\# provider's own choice). Thinking is never shown.
    \\thinking = low
    \\
    \\# The API key. The provider's environment variable (GROQ_API_KEY for
    \\# groq) and SUAL_API_KEY win over it. If you put the key here, keep this
    \\# file private: chmod 600.
    \\# api_key =
    \\
    \\# The endpoint. Each provider has its own, so set it only to change it.
    \\# base_url = https://api.groq.com/openai/v1
    \\
    \\# Whether to tell the model the working directory, the distribution, and
    \\# the previous command with its exit status: on or off.
    \\# context = on
    \\
    \\# How many lines of the answer are shown before Ctrl+O.
    \\# answer_lines = 6
    \\
    \\# Piped input keeps this many lines from the start and from the end, and
    \\# at most this many bytes.
    \\# pipe_lines = 200
    \\# pipe_bytes = 32768
    \\
;

/// Where a parse error happened. Filled in when `parse` fails.
pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{InvalidConfig} || Allocator.Error;

/// Applies the text of a config file on top of `config`. Strings are copied
/// into `arena`. Call `resolve` after it.
pub fn parse(arena: Allocator, config: *Config, text: []const u8, diag: *Diagnostic) ParseError!void {
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        diag.line = line_no;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            diag.message = "expected `key = value`";
            return error.InvalidConfig;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = unquote(std.mem.trim(u8, line[eq + 1 ..], " \t"));

        if (std.mem.eql(u8, key, "provider")) {
            config.provider = findProvider(value) orelse {
                diag.message = "`provider` must be one of: " ++ provider_names;
                return error.InvalidConfig;
            };
        } else if (std.mem.eql(u8, key, "api_key")) {
            config.api_key = if (value.len == 0) null else try arena.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "model")) {
            if (value.len == 0) {
                diag.message = "`model` must not be empty";
                return error.InvalidConfig;
            }
            config.model = try arena.dupe(u8, value);
            config.set.model = true;
        } else if (std.mem.eql(u8, key, "base_url")) {
            if (value.len == 0) {
                diag.message = "`base_url` must not be empty";
                return error.InvalidConfig;
            }
            config.base_url = try arena.dupe(u8, std.mem.trimEnd(u8, value, "/"));
            config.set.base_url = true;
        } else if (std.mem.eql(u8, key, "thinking")) {
            config.thinking = std.meta.stringToEnum(Thinking, value) orelse {
                diag.message = "`thinking` must be one of: off, default, low, medium, high";
                return error.InvalidConfig;
            };
            config.set.thinking = true;
        } else if (std.mem.eql(u8, key, "pipe_lines")) {
            config.pipe_lines = std.fmt.parseInt(usize, value, 10) catch 0;
            if (config.pipe_lines == 0) {
                diag.message = "`pipe_lines` must be a number greater than 0";
                return error.InvalidConfig;
            }
        } else if (std.mem.eql(u8, key, "pipe_bytes")) {
            config.pipe_bytes = std.fmt.parseInt(usize, value, 10) catch 0;
            if (config.pipe_bytes < 1024) {
                diag.message = "`pipe_bytes` must be a number of at least 1024";
                return error.InvalidConfig;
            }
        } else if (std.mem.eql(u8, key, "context")) {
            config.context = if (std.mem.eql(u8, value, "on"))
                true
            else if (std.mem.eql(u8, value, "off"))
                false
            else {
                diag.message = "`context` must be on or off";
                return error.InvalidConfig;
            };
        } else if (std.mem.eql(u8, key, "answer_lines")) {
            config.answer_lines = std.fmt.parseInt(usize, value, 10) catch 0;
            if (config.answer_lines == 0 or config.answer_lines > 100) {
                diag.message = "`answer_lines` must be a number from 1 to 100";
                return error.InvalidConfig;
            }
        } else {
            diag.message = "unknown key (known keys: provider, api_key, model, thinking, pipe_lines, pipe_bytes, answer_lines, base_url, context)";
            return error.InvalidConfig;
        }
    }
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2) {
        const q = value[0];
        if ((q == '"' or q == '\'') and value[value.len - 1] == q) return value[1 .. value.len - 1];
    }
    return value;
}

/// Fills in what the file left out from the provider, and takes the API
/// key from the environment. The environment wins over the file. On error,
/// `message` says what to fix.
pub fn resolve(
    arena: Allocator,
    config: *Config,
    env: *const std.process.Environ.Map,
    message: *[]const u8,
) error{ InvalidConfig, OutOfMemory }!void {
    const p = config.provider;
    if (!config.set.base_url) {
        config.base_url = p.base_url orelse {
            message.* = try std.fmt.allocPrint(arena, "set `base_url` for provider {s}", .{p.name});
            return error.InvalidConfig;
        };
    }
    if (!config.set.model) {
        config.model = p.model orelse {
            message.* = try std.fmt.allocPrint(arena, "set `model` for provider {s}", .{p.name});
            return error.InvalidConfig;
        };
    }
    if (!config.set.thinking) config.thinking = p.thinking;

    const sources = [_]?[]const u8{ generic_key_env, p.key_env };
    for (sources) |source| {
        const name = source orelse continue;
        const key = env.get(name) orelse continue;
        const trimmed = std.mem.trim(u8, key, " \t\r\n");
        if (trimmed.len > 0) {
            config.api_key = trimmed;
            break;
        }
    }
}

/// How to tell the user where an API key goes, for the provider.
pub fn missingKeyHint(arena: Allocator, provider: *const Provider, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "no API key for {s}. Set the {s} environment variable, or add `api_key = ...` to {s}",
        .{ provider.name, provider.key_env orelse generic_key_env, path },
    );
}

/// The path of the config file, or null when neither `XDG_CONFIG_HOME` nor
/// `HOME` is usable.
pub fn filePath(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    if (env.get("XDG_CONFIG_HOME")) |xdg| {
        // The XDG spec says to ignore relative paths.
        if (xdg.len > 0 and xdg[0] == '/') {
            return try std.fs.path.join(arena, &.{ xdg, "sual", "config" });
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return try std.fs.path.join(arena, &.{ home, ".config", "sual", "config" });
    }
    return null;
}

const testing = std.testing;

fn testResolve(arena: Allocator, config: *Config, env: *const std.process.Environ.Map) ![]const u8 {
    var message: []const u8 = "";
    resolve(arena, config, env, &message) catch |err| switch (err) {
        error.InvalidConfig => return message,
        else => |e| return e,
    };
    return "";
}

test "defaults" {
    const c: Config = .{};
    try testing.expectEqualStrings("groq", c.provider.name);
    try testing.expectEqualStrings("qwen/qwen3.8-27b", c.model);
    try testing.expectEqualStrings("https://api.groq.com/openai/v1", c.base_url);
    try testing.expectEqual(Thinking.low, c.thinking);
    try testing.expectEqual(@as(usize, 200), c.pipe_lines);
    try testing.expect(c.api_key == null);
}

test "the default file gives the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Config = .{};
    var diag: Diagnostic = .{};
    try parse(arena, &c, default_file, &diag);
    const env: std.process.Environ.Map = .init(arena);
    try testing.expectEqualStrings("", try testResolve(arena, &c, &env));
    const d: Config = .{};
    try testing.expectEqual(d.provider, c.provider);
    try testing.expectEqualStrings(d.model, c.model);
    try testing.expectEqualStrings(d.base_url, c.base_url);
    try testing.expectEqual(d.thinking, c.thinking);
    try testing.expectEqual(d.pipe_lines, c.pipe_lines);
    try testing.expectEqual(d.pipe_bytes, c.pipe_bytes);
    try testing.expectEqual(d.answer_lines, c.answer_lines);
    try testing.expectEqual(d.context, c.context);
    try testing.expect(c.api_key == null);
    // The commented-out base_url is the provider's.
    try testing.expect(std.mem.indexOf(u8, default_file, "# base_url = " ++ default_provider.base_url.? ++ "\n") != null);
}

test "parse a full file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var c: Config = .{};
    var diag: Diagnostic = .{};
    try parse(arena_state.allocator(), &c,
        \\# comment
        \\api_key = "gsk_abc"
        \\model=some/model
        \\
        \\  thinking = off
        \\pipe_lines = 50
        \\answer_lines = 4
        \\pipe_bytes = 2048
        \\context = off
        \\base_url = http://localhost:1234/v1/
    , &diag);
    try testing.expectEqualStrings("gsk_abc", c.api_key.?);
    try testing.expectEqualStrings("some/model", c.model);
    try testing.expectEqual(Thinking.off, c.thinking);
    try testing.expectEqualStrings("none", c.thinking.effort().?);
    try testing.expectEqual(@as(usize, 50), c.pipe_lines);
    try testing.expectEqual(@as(usize, 4), c.answer_lines);
    try testing.expectEqual(@as(usize, 2048), c.pipe_bytes);
    try testing.expect(!c.context);
    try testing.expectEqualStrings("http://localhost:1234/v1", c.base_url);
}

test "parse errors name the line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Config = .{};
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "model = x\nthinking = huge\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "nonsense\n", &diag));
    try testing.expectEqual(@as(usize, 1), diag.line);
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "pipe_lines = 0\n", &diag));
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "colour = blue\n", &diag));
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "pipe_bytes = 10\n", &diag));
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "context = maybe\n", &diag));
    try testing.expectError(error.InvalidConfig, parse(arena, &c, "provider = acme\n", &diag));
    try testing.expectEqualStrings("`provider` must be one of: groq, openai, openrouter, anthropic, gemini, mistral, deepseek, ollama, lmstudio, custom", diag.message);
}

test "a provider fills in what the file leaves out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env: std.process.Environ.Map = .init(arena);
    var diag: Diagnostic = .{};

    // The model may come before the provider.
    var c: Config = .{};
    try parse(arena, &c, "model = gpt-x\nprovider = openai\n", &diag);
    try testing.expectEqualStrings("", try testResolve(arena, &c, &env));
    try testing.expectEqualStrings("https://api.openai.com/v1", c.base_url);
    try testing.expectEqualStrings("gpt-x", c.model);
    try testing.expectEqual(Thinking.default, c.thinking);
    const options = c.requestOptions(true);
    try testing.expect(options.effort == null);
    try testing.expectEqual(chat.ThinkingStyle.reasoning_effort, options.thinking_style);

    // What the file sets wins over the provider.
    c = .{};
    try parse(arena, &c, "provider = ollama\nmodel = qwen3\nthinking = high\nbase_url = http://box:11434/v1\n", &diag);
    try testing.expectEqualStrings("", try testResolve(arena, &c, &env));
    try testing.expectEqualStrings("http://box:11434/v1", c.base_url);
    try testing.expectEqual(Thinking.high, c.thinking);

    // A provider with no default model needs one.
    c = .{};
    try parse(arena, &c, "provider = anthropic\n", &diag);
    try testing.expectEqualStrings("set `model` for provider anthropic", try testResolve(arena, &c, &env));

    // custom has no endpoint of its own.
    c = .{};
    try parse(arena, &c, "provider = custom\nmodel = m\n", &diag);
    try testing.expectEqualStrings("set `base_url` for provider custom", try testResolve(arena, &c, &env));
    c = .{};
    try parse(arena, &c, "provider = custom\nmodel = m\nbase_url = http://h/v1\n", &diag);
    try testing.expectEqualStrings("", try testResolve(arena, &c, &env));
    try testing.expect(!c.provider.needs_key);
}

test "file path follows XDG_CONFIG_HOME" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try testing.expect((try filePath(arena, &env)) == null);
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.config/sual/config", (try filePath(arena, &env)).?);
    try env.put("XDG_CONFIG_HOME", "/x");
    try testing.expectEqualStrings("/x/sual/config", (try filePath(arena, &env)).?);
    try env.put("XDG_CONFIG_HOME", "relative");
    try testing.expectEqualStrings("/home/u/.config/sual/config", (try filePath(arena, &env)).?);
}

test "environment wins over the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Config = .{};
    var diag: Diagnostic = .{};
    try parse(arena, &c, "api_key = from_file\n", &diag);
    var env: std.process.Environ.Map = .init(arena);
    _ = try testResolve(arena, &c, &env);
    try testing.expectEqualStrings("from_file", c.api_key.?);
    try env.put("GROQ_API_KEY", "from_env");
    _ = try testResolve(arena, &c, &env);
    try testing.expectEqualStrings("from_env", c.api_key.?);
    try env.put(generic_key_env, " generic\n");
    _ = try testResolve(arena, &c, &env);
    try testing.expectEqualStrings("generic", c.api_key.?);
}

test "only the provider's own variable is read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GROQ_API_KEY", "groq-key");
    var c: Config = .{};
    var diag: Diagnostic = .{};
    try parse(arena, &c, "provider = openai\nmodel = m\n", &diag);
    _ = try testResolve(arena, &c, &env);
    // A Groq key never goes to another provider.
    try testing.expect(c.api_key == null);
    try env.put("OPENAI_API_KEY", "openai-key");
    _ = try testResolve(arena, &c, &env);
    try testing.expectEqualStrings("openai-key", c.api_key.?);

    try testing.expectEqualStrings(
        "no API key for openai. Set the OPENAI_API_KEY environment variable, or add `api_key = ...` to /c",
        try missingKeyHint(arena, c.provider, "/c"),
    );
    try testing.expectEqualStrings(
        "no API key for custom. Set the SUAL_API_KEY environment variable, or add `api_key = ...` to /c",
        try missingKeyHint(arena, findProvider("custom").?, "/c"),
    );
}

test "empty and out-of-range values are errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "model =\n", "`model` must not be empty" },
        .{ "base_url = \"\"\n", "`base_url` must not be empty" },
        .{ "answer_lines = 0\n", "`answer_lines` must be a number from 1 to 100" },
        .{ "answer_lines = 101\n", "`answer_lines` must be a number from 1 to 100" },
        .{ "answer_lines = many\n", "`answer_lines` must be a number from 1 to 100" },
    };
    for (cases) |c| {
        var config: Config = .{};
        var diag: Diagnostic = .{};
        try testing.expectError(error.InvalidConfig, parse(arena, &config, c[0], &diag));
        try testing.expectEqualStrings(c[1], diag.message);
    }
    // An empty api_key means none.
    var config: Config = .{ .api_key = "old" };
    var diag: Diagnostic = .{};
    try parse(arena, &config, "api_key =\n", &diag);
    try testing.expect(config.api_key == null);
}
