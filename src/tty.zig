//! The terminal: `/dev/tty` in raw mode, key reading, and size.
//!
//! sual talks to `/dev/tty` and not to stdin or stdout. Stdin may be a pipe
//! with a command's output, and stdout carries the chosen command.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

pub const Key = union(enum) {
    char: u21,
    enter,
    escape,
    backspace,
    delete,
    tab,
    shift_tab,
    up,
    down,
    left,
    right,
    home,
    end,
    word_left,
    word_right,
    ctrl_c,
    ctrl_d,
    ctrl_k,
    ctrl_u,
    ctrl_w,
    /// Shows more or less of the answer.
    ctrl_o,
    /// Copies to the clipboard.
    ctrl_y,
    page_up,
    page_down,
    /// A key or sequence sual has no use for.
    unknown,
};

pub const Size = struct { rows: usize, cols: usize };

/// Set by the signal handler. The UI loop checks it.
pub var stop_requested: std.atomic.Value(bool) = .init(false);

/// What the panic handler needs to give the terminal back.
var panic_fd: posix.fd_t = -1;
var panic_termios: posix.termios = undefined;

/// Restores the terminal from a panic. Safe to call at any time.
pub fn restoreForPanic() void {
    if (panic_fd >= 0) {
        _ = linux.tcsetattr(panic_fd, .NOW, &panic_termios);
        const show_cursor = "\x1b[?25h\r\n";
        _ = linux.write(panic_fd, show_cursor, show_cursor.len);
    }
}

fn onSignal(_: posix.SIG) callconv(.c) void {
    stop_requested.store(true, .seq_cst);
}

pub const Tty = struct {
    fd: posix.fd_t,
    original: posix.termios,
    raw: bool = false,
    pending: [64]u8 = undefined,
    pending_len: usize = 0,

    pub const OpenError = error{NoTerminal};

    pub fn open() OpenError!Tty {
        const rc = linux.open("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NoTerminal;
        const fd: posix.fd_t = @intCast(rc);
        const original = posix.tcgetattr(fd) catch {
            _ = linux.close(fd);
            return error.NoTerminal;
        };
        return .{ .fd = fd, .original = original };
    }

    /// Switches to raw mode and installs the signal handlers. In raw mode
    /// Ctrl+C arrives as a key, not as a signal.
    pub fn enterRaw(t: *Tty) error{NoTerminal}!void {
        var raw = t.original;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;

        panic_termios = t.original;
        panic_fd = t.fd;
        posix.tcsetattr(t.fd, .FLUSH, raw) catch return error.NoTerminal;
        t.raw = true;

        const action: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.INT, &action, null);
        posix.sigaction(.TERM, &action, null);
        posix.sigaction(.HUP, &action, null);
    }

    pub fn restore(t: *Tty) void {
        if (!t.raw) return;
        posix.tcsetattr(t.fd, .FLUSH, t.original) catch {};
        t.raw = false;
        panic_fd = -1;
    }

    pub fn close(t: *Tty) void {
        t.restore();
        _ = linux.close(t.fd);
    }

    pub fn size(t: *const Tty) Size {
        var ws: posix.winsize = undefined;
        const rc = linux.ioctl(t.fd, linux.T.IOCGWINSZ, @intFromPtr(&ws));
        if (linux.errno(rc) != .SUCCESS or ws.col == 0 or ws.row == 0) return .{ .rows = 24, .cols = 80 };
        return .{ .rows = ws.row, .cols = ws.col };
    }

    pub fn write(t: *const Tty, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = linux.write(t.fd, rest.ptr, rest.len);
            switch (linux.errno(rc)) {
                .SUCCESS => rest = rest[rc..],
                .INTR, .AGAIN => continue,
                else => return,
            }
        }
    }

    /// Waits up to `timeout_ms` for input. Returns false on timeout.
    fn waitInput(t: *const Tty, timeout_ms: i32) bool {
        var fds = [_]linux.pollfd{.{ .fd = t.fd, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&fds, 1, timeout_ms);
        if (linux.errno(rc) != .SUCCESS) return false;
        return rc > 0;
    }

    fn fill(t: *Tty) bool {
        const room = t.pending[t.pending_len..];
        if (room.len == 0) return false;
        const rc = linux.read(t.fd, room.ptr, room.len);
        if (linux.errno(rc) != .SUCCESS) return false;
        if (rc == 0) {
            // The terminal is gone.
            stop_requested.store(true, .seq_cst);
            return false;
        }
        t.pending_len += rc;
        return true;
    }

    fn consume(t: *Tty, n: usize) void {
        std.mem.copyForwards(u8, t.pending[0..], t.pending[n..t.pending_len]);
        t.pending_len -= n;
    }

    /// Waits up to `timeout_ms` for a key. Returns null on timeout.
    pub fn readKey(t: *Tty, timeout_ms: i32) ?Key {
        if (t.pending_len == 0) {
            if (!t.waitInput(timeout_ms)) return null;
            if (!t.fill()) return null;
        }
        while (true) {
            switch (parseKey(t.pending[0..t.pending_len])) {
                .key => |k| {
                    t.consume(k.len);
                    return k.key;
                },
                .incomplete => {
                    // The rest of an escape sequence arrives right away. If
                    // nothing comes, a lone ESC is the Escape key.
                    if (t.waitInput(40) and t.fill()) continue;
                    const lone_escape = t.pending[0] == 0x1b and t.pending_len == 1;
                    // An escape sequence that never finished is dropped
                    // whole, so its bytes do not come back as typed keys.
                    const dropped = if (t.pending[0] == 0x1b) t.pending_len else 1;
                    t.consume(dropped);
                    return if (lone_escape) .escape else .unknown;
                },
            }
        }
    }
};

pub const Parsed = union(enum) {
    key: struct { key: Key, len: usize },
    incomplete,
};

/// Parses one key from the start of `buf`. `buf` must not be empty.
pub fn parseKey(buf: []const u8) Parsed {
    const c = buf[0];
    switch (c) {
        0x1b => return parseEscape(buf),
        '\r', '\n' => return one(.enter, 1),
        '\t' => return one(.tab, 1),
        0x7f, 0x08 => return one(.backspace, 1),
        0x01 => return one(.home, 1),
        0x02 => return one(.left, 1),
        0x03 => return one(.ctrl_c, 1),
        0x04 => return one(.ctrl_d, 1),
        0x05 => return one(.end, 1),
        0x06 => return one(.right, 1),
        0x0b => return one(.ctrl_k, 1),
        0x0e => return one(.down, 1),
        0x0f => return one(.ctrl_o, 1),
        0x10 => return one(.up, 1),
        0x15 => return one(.ctrl_u, 1),
        0x17 => return one(.ctrl_w, 1),
        0x19 => return one(.ctrl_y, 1),
        else => {},
    }
    if (c < 0x20) return one(.unknown, 1);
    if (c < 0x80) return one(.{ .char = c }, 1);
    const len = std.unicode.utf8ByteSequenceLength(c) catch return one(.unknown, 1);
    if (buf.len < len) return .incomplete;
    const cp = std.unicode.utf8Decode(buf[0..len]) catch return one(.unknown, 1);
    return one(.{ .char = cp }, len);
}

fn one(key: Key, len: usize) Parsed {
    return .{ .key = .{ .key = key, .len = len } };
}

fn parseEscape(buf: []const u8) Parsed {
    if (buf.len < 2) return .incomplete;
    switch (buf[1]) {
        '[' => {
            // CSI: parameter bytes, then one final byte.
            var i: usize = 2;
            while (i < buf.len and buf[i] >= 0x20 and buf[i] < 0x40) i += 1;
            if (i >= buf.len) return .incomplete;
            const params = buf[2..i];
            const key: Key = switch (buf[i]) {
                'A' => .up,
                'B' => .down,
                'C' => if (isModified(params)) .word_right else .right,
                'D' => if (isModified(params)) .word_left else .left,
                'H' => .home,
                'F' => .end,
                'Z' => .shift_tab,
                '~' => if (std.mem.eql(u8, params, "3"))
                    .delete
                else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7"))
                    .home
                else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8"))
                    .end
                else if (std.mem.eql(u8, params, "5"))
                    .page_up
                else if (std.mem.eql(u8, params, "6"))
                    .page_down
                else if (std.mem.startsWith(u8, params, "27;"))
                    // xterm modifyOtherKeys: `27;modifiers;code~`.
                    extendedKey(params[3..], true)
                else
                    .unknown,
                // The kitty form: `code;modifiers u`.
                'u' => extendedKey(params, false),
                else => .unknown,
            };
            return one(key, i + 1);
        },
        'O' => {
            if (buf.len < 3) return .incomplete;
            const key: Key = switch (buf[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => .unknown,
            };
            return one(key, 3);
        },
        0x1b => return one(.escape, 1),
        'b' => return one(.word_left, 2),
        'f' => return one(.word_right, 2),
        0x7f => return one(.ctrl_w, 2),
        else => return one(.unknown, 2),
    }
}

/// A key that a terminal or multiplexer sent in an extended form, which
/// names the key code and the modifiers. tmux does this with
/// `extended-keys` on. Only the keys sual uses are mapped.
fn extendedKey(params: []const u8, modifiers_first: bool) Key {
    var parts = std.mem.splitScalar(u8, params, ';');
    const first = parts.next() orelse return .unknown;
    const second = parts.next() orelse "1";
    const code_text = if (modifiers_first) second else first;
    const mod_text = if (modifiers_first) first else second;
    // A kitty key code can carry alternates after `:`. So can the modifiers.
    const code = std.fmt.parseInt(u21, std.mem.sliceTo(code_text, ':'), 10) catch return .unknown;
    const mods = (std.fmt.parseInt(u8, std.mem.sliceTo(mod_text, ':'), 10) catch return .unknown) -| 1;
    const shift = mods & 1 != 0;
    const alt = mods & 2 != 0;
    const ctrl = mods & 4 != 0;
    if (mods & ~@as(u8, 7) != 0) return .unknown;

    if (ctrl and !alt) {
        return switch (code) {
            'a' => .home,
            'b' => .left,
            'c' => .ctrl_c,
            'd' => .ctrl_d,
            'e' => .end,
            'f' => .right,
            'h' => .backspace,
            'i' => .tab,
            'j', 'm' => .enter,
            'k' => .ctrl_k,
            'n' => .down,
            'o' => .ctrl_o,
            'p' => .up,
            'u' => .ctrl_u,
            'w' => .ctrl_w,
            'y' => .ctrl_y,
            else => .unknown,
        };
    }
    if (alt) {
        return switch (code) {
            'b' => .word_left,
            'f' => .word_right,
            0x7f => .ctrl_w,
            else => .unknown,
        };
    }
    return switch (code) {
        0x1b => .escape,
        '\r' => .enter,
        '\t' => if (shift) .shift_tab else .tab,
        0x7f, 0x08 => .backspace,
        else => if (code >= 0x20) .{ .char = code } else .unknown,
    };
}

/// True for parameters such as `1;5` (Ctrl) or `1;3` (Alt).
fn isModified(params: []const u8) bool {
    return std.mem.indexOfScalar(u8, params, ';') != null;
}

const testing = std.testing;

fn expectKey(expected: Key, expected_len: usize, buf: []const u8) !void {
    const parsed = parseKey(buf);
    try testing.expect(parsed == .key);
    try testing.expectEqual(expected_len, parsed.key.len);
    try testing.expectEqual(expected, parsed.key.key);
}

test "plain keys" {
    try expectKey(.{ .char = 'a' }, 1, "abc");
    try expectKey(.enter, 1, "\r");
    try expectKey(.backspace, 1, "\x7f");
    try expectKey(.ctrl_c, 1, "\x03");
    try expectKey(.ctrl_o, 1, "\x0f");
    try expectKey(.ctrl_y, 1, "\x19");
    try expectKey(.{ .char = 0xe9 }, 2, "\xc3\xa9x");
    try expectKey(.unknown, 1, "\xff");
}

test "escape sequences" {
    try expectKey(.up, 3, "\x1b[A");
    try expectKey(.down, 3, "\x1bOB");
    try expectKey(.delete, 4, "\x1b[3~");
    try expectKey(.shift_tab, 3, "\x1b[Z");
    try expectKey(.word_right, 6, "\x1b[1;5C");
    try expectKey(.unknown, 6, "\x1b[200~");
    try expectKey(.escape, 1, "\x1b\x1b");
    try expectKey(.word_left, 2, "\x1bb");
    try expectKey(.page_up, 4, "\x1b[5~");
    try expectKey(.page_down, 4, "\x1b[6~");
}

test "extended keys" {
    try expectKey(.ctrl_c, 7, "\x1b[99;5u");
    try expectKey(.ctrl_d, 8, "\x1b[100;5u");
    try expectKey(.ctrl_o, 8, "\x1b[111;5u");
    try expectKey(.ctrl_y, 8, "\x1b[121;5u");
    try expectKey(.ctrl_c, 10, "\x1b[27;5;99~");
    try expectKey(.escape, 5, "\x1b[27u");
    try expectKey(.enter, 5, "\x1b[13u");
    try expectKey(.shift_tab, 6, "\x1b[9;2u");
    try expectKey(.word_left, 7, "\x1b[98;3u");
    try expectKey(.{ .char = 'a' }, 5, "\x1b[97u");
    try expectKey(.unknown, 8, "\x1b[103;5u");
    try expectKey(.unknown, 3, "\x1b[u");
}

test "incomplete input" {
    try testing.expect(parseKey("\x1b") == .incomplete);
    try testing.expect(parseKey("\x1b[") == .incomplete);
    try testing.expect(parseKey("\x1b[1;") == .incomplete);
    try testing.expect(parseKey("\xc3") == .incomplete);
}

test "every control key" {
    const cases = [_]struct { Key, []const u8 }{
        .{ .tab, "\t" },         .{ .home, "\x01" },    .{ .left, "\x02" },
        .{ .ctrl_d, "\x04" },    .{ .end, "\x05" },     .{ .right, "\x06" },
        .{ .backspace, "\x08" }, .{ .ctrl_k, "\x0b" },  .{ .enter, "\n" },
        .{ .down, "\x0e" },      .{ .up, "\x10" },      .{ .ctrl_u, "\x15" },
        .{ .ctrl_w, "\x17" },    .{ .unknown, "\x1f" },
    };
    for (cases) |c| try expectKey(c[0], 1, c[1]);
    // Alt with a letter, and Alt+Backspace.
    try expectKey(.word_right, 2, "\x1bf");
    try expectKey(.ctrl_w, 2, "\x1b\x7f");
    try expectKey(.unknown, 2, "\x1bz");
    // The SS3 forms of the arrows, Home and End.
    try expectKey(.up, 3, "\x1bOA");
    try expectKey(.left, 3, "\x1bOD");
    try expectKey(.home, 3, "\x1bOH");
    try expectKey(.end, 3, "\x1bOF");
    try expectKey(.home, 4, "\x1b[1~");
    try expectKey(.end, 4, "\x1b[8~");
}

test "an aborted escape sequence is not typed as characters" {
    var t: Tty = .{ .fd = -1, .original = undefined };
    t.pending_len = 2;
    @memcpy(t.pending[0..2], "\x1b[");
    const first = t.readKey(0);
    try testing.expect(first != null);
    try testing.expect(first.? == .unknown);
    try testing.expectEqual(@as(usize, 0), t.pending_len);
}
