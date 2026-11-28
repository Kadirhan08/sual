//! What the model is told: the system prompt, and how piped output is put
//! in front of the first question.

const std = @import("std");
const Allocator = std.mem.Allocator;

const base =
    \\You are sual, a quick helper for terminal work. The user is on Linux and works in an interactive bash shell.
    \\
    \\Answer briefly. The user sees only a few lines, so keep the whole answer within four short lines of plain text. Do not use markdown, headings, lists, or code fences. Do not add a preamble or a closing remark.
    \\
    \\You are a helper, not an agent. You cannot run anything, and you cannot see the user's files or screen. You see only what the user writes and any command output the user pipes to you.
    \\
;

const with_tool =
    \\
    \\When a command would help, propose it with the propose_command tool. Do not write the command in the answer text. Call the tool once for each command, with the best command first, and at most four times. One command may be a chain that uses && or |, but it must be a single line. A proposal is only shown to the user. The user may pick one, and then runs it in their own shell. Along with the proposals, write one or two lines that say what they do.
    \\
;

const without_tool =
    \\
    \\In this session you cannot propose commands for the user to pick. If a command is the answer, write it on its own line in the answer text.
    \\
;

/// Facts about the user's session. Each one is left out when unknown.
pub const Context = struct {
    /// The working directory, with the home directory written as `~`.
    cwd: ?[]const u8 = null,
    /// The distribution, such as "Ubuntu 24.04 LTS".
    distro: ?[]const u8 = null,
    /// The command line the user ran before asking. Already redacted.
    last_command: ?[]const u8 = null,
    last_status: ?u8 = null,
};

/// The system prompt. With `context`, the facts about the session follow
/// the instructions.
pub fn system(arena: Allocator, can_propose: bool, context: ?Context) Allocator.Error![]const u8 {
    const instructions = if (can_propose) base ++ with_tool else base ++ without_tool;
    const c = context orelse return instructions;
    if (c.cwd == null and c.distro == null and c.last_command == null) return instructions;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, instructions);
    try out.appendSlice(arena, "\nFacts about the user's session:\n");
    if (c.distro) |d| try out.print(arena, "- System: {s}\n", .{d});
    if (c.cwd) |d| try out.print(arena, "- Working directory: {s}\n", .{d});
    if (c.last_command) |cmd| {
        try out.print(arena, "- The command the user ran last: {s}\n", .{cmd});
        if (c.last_status) |status| {
            try out.print(arena, "- Its exit status: {d}{s}\n", .{ status, if (status == 0) " (success)" else " (failure)" });
        }
    }
    return out.items;
}

/// The text sent back for each proposal when the conversation continues.
pub const tool_result = "The proposal was shown to the user. It was not run.";

pub const Piped = struct {
    text: []const u8,
    total_lines: usize,
    removed_lines: usize,
    /// How many secrets were replaced with `[REDACTED]`.
    redacted: usize = 0,
};

/// Builds the first user message. Piped output, and the command line that
/// produced it when the shell hooks recorded one, go before the question.
pub fn firstUserMessage(
    arena: Allocator,
    question: []const u8,
    piped: ?Piped,
    command_line: ?[]const u8,
) Allocator.Error![]const u8 {
    const p = piped orelse return question;
    if (p.text.len == 0) return question;

    var out: std.ArrayList(u8) = .empty;
    if (command_line) |line| {
        try out.print(arena, "I ran this command line. Its output was piped to you:\n{s}\n\n", .{line});
    }
    if (p.removed_lines > 0) {
        try out.print(
            arena,
            "The output had {d} lines. The middle {d} lines were removed. Here are the first and the last lines:\n",
            .{ p.total_lines, p.removed_lines },
        );
    } else {
        try out.appendSlice(arena, "Here is the output:\n");
    }
    try out.appendSlice(arena, "-----\n");
    try out.appendSlice(arena, p.text);
    if (!std.mem.endsWith(u8, p.text, "\n")) try out.append(arena, '\n');
    try out.appendSlice(arena, "-----\n\n");
    try out.appendSlice(arena, question);
    return out.items;
}

const testing = std.testing;

test "system prompt mentions the tool only when it is available" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(std.mem.indexOf(u8, try system(arena, true, null), "propose_command") != null);
    try testing.expect(std.mem.indexOf(u8, try system(arena, false, null), "propose_command") == null);
    try testing.expect(std.mem.indexOf(u8, try system(arena, false, null), "cannot propose commands") != null);
}

test "system prompt with context" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try system(arena, true, .{
        .cwd = "~/src/app",
        .distro = "Fedora Linux 41",
        .last_command = "make test",
        .last_status = 2,
    });
    try testing.expect(std.mem.endsWith(u8, s,
        \\Facts about the user's session:
        \\- System: Fedora Linux 41
        \\- Working directory: ~/src/app
        \\- The command the user ran last: make test
        \\- Its exit status: 2 (failure)
        \\
    ));
    // Nothing known: the plain instructions.
    try testing.expectEqualStrings(try system(arena, true, null), try system(arena, true, .{}));
}

test "first message without piped output is the question" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("why", try firstUserMessage(arena, "why", null, "ignored"));
    try testing.expectEqualStrings("why", try firstUserMessage(arena, "why", .{ .text = "", .total_lines = 0, .removed_lines = 0 }, null));
}

test "first message with piped output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try firstUserMessage(
        arena,
        "why does this fail",
        .{ .text = "a\n[...]\nz\n", .total_lines = 500, .removed_lines = 100 },
        "make 2>&1 | sual \"why does this fail\"",
    );
    try testing.expect(std.mem.startsWith(u8, m, "I ran this command line. Its output was piped to you:\nmake 2>&1 | sual"));
    try testing.expect(std.mem.indexOf(u8, m, "had 500 lines. The middle 100 lines were removed") != null);
    try testing.expect(std.mem.indexOf(u8, m, "-----\na\n[...]\nz\n-----\n") != null);
    try testing.expect(std.mem.endsWith(u8, m, "\n\nwhy does this fail"));

    const plain = try firstUserMessage(arena, "q", .{ .text = "out", .total_lines = 1, .removed_lines = 0 }, null);
    try testing.expectEqualStrings("Here is the output:\n-----\nout\n-----\n\nq", plain);
}
