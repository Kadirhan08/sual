//! Configuration: defaults, the config file, and the environment.
//!
//! The file is `$XDG_CONFIG_HOME/sual/config`, or `~/.config/sual/config`
//! when `XDG_CONFIG_HOME` is not set. It holds `key = value` lines. Lines
//! that start with `#` are comments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const api_key_env = "GROQ_API_KEY";

pub const Thinking = enum {
    off,
    default,
    low,
    medium,
    high,

    /// The value Groq accepts for `reasoning_effort`.
    pub fn effort(t: Thinking) []const u8 {
        return switch (t) {
            .off => "none",
            .default => "default",
            .low => "low",
            .medium => "medium",
            .high => "high",
        };
    }
};

pub const Config = struct {
    api_key: ?[]const u8 = null,
    model: []const u8 = "qwen/qwen3.8-27b",
    thinking: Thinking = .low,
    /// Piped input keeps this many lines from the start and this many from
    /// the end.
    pipe_lines: usize = 200,
    /// Piped input is cut to at most this many bytes, from the middle.
    pipe_bytes: usize = 32 * 1024,
    /// How many lines of the answer the UI shows.
    answer_lines: usize = 6,
    base_url: []const u8 = "https://api.groq.com/openai/v1",
    /// Tell the model the working directory, the distribution, and the
    /// previous command with its exit status.
    context: bool = true,
};

/// Where a parse error happened. Filled in when `parse` fails.
pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{InvalidConfig} || Allocator.Error;

/// Applies the text of a config file on top of `config`. Strings are copied
/// into `arena`.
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

        if (std.mem.eql(u8, key, "api_key")) {
            config.api_key = if (value.len == 0) null else try arena.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "model")) {
            if (value.len == 0) {
                diag.message = "`model` must not be empty";
                return error.InvalidConfig;
            }
            config.model = try arena.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "base_url")) {
            if (value.len == 0) {
                diag.message = "`base_url` must not be empty";
                return error.InvalidConfig;
            }
            config.base_url = try arena.dupe(u8, std.mem.trimEnd(u8, value, "/"));
        } else if (std.mem.eql(u8, key, "thinking")) {
            config.thinking = std.meta.stringToEnum(Thinking, value) orelse {
                diag.message = "`thinking` must be one of: off, default, low, medium, high";
                return error.InvalidConfig;
            };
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
            diag.message = "unknown key (known keys: api_key, model, thinking, pipe_lines, pipe_bytes, answer_lines, base_url, context)";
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

/// Applies the environment on top of `config`. The environment wins over
/// the file.
pub fn applyEnv(config: *Config, env: *const std.process.Environ.Map) void {
    if (env.get(api_key_env)) |key| {
        const trimmed = std.mem.trim(u8, key, " \t\r\n");
        if (trimmed.len > 0) config.api_key = trimmed;
    }
}

const testing = std.testing;

test "defaults" {
    const c: Config = .{};
    try testing.expectEqualStrings("qwen/qwen3.8-27b", c.model);
    try testing.expectEqual(Thinking.low, c.thinking);
    try testing.expectEqual(@as(usize, 200), c.pipe_lines);
    try testing.expect(c.api_key == null);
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
    try testing.expectEqualStrings("none", c.thinking.effort());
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
    applyEnv(&c, &env);
    try testing.expectEqualStrings("from_file", c.api_key.?);
    try env.put(api_key_env, "from_env");
    applyEnv(&c, &env);
    try testing.expectEqualStrings("from_env", c.api_key.?);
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
