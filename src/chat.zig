//! The chat client: an OpenAI-compatible chat completions request, streamed
//! back as server-sent events. Groq, OpenAI, OpenRouter, local servers and
//! the rest differ only in how a request asks for a thinking effort.
//!
//! The model has one tool, `propose_command`. A call to it is a proposal.
//! Nothing in this file, or anywhere in sual, executes a proposal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const text_mod = @import("text.zig");

pub const tool_name = "propose_command";

pub const Role = enum { system, user, assistant, tool };

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// The raw JSON text of the arguments, as the model sent it.
    arguments: []const u8,
};

pub const Message = struct {
    role: Role,
    content: []const u8 = "",
    /// Only on assistant messages.
    tool_calls: []const ToolCall = &.{},
    /// Only on tool messages.
    tool_call_id: []const u8 = "",
};

/// How a request asks for a thinking effort.
pub const ThinkingStyle = enum {
    /// Groq: `reasoning_effort`, and `reasoning_format: hidden`.
    groq,
    /// OpenAI and most others: `reasoning_effort`.
    reasoning_effort,
    /// OpenRouter: `reasoning: {effort, exclude}`.
    openrouter,
    /// The provider takes no such field. Nothing is sent.
    none,
};

pub const RequestOptions = struct {
    model: []const u8,
    /// `none`, `low`, `medium` or `high`. Null leaves it to the provider.
    effort: ?[]const u8,
    thinking_style: ThinkingStyle = .groq,
    /// Whether the model gets the proposal tool.
    with_tool: bool,
};

const tool_description =
    "Propose one shell command to the user. The command is only shown to the user. " ++
    "It is never run automatically. The user may pick it and run it in their own bash shell.";

const command_description =
    "A single bash command line. It may be a chain that uses && or |.";

/// Writes the JSON body of a chat completions request.
pub fn writeRequest(w: *Io.Writer, options: RequestOptions, messages: []const Message) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{} };
    try s.beginObject();
    try s.objectField("model");
    try s.write(options.model);
    try s.objectField("stream");
    try s.write(true);
    if (options.effort) |effort| switch (options.thinking_style) {
        .groq => {
            try s.objectField("reasoning_effort");
            try s.write(effort);
            // Thinking output is never shown, so ask Groq to leave it out.
            try s.objectField("reasoning_format");
            try s.write("hidden");
        },
        .reasoning_effort => {
            try s.objectField("reasoning_effort");
            try s.write(effort);
        },
        .openrouter => {
            try s.objectField("reasoning");
            try s.beginObject();
            try s.objectField("effort");
            try s.write(effort);
            try s.objectField("exclude");
            try s.write(true);
            try s.endObject();
        },
        .none => {},
    };

    try s.objectField("messages");
    try s.beginArray();
    for (messages) |m| {
        try s.beginObject();
        try s.objectField("role");
        try s.write(@tagName(m.role));
        try s.objectField("content");
        // An assistant turn with only tool calls has no content. Some
        // providers refuse an empty string there.
        if (m.role == .assistant and m.tool_calls.len > 0 and m.content.len == 0) {
            try s.write(null);
        } else {
            try s.write(m.content);
        }
        if (m.role == .assistant and m.tool_calls.len > 0) {
            try s.objectField("tool_calls");
            try s.beginArray();
            for (m.tool_calls) |call| {
                try s.beginObject();
                try s.objectField("id");
                try s.write(call.id);
                try s.objectField("type");
                try s.write("function");
                try s.objectField("function");
                try s.beginObject();
                try s.objectField("name");
                try s.write(call.name);
                try s.objectField("arguments");
                try s.write(call.arguments);
                try s.endObject();
                try s.endObject();
            }
            try s.endArray();
        }
        if (m.role == .tool) {
            try s.objectField("tool_call_id");
            try s.write(m.tool_call_id);
        }
        try s.endObject();
    }
    try s.endArray();

    if (options.with_tool) {
        try s.objectField("tools");
        try s.beginArray();
        try s.beginObject();
        try s.objectField("type");
        try s.write("function");
        try s.objectField("function");
        try s.beginObject();
        try s.objectField("name");
        try s.write(tool_name);
        try s.objectField("description");
        try s.write(tool_description);
        try s.objectField("parameters");
        try s.beginObject();
        try s.objectField("type");
        try s.write("object");
        try s.objectField("properties");
        try s.beginObject();
        try s.objectField("command");
        try s.beginObject();
        try s.objectField("type");
        try s.write("string");
        try s.objectField("description");
        try s.write(command_description);
        try s.endObject();
        try s.endObject();
        try s.objectField("required");
        try s.beginArray();
        try s.write("command");
        try s.endArray();
        try s.endObject();
        try s.endObject();
        try s.endObject();
        try s.endArray();
        try s.objectField("tool_choice");
        try s.write("auto");
    }
    try s.endObject();
}

/// Receives the reply while it streams. The functions are called from the
/// task that runs the request.
pub const Sink = struct {
    context: *anyopaque,
    /// `text` is the whole visible answer so far, not only the new part.
    onText: *const fn (context: *anyopaque, text: []const u8) void,
    onProposal: *const fn (context: *anyopaque, command: []const u8) void,
};

/// Turns the lines of a server-sent event stream into an answer and a list
/// of tool calls.
pub const StreamParser = struct {
    /// Holds everything the parser returns. The caller owns it.
    arena: Allocator,
    sink: Sink,
    content: std.ArrayList(u8) = .empty,
    visible: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Partial) = .empty,
    /// How many calls have been reported to the sink.
    reported: usize = 0,
    done: bool = false,
    /// Set by the first `data:` line. A reply without one is not an event
    /// stream, such as an HTML page from a proxy.
    saw_data: bool = false,
    /// Set when the stream carried an error object.
    error_message: ?[]const u8 = null,

    const Partial = struct {
        index: usize,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
    };

    const Chunk = struct {
        choices: []const Choice = &.{},
        @"error": ?ApiError = null,

        const Choice = struct {
            delta: Delta = .{},
        };
        const Delta = struct {
            content: ?[]const u8 = null,
            tool_calls: ?[]const CallDelta = null,
        };
        const CallDelta = struct {
            index: ?usize = null,
            id: ?[]const u8 = null,
            function: ?Function = null,
        };
        const Function = struct {
            name: ?[]const u8 = null,
            arguments: ?[]const u8 = null,
        };
    };

    pub const Error = error{ ApiError, InvalidResponse } || Allocator.Error;

    /// Takes one line of the response body, without the line ending.
    pub fn feedLine(p: *StreamParser, scratch: Allocator, raw_line: []const u8) Error!void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (p.done or !std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " ");
        if (data.len == 0) return;
        p.saw_data = true;
        if (std.mem.eql(u8, data, "[DONE]")) {
            try p.finish();
            return;
        }

        const chunk = std.json.parseFromSliceLeaky(Chunk, scratch, data, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        if (chunk.@"error") |e| {
            p.error_message = try p.arena.dupe(u8, e.message);
            return error.ApiError;
        }
        for (chunk.choices) |choice| {
            if (choice.delta.content) |text| {
                if (text.len > 0) {
                    try p.content.appendSlice(p.arena, text);
                    try p.updateVisible();
                }
            }
            if (choice.delta.tool_calls) |deltas| {
                for (deltas) |d| try p.addCallDelta(d);
            }
        }
    }

    fn addCallDelta(p: *StreamParser, d: Chunk.CallDelta) Error!void {
        // Some servers leave `index` out. A delta with an id then starts a
        // new call, and one without an id continues the last call.
        const index = d.index orelse if (d.id != null or p.calls.items.len == 0)
            p.calls.items.len
        else
            p.calls.items.len - 1;

        var call: ?*Partial = null;
        for (p.calls.items) |*c| {
            if (c.index == index) call = c;
        }
        if (call == null) {
            // A new call starts, so every earlier call is complete.
            try p.reportUpTo(p.calls.items.len);
            try p.calls.append(p.arena, .{ .index = index });
            call = &p.calls.items[p.calls.items.len - 1];
        }
        const c = call.?;
        if (d.id) |id| {
            if (c.id.items.len == 0) try c.id.appendSlice(p.arena, id);
        }
        if (d.function) |f| {
            if (f.name) |name| {
                if (c.name.items.len == 0) try c.name.appendSlice(p.arena, name);
            }
            if (f.arguments) |args| try c.arguments.appendSlice(p.arena, args);
        }
    }

    /// Reports the calls before `end` that the sink has not seen yet.
    fn reportUpTo(p: *StreamParser, end: usize) Error!void {
        while (p.reported < end) : (p.reported += 1) {
            const c = &p.calls.items[p.reported];
            if (!std.mem.eql(u8, c.name.items, tool_name)) continue;
            const command = try parseCommand(p.arena, c.arguments.items) orelse continue;
            p.sink.onProposal(p.sink.context, command);
        }
    }

    /// Call when the stream ends. `[DONE]` calls it too.
    pub fn finish(p: *StreamParser) Error!void {
        if (p.done) return;
        p.done = true;
        try p.reportUpTo(p.calls.items.len);
    }

    fn updateVisible(p: *StreamParser) Error!void {
        p.visible.clearRetainingCapacity();
        try appendVisible(p.arena, &p.visible, p.content.items);
        p.sink.onText(p.sink.context, p.visible.items);
    }

    /// The answer text, without thinking.
    pub fn answer(p: *const StreamParser) []const u8 {
        return std.mem.trim(u8, p.visible.items, " \t\r\n");
    }

    /// The tool calls, in a form that can go back into the message list.
    pub fn toolCalls(p: *const StreamParser) Allocator.Error![]const ToolCall {
        const out = try p.arena.alloc(ToolCall, p.calls.items.len);
        for (p.calls.items, out, 0..) |c, *o, i| {
            o.* = .{
                .id = if (c.id.items.len > 0) c.id.items else try std.fmt.allocPrint(p.arena, "call_{d}", .{i}),
                .name = c.name.items,
                .arguments = if (c.arguments.items.len > 0) c.arguments.items else "{}",
            };
        }
        return out;
    }
};

/// Reads the `command` argument of a `propose_command` call. Returns null
/// when the arguments are not usable.
pub fn parseCommand(arena: Allocator, arguments: []const u8) Allocator.Error!?[]const u8 {
    const Args = struct { command: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, arena, arguments, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // A command goes onto one prompt line, so line breaks become spaces and
    // control characters are dropped. That includes the C1 controls, which
    // a terminal can read as the start of an escape sequence.
    const clean = try text_mod.sanitize(arena, args.command, false);
    const command = std.mem.trim(u8, clean, " ");
    if (command.len == 0) return null;
    return command;
}

/// Appends `raw` to `out` without `<think>...</think>` blocks. With
/// `reasoning_format: hidden` there should be none. This is a second guard.
/// A block that is still open, or a tag that is still arriving, is hidden.
pub fn appendVisible(gpa: Allocator, out: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    const open = "<think>";
    const close = "</think>";
    var rest = raw;
    while (true) {
        const start = std.mem.indexOf(u8, rest, open) orelse {
            // Hide a partial `<think>` at the very end.
            var keep = rest.len;
            var n: usize = @min(open.len - 1, rest.len);
            while (n > 0) : (n -= 1) {
                if (std.mem.eql(u8, rest[rest.len - n ..], open[0..n])) {
                    keep = rest.len - n;
                    break;
                }
            }
            try out.appendSlice(gpa, rest[0..keep]);
            return;
        };
        try out.appendSlice(gpa, rest[0..start]);
        const after = rest[start + open.len ..];
        const end = std.mem.indexOf(u8, after, close) orelse return;
        rest = after[end + close.len ..];
    }
}

/// Sends a request body and feeds the streamed reply into a parser. `Client`
/// does it over HTTP. Tests put a fake in its place.
pub const Transport = struct {
    context: *anyopaque,
    streamFn: *const fn (context: *anyopaque, body: []const u8, parser: *StreamParser, failure: *[]const u8) Client.Error!void,

    /// On failure, `failure` holds a message for the user.
    pub fn stream(t: Transport, body: []const u8, parser: *StreamParser, failure: *[]const u8) Client.Error!void {
        return t.streamFn(t.context, body, parser, failure);
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    http: std.http.Client,
    url: []const u8,
    /// Null when there is no API key: local servers need none.
    authorization: ?[]const u8,

    pub const Error = error{
        /// The message is in `Reply.error_message`.
        ApiError,
        InvalidResponse,
        InvalidUrl,
    } || Allocator.Error || Io.Cancelable;

    /// `arena` must live as long as the client.
    pub fn init(
        arena: Allocator,
        gpa: Allocator,
        io: Io,
        base_url: []const u8,
        api_key: ?[]const u8,
    ) !Client {
        const client: Client = .{
            .gpa = gpa,
            .io = io,
            .http = .{ .allocator = gpa, .io = io },
            .url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{base_url}),
            .authorization = if (api_key) |key| try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) else null,
        };
        // The proxy variables (https_proxy and the like) are left alone on
        // purpose. With an HTTP proxy, std.http.Client in Zig 0.17 opens a
        // CONNECT tunnel and then sends the request through it without TLS.
        // That would put the API key on the wire in plain text.
        return client;
    }

    pub fn deinit(c: *Client) void {
        c.http.deinit();
    }

    pub fn transport(c: *Client) Transport {
        return .{ .context = c, .streamFn = streamOpaque };
    }

    fn streamOpaque(context: *anyopaque, body: []const u8, parser: *StreamParser, failure: *[]const u8) Error!void {
        const c: *Client = @ptrCast(@alignCast(context));
        return c.stream(body, parser, failure);
    }

    /// Sends `body` and feeds the streamed reply into `parser`. On failure,
    /// `failure` holds a message for the user, allocated in the parser's
    /// arena.
    pub fn stream(c: *Client, body: []const u8, parser: *StreamParser, failure: *[]const u8) Error!void {
        // A more exact cause than `ReadFailed`, when the connection has one.
        var detail: ?[]const u8 = null;
        // Whether the response head arrived: after it, a network error means
        // the connection was lost, not that the server could not be reached.
        var got_head = false;
        c.streamInner(body, parser, failure, &detail, &got_head) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            error.ApiError => {
                if (parser.error_message) |m| failure.* = m;
                return error.ApiError;
            },
            error.InvalidResponse => {
                failure.* = "the server sent a reply that sual does not understand";
                return error.InvalidResponse;
            },
            error.InvalidUrl => {
                failure.* = try std.fmt.allocPrint(parser.arena, "the URL {s} is not valid; check `base_url` in the config", .{c.url});
                return error.InvalidUrl;
            },
            else => {
                // Cancelling a request can surface as a read or write failure.
                try c.io.checkCancel();
                failure.* = try std.fmt.allocPrint(
                    parser.arena,
                    "network error: {s} {s} ({s})",
                    .{
                        if (got_head) "the connection was lost to" else "could not reach",
                        hostOf(c.url),
                        detail orelse @errorName(err),
                    },
                );
                return error.ApiError;
            },
        };
    }

    fn streamInner(
        c: *Client,
        body: []const u8,
        parser: *StreamParser,
        failure: *[]const u8,
        detail: *?[]const u8,
        got_head: *bool,
    ) !void {
        const uri = std.Uri.parse(c.url) catch return error.InvalidUrl;

        var req = try c.http.request(.POST, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = if (c.authorization) |a| .{ .override = a } else .omit,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
                .user_agent = .{ .override = "sual" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try req.connection.?.flush();

        var response = req.receiveHead(&.{}) catch |err| {
            if (err == error.ReadFailed) {
                if (req.connection) |connection| {
                    if (connection.getReadError()) |cause| detail.* = @errorName(cause);
                }
            }
            return err;
        };
        const status = response.head.status;
        got_head.* = true;

        const transfer_buffer = try c.gpa.alloc(u8, 256 * 1024);
        defer c.gpa.free(transfer_buffer);
        const reader = response.reader(transfer_buffer);

        if (status != .ok) {
            const text = reader.allocRemaining(c.gpa, .limited(64 * 1024)) catch "";
            defer c.gpa.free(text);
            failure.* = try describeHttpError(parser.arena, status, text);
            parser.error_message = failure.*;
            return error.ApiError;
        }

        var scratch_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch_state.deinit();
        while (reader.takeDelimiter('\n') catch |err| {
            if (err == error.ReadFailed) {
                if (response.bodyErr()) |cause| detail.* = @errorName(cause);
            }
            return err;
        }) |line| {
            _ = scratch_state.reset(.retain_capacity);
            try parser.feedLine(scratch_state.allocator(), line);
            if (parser.done) break;
        }
        if (!parser.saw_data) return error.InvalidResponse;
        try parser.finish();
    }
};

fn hostOf(url: []const u8) []const u8 {
    const start = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const rest = url[start..];
    const end = std.mem.indexOfAny(u8, rest, "/:") orelse rest.len;
    return rest[0..end];
}

const ApiError = struct {
    message: []const u8 = "",
    code: ?[]const u8 = null,
};

/// Builds the message for a reply whose status is not 200.
pub fn describeHttpError(arena: Allocator, status: std.http.Status, body: []const u8) Allocator.Error![]const u8 {
    const Body = struct { @"error": ?ApiError = null };
    const detail: ApiError = blk: {
        const parsed = std.json.parseFromSliceLeaky(Body, arena, body, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk .{},
        };
        break :blk parsed.@"error" orelse .{};
    };
    const code = detail.code orelse "";
    const raw_message = if (detail.message.len > 0) detail.message else status.phrase() orelse "no details";
    // The message is followed by more text, so drop its own final period.
    const message = std.mem.trimEnd(u8, raw_message, ". ");
    const n = @backingInt(status);

    if (n == 401 or n == 403) {
        return std.fmt.allocPrint(arena, "the API key was rejected ({d}): {s}", .{ n, message });
    }
    if (n == 429) {
        return std.fmt.allocPrint(arena, "rate limit reached (429): {s}", .{message});
    }
    if (n == 404 or std.mem.eql(u8, code, "model_not_found") or std.mem.eql(u8, code, "model_decommissioned")) {
        return std.fmt.allocPrint(arena, "the model was not found ({d}): {s}. Check `model` in the config", .{ n, message });
    }
    return std.fmt.allocPrint(arena, "the server answered {d}: {s}", .{ n, message });
}

const testing = std.testing;

const TestSink = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    proposals: std.ArrayList([]const u8) = .empty,

    fn sink(t: *TestSink) Sink {
        return .{ .context = t, .onText = onText, .onProposal = onProposal };
    }
    fn onText(context: *anyopaque, text: []const u8) void {
        const t: *TestSink = @ptrCast(@alignCast(context));
        t.text.clearRetainingCapacity();
        t.text.appendSlice(t.gpa, text) catch @panic("OOM");
    }
    fn onProposal(context: *anyopaque, command: []const u8) void {
        const t: *TestSink = @ptrCast(@alignCast(context));
        t.proposals.append(t.gpa, command) catch @panic("OOM");
    }
};

fn feedAll(p: *StreamParser, scratch: Allocator, body: []const u8) !void {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| try p.feedLine(scratch, line);
    try p.finish();
}

test "request body" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const messages = [_]Message{
        .{ .role = .system, .content = "be brief" },
        .{ .role = .user, .content = "say \"hi\"\n" },
        .{ .role = .assistant, .content = "", .tool_calls = &.{
            .{ .id = "c1", .name = tool_name, .arguments = "{\"command\":\"ls\"}" },
        } },
        .{ .role = .tool, .content = "shown", .tool_call_id = "c1" },
    };
    try writeRequest(&out.writer, .{ .model = "m", .effort = "low", .with_tool = true }, &messages);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("m", root.get("model").?.string);
    try testing.expect(root.get("stream").?.bool);
    try testing.expectEqualStrings("low", root.get("reasoning_effort").?.string);
    try testing.expectEqualStrings("hidden", root.get("reasoning_format").?.string);
    const msgs = root.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 4), msgs.len);
    try testing.expectEqualStrings("say \"hi\"\n", msgs[1].object.get("content").?.string);
    const call = msgs[2].object.get("tool_calls").?.array.items[0].object;
    try testing.expectEqualStrings("c1", call.get("id").?.string);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", call.get("function").?.object.get("arguments").?.string);
    try testing.expectEqualStrings("c1", msgs[3].object.get("tool_call_id").?.string);
    const tools = root.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings(tool_name, tools[0].object.get("function").?.object.get("name").?.string);
}

test "request body without the tool" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeRequest(&out.writer, .{ .model = "m", .effort = "none", .with_tool = false }, &.{
        .{ .role = .user, .content = "q" },
    });
    try testing.expect(std.mem.indexOf(u8, out.written(), "tools") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), tool_name) == null);
}

test "request body: how each provider is asked for a thinking effort" {
    const Case = struct { style: ThinkingStyle, effort: ?[]const u8, json: []const u8 };
    const cases = [_]Case{
        .{ .style = .groq, .effort = "low", .json = "\"reasoning_effort\":\"low\",\"reasoning_format\":\"hidden\"," },
        .{ .style = .reasoning_effort, .effort = "none", .json = "\"reasoning_effort\":\"none\"," },
        .{ .style = .openrouter, .effort = "high", .json = "\"reasoning\":{\"effort\":\"high\",\"exclude\":true}," },
    };
    for (cases) |c| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeRequest(&out.writer, .{ .model = "m", .effort = c.effort, .thinking_style = c.style, .with_tool = false }, &.{
            .{ .role = .user, .content = "q" },
        });
        try testing.expect(std.mem.indexOf(u8, out.written(), c.json) != null);
    }
    // No effort, or a provider without the field: nothing about thinking.
    const omitted = [_]Case{
        .{ .style = .groq, .effort = null, .json = "" },
        .{ .style = .openrouter, .effort = null, .json = "" },
        .{ .style = .none, .effort = "high", .json = "" },
    };
    for (omitted) |c| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeRequest(&out.writer, .{ .model = "m", .effort = c.effort, .thinking_style = c.style, .with_tool = false }, &.{
            .{ .role = .user, .content = "q" },
        });
        try testing.expect(std.mem.indexOf(u8, out.written(), "reasoning") == null);
    }
}

test "request body: an assistant turn with only tool calls has null content" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeRequest(&out.writer, .{ .model = "m", .effort = null, .with_tool = true }, &.{
        .{ .role = .assistant, .content = "", .tool_calls = &.{.{ .id = "c1", .name = tool_name, .arguments = "{}" }} },
        .{ .role = .assistant, .content = "text", .tool_calls = &.{.{ .id = "c2", .name = tool_name, .arguments = "{}" }} },
        .{ .role = .assistant, .content = "" },
    });
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    try testing.expect(msgs[0].object.get("content").? == .null);
    try testing.expectEqualStrings("text", msgs[1].object.get("content").?.string);
    try testing.expectEqualStrings("", msgs[2].object.get("content").?.string);
}

test "stream with text and two proposals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };

    try feedAll(&p, arena,
        \\data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}
        \\
        \\: a comment
        \\data: {"choices":[{"delta":{"content":"Use du"}}]}
        \\data: {"choices":[{"delta":{"content":" and sort."}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"propose_command","arguments":""}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"comm"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"and\":\"du -ah . | sort -rh | head\"}"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"propose_command","arguments":"{\"command\":\"ls -lS\"}"}}]}}]}
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"total_tokens":5}}
        \\data: [DONE]
    );
    try testing.expectEqualStrings("Use du and sort.", p.answer());
    try testing.expectEqualStrings("Use du and sort.", ts.text.items);
    try testing.expectEqual(@as(usize, 2), ts.proposals.items.len);
    try testing.expectEqualStrings("du -ah . | sort -rh | head", ts.proposals.items[0]);
    try testing.expectEqualStrings("ls -lS", ts.proposals.items[1]);
    const calls = try p.toolCalls();
    try testing.expectEqual(@as(usize, 2), calls.len);
    try testing.expectEqualStrings("call_a", calls[0].id);
    try testing.expectEqualStrings("{\"command\":\"ls -lS\"}", calls[1].arguments);
}

test "the first proposal is reported when the second one starts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };
    try p.feedLine(arena,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"propose_command","arguments":"{\"command\":\"pwd\"}"}}]}}]}
    );
    try testing.expectEqual(@as(usize, 0), ts.proposals.items.len);
    try p.feedLine(arena,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"propose_command","arguments":"{\"command\":"}}]}}]}
    );
    try testing.expectEqual(@as(usize, 1), ts.proposals.items.len);
    // The stream ends early. The broken second call is dropped.
    try p.finish();
    try testing.expectEqual(@as(usize, 1), ts.proposals.items.len);
}

test "unknown tools and empty commands are not proposals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };
    try feedAll(&p, arena,
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"run_command","arguments":"{\"command\":\"rm -rf /\"}"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"propose_command","arguments":"{\"command\":\"  \"}"}}]}}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":2,"id":"c","function":{"name":"propose_command","arguments":"{\"command\":\"echo a\\necho b\"}"}}]}}]}
    );
    try testing.expectEqual(@as(usize, 1), ts.proposals.items.len);
    try testing.expectEqualStrings("echo a echo b", ts.proposals.items[0]);
}

test "an error object in the stream" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };
    try testing.expectError(error.ApiError, p.feedLine(arena,
        \\data: {"error":{"message":"overloaded","type":"server_error"}}
    ));
    try testing.expectEqualStrings("overloaded", p.error_message.?);
    try testing.expectError(error.InvalidResponse, p.feedLine(arena, "data: {not json"));
}

test "thinking is hidden" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },
        .{ "<think>hmm</think>answer", "answer" },
        .{ "a<think>hmm</think>b<think>x</think>c", "abc" },
        .{ "<think>still going", "" },
        .{ "answer <thi", "answer " },
        .{ "a < b", "a < b" },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try appendVisible(testing.allocator, &out, case[0]);
        try testing.expectEqualStrings(case[1], out.items);
    }
}

test "http errors are described" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad_key = try describeHttpError(arena, .unauthorized,
        \\{"error":{"message":"Invalid API Key","type":"invalid_request_error","code":"invalid_api_key"}}
    );
    try testing.expectEqualStrings("the API key was rejected (401): Invalid API Key", bad_key);
    const limit = try describeHttpError(arena, .too_many_requests, "{\"error\":{\"message\":\"slow down\"}}");
    try testing.expect(std.mem.startsWith(u8, limit, "rate limit reached (429): slow down"));
    const model = try describeHttpError(arena, .not_found,
        \\{"error":{"message":"The model `x` does not exist.","code":"model_not_found"}}
    );
    try testing.expectEqualStrings("the model was not found (404): The model `x` does not exist. Check `model` in the config", model);
    const other = try describeHttpError(arena, .internal_server_error, "<html>oops</html>");
    try testing.expectEqualStrings("the server answered 500: Internal Server Error", other);
}

test "host of a url" {
    try testing.expectEqualStrings("api.groq.com", hostOf("https://api.groq.com/openai/v1/chat/completions"));
    try testing.expectEqualStrings("127.0.0.1", hostOf("http://127.0.0.1:8080/v1"));
}

test "only data lines count as an event stream" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };
    try p.feedLine(arena, "<html><body>Login</body></html>");
    try p.feedLine(arena, ": a comment");
    try p.feedLine(arena, "data:");
    try testing.expect(!p.saw_data);
    try p.feedLine(arena, "data: {\"choices\":[]}");
    try testing.expect(p.saw_data);
}

test "an invalid URL is reported before anything is sent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var client: Client = try .init(arena, testing.allocator, testing.io, "not a url", "key");
    defer client.deinit();
    var ts: TestSink = .{ .gpa = arena };
    var p: StreamParser = .{ .arena = arena, .sink = ts.sink() };
    var failure: []const u8 = "";
    try testing.expectError(error.InvalidUrl, client.stream("{}", &p, &failure));
    try testing.expectEqualStrings("the URL not a url/chat/completions is not valid; check `base_url` in the config", failure);
}

fn writeAndParse(gpa: Allocator) !void {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // The allocating writer reports a failed allocation as WriteFailed. The
    // session maps it back, as here.
    writeRequest(&out.writer, .{ .model = "m", .effort = "low", .with_tool = true }, &.{
        .{ .role = .user, .content = "q" },
    }) catch return error.OutOfMemory;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // The sink is the caller's, not under test: it gets memory that never fails.
    var sink_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer sink_arena.deinit();
    var ts: TestSink = .{ .gpa = sink_arena.allocator() };
    var p: StreamParser = .{ .arena = arena_state.allocator(), .sink = ts.sink() };
    try p.feedLine(arena_state.allocator(),
        \\data: {"choices":[{"delta":{"content":"a","tool_calls":[{"index":0,"id":"c","function":{"name":"propose_command","arguments":"{\"command\":\"ls\"}"}}]}}]}
    );
    try p.finish();
    _ = try p.toolCalls();
}

test "no leaks when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, writeAndParse, .{});
}
