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
    client: *chat.Client,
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
        client: *chat.Client,
        options: chat.RequestOptions,
        /// The system prompt, from `prompt.system`.
        system: []const u8,
    ) Allocator.Error!Session {
        var s: Session = .{
            .arena = arena,
            .io = io,
            .client = client,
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
        const result = s.client.stream(body, &s.parser, &failure);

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
