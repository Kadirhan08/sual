//! Removes secrets from text before it is sent to the model.
//!
//! Piped output, recorded command lines and questions can hold API keys,
//! tokens and passwords. Each match is replaced with `[REDACTED]`. The rules
//! aim at common shapes, not at every possible secret:
//!
//! * tokens with a known prefix, such as `gsk_...`, `ghp_...`, `sk-...`,
//!   `sk_live_...`, `AKIA...`, `xoxb-...`, and JSON Web Tokens,
//! * the value of a key whose name ends in `password`, `secret`, `token`,
//!   `api_key` and the like, in `key=value`, `key: value` and JSON forms,
//! * the credentials in an `Authorization` header, whatever the scheme, and
//!   the token after `Bearer` or `Basic`,
//! * the password in a URL such as `https://user:pass@host`,
//! * passwords on command lines: `-u user:pass`, `mysql -ppass`,
//!   `sshpass -p pass`,
//! * PEM private keys: within one line here, and over several lines in
//!   `Trimmer` in trim.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const marker = "[REDACTED]";

/// A line redacted, and how many secrets were found in it.
pub const Redacted = struct {
    text: []u8,
    count: usize,
};

const Rule = *const fn (Allocator, []const u8, *usize) Allocator.Error![]u8;

/// The rules, in order. Later rules skip what earlier ones replaced.
const rules = [_]Rule{
    inlinePrivateKeys,
    urlPasswords,
    authHeaders,
    prefixedTokens,
    cliPasswords,
    keyValues,
};

/// Redacts one line. The caller owns `text`.
pub fn line(gpa: Allocator, input: []const u8) Allocator.Error!Redacted {
    var count: usize = 0;
    var current = try gpa.dupe(u8, input);
    for (rules) |rule| {
        const next = rule(gpa, current, &count) catch |err| {
            gpa.free(current);
            return err;
        };
        gpa.free(current);
        current = next;
    }
    return .{ .text = current, .count = count };
}

/// Redacts text of any number of lines, for short text such as a command
/// line or a question. The result is allocated in `arena`.
pub fn text(arena: Allocator, input: []const u8, count: *usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    var first = true;
    var in_key = false;
    while (lines.next()) |l| {
        if (!first) try out.append(arena, '\n');
        first = false;
        if (in_key) {
            if (isPemEnd(l)) {
                in_key = false;
            } else if (isPemBodyLine(l)) {
                try out.appendSlice(arena, marker);
                continue;
            } else in_key = false;
        }
        const r = try line(arena, l);
        count.* += r.count;
        try out.appendSlice(arena, r.text);
        if (startsPrivateKeyBlock(l)) {
            in_key = true;
            count.* += 1;
        }
    }
    return out.items;
}

const pem_begin = "-----BEGIN";
const pem_end = "-----END";

/// Whether `l` starts a PEM private key block whose body is on the lines
/// that follow: it ends with the BEGIN marker, and has no END marker.
pub fn startsPrivateKeyBlock(l: []const u8) bool {
    const t = std.mem.trimEnd(u8, l, " \t\r");
    const begin = std.mem.indexOf(u8, t, pem_begin) orelse return false;
    return std.mem.endsWith(u8, t, "PRIVATE KEY-----") and
        std.mem.indexOfPos(u8, t, begin, pem_end) == null;
}

/// Whether `l` ends a PEM block.
pub fn isPemEnd(l: []const u8) bool {
    return std.mem.indexOf(u8, l, pem_end) != null;
}

/// Whether `l` can be inside the body of a PEM block: base64, or one of the
/// headers of an encrypted key, or empty.
pub fn isPemBodyLine(l: []const u8) bool {
    const t = std.mem.trim(u8, l, " \t\r");
    if (std.mem.startsWith(u8, t, "Proc-Type:") or std.mem.startsWith(u8, t, "DEK-Info:")) return true;
    for (t) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '/' or c == '=')) return false;
    }
    return true;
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

fn isValueChar(c: u8) bool {
    return !std.ascii.isWhitespace(c) and c != '"' and c != '\'';
}

fn runEnd(s: []const u8, start: usize, comptime pred: fn (u8) bool) usize {
    var i = start;
    while (i < s.len and pred(s[i])) i += 1;
    return i;
}

/// Copies `s` with `ranges` (sorted, not overlapping) replaced by the marker.
const Replacer = struct {
    gpa: Allocator,
    s: []const u8,
    out: std.ArrayList(u8) = .empty,
    copied: usize = 0,
    count: *usize,

    fn replace(r: *Replacer, start: usize, end: usize) Allocator.Error!void {
        try r.out.appendSlice(r.gpa, r.s[r.copied..start]);
        try r.out.appendSlice(r.gpa, marker);
        r.copied = end;
        r.count.* += 1;
    }

    fn finish(r: *Replacer) Allocator.Error![]u8 {
        try r.out.appendSlice(r.gpa, r.s[r.copied..]);
        return r.out.toOwnedSlice(r.gpa);
    }
};

/// `-----BEGIN ... PRIVATE KEY-----<body>-----END`, all on one line, as in
/// a JSON file that stores a key with `\n` escapes.
fn inlinePrivateKeys(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, pem_begin)) |begin| {
        // The BEGIN marker ends at the next `-----`.
        const label_end = std.mem.indexOfPos(u8, s, begin + pem_begin.len, "-----") orelse break;
        const body_start = label_end + 5;
        if (std.mem.indexOf(u8, s[begin..label_end], "PRIVATE KEY") == null) {
            i = body_start;
            continue;
        }
        const end = std.mem.indexOfPos(u8, s, body_start, pem_end) orelse break;
        if (end > body_start) try r.replace(body_start, end);
        i = end + pem_end.len;
    }
    return r.finish();
}

/// `scheme://user:password@host`: the password goes.
fn urlPasswords(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "://")) |sep| {
        const auth_start = sep + 3;
        // The authority ends at the first `/`, space, or quote.
        var end = auth_start;
        while (end < s.len and !std.ascii.isWhitespace(s[end]) and std.mem.indexOfScalar(u8, "/\"'<>", s[end]) == null) end += 1;
        const authority = s[auth_start..end];
        i = auth_start;
        const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse continue;
        const colon = std.mem.indexOfScalar(u8, authority[0..at], ':') orelse continue;
        if (colon + 1 >= at or std.mem.startsWith(u8, authority[colon + 1 ..], marker)) continue;
        try r.replace(auth_start + colon + 1, auth_start + at);
        i = auth_start + at;
    }
    return r.finish();
}

/// Whether a word after `Bearer` or `Basic` in running text looks like a
/// credential rather than an English word, as in "Basic authentication".
fn looksLikeCredential(t: []const u8) bool {
    if (t.len < 8) return false;
    var digit = false;
    var upper = false;
    var lower = false;
    for (t) |c| {
        if (std.ascii.isDigit(c)) digit = true;
        if (std.ascii.isUpper(c)) upper = true;
        if (std.ascii.isLower(c)) lower = true;
        if (c == '+' or c == '/' or c == '=') return true;
    }
    return digit or (upper and lower);
}

/// `Authorization: <scheme> <credentials>` with any scheme, and `Bearer` or
/// `Basic` followed by a credential anywhere else.
fn authHeaders(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (i > 0 and isKeyChar(s[i - 1])) {
            i += 1;
            continue;
        }
        if (startsWithIgnoreCase(s[i..], "authorization")) {
            var j = i + "authorization".len;
            if (j < s.len and (s[j] == '"' or s[j] == '\'')) j += 1;
            while (j < s.len and s[j] == ' ') j += 1;
            if (j < s.len and (s[j] == ':' or s[j] == '=')) {
                j += 1;
                while (j < s.len and s[j] == ' ') j += 1;
                if (j < s.len and (s[j] == '"' or s[j] == '\'')) j += 1;
                const scheme_end = runEnd(s, j, std.ascii.isAlphabetic);
                var start = scheme_end;
                while (start < s.len and s[start] == ' ') start += 1;
                const end = runEnd(s, start, isValueChar);
                if (scheme_end > j and start > scheme_end and end > start and
                    !std.mem.startsWith(u8, s[start..], marker))
                {
                    try r.replace(start, end);
                    i = end;
                    continue;
                }
            }
        }
        const scheme_len: usize = if (startsWithIgnoreCase(s[i..], "bearer ")) 6 else if (startsWithIgnoreCase(s[i..], "basic ")) 5 else {
            i += 1;
            continue;
        };
        var start = i + scheme_len;
        while (start < s.len and s[start] == ' ') start += 1;
        const end = runEnd(s, start, isBase64Char);
        if (!looksLikeCredential(s[start..end])) {
            i += 1;
            continue;
        }
        try r.replace(start, end);
        i = end;
    }
    return r.finish();
}

const Prefix = struct {
    text: []const u8,
    /// How many token characters must follow the prefix.
    min_body: usize,
    /// The body may hold dots, as a JSON Web Token does.
    dots: bool = false,
    /// The prefix must start a word. Most prefixes can end an ordinary
    /// word ("risk-", "task_", "network_", "highs_"). A few distinctive
    /// ones like `ghp_` cannot, and match even when glued to the text
    /// before them, if the body has a digit, as real tokens do.
    boundary: bool = true,
};

const prefixes = [_]Prefix{
    .{ .text = "gsk_", .min_body = 20, .boundary = false }, // Groq
    .{ .text = "sk-", .min_body = 20 }, // OpenAI, Anthropic (sk-ant-...)
    .{ .text = "sk_live_", .min_body = 16 }, // Stripe
    .{ .text = "sk_test_", .min_body = 16 },
    .{ .text = "rk_live_", .min_body = 16 },
    .{ .text = "rk_test_", .min_body = 16 },
    .{ .text = "whsec_", .min_body = 20 },
    .{ .text = "ghp_", .min_body = 20, .boundary = false }, // GitHub
    .{ .text = "gho_", .min_body = 20, .boundary = false },
    .{ .text = "ghu_", .min_body = 20, .boundary = false },
    .{ .text = "ghs_", .min_body = 20 },
    .{ .text = "ghr_", .min_body = 20, .boundary = false },
    .{ .text = "github_pat_", .min_body = 20, .boundary = false },
    .{ .text = "glpat-", .min_body = 16, .boundary = false }, // GitLab
    .{ .text = "xoxb-", .min_body = 10, .boundary = false }, // Slack
    .{ .text = "xoxp-", .min_body = 10, .boundary = false },
    .{ .text = "xoxa-", .min_body = 10, .boundary = false },
    .{ .text = "xoxs-", .min_body = 10, .boundary = false },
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
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
    outer: while (i < s.len) {
        const at_boundary = i == 0 or !isTokenChar(s[i - 1]);
        {
            for (prefixes) |p| {
                if (p.boundary and !at_boundary) continue;
                if (!std.mem.startsWith(u8, s[i..], p.text)) continue;
                const body_start = i + p.text.len;
                const end = if (p.dots) runEnd(s, body_start, isTokenOrDot) else runEnd(s, body_start, isTokenChar);
                if (end - body_start < p.min_body) continue;
                if (p.dots and std.mem.count(u8, s[body_start..end], ".") < 2) continue;
                if (!at_boundary and std.mem.indexOfAny(u8, s[body_start..end], "0123456789") == null) continue;
                try r.replace(i, end);
                i = end;
                continue :outer;
            }
        }
        i += 1;
    }
    return r.finish();
}

/// Where the word at `i` starts a command-line word: at the start, or after
/// a space or a quote.
fn atWordStart(s: []const u8, i: usize) bool {
    return i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t' or s[i - 1] == '"' or s[i - 1] == '\'';
}

/// The value at `start`: up to the matching quote, or to whitespace.
fn valueRange(s: []const u8, start: usize) struct { start: usize, end: usize } {
    if (start < s.len and (s[start] == '"' or s[start] == '\'')) {
        const end = std.mem.indexOfScalarPos(u8, s, start + 1, s[start]) orelse s.len;
        return .{ .start = start + 1, .end = end };
    }
    return .{ .start = start, .end = runEnd(s, start, isValueChar) };
}

/// Whether `s` names one of `commands` as a word before `before`.
fn mentionsCommand(s: []const u8, before: usize, commands: []const []const u8) bool {
    var words = std.mem.tokenizeAny(u8, s[0..before], " \t;|&()'\"/");
    while (words.next()) |w| {
        for (commands) |c| {
            if (std.mem.eql(u8, w, c)) return true;
        }
    }
    return false;
}

const mysql_commands = [_][]const u8{ "mysql", "mariadb", "mysqldump", "mysqladmin", "mysqlsh", "mariadb-dump" };

/// Passwords in command-line options: `-u user:pass` and `--user user:pass`
/// (curl and others), `-ppass` after mysql and its relatives, and
/// `-p pass` after sshpass.
fn cliPasswords(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '-' or !atWordStart(s, i)) {
            i += 1;
            continue;
        }
        // `-u user:pass`, `-uuser:pass`, `--user user:pass`, `--user=user:pass`.
        const user_len: usize = if (std.mem.startsWith(u8, s[i..], "--user") and (i + 6 == s.len or s[i + 6] == ' ' or s[i + 6] == '='))
            6
        else if (std.mem.startsWith(u8, s[i..], "-u"))
            2
        else
            0;
        if (user_len > 0) {
            var j = i + user_len;
            if (j < s.len and s[j] == '=') j += 1;
            while (j < s.len and s[j] == ' ') j += 1;
            const v = valueRange(s, j);
            if (std.mem.indexOfScalar(u8, s[v.start..v.end], ':')) |colon| {
                const pass_start = v.start + colon + 1;
                if (pass_start < v.end and !std.mem.startsWith(u8, s[pass_start..], marker)) {
                    try r.replace(pass_start, v.end);
                    i = v.end;
                    continue;
                }
            }
        }
        // `-ppass` for mysql, `-p pass` or `-ppass` for sshpass.
        if (std.mem.startsWith(u8, s[i..], "-p") and i + 2 < s.len) {
            const attached = s[i + 2] != ' ';
            if (attached and s[i + 2] != '-' and mentionsCommand(s, i, &mysql_commands)) {
                const v = valueRange(s, i + 2);
                if (v.end > v.start and !std.mem.startsWith(u8, s[v.start..], marker)) {
                    try r.replace(v.start, v.end);
                    i = v.end;
                    continue;
                }
            }
            if (mentionsCommand(s, i, &.{"sshpass"})) {
                var j = i + 2;
                while (j < s.len and s[j] == ' ') j += 1;
                const v = valueRange(s, j);
                if (v.end > v.start and !std.mem.startsWith(u8, s[v.start..], marker)) {
                    try r.replace(v.start, v.end);
                    i = v.end;
                    continue;
                }
            }
        }
        i += 1;
    }
    return r.finish();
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

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn isSecretKey(key: []const u8) bool {
    for (secret_key_endings) |ending| {
        if (endsWithIgnoreCase(key, ending)) return true;
    }
    return false;
}

/// Values that are not secrets even after a secret-sounding key.
fn isHarmlessValue(key: []const u8, v: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "none", "yes", "no" }) |word| {
        if (std.ascii.eqlIgnoreCase(v, word)) return true;
    }
    // A shell variable or command substitution, not the secret itself.
    if (v[0] == '$') return true;
    // Small numbers after a `...token` key, such as `max_token: 100`. A
    // number after `password` is a password.
    if (endsWithIgnoreCase(key, "token") and v.len < 8) {
        for (v) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        return true;
    }
    return false;
}

/// `KEY=value`, `key: value`, `"key": "value"`, `--password=value`.
fn keyValues(gpa: Allocator, s: []const u8, count: *usize) Allocator.Error![]u8 {
    var r: Replacer = .{ .gpa = gpa, .s = s, .count = count };
    errdefer r.out.deinit(gpa);
    var i: usize = 0;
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
        const colon = s[j] == ':';
        j += 1;
        if (j < s.len and s[j] == '=') continue; // `==` is a comparison.
        while (j < s.len and s[j] == ' ') j += 1;

        var value_start = j;
        var value_end = j;
        if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
            // A quoted value. Backslash escapes, as in JSON, do not end it.
            const quote = s[j];
            value_start = j + 1;
            value_end = value_start;
            while (value_end < s.len and s[value_end] != quote) {
                value_end += if (s[value_end] == '\\' and value_end + 1 < s.len) 2 else 1;
            }
            value_end = @min(value_end, s.len);
        } else if (colon) {
            // `key: value` runs to the end of the line, as in YAML and in
            // headers, or to a separator.
            while (value_end < s.len and std.mem.indexOfScalar(u8, ",;\"'})]", s[value_end]) == null) value_end += 1;
            value_end = value_start + std.mem.trimEnd(u8, s[value_start..value_end], " \t").len;
        } else {
            while (value_end < s.len and !std.ascii.isWhitespace(s[value_end]) and
                std.mem.indexOfScalar(u8, ",;&\"'})]", s[value_end]) == null) value_end += 1;
        }
        const value = s[value_start..value_end];
        // Already replaced by an earlier rule. An unquoted value stops at
        // the `]` of the marker, so look one byte further.
        if (std.mem.indexOf(u8, s[value_start..@min(s.len, value_end + 1)], marker) != null) continue;
        if (value.len == 0 or isHarmlessValue(key, value)) continue;

        try r.replace(value_start, value_end);
        i = value_end;
    }
    return r.finish();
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
    try testing.expect(startsPrivateKeyBlock("-----BEGIN OPENSSH PRIVATE KEY-----"));
    try testing.expect(startsPrivateKeyBlock("key.pem:-----BEGIN RSA PRIVATE KEY-----  "));
    try testing.expect(!startsPrivateKeyBlock("-----BEGIN CERTIFICATE-----"));
    try testing.expect(!startsPrivateKeyBlock("x = \"-----BEGIN PRIVATE KEY-----\""));
    try testing.expect(!startsPrivateKeyBlock("-----BEGIN PRIVATE KEY-----abc-----END PRIVATE KEY-----"));
    try testing.expect(isPemEnd("-----END RSA PRIVATE KEY-----"));
    try testing.expect(isPemBodyLine("MIIEvQIBADANBgkqhkiG9w0BAQEFAASC+/=="));
    try testing.expect(isPemBodyLine("Proc-Type: 4,ENCRYPTED"));
    try testing.expect(!isPemBodyLine("src/main.go:12: something else"));
}

test "a private key on one line" {
    try expectRedacted(
        "{\"private_key\": \"-----BEGIN PRIVATE KEY-----[REDACTED]-----END PRIVATE KEY-----\\n\", \"client_email\": \"a@b.com\"}",
        1,
        "{\"private_key\": \"-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADAN\\nBgkqhkiG\\n-----END PRIVATE KEY-----\\n\", \"client_email\": \"a@b.com\"}",
    );
    try expectRedacted("-----BEGIN CERTIFICATE-----abc-----END CERTIFICATE-----", 0, "-----BEGIN CERTIFICATE-----abc-----END CERTIFICATE-----");
    // Another secret on the same line still goes.
    try expectRedacted("GROQ_API_KEY=[REDACTED] # -----BEGIN RSA PRIVATE KEY-----", 1, "GROQ_API_KEY=gsk_abcdefghijklmnopqrstuvwxyz0123 # -----BEGIN RSA PRIVATE KEY-----");
}

test "authorization headers with any scheme" {
    try expectRedacted("Authorization: Token [REDACTED]", 1, "Authorization: Token 9944b09199c62bcf9418ad846dd0e4bbdfc6ee4b");
    try expectRedacted("-H 'authorization: token [REDACTED]'", 1, "-H 'authorization: token abc'");
    try expectRedacted("Authorization: Bot [REDACTED]", 1, "Authorization: Bot MTk4NjIyNDgzNDcxOTI1MjQ4");
    try expectRedacted("\"Authorization\": \"Digest [REDACTED]\"", 1, "\"Authorization\": \"Digest username=x\"");
    try expectRedacted("Authorization: [REDACTED]", 1, "Authorization: s3cr3t-value");
    // Words in running text are not credentials.
    try expectRedacted("Basic authentication failed", 0, "Basic authentication failed");
    try expectRedacted("a bearer instrument", 0, "a bearer instrument");
}

test "passwords on command lines" {
    try expectRedacted("mysql --password=[REDACTED] -u root", 1, "mysql --password=123456 -u root");
    try expectRedacted("mysql -u root -p[REDACTED] db", 1, "mysql -u root -phunter2 db");
    try expectRedacted("mysql -u root -p db", 0, "mysql -u root -p db");
    try expectRedacted("sshpass -p '[REDACTED]' ssh host", 1, "sshpass -p 'pw word' ssh host");
    try expectRedacted("sshpass -p[REDACTED] ssh host", 1, "sshpass -ppw ssh host");
    try expectRedacted("curl -u admin:[REDACTED] https://x", 1, "curl -u admin:pass https://x");
    try expectRedacted("curl --user=admin:[REDACTED] x", 1, "curl --user=admin:p4ss x");
    try expectRedacted("curl -u \"me:[REDACTED]\" x", 1, "curl -u \"me:a b\" x");
    // `-p` means something else for other commands, and `-u user` has no
    // password.
    try expectRedacted("ssh -p2222 host", 0, "ssh -p2222 host");
    try expectRedacted("tar -u -f x.tar", 0, "tar -u -f x.tar");
    try expectRedacted("sudo -u postgres psql", 0, "sudo -u postgres psql");
}

test "distinctive prefixes need no word boundary" {
    try expectRedacted("key:x[REDACTED]", 1, "key:xgsk_abcdefghijklmnopqrstuvwxyz0123");
    // Glued, but no digit: a word, not a token.
    try expectRedacted("xgsk_abcdefghijklmnopqrstuvwxyz", 0, "xgsk_abcdefghijklmnopqrstuvwxyz");
    try expectRedacted("risk-assessment-framework-version-two", 0, "risk-assessment-framework-version-two");
    try expectRedacted("FASIA0123456789ABCDEF", 0, "FASIA0123456789ABCDEF");
}

test "snake_case words are not tokens" {
    const words = [_][]const u8{
        "tests/network_test_connection_timeout_handling.py",
        "test_create_task_test_environment_with_defaults",
        "benchmark_test_results_for_the_new_parser_v2",
        "framework_test_suite_configuration_loader_01",
        "disk_test_partition_layout_verification_2024",
        "daily_highs_and_lows_by_region_2024",
        "my-company-pypi-mirror-for-internal-packages-01",
    };
    for (words) |w| try expectRedacted(w, 0, w);
}

test "Stripe keys" {
    try expectRedacted("[REDACTED]", 1, "sk_live_4eC39HqLyjWDarjtT1zdp7dc");
    try expectRedacted("key=[REDACTED]", 1, "key=rk_test_4eC39HqLyjWDarjtT1zdp7dc");
}

test "values that are not secrets, and values with spaces" {
    try expectRedacted("PASSWORD=$(cat /run/secret)", 0, "PASSWORD=$(cat /run/secret)");
    try expectRedacted("DB_PASSWORD=$DB_PASS", 0, "DB_PASSWORD=$DB_PASS");
    try expectRedacted("password: [REDACTED]", 1, "password: correct horse battery staple");
    try expectRedacted("token: [REDACTED], expires: 5", 1, "token: abc123, expires: 5");
    try expectRedacted("{\"password\":\"[REDACTED]\"}", 1, "{\"password\":\"a\\\"b secret\"}");
    try expectRedacted("max_token: 100", 0, "max_token: 100");
}

test "random lines never crash, and planted secrets never survive" {
    var prng: std.Random.DefaultPrng = .init(0x5ec2e7);
    const r = prng.random();
    const fragments = [_][]const u8{
        "word",          "=",           ":",        "\"",  "'", " ", "-u", "-p", "--user", "mysql",                       "sshpass",                   "Bearer", "Basic",
        "Authorization", "token",       "password", "://", "@", "$", "[",  "]",  "\\",     "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", marker,   "\u{4f60}",
        "x.y",           "--password=",
    };
    const shapes = [_]struct { prefix: []const u8, body: usize, upper: bool = false, glued: bool = false }{
        .{ .prefix = "gsk_", .body = 32, .glued = true },
        .{ .prefix = "ghp_", .body = 36, .glued = true },
        .{ .prefix = "github_pat_", .body = 40, .glued = true },
        .{ .prefix = "sk-proj-", .body = 40 },
        .{ .prefix = "sk_live_", .body = 24 },
        .{ .prefix = "xoxb-", .body = 30, .glued = true },
        .{ .prefix = "glpat-", .body = 20, .glued = true },
        .{ .prefix = "AKIA", .body = 16, .upper = true },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    for (0..5000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const gpa = arena_state.allocator();
        var input: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 12)) |_| try input.appendSlice(gpa, fragments[r.uintLessThan(usize, fragments.len)]);

        // A secret of a known shape, as a word of its own.
        const shape = shapes[r.uintLessThan(usize, shapes.len)];
        const body = try gpa.alloc(u8, shape.body);
        const alphabet = if (shape.upper) "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" else "abcdefghijklmnopqrstuvwxyzABCDEFGHIJ0123456789";
        for (body) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        body[r.uintLessThan(usize, body.len)] = '7'; // Real tokens have a digit.
        // A distinctive prefix is found even when glued to the text before.
        try input.appendSlice(gpa, if (shape.glued and r.boolean()) "x" else " ");
        try input.appendSlice(gpa, shape.prefix);
        try input.appendSlice(gpa, body);
        try input.appendSlice(gpa, " ");
        for (0..r.uintLessThan(usize, 12)) |_| try input.appendSlice(gpa, fragments[r.uintLessThan(usize, fragments.len)]);

        const out = try line(gpa, input.items);
        if (std.mem.indexOf(u8, out.text, body) != null) {
            std.debug.print("\nsecret survived in: {s}\nout: {s}\n", .{ input.items, out.text });
            return error.TestUnexpectedResult;
        }
        try testing.expect(out.count >= 1);

        // Text of any number of lines, PEM blocks included.
        var count: usize = 0;
        _ = try text(gpa, try std.mem.replaceOwned(u8, gpa, input.items, ":", "\n"), &count);
    }
}

fn redactWithFailures(gpa: Allocator) !void {
    const r = try line(gpa, "curl -u me:pw -H 'Authorization: Bearer abcdefgh12345678' https://u:p@h/?token=xyz gsk_abcdefghijklmnopqrstuvwxyz");
    gpa.free(r.text);
}

test "no leaks when an allocation fails while redacting" {
    try testing.checkAllAllocationFailures(testing.allocator, redactWithFailures, .{});
}
