//! sual: quick LLM help for terminal work.
//!
//! sual is a helper, not an agent. The model can only propose commands.
//! The user picks one, and it lands on the user's own prompt line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const build_options = @import("build_options");

const chat = @import("chat.zig");
const config_mod = @import("config.zig");
const prompt = @import("prompt.zig");
const redact = @import("redact.zig");
const session_mod = @import("session.zig");
const text = @import("text.zig");
const trim = @import("trim.zig");
const tty_mod = @import("tty.zig");
const ui_mod = @import("ui.zig");

const init_bash = @embedFile("init.bash");

/// Set by the shell integration. They tell sual that a chosen command can
/// be placed on the prompt line of the shell with this process ID.
const shell_pid_env = "SUAL_SHELL_PID";
const state_dir_env = "SUAL_STATE_DIR";
/// Set by the key binding for this call only: the previous command line,
/// as `history 1` prints it, and its exit status.
const last_command_env = "SUAL_LAST_COMMAND";
const last_status_env = "SUAL_LAST_STATUS";

const usage =
    \\sual - quick LLM help for terminal work
    \\
    \\Usage:
    \\  sual [question]            ask a question
    \\  command | sual [question]  ask about the output of a command
    \\  sual init bash             print the bash integration
    \\  sual --help
    \\  sual --version
    \\
    \\Set up the key binding (Ctrl+G) and proposed commands with this line
    \\in ~/.bashrc:
    \\
    \\  eval "$(sual init bash)"
    \\
    \\Settings are in ~/.config/sual/config, written with the defaults on the
    \\first run: Qwen 3.8 27B on Groq. Set `provider` and `model` there to use
    \\another provider or model. The API key is read from the provider's
    \\variable (GROQ_API_KEY for Groq), or from `api_key = ...` in the file.
    \\The environment variable wins.
    \\
;

/// Give the terminal back before a panic message is printed.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    tty_mod.restoreForPanic();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const Command = union(enum) {
    help,
    version,
    init_bash,
    ask: Ask,

    const Ask = struct {
        question: []const u8,
        /// Called from the key binding. The chosen command goes to stdout.
        widget: bool,
    };
};

const ArgError = error{ UnknownOption, UnsupportedShell } || Allocator.Error;

/// `args` does not include the program name.
fn parseArgs(arena: Allocator, args: []const []const u8, bad: *[]const u8) ArgError!Command {
    var widget = false;
    var words: std.ArrayList([]const u8) = .empty;
    var options_done = false;

    for (args) |arg| {
        if (!options_done and arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--")) {
                options_done = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return .help;
            } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
                return .version;
            } else if (std.mem.eql(u8, arg, "--widget")) {
                widget = true;
            } else {
                bad.* = arg;
                return error.UnknownOption;
            }
            continue;
        }
        try words.append(arena, arg);
    }

    if (!options_done and !widget and words.items.len >= 1 and std.mem.eql(u8, words.items[0], "init")) {
        if (words.items.len == 2 and std.mem.eql(u8, words.items[1], "bash")) return .init_bash;
        if (words.items.len <= 2) {
            bad.* = if (words.items.len == 2) words.items[1] else "";
            return error.UnsupportedShell;
        }
    }

    const question = try std.mem.join(arena, " ", words.items);
    return .{ .ask = .{ .question = std.mem.trim(u8, question, " \t\r\n"), .widget = widget } };
}

fn writeFd(fd: posix.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR, .AGAIN => continue,
            else => return,
        }
    }
}

fn out(bytes: []const u8) void {
    writeFd(1, bytes);
}

fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) u8 {
    const message = std.fmt.allocPrint(arena, "sual: " ++ fmt ++ "\n", args) catch "sual: out of memory\n";
    writeFd(2, message);
    return 1;
}

/// Colors are off when `NO_COLOR` is set, or the terminal has none.
fn wantsColor(env: *const std.process.Environ.Map) bool {
    if (env.get("NO_COLOR")) |v| {
        if (v.len > 0) return false;
    }
    if (env.get("TERM")) |term| {
        if (std.mem.eql(u8, term, "dumb")) return false;
    }
    return true;
}

/// Whether the locale says that the terminal shows UTF-8.
fn wantsUnicode(env: *const std.process.Environ.Map) bool {
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const value = env.get(name) orelse continue;
        if (value.len == 0) continue;
        return std.ascii.findIgnoreCase(value, "utf-8") != null or
            std.ascii.findIgnoreCase(value, "utf8") != null;
    }
    return false;
}

fn isTty(fd: posix.fd_t) bool {
    _ = posix.tcgetattr(fd) catch return false;
    return true;
}

/// Loads the config file, then the environment on top of it. `warning` is
/// set when the file holds the API key and other users can read it. When
/// there is no file, the default one is written, and `created` is set.
fn loadConfig(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    path: ?[]const u8,
    warning: *?[]const u8,
    created: *bool,
) !config_mod.Config {
    var config: config_mod.Config = .{};
    if (path) |p| {
        if (Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1024 * 1024))) |contents| {
            var diag: config_mod.Diagnostic = .{};
            config_mod.parse(arena, &config, contents, &diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidConfig => {
                    _ = fail(arena, "{s}:{d}: {s}", .{ p, diag.line, diag.message });
                    return error.Reported;
                },
            };
            if (config.api_key != null) {
                if (Io.Dir.cwd().statFile(io, p, .{})) |stat| {
                    const mode = stat.permissions.toMode();
                    if (mode & 0o044 != 0) {
                        warning.* = try std.fmt.allocPrint(
                            arena,
                            "other users can read the API key in {s}. Fix it with: chmod 600 {s}",
                            .{ p, p },
                        );
                    }
                } else |_| {}
            }
        } else |err| switch (err) {
            error.FileNotFound => created.* = writeDefaultConfig(io, p),
            else => {
                _ = fail(arena, "cannot read {s}: {s}", .{ p, @errorName(err) });
                return error.Reported;
            },
        }
    }
    var message: []const u8 = "";
    config_mod.resolve(arena, &config, env, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfig => {
            _ = fail(arena, "{s}: {s}", .{ path orelse "config", message });
            return error.Reported;
        },
    };
    return config;
}

/// Writes the default config file, and its directory if needed. The file
/// is private, since the user may put the API key in it. Returns whether
/// the file was written. A failure is not an error: the defaults apply.
fn writeDefaultConfig(io: Io, path: []const u8) bool {
    const dir = std.fs.path.dirname(path) orelse return false;
    _ = Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700)) catch return false;
    Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = config_mod.default_file,
        // Never overwrite a file that appeared in the meantime.
        .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
    }) catch return false;
    return true;
}

/// Reads all of stdin through the trimmer. The text is copied into `arena`.
fn readPiped(arena: Allocator, gpa: Allocator, keep: usize, max_bytes: usize) !prompt.Piped {
    var trimmer: trim.Trimmer = try .init(gpa, keep, max_bytes);
    defer trimmer.deinit();
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(0, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => break,
        }
        if (rc == 0) break;
        try trimmer.feed(buf[0..rc]);
    }
    const result = try trimmer.finish();
    defer gpa.free(result.text);
    return .{
        .text = try arena.dupe(u8, result.text),
        .total_lines = result.total_lines,
        .removed_lines = result.removed_lines,
        .redacted = result.redacted,
    };
}

/// Where the shell integration keeps its files for this shell.
const Hooks = struct {
    shell_pid: linux.pid_t,
    dir: [:0]const u8,
    pending_path: [:0]const u8,
    command_line_path: []const u8,

    fn detect(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?Hooks {
        const pid = env.get(shell_pid_env) orelse return null;
        const dir = env.get(state_dir_env) orelse return null;
        if (pid.len == 0 or dir.len == 0 or dir[0] != '/') return null;
        for (pid) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        const shell_pid = std.fmt.parseInt(linux.pid_t, pid, 10) catch return null;
        return .{
            .shell_pid = shell_pid,
            .dir = try std.fmt.allocPrintSentinel(arena, "{s}", .{dir}, 0),
            .pending_path = try std.fmt.allocPrintSentinel(arena, "{s}/pending.{s}", .{ dir, pid }, 0),
            .command_line_path = try std.fmt.allocPrint(arena, "{s}/cmdline.{s}", .{ dir, pid }),
        };
    }

    /// False when the variables were inherited from another shell. A tmux
    /// pane, a pane of another multiplexer, or a nested shell that did not
    /// load the integration still carries the variables of the shell that
    /// started it. That shell is not waiting for a command from this
    /// terminal, so a pick saved for it would be lost, or would show up on
    /// the wrong prompt.
    fn shellIsOurs(h: Hooks) bool {
        var pid = linux.getppid();
        var steps: usize = 0;
        while (steps < 256) : (steps += 1) {
            if (pid == h.shell_pid) return true;
            if (pid <= 1) return false;
            // Without /proc there is nothing to check. Trust the variables.
            pid = parentOf(pid) orelse return steps == 0;
        }
        return false;
    }

    /// What the `PS0` hook recorded when the command line that runs sual
    /// started.
    fn record(h: Hooks, arena: Allocator, io: Io) Allocator.Error!Record {
        const raw = Io.Dir.cwd().readFileAlloc(io, h.command_line_path, arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
        return parseRecord(arena, raw);
    }

    /// Saves the chosen command for the `PROMPT_COMMAND` hook.
    fn savePending(h: Hooks, command: []const u8) bool {
        var rc = h.openPending();
        if (linux.errno(rc) == .NOENT) {
            // The directory is gone. A runtime directory is removed at
            // logout, and a shell in tmux lives on. Only a directory made
            // here is used: one that somebody else made in between is not.
            if (linux.errno(linux.mkdir(h.dir, 0o700)) != .SUCCESS) return false;
            rc = h.openPending();
        }
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: posix.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        writeFd(fd, command);
        writeFd(fd, "\n");
        return true;
    }

    fn openPending(h: Hooks) usize {
        return linux.open(h.pending_path, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
    }
};

/// The `PS0` hook writes `#sual STATUS PREVIOUS_SAVED CURRENT_SAVED` on the
/// first line, then the output of `history 2`. STATUS is the exit status of the
/// previous command, or `-`. The two flags say whether the previous command
/// line and the running one were saved to history. Only when both were is
/// the first entry of `history 2` the previous command.
const Record = struct {
    status: ?u8 = null,
    previous: ?[]const u8 = null,
    current: ?[]const u8 = null,
};

fn parseRecord(arena: Allocator, raw: []const u8) Allocator.Error!Record {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    var status: ?u8 = null;
    // Without the flags, as from an older integration, the previous
    // command cannot be checked, so it is not used.
    var previous_saved = false;
    var entries: std.ArrayList(std.ArrayList(u8)) = .empty;

    var first = true;
    while (lines.next()) |line| {
        defer first = false;
        if (first and std.mem.startsWith(u8, line, "#sual ")) {
            var fields = std.mem.tokenizeAny(u8, line["#sual ".len..], " \t\r");
            const status_text = fields.next() orelse "-";
            const previous_flag = fields.next() orelse continue;
            const current_flag = fields.next() orelse continue;
            // The running line is not in history: `history 2` shows older
            // lines, and none of them can be trusted.
            if (!std.mem.eql(u8, current_flag, "1")) return .{};
            previous_saved = std.mem.eql(u8, previous_flag, "1");
            status = std.fmt.parseInt(u8, status_text, 10) catch null;
            continue;
        }
        // The previous build wrote the status alone on the first line.
        if (first and !isHistoryEntry(line)) continue;
        if (isHistoryEntry(line) or entries.items.len == 0) {
            try entries.append(arena, .empty);
            try entries.items[entries.items.len - 1].appendSlice(arena, stripHistoryNumber(line));
        } else {
            // A command line with several lines.
            const entry = &entries.items[entries.items.len - 1];
            try entry.append(arena, '\n');
            try entry.appendSlice(arena, line);
        }
    }
    if (entries.items.len == 0) return .{};
    const current = entries.items[entries.items.len - 1].items;
    // With some history settings, `history` leaves out the line that runs
    // sual. Then the record cannot be matched to it. That line names sual.
    if (std.mem.indexOf(u8, current, "sual") == null) return .{};
    const previous = if (previous_saved and entries.items.len >= 2) entries.items[entries.items.len - 2].items else null;
    return .{
        .status = if (previous != null) status else null,
        .previous = previous,
        .current = try text.sanitize(arena, current, true),
    };
}

/// `history` prints each entry as `  123  command` or `  123* command`.
fn isHistoryEntry(line: []const u8) bool {
    const s = std.mem.trimStart(u8, line, " ");
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return false;
    if (i < s.len and s[i] == '*') i += 1;
    return i < s.len and s[i] == ' ';
}

/// The working directory, with the home directory written as `~`.
fn currentDir(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    var buf: [4096]u8 = undefined;
    const rc = linux.getcwd(&buf, buf.len);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
    const dir = std.mem.sliceTo(buf[0..rc], 0);
    if (env.get("HOME")) |home| {
        const h = std.mem.trimEnd(u8, home, "/");
        if (h.len > 0 and std.mem.startsWith(u8, dir, h) and (dir.len == h.len or dir[h.len] == '/')) {
            return try text.sanitize(arena, try std.fmt.allocPrint(arena, "~{s}", .{dir[h.len..]}), false);
        }
    }
    return try text.sanitize(arena, dir, false);
}

/// `PRETTY_NAME` from `/etc/os-release`, such as "Ubuntu 24.04 LTS".
fn distroName(arena: Allocator, io: Io) Allocator.Error!?[]const u8 {
    const contents = Io.Dir.cwd().readFileAlloc(io, "/etc/os-release", arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parseOsRelease(arena, contents);
}

fn parseOsRelease(arena: Allocator, contents: []const u8) Allocator.Error!?[]const u8 {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const prefix = "PRETTY_NAME=";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const value = std.mem.trim(u8, std.mem.trim(u8, line[prefix.len..], " \t\r"), "\"'");
        if (value.len == 0) return null;
        return try text.sanitize(arena, value, false);
    }
    return null;
}

/// The parent of process `pid`, from `/proc/<pid>/stat`.
fn parentOf(pid: linux.pid_t) ?linux.pid_t {
    var path_buf: [40]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [512]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return parseStatParent(buf[0..n]);
}

/// The line is `pid (name) state ppid ...`. The name can hold spaces and
/// parentheses, so the fields are counted from the last `)`.
fn parseStatParent(stat: []const u8) ?linux.pid_t {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    _ = fields.next() orelse return null;
    const ppid = fields.next() orelse return null;
    return std.fmt.parseInt(linux.pid_t, ppid, 10) catch null;
}

const stale_hooks_note =
    \\sual: no commands were proposed, because this shell has not loaded the
    \\sual integration. It only inherited the settings of another shell.
    \\Run `eval "$(sual init bash)"` here. A login shell, such as a new tmux
    \\pane, reads ~/.bash_profile and not ~/.bashrc, so put the line where
    \\this shell reads it.
    \\
;

/// `history 1` prints `  123  command` or `  123* command`.
fn stripHistoryNumber(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return s;
    s = s[i..];
    if (s.len > 0 and s[0] == '*') s = s[1..];
    return std.mem.trimStart(u8, s, " \t");
}

/// The answer goes to stdout as it streams. Used when there is no terminal.
const PlainSink = struct {
    printed: usize = 0,

    fn sink(p: *PlainSink) chat.Sink {
        return .{ .context = p, .onText = onText, .onProposal = onProposal };
    }
    fn onText(context: *anyopaque, visible: []const u8) void {
        const p: *PlainSink = @ptrCast(@alignCast(context));
        if (visible.len > p.printed) {
            out(visible[p.printed..]);
            p.printed = visible.len;
        }
    }
    fn onProposal(_: *anyopaque, _: []const u8) void {}
};

fn runPlain(
    arena: Allocator,
    client: *chat.Client,
    options: chat.RequestOptions,
    system: []const u8,
    first_message: []const u8,
) !u8 {
    const messages = [_]chat.Message{
        .{ .role = .system, .content = system },
        .{ .role = .user, .content = first_message },
    };
    var body: Io.Writer.Allocating = .init(arena);
    try chat.writeRequest(&body.writer, options, &messages);

    var plain: PlainSink = .{};
    var parser: chat.StreamParser = .{ .arena = arena, .sink = plain.sink() };
    var failure: []const u8 = "the request failed";
    client.stream(body.written(), &parser, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (plain.printed > 0) out("\n");
            return fail(arena, "{s}", .{failure});
        },
    };
    out("\n");
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    const argv = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, argv.len -| 1);
    for (args, 0..) |*a, i| a.* = argv[i + 1];

    var bad: []const u8 = "";
    const command = parseArgs(arena, args, &bad) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownOption => return fail(arena, "unknown option `{s}`. Try `sual --help`", .{bad}),
        error.UnsupportedShell => return fail(arena, "`sual init` supports only bash. Use `sual init bash`", .{}),
    };

    const ask = switch (command) {
        .help => {
            out(usage);
            return 0;
        },
        .version => {
            out("sual " ++ build_options.version ++ "\n");
            return 0;
        },
        .init_bash => {
            out(init_bash);
            return 0;
        },
        .ask => |a| a,
    };

    // Short notes for the user, shown in the box, or on stderr when there
    // is no terminal.
    var notices: std.ArrayList([]const u8) = .empty;

    const config_path = try config_mod.filePath(arena, env);
    var config_warning: ?[]const u8 = null;
    var config_created = false;
    const config = loadConfig(arena, io, env, config_path, &config_warning, &config_created) catch |err| switch (err) {
        error.Reported => return 1,
        else => |e| return e,
    };
    // The path comes from the environment, so it is cleaned for display.
    if (config_warning) |w| try notices.append(arena, try text.sanitize(arena, w, false));
    if (config_created) {
        const note = try std.fmt.allocPrint(arena, "wrote the default config to {s}", .{config_path.?});
        try notices.append(arena, try text.sanitize(arena, note, false));
    }
    if (config.api_key == null and config.provider.needs_key) {
        // The first run of all usually ends here: say where the file is.
        if (config_created) _ = fail(arena, "{s}", .{notices.items[notices.items.len - 1]});
        return fail(arena, "{s}", .{try config_mod.missingKeyHint(arena, config.provider, config_path orelse "~/.config/sual/config")});
    }

    // Anything on stdin that is not a terminal is output to show the model.
    const piped: ?prompt.Piped = if (isTty(0)) null else try readPiped(arena, init.gpa, config.pipe_lines, config.pipe_bytes);
    const has_piped = piped != null and piped.?.text.len > 0;
    // Secrets in the command lines that are sent along count too.
    var redacted: usize = if (piped) |p| p.redacted else 0;

    // Proposals are shown only when a chosen command can be placed on the
    // prompt line: from the key binding, or through the shell hooks.
    var hooks = try Hooks.detect(arena, env);
    var stale_hooks = false;
    if (hooks) |h| {
        if (!h.shellIsOurs()) {
            hooks = null;
            stale_hooks = !ask.widget;
        }
    }
    const can_propose = ask.widget or hooks != null;

    // What the hooks recorded. The key binding passes the previous command
    // itself, because no command line runs sual then.
    var rec: Record = .{};
    if (ask.widget) {
        if (env.get(last_command_env)) |line| {
            const stripped = stripHistoryNumber(line);
            if (stripped.len > 0) rec.previous = stripped;
        }
        if (env.get(last_status_env)) |status| rec.status = std.fmt.parseInt(u8, status, 10) catch null;
    } else if (hooks) |h| {
        if (has_piped or config.context) rec = try h.record(arena, io);
    }
    const command_line = if (has_piped and rec.current != null) try redact.text(arena, rec.current.?, &redacted) else null;

    const context: ?prompt.Context = if (config.context) .{
        .cwd = try currentDir(arena, env),
        .distro = try distroName(arena, io),
        .last_command = if (rec.previous) |line| try redact.text(arena, try text.sanitize(arena, line, true), &redacted) else null,
        .last_status = if (rec.previous != null) rec.status else null,
    } else null;

    var client: chat.Client = try .init(arena, init.gpa, io, config.base_url, config.api_key);
    defer client.deinit();

    var tty = tty_mod.Tty.open() catch {
        // The key binding puts stdout on the prompt line. An answer is not
        // a command, so it must not go there.
        if (ask.widget) return fail(arena, "no terminal to draw on", .{});
        // No terminal: print the answer and leave.
        if (ask.question.len == 0) return fail(arena, "no terminal to ask on. Pass the question as an argument", .{});
        const question = try redact.text(arena, ask.question, &redacted);
        if (redacted > 0) try notices.append(arena, try ui_mod.redactedNotice(arena, redacted));
        for (notices.items) |notice| _ = fail(arena, "{s}", .{notice});
        const first = try prompt.firstUserMessage(arena, question, piped, command_line);
        return runPlain(arena, &client, config.requestOptions(false), try prompt.system(arena, false, context), first);
    };
    defer tty.close();

    var session: session_mod.Session = try .init(arena, io, client.transport(), config.requestOptions(can_propose), try prompt.system(arena, can_propose, context));
    session.piped = piped;
    session.redacted = redacted;
    session.command_line = command_line;

    tty.enterRaw() catch return fail(arena, "cannot use the terminal", .{});
    var ui: ui_mod.Ui = .init(arena, init.gpa, &tty, &session, .{
        .answer_lines = config.answer_lines,
        .look = .{ .color = wantsColor(env), .unicode = wantsUnicode(env) },
        .notices = notices.items,
    });
    defer ui.deinit();

    const outcome = try ui.run(if (ask.question.len > 0) ask.question else null);
    tty.restore();
    if (stale_hooks) writeFd(2, stale_hooks_note);

    switch (outcome) {
        .quit => {},
        .picked => |chosen| {
            if (ask.widget) {
                // The key binding puts stdout on the prompt line.
                out(chosen);
                out("\n");
            } else if (hooks) |h| {
                if (!h.savePending(chosen)) {
                    return fail(arena, "cannot save the command to {s}", .{h.pending_path});
                }
            }
        },
    }
    return 0;
}

test {
    _ = chat;
    _ = config_mod;
    _ = prompt;
    _ = session_mod;
    _ = text;
    _ = trim;
    _ = redact;
    _ = tty_mod;
    _ = ui_mod;
}

const testing = std.testing;

fn parseTest(arena: Allocator, args: []const []const u8) !Command {
    var bad: []const u8 = "";
    return parseArgs(arena, args, &bad);
}

test "arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try parseTest(arena, &.{"--help"}) == .help);
    try testing.expect(try parseTest(arena, &.{"-V"}) == .version);
    try testing.expect(try parseTest(arena, &.{ "init", "bash" }) == .init_bash);
    try testing.expectError(error.UnsupportedShell, parseTest(arena, &.{ "init", "zsh" }));
    try testing.expectError(error.UnsupportedShell, parseTest(arena, &.{"init"}));
    try testing.expectError(error.UnknownOption, parseTest(arena, &.{"--nope"}));

    const plain = try parseTest(arena, &.{ "how", "do I", "exit vim" });
    try testing.expectEqualStrings("how do I exit vim", plain.ask.question);
    try testing.expect(!plain.ask.widget);

    const none = try parseTest(arena, &.{});
    try testing.expectEqualStrings("", none.ask.question);

    // The key binding passes the prompt line after `--`, whatever it holds.
    const widget = try parseTest(arena, &.{ "--widget", "--", "--help" });
    try testing.expect(widget.ask.widget);
    try testing.expectEqualStrings("--help", widget.ask.question);
    const init_text = try parseTest(arena, &.{ "--widget", "--", "init bash" });
    try testing.expectEqualStrings("init bash", init_text.ask.question);
    const empty = try parseTest(arena, &.{ "--widget", "--", "" });
    try testing.expectEqualStrings("", empty.ask.question);

    // A longer question that starts with "init" is a question.
    const long = try parseTest(arena, &.{ "init", "a", "git repo" });
    try testing.expectEqualStrings("init a git repo", long.ask.question);
}

test "parent process from /proc stat" {
    try testing.expectEqual(@as(?linux.pid_t, 77), parseStatParent("1234 (bash) S 77 1234 77 34816 ..."));
    try testing.expectEqual(@as(?linux.pid_t, 5), parseStatParent("9 (a) b) c) R 5 9"));
    try testing.expectEqual(@as(?linux.pid_t, null), parseStatParent("9 (bash"));
    try testing.expectEqual(@as(?linux.pid_t, null), parseStatParent("9 (bash) S"));
    // This test's own parent is found through the real /proc.
    try testing.expectEqual(@as(?linux.pid_t, linux.getppid()), parentOf(linux.getpid()));
}

test "the look follows the environment" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expect(wantsColor(&env));
    try testing.expect(!wantsUnicode(&env));

    try env.put("LANG", "en_US.UTF-8");
    try testing.expect(wantsUnicode(&env));
    try env.put("LC_ALL", "C");
    try testing.expect(!wantsUnicode(&env));
    try env.put("LC_ALL", "C.utf8");
    try testing.expect(wantsUnicode(&env));

    try env.put("TERM", "dumb");
    try testing.expect(!wantsColor(&env));
    try env.put("TERM", "xterm");
    try env.put("NO_COLOR", "1");
    try testing.expect(!wantsColor(&env));
}

test "history number is stripped" {
    try testing.expectEqualStrings("make 2>&1 | sual why", stripHistoryNumber("  501  make 2>&1 | sual why\n"));
    try testing.expectEqualStrings("ls | sual", stripHistoryNumber("   12* ls | sual"));
    try testing.expectEqualStrings("ls | sual", stripHistoryNumber("ls | sual"));
    try testing.expectEqualStrings("", stripHistoryNumber(" \n"));
}

test "the hooks' record" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try parseRecord(arena, "#sual 2 1 1\n  500  make test\n  501  make 2>&1 | sual why\n");
    try testing.expectEqual(@as(?u8, 2), full.status);
    try testing.expectEqualStrings("make test", full.previous.?);
    try testing.expectEqualStrings("make 2>&1 | sual why", full.current.?);

    // The previous line was not saved (a leading space, ignoredups...), so
    // the entry before this one is an older command. Its status is not
    // the one recorded.
    const hidden = try parseRecord(arena, "#sual 4 0 1\n  500  (exit 3)\n  501  sual why\n");
    try testing.expect(hidden.previous == null and hidden.status == null);
    try testing.expectEqualStrings("sual why", hidden.current.?);

    // The running line was not saved: nothing in the record is about it.
    const unsaved = try parseRecord(arena, "#sual 0 1 0\n  500  (exit 3)\n  501  echo sual q\n");
    try testing.expect(unsaved.current == null and unsaved.previous == null);

    // No status known, as when another hook ran first.
    const unknown = try parseRecord(arena, "#sual - 1 1\n  500  make\n  501  sual why\n");
    try testing.expectEqual(@as(?u8, null), unknown.status);
    try testing.expectEqualStrings("make", unknown.previous.?);

    // The record of a shell with the integration of the previous build:
    // the status alone. The previous command cannot be checked.
    const bare = try parseRecord(arena, "2\n  500  make\n  501  sual why\n");
    try testing.expect(bare.previous == null and bare.status == null);
    try testing.expectEqualStrings("sual why", bare.current.?);

    // An older integration wrote only `history 1`.
    const old = try parseRecord(arena, "  501  ls | sual\n");
    try testing.expectEqual(@as(?u8, null), old.status);
    try testing.expect(old.previous == null);
    try testing.expectEqualStrings("ls | sual", old.current.?);

    // A previous command with two lines, and no status known.
    const multi = try parseRecord(arena, "#sual - 1 1\n   10  for f in *; do\necho $f; done\n   11* sual q\n");
    try testing.expectEqual(@as(?u8, null), multi.status);
    try testing.expectEqualStrings("for f in *; do\necho $f; done", multi.previous.?);
    try testing.expectEqualStrings("sual q", multi.current.?);

    // The running line is missing from history: nothing can be trusted.
    const missing = try parseRecord(arena, "#sual 0 1 1\n   10  ls\n   11  pwd\n");
    try testing.expect(missing.current == null and missing.previous == null and missing.status == null);
    try testing.expect((try parseRecord(arena, "")).current == null);
}

test "os-release" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Ubuntu 24.04.1 LTS", (try parseOsRelease(arena, "NAME=\"Ubuntu\"\nPRETTY_NAME=\"Ubuntu 24.04.1 LTS\"\nID=ubuntu\n")).?);
    try testing.expectEqualStrings("Arch Linux", (try parseOsRelease(arena, "PRETTY_NAME='Arch Linux'\n")).?);
    try testing.expect((try parseOsRelease(arena, "NAME=x\n")) == null);
}

test "loadConfig: the file, the permission warning, and the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "api_key = from_file\nmodel = m2\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "config", arena);
    var env: std.process.Environ.Map = .init(arena);
    var created = false;

    // Readable by the group or others: a warning that names the fix.
    for ([_]linux.mode_t{ 0o644, 0o640, 0o604 }) |mode| {
        try testing.expectEqual(@as(usize, 0), linux.chmod(path, mode));
        var warning: ?[]const u8 = null;
        const config = try loadConfig(arena, io, &env, path, &warning, &created);
        try testing.expectEqualStrings("from_file", config.api_key.?);
        try testing.expectEqualStrings("m2", config.model);
        try testing.expect(std.mem.indexOf(u8, warning.?, "chmod 600") != null);
    }
    // Private, or writable but not readable by others: no warning.
    for ([_]linux.mode_t{ 0o600, 0o620, 0o400 }) |mode| {
        try testing.expectEqual(@as(usize, 0), linux.chmod(path, mode));
        var warning: ?[]const u8 = null;
        _ = try loadConfig(arena, io, &env, path, &warning, &created);
        try testing.expect(warning == null);
    }

    // No key in the file: nothing to warn about, whoever can read it. (The
    // file is made writable first: 0o400 stops a user who is not root.)
    try testing.expectEqual(@as(usize, 0), linux.chmod(path, 0o600));
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "model = m3\n" });
    try testing.expectEqual(@as(usize, 0), linux.chmod(path, 0o644));
    var warning: ?[]const u8 = null;
    var config = try loadConfig(arena, io, &env, path, &warning, &created);
    try testing.expect(warning == null and config.api_key == null);

    // The environment wins over the file.
    try env.put("GROQ_API_KEY", "from_env");
    config = try loadConfig(arena, io, &env, path, &warning, &created);
    try testing.expectEqualStrings("from_env", config.api_key.?);
    try testing.expectEqualStrings("m3", config.model);

    try testing.expect(!created);

    // A missing file means the defaults, and the default file is written,
    // private, with its directory.
    const missing = try std.fmt.allocPrint(arena, "{s}.d/sual/config", .{path});
    config = try loadConfig(arena, io, &env, missing, &warning, &created);
    try testing.expectEqualStrings("qwen/qwen3.8-27b", config.model);
    try testing.expectEqualStrings("groq", config.provider.name);
    try testing.expect(created);
    const written = try Io.Dir.cwd().readFileAlloc(io, missing, arena, .limited(64 * 1024));
    try testing.expectEqualStrings(config_mod.default_file, written);
    const stat = try Io.Dir.cwd().statFile(io, missing, .{});
    try testing.expectEqual(@as(linux.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    // The next call reads it, and writes nothing.
    created = false;
    config = try loadConfig(arena, io, &env, missing, &warning, &created);
    try testing.expect(!created);
    try testing.expectEqualStrings("low", config.thinking.effort().?);
}

test "currentDir writes the home directory as ~" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [4096]u8 = undefined;
    const rc = linux.getcwd(&buf, buf.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const cwd = std.mem.sliceTo(buf[0..rc], 0);
    const parent = std.fs.path.dirname(cwd).?;
    const base = std.fs.path.basename(cwd);

    var env: std.process.Environ.Map = .init(arena);
    try testing.expectEqualStrings(cwd, (try currentDir(arena, &env)).?);
    try env.put("HOME", cwd);
    try testing.expectEqualStrings("~", (try currentDir(arena, &env)).?);
    try env.put("HOME", try std.fmt.allocPrint(arena, "{s}/", .{parent}));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "~/{s}", .{base}), (try currentDir(arena, &env)).?);
    // A home that is only a prefix of a directory name is not the home.
    try env.put("HOME", cwd[0 .. cwd.len - 1]);
    try testing.expectEqualStrings(cwd, (try currentDir(arena, &env)).?);
}
