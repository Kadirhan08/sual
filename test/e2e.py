#!/usr/bin/env python3
"""End-to-end tests for sual.

Each test starts a real interactive bash in a pseudo-terminal, with a
terminal emulator (pyte) on the other side, and a mock server in place of
the provider. The tests then press keys and look at the screen, the shell
history, and the requests the server received.

The tmux tests do the same inside tmux. Each one starts a tmux server of
its own, sends keys to a pane, and reads the pane back. They are skipped
when tmux is not installed.

Run:  zig build && python3 test/e2e.py [-j N] [test name ...]
Needs: python3, bash, and `pip install pyte`. tmux for the tmux tests.

SUAL_TEST_BASH picks the bash under test, SUAL_TEST_BIN_DIR the directory
of the sual binary, and SUAL_TEST_TIMEOUT the seconds a test may take.
"""

import argparse
import base64
import fcntl
import json
import os
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import traceback
import urllib.request

import pyte

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The bash under test. CI runs the suite once for each supported version.
# Absolute, because each test starts bash from its own home directory.
BASH = os.path.abspath(os.environ.get("SUAL_TEST_BASH", "/bin/bash"))
BASH_VERSION = tuple(int(n) for n in subprocess.run(
    [BASH, "-c", 'echo "${BASH_VERSINFO[0]} ${BASH_VERSINFO[1]}"'],
    capture_output=True, text=True, check=True,
).stdout.split())


# The line where a command picked from a typed `sual` waits for Enter. It
# looks like the prompt from bash 4.4 on (${PS1@P}), and is "$ " before.
CONFIRM = "PROMPT$ " if BASH_VERSION >= (4, 4) else "$ "
# PS0 records the running command line, for the piping command line and
# the previous command. It came in bash 4.4.
HAS_PS0 = BASH_VERSION >= (4, 4)


def needs_bash(major, minor, why):
    """Skips a test that checks a feature of a newer bash than the one under test."""
    if BASH_VERSION < (major, minor):
        raise Skip(f"needs bash {major}.{minor} for {why}")
BIN_DIR = os.environ.get("SUAL_TEST_BIN_DIR", os.path.join(ROOT, "zig-out", "bin"))
HINT = "esc: quit"
PROMPT = "PROMPT$ "

CTRL_C = b"\x03"
CTRL_G = b"\x07"
ESC = b"\x1b"
ENTER = b"\r"
UP = b"\x1b[A"
DOWN = b"\x1b[B"


class Failure(Exception):
    pass


def write_config(path, text, mode=0o600):
    """Writes a config file, private by default, as the README says."""
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)


class Skip(Exception):
    pass


class Terminal:
    """bash in a pty, with a screen we can read."""

    def __init__(self, home, port, hooks=True, cols=80, rows=24, api_key="good-key", extra_rc=""):
        self.home = home
        self.cols, self.rows = cols, rows
        self.screen = pyte.Screen(cols, rows)
        self.stream = pyte.ByteStream(self.screen)
        # Everything the terminal received, for sequences pyte ignores.
        self.raw = bytearray()

        config_dir = os.path.join(home, ".config", "sual")
        os.makedirs(config_dir, exist_ok=True)
        write_config(os.path.join(config_dir, "config"), f"api_key = {api_key}\nbase_url = http://127.0.0.1:{port}/v1\n")
        runtime = os.path.join(home, "run")
        os.makedirs(runtime, mode=0o700, exist_ok=True)
        rc = os.path.join(home, "bashrc")
        with open(rc, "w") as f:
            f.write(f"PS1='{PROMPT}'\nHISTFILE={home}/history\nHISTCONTROL=\n")
            f.write(extra_rc)
            if hooks:
                f.write('eval "$(sual init bash)"\n')

        env = {
            "HOME": home,
            "PATH": BIN_DIR + ":/usr/bin:/bin",
            "TERM": "xterm-256color",
            "XDG_RUNTIME_DIR": runtime,
            "LANG": "C.UTF-8",
        }
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(home)
            os.execve(BASH, ["bash", "--noprofile", "--rcfile", rc, "-i"], env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        self.wait_for(lambda: self.line_at_cursor().startswith(PROMPT.rstrip()), "the first prompt")

    def resize(self, cols, rows):
        self.cols, self.rows = cols, rows
        self.screen.resize(rows, cols)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def pump(self, timeout=0.05):
        while True:
            ready, _, _ = select.select([self.fd], [], [], timeout)
            if not ready:
                return
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                return
            if not data:
                return
            self.raw += data
            self.stream.feed(data)
            timeout = 0.02

    def send(self, data):
        if isinstance(data, str):
            data = data.encode()
        os.write(self.fd, data)
        self.pump()

    def lines(self):
        return [line.rstrip() for line in self.screen.display]

    def text(self):
        return "\n".join(self.lines())

    def used_lines(self):
        lines = self.lines()
        while lines and not lines[-1]:
            lines.pop()
        return lines

    def line_at_cursor(self):
        return self.screen.display[self.screen.cursor.y].rstrip()

    def wait_for(self, predicate, what, timeout=10.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.pump()
            if predicate():
                return
        raise Failure(f"timed out waiting for {what}. Screen:\n{self.text()}")

    def wait_text(self, needle, timeout=10.0):
        self.wait_for(lambda: needle in self.text(), f"{needle!r}", timeout)

    def wait_gone(self, needle, timeout=10.0):
        self.wait_for(lambda: needle not in self.text(), f"{needle!r} to go away", timeout)

    def run(self, command, marker=None):
        """Types a command, runs it, and waits for the next prompt."""
        before = self.prompt_count()
        self.send(command + "\r")
        self.wait_for(
            lambda: self.prompt_count() > before or self.line_at_cursor() == PROMPT.rstrip(),
            f"the prompt after {command!r}",
        )
        if marker:
            self.wait_text(marker)

    def prompt_count(self):
        return sum(1 for line in self.lines() if line.startswith(PROMPT.rstrip()))

    def history(self):
        """The shell's history list, read through a file."""
        path = os.path.join(self.home, "history-dump")
        self.send(f" history -w {path}\r")
        self.wait_for(lambda: os.path.exists(path), "the history dump")
        time.sleep(0.1)
        with open(path) as f:
            entries = [line.rstrip("\n") for line in f]
        os.remove(path)
        return [e for e in entries if "history -w" not in e]

    def close(self):
        # Also called on a Terminal whose __init__ failed half way.
        if hasattr(self, "pid"):
            try:
                os.kill(self.pid, signal.SIGKILL)
                os.waitpid(self.pid, 0)
            except OSError:
                pass
        if hasattr(self, "fd"):
            os.close(self.fd)


class Tmux:
    """A tmux server of its own. bash runs in its panes.

    The server starts detached, so tmux itself is the terminal: keys go in
    with `send-keys` and the screen comes back with `capture-pane`.

    init:        the panes load the sual integration.
    login:       the panes are login shells, tmux's default. They read
                 ~/.bash_profile, which here does not load the integration.
    server_env:  extra variables in the environment tmux starts from. Every
                 pane inherits them, as it does from the shell that ran tmux.
    options:     extra lines for the tmux config file.
    """

    def __init__(self, home, port, init=True, login=False, server_env=None, options=(), cols=80, rows=24):
        if not shutil.which("tmux"):
            raise Skip("tmux is not installed")
        self.home = home
        self.runtime = os.path.join(home, "run")
        self.state_dir = os.path.join(self.runtime, f"sual-{os.getuid()}")
        self.socket = os.path.join(home, "tmux.sock")

        config_dir = os.path.join(home, ".config", "sual")
        os.makedirs(config_dir, exist_ok=True)
        write_config(os.path.join(config_dir, "config"), f"api_key = good-key\nbase_url = http://127.0.0.1:{port}/v1\n")
        os.makedirs(self.runtime, mode=0o700, exist_ok=True)

        settings = f"PS1='{PROMPT}'\nHISTFILE={home}/history\nHISTCONTROL=\n"
        rc = os.path.join(home, "bashrc")
        with open(rc, "w") as f:
            f.write(settings)
            if init:
                f.write('eval "$(sual init bash)"\n')
        with open(os.path.join(home, ".bash_profile"), "w") as f:
            # /etc/profile may set PATH again, so the login shell sets it too.
            f.write(f"PATH={BIN_DIR}:/usr/bin:/bin\n" + settings)

        conf = os.path.join(home, "tmux.conf")
        with open(conf, "w") as f:
            f.write(f"set -g default-shell {BASH}\n")
            if not login:
                f.write(f"set -g default-command '{BASH} --noprofile --rcfile {rc} -i'\n")
            for line in options:
                f.write(line + "\n")

        self.env = {
            "HOME": home,
            "PATH": BIN_DIR + ":/usr/bin:/bin",
            "TERM": "xterm-256color",
            "XDG_RUNTIME_DIR": self.runtime,
            "LANG": "C.UTF-8",
        }
        self.env.update(server_env or {})
        self.tmux("-f", conf, "new-session", "-d", "-x", str(cols), "-y", str(rows), "-c", home)
        self.pane = self.tmux("display-message", "-p", "#{pane_id}").strip()
        self.wait_prompt()

    def tmux(self, *args):
        result = subprocess.run(
            ["tmux", "-S", self.socket, *args], env=self.env, capture_output=True, text=True
        )
        if result.returncode != 0:
            raise Failure(f"tmux {' '.join(args)} failed: {result.stderr.strip()}")
        return result.stdout

    def split(self):
        """Opens a second pane and makes it the one the test talks to."""
        self.pane = self.tmux("split-window", "-P", "-F", "#{pane_id}", "-c", self.home).strip()
        self.wait_prompt()
        return self.pane

    def pane_shell_pid(self):
        return int(self.tmux("display-message", "-p", "-t", self.pane, "#{pane_pid}"))

    def keys(self, *names):
        """Presses keys by their tmux names, such as C-g, Enter, Down."""
        self.tmux("send-keys", "-t", self.pane, *names)

    def send(self, text):
        """Types text. A trailing carriage return is the Enter key."""
        enter = text.endswith("\r")
        text = text.rstrip("\r")
        if text:
            self.tmux("send-keys", "-t", self.pane, "-l", "--", text)
        if enter:
            self.keys("Enter")

    def lines(self):
        return [line.rstrip() for line in self.tmux("capture-pane", "-p", "-t", self.pane).split("\n")]

    def text(self):
        return "\n".join(self.lines())

    def used_lines(self):
        lines = self.lines()
        while lines and not lines[-1]:
            lines.pop()
        return lines

    def line_at_cursor(self):
        y = int(self.tmux("display-message", "-p", "-t", self.pane, "#{cursor_y}"))
        lines = self.lines()
        return lines[y] if y < len(lines) else ""

    def wait_for(self, predicate, what, timeout=10.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate():
                return
            time.sleep(0.05)
        raise Failure(f"timed out waiting for {what}. Pane:\n{self.text()}")

    def wait_text(self, needle, timeout=10.0):
        self.wait_for(lambda: needle in self.text(), f"{needle!r}", timeout)

    def wait_gone(self, needle, timeout=10.0):
        self.wait_for(lambda: needle not in self.text(), f"{needle!r} to go away", timeout)

    def wait_prompt(self):
        self.wait_for(lambda: self.line_at_cursor() == PROMPT.rstrip(), "an empty prompt")

    def wait_line(self, expected):
        self.wait_for(lambda: self.line_at_cursor() == expected, f"the line {expected!r}")

    def history(self):
        path = os.path.join(self.home, "history-dump")
        self.send(f" history -w {path}\r")
        self.wait_for(lambda: os.path.exists(path), "the history dump")
        time.sleep(0.1)
        with open(path) as f:
            entries = [line.rstrip("\n") for line in f]
        os.remove(path)
        return [e for e in entries if "history -w" not in e]

    def pending_files(self):
        """The picks that sual saved and no shell has taken yet."""
        if not os.path.isdir(self.state_dir):
            return []
        return sorted(name for name in os.listdir(self.state_dir) if name.startswith("pending."))

    def close(self):
        # Also called on a Tmux whose __init__ failed half way.
        if not hasattr(self, "env"):
            return
        panes = subprocess.run(
            ["tmux", "-S", self.socket, "list-panes", "-a", "-F", "#{pane_pid}"],
            env=self.env, capture_output=True, text=True,
        ).stdout.split()
        subprocess.run(["tmux", "-S", self.socket, "kill-server"], env=self.env, capture_output=True)
        # The pane shells write their history as they exit. Wait, so that
        # they do not write into a home directory that is being removed.
        deadline = time.time() + 5
        for pid in (int(p) for p in panes if p.isdigit()):
            while time.time() < deadline:
                try:
                    os.kill(pid, 0)
                except OSError:
                    break
                time.sleep(0.02)


class Context:
    def __init__(self, port, log_path):
        self.port = port
        self.log_path = log_path
        self.terminals = []
        self.homes = []

    def terminal(self, **kwargs):
        return self._start(Terminal, kwargs)

    def tmux(self, **kwargs):
        return self._start(Tmux, kwargs)

    def _start(self, cls, kwargs):
        """Registers the object for cleanup before its __init__ runs, so
        that a shell or tmux server started by an __init__ that then fails
        (or times out) is still stopped."""
        home = tempfile.mkdtemp(prefix="sual-e2e-")
        self.homes.append(home)
        term = cls.__new__(cls)
        self.terminals.append(term)
        term.__init__(home, self.port, **kwargs)
        return term

    def requests(self):
        with open(self.log_path) as f:
            return [json.loads(line) for line in f]

    def clear_requests(self):
        open(self.log_path, "w").close()

    def scenario(self, name):
        """Sets how the mock server answers from now on. See mock_server.py."""
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/control",
            data=json.dumps({"scenario": name}).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            response.read()

    def cleanup(self):
        """Stops what the test started. Raises the first error, after
        cleaning up everything else."""
        errors = []
        for term in self.terminals:
            try:
                term.close()
            except Exception as error:
                errors.append(f"closing {type(term).__name__}: {error!r}")
        for home in self.homes:
            shutil.rmtree(home, ignore_errors=True)
        self.terminals, self.homes = [], []
        try:
            self.scenario("normal")
        except Exception as error:
            errors.append(f"resetting the mock server: {error!r}")
        if errors:
            raise RuntimeError("; ".join(errors))


def check(condition, message):
    if not condition:
        raise Failure(message)


def box(line):
    """The text inside a row of the box, without the borders."""
    if line.startswith("│ ") and line.endswith("│"):
        return line[2:-1].rstrip()
    return line


def check_no_trace(term, allowed):
    """Nothing sual drew is left on the screen."""
    for needle in ("Mock answer", HINT, "thinking", "enter:", "esc:", "error:", "╭", "│", "╰"):
        check(needle not in term.text(), f"{needle!r} is still on the screen:\n{term.text()}")
    check(term.used_lines() == allowed, f"screen is {term.used_lines()!r}, expected {allowed!r}")


# --- Tests -----------------------------------------------------------------


def test_key_binding_pick(ctx):
    """Ctrl+G, a question, and a pick leave the command on the prompt line."""
    term = ctx.terminal()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    check(term.lines()[0].startswith("╭─ sual ─"), f"top border is {term.lines()[0]!r}")
    check(box(term.lines()[1]) == "?", f"input row is {term.lines()[1]!r}")
    check(all(len(line) == 79 for line in term.used_lines()), "the box is not 79 columns wide")
    term.send("how do I list files")
    term.send(ENTER)
    term.wait_text("enter: use command")
    lines = term.used_lines()
    check(lines[0].startswith("╭─ sual ─ ? how do I list files ─"), f"question row: {lines[0]!r}")
    check(box(lines[1]) == "Mock answer 1 to: how do I list files", f"answer row: {lines[1]!r}")
    check(box(lines[2]) == "❯ echo picked-1 && cd /tmp", f"first proposal: {lines[2]!r}")
    check(box(lines[3]) == "  ls -la | head -n 3", f"second proposal: {lines[3]!r}")
    check(lines[-1].startswith("╰─ enter: use command"), f"bottom border: {lines[-1]!r}")
    term.send(DOWN)
    term.wait_text("❯ ls -la | head -n 3")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "ls -la | head -n 3", "the command on the prompt")
    check_no_trace(term, [PROMPT + "ls -la | head -n 3"])
    check(term.screen.cursor.x == len(PROMPT + "ls -la | head -n 3"), "cursor is not at the end of the command")

    # The user presses Enter. The command runs in the real shell.
    term.send(ENTER)
    term.wait_text("total ")
    history = term.history()
    check(history == ["ls -la | head -n 3"], f"history is {history!r}")
    request = ctx.requests()[-1]
    check(request["tools"][0]["function"]["name"] == "propose_command", "the tool was not sent")
    check(request["reasoning_effort"] == "low", "thinking effort is not low")


def test_key_binding_uses_typed_text(ctx):
    """Text on the prompt line is the question. Quitting keeps the line."""
    term = ctx.terminal()
    term.send("largest files here")
    term.send(CTRL_G)
    term.wait_text("enter: use command")
    check(term.lines()[0].startswith("╭─ sual ─ ? largest files here ─"), f"question row: {term.lines()[0]!r}")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "largest files here", "the old prompt line")
    check_no_trace(term, [PROMPT + "largest files here"])
    term.send(b"\x15")  # Ctrl+U clears the line
    history = term.history()
    check(history == [], f"history is {history!r}")
    check(ctx.requests()[-1]["messages"][-1]["content"] == "largest files here", "wrong question sent")


def test_typed_form(ctx):
    """A typed `sual` shows the pick on a prompt-like line. Enter runs it."""
    term = ctx.terminal()
    term.send('sual "how do I go to tmp"\r')
    term.wait_text("enter: use command")
    term.send(ENTER)
    expected = CONFIRM + "echo picked-1 && cd /tmp"
    term.wait_for(lambda: term.line_at_cursor() == expected, "the command on a prompt-like line")
    check_no_trace(term, [PROMPT + 'sual "how do I go to tmp"', expected])
    term.send(ENTER)
    term.wait_text("\npicked-1\n" + PROMPT.rstrip())
    term.run("pwd", "/tmp")
    check("/tmp" in term.lines(), f"cd did not stick:\n{term.text()}")
    history = term.history()
    check(
        history == ['sual "how do I go to tmp"', "echo picked-1 && cd /tmp", "pwd"],
        f"history is {history!r}",
    )


def test_typed_form_edit_and_cancel(ctx):
    """The picked command can be edited. Ctrl+C runs nothing."""
    term = ctx.terminal()
    term.send("sual first\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(CTRL_C)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "a fresh prompt")
    check("picked-1\n" not in term.text(), "the command ran after Ctrl+C")

    term.send("sual second\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(b"\x17\x17\x17" + b"echo edited\r")  # Ctrl+W three times, then new text
    term.wait_text("\npicked-1 echo edited\n")
    history = term.history()
    check(history[-1] == "echo picked-1 echo edited", f"history is {history!r}")
    term.run("pwd")
    check("/tmp" not in term.lines(), "cd ran although it was edited away")


def test_piped_input(ctx):
    """Piped output reaches the model, trimmed, with the command line."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send('seq 1 10000 | sual "what is this"\r')
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    check_no_trace(term, [PROMPT + 'seq 1 10000 | sual "what is this"', PROMPT.rstrip()])
    content = ctx.requests()[-1]["messages"][1]["content"]
    if HAS_PS0:
        check('seq 1 10000 | sual "what is this"' in content, f"command line missing:\n{content[:300]}")
    check("had 10000 lines. The middle 9600 lines were removed" in content, "trim summary missing")
    check("\n200\n[... 9600 lines removed here by sual ...]\n9801\n" in content, "marker missing")
    check(content.endswith("what is this"), "question missing")


def test_piped_without_question(ctx):
    """With no question argument, sual asks for one on the terminal."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send("ls /nope 2>&1 | sual\r")
    term.wait_text("enter: ask")
    term.send("fix this\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    content = ctx.requests()[-1]["messages"][1]["content"]
    check("/nope" in content and content.endswith("fix this"), f"bad request:\n{content}")
    if HAS_PS0:
        check("ls /nope 2>&1 | sual" in content, "command line missing")


def test_follow_up(ctx):
    """A follow-up in the same call sees the first exchange."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("first question\r")
    term.wait_text("Mock answer 1")
    term.wait_text("enter: use command")
    term.send("and then")
    term.wait_text("enter: ask")
    term.send(ENTER)
    term.wait_text("Mock answer 2")
    term.wait_text("❯ echo picked-2 && cd /tmp")
    check("Mock answer 1" not in term.text(), "the first answer is still shown")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])
    roles = [m["role"] for m in ctx.requests()[-1]["messages"]]
    check(roles == ["system", "user", "assistant", "tool", "tool", "user"], f"roles are {roles!r}")
    assistant = ctx.requests()[-1]["messages"][2]
    check(assistant["content"].startswith("Mock answer 1"), "the first answer was not sent back")
    check(len(assistant["tool_calls"]) == 2, "the proposals were not sent back")

    # A new call starts from nothing.
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("fresh\r")
    term.wait_text("Mock answer 1 to: fresh")
    term.send(ESC)
    check(len(ctx.requests()[-1]["messages"]) == 2, "the conversation was kept across calls")


def test_without_hooks(ctx):
    """Without the hooks there are no proposals, only a chat."""
    term = ctx.terminal(hooks=False)
    ctx.clear_requests()
    term.send('sual "how do I list files"\r')
    term.wait_text("type: follow up")
    check("echo picked" not in term.text(), "a proposal is shown without hooks")
    check("Mock answer 1" in term.text(), "no answer")
    term.send(ENTER)  # Nothing to pick. Enter does nothing.
    time.sleep(0.2)
    term.pump()
    check("type: follow up" in term.text(), "Enter closed the chat")
    term.send(ESC)
    term.wait_gone(HINT)
    check_no_trace(term, [PROMPT + 'sual "how do I list files"', PROMPT.rstrip()])
    request = ctx.requests()[-1]
    check("tools" not in request, "the tool was sent without hooks")
    check("cannot propose commands" in request["messages"][0]["content"], "the model was not told")


def test_stop_request(ctx):
    """Esc stops a running request and hands the question back."""
    term = ctx.terminal()
    ctx.scenario("slow")
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("a slow one\r")
    term.wait_text("This will take a while")
    check("esc: stop" in term.text(), "no stop hint")
    start = time.time()
    term.send(ESC)
    term.wait_text("enter: ask")
    check(time.time() - start < 3, "stopping took too long")
    check(box(term.lines()[1]) == "? a slow one", f"the question was not handed back: {term.lines()[1]!r}")
    term.send(CTRL_C)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])


def terminal_is_sane(term):
    term.run("stty -a | tr ' ' '\\n' | grep -cxE 'icanon|echo|isig'", "\n3\n")
    check("3" in term.lines(), f"the terminal is not in its normal mode:\n{term.text()}")


def test_bad_api_key(ctx):
    """A rejected key shows an error, and the terminal ends up normal."""
    term = ctx.terminal(api_key="wrong")
    term.send("sual hello\r")
    term.wait_text("error: the API key was rejected (401): Invalid API Key")
    term.send(ESC)
    term.wait_gone(HINT)
    check_no_trace(term, [PROMPT + "sual hello", PROMPT.rstrip()])
    terminal_is_sane(term)

    # The environment variable wins over the file.
    term.run("clear")
    term.send("GROQ_API_KEY=good-key sual hello\r")
    term.wait_text("enter: use command")
    check("Mock answer 1" in term.text(), "no answer with the key from the environment")
    term.send(ESC)
    term.wait_gone(HINT)


def test_missing_api_key(ctx):
    """A missing key names the file and the environment variable."""
    term = ctx.terminal()
    path = os.path.join(term.home, ".config", "sual", "config")
    os.remove(path)
    term.run("sual hello")
    check("no API key for groq" in term.text(), f"no error:\n{term.text()}")
    check("GROQ_API_KEY" in term.text(), f"the variable is not named:\n{term.text()}")
    check(os.path.exists(path), "the default config was not written")
    check(".config/sual/config" in term.text().replace("\n", ""), "the file is not named")
    term.run("clear")
    term.send(CTRL_G)
    term.wait_text("no API key")
    terminal_is_sane(term)


def test_network_error(ctx):
    """A server that is not there shows an error and leaves no trace."""
    term = ctx.terminal()
    write_config(os.path.join(term.home, ".config", "sual", "config"), "api_key = k\nbase_url = http://127.0.0.1:9/v1\n")
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("hello\r")
    term.wait_text("error: network error: could not reach 127.0.0.1")
    check(term.lines()[-1] == "" and "? hello" in term.text(), "the question was not kept for a retry")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])
    terminal_is_sane(term)


def test_rate_limit(ctx):
    term = ctx.terminal()
    ctx.scenario("ratelimit")
    term.send("sual ratelimit\r")
    term.wait_text("error: rate limit reached (429): Rate limit reached")
    term.send(ESC)
    term.wait_gone(HINT)


def descendants_named(pid, name):
    """The processes below `pid`, at any depth, whose name is `name`. Under
    test/coverage.py, sual runs as a child of kcov, not of the shell."""
    children = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/stat") as f:
                stat_line = f.read()
        except OSError:
            continue
        comm = stat_line[stat_line.index("(") + 1:stat_line.rindex(")")]
        ppid = int(stat_line[stat_line.rindex(")") + 2:].split()[1])
        children.setdefault(ppid, []).append((int(entry), comm))
    found, todo = [], [pid]
    while todo:
        for child, comm in children.get(todo.pop(), []):
            todo.append(child)
            if comm == name:
                found.append(child)
    return found


def test_killed(ctx):
    """SIGTERM while the UI is open restores the terminal."""
    term = ctx.terminal()
    ctx.scenario("slow")
    term.send("sual a slow one\r")
    term.wait_text("This will take a while")
    targets = descendants_named(term.pid, "sual")
    check(len(targets) == 1, f"expected one sual process, found {targets!r}")
    os.kill(targets[0], signal.SIGTERM)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT + "sual a slow one", PROMPT.rstrip()])
    terminal_is_sane(term)


def test_bottom_of_screen(ctx):
    """The region works when it starts on the last line of the screen."""
    term = ctx.terminal(rows=10)
    term.run("seq 1 30")
    before = term.used_lines()
    check(len(before) == 10, "the screen is not full")
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("how\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the command")
    lines = term.used_lines()
    check(lines[-1] == PROMPT + "echo picked-1 && cd /tmp", f"last line is {lines[-1]!r}")
    # The lines above are the old output, scrolled up. Nothing else.
    check(all(line.isdigit() for line in lines[:-1]), f"leftovers on screen: {lines!r}")
    check_no_trace(term, lines)


def test_long_answer_and_small_screen(ctx):
    """Only the last lines of a long answer are shown."""
    term = ctx.terminal()
    ctx.scenario("long")
    term.send("sual a long one\r")
    term.wait_text("enter: use command")
    lines = term.used_lines()
    answer = [box(line) for line in lines if box(line).startswith("answer line")]
    check(answer == [f"answer line {n}" for n in range(7, 13)], f"answer rows: {answer!r}")
    term.send(ESC)
    term.wait_gone(HINT)

    small = ctx.terminal(rows=6, cols=40)
    small.send("sual a long one\r")
    small.wait_text("answer line 12")
    small.wait_for(lambda: "enter: use command" in small.text(), "the hint")
    check(len(small.used_lines()) <= 6, "the region is taller than the screen")
    small.send(ESC)
    small.wait_gone("answer line")
    check_no_trace(small, [PROMPT + "sual a long one", PROMPT.rstrip()])


def test_resize(ctx):
    """A resize redraws the region, and it is still erased cleanly."""
    term = ctx.terminal()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("how do I list files\r")
    term.wait_text("enter: use command")
    term.resize(100, 30)
    time.sleep(0.5)
    term.pump()
    check("❯ echo picked-1 && cd /tmp" in term.text(), "the region is gone after a resize")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])


def test_existing_prompt_command(ctx):
    """An existing PROMPT_COMMAND and PS0 keep working."""
    term = ctx.terminal(extra_rc="PROMPT_COMMAND='__count=$((__count+1))'\nPS0='[ps0]'\n")
    term.run("echo count=$__count", "count=1")
    if HAS_PS0:
        check("[ps0]" in term.text(), "the old PS0 is gone")
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(ENTER)
    term.wait_text("picked-1")
    term.run("echo count=$__count", "count=3")


def test_array_prompt_command(ctx):
    """An array PROMPT_COMMAND keeps working. Before bash 5.1 only its first
    element runs, so the hook joins that element instead of going before it."""
    term = ctx.terminal(extra_rc="PROMPT_COMMAND=('__a=1' '__b=2')\n")
    if BASH_VERSION >= (5, 1):
        term.run('echo "${#PROMPT_COMMAND[@]} $__a $__b"', "3 1 2")
    else:
        term.run('echo "${#PROMPT_COMMAND[@]} $__a ${__b-unset}"', "2 1 unset")
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")


def test_declare_is_global(ctx):
    """The picked command runs at the top level, not inside a function."""
    term = ctx.terminal()
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(b"\x15" + b"declare sual_test_var=kept\r")
    term.run("echo var=$sual_test_var", "var=kept")


def test_widget_without_terminal(ctx):
    """With no terminal, the key binding form prints nothing to put on the prompt."""
    home = tempfile.mkdtemp(prefix="sual-e2e-")
    ctx.homes.append(home)
    os.makedirs(os.path.join(home, ".config", "sual"))
    write_config(os.path.join(home, ".config", "sual", "config"), f"api_key = good-key\nbase_url = http://127.0.0.1:{ctx.port}/v1\n")
    ctx.clear_requests()
    result = subprocess.run(
        [os.path.join(BIN_DIR, "sual"), "--widget", "--", "how do I list files"],
        env={"HOME": home, "PATH": "/usr/bin:/bin"},
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        start_new_session=True,  # No controlling terminal.
        timeout=10,
    )
    check(result.stdout == "", f"stdout would land on the prompt line: {result.stdout!r}")
    check(result.returncode != 0, "the exit status is 0")
    check("no terminal" in result.stderr, f"stderr is {result.stderr!r}")
    check(ctx.requests() == [], "a request was sent")


def system_prompt(ctx):
    return ctx.requests()[-1]["messages"][0]["content"]


def test_context_from_typed_form(ctx):
    """The model hears the directory and the previous command with its status."""
    needs_bash(4, 4, "PS0, which records the previous command")
    term = ctx.terminal()
    term.run("false")
    ctx.clear_requests()
    term.send('sual "why did that fail"\r')
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    system = system_prompt(ctx)
    check("- Working directory: ~\n" in system, f"no directory:\n{system}")
    check("- The command the user ran last: false\n" in system, f"no last command:\n{system}")
    check("- Its exit status: 1 (failure)\n" in system, f"no exit status:\n{system}")


def test_context_from_key_binding(ctx):
    """The key binding passes the previous command and its status."""
    term = ctx.terminal()
    term.run("ls /nope")
    ctx.clear_requests()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("why\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    system = system_prompt(ctx)
    check("- The command the user ran last: ls /nope\n" in system, f"no last command:\n{system}")
    check("- Its exit status: 2 (failure)\n" in system, f"no exit status:\n{system}")


def test_context_off(ctx):
    """`context = off` sends nothing about the session."""
    term = ctx.terminal()
    path = os.path.join(term.home, ".config", "sual", "config")
    with open(path) as f:
        text = f.read()
    write_config(path, text + "context = off\n")
    term.run("true")
    ctx.clear_requests()
    term.send("sual hello\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    check("Facts about" not in system_prompt(ctx), "context was sent")


def test_secrets_are_redacted(ctx):
    """Secrets in piped output and command lines never reach the server."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send('printf "GITHUB_TOKEN=s3cr3tvalue\\nok\\n" | sual "what is this"\r')
    term.wait_text("enter: use command")
    check("replaced with [REDACTED] before sending" in term.text().replace("\n", " ").replace("│", ""),
          f"no notice:\n{term.text()}")
    term.send(ESC)
    term.wait_gone(HINT)
    request = json.dumps(ctx.requests()[-1])
    check("s3cr3tvalue" not in request, "the secret was sent")
    check("GITHUB_TOKEN=[REDACTED]" in request, "the redacted line is missing")


def test_piped_byte_limit(ctx):
    """Long lines are cut to the byte limit, from the middle."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send("yes " + "x" * 100 + ' | head -n 2000 | sual "what is this"\r')
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    content = ctx.requests()[-1]["messages"][1]["content"]
    check(len(content) < 34 * 1024, f"the input is {len(content)} bytes")
    check("lines removed here by sual" in content, "no marker")


def test_config_readable_by_others(ctx):
    """A config file with the key that others can read gets a warning."""
    term = ctx.terminal()
    os.chmod(os.path.join(term.home, ".config", "sual", "config"), 0o644)
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    check("other users can read the API key" in term.text(), f"no warning:\n{term.text()}")
    check("chmod 600" in term.text(), "no fix named")
    term.send(ESC)
    term.wait_gone(HINT)

    # Writable by the group, but not readable by anyone else: no warning.
    other = ctx.terminal()
    os.chmod(os.path.join(other.home, ".config", "sual", "config"), 0o620)
    other.send(CTRL_G)
    other.wait_text("enter: ask")
    check("other users can read" not in other.text(), f"a warning for a file nobody else can read:\n{other.text()}")
    other.send(ESC)
    other.wait_gone(HINT)


def test_expand_and_scroll(ctx):
    """Ctrl+O shows the whole answer. Page Up scrolls back through it."""
    term = ctx.terminal()
    ctx.scenario("long")
    term.send("sual a long one\r")
    term.wait_text("ctrl+o: more")
    check("answer line 1\n" not in term.text() + "\n", "the start is shown already")
    term.send(b"\x1b[5~")  # Page Up
    term.wait_text("answer line 2 ")
    check("answer line 12" not in term.text(), "Page Up did not scroll")
    term.send(b"\x0f")  # Ctrl+O
    term.wait_text("ctrl+o: less")
    answer = [box(line) for line in term.used_lines() if box(line).startswith("answer line")]
    check(answer == [f"answer line {n}" for n in range(1, 13)], f"answer rows: {answer!r}")
    term.send(b"\x0f")
    term.wait_text("ctrl+o: more")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT + "sual a long one", PROMPT.rstrip()])


def test_copy(ctx):
    """Ctrl+Y sends the selected command to the clipboard with OSC 52."""
    term = ctx.terminal()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("how\r")
    term.wait_text("enter: use command")
    term.raw.clear()
    term.send(b"\x19")  # Ctrl+Y
    term.wait_text("copied the command")
    expected = b"\x1b]52;c;" + base64.b64encode(b"echo picked-1 && cd /tmp") + b"\x07"
    check(expected in term.raw, f"no OSC 52 sequence in {bytes(term.raw)[:200]!r}")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")


def ask_and_quit(term, typed):
    """Runs a typed sual, waits for the answer, and quits."""
    term.send(typed + "\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)


def test_context_first_command(ctx):
    """In a new shell, no old history line is sent as the last command."""
    # History from an earlier session, loaded after the rc file runs.
    term = ctx.terminal(extra_rc='printf "%s\\n" "make old-thing" > "$HISTFILE"\n')
    ctx.clear_requests()
    ask_and_quit(term, "sual hello")
    check("ran last" not in system_prompt(ctx), f"a last command was sent:\n{system_prompt(ctx)}")


def test_context_hidden_command(ctx):
    """A command kept out of history is not paired with another's status."""
    needs_bash(4, 4, "PS0, which records the previous command")
    term = ctx.terminal(extra_rc="HISTCONTROL=ignorespace\n")
    term.run("(exit 3)")
    term.run(" (exit 4)")
    ctx.clear_requests()
    ask_and_quit(term, "sual why")
    check("ran last" not in system_prompt(ctx), f"typed form:\n{system_prompt(ctx)}")

    term.run(" (exit 5)")
    ctx.clear_requests()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("why\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    check("ran last" not in system_prompt(ctx), f"key binding:\n{system_prompt(ctx)}")

    # A saved command after that is paired again.
    term.run("(exit 6)")
    ctx.clear_requests()
    ask_and_quit(term, "sual why")
    system = system_prompt(ctx)
    check("ran last: (exit 6)\n" in system and "status: 6 (failure)" in system, f"after:\n{system}")


def test_context_after_picked_command(ctx):
    """A command picked from a typed sual is the last command, with its status."""
    needs_bash(4, 4, "PS0, which records the previous command")
    term = ctx.terminal()
    term.send("sual go\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(b"\x15" + b"(exit 9)\r")  # Ctrl+U, then a failing command
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    ctx.clear_requests()
    ask_and_quit(term, "sual why")
    system = system_prompt(ctx)
    check("ran last: (exit 9)\n" in system and "status: 9 (failure)" in system, f"system:\n{system}")


def test_context_when_hook_is_not_first(ctx):
    """With other code before the hook, the status is unknown, not wrong."""
    needs_bash(4, 4, "PS0, which records the previous command")
    term = ctx.terminal()
    term.run('PROMPT_COMMAND="history -a; $PROMPT_COMMAND"')
    term.run("false")
    ctx.clear_requests()
    ask_and_quit(term, "sual why")
    system = system_prompt(ctx)
    check("ran last: false\n" in system, f"no last command:\n{system}")
    check("exit status" not in system, f"a status was sent:\n{system}")


def test_prompt_command_sees_the_status(ctx):
    """Code after the hook in PROMPT_COMMAND still sees the real $?."""
    term = ctx.terminal(extra_rc="PROMPT_COMMAND='__seen=$?'\n")
    term.run("(exit 7)")
    term.run("echo seen=$__seen", "seen=7")
    term.run("true")
    term.run("echo seen=$__seen", "seen=0")


def test_question_is_redacted(ctx):
    """A secret in the question, from the prompt line or typed later, is not sent."""
    term = ctx.terminal()
    ctx.clear_requests()
    term.send('curl -H "Authorization: Bearer abcdefgh12345678" x')
    term.send(CTRL_G)
    term.wait_text("enter: use command")
    flat = term.text().replace("\n", " ").replace("│", "")
    check("1 secret was replaced" in flat, f"no notice:\n{term.text()}")
    term.send("and GITHUB_TOKEN=zzzz9999 here\r")
    term.wait_text("Mock answer 2")
    term.wait_text("enter: use command")
    flat = term.text().replace("\n", " ").replace("│", "")
    check("2 secrets were replaced" in flat, f"the notice did not update:\n{term.text()}")
    term.send(ESC)
    term.wait_gone(HINT)
    sent = json.dumps(ctx.requests())
    check("abcdefgh12345678" not in sent and "zzzz9999" not in sent, "a secret was sent")


def test_private_key_on_one_line(ctx):
    """A key stored on one line, as in a service-account file, is not sent."""
    term = ctx.terminal()
    ctx.clear_requests()
    line = '{"private_key": "-----BEGIN PRIVATE KEY-----\\nMIIEvQIBADANsecretbody\\n-----END PRIVATE KEY-----\\n", "client_email": "x@y.com"}'
    term.send("printf '%s\\n' '" + line + "' | sual what\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)
    content = ctx.requests()[-1]["messages"][1]["content"]
    check("MIIEvQIBADANsecretbody" not in content, f"the key was sent:\n{content}")
    check("x@y.com" in content, f"the rest was lost:\n{content}")


# --- Without a terminal, and the command line ----------------------------------


def sual_without_terminal(ctx, *args, stdin=b"", config=None, home=None, env=None):
    """Runs sual with no controlling terminal, as from a script or cron. The
    answer goes to stdout."""
    if home is None:
        home = tempfile.mkdtemp(prefix="sual-e2e-")
        ctx.homes.append(home)
        os.makedirs(os.path.join(home, ".config", "sual"))
    if config is None:
        config = f"api_key = good-key\nbase_url = http://127.0.0.1:{ctx.port}/v1\n"
    if config is not False:
        write_config(os.path.join(home, ".config", "sual", "config"), config)
    return subprocess.run(
        [os.path.join(BIN_DIR, "sual"), *args],
        env={"HOME": home, "PATH": "/usr/bin:/bin", **(env or {})},
        input=stdin,
        capture_output=True,
        start_new_session=True,  # No controlling terminal.
        timeout=30,
    )


def test_default_config_written(ctx):
    """With no config file, the first run writes the default one, private."""
    home = tempfile.mkdtemp(prefix="sual-e2e-")
    ctx.homes.append(home)
    result = sual_without_terminal(ctx, "hello", config=False, home=home)
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"no API key for groq" in result.stderr, f"stderr: {result.stderr!r}")
    path = os.path.join(home, ".config", "sual", "config")
    check(os.stat(path).st_mode & 0o777 == 0o600, f"mode {oct(os.stat(path).st_mode)}")
    check(os.stat(os.path.dirname(path)).st_mode & 0o777 == 0o700, "the directory is not private")
    with open(path) as f:
        text = f.read()
    check("provider = groq\n" in text and "model = qwen/qwen3.8-27b\n" in text, f"config:\n{text}")
    check(b"wrote the default config to " + path.encode() in result.stderr, f"stderr: {result.stderr!r}")

    # XDG_CONFIG_HOME moves it.
    xdg = os.path.join(home, "xdg")
    sual_without_terminal(ctx, "hello", config=False, home=home, env={"XDG_CONFIG_HOME": xdg})
    path = os.path.join(xdg, "sual", "config")
    check(os.path.exists(path), "the config was not written under XDG_CONFIG_HOME")

    # A file that is there is left alone.
    write_config(path, "model = mine\n")
    result = sual_without_terminal(ctx, "hello", config=False, home=home, env={"XDG_CONFIG_HOME": xdg})
    check(b"wrote" not in result.stderr, f"stderr: {result.stderr!r}")
    with open(path) as f:
        check(f.read() == "model = mine\n", "the config was overwritten")


def test_other_provider(ctx):
    """Another provider reads its own key variable, and its own thinking default."""
    config = f"provider = openai\nmodel = gpt-test\nbase_url = http://127.0.0.1:{ctx.port}/v1\n"
    result = sual_without_terminal(ctx, "hello", config=config, env={"GROQ_API_KEY": "good-key"})
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"no API key for openai. Set the OPENAI_API_KEY" in result.stderr, f"stderr: {result.stderr!r}")

    ctx.clear_requests()
    result = sual_without_terminal(ctx, "hello", config=config, env={"OPENAI_API_KEY": "good-key", "GROQ_API_KEY": "wrong"})
    check(result.returncode == 0, f"exit status {result.returncode}: {result.stderr!r}")
    check(result.stdout.decode().startswith("Mock answer 1"), f"stdout: {result.stdout!r}")
    request = ctx.requests()[-1]
    check(request["model"] == "gpt-test", f"model: {request['model']!r}")
    check("reasoning_effort" not in request and "reasoning_format" not in request, f"request: {request!r}")

    # OpenRouter asks for thinking in its own way.
    ctx.clear_requests()
    config = f"provider = openrouter\nmodel = x/y\nthinking = high\napi_key = good-key\nbase_url = http://127.0.0.1:{ctx.port}/v1\n"
    result = sual_without_terminal(ctx, "hello", config=config)
    check(result.returncode == 0, f"exit status {result.returncode}: {result.stderr!r}")
    request = ctx.requests()[-1]
    check(request["reasoning"] == {"effort": "high", "exclude": True}, f"request: {request!r}")
    check("reasoning_effort" not in request, f"request: {request!r}")


def test_local_provider_without_key(ctx):
    """A local server needs no API key, and gets no Authorization header."""
    ctx.scenario("keyless")
    config = f"provider = ollama\nmodel = qwen3\nbase_url = http://127.0.0.1:{ctx.port}/v1\n"
    result = sual_without_terminal(ctx, "hello", config=config)
    check(result.returncode == 0, f"exit status {result.returncode}: {result.stderr!r}")
    check(result.stdout.decode().startswith("Mock answer 1"), f"stdout: {result.stdout!r}")

    # custom needs a base_url.
    result = sual_without_terminal(ctx, "hello", config="provider = custom\nmodel = m\n")
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"set `base_url` for provider custom" in result.stderr, f"stderr: {result.stderr!r}")


def test_no_terminal_answer(ctx):
    """With no terminal, the answer is printed, and no proposals are asked for."""
    ctx.clear_requests()
    result = sual_without_terminal(ctx, "how do I list files")
    check(result.returncode == 0, f"exit status {result.returncode}: {result.stderr!r}")
    check(result.stdout.decode().strip() == "Mock answer 1 to: how do I list files", f"stdout: {result.stdout!r}")
    request = ctx.requests()[-1]
    check("tools" not in request, "proposals were asked for")
    check("cannot propose commands" in request["messages"][0]["content"], "the system prompt offers proposals")


def test_no_terminal_piped(ctx):
    """Piped input reaches the model with no terminal too, redacted, with a note on stderr."""
    ctx.clear_requests()
    result = sual_without_terminal(ctx, "why", stdin=b"GITHUB_TOKEN=s3cr3tvalue\nerror: it broke\n")
    check(result.returncode == 0, f"exit status {result.returncode}: {result.stderr!r}")
    check(b"1 secret was replaced with [REDACTED]" in result.stderr, f"stderr: {result.stderr!r}")
    content = ctx.requests()[-1]["messages"][1]["content"]
    check("error: it broke" in content and "s3cr3tvalue" not in content, f"content: {content!r}")


def test_no_terminal_without_question(ctx):
    result = sual_without_terminal(ctx)
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"no terminal to ask on" in result.stderr, f"stderr: {result.stderr!r}")


def test_no_terminal_errors(ctx):
    """Errors go to stderr with exit status 1. A partial answer ends its line first."""
    result = sual_without_terminal(ctx, "hi", config=f"api_key = bad\nbase_url = http://127.0.0.1:{ctx.port}/v1\n")
    check(result.returncode == 1 and result.stdout == b"", f"{result.returncode} {result.stdout!r}")
    check(b"sual: the API key was rejected (401)" in result.stderr, f"stderr: {result.stderr!r}")

    ctx.scenario("stream_error")
    result = sual_without_terminal(ctx, "hi")
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(result.stdout == b"Partial answer \n", f"stdout: {result.stdout!r}")
    check(b"sual: model overloaded" in result.stderr, f"stderr: {result.stderr!r}")


def test_command_line(ctx):
    """--help, --version, `init bash`, and the errors for bad arguments."""
    with open(os.path.join(ROOT, "build.zig.zon")) as f:
        version = next(l.split('"')[1] for l in f if l.strip().startswith(".version"))
    cases = [
        (["--help"], 0, b"Usage:", b""),
        (["-h"], 0, b"Usage:", b""),
        (["--version"], 0, f"sual {version}\n".encode(), b""),
        (["-V"], 0, f"sual {version}\n".encode(), b""),
        (["init", "bash"], 0, b"# sual integration for bash", b""),
        (["--nope"], 1, b"", b"sual: unknown option `--nope`. Try `sual --help`"),
        (["init", "zsh"], 1, b"", b"`sual init` supports only bash"),
        (["init"], 1, b"", b"`sual init` supports only bash"),
    ]
    for args, status, out, err in cases:
        result = sual_without_terminal(ctx, *args, config=False)
        check(result.returncode == status, f"{args}: exit status {result.returncode}")
        check(out in result.stdout, f"{args}: stdout {result.stdout[:200]!r}")
        check(err in result.stderr, f"{args}: stderr {result.stderr!r}")


def test_config_errors(ctx):
    """A bad config line is named with its line number. A config that cannot be read is reported."""
    result = sual_without_terminal(ctx, "hi", config="model = m\nthis is not a setting\n")
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"/.config/sual/config:2: expected `key = value`" in result.stderr, f"stderr: {result.stderr!r}")

    result = sual_without_terminal(ctx, "hi", config="answer_lines = 500\n")
    check(b"`answer_lines` must be a number from 1 to 100" in result.stderr, f"stderr: {result.stderr!r}")

    # The config path is a directory.
    home = tempfile.mkdtemp(prefix="sual-e2e-")
    ctx.homes.append(home)
    os.makedirs(os.path.join(home, ".config", "sual", "config"))
    result = sual_without_terminal(ctx, "hi", config=False, home=home)
    check(result.returncode == 1, f"exit status {result.returncode}")
    check(b"cannot read" in result.stderr and b".config/sual/config" in result.stderr, f"stderr: {result.stderr!r}")


def test_keys_without_proposals(ctx):
    """Without proposals, Up and Down scroll the answer; Page Down scrolls back;
    Ctrl+Y has nothing to copy when there is no answer; Ctrl+D quits."""
    term = ctx.terminal(hooks=False)
    ctx.scenario("long")
    term.send("sual a long one\r")
    term.wait_text("answer line 12")
    term.wait_text("esc: quit")
    check("❯" not in term.text(), "proposals were shown without the hooks")
    term.send(UP + UP)
    term.wait_text("answer line 5")
    check("answer line 12" not in term.text(), "Up did not scroll")
    term.send(b"\x1b[6~")  # Page Down
    term.wait_text("answer line 12")
    term.send(DOWN)
    term.wait_text("answer line 12")

    ctx.scenario("empty")
    term.send("again\r")
    term.wait_text("(no answer)")
    term.send(b"\x19")  # Ctrl+Y
    term.wait_text("nothing to copy")
    term.send(b"\x04")  # Ctrl+D with nothing typed
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT + "sual a long one", PROMPT.rstrip()])


def last_command_sent(ctx):
    """The previous command the last request named, or None."""
    for line in system_prompt(ctx).splitlines():
        if line.startswith("- The command the user ran last: "):
            return line[len("- The command the user ran last: "):]
    return None


def ask_with_key_binding(term, question="why"):
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send(question + "\r")
    term.wait_text("enter: use command")
    term.send(ESC)
    term.wait_gone(HINT)


def test_set_u(ctx):
    """With `set -u` in the shell, the key binding and the typed form work."""
    term = ctx.terminal(extra_rc="set -u\n")
    term.run("false")
    ctx.clear_requests()
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("why\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the command on the prompt")
    check(last_command_sent(ctx) == "false", f"last command: {last_command_sent(ctx)!r}")
    term.send(b"\x15")
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(b"\x15\r")
    check("unbound variable" not in term.text(), f"an error at the prompt:\n{term.text()}")


def test_context_first_command_kept_out_of_history(ctx):
    """In a new shell, a first command that history leaves out is not
    replaced with the last line of an older session."""
    term = ctx.terminal(extra_rc='HISTCONTROL=ignorespace\nprintf "%s\\n" "rm -rf old-thing" > "$HISTFILE"\n')
    term.run(" (exit 7)")
    ctx.clear_requests()
    ask_with_key_binding(term)
    check(last_command_sent(ctx) is None, f"sent {last_command_sent(ctx)!r}")


def test_context_history_edited_by_the_command(ctx):
    """A command that deletes its own history line is not replaced with the
    line before it."""
    term = ctx.terminal()
    term.run("echo first")
    # Deletes its own entry, the newest. ($HISTCMD would do on bash 5.1+.)
    term.run("false secret; history -d $(HISTTIMEFORMAT= history 1 | { read -r n _; echo ${n%[*]}; })")
    ctx.clear_requests()
    ask_with_key_binding(term)
    check(last_command_sent(ctx) is None, f"sent {last_command_sent(ctx)!r}")


def test_pick_kept_out_of_history(ctx):
    """A pick that HISTIGNORE keeps out of history does not throw off what
    comes after it."""
    term = ctx.terminal(extra_rc="HISTIGNORE='echo picked*'\n")
    term.send("sual go\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == CONFIRM + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(ENTER)
    term.wait_text("picked-1\n")
    # Right after it, the key binding does not name `sual go` as the last command.
    ctx.clear_requests()
    ask_with_key_binding(term)
    check(last_command_sent(ctx) is None, f"sent {last_command_sent(ctx)!r}")
    if HAS_PS0:
        # The next piping command line is still recorded.
        ctx.clear_requests()
        ask_and_quit(term, 'echo x | sual "what"')
        content = ctx.requests()[-1]["messages"][1]["content"]
        check('echo x | sual "what"' in content, f"command line missing:\n{content}")


# --- Network failures --------------------------------------------------------


def box_text(term):
    """The text inside the box, rows joined with spaces, so that a wrapped
    message can be matched whole."""
    return " ".join(box(line).strip() for line in term.used_lines())


def expect_failure(ctx, scenario, message):
    """Asks with the key binding while the server misbehaves. The error is
    shown, the question is kept for a retry, and Esc leaves no trace."""
    term = ctx.terminal()
    ctx.scenario(scenario)
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("hello\r")
    term.wait_for(lambda: "error: " + message in box_text(term), f"the error {message!r}")
    check(any(box(line) == "? hello" for line in term.lines()), f"the question was not kept:\n{term.text()}")
    check("Partial answer" not in term.text(), "a partial answer was left on screen")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])
    terminal_is_sane(term)
    return term


def test_server_error(ctx):
    expect_failure(ctx, "server_error", "the server answered 500: upstream exploded")


def test_bad_gateway(ctx):
    """An HTML error page names the status."""
    expect_failure(ctx, "bad_gateway", "the server answered 502: Bad Gateway")


def test_reply_is_not_an_event_stream(ctx):
    """A 200 that is not an event stream, such as a proxy's login page, is an error, not an empty answer."""
    expect_failure(ctx, "not_sse", "the server sent a reply that sual does not understand")


def test_bad_json_in_stream(ctx):
    expect_failure(ctx, "bad_json", "the server sent a reply that sual does not understand")


def test_error_in_stream(ctx):
    """An error object in the middle of the stream is shown, and the partial answer goes."""
    expect_failure(ctx, "stream_error", "model overloaded")


def test_connection_dropped(ctx):
    """A connection lost mid-answer is not reported as a server that cannot be reached."""
    expect_failure(ctx, "drop", "network error: the connection was lost to 127.0.0.1")


def test_stream_without_done(ctx):
    """A stream that ends without [DONE] still gives a whole answer and proposals."""
    term = ctx.terminal()
    ctx.scenario("no_done")
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("hello\r")
    term.wait_text("enter: use command")
    check("Mock answer 1 to: hello" in box_text(term), f"answer:\n{term.text()}")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the command on the prompt")


def test_split_packets(ctx):
    """Event lines that arrive a few bytes at a time are put back together."""
    term = ctx.terminal()
    ctx.scenario("split")
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("hello\r")
    term.wait_text("enter: use command", timeout=20)
    lines = [box(line) for line in term.used_lines()]
    check("Mock answer 1 to: hello" in lines, f"answer rows: {lines!r}")
    check("❯ echo picked-1 && cd /tmp" in lines and "  ls -la | head -n 3" in lines, f"proposals: {lines!r}")


def stop_while_waiting(ctx, scenario):
    """The server never answers. Esc stops the request at once."""
    term = ctx.terminal()
    ctx.scenario(scenario)
    term.send(CTRL_G)
    term.wait_text("enter: ask")
    term.send("hello\r")
    term.wait_text("esc: stop")
    time.sleep(0.5)
    start = time.time()
    term.send(ESC)
    term.wait_text("enter: ask")
    check(time.time() - start < 3, "stopping took too long")
    check(any(box(line) == "? hello" for line in term.lines()), f"the question was not handed back:\n{term.text()}")
    term.send(ESC)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "the prompt")
    check_no_trace(term, [PROMPT.rstrip()])
    terminal_is_sane(term)


def test_server_never_answers(ctx):
    stop_while_waiting(ctx, "hang")


def test_server_stalls_after_head(ctx):
    stop_while_waiting(ctx, "hang_after_head")


# --- Tests inside tmux -----------------------------------------------------

FIRST_PICK = "echo picked-1 && cd /tmp"
SECOND_PICK = "ls -la | head -n 3"


def tmux_key_binding_pick(term):
    """Ctrl+G, a question, Down, Enter. The second proposal is on the prompt."""
    term.keys("C-g")
    term.wait_text("enter: ask")
    term.send("how do I list files\r")
    term.wait_text("enter: use command")
    rows = [box(line) for line in term.lines()]
    check("❯ " + FIRST_PICK in rows, f"no first proposal:\n{term.text()}")
    check("  " + SECOND_PICK in rows, f"no second proposal:\n{term.text()}")
    term.keys("Down")
    term.wait_text("❯ " + SECOND_PICK)
    term.keys("Enter")
    term.wait_line(PROMPT + SECOND_PICK)


def tmux_typed_pick(term, question="go to tmp"):
    """A typed `sual`, Enter on the first proposal. It is on the confirm line."""
    term.send(f'sual "{question}"\r')
    term.wait_text("enter: use command")
    term.keys("Enter")
    term.wait_line(CONFIRM + FIRST_PICK)


def test_tmux_key_binding_pick(ctx):
    """In a tmux pane, Ctrl+G and a pick leave the command on the prompt line."""
    term = ctx.tmux()
    tmux_key_binding_pick(term)
    check_no_trace(term, [PROMPT + SECOND_PICK])
    term.keys("Enter")
    term.wait_text("total ")
    history = term.history()
    check(history == [SECOND_PICK], f"history is {history!r}")
    request = ctx.requests()[-1]
    check(request["tools"][0]["function"]["name"] == "propose_command", "the tool was not sent")


def test_tmux_key_binding_quit(ctx):
    """In a tmux pane, Esc erases everything and keeps the typed line."""
    term = ctx.tmux()
    term.send("largest files here")
    term.keys("C-g")
    term.wait_text("enter: use command")
    term.keys("Escape")
    term.wait_line(PROMPT + "largest files here")
    check_no_trace(term, [PROMPT + "largest files here"])


def test_tmux_typed_form(ctx):
    """In a tmux pane, a typed `sual` hands the pick to the shell, which runs it."""
    term = ctx.tmux()
    tmux_typed_pick(term)
    check_no_trace(term, [PROMPT + 'sual "go to tmp"', CONFIRM + FIRST_PICK])
    term.keys("Enter")
    term.wait_text("\npicked-1\n" + PROMPT.rstrip())
    term.send("pwd\r")
    term.wait_text("\n/tmp\n")
    history = term.history()
    check(history == ['sual "go to tmp"', FIRST_PICK, "pwd"], f"history is {history!r}")
    check(term.pending_files() == [], f"left behind: {term.pending_files()!r}")


def test_tmux_piped_input(ctx):
    """In a tmux pane, piped output and the piping command line reach the model."""
    term = ctx.tmux()
    ctx.clear_requests()
    term.send('echo some-output | sual "what is this"\r')
    term.wait_text("enter: use command")
    term.keys("Enter")
    term.wait_line(CONFIRM + FIRST_PICK)
    content = ctx.requests()[-1]["messages"][-1]["content"]
    check("some-output" in content, f"the piped output is missing: {content!r}")
    if HAS_PS0:
        check('echo some-output | sual "what is this"' in content, f"the command line is missing: {content!r}")


def test_tmux_split_pane(ctx):
    """A pane made by a split has its own shell. The pick goes to that shell."""
    term = ctx.tmux()
    first = term.pane
    term.split()
    check(term.pane != first, "the split made no new pane")
    tmux_key_binding_pick(term)
    term.keys("C-u")
    term.wait_prompt()
    tmux_typed_pick(term)
    term.keys("Enter")
    term.wait_text("\npicked-1\n")
    # The first pane saw nothing of it.
    term.pane = first
    check(term.used_lines() == [PROMPT.rstrip()], f"the first pane is {term.used_lines()!r}")
    term.send("\r")
    term.wait_for(lambda: term.used_lines() == [PROMPT.rstrip()] * 2, "a second empty prompt")


def test_tmux_inherited_settings(ctx):
    """tmux was started from a shell with the integration. A pane that loads
    it too must use its own shell, not the one tmux was started from."""
    outer_dir = tempfile.mkdtemp(prefix="sual-e2e-outer-")
    ctx.homes.append(outer_dir)
    term = ctx.tmux(server_env={"SUAL_SHELL_PID": str(os.getpid()), "SUAL_STATE_DIR": outer_dir})
    tmux_key_binding_pick(term)
    term.keys("C-u")
    term.wait_prompt()
    tmux_typed_pick(term)
    term.keys("Enter")
    term.wait_text("\npicked-1\n")
    check(os.listdir(outer_dir) == [], f"the outer shell got {os.listdir(outer_dir)!r}")


def test_tmux_login_shell_without_integration(ctx):
    """tmux's default pane is a login shell, which does not read ~/.bashrc. It
    inherits the settings of the shell that started tmux. sual must not offer
    a command it cannot deliver, and must say what is wrong."""
    outer_dir = tempfile.mkdtemp(prefix="sual-e2e-outer-")
    ctx.homes.append(outer_dir)
    term = ctx.tmux(
        login=True,
        server_env={"SUAL_SHELL_PID": str(os.getpid()), "SUAL_STATE_DIR": outer_dir},
    )
    ctx.clear_requests()
    term.send('sual "how do I list files"\r')
    term.wait_text("type: follow up")
    check("echo picked" not in term.text(), "a proposal is shown that cannot be delivered")
    term.keys("Escape")
    term.wait_text("has not loaded the")
    term.wait_text('eval "$(sual init bash)"')
    term.wait_prompt()
    check(HINT not in term.text(), f"the chat was not erased:\n{term.text()}")
    check("tools" not in ctx.requests()[-1], "the tool was sent")
    check(os.listdir(outer_dir) == [], f"the outer shell got {os.listdir(outer_dir)!r}")

    # Loading the integration in the pane, as the note says, makes it work.
    term.send('eval "$(sual init bash)"\r')
    term.send("clear\r")
    term.wait_for(lambda: term.used_lines() == [PROMPT.rstrip()], "a cleared pane")
    tmux_typed_pick(term)
    term.keys("C-c")
    term.wait_prompt()
    tmux_key_binding_pick(term)
    check(os.listdir(outer_dir) == [], f"the outer shell got {os.listdir(outer_dir)!r}")


def test_tmux_state_dir_removed(ctx):
    """The runtime directory can go away under a pane that lives on, for
    example at logout. A pick must still reach the shell."""
    term = ctx.tmux()
    check(os.path.isdir(term.state_dir), "the integration made no state directory")
    shutil.rmtree(term.state_dir)
    tmux_typed_pick(term)
    term.keys("Enter")
    term.wait_text("\npicked-1\n")
    check(os.stat(term.state_dir).st_mode & 0o777 == 0o700, "the new state directory is not private")


def test_tmux_extended_keys(ctx):
    """With tmux's extended keys on, Ctrl+G still opens sual, and the keys
    inside sual still work."""
    term = ctx.tmux(options=["set -s extended-keys always"])
    tmux_key_binding_pick(term)
    term.keys("C-u")
    term.wait_prompt()
    term.keys("C-g")
    term.wait_text("enter: ask")
    ctx.scenario("slow")
    term.send("slow question\r")
    term.wait_text("This will take a while")
    term.keys("C-c")  # Stops the request and hands the question back.
    term.wait_text("enter: ask")
    term.keys("C-c")  # Quits.
    term.wait_prompt()
    check_no_trace(term, [PROMPT.rstrip()])


TESTS = [value for name, value in sorted(globals().items()) if name.startswith("test_")]

# No test needs more than a minute. One that takes longer is stuck.
TEST_TIMEOUT = int(os.environ.get("SUAL_TEST_TIMEOUT", "120"))


class TimedOut(Exception):
    pass


def on_alarm(signum, frame):
    raise TimedOut()


def run_one(test, ctx):
    """Runs one test. Returns its result line and whether it failed."""
    name = test.__name__[len("test_"):]
    signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(TEST_TIMEOUT)
    try:
        test(ctx)
        line, failed = f"ok    {name}", False
    except Skip as skip:
        line, failed = f"skip  {name}: {skip}", False
    except Failure as failure:
        line, failed = f"FAIL  {name}\n      {failure}", True
    except TimedOut:
        line, failed = f"FAIL  {name}\n      took longer than {TEST_TIMEOUT} seconds", True
    except Exception:
        # A bug in the test itself, or an error it did not expect. It fails
        # this test only.
        trace = traceback.format_exc().rstrip().splitlines()[-12:]
        line, failed = f"FAIL  {name}\n      unexpected error:\n" + "\n".join("      " + l for l in trace), True
    finally:
        signal.alarm(0)
    # A test that cannot be cleaned up after fails too, with its own result.
    try:
        ctx.cleanup()
    except Exception as error:
        if not failed:
            line = f"FAIL  {name}"
        line, failed = f"{line}\n      cleanup failed: {error}", True
    return line, failed


def run_tests(tests):
    """Runs tests one after the other with a mock server of their own.
    Prints a line for each. Returns the number that failed."""
    log_dir = tempfile.mkdtemp(prefix="sual-e2e-log-")
    log_path = os.path.join(log_dir, "requests.jsonl")
    open(log_path, "w").close()
    server = subprocess.Popen(
        [sys.executable, os.path.join(ROOT, "test", "mock_server.py"), log_path],
        stdout=subprocess.PIPE,
        text=True,
    )
    failed = 0
    try:
        port = int(server.stdout.readline())
        ctx = Context(port, log_path)
        for test in tests:
            line, test_failed = run_one(test, ctx)
            failed += test_failed
            print(line, flush=True)
    finally:
        server.kill()
        server.wait()
        shutil.rmtree(log_dir, ignore_errors=True)
    return failed


def run_parallel(tests, jobs):
    """Splits the tests over `jobs` worker processes. Each runs its share
    with a mock server of its own. Returns the number that failed."""
    groups = [tests[i::jobs] for i in range(jobs)]
    workers = [
        subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "--worker", *(t.__name__[len("test_"):] for t in group)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        for group in groups if group
    ]
    lines = []
    failed = 0
    for worker in workers:
        output, _ = worker.communicate()
        # A worker's last line is its count of failures.
        *body, count = output.rstrip("\n").split("\n") or ["0"]
        try:
            failed += int(count)
        except ValueError:
            body.append(count)
            failed += 1
            body.append(f"FAIL  a worker stopped unexpectedly (exit status {worker.returncode})")
        lines.extend(body)
    # The same order as a serial run: by test name.
    blocks = []
    for line in lines:
        if line[:6] in ("ok    ", "skip  ", "FAIL  ") or not blocks:
            blocks.append([line])
        else:
            blocks[-1].append(line)
    for block in sorted(blocks, key=lambda b: b[0][6:]):
        print("\n".join(block))
    return failed


def main():
    parser = argparse.ArgumentParser(description="End-to-end tests for sual.")
    parser.add_argument("names", nargs="*", help="tests to run, without the test_ prefix; all by default")
    parser.add_argument(
        "-j", "--jobs", type=int, default=min(4, os.cpu_count() or 1),
        help="how many tests to run at once (default: up to 4)",
    )
    parser.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if not os.path.exists(os.path.join(BIN_DIR, "sual")):
        sys.exit("zig-out/bin/sual not found. Run `zig build` first.")
    known = {t.__name__[len("test_"):]: t for t in TESTS}
    unknown = [n for n in args.names if n not in known]
    if unknown:
        sys.exit(f"unknown test: {', '.join(unknown)}")
    tests = [known[n] for n in args.names] if args.names else TESTS

    if args.worker:
        # Run by run_parallel: the results, then the count of failures.
        print(run_tests(tests), flush=True)
        return
    if args.jobs > 1 and len(tests) > 1:
        failed = run_parallel(tests, min(args.jobs, len(tests)))
    else:
        failed = run_tests(tests)
    print(f"\n{failed} failed" if failed else "\nall passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
