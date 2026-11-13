//! The UI: a few lines below the prompt, erased when the interaction ends.
//!
//! The region starts on the line the cursor is on when sual starts. Every
//! redraw moves back to the top of the region, clears to the end of the
//! screen, and draws again. Only relative cursor movement is used, so the
//! region keeps working when it reaches the bottom of the screen and the
//! terminal scrolls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const tty_mod = @import("tty.zig");
const Tty = tty_mod.Tty;
const Key = tty_mod.Key;
const Session = @import("session.zig").Session;

pub const Outcome = union(enum) {
    quit,
    /// The command the user picked.
    picked: []const u8,
};

pub const Options = struct {
    /// How many lines of the answer are shown.
    answer_lines: usize,
};

const max_proposal_rows = 6;

const dim = "\x1b[2m";
const bold = "\x1b[1m";
const red = "\x1b[31m";
const reset = "\x1b[0m";
const hide_cursor = "\x1b[?25l";
const show_cursor = "\x1b[?25h";

/// A one-line editor for the question.
pub const Editor = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Byte offset. Always on a code point boundary.
    cursor: usize = 0,

    pub fn set(e: *Editor, gpa: Allocator, s: []const u8) Allocator.Error!void {
        e.buf.clearRetainingCapacity();
        try e.buf.appendSlice(gpa, s);
        e.cursor = e.buf.items.len;
    }

    pub fn clear(e: *Editor) void {
        e.buf.clearRetainingCapacity();
        e.cursor = 0;
    }

    pub fn isBlank(e: *const Editor) bool {
        return std.mem.trim(u8, e.buf.items, " ").len == 0;
    }

    fn prev(e: *const Editor, from: usize) usize {
        if (from == 0) return 0;
        var i = from - 1;
        while (i > 0 and (e.buf.items[i] & 0xc0) == 0x80) i -= 1;
        return i;
    }

    fn next(e: *const Editor, from: usize) usize {
        if (from >= e.buf.items.len) return e.buf.items.len;
        return from + text.decode(e.buf.items[from..]).len;
    }

    fn wordStart(e: *const Editor) usize {
        var i = e.cursor;
        while (i > 0 and e.buf.items[i - 1] == ' ') i -= 1;
        while (i > 0 and e.buf.items[i - 1] != ' ') i -= 1;
        return i;
    }

    fn wordEnd(e: *const Editor) usize {
        var i = e.cursor;
        const s = e.buf.items;
        while (i < s.len and s[i] == ' ') i += 1;
        while (i < s.len and s[i] != ' ') i += 1;
        return i;
    }

    fn removeRange(e: *Editor, start: usize, end: usize) void {
        e.buf.replaceRangeAssumeCapacity(start, end - start, "");
        e.cursor = start;
    }

    /// Applies an editing key. Returns false when the key is not one.
    pub fn handle(e: *Editor, gpa: Allocator, key: Key) Allocator.Error!bool {
        switch (key) {
            .char => |cp| {
                var enc: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &enc) catch return true;
                try e.buf.insertSlice(gpa, e.cursor, enc[0..n]);
                e.cursor += n;
            },
            .backspace => if (e.cursor > 0) e.removeRange(e.prev(e.cursor), e.cursor),
            .delete, .ctrl_d => if (e.cursor < e.buf.items.len) e.removeRange(e.cursor, e.next(e.cursor)),
            .left => e.cursor = e.prev(e.cursor),
            .right => e.cursor = e.next(e.cursor),
            .home => e.cursor = 0,
            .end => e.cursor = e.buf.items.len,
            .word_left => e.cursor = e.wordStart(),
            .word_right => e.cursor = e.wordEnd(),
            .ctrl_u => e.removeRange(0, e.cursor),
            .ctrl_k => e.removeRange(e.cursor, e.buf.items.len),
            .ctrl_w => e.removeRange(e.wordStart(), e.cursor),
            else => return false,
        }
        return true;
    }
};

/// One drawn frame: the bytes to write, and where things ended up.
pub const Frame = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// The display width of each row.
    widths: std.ArrayList(usize) = .empty,
    cursor_row: usize = 0,
    cursor_col: usize = 0,
    cursor_visible: bool = true,

    fn row(f: *Frame, style: []const u8, parts: []const []const u8) Allocator.Error!void {
        if (f.widths.items.len > 0) try f.bytes.appendSlice(f.gpa, "\r\n");
        var w: usize = 0;
        try f.bytes.appendSlice(f.gpa, style);
        for (parts) |part| {
            try f.bytes.appendSlice(f.gpa, part);
            w += text.width(part);
        }
        if (style.len > 0) try f.bytes.appendSlice(f.gpa, reset);
        try f.widths.append(f.gpa, w);
    }

    fn rows(f: *const Frame) usize {
        return f.widths.items.len;
    }
};

const State = enum {
    /// Waiting for the user to type a question.
    asking,
    /// A request is running.
    waiting,
    /// An answer, or an error, is on screen.
    answered,
};

/// What the UI shows. It is separate from the terminal so that frames can
/// be built in tests.
pub const View = struct {
    state: State = .asking,
    editor: Editor = .{},
    question: []const u8 = "",
    answer: std.ArrayList(u8) = .empty,
    proposals: std.ArrayList([]const u8) = .empty,
    selected: usize = 0,
    failure: ?[]const u8 = null,
    tick: usize = 0,
    answer_lines: usize = 6,

    /// Builds the frame for a terminal of `cols` by `term_rows`.
    pub fn frame(v: *const View, gpa: Allocator, cols: usize, term_rows: usize) Allocator.Error!Frame {
        var f: Frame = .{ .gpa = gpa };
        // The last column stays free, so no terminal wraps a row by itself.
        const w = @max(cols, 12) - 1;
        const budget = @max(term_rows, 4) - 1;

        const first_question = v.state == .asking and v.question.len == 0 and v.failure == null;
        const has_input = v.state != .waiting;

        // The body: the error, or the last lines of the answer.
        var body: []const []const u8 = &.{};
        var body_style: []const u8 = "";
        if (v.failure) |failure| {
            const clean = try text.sanitize(gpa, failure, true);
            const message = try std.fmt.allocPrint(gpa, "error: {s}", .{clean});
            body = try text.wrap(gpa, message, w);
            body_style = red;
        } else if (v.answer.items.len > 0) {
            const clean = try text.sanitize(gpa, std.mem.trim(u8, v.answer.items, " \t\r\n"), true);
            body = try text.wrap(gpa, clean, w);
        } else if (v.state == .waiting and v.proposals.items.len == 0) {
            const dots = [_][]const u8{ "thinking", "thinking.", "thinking..", "thinking..." };
            body = try gpa.dupe([]const u8, &.{dots[(v.tick / 6) % dots.len]});
            body_style = dim;
        } else if (v.state == .answered and v.proposals.items.len == 0) {
            body = try gpa.dupe([]const u8, &.{"(no answer)"});
            body_style = dim;
        }

        // Fit the rows into the screen. The answer shrinks first.
        const fixed: usize = @as(usize, if (first_question) 0 else 1) + @intFromBool(has_input) + 1;
        const room = budget -| fixed;
        var proposal_rows = @min(v.proposals.items.len, max_proposal_rows);
        var body_rows = @min(body.len, v.answer_lines);
        if (proposal_rows + body_rows > room) {
            body_rows = @min(body_rows, @max(room -| proposal_rows, @min(room, 1)));
            proposal_rows = @min(proposal_rows, room -| body_rows);
        }

        if (!first_question) {
            const question = try text.sanitize(gpa, v.question, false);
            try f.row(dim, &.{ "? ", text.fit(question, w - 2) });
        }

        // An error shows its start. An answer shows its end.
        const body_start = if (v.failure != null) 0 else body.len - body_rows;
        for (body[body_start..][0..body_rows]) |line| {
            try f.row(body_style, &.{line});
        }

        const first_proposal = if (v.selected >= proposal_rows) v.selected + 1 - proposal_rows else 0;
        for (first_proposal..first_proposal + proposal_rows) |i| {
            const command = v.proposals.items[i];
            const fits = text.width(command) <= w - 2;
            const shown = if (fits) command else text.fit(command, w - 5);
            const tail: []const u8 = if (fits) "" else "...";
            if (i == v.selected and has_input) {
                try f.row(bold, &.{ "> ", shown, tail });
            } else {
                try f.row("", &.{ "  ", shown, tail });
            }
        }

        if (has_input) {
            const avail = w - 2;
            const before = v.editor.buf.items[0..v.editor.cursor];
            const after = v.editor.buf.items[v.editor.cursor..];
            // Scroll sideways when the text before the cursor is too long.
            const shown_before = if (text.width(before) < avail) before else text.fitEnd(before, avail - 1);
            const shown_after = text.fit(after, avail - text.width(shown_before));
            try f.row("", &.{ "? ", shown_before, shown_after });
            f.cursor_row = f.rows() - 1;
            f.cursor_col = 2 + text.width(shown_before);
        }

        var hint: std.ArrayList(u8) = .empty;
        if (v.proposals.items.len > proposal_rows and proposal_rows > 0) {
            try hint.print(gpa, "[{d}/{d}] ", .{ v.selected + 1, v.proposals.items.len });
        }
        try hint.appendSlice(gpa, switch (v.state) {
            .waiting => "esc: stop",
            .asking => "enter: ask   esc: quit",
            .answered => if (!v.editor.isBlank())
                "enter: ask   esc: quit"
            else if (v.proposals.items.len > 1)
                "enter: use command   up/down: select   type: follow up   esc: quit"
            else if (v.proposals.items.len == 1)
                "enter: use command   type: follow up   esc: quit"
            else
                "type: follow up   esc: quit",
        });
        try f.row(dim, &.{text.fit(hint.items, w)});

        if (!has_input) {
            f.cursor_row = f.rows() - 1;
            f.cursor_col = 0;
            f.cursor_visible = false;
        }
        return f;
    }
};

pub const Ui = struct {
    /// Lives as long as the process.
    arena: Allocator,
    /// Reset for every frame.
    frame_arena: std.heap.ArenaAllocator,
    tty: *Tty,
    session: *Session,
    view: View,

    // What is on screen now.
    drawn_widths: std.ArrayList(usize) = .empty,
    cursor_row: usize = 0,
    cursor_col: usize = 0,
    drawn_cols: usize = 0,
    drawn_rows: usize = 0,
    needs_draw: bool = true,

    pub fn init(arena: Allocator, gpa: Allocator, tty: *Tty, session: *Session, options: Options) Ui {
        return .{
            .arena = arena,
            .frame_arena = .init(gpa),
            .tty = tty,
            .session = session,
            .view = .{ .answer_lines = options.answer_lines },
        };
    }

    pub fn deinit(ui: *Ui) void {
        ui.frame_arena.deinit();
    }

    /// Runs the interaction until the user picks a command or quits. The
    /// region is erased before this returns.
    pub fn run(ui: *Ui, initial_question: ?[]const u8) Allocator.Error!Outcome {
        errdefer ui.finish();
        if (initial_question) |q| try ui.submit(q);

        while (true) {
            if (tty_mod.stop_requested.load(.seq_cst)) {
                ui.finish();
                return .quit;
            }
            if (ui.view.state == .waiting) try ui.pollSession();

            const size = ui.tty.size();
            if (size.cols != ui.drawn_cols or size.rows != ui.drawn_rows) ui.needs_draw = true;
            if (ui.needs_draw) try ui.draw(size);

            const key = ui.tty.readKey(if (ui.view.state == .waiting) 50 else 250) orelse {
                if (ui.view.state == .waiting) {
                    ui.view.tick += 1;
                    // Keep the "thinking" line moving.
                    if (ui.view.answer.items.len == 0 and ui.view.tick % 6 == 0) ui.needs_draw = true;
                }
                continue;
            };
            if (try ui.handleKey(key)) |outcome| {
                ui.finish();
                return outcome;
            }
        }
    }

    fn submit(ui: *Ui, question: []const u8) Allocator.Error!void {
        const v = &ui.view;
        v.question = try ui.arena.dupe(u8, question);
        v.editor.clear();
        v.answer.clearRetainingCapacity();
        v.proposals.clearRetainingCapacity();
        v.selected = 0;
        v.failure = null;
        v.tick = 0;
        ui.needs_draw = true;
        try ui.session.ask(v.question);
        v.state = .waiting;
    }

    fn pollSession(ui: *Ui) Allocator.Error!void {
        const v = &ui.view;
        const progress = try ui.session.poll(ui.arena, &v.answer, &v.proposals) orelse return;
        ui.needs_draw = true;
        if (!progress.finished) return;

        try ui.session.endTurn();
        v.state = .answered;
        v.selected = 0;
        if (progress.failure) |failure| {
            // The turn was dropped. Offer the question again for a retry.
            v.failure = failure;
            v.answer.clearRetainingCapacity();
            v.proposals.clearRetainingCapacity();
            try v.editor.set(ui.arena, v.question);
        }
    }

    fn handleKey(ui: *Ui, key: Key) Allocator.Error!?Outcome {
        const v = &ui.view;
        ui.needs_draw = true;

        if (v.state == .waiting) {
            switch (key) {
                .escape, .ctrl_c => {
                    // Stop the request and hand the question back.
                    ui.session.cancel();
                    v.answer.clearRetainingCapacity();
                    v.proposals.clearRetainingCapacity();
                    try v.editor.set(ui.arena, v.question);
                    v.question = "";
                    v.state = .asking;
                },
                else => ui.needs_draw = false,
            }
            return null;
        }

        const count = v.proposals.items.len;
        switch (key) {
            .escape, .ctrl_c => return .quit,
            .ctrl_d => {
                if (v.editor.buf.items.len == 0) return .quit;
                _ = try v.editor.handle(ui.arena, key);
            },
            .enter => {
                const question = std.mem.trim(u8, v.editor.buf.items, " ");
                if (question.len > 0) {
                    try ui.submit(question);
                } else if (v.state == .answered and count > 0) {
                    return .{ .picked = v.proposals.items[v.selected] };
                }
            },
            .up, .shift_tab => if (count > 0) {
                v.selected = if (v.selected == 0) count - 1 else v.selected - 1;
            },
            .down, .tab => if (count > 0) {
                v.selected = (v.selected + 1) % count;
            },
            else => _ = try v.editor.handle(ui.arena, key),
        }
        return null;
    }

    /// How many screen rows the cursor is below the top of the region.
    fn rowsAboveCursor(ui: *const Ui, cols: usize) usize {
        if (cols >= ui.drawn_cols or cols == 0) return ui.cursor_row;
        // The terminal got narrower. Most terminals rewrap the rows, so
        // count how many screen rows each drawn row takes now.
        var n: usize = 0;
        for (ui.drawn_widths.items[0..ui.cursor_row]) |w| {
            n += @max(1, (w + cols - 1) / cols);
        }
        return n + ui.cursor_col / cols;
    }

    fn moveToTop(ui: *const Ui, out: *std.ArrayList(u8), gpa: Allocator, cols: usize) Allocator.Error!void {
        const up = ui.rowsAboveCursor(cols);
        if (up > 0) try out.print(gpa, "\x1b[{d}A", .{up});
        try out.appendSlice(gpa, "\r\x1b[J");
    }

    fn draw(ui: *Ui, size: tty_mod.Size) Allocator.Error!void {
        _ = ui.frame_arena.reset(.retain_capacity);
        const gpa = ui.frame_arena.allocator();
        const f = try ui.view.frame(gpa, size.cols, size.rows);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(gpa, hide_cursor);
        try ui.moveToTop(&out, gpa, size.cols);
        try out.appendSlice(gpa, f.bytes.items);
        const below = f.rows() - 1 - f.cursor_row;
        if (below > 0) try out.print(gpa, "\x1b[{d}A", .{below});
        try out.append(gpa, '\r');
        if (f.cursor_col > 0) try out.print(gpa, "\x1b[{d}C", .{f.cursor_col});
        if (f.cursor_visible) try out.appendSlice(gpa, show_cursor);
        ui.tty.write(out.items);

        ui.drawn_widths.clearRetainingCapacity();
        try ui.drawn_widths.appendSlice(ui.arena, f.widths.items);
        ui.cursor_row = f.cursor_row;
        ui.cursor_col = f.cursor_col;
        ui.drawn_cols = size.cols;
        ui.drawn_rows = size.rows;
        ui.needs_draw = false;
    }

    /// Stops any running request and erases the region. The cursor goes
    /// back to where it was when sual started.
    pub fn finish(ui: *Ui) void {
        ui.session.cancel();
        var buf: [64]u8 = undefined;
        var out: std.ArrayList(u8) = .initBuffer(&buf);
        const up = ui.rowsAboveCursor(ui.tty.size().cols);
        if (up > 0) out.printAssumeCapacity("\x1b[{d}A", .{up});
        out.appendSliceAssumeCapacity("\r\x1b[J" ++ show_cursor);
        ui.tty.write(out.items);
        ui.drawn_widths.clearRetainingCapacity();
        ui.cursor_row = 0;
        ui.cursor_col = 0;
    }
};

const testing = std.testing;

test "editor" {
    const gpa = testing.allocator;
    var e: Editor = .{};
    defer e.buf.deinit(gpa);
    for ("hello world") |c| _ = try e.handle(gpa, .{ .char = c });
    try testing.expectEqualStrings("hello world", e.buf.items);
    _ = try e.handle(gpa, .ctrl_w);
    try testing.expectEqualStrings("hello ", e.buf.items);
    _ = try e.handle(gpa, .home);
    _ = try e.handle(gpa, .{ .char = 0xe9 });
    try testing.expectEqualStrings("\u{e9}hello ", e.buf.items);
    _ = try e.handle(gpa, .backspace);
    try testing.expectEqualStrings("hello ", e.buf.items);
    _ = try e.handle(gpa, .right);
    _ = try e.handle(gpa, .delete);
    try testing.expectEqualStrings("hllo ", e.buf.items);
    _ = try e.handle(gpa, .ctrl_k);
    try testing.expectEqualStrings("h", e.buf.items);
    _ = try e.handle(gpa, .end);
    _ = try e.handle(gpa, .ctrl_u);
    try testing.expectEqualStrings("", e.buf.items);
    try testing.expect(e.isBlank());
    try testing.expect(!try e.handle(gpa, .enter));
}

/// Removes the styling so that tests can compare plain rows.
fn plainRows(gpa: Allocator, f: *const Frame) ![][]const u8 {
    var plain: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const b = f.bytes.items;
    while (i < b.len) {
        if (b[i] == 0x1b) {
            while (b[i] != 'm') i += 1;
            i += 1;
        } else {
            try plain.append(gpa, b[i]);
            i += 1;
        }
    }
    var rows: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, plain.items, "\r\n");
    while (it.next()) |r| try rows.append(gpa, r);
    return rows.items;
}

test "frame for the first question" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{};
    try v.editor.set(gpa, "how do I");
    const f = try v.frame(gpa, 80, 24);
    const rows = try plainRows(gpa, &f);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("? how do I", rows[0]);
    try testing.expectEqualStrings("enter: ask   esc: quit", rows[1]);
    try testing.expectEqual(@as(usize, 0), f.cursor_row);
    try testing.expectEqual(@as(usize, 10), f.cursor_col);
}

test "frame with an answer and proposals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "largest files?", .answer_lines = 2, .selected = 1 };
    try v.answer.appendSlice(gpa, "line one\nline two\nline three\x1b[2J\n");
    try v.proposals.append(gpa, "du -ah . | sort -rh | head");
    try v.proposals.append(gpa, "ls -lS");
    const f = try v.frame(gpa, 80, 24);
    const rows = try plainRows(gpa, &f);
    const expected = [_][]const u8{
        "? largest files?",
        "line two",
        "line three[2J",
        "  du -ah . | sort -rh | head",
        "> ls -lS",
        "? ",
        "enter: use command   up/down: select   type: follow up   esc: quit",
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try testing.expectEqualStrings(e, r);
    try testing.expectEqual(@as(usize, 5), f.cursor_row);
    try testing.expectEqual(@as(usize, 2), f.cursor_col);
    // The model's escape sequence did not reach the terminal as one.
    try testing.expect(std.mem.indexOf(u8, f.bytes.items, "\x1b[2J") == null);
}

test "rows never exceed the terminal" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "a very long question that will not fit in the width", .selected = 8 };
    for (0..6) |_| try v.answer.appendSlice(gpa, "one two three four five six seven eight nine ten eleven twelve ");
    for (0..9) |_| try v.proposals.append(gpa, "find . -type f -printf '%s %p\\n' | sort -rn | head -n 20");
    try v.editor.set(gpa, "a follow-up that is much longer than the terminal is wide");

    const sizes = [_][2]usize{ .{ 30, 24 }, .{ 12, 8 }, .{ 200, 5 }, .{ 5, 2 } };
    for (sizes) |size| {
        const f = try v.frame(gpa, size[0], size[1]);
        try testing.expect(f.rows() <= @max(size[1], 4) - 1);
        for (f.widths.items) |w| try testing.expect(w < @max(size[0], 12));
        try testing.expect(f.cursor_col < @max(size[0], 12));
        try testing.expect(f.cursor_row < f.rows());
    }

    const f = try v.frame(gpa, 30, 24);
    const rows = try plainRows(gpa, &f);
    // The selected proposal is visible, and long commands are cut.
    var selected_rows: usize = 0;
    for (rows) |r| {
        if (std.mem.startsWith(u8, r, "> ")) {
            selected_rows += 1;
            try testing.expect(std.mem.endsWith(u8, r, "..."));
        }
    }
    try testing.expectEqual(@as(usize, 1), selected_rows);
    try testing.expect(std.mem.startsWith(u8, rows[rows.len - 1], "[9/9] "));
}

test "frame while waiting and after an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .waiting, .question = "q" };
    var f = try v.frame(gpa, 80, 24);
    var rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("? q", rows[0]);
    try testing.expectEqualStrings("thinking", rows[1]);
    try testing.expectEqualStrings("esc: stop", rows[2]);
    try testing.expect(!f.cursor_visible);

    v.state = .answered;
    v.failure = "the API key was rejected (401): Invalid API Key";
    try v.editor.set(gpa, "q");
    f = try v.frame(gpa, 80, 24);
    rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("error: the API key was rejected (401): Invalid API Key", rows[1]);
    try testing.expectEqualStrings("? q", rows[2]);
}
