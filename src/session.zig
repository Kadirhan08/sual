//! One conversation. It lives for one call of sual and is never saved.
//!
//! A request runs as a concurrent task so that the UI stays responsive
//! and can cancel it. The task hands its progress over through `Shared`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const chat = @import("chat.zig");
const prompt = @import("prompt.zig");
const redact = @import("redact.zig");

/// The state of the running request. The request task writes it and the
/// UI reads it, both under `mutex`.
pub const Shared = struct {
    io: Io,
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    answer: std.ArrayList(u8) = .empty,
    proposals: std.ArrayList([]const u8) = .empty,
    changed: bool = false,
    finished: bool = false,
    failure: ?[]const u8 = null,

    fn sink(s: *Shared) chat.Sink {
        return .{ .context = s, .onText = onText, .onProposal = onProposal };
    }

    fn onText(context: *anyopaque, text: []const u8) void {
        const s: *Shared = @ptrCast(@alignCast(context));
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.answer.clearRetainingCapacity();
        s.answer.appendSlice(s.gpa, text) catch {};
        s.changed = true;
    }

    fn onProposal(context: *anyopaque, command: []const u8) void {
        const s: *Shared = @ptrCast(@alignCast(context));
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        // The same command twice is noise.
        for (s.proposals.items) |existing| {
            if (std.mem.eql(u8, existing, command)) return;
        }
        s.proposals.append(s.gpa, command) catch {};
        s.changed = true;
    }
};

/// What `Session.poll` reports.
pub const Progress = struct {
    finished: bool,
    failure: ?[]const u8,
};

pub const Session = struct {
    /// Lives as long as the process. Messages are kept here.
    arena: Allocator,
    io: Io,
    transport: chat.Transport,
    options: chat.RequestOptions,
    messages: std.ArrayList(chat.Message) = .empty,
    piped: ?prompt.Piped = null,
    command_line: ?[]const u8 = null,
    /// How many secrets were replaced with `[REDACTED]` in everything sent
    /// so far: the starting count from the caller, plus the questions.
    redacted: usize = 0,

    shared: Shared,
    parser: chat.StreamParser = undefined,
    future: ?Io.Future(void) = null,
    /// How many messages there were before the running request.
    turn_start: usize = 0,

    pub fn init(
        arena: Allocator,
        io: Io,
        transport: chat.Transport,
        options: chat.RequestOptions,
        /// The system prompt, from `prompt.system`.
        system: []const u8,
    ) Allocator.Error!Session {
        var s: Session = .{
            .arena = arena,
            .io = io,
            .transport = transport,
            .options = options,
            .shared = .{ .io = io, .gpa = arena },
        };
        try s.messages.append(arena, .{ .role = .system, .content = system });
        return s;
    }

    pub fn busy(s: *const Session) bool {
        return s.future != null;
    }

    /// Starts a request for `question`. There must be no request running.
    pub fn ask(s: *Session, question: []const u8) !void {
        std.debug.assert(s.future == null);
        s.turn_start = s.messages.items.len;

        const is_first = s.messages.items.len == 1;
        const clean = try redact.text(s.arena, question, &s.redacted);
        const content = if (is_first)
            try prompt.firstUserMessage(s.arena, clean, s.piped, s.command_line)
        else
            clean;
        try s.messages.append(s.arena, .{ .role = .user, .content = content });

        var body: Io.Writer.Allocating = .init(s.arena);
        chat.writeRequest(&body.writer, s.options, s.messages.items) catch return error.OutOfMemory;

        s.shared.answer.clearRetainingCapacity();
        s.shared.proposals.clearRetainingCapacity();
        s.shared.changed = true;
        s.shared.finished = false;
        s.shared.failure = null;
        s.parser = .{ .arena = s.arena, .sink = s.shared.sink() };

        s.future = s.io.concurrent(runRequest, .{ s, body.written() }) catch
            s.io.async(runRequest, .{ s, body.written() });
    }

    fn runRequest(s: *Session, body: []const u8) void {
        var failure: []const u8 = "the request failed";
        const result = s.transport.stream(body, &s.parser, &failure);

        s.shared.mutex.lockUncancelable(s.io);
        defer s.shared.mutex.unlock(s.io);
        if (result) |_| {} else |err| switch (err) {
            error.Canceled => s.shared.failure = "stopped",
            error.OutOfMemory => s.shared.failure = "out of memory",
            else => s.shared.failure = failure,
        }
        s.shared.finished = true;
        s.shared.changed = true;
    }

    /// Copies the progress of the running request into `answer` and
    /// `proposals` if it changed since the last call. Otherwise returns null.
    pub fn poll(
        s: *Session,
        gpa: Allocator,
        answer: *std.ArrayList(u8),
        proposals: *std.ArrayList([]const u8),
    ) Allocator.Error!?Progress {
        s.shared.mutex.lockUncancelable(s.io);
        defer s.shared.mutex.unlock(s.io);
        if (!s.shared.changed) return null;
        s.shared.changed = false;
        answer.clearRetainingCapacity();
        try answer.appendSlice(gpa, s.shared.answer.items);
        proposals.clearRetainingCapacity();
        try proposals.appendSlice(gpa, s.shared.proposals.items);
        return .{ .finished = s.shared.finished, .failure = s.shared.failure };
    }

    /// Call once `poll` reports that the request finished. Records the turn
    /// in the message list, or drops it when the request failed.
    pub fn endTurn(s: *Session) Allocator.Error!void {
        if (s.future) |*f| f.await(s.io);
        s.future = null;

        if (s.shared.failure != null) {
            s.messages.shrinkRetainingCapacity(s.turn_start);
            return;
        }
        const calls = try s.parser.toolCalls();
        try s.messages.append(s.arena, .{
            .role = .assistant,
            .content = s.parser.answer(),
            .tool_calls = calls,
        });
        // Every tool call needs a result before the next user message.
        for (calls) |call| {
            try s.messages.append(s.arena, .{
                .role = .tool,
                .content = prompt.tool_result,
                .tool_call_id = call.id,
            });
        }
    }

    /// Stops the running request, if any, and drops its turn.
    pub fn cancel(s: *Session) void {
        if (s.future) |*f| f.cancel(s.io);
        s.future = null;
        s.messages.shrinkRetainingCapacity(s.turn_start);
    }
};

const testing = std.testing;

/// Stands in for the HTTP client. It answers from the request thread the
/// way a server would, through the parser.
const FakeServer = struct {
    mode: enum { answer, fail, block } = .answer,
    /// Every request body, in order.
    bodies: std.ArrayList([]const u8) = .empty,
    gpa: Allocator,

    fn transport(f: *FakeServer) chat.Transport {
        return .{ .context = f, .streamFn = stream };
    }

    fn stream(context: *anyopaque, body: []const u8, parser: *chat.StreamParser, failure: *[]const u8) chat.Client.Error!void {
        const f: *FakeServer = @ptrCast(@alignCast(context));
        try f.bodies.append(f.gpa, try f.gpa.dupe(u8, body));
        switch (f.mode) {
            .answer => {
                var scratch: std.heap.ArenaAllocator = .init(f.gpa);
                defer scratch.deinit();
                const lines = [_][]const u8{
                    \\data: {"choices":[{"delta":{"content":"Use ls."}}]}
                    ,
                    \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"propose_command","arguments":"{\"command\":\"ls -la\"}"}}]}}]}
                    ,
                    \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"propose_command","arguments":"{\"command\":\"ls -la\"}"}}]}}]}
                    ,
                    "data: [DONE]",
                };
                for (lines) |line| try parser.feedLine(scratch.allocator(), line);
            },
            .fail => {
                failure.* = "the server answered 500: boom";
                return error.ApiError;
            },
            .block => while (true) {
                // Cancelable, as a network read is.
                try testing.io.sleep(.fromMilliseconds(5), .awake);
            },
        }
    }
};

/// Polls until the running request finishes, as the UI does.
fn waitTurn(s: *Session, gpa: Allocator) !Progress {
    var answer: std.ArrayList(u8) = .empty;
    var proposals: std.ArrayList([]const u8) = .empty;
    for (0..2000) |_| {
        if (try s.poll(gpa, &answer, &proposals)) |progress| {
            if (progress.finished) return progress;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

fn countRoles(s: *const Session, role: chat.Role) usize {
    var n: usize = 0;
    for (s.messages.items) |m| n += @intFromBool(m.role == role);
    return n;
}

test "a turn is recorded with a tool result for each call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeServer = .{ .gpa = arena };
    var s: Session = try .init(arena, testing.io, fake.transport(), .{ .model = "m", .effort = "low", .with_tool = true }, "system");

    try s.ask("how do I list files");
    try testing.expect(s.busy());
    const progress = try waitTurn(&s, arena);
    try testing.expect(progress.failure == null);
    try s.endTurn();
    try testing.expect(!s.busy());

    // system, user, assistant with two calls, two tool results.
    try testing.expectEqual(@as(usize, 5), s.messages.items.len);
    const assistant = s.messages.items[2];
    try testing.expectEqual(chat.Role.assistant, assistant.role);
    try testing.expectEqualStrings("Use ls.", assistant.content);
    try testing.expectEqual(@as(usize, 2), assistant.tool_calls.len);
    try testing.expectEqualStrings("c1", s.messages.items[3].tool_call_id);
    try testing.expectEqualStrings("c2", s.messages.items[4].tool_call_id);
    // The same command twice is shown once.
    try testing.expectEqual(@as(usize, 1), s.shared.proposals.items.len);

    // A follow-up sends the whole conversation, with the new question last.
    try s.ask("and hidden ones?");
    _ = try waitTurn(&s, arena);
    try s.endTurn();
    const second = fake.bodies.items[1];
    try testing.expect(std.mem.indexOf(u8, second, "how do I list files") != null);
    try testing.expect(std.mem.indexOf(u8, second, "\"tool_call_id\":\"c2\"") != null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, second, .{});
    const sent = parsed.object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 6), sent.len);
    try testing.expectEqualStrings("and hidden ones?", sent[5].object.get("content").?.string);
    try testing.expectEqual(@as(usize, 2), countRoles(&s, .assistant));
}

test "a failed turn is dropped, so the question can be asked again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeServer = .{ .gpa = arena, .mode = .fail };
    var s: Session = try .init(arena, testing.io, fake.transport(), .{ .model = "m", .effort = "low", .with_tool = true }, "system");

    try s.ask("first");
    const progress = try waitTurn(&s, arena);
    try testing.expectEqualStrings("the server answered 500: boom", progress.failure.?);
    try s.endTurn();
    try testing.expectEqual(@as(usize, 1), s.messages.items.len);

    // The retry is a first question again: it gets the piped output.
    s.piped = .{ .text = "some output\n", .total_lines = 1, .removed_lines = 0 };
    fake.mode = .answer;
    try s.ask("first");
    _ = try waitTurn(&s, arena);
    try s.endTurn();
    try testing.expect(std.mem.indexOf(u8, fake.bodies.items[1], "some output") != null);
    try testing.expectEqual(@as(usize, 1), countRoles(&s, .user));
}

test "cancel stops a running request and drops its turn" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeServer = .{ .gpa = arena };
    var s: Session = try .init(arena, testing.io, fake.transport(), .{ .model = "m", .effort = "low", .with_tool = true }, "system");

    try s.ask("one");
    _ = try waitTurn(&s, arena);
    try s.endTurn();
    const settled = s.messages.items.len;

    fake.mode = .block;
    try s.ask("two");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expect(s.busy());
    s.cancel();
    try testing.expect(!s.busy());
    // The first turn stays. The cancelled one leaves nothing behind.
    try testing.expectEqual(settled, s.messages.items.len);

    // The session still works after a cancel.
    fake.mode = .answer;
    try s.ask("three");
    _ = try waitTurn(&s, arena);
    try s.endTurn();
    try testing.expectEqual(settled + 4, s.messages.items.len);
}

test "secrets in questions are redacted and counted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeServer = .{ .gpa = arena };
    var s: Session = try .init(arena, testing.io, fake.transport(), .{ .model = "m", .effort = "low", .with_tool = false }, "system");
    s.redacted = 2;
    try s.ask("why does GITHUB_TOKEN=abcdef123 fail");
    _ = try waitTurn(&s, arena);
    try s.endTurn();
    try testing.expectEqual(@as(usize, 3), s.redacted);
    try testing.expect(std.mem.indexOf(u8, fake.bodies.items[0], "abcdef123") == null);
}
