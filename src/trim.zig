//! Piped input: cleaned line by line, secrets removed, and cut in the
//! middle when it is long.
//!
//! `Trimmer` takes the input in chunks, so a very large input never has to
//! be held in memory. It keeps the first `keep` lines and the last `keep`
//! lines. The lines between them are dropped and replaced with a marker.
//! If the kept lines are still more than `max_bytes`, more lines go from
//! the middle, so that a few very long lines cannot fill the request.

const std = @import("std");
const Allocator = std.mem.Allocator;
const redact = @import("redact.zig");

/// A longer line is cut. This guards against inputs such as minified files.
pub const max_line_bytes = 4096;

pub const Result = struct {
    text: []u8,
    total_lines: usize,
    removed_lines: usize,
    /// How many secrets were replaced with `[REDACTED]`.
    redacted: usize,
};

pub const Trimmer = struct {
    gpa: Allocator,
    keep: usize,
    max_bytes: usize,
    head: std.ArrayList([]u8) = .empty,
    /// Ring buffer of the last `keep` lines seen after the head filled up.
    tail: [][]u8 = &.{},
    tail_len: usize = 0,
    tail_next: usize = 0,
    total_lines: usize = 0,
    /// The line being read. It holds at most `max_line_bytes`.
    current: std.ArrayList(u8) = .empty,
    current_cut: usize = 0,
    current_started: bool = false,
    redacted: usize = 0,
    /// Inside a PEM private key block. Its lines are replaced.
    in_private_key: bool = false,

    pub fn init(gpa: Allocator, keep: usize, max_bytes: usize) Allocator.Error!Trimmer {
        std.debug.assert(keep > 0);
        return .{ .gpa = gpa, .keep = keep, .max_bytes = max_bytes, .tail = try gpa.alloc([]u8, keep) };
    }

    pub fn deinit(t: *Trimmer) void {
        for (t.head.items) |line| t.gpa.free(line);
        t.head.deinit(t.gpa);
        for (0..t.tail_len) |i| t.gpa.free(t.tail[i]);
        t.gpa.free(t.tail);
        t.current.deinit(t.gpa);
        t.* = undefined;
    }

    pub fn feed(t: *Trimmer, bytes: []const u8) Allocator.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const part = rest[0 .. nl orelse rest.len];
            if (part.len > 0) t.current_started = true;
            const room = max_line_bytes - t.current.items.len;
            const take = @min(room, part.len);
            try t.current.appendSlice(t.gpa, part[0..take]);
            t.current_cut += part.len - take;
            if (nl) |i| {
                try t.endLine();
                rest = rest[i + 1 ..];
            } else break;
        }
    }

    fn endLine(t: *Trimmer) Allocator.Error!void {
        const clean = try cleanLine(t.gpa, t.current.items, t.current_cut);
        const line = try t.redactLine(clean);
        t.current.clearRetainingCapacity();
        t.current_cut = 0;
        t.current_started = false;
        t.total_lines += 1;

        if (t.head.items.len < t.keep) {
            errdefer t.gpa.free(line);
            try t.head.append(t.gpa, line);
            return;
        }
        if (t.tail_len == t.keep) {
            t.gpa.free(t.tail[t.tail_next]);
        } else {
            t.tail_len += 1;
        }
        t.tail[t.tail_next] = line;
        t.tail_next = (t.tail_next + 1) % t.keep;
    }

    /// Takes ownership of `clean` and returns the line to keep.
    fn redactLine(t: *Trimmer, clean: []u8) Allocator.Error![]u8 {
        if (t.in_private_key) {
            if (redact.isPemEnd(clean)) {
                t.in_private_key = false;
                return clean;
            }
            t.gpa.free(clean);
            return t.gpa.dupe(u8, redact.marker);
        }
        if (redact.isPrivateKeyBegin(clean)) {
            t.in_private_key = true;
            t.redacted += 1;
            return clean;
        }
        defer t.gpa.free(clean);
        const r = try redact.line(t.gpa, clean);
        t.redacted += r.count;
        return r.text;
    }

    /// Returns the trimmed text. The caller owns `text`.
    pub fn finish(t: *Trimmer) Allocator.Error!Result {
        // A last line without a newline still counts.
        if (t.current_started) try t.endLine();

        // The kept lines in order: the head, then the tail.
        var kept: std.ArrayList([]const u8) = .empty;
        defer kept.deinit(t.gpa);
        try kept.appendSlice(t.gpa, t.head.items);
        const start = if (t.tail_len == t.keep) t.tail_next else 0;
        for (0..t.tail_len) |i| try kept.append(t.gpa, t.tail[(start + i) % t.keep]);
        // When `keep` already dropped lines, the lines cut here must touch
        // that gap, so that one marker covers everything that is missing.
        const has_gap = t.total_lines > kept.items.len;
        const max_first = if (has_gap) t.head.items.len else kept.items.len;
        const max_last = if (has_gap) t.tail_len else kept.items.len;

        // Within `max_bytes`: lines from the start fill up to half of it,
        // and lines from the end take what is left.
        var total: usize = 0;
        for (kept.items) |line| total += line.len + 1;
        var first_n = max_first;
        var last_n = kept.items.len - max_first;
        if (total > t.max_bytes) {
            var used: usize = 0;
            first_n = 0;
            last_n = 0;
            while (first_n < max_first and used + kept.items[first_n].len + 1 <= t.max_bytes / 2) {
                used += kept.items[first_n].len + 1;
                first_n += 1;
            }
            while (last_n < @min(max_last, kept.items.len - first_n)) {
                const line = kept.items[kept.items.len - 1 - last_n];
                if (used + line.len + 1 > t.max_bytes) break;
                used += line.len + 1;
                last_n += 1;
            }
        }
        const removed = t.total_lines - first_n - last_n;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(t.gpa);
        for (kept.items[0..first_n]) |line| {
            try out.appendSlice(t.gpa, line);
            try out.append(t.gpa, '\n');
        }
        if (removed > 0) {
            var buf: [96]u8 = undefined;
            const marker = std.fmt.bufPrint(&buf, "[... {d} lines removed here by sual ...]\n", .{removed}) catch unreachable;
            try out.appendSlice(t.gpa, marker);
        }
        for (kept.items[kept.items.len - last_n ..]) |line| {
            try out.appendSlice(t.gpa, line);
            try out.append(t.gpa, '\n');
        }
        return .{
            .text = try out.toOwnedSlice(t.gpa),
            .total_lines = t.total_lines,
            .removed_lines = removed,
            .redacted = t.redacted,
        };
    }
};

/// Turns one raw line into plain, valid UTF-8 text:
/// * a line redrawn with carriage returns keeps only its last state,
/// * terminal escape sequences are removed,
/// * other control bytes are removed, except tabs,
/// * invalid UTF-8 becomes U+FFFD.
pub fn cleanLine(gpa: Allocator, raw: []const u8, cut_bytes: usize) Allocator.Error![]u8 {
    var line = std.mem.trimEnd(u8, raw, "\r");
    if (std.mem.lastIndexOfScalar(u8, line, '\r')) |i| line = line[i + 1 ..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, line.len + 40);

    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == 0x1b) {
            i = skipEscape(line, i);
        } else if (c == '\t') {
            try out.append(gpa, c);
            i += 1;
        } else if (c < 0x20 or c == 0x7f) {
            i += 1;
        } else if (c < 0x80) {
            try out.append(gpa, c);
            i += 1;
        } else {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (len > 1 and i + len <= line.len and std.unicode.utf8ValidateSlice(line[i..][0..len])) {
                try out.appendSlice(gpa, line[i..][0..len]);
                i += len;
            } else {
                try out.appendSlice(gpa, "\u{fffd}");
                i += 1;
            }
        }
    }
    if (cut_bytes > 0) {
        var buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&buf, " [... {d} bytes cut]", .{cut_bytes}) catch unreachable;
        try out.appendSlice(gpa, note);
    }
    return out.toOwnedSlice(gpa);
}

/// `line[start]` is ESC. Returns the index just past the escape sequence.
fn skipEscape(line: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= line.len) return i;
    switch (line[i]) {
        '[' => {
            // CSI: parameters and intermediates, then one final byte.
            i += 1;
            while (i < line.len and line[i] >= 0x20 and line[i] < 0x40) i += 1;
            return @min(i + 1, line.len);
        },
        ']', 'P', 'X', '^', '_' => {
            // OSC and other strings: they end at BEL or at ESC \.
            i += 1;
            while (i < line.len) : (i += 1) {
                if (line[i] == 0x07) return i + 1;
                if (line[i] == 0x1b) {
                    if (i + 1 < line.len and line[i + 1] == '\\') return i + 2;
                    return i;
                }
            }
            return i;
        },
        else => {
            // Intermediates, then one final byte. For example `ESC ( B`.
            while (i < line.len and line[i] >= 0x20 and line[i] < 0x30) i += 1;
            return @min(i + 1, line.len);
        },
    }
}

const testing = std.testing;

fn trimAll(keep: usize, input: []const u8, chunk: usize) !Result {
    return trimAllBytes(keep, 1 << 30, input, chunk);
}

fn trimAllBytes(keep: usize, max_bytes: usize, input: []const u8, chunk: usize) !Result {
    var t: Trimmer = try .init(testing.allocator, keep, max_bytes);
    defer t.deinit();
    var i: usize = 0;
    while (i < input.len) : (i += chunk) {
        try t.feed(input[i..@min(i + chunk, input.len)]);
    }
    return t.finish();
}

test "short input is kept whole" {
    const r = try trimAll(2, "a\nb\nc\nd\n", 3);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("a\nb\nc\nd\n", r.text);
    try testing.expectEqual(@as(usize, 4), r.total_lines);
    try testing.expectEqual(@as(usize, 0), r.removed_lines);
}

test "last line without a newline counts" {
    const r = try trimAll(5, "a\nb", 1);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("a\nb\n", r.text);
    try testing.expectEqual(@as(usize, 2), r.total_lines);
}

test "empty input" {
    const r = try trimAll(5, "", 1);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("", r.text);
    try testing.expectEqual(@as(usize, 0), r.total_lines);
}

test "blank lines are lines" {
    const r = try trimAll(5, "a\n\n\nb\n", 2);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("a\n\n\nb\n", r.text);
    try testing.expectEqual(@as(usize, 4), r.total_lines);
}

test "long input keeps the first and last lines" {
    const r = try trimAll(2, "1\n2\n3\n4\n5\n6\n7\n", 4);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("1\n2\n[... 3 lines removed here by sual ...]\n6\n7\n", r.text);
    try testing.expectEqual(@as(usize, 7), r.total_lines);
    try testing.expectEqual(@as(usize, 3), r.removed_lines);
}

test "10,000 lines with the default limit" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    for (1..10_001) |n| {
        var buf: [32]u8 = undefined;
        try input.appendSlice(testing.allocator, std.fmt.bufPrint(&buf, "line {d}\n", .{n}) catch unreachable);
    }
    const r = try trimAll(200, input.items, 4096);
    defer testing.allocator.free(r.text);
    try testing.expectEqual(@as(usize, 10_000), r.total_lines);
    try testing.expectEqual(@as(usize, 9_600), r.removed_lines);
    try testing.expect(std.mem.startsWith(u8, r.text, "line 1\nline 2\n"));
    try testing.expect(std.mem.indexOf(u8, r.text, "line 200\n[... 9600 lines removed here by sual ...]\nline 9801\n") != null);
    try testing.expect(std.mem.endsWith(u8, r.text, "line 10000\n"));
    try testing.expectEqual(@as(usize, 401), std.mem.count(u8, r.text, "\n"));
}

test "escape sequences and control bytes are removed" {
    const line = try cleanLine(testing.allocator, "\x1b[1;31merror:\x1b[0m bad\x07 \x1b]0;title\x07thing\x1b(B\x00\tok", 0);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("error: bad thing\tok", line);
}

test "carriage returns keep the last state of the line" {
    const line = try cleanLine(testing.allocator, "10%\r50%\r100% done\r", 0);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("100% done", line);
}

test "invalid UTF-8 is replaced" {
    const line = try cleanLine(testing.allocator, "caf\xc3\xa9 \xff\xfe \xe2\x82", 0);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("caf\u{e9} \u{fffd}\u{fffd} \u{fffd}\u{fffd}", line);
    try testing.expect(std.unicode.utf8ValidateSlice(line));
}

test "a very long line is cut" {
    const input = try testing.allocator.alloc(u8, max_line_bytes + 500);
    defer testing.allocator.free(input);
    @memset(input, 'x');
    const r = try trimAll(3, input, 1000);
    defer testing.allocator.free(r.text);
    try testing.expect(std.mem.endsWith(u8, r.text, "x [... 500 bytes cut]\n"));
    try testing.expectEqual(@as(usize, 1), r.total_lines);
}

test "the byte limit cuts more lines from the middle" {
    // Ten lines of 9 bytes each (with the newline): 90 bytes.
    const input = "line0001\nline0002\nline0003\nline0004\nline0005\nline0006\nline0007\nline0008\nline0009\nline0010\n";
    const r = try trimAllBytes(200, 40, input, 7);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("line0001\nline0002\n[... 6 lines removed here by sual ...]\nline0009\nline0010\n", r.text);
    try testing.expectEqual(@as(usize, 6), r.removed_lines);

    // The line limit and the byte limit together: one marker, one count.
    const both = try trimAllBytes(3, 40, input, 7);
    defer testing.allocator.free(both.text);
    try testing.expectEqualStrings("line0001\nline0002\n[... 6 lines removed here by sual ...]\nline0009\nline0010\n", both.text);

    // A short head never borrows lines from after the gap.
    const gap = try trimAllBytes(1, 30, input, 7);
    defer testing.allocator.free(gap.text);
    try testing.expectEqualStrings("line0001\n[... 8 lines removed here by sual ...]\nline0010\n", gap.text);
}

test "a short input is not cut by the byte limit" {
    const r = try trimAllBytes(200, 1000, "a\nb\n", 1);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings("a\nb\n", r.text);
    try testing.expectEqual(@as(usize, 0), r.removed_lines);
}

test "secrets are redacted and counted" {
    const input =
        \\export GROQ_API_KEY=gsk_abcdefghijklmnopqrstuvwxyz0123
        \\ok
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        \\QyNTUxOQAAACDa0B8m
        \\-----END OPENSSH PRIVATE KEY-----
        \\done
        \\
    ;
    const r = try trimAll(200, input, 5);
    defer testing.allocator.free(r.text);
    try testing.expectEqualStrings(
        \\export GROQ_API_KEY=[REDACTED]
        \\ok
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\[REDACTED]
        \\[REDACTED]
        \\-----END OPENSSH PRIVATE KEY-----
        \\done
        \\
    , r.text);
    try testing.expectEqual(@as(usize, 2), r.redacted);
}
