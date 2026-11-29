//! The UI: a small box below the prompt, erased when the interaction ends.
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
    look: Look = .{},
    /// Short notes shown at the top of the box. Plain text.
    notices: []const []const u8 = &.{},
};

const max_proposal_rows = 6;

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

/// How the region is drawn.
pub const Look = struct {
    /// Use colors.
    color: bool = true,
    /// Draw the box with box-drawing characters. When false, the box is
    /// plain ASCII, for terminals that are not UTF-8.
    unicode: bool = true,
};

const Glyphs = struct {
    top_left: []const u8,
    top_right: []const u8,
    bottom_left: []const u8,
    bottom_right: []const u8,
    tee_left: []const u8,
    tee_right: []const u8,
    horizontal: []const u8,
    vertical: []const u8,
    /// Marks the selected command.
    marker: []const u8,
    spinner: []const []const u8,

    const unicode: Glyphs = .{
        .top_left = "╭",
        .top_right = "╮",
        .bottom_left = "╰",
        .bottom_right = "╯",
        .tee_left = "├",
        .tee_right = "┤",
        .horizontal = "─",
        .vertical = "│",
        .marker = "❯",
        .spinner = &.{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
    };

    const ascii: Glyphs = .{
        .top_left = "+",
        .top_right = "+",
        .bottom_left = "+",
        .bottom_right = "+",
        .tee_left = "+",
        .tee_right = "+",
        .horizontal = "-",
        .vertical = "|",
        .marker = ">",
        .spinner = &.{ "|", "/", "-", "\\" },
    };
};

/// The style of each part of the region. Only the 16 basic colors are
/// used, so the region follows the theme of the terminal.
const Palette = struct {
    border: []const u8 = "",
    brand: []const u8 = "",
    question: []const u8 = "",
    prompt: []const u8 = "",
    command: []const u8 = "",
    selected: []const u8 = "",
    spinner: []const u8 = "",
    failure: []const u8 = "",
    hint: []const u8 = "",
    notice: []const u8 = "",

    const plain: Palette = .{};

    const colors: Palette = .{
        .border = "\x1b[36m",
        .brand = "\x1b[1;96m",
        .question = "\x1b[1m",
        .prompt = "\x1b[1;95m",
        .command = "\x1b[32m",
        .selected = "\x1b[1;92m",
        .spinner = "\x1b[93m",
        .failure = "\x1b[91m",
        .hint = "\x1b[2m",
        .notice = "\x1b[33m",
    };
};

/// A piece of a row, in one style.
const Span = struct {
    style: []const u8 = "",
    text: []const u8,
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
    /// How many answer lines are shown, and how far they are scrolled up
    /// from the end. The UI uses them for paging.
    body_rows: usize = 0,
    scroll: usize = 0,

    fn row(f: *Frame, spans: []const Span) Allocator.Error!void {
        if (f.widths.items.len > 0) try f.bytes.appendSlice(f.gpa, "\r\n");
        var w: usize = 0;
        for (spans) |span| {
            if (span.text.len == 0) continue;
            if (span.style.len > 0) try f.bytes.appendSlice(f.gpa, span.style);
            try f.bytes.appendSlice(f.gpa, span.text);
            if (span.style.len > 0) try f.bytes.appendSlice(f.gpa, reset);
            w += text.width(span.text);
        }
        try f.widths.append(f.gpa, w);
    }

    fn rows(f: *const Frame) usize {
        return f.widths.items.len;
    }
};

/// How many screen rows the cursor is below the top of the region, now that
/// the terminal is `cols` wide. `widths` are the drawn rows, for a terminal
/// that was `drawn_cols` wide.
fn rowsAbove(widths: []const usize, cursor_row: usize, cursor_col: usize, drawn_cols: usize, cols: usize) usize {
    if (cols >= drawn_cols or cols == 0) return cursor_row;
    // The terminal got narrower. Most terminals rewrap the rows, so count
    // how many screen rows each drawn row takes now.
    var n: usize = 0;
    for (widths[0..cursor_row]) |w| {
        n += @max(1, (w + cols - 1) / cols);
    }
    return n + cursor_col / cols;
}

/// The notices to show: `fixed`, then how many secrets were redacted.
pub fn noticeList(gpa: Allocator, fixed: []const []const u8, redacted: usize) Allocator.Error![]const []const u8 {
    if (redacted == 0) return fixed;
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(gpa, fixed);
    try list.append(gpa, try redactedNotice(gpa, redacted));
    return list.items;
}

pub fn redactedNotice(gpa: Allocator, redacted: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(gpa, "{d} secret{s} replaced with [REDACTED] before sending", .{
        redacted,
        if (redacted == 1) " was" else "s were",
    });
}

/// `glyph`, `n` times.
fn repeat(gpa: Allocator, glyph: []const u8, n: usize) Allocator.Error![]const u8 {
    const out = try gpa.alloc(u8, glyph.len * n);
    for (0..n) |i| @memcpy(out[i * glyph.len ..][0..glyph.len], glyph);
    return out;
}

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
    look: Look = .{},
    /// Short notes shown under the top border, such as "2 secrets were
    /// redacted". They must be plain text.
    notices: []const []const u8 = &.{},
    /// Show as much of the answer as the screen allows.
    expanded: bool = false,
    /// How many answer lines are scrolled up from the end.
    scroll: usize = 0,
    /// A message in the bottom border in place of the key hints, such as
    /// "copied". It lasts until the next key.
    status: ?[]const u8 = null,

    /// Builds the frame for a terminal of `cols` by `term_rows`.
    ///
    /// The frame is a box. The top border holds the question, and the
    /// bottom border holds the key hints:
    ///
    ///     ╭─ sual ─ ? largest files? ──────────╮
    ///     │ Sort by size.                      │
    ///     │ ❯ ls -lS                           │
    ///     ├────────────────────────────────────┤
    ///     │ ?                                  │
    ///     ╰─ enter: use command   esc: quit ───╯
    pub fn frame(v: *const View, gpa: Allocator, cols: usize, term_rows: usize) Allocator.Error!Frame {
        var f: Frame = .{ .gpa = gpa };
        const g: Glyphs = if (v.look.unicode) .unicode else .ascii;
        const p: Palette = if (v.look.color) .colors else .plain;
        // The last column stays free, so no terminal wraps a row by itself.
        const w = @max(cols, 12) - 1;
        // A border and a space on each side.
        const inner = w - 4;
        const budget = @max(term_rows, 4) - 1;
        const has_input = v.state != .waiting;

        // The body: the error, or the last lines of the answer.
        var body: []const []const u8 = &.{};
        var body_style: []const u8 = "";
        var spinning = false;
        if (v.failure) |failure| {
            const clean = try text.sanitize(gpa, failure, true);
            const message = try std.fmt.allocPrint(gpa, "error: {s}", .{clean});
            body = try text.wrap(gpa, message, inner);
            body_style = p.failure;
        } else if (v.answer.items.len > 0) {
            const clean = try text.sanitize(gpa, std.mem.trim(u8, v.answer.items, " \t\r\n"), true);
            body = try text.wrap(gpa, clean, inner);
        } else if (v.state == .waiting and v.proposals.items.len == 0) {
            // One column for the spinner and one for the space after it.
            body = try gpa.dupe([]const u8, &.{text.fit("thinking", inner - 2)});
            body_style = p.hint;
            spinning = true;
        } else if (v.state == .answered and v.proposals.items.len == 0) {
            body = try gpa.dupe([]const u8, &.{text.fit("(no answer)", inner)});
            body_style = p.hint;
        }

        // Fit the rows into the screen. The answer shrinks first.
        const fixed: usize = 2 + @as(usize, @intFromBool(has_input));
        const room = budget -| fixed;
        var proposal_rows = @min(v.proposals.items.len, max_proposal_rows);
        var body_rows = @min(body.len, if (v.expanded) body.len else v.answer_lines);
        if (proposal_rows + body_rows > room) {
            body_rows = @min(body_rows, @max(room -| proposal_rows, @min(room, 1)));
            proposal_rows = @min(proposal_rows, room -| body_rows);
        }
        // Notices only take rows that are left over.
        var notice_lines: std.ArrayList([]const u8) = .empty;
        for (v.notices) |notice| try notice_lines.appendSlice(gpa, try text.wrap(gpa, notice, inner));
        const notice_rows = @min(notice_lines.items.len, room -| (body_rows + proposal_rows));
        // A line above the input, when there is something to set apart and
        // a row to spare.
        const content_rows = body_rows + proposal_rows + notice_rows;
        const divider = has_input and content_rows > 0 and content_rows < room;

        const spaces = try repeat(gpa, " ", inner);
        const left: Span = .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, "{s} ", .{g.vertical}) };
        const right: Span = .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, " {s}", .{g.vertical}) };

        // The top border, with the name and the question in it.
        {
            const title_room = w - 6;
            var used: usize = 0;
            var spans: std.ArrayList(Span) = .empty;
            try spans.append(gpa, .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, "{s}{s} ", .{ g.top_left, g.horizontal }) });
            if (v.question.len == 0 or title_room >= 24) {
                try spans.append(gpa, .{ .style = p.brand, .text = "sual" });
                used += 4;
            }
            if (v.question.len > 0) {
                if (used > 0) {
                    try spans.append(gpa, .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, " {s} ", .{g.horizontal}) });
                    used += 3;
                }
                const question = text.fit(try text.sanitize(gpa, v.question, false), title_room - used - 2);
                try spans.append(gpa, .{ .style = p.prompt, .text = "? " });
                try spans.append(gpa, .{ .style = p.question, .text = question });
                used += 2 + text.width(question);
            }
            try spans.append(gpa, .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, " {s}{s}", .{
                try repeat(gpa, g.horizontal, w - 5 - used),
                g.top_right,
            }) });
            try f.row(spans.items);
        }

        for (notice_lines.items[0..notice_rows]) |line| {
            try f.row(&.{
                left,
                .{ .style = p.notice, .text = line },
                .{ .text = spaces[0 .. inner - text.width(line)] },
                right,
            });
        }

        // An error shows its start. An answer shows its end, or a part
        // further up when it is scrolled.
        const max_scroll = body.len - body_rows;
        const scroll = if (v.failure != null) 0 else @min(v.scroll, max_scroll);
        const body_start = if (v.failure != null) 0 else max_scroll - scroll;
        f.body_rows = body_rows;
        f.scroll = scroll;
        // Whether Ctrl+O would change what is shown.
        const can_expand = body.len > body_rows or (v.expanded and body.len > v.answer_lines);
        const expand_hint = if (v.expanded) "ctrl+o: less" else "ctrl+o: more";
        for (body[body_start..][0..body_rows]) |line| {
            if (spinning) {
                const spin = g.spinner[(v.tick / 2) % g.spinner.len];
                const used = text.width(spin) + 1 + text.width(line);
                try f.row(&.{
                    left,
                    .{ .style = p.spinner, .text = spin },
                    .{ .text = " " },
                    .{ .style = body_style, .text = line },
                    .{ .text = spaces[0 .. inner - used] },
                    right,
                });
            } else {
                try f.row(&.{
                    left,
                    .{ .style = body_style, .text = line },
                    .{ .text = spaces[0 .. inner - text.width(line)] },
                    right,
                });
            }
        }

        const first_proposal = if (v.selected >= proposal_rows) v.selected + 1 - proposal_rows else 0;
        for (first_proposal..first_proposal + proposal_rows) |i| {
            // Proposals are cleaned when they are parsed. Clean them again
            // here, as the answer is: what reaches the terminal is the
            // frame's to guard.
            const command = try text.sanitize(gpa, v.proposals.items[i], false);
            const fits = text.width(command) <= inner - 2;
            const shown = if (fits) command else text.fit(command, inner - 5);
            const tail: []const u8 = if (fits) "" else "...";
            const is_selected = i == v.selected and has_input;
            const style = if (is_selected) p.selected else p.command;
            try f.row(&.{
                left,
                .{ .style = style, .text = if (is_selected) g.marker else " " },
                .{ .text = " " },
                .{ .style = style, .text = shown },
                .{ .style = style, .text = tail },
                .{ .text = spaces[0 .. inner - 2 - text.width(shown) - tail.len] },
                right,
            });
        }

        if (divider) {
            try f.row(&.{.{ .style = p.border, .text = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{
                g.tee_left,
                try repeat(gpa, g.horizontal, w - 2),
                g.tee_right,
            }) }});
        }

        if (has_input) {
            const avail = inner - 2;
            const before = v.editor.buf.items[0..v.editor.cursor];
            const after = v.editor.buf.items[v.editor.cursor..];
            // Scroll sideways when the text before the cursor is too long.
            const shown_before = if (text.width(before) < avail) before else text.fitEnd(before, avail - 1);
            const shown_after = text.fit(after, avail - text.width(shown_before));
            try f.row(&.{
                left,
                .{ .style = p.prompt, .text = "? " },
                .{ .text = shown_before },
                .{ .text = shown_after },
                .{ .text = spaces[0 .. avail - text.width(shown_before) - text.width(shown_after)] },
                right,
            });
            f.cursor_row = f.rows() - 1;
            f.cursor_col = 4 + text.width(shown_before);
        }

        // The bottom border, with the key hints in it. When they do not
        // all fit, the ones in the middle go first.
        // The most useful hints come first.
        var hint_list: std.ArrayList([]const u8) = .empty;
        if (v.status) |status| {
            try hint_list.appendSlice(gpa, &.{ status, "esc: quit" });
        } else switch (v.state) {
            .waiting => {
                if (can_expand) try hint_list.append(gpa, expand_hint);
                try hint_list.append(gpa, "esc: stop");
            },
            .asking => try hint_list.appendSlice(gpa, &.{ "enter: ask", "esc: quit" }),
            .answered => if (!v.editor.isBlank()) {
                try hint_list.appendSlice(gpa, &.{ "enter: ask", "esc: quit" });
            } else {
                const n = v.proposals.items.len;
                if (n > 0) try hint_list.append(gpa, "enter: use command");
                if (n > 1) try hint_list.append(gpa, "up/down: select");
                if (can_expand) try hint_list.append(gpa, expand_hint);
                try hint_list.append(gpa, "type: follow up");
                const has_answer = std.mem.trim(u8, v.answer.items, " \t\r\n").len > 0;
                if (n > 0 or has_answer) try hint_list.append(gpa, "ctrl+y: copy");
                try hint_list.append(gpa, "esc: quit");
            },
        }
        const hints = hint_list.items;
        var hint: std.ArrayList(u8) = .empty;
        var dropped: usize = 0;
        while (true) : (dropped += 1) {
            hint.clearRetainingCapacity();
            if (v.proposals.items.len > proposal_rows and proposal_rows > 0) {
                try hint.print(gpa, "[{d}/{d}] ", .{ v.selected + 1, v.proposals.items.len });
            }
            // The first and the last hint always stay.
            const kept = hints.len -| dropped;
            for (hints, 0..) |item, i| {
                if (i >= @max(kept, 2) - 1 and i + 1 < hints.len) continue;
                if (i > 0) try hint.appendSlice(gpa, "   ");
                try hint.appendSlice(gpa, item);
            }
            if (text.width(hint.items) <= w - 6 or kept <= 2) break;
        }
        const shown_hint = text.fit(hint.items, w - 6);
        try f.row(&.{
            .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, "{s}{s} ", .{ g.bottom_left, g.horizontal }) },
            .{ .style = p.hint, .text = shown_hint },
            .{ .style = p.border, .text = try std.fmt.allocPrint(gpa, " {s}{s}", .{
                try repeat(gpa, g.horizontal, w - 5 - text.width(shown_hint)),
                g.bottom_right,
            }) },
        });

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
    /// How many answer lines the last frame showed. A page is one less.
    shown_body_rows: usize = 0,
    /// The notices from the caller. The redaction notice is added to them
    /// on every frame, because a follow-up question can raise the count.
    notices: []const []const u8 = &.{},

    pub fn init(arena: Allocator, gpa: Allocator, tty: *Tty, session: *Session, options: Options) Ui {
        return .{
            .arena = arena,
            .frame_arena = .init(gpa),
            .tty = tty,
            .session = session,
            .view = .{ .answer_lines = options.answer_lines, .look = options.look },
            .notices = options.notices,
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
                    // Keep the spinner moving.
                    if (ui.view.answer.items.len == 0 and ui.view.tick % 2 == 0) ui.needs_draw = true;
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
        v.scroll = 0;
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

    /// Keys that change which part of the answer is shown. Returns false
    /// when the key is not one of them.
    fn handleViewKey(ui: *Ui, key: Key) bool {
        const v = &ui.view;
        const page = @max(1, ui.shown_body_rows -| 1);
        switch (key) {
            .ctrl_o => {
                v.expanded = !v.expanded;
                v.scroll = 0;
            },
            .page_up => v.scroll += page,
            .page_down => v.scroll -|= page,
            else => return false,
        }
        return true;
    }

    /// Copies the selected command, or the answer when there are no
    /// commands, to the clipboard with OSC 52. The terminal does the rest.
    fn copy(ui: *Ui) Allocator.Error!void {
        const v = &ui.view;
        const content = if (v.proposals.items.len > 0)
            v.proposals.items[v.selected]
        else
            std.mem.trim(u8, try text.sanitize(ui.arena, v.answer.items, true), " \t\r\n");
        if (content.len == 0) {
            v.status = "nothing to copy";
            return;
        }
        const encoder = std.base64.standard.Encoder;
        const encoded = try ui.arena.alloc(u8, encoder.calcSize(content.len));
        const sequence = try std.fmt.allocPrint(ui.arena, "\x1b]52;c;{s}\x07", .{encoder.encode(encoded, content)});
        ui.tty.write(sequence);
        v.status = if (v.proposals.items.len > 0) "copied the command" else "copied the answer";
    }

    fn handleKey(ui: *Ui, key: Key) Allocator.Error!?Outcome {
        const v = &ui.view;
        ui.needs_draw = true;
        v.status = null;
        if (ui.handleViewKey(key)) return null;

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
            } else if (key == .up) {
                // With no commands to select, the arrows scroll the answer.
                v.scroll += 1;
            },
            .down, .tab => if (count > 0) {
                v.selected = (v.selected + 1) % count;
            } else if (key == .down) {
                v.scroll -|= 1;
            },
            .ctrl_y => try ui.copy(),
            else => _ = try v.editor.handle(ui.arena, key),
        }
        return null;
    }

    /// How many screen rows the cursor is below the top of the region.
    fn rowsAboveCursor(ui: *const Ui, cols: usize) usize {
        return rowsAbove(ui.drawn_widths.items, ui.cursor_row, ui.cursor_col, ui.drawn_cols, cols);
    }

    fn moveToTop(ui: *const Ui, out: *std.ArrayList(u8), gpa: Allocator, cols: usize) Allocator.Error!void {
        const up = ui.rowsAboveCursor(cols);
        if (up > 0) try out.print(gpa, "\x1b[{d}A", .{up});
        try out.appendSlice(gpa, "\r\x1b[J");
    }

    fn draw(ui: *Ui, size: tty_mod.Size) Allocator.Error!void {
        _ = ui.frame_arena.reset(.retain_capacity);
        const gpa = ui.frame_arena.allocator();
        ui.view.notices = try noticeList(gpa, ui.notices, ui.session.redacted);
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
        // The frame clamps the scroll to what the answer has.
        ui.view.scroll = f.scroll;
        ui.shown_body_rows = f.body_rows;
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
    const f = try v.frame(gpa, 41, 24);
    const rows = try plainRows(gpa, &f);
    const expected = [_][]const u8{
        "╭─ sual ───────────────────────────────╮",
        "│ ? how do I                           │",
        "╰─ enter: ask   esc: quit ─────────────╯",
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try testing.expectEqualStrings(e, r);
    try testing.expectEqual(@as(usize, 1), f.cursor_row);
    try testing.expectEqual(@as(usize, 12), f.cursor_col);
}

test "frame with an answer and proposals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "largest files?", .answer_lines = 2, .selected = 1 };
    try v.answer.appendSlice(gpa, "line one\nline two\nline three\x1b[2J\n");
    try v.proposals.append(gpa, "du -ah . | sort -rh | head");
    try v.proposals.append(gpa, "ls -lS");
    const f = try v.frame(gpa, 41, 24);
    const rows = try plainRows(gpa, &f);
    const expected = [_][]const u8{
        "╭─ sual ─ ? largest files? ────────────╮",
        "│ line two                             │",
        "│ line three[2J                        │",
        "│   du -ah . | sort -rh | head         │",
        "│ ❯ ls -lS                             │",
        "├──────────────────────────────────────┤",
        "│ ?                                    │",
        "╰─ enter: use command   esc: quit ─────╯",
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |e, r| try testing.expectEqualStrings(e, r);
    try testing.expectEqual(@as(usize, 6), f.cursor_row);
    try testing.expectEqual(@as(usize, 4), f.cursor_col);
    // Every row is as wide as the box.
    for (f.widths.items) |w| try testing.expectEqual(@as(usize, 40), w);
    // The model's escape sequence did not reach the terminal as one.
    try testing.expect(std.mem.indexOf(u8, f.bytes.items, "\x1b[2J") == null);
}

test "frame in plain ASCII without colors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "q", .look = .{ .color = false, .unicode = false } };
    try v.answer.appendSlice(gpa, "an answer");
    try v.proposals.append(gpa, "ls");
    const f = try v.frame(gpa, 31, 24);
    const expected =
        "+- sual - ? q ---------------+\r\n" ++
        "| an answer                  |\r\n" ++
        "| > ls                       |\r\n" ++
        "+----------------------------+\r\n" ++
        "| ?                          |\r\n" ++
        "+- enter: use command   esc -+";
    // No escape sequences, and no bytes outside ASCII.
    try testing.expectEqualStrings(expected, f.bytes.items);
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
        for (f.widths.items) |w| try testing.expectEqual(@max(size[0], 12) - 1, w);
        try testing.expect(f.cursor_col < @max(size[0], 12) - 2);
        try testing.expect(f.cursor_row < f.rows());
    }

    const f = try v.frame(gpa, 30, 24);
    const rows = try plainRows(gpa, &f);
    // The selected proposal is visible, and long commands are cut.
    var selected_rows: usize = 0;
    for (rows) |r| {
        if (std.mem.startsWith(u8, r, "│ ❯ ")) {
            selected_rows += 1;
            try testing.expect(std.mem.endsWith(u8, r, "... │"));
        }
    }
    try testing.expectEqual(@as(usize, 1), selected_rows);
    try testing.expect(std.mem.startsWith(u8, rows[rows.len - 1], "╰─ [9/9] "));
}

test "frame while waiting and after an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .waiting, .question = "q" };
    var f = try v.frame(gpa, 41, 24);
    var rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("╭─ sual ─ ? q ─────────────────────────╮", rows[0]);
    try testing.expectEqualStrings("│ ⠋ thinking                           │", rows[1]);
    try testing.expectEqualStrings("╰─ esc: stop ──────────────────────────╯", rows[2]);
    try testing.expect(!f.cursor_visible);

    // The spinner moves.
    v.tick = 2;
    f = try v.frame(gpa, 41, 24);
    rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("│ ⠙ thinking                           │", rows[1]);

    v.state = .answered;
    v.failure = "the API key was rejected (401): Invalid API Key";
    try v.editor.set(gpa, "q");
    f = try v.frame(gpa, 41, 24);
    rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("│ error: the API key was rejected      │", rows[1]);
    try testing.expectEqualStrings("│ (401): Invalid API Key               │", rows[2]);
    try testing.expectEqualStrings("│ ? q                                  │", rows[4]);
}

test "narrow terminals do not overflow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    for ([_]usize{ 1, 12, 13, 14, 15, 16, 20 }) |cols| {
        var waiting: View = .{ .state = .waiting, .question = "q" };
        var f = try waiting.frame(gpa, cols, 24);
        for (f.widths.items) |w| try testing.expectEqual(@max(cols, 12) - 1, w);
        var empty: View = .{ .state = .answered, .question = "q" };
        f = try empty.frame(gpa, cols, 24);
        for (f.widths.items) |w| try testing.expectEqual(@max(cols, 12) - 1, w);
    }
}

test "notices, expanding and scrolling" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "q", .answer_lines = 3, .notices = &.{"2 secrets were replaced"} };
    for (1..13) |i| try v.answer.print(gpa, "line {d}\n", .{i});

    var f = try v.frame(gpa, 81, 24);
    var rows = try plainRows(gpa, &f);
    try testing.expectEqualStrings("2 secrets were replaced", std.mem.trimEnd(u8, rows[1][4 .. rows[1].len - 4], " "));
    try testing.expect(std.mem.startsWith(u8, rows[2], "│ line 10 "));
    try testing.expect(std.mem.startsWith(u8, rows[4], "│ line 12 "));
    try testing.expect(std.mem.indexOf(u8, rows[rows.len - 1], "ctrl+o: more") != null);
    try testing.expect(std.mem.indexOf(u8, rows[rows.len - 1], "ctrl+y: copy") != null);
    try testing.expectEqual(@as(usize, 3), f.body_rows);

    // Scrolled up two lines.
    v.scroll = 2;
    f = try v.frame(gpa, 81, 24);
    rows = try plainRows(gpa, &f);
    try testing.expect(std.mem.startsWith(u8, rows[2], "│ line 8 "));
    try testing.expectEqual(@as(usize, 2), f.scroll);

    // Too far: the frame stops at the start of the answer.
    v.scroll = 100;
    f = try v.frame(gpa, 81, 24);
    rows = try plainRows(gpa, &f);
    try testing.expect(std.mem.startsWith(u8, rows[2], "│ line 1 "));
    try testing.expectEqual(@as(usize, 9), f.scroll);

    // Expanded: the whole answer fits.
    v.scroll = 0;
    v.expanded = true;
    f = try v.frame(gpa, 81, 24);
    rows = try plainRows(gpa, &f);
    try testing.expectEqual(@as(usize, 12), f.body_rows);
    try testing.expect(std.mem.startsWith(u8, rows[2], "│ line 1 "));
    try testing.expect(std.mem.indexOf(u8, rows[rows.len - 1], "ctrl+o: less") != null);

    // A status message replaces the hints.
    v.status = "copied the answer";
    f = try v.frame(gpa, 81, 24);
    rows = try plainRows(gpa, &f);
    try testing.expect(std.mem.startsWith(u8, rows[rows.len - 1], "╰─ copied the answer   esc: quit ─"));
}

test "a long notice wraps, and notices give way to the answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .asking, .notices = &.{"other users can read the API key in /home/someone/.config/sual/config"} };
    var f = try v.frame(gpa, 41, 24);
    var rows = try plainRows(gpa, &f);
    try testing.expectEqual(@as(usize, 6), rows.len);
    try testing.expectEqualStrings("│ other users can read the API key in  │", rows[1]);
    try testing.expectEqualStrings("│ /home/someone/.config/sual/config    │", rows[2]);

    // On a tiny screen the notices go first.
    v.state = .answered;
    try v.answer.appendSlice(gpa, "an answer");
    f = try v.frame(gpa, 41, 5);
    rows = try plainRows(gpa, &f);
    try testing.expect(f.rows() <= 4);
    try testing.expectEqualStrings("│ an answer                            │", rows[1]);
}

test "the copy hint needs something to copy" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    var v: View = .{ .state = .answered, .question = "q" };
    var f = try v.frame(gpa, 81, 24);
    var rows = try plainRows(gpa, &f);
    try testing.expect(std.mem.indexOf(u8, rows[1], "(no answer)") != null);
    try testing.expect(std.mem.indexOf(u8, rows[rows.len - 1], "ctrl+y") == null);
    try v.answer.appendSlice(gpa, "an answer");
    f = try v.frame(gpa, 81, 24);
    rows = try plainRows(gpa, &f);
    try testing.expect(std.mem.indexOf(u8, rows[rows.len - 1], "ctrl+y: copy") != null);
}

test "the redaction notice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const fixed = [_][]const u8{"config warning"};
    try testing.expectEqual(@as(usize, 1), (try noticeList(gpa, &fixed, 0)).len);
    const two = try noticeList(gpa, &fixed, 1);
    try testing.expectEqualStrings("1 secret was replaced with [REDACTED] before sending", two[1]);
    try testing.expectEqualStrings("3 secrets were replaced with [REDACTED] before sending", try redactedNotice(gpa, 3));
}

/// A random string from pieces that are hard to lay out: wide characters,
/// combining marks, escape sequences, tabs, line breaks, invalid UTF-8.
fn randomText(gpa: Allocator, r: std.Random, max_pieces: usize) Allocator.Error![]const u8 {
    const pieces = [_][]const u8{
        "a",      "word",      " ",    "  ",       "-", "\u{4f60}",                          "e\u{301}", "\x1b[31m", "\x1b]0;x\x07", "\t", "\n",
        "\u{9b}", "\u{1f642}", "\xff", "\xe2\x82", "|", "verylongwordwithoutanyspacesatall",
    };
    var out: std.ArrayList(u8) = .empty;
    for (0..r.uintLessThan(usize, max_pieces + 1)) |_| {
        try out.appendSlice(gpa, pieces[r.uintLessThan(usize, pieces.len)]);
    }
    return out.items;
}

test "random frames never leave the screen or the box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5ea1);
    const r = prng.random();

    for (0..3000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const gpa = arena_state.allocator();
        const color = r.boolean();
        var v: View = .{
            .state = switch (r.uintLessThan(u8, 3)) {
                0 => .asking,
                1 => .waiting,
                else => .answered,
            },
            .question = try randomText(gpa, r, 12),
            .answer_lines = r.intRangeAtMost(usize, 1, 10),
            .look = .{ .color = color, .unicode = r.boolean() },
            .expanded = r.boolean(),
            .scroll = r.uintLessThan(usize, 60),
            .tick = r.uintLessThan(usize, 100),
        };
        try v.answer.appendSlice(gpa, try randomText(gpa, r, 80));
        for (0..r.uintLessThan(usize, 10)) |_| try v.proposals.append(gpa, try randomText(gpa, r, 10));
        if (v.proposals.items.len > 0) v.selected = r.uintLessThan(usize, v.proposals.items.len);
        if (r.uintLessThan(u8, 5) == 0) v.failure = try randomText(gpa, r, 20);
        if (r.uintLessThan(u8, 4) == 0) v.status = "copied the command";
        var notices: std.ArrayList([]const u8) = .empty;
        for (0..r.uintLessThan(usize, 3)) |_| try notices.append(gpa, try text.sanitize(gpa, try randomText(gpa, r, 15), false));
        v.notices = notices.items;
        try v.editor.set(gpa, try text.sanitize(gpa, try randomText(gpa, r, 15), false));
        for (0..r.uintLessThan(usize, 20)) |_| _ = try v.editor.handle(gpa, .left);

        const cols = r.intRangeAtMost(usize, 1, 120);
        const rows = r.intRangeAtMost(usize, 1, 40);
        const f = try v.frame(gpa, cols, rows);
        const width = @max(cols, 12) - 1;
        try testing.expect(f.rows() >= 2);
        try testing.expect(f.rows() <= @max(rows, 4) - 1);
        for (f.widths.items) |w| try testing.expectEqual(width, w);
        try testing.expect(f.cursor_row < f.rows());
        if (f.cursor_visible) try testing.expect(f.cursor_col < width);
        // Model text never reaches the terminal as control bytes. Without
        // colors, the frame holds no escape byte at all.
        for (f.bytes.items) |c| {
            if (c == 0x1b) try testing.expect(color);
            if (c < 0x20 and c != 0x1b) try testing.expect(c == '\r' or c == '\n');
        }
        try testing.expect(std.unicode.utf8ValidateSlice(f.bytes.items));
    }
}

test "rows above the cursor after a resize" {
    const widths = [_]usize{ 79, 79, 79, 79 };
    // As wide or wider: the rows are where they were drawn.
    try testing.expectEqual(@as(usize, 3), rowsAbove(&widths, 3, 10, 80, 80));
    try testing.expectEqual(@as(usize, 3), rowsAbove(&widths, 3, 10, 80, 120));
    // Half as wide: each 79-column row now takes two screen rows.
    try testing.expectEqual(@as(usize, 6), rowsAbove(&widths, 3, 10, 80, 40));
    try testing.expectEqual(@as(usize, 7), rowsAbove(&widths, 3, 50, 80, 40));
    // Empty rows still take one.
    try testing.expectEqual(@as(usize, 2), rowsAbove(&.{ 0, 0 }, 2, 0, 80, 40));
}

test "editor word movement" {
    const gpa = testing.allocator;
    var e: Editor = .{};
    defer e.buf.deinit(gpa);
    try e.set(gpa, "one  two three");
    _ = try e.handle(gpa, .word_left);
    try testing.expectEqual(@as(usize, 9), e.cursor);
    _ = try e.handle(gpa, .word_left);
    try testing.expectEqual(@as(usize, 5), e.cursor);
    _ = try e.handle(gpa, .word_right);
    try testing.expectEqual(@as(usize, 8), e.cursor);
    _ = try e.handle(gpa, .home);
    _ = try e.handle(gpa, .word_right);
    try testing.expectEqual(@as(usize, 3), e.cursor);
    _ = try e.handle(gpa, .end);
    _ = try e.handle(gpa, .word_right);
    try testing.expectEqual(e.buf.items.len, e.cursor);
}
