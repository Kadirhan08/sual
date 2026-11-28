//! Removes secrets from text before it is sent to the model.
//!
//! Piped output and recorded command lines can hold API keys, tokens and
//! passwords. Each match is replaced with `[REDACTED]`. The rules aim at
//! common shapes, not at every possible secret:
//!
//! * tokens with a known prefix, such as `gsk_...`, `ghp_...`, `sk-...`,
//!   `AKIA...`, `xoxb-...`, and JSON Web Tokens,
//! * the value of a key whose name ends in `password`, `secret`, `token`,
//!   `api_key` and the like, in `key=value`, `key: value` and JSON forms,
//! * the token after `Bearer` or `Basic`,
//! * the password in a URL such as `https://user:pass@host`,
//! * the body of a PEM private key block (see `Trimmer` in trim.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const marker = "[REDACTED]";

/// A line redacted, and how many secrets were found in it.
pub const Redacted = struct {
    text: []u8,
    count: usize,
};

/// Redacts one line. The caller owns `text`.
pub fn line(gpa: Allocator, input: []const u8) Allocator.Error!Redacted {
    var count: usize = 0;
    const a = try urlPasswords(gpa, input, &count);
    defer gpa.free(a);
    const b = try authSchemes(gpa, a, &count);
    defer gpa.free(b);
    const c = try prefixedTokens(gpa, b, &count);
    defer gpa.free(c);
    const d = try keyValues(gpa, c, &count);
    return .{ .text = d, .count = count };
}

/// Redacts text of any number of lines, for short text such as a command
/// line. The result is allocated in `arena`.
pub fn text(arena: Allocator, input: []const u8, count: *usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    var first = true;
    while (lines.next()) |l| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const r = try line(arena, l);
        count.* += r.count;
        try out.appendSlice(arena, r.text);
    }
    return out.items;
}

/// Whether `l` starts a PEM private key block.
pub fn isPrivateKeyBegin(l: []const u8) bool {
    return std.mem.indexOf(u8, l, "-----BEGIN") != null and
        std.mem.indexOf(u8, l, "PRIVATE KEY") != null;
}

/// Whether `l` ends a PEM block.
pub fn isPemEnd(l: []const u8) bool {
    return std.mem.indexOf(u8, l, "-----END") != null;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Characters of a base64 or similar token.
fn isBase64Char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '-', '_', '.', '~', '+', '/', '=' => true,
        else => false,
    };
}

fn runEnd(s: []const u8, start: usize, comptime pred: fn (u8) bool) usize {
    var i = start;
    while (i < s.len and pred(s[i])) i += 1;
    return i;
}

/// `scheme://user:password@host`: the password goes.
fn urlPasswords(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "://")) |sep| {
        const auth_start = sep + 3;
        // The authority ends at the first `/`, space, or quote.
        var end = auth_start;
        while (end < s.len and !std.ascii.isWhitespace(s[end]) and std.mem.indexOfScalar(u8, "/\"'<>", s[end]) == null) end += 1;
        const authority = s[auth_start..end];
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
            if (std.mem.indexOfScalar(u8, authority[0..at], ':')) |colon| {
                if (colon + 1 < at) {
                    try out.appendSlice(gpa, s[i .. auth_start + colon + 1]);
                    try out.appendSlice(gpa, marker);
                    count.* += 1;
                    i = auth_start + at;
                    continue;
                }
            }
        }
        try out.appendSlice(gpa, s[i..auth_start]);
        i = auth_start;
    }
    try out.appendSlice(gpa, s[i..]);
    return out.toOwnedSlice(gpa);
}

/// `Bearer <token>` and `Basic <token>`.
fn authSchemes(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var copied: usize = 0;
    while (i < s.len) : (i += 1) {
        if (i > 0 and isTokenChar(s[i - 1])) continue;
        const scheme_len: usize = if (startsWithIgnoreCase(s[i..], "bearer ")) 6 else if (startsWithIgnoreCase(s[i..], "basic ")) 5 else continue;
        var start = i + scheme_len;
        while (start < s.len and s[start] == ' ') start += 1;
        const end = runEnd(s, start, isBase64Char);
        if (end - start < 8 or std.mem.startsWith(u8, s[start..], marker)) continue;
        try out.appendSlice(gpa, s[copied..start]);
        try out.appendSlice(gpa, marker);
        count.* += 1;
        copied = end;
        i = end;
    }
    try out.appendSlice(gpa, s[copied..]);
    return out.toOwnedSlice(gpa);
}

const Prefix = struct {
    text: []const u8,
    /// How many token characters must follow the prefix.
    min_body: usize,
    /// The body may hold dots, as a JSON Web Token does.
    dots: bool = false,
};

const prefixes = [_]Prefix{
    .{ .text = "gsk_", .min_body = 20 }, // Groq
    .{ .text = "sk-", .min_body = 20 }, // OpenAI, Anthropic (sk-ant-...)
    .{ .text = "ghp_", .min_body = 20 }, // GitHub
    .{ .text = "gho_", .min_body = 20 },
    .{ .text = "ghu_", .min_body = 20 },
    .{ .text = "ghs_", .min_body = 20 },
    .{ .text = "ghr_", .min_body = 20 },
    .{ .text = "github_pat_", .min_body = 20 },
    .{ .text = "glpat-", .min_body = 16 }, // GitLab
    .{ .text = "xoxb-", .min_body = 10 }, // Slack
    .{ .text = "xoxp-", .min_body = 10 },
    .{ .text = "xoxa-", .min_body = 10 },
    .{ .text = "xoxs-", .min_body = 10 },
    .{ .text = "AKIA", .min_body = 16 }, // AWS access key IDs
    .{ .text = "ASIA", .min_body = 16 },
    .{ .text = "AIza", .min_body = 30 }, // Google API keys
    .{ .text = "npm_", .min_body = 30 },
    .{ .text = "hf_", .min_body = 30 }, // Hugging Face
    .{ .text = "pypi-", .min_body = 30 },
    .{ .text = "eyJ", .min_body = 30, .dots = true }, // JSON Web Tokens
};

fn isTokenOrDot(c: u8) bool {
    return isTokenChar(c) or c == '.';
}

fn prefixedTokens(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var copied: usize = 0;
    outer: while (i < s.len) {
        if (i == 0 or !isTokenChar(s[i - 1])) {
            for (prefixes) |p| {
                if (!std.mem.startsWith(u8, s[i..], p.text)) continue;
                const body_start = i + p.text.len;
                const end = if (p.dots) runEnd(s, body_start, isTokenOrDot) else runEnd(s, body_start, isTokenChar);
                if (end - body_start < p.min_body) continue;
                if (p.dots and std.mem.count(u8, s[body_start..end], ".") < 2) continue;
                try out.appendSlice(gpa, s[copied..i]);
                try out.appendSlice(gpa, marker);
                count.* += 1;
                copied = end;
                i = end;
                continue :outer;
            }
        }
        i += 1;
    }
    try out.appendSlice(gpa, s[copied..]);
    return out.toOwnedSlice(gpa);
}

/// A key whose name ends in one of these holds a secret.
const secret_key_endings = [_][]const u8{
    "password",
    "passwd",
    "passphrase",
    "secret",
    "token",
    "api_key",
    "apikey",
    "api-key",
    "access_key",
    "private_key",
    "credential",
    "credentials",
    "authorization",
};

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isSecretKey(key: []const u8) bool {
    for (secret_key_endings) |ending| {
        if (key.len >= ending.len and std.ascii.eqlIgnoreCase(key[key.len - ending.len ..], ending)) return true;
    }
    return false;
}

/// Values that are not secrets even after a secret-sounding key.
fn isHarmlessValue(v: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "none", "bearer", "basic", "yes", "no" }) |word| {
        if (std.ascii.eqlIgnoreCase(v, word)) return true;
    }
    // Small numbers, such as `max_token: 100`.
    if (v.len < 8) {
        for (v) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        return true;
    }
    return false;
}

/// `KEY=value`, `key: value`, `"key": "value"`, `--password=value`.
fn keyValues(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var copied: usize = 0;
    while (i < s.len) {
        if (!isKeyChar(s[i]) or (i > 0 and isKeyChar(s[i - 1]))) {
            i += 1;
            continue;
        }
        const key_end = runEnd(s, i, isKeyChar);
        const key = s[i..key_end];
        i = key_end;
        if (!isSecretKey(key)) continue;

        var j = key_end;
        if (j < s.len and (s[j] == '"' or s[j] == '\'')) j += 1;
        while (j < s.len and s[j] == ' ') j += 1;
        if (j >= s.len or (s[j] != '=' and s[j] != ':')) continue;
        j += 1;
        if (j < s.len and s[j] == '=') continue; // `==` is a comparison.
        while (j < s.len and s[j] == ' ') j += 1;

        var value_start = j;
        var value_end = j;
        if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
            const quote = s[j];
            value_start = j + 1;
            value_end = std.mem.indexOfScalarPos(u8, s, value_start, quote) orelse s.len;
        } else {
            while (value_end < s.len and !std.ascii.isWhitespace(s[value_end]) and
                std.mem.indexOfScalar(u8, ",;&\"'})]", s[value_end]) == null) value_end += 1;
        }
        // An earlier rule already replaced it.
        if (std.mem.startsWith(u8, s[value_start..], marker)) continue;
        const value = s[value_start..value_end];
        if (value.len == 0 or isHarmlessValue(value)) continue;

        try out.appendSlice(gpa, s[copied..value_start]);
        try out.appendSlice(gpa, marker);
        count.* += 1;
        copied = value_end;
        i = value_end;
    }
    try out.appendSlice(gpa, s[copied..]);
    return out.toOwnedSlice(gpa);
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

const testing = std.testing;

fn expectRedacted(expected: []const u8, expected_count: usize, input: []const u8) !void {
    const r = try line(testing.allocator, input);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings(expected, r.text);
    try testing.expectEqual(expected_count, r.count);
}

test "plain text is left alone" {
    try expectRedacted("make: *** [all] Error 2", 0, "make: *** [all] Error 2");
    try expectRedacted("tokenizer=bert max_tokens: 100", 0, "tokenizer=bert max_tokens: 100");
    try expectRedacted("if [ $token == x ]", 0, "if [ $token == x ]");
    try expectRedacted("PWD=/home/u SHELL=/bin/bash", 0, "PWD=/home/u SHELL=/bin/bash");
    try expectRedacted("https://example.com/a:b@c", 0, "https://example.com/a:b@c");
    try expectRedacted("task-runner skill-tree", 0, "task-runner skill-tree");
}

test "tokens with known prefixes" {
    try expectRedacted("key [REDACTED] end", 1, "key gsk_abcdefghijklmnopqrstuvwxyz0123 end");
    try expectRedacted("[REDACTED]", 1, "ghp_0123456789abcdefghijABCDEFGHIJ");
    try expectRedacted("id=[REDACTED]", 1, "id=AKIAIOSFODNN7EXAMPLE");
    try expectRedacted("x [REDACTED] y", 1, "x eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N y");
    // Too short to be a key.
    try expectRedacted("sk-short", 0, "sk-short");
}

test "secret-sounding keys" {
    try expectRedacted("GITHUB_TOKEN=[REDACTED] make", 1, "GITHUB_TOKEN=abc123def make");
    try expectRedacted("DB_PASSWORD: [REDACTED]", 1, "DB_PASSWORD: hunter2");
    try expectRedacted("{\"client_secret\": \"[REDACTED]\", \"id\": 7}", 1, "{\"client_secret\": \"s3cr3t value\", \"id\": 7}");
    try expectRedacted("mysql --password=[REDACTED] -u root", 1, "mysql --password=p4ss -u root");
    try expectRedacted("?api_key=[REDACTED]&page=2", 1, "?api_key=xyz789&page=2");
    try expectRedacted("AWS_SECRET_ACCESS_KEY=[REDACTED]", 1, "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG");
    try expectRedacted("password:", 0, "password:");
    try expectRedacted("verbose_token: true", 0, "verbose_token: true");
    try expectRedacted("GROQ_API_KEY=[REDACTED]", 1, "GROQ_API_KEY=gsk_abcdefghijklmnopqrstuvwxyz0123");
    try expectRedacted("token: \"[REDACTED]\"", 1, "token: \"gsk_abcdefghijklmnopqrstuvwxyz0123\"");
}

test "authorization headers and URLs" {
    try expectRedacted("-H 'Authorization: Bearer [REDACTED]'", 1, "-H 'Authorization: Bearer abcdefghijklmnop'");
    try expectRedacted("Authorization: Basic [REDACTED]", 1, "Authorization: Basic dXNlcjpwYXNzd29yZA==");
    try expectRedacted("git clone https://me:[REDACTED]@github.com/a/b", 1, "git clone https://me:hunter2@github.com/a/b");
    try expectRedacted("postgres://u:[REDACTED]@db:5432/x", 1, "postgres://u:pw@db:5432/x");
}

test "multi-line text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var count: usize = 0;
    const out = try text(arena_state.allocator(), "TOKEN=abcdef\nls\nX_SECRET=zzzzzz", &count);
    try testing.expectEqualStrings("TOKEN=[REDACTED]\nls\nX_SECRET=[REDACTED]", out);
    try testing.expectEqual(@as(usize, 2), count);
}

test "PEM markers" {
    try testing.expect(isPrivateKeyBegin("-----BEGIN OPENSSH PRIVATE KEY-----"));
    try testing.expect(isPrivateKeyBegin("-----BEGIN RSA PRIVATE KEY-----"));
    try testing.expect(!isPrivateKeyBegin("-----BEGIN CERTIFICATE-----"));
    try testing.expect(isPemEnd("-----END RSA PRIVATE KEY-----"));
}
