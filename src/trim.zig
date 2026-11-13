//! Piped input: cleaned line by line, and cut in the middle when it is long.
//!
//! `Trimmer` takes the input in chunks, so a very large input never has to
//! be held in memory. It keeps the first `keep` lines and the last `keep`
//! lines. The lines between them are dropped and replaced with a marker.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A longer line is cut. This guards against inputs such as minified files.
pub const max_line_bytes = 4096;

pub const Result = struct {
    text: []u8,
    total_lines: usize,
    removed_lines: usize,
};

pub const Trimmer = struct {
    gpa: Allocator,
    keep: usize,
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

    pub fn init(gpa: Allocator, keep: usize) Allocator.Error!Trimmer {
        std.debug.assert(keep > 0);
        return .{ .gpa = gpa, .keep = keep, .tail = try gpa.alloc([]u8, keep) };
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
        const line = try cleanLine(t.gpa, t.current.items, t.current_cut);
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

    /// Returns the trimmed text. The caller owns `text`.
    pub fn finish(t: *Trimmer) Allocator.Error!Result {
        // A last line without a newline still counts.
        if (t.current_started) try t.endLine();

        const removed = t.total_lines - t.head.items.len - t.tail_len;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(t.gpa);

        for (t.head.items) |line| {
            try out.appendSlice(t.gpa, line);
            try out.append(t.gpa, '\n');
        }
        if (removed > 0) {
            var buf: [96]u8 = undefined;
            const marker = std.fmt.bufPrint(&buf, "[... {d} lines removed here by sual ...]\n", .{removed}) catch unreachable;
            try out.appendSlice(t.gpa, marker);
        }
        const start = if (t.tail_len == t.keep) t.tail_next else 0;
        for (0..t.tail_len) |i| {
            try out.appendSlice(t.gpa, t.tail[(start + i) % t.keep]);
            try out.append(t.gpa, '\n');
        }
        return .{
            .text = try out.toOwnedSlice(t.gpa),
            .total_lines = t.total_lines,
            .removed_lines = removed,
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
    var t: Trimmer = try .init(testing.allocator, keep);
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
