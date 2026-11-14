#!/usr/bin/env python3
"""End-to-end tests for sual.

Each test starts a real interactive bash in a pseudo-terminal, with a
terminal emulator (pyte) on the other side, and a mock server in place of
Groq. The tests then press keys and look at the screen, the shell history,
and the requests the server received.

Run:  zig build && python3 test/e2e.py [test name ...]
Needs: python3, bash, and `pip install pyte`.
"""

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
import time
import fcntl
import termios

import pyte

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN_DIR = os.path.join(ROOT, "zig-out", "bin")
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


class Terminal:
    """bash in a pty, with a screen we can read."""

    def __init__(self, home, port, hooks=True, cols=80, rows=24, api_key="good-key", extra_rc=""):
        self.home = home
        self.cols, self.rows = cols, rows
        self.screen = pyte.Screen(cols, rows)
        self.stream = pyte.ByteStream(self.screen)

        config_dir = os.path.join(home, ".config", "sual")
        os.makedirs(config_dir, exist_ok=True)
        with open(os.path.join(config_dir, "config"), "w") as f:
            f.write(f"api_key = {api_key}\nbase_url = http://127.0.0.1:{port}/v1\n")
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
            os.execve("/bin/bash", ["bash", "--noprofile", "--rcfile", rc, "-i"], env)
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
        try:
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
        except OSError:
            pass
        os.close(self.fd)


class Context:
    def __init__(self, port, log_path):
        self.port = port
        self.log_path = log_path
        self.terminals = []
        self.homes = []

    def terminal(self, **kwargs):
        home = tempfile.mkdtemp(prefix="sual-e2e-")
        self.homes.append(home)
        term = Terminal(home, self.port, **kwargs)
        self.terminals.append(term)
        return term

    def requests(self):
        with open(self.log_path) as f:
            return [json.loads(line) for line in f]

    def clear_requests(self):
        open(self.log_path, "w").close()

    def cleanup(self):
        for term in self.terminals:
            term.close()
        for home in self.homes:
            shutil.rmtree(home, ignore_errors=True)
        self.terminals, self.homes = [], []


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
    expected = PROMPT + "echo picked-1 && cd /tmp"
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
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(CTRL_C)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT.rstrip(), "a fresh prompt")
    check("picked-1\n" not in term.text(), "the command ran after Ctrl+C")

    term.send("sual second\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")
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
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")
    content = ctx.requests()[-1]["messages"][1]["content"]
    check("/nope" in content and content.endswith("fix this"), f"bad request:\n{content}")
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
    os.remove(os.path.join(term.home, ".config", "sual", "config"))
    term.run("sual hello")
    check("GROQ_API_KEY" in term.text(), f"the variable is not named:\n{term.text()}")
    check(".config/sual/config" in term.text().replace("\n", ""), "the file is not named")
    term.run("clear")
    term.send(CTRL_G)
    term.wait_text("no API key")
    terminal_is_sane(term)


def test_network_error(ctx):
    """A server that is not there shows an error and leaves no trace."""
    term = ctx.terminal()
    with open(os.path.join(term.home, ".config", "sual", "config"), "w") as f:
        f.write("api_key = k\nbase_url = http://127.0.0.1:9/v1\n")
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
    term.send("sual ratelimit\r")
    term.wait_text("error: rate limit reached (429): Rate limit reached")
    term.send(ESC)
    term.wait_gone(HINT)


def test_killed(ctx):
    """SIGTERM while the UI is open restores the terminal."""
    term = ctx.terminal()
    term.send("sual a slow one\r")
    term.wait_text("This will take a while")
    subprocess.run(["pkill", "-TERM", "-P", str(term.pid), "sual"], check=True)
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
    check("[ps0]" in term.text(), "the old PS0 is gone")
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(ENTER)
    term.wait_text("picked-1")
    term.run("echo count=$__count", "count=3")


def test_array_prompt_command(ctx):
    term = ctx.terminal(extra_rc="PROMPT_COMMAND=('__a=1' '__b=2')\n")
    term.run('echo "${#PROMPT_COMMAND[@]} $__a $__b"', "3 1 2")
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")


def test_declare_is_global(ctx):
    """The picked command runs at the top level, not inside a function."""
    term = ctx.terminal()
    term.send("sual hi\r")
    term.wait_text("enter: use command")
    term.send(ENTER)
    term.wait_for(lambda: term.line_at_cursor() == PROMPT + "echo picked-1 && cd /tmp", "the confirm line")
    term.send(b"\x15" + b"declare sual_test_var=kept\r")
    term.run("echo var=$sual_test_var", "var=kept")


TESTS = [value for name, value in sorted(globals().items()) if name.startswith("test_")]


def main():
    if not os.path.exists(os.path.join(BIN_DIR, "sual")):
        sys.exit("zig-out/bin/sual not found. Run `zig build` first.")
    wanted = sys.argv[1:]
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
        for test in TESTS:
            name = test.__name__[len("test_"):]
            if wanted and name not in wanted:
                continue
            try:
                test(ctx)
                print(f"ok    {name}")
            except Failure as failure:
                failed += 1
                print(f"FAIL  {name}\n      {failure}")
            finally:
                ctx.cleanup()
    finally:
        server.kill()
        shutil.rmtree(log_dir, ignore_errors=True)
    print(f"\n{failed} failed" if failed else "\nall passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
