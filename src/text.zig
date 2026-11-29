//! Text helpers for the UI: display width, cutting, and word wrapping.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The number of terminal columns a code point takes. This is a small
/// approximation of `wcwidth`.
pub fn charWidth(cp: u21) usize {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (cp < 0x300) return 1;
    // Combining marks, zero width spaces and joiners, variation selectors.
    if ((cp >= 0x300 and cp <= 0x36f) or
        (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x20d0 and cp <= 0x20ff) or
        (cp >= 0xfe00 and cp <= 0xfe0f) or
        cp == 0xfeff) return 0;
    // East Asian wide and fullwidth ranges, and emoji.
    if ((cp >= 0x1100 and cp <= 0x115f) or
        (cp >= 0x2e80 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1faff) or
        (cp >= 0x20000 and cp <= 0x3fffd)) return 2;
    return 1;
}

pub const CodePoint = struct { cp: u21, len: usize };

/// Decodes the code point at the start of `s`. `s` must not be empty.
/// Invalid bytes decode as U+FFFD with length 1.
pub fn decode(s: []const u8) CodePoint {
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (len > s.len) return .{ .cp = 0xfffd, .len = 1 };
    const cp = std.unicode.utf8Decode(s[0..len]) catch return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = cp, .len = len };
}

pub fn width(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s[i..]);
        w += charWidth(d.cp);
        i += d.len;
    }
    return w;
}

/// The longest prefix of `s` that fits in `max` columns.
pub fn fit(s: []const u8, max: usize) []const u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s[i..]);
        const cw = charWidth(d.cp);
        if (w + cw > max) break;
        w += cw;
        i += d.len;
    }
    return s[0..i];
}

/// The longest suffix of `s` that fits in `max` columns.
pub fn fitEnd(s: []const u8, max: usize) []const u8 {
    var start = s.len;
    var w: usize = 0;
    while (start > 0) {
        var prev = start - 1;
        while (prev > 0 and (s[prev] & 0xc0) == 0x80) prev -= 1;
        const cw = charWidth(decode(s[prev..start]).cp);
        if (w + cw > max) break;
        w += cw;
        start = prev;
    }
    return s[start..];
}

/// Makes text safe to print on a terminal. Model output is not trusted: it
/// must not be able to send escape sequences. Tabs become spaces. Other
/// control characters are dropped, except line feeds when `keep_newlines`
/// is set. Invalid UTF-8 becomes U+FFFD.
pub fn sanitize(gpa: Allocator, s: []const u8, keep_newlines: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s[i..]);
        defer i += d.len;
        if (d.cp == '\t') {
            try out.append(gpa, ' ');
        } else if (d.cp == '\n') {
            try out.append(gpa, if (keep_newlines) '\n' else ' ');
        } else if (d.cp < 0x20 or (d.cp >= 0x7f and d.cp < 0xa0)) {
            continue;
        } else if (d.cp == 0xfffd) {
            try out.appendSlice(gpa, "\u{fffd}");
        } else {
            try out.appendSlice(gpa, s[i..][0..d.len]);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Wraps sanitized `text` into lines of at most `max` columns. Lines break
/// at spaces when possible. The returned lines point into `text`.
pub fn wrap(gpa: Allocator, text: []const u8, max: usize) Allocator.Error![][]const u8 {
    std.debug.assert(max >= 2);
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);

    var paragraphs = std.mem.splitScalar(u8, text, '\n');
    while (paragraphs.next()) |paragraph| {
        var rest = std.mem.trimEnd(u8, paragraph, " ");
        if (rest.len == 0) {
            try lines.append(gpa, rest);
            continue;
        }
        while (rest.len > 0) {
            const head = fit(rest, max);
            if (head.len == rest.len) {
                try lines.append(gpa, rest);
                break;
            }
            // Break at the last space that keeps the line within `max`.
            // A word longer than the line is cut.
            var cut = head.len;
            if (rest[head.len] != ' ') {
                if (std.mem.lastIndexOfScalar(u8, head, ' ')) |space| {
                    if (space > 0) cut = space;
                }
            }
            try lines.append(gpa, std.mem.trimEnd(u8, rest[0..cut], " "));
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
    }
    return lines.toOwnedSlice(gpa);
}

const testing = std.testing;

test "width" {
    try testing.expectEqual(@as(usize, 5), width("hello"));
    try testing.expectEqual(@as(usize, 4), width("caf\u{e9}"));
    try testing.expectEqual(@as(usize, 4), width("\u{4f60}\u{597d}"));
    try testing.expectEqual(@as(usize, 1), width("e\u{301}"));
    try testing.expectEqual(@as(usize, 1), width("\xff"));
}

test "fit and fitEnd" {
    try testing.expectEqualStrings("hel", fit("hello", 3));
    try testing.expectEqualStrings("hello", fit("hello", 10));
    try testing.expectEqualStrings("\u{4f60}", fit("\u{4f60}\u{597d}", 3));
    try testing.expectEqualStrings("llo", fitEnd("hello", 3));
    try testing.expectEqualStrings("\u{597d}", fitEnd("\u{4f60}\u{597d}", 3));
    try testing.expectEqualStrings("", fitEnd("hello", 0));
}

test "sanitize removes escape sequences' control bytes" {
    const s = try sanitize(testing.allocator, "a\x1b[31mb\tc\nd\x07\u{9b}e\xff", true);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("a[31mb c\nde\u{fffd}", s);
    const one = try sanitize(testing.allocator, "a\nb", false);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("a b", one);
}

test "wrap" {
    const lines = try wrap(testing.allocator, "the quick brown fox\n\njumps over-the-lazy-dog-again ok", 10);
    defer testing.allocator.free(lines);
    const expected = [_][]const u8{ "the quick", "brown fox", "", "jumps", "over-the-l", "azy-dog-ag", "ain ok" };
    try testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |e, l| try testing.expectEqualStrings(e, l);
    for (lines) |l| try testing.expect(width(l) <= 10);
}

test "wrap breaks exactly at a space" {
    const lines = try wrap(testing.allocator, "abcde fghij", 5);
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("abcde", lines[0]);
    try testing.expectEqualStrings("fghij", lines[1]);
}

fn layoutWithFailures(gpa: Allocator) !void {
    const clean = try sanitize(gpa, "some \x1b[1mtext\t that wraps\nacross lines", true);
    defer gpa.free(clean);
    const lines = try wrap(gpa, clean, 6);
    gpa.free(lines);
}

test "no leaks when an allocation fails during layout" {
    try testing.checkAllAllocationFailures(testing.allocator, layoutWithFailures, .{});
}
