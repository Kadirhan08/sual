# sual

Quick LLM help for terminal work, inside the terminal.

You ask a question. sual shows a short answer and, when it helps, a few
proposed commands. You pick one, and it lands on your prompt line as if you
had typed it. You press Enter, and your own shell runs it.

```
$ ▌                                  press Ctrl+G
╭─ sual ─ ? how do I find the largest files here ──────────────────────╮
│ Use du to list sizes, then sort them. The second one lists only      │
│ files.                                                               │
│ ❯ du -ah . | sort -rh | head -n 20                                   │
│   find . -type f -printf '%s %p\n' | sort -rn | head -n 20           │
├──────────────────────────────────────────────────────────────────────┤
│ ?                                                                    │
╰─ enter: use command   up/down: select   type: follow up   esc: quit ─╯
```

The box is drawn in color. Set `NO_COLOR` to turn the colors off. When the
locale is not UTF-8, the box is drawn in plain ASCII (`+`, `-`, `|`).

After Enter, the answer is gone and the prompt holds the command:

```
$ du -ah . | sort -rh | head -n 20▌
```

## What it is, and what it is not

* **A helper, not an agent.** The model never runs anything. It has one
  tool, `propose_command`, and a proposal is only shown to you.
* **You run the command.** sual puts the chosen command on your prompt line.
  The real shell runs it, so history, `cd`, aliases, and environment
  variables all work.
* **No trace.** When the interaction ends, everything sual drew is erased.
  The chosen command sits in your history like any other command.
* **For quick questions.** The model is told to answer in a few lines, and
  only the last few lines of the answer are shown. There is no view for
  long answers.
* **Nothing is saved.** A conversation lives for one call. You can ask
  follow-ups inside that call. The next call starts from nothing.
* **Secrets stay out.** Tokens, API keys and passwords in what sual sends
  are replaced with `[REDACTED]` first. See [What is sent](#what-is-sent).

Linux and bash only. The recommended model is Qwen 3.8 27B on Groq, and it
is what the default config uses. It is not the only option: sual works with
OpenAI, OpenRouter, Anthropic, Gemini, Mistral, DeepSeek, a local Ollama or
LM Studio, and any other OpenAI-compatible endpoint. See
[Providers and models](#providers-and-models).

## Install

sual has package repositories for Arch Linux, CachyOS, Fedora, Raspberry
Pi OS, Debian and Ubuntu, on `x86_64` and `aarch64`. The steps for each are
at **<https://kadirhan08.github.io/sual/>**. Every package and repository
index is signed with this key:

```
FA55C2E200D26D37F4CBFA7BA45A8FA9B51F6399
```

pacman shows this fingerprint when you trust the key, and dnf when you
install for the first time. Check that it matches. In short:

**Arch Linux, CachyOS, Arch Linux ARM.** Trust the signing key, add the
repository to `/etc/pacman.conf`, and install:

```bash
curl -fsSL https://kadirhan08.github.io/sual/sual.asc | sudo pacman-key --add -
sudo pacman-key --lsign-key FA55C2E200D26D37F4CBFA7BA45A8FA9B51F6399
```

```
[sual]
Server = https://kadirhan08.github.io/sual/arch/$arch
```

```bash
sudo pacman -Sy sual
```

**Fedora**, x86_64 and aarch64:

```bash
sudo curl -fsSL -o /etc/yum.repos.d/sual.repo https://kadirhan08.github.io/sual/sual.repo
sudo dnf install sual
```

**Raspberry Pi 5** with the 64-bit Raspberry Pi OS, and Debian and Ubuntu:

```bash
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL -o /etc/apt/keyrings/sual.gpg https://kadirhan08.github.io/sual/sual.gpg
sudo curl -fsSL -o /etc/apt/sources.list.d/sual.list https://kadirhan08.github.io/sual/sual.list
sudo apt update && sudo apt install sual
```

The 32-bit Raspberry Pi OS is not supported. On Arch Linux ARM or Fedora, a
Pi 5 uses the `aarch64` packages.

**Anything else.** Each [release](https://github.com/Kadirhan08/sual/releases)
has static binaries for `x86_64` and `aarch64` Linux, and the same packages.
Unpack the `.tar.gz` for your architecture and put `sual` on your `PATH`,
for example in `~/.local/bin`. The binary is static, so it runs on any Linux.

The packages install `/usr/bin/sual`, and besides it only the README and
the license.
They do not change `~/.bashrc`; add the line below yourself.
`packaging/README.md` says how the packages and repositories are made.

To build it yourself, you need Zig 0.17:

```bash
zig build
```

```bash
install -m 755 zig-out/bin/sual ~/.local/bin/sual
```

The build is optimized with runtime safety checks on (`safe`) by default.
Pass `-Doptimize=debug` for a development build, or `-Doptimize=fast` or
`-Doptimize=small` for the other modes. `-Dstrip` leaves out debug info, as
the release builds do.

Add this line to `~/.bashrc`:

```bash
eval "$(sual init bash)"
```

The line sets up the Ctrl+G key binding and the hooks that let sual place a
command on your prompt line. It needs bash 4.0 or newer. Some parts need a
newer bash:

* bash 4.4: recording the piping command line, the previous command for a
  typed `sual`, and a confirm line that looks like your prompt (before 4.4
  it is `$ `). Ctrl+G sends the previous command on any version.
* bash 5.1: `PROMPT_COMMAND` as an array. Before 5.1, bash runs only the
  first element of an array, and sual's hook joins that element.

CI runs the end-to-end tests with bash 4.3, 4.4, 5.0, 5.1, 5.2 and 5.3.

Without this line, sual still works as a typed command, but it is a chat
only: it shows no proposed commands, because it has no way to place one.

### tmux and other multiplexers

Every shell must load the line itself. A new tmux pane is a login shell by
default. A login shell reads `~/.bash_profile` (or `~/.profile`), not
`~/.bashrc`. So make sure `~/.bash_profile` loads `~/.bashrc`:

```bash
[[ -f ~/.bashrc ]] && . ~/.bashrc
```

The same holds for herdr and for any program that starts a shell for you.

A shell that did not load the line still inherits `SUAL_SHELL_PID` and
`SUAL_STATE_DIR` from the shell that started tmux. sual checks that the
shell they name is the one it runs in. If it is not, sual shows no
proposed commands and prints a note that says why.

## API key and config

The config file is `~/.config/sual/config`. If `XDG_CONFIG_HOME` is set,
the file is `$XDG_CONFIG_HOME/sual/config`. When the file is missing, the
first run of sual writes the default one there, private to you (mode
`600`), and says so. It never changes a file that is there.

With the default config, sual needs a Groq API key. It reads the key from
these places, and the first one set wins:

1. The `SUAL_API_KEY` environment variable, for any provider.
2. The provider's own environment variable: `GROQ_API_KEY` for Groq.
3. `api_key` in the config file.

The config file holds `key = value` lines. Lines that start with `#` are
comments. Every key is optional. This is the default file, without its
comments:

```
provider = groq
model = qwen/qwen3.8-27b
thinking = low
# api_key =
# base_url = https://api.groq.com/openai/v1
# context = on
# answer_lines = 6
# pipe_lines = 200
# pipe_bytes = 32768
```

| Key | Meaning |
| --- | --- |
| `provider` | Where requests go. See [Providers and models](#providers-and-models). The default is `groq`. |
| `model` | The model ID, as the provider names it. Only `groq` has a default, `qwen/qwen3.8-27b`; it is a preview on Groq, so the ID may change. |
| `thinking` | The thinking effort: `off`, `low`, `medium`, `high`, or `default`, which leaves it to the provider. Thinking is never shown. The default is `low` for Groq and `default` for the others. |
| `api_key` | The API key. |
| `base_url` | The OpenAI-compatible endpoint. Each provider has its own, so set it only to change it. |
| `context` | `on` or `off`. Whether to tell the model about your session. See [What is sent](#what-is-sent). |
| `answer_lines` | How many lines of the answer are shown before Ctrl+O. |
| `pipe_lines` | Piped input keeps this many lines from the start and this many from the end. |
| `pipe_bytes` | Piped input is cut to at most this many bytes, at least 1024. A line too long for it is cut, not dropped. |

The key is sent only to `base_url`. A provider's variable is read only for
that provider: with `provider = openai`, `GROQ_API_KEY` is never sent. If
you put the key in the file, keep the file private:
`chmod 600 ~/.config/sual/config`. When the file holds the key and other
users can read it, sual shows a warning in its box.

### Providers and models

**Qwen 3.8 27B on Groq is the recommended setup.** Groq serves it fast,
which matters for a helper you call in the middle of your work, and it
handles short answers and command proposals well. It is the setup sual is
built around, and the one the default config uses.

Any other model works too, as long as its provider serves an
OpenAI-compatible chat completions endpoint with streaming. To propose
commands, the model must support tool calls; without them, sual still
answers. Set `provider` and `model`:

```
provider = openai
model = gpt-5-mini
```

| `provider` | Endpoint | Key variable | `thinking` is sent as |
| --- | --- | --- | --- |
| `groq` | `https://api.groq.com/openai/v1` | `GROQ_API_KEY` | `reasoning_effort`, with `reasoning_format: hidden` |
| `openai` | `https://api.openai.com/v1` | `OPENAI_API_KEY` | `reasoning_effort` |
| `openrouter` | `https://openrouter.ai/api/v1` | `OPENROUTER_API_KEY` | `reasoning: {effort, exclude: true}` |
| `anthropic` | `https://api.anthropic.com/v1` | `ANTHROPIC_API_KEY` | not sent |
| `gemini` | `https://generativelanguage.googleapis.com/v1beta/openai` | `GEMINI_API_KEY` | `reasoning_effort` |
| `mistral` | `https://api.mistral.ai/v1` | `MISTRAL_API_KEY` | not sent |
| `deepseek` | `https://api.deepseek.com/v1` | `DEEPSEEK_API_KEY` | not sent |
| `ollama` | `http://localhost:11434/v1` | none needed | `reasoning_effort` |
| `lmstudio` | `http://localhost:1234/v1` | none needed | `reasoning_effort` |
| `custom` | set `base_url` | none needed | `reasoning_effort` |

Notes:

* `custom` is for any other OpenAI-compatible server, such as vLLM,
  llama.cpp's `llama-server`, Together or Fireworks. Set `base_url` to the
  part before `/chat/completions`. A key, if the server wants one, goes in
  `SUAL_API_KEY` or `api_key`.
* `ollama`, `lmstudio` and `custom` send no `Authorization` header when no
  key is set. With a key, they send it.
* `thinking = off` sends the effort `none`. Not every model accepts every
  effort, and a model that does not think may refuse the field altogether.
  If the provider answers with an error about it, set `thinking = default`,
  which sends nothing.
* A model that writes its thinking into the answer inside `<think>` tags,
  as some local models do, still shows only the answer.
* `http://` endpoints are fine for a local server. Do not use one for a
  remote server with a key: the key would cross the network in plain text.

## Usage

### Ctrl+G

Press Ctrl+G at the prompt, type a question, and press Enter.

If you already typed something on the prompt line, that text is the
question. If you quit without picking a command, the line stays as it was.

Nothing from the interaction enters your history.

### `sual "question"`

```bash
sual "how do I undo the last git commit"
```

A picked command appears on a line that looks like your prompt. You can
edit it. Enter runs it. Ctrl+C, or an empty line, runs nothing.

The `sual ...` line you typed stays in your history, like any typed
command. The picked command is added after it.

Quote the question if it holds characters the shell treats specially, such
as `?`, `*`, or `'`.

### Piping

```bash
make 2>&1 | sual "why does this fail"
```

The model sees what was piped in. With the hooks set up, it also sees the
command line that did the piping.

Long output is cut. sual keeps the first 200 lines and the last 200 lines,
and puts a marker in between that says how many lines were removed. If
what is left is still more than 32 KiB, more lines go from the middle.
Terminal escape codes and other non-text bytes are removed. A single line
longer than 4096 bytes is cut too. Secrets are replaced with `[REDACTED]`.

If you give no question, sual asks for one.

### Keys

| Key | Action |
| --- | --- |
| Enter | Ask the typed question. With nothing typed, use the selected command. |
| Up, Down, Tab | Select a proposed command. With no commands, Up and Down scroll the answer. |
| Ctrl+O | Show the whole answer, as far as the screen allows. Press it again for the short view. |
| Page Up, Page Down | Scroll the answer. |
| Ctrl+Y | Copy the selected command to the clipboard, or the answer when there are no commands. |
| Esc, Ctrl+C | Quit. While an answer is arriving, stop it and get the question back. |
| Ctrl+D | Quit, when nothing is typed. |
| Left, Right, Home, End, Ctrl+A, Ctrl+E | Move in the question. |
| Ctrl+W, Ctrl+U, Ctrl+K | Delete a word, to the start, to the end. |

Ctrl+Y copies with the OSC 52 terminal sequence, so it works over ssh too.
Most terminals support it. Some ask first, or need it turned on. In tmux,
set `set -g set-clipboard on`.

## What is sent

sual sends your question to `base_url`, the provider's endpoint, with:

* **Piped output**, cut as described under [Piping](#piping), and the
  command line that did the piping, when the hooks recorded it.
* **Session context**, unless `context = off`: the working directory (your
  home directory is written as `~`), the distribution name from
  `/etc/os-release`, and the command you ran before asking, with its exit
  status. The last two need the shell integration, and for a typed `sual`
  bash 4.4. The previous command is sent only when it is known to be the
  last one that ran: one history entry came since the prompt before. A
  command kept out of history (a leading space with
  `HISTCONTROL=ignorespace`, a repeat with `ignoredups`, `HISTIGNORE`) is
  not sent, and neither is an older one in its place; nor is anything after
  `history -d`, `-c` or `-n` changed the list, nor anything in a new shell
  before its first command. The exit status is left out when other code
  runs before sual's hook in `PROMPT_COMMAND`, because `$?` is then that
  code's status.

Before anything is sent, the question included, sual replaces likely
secrets with `[REDACTED]`:

* tokens with a known prefix, such as `gsk_`, `ghp_`, `github_pat_`, `sk-`,
  `sk_live_`, `AKIA`, `xoxb-`, `glpat-`, and JSON Web Tokens,
* the value of a key whose name ends in `password`, `secret`, `token`,
  `api_key`, `access_key`, `credentials` and the like, in `KEY=value`,
  `key: value` and JSON forms,
* the credentials in an `Authorization` header, whatever the scheme, and
  the token after `Bearer` or `Basic`,
* the password in a URL such as `https://user:pass@host`,
* passwords on command lines: `-u user:pass`, `mysql -ppass`,
  `sshpass -p pass`,
* PEM private keys, both as a block of lines and stored on one line, as in
  a service-account JSON file.

The box says how many secrets were replaced in what was sent. This is a safety net, not a
guarantee: a secret in an unusual shape can still get through, so do not
pipe files that are mostly secrets.

## How a command reaches your prompt

**From Ctrl+G.** The binding is made with `bind -x`, so readline runs a
shell function directly. sual draws on `/dev/tty` and prints the chosen
command on stdout. The function assigns it to `READLINE_LINE`, and readline
redraws the prompt with the command on it.

**From a typed `sual`.** A typed command, and above all one at the end of a
pipeline, cannot change the prompt line of the shell that started it. So
sual saves the chosen command to a private file. The `PROMPT_COMMAND` hook
finds it, shows it on an editable line that looks like the prompt, and runs
it with `eval` in the shell itself when you press Enter. It also adds it to
history.

At each prompt, the `PROMPT_COMMAND` hook notes the exit status of the last
command and whether its line went into history. The `PS0` hook writes that
to a file for a typed `sual`, with the line that is running and the one
before it. The key binding passes the previous command and its status to
sual directly. The hook leaves `$?` as it found it for code that runs after
it in `PROMPT_COMMAND`. Before bash 5.1 the hook runs `history 1` once at
each prompt to read the newest history number; from 5.1 on, `HISTCMD`
gives it.

The hooks keep their files in `$XDG_RUNTIME_DIR/sual-$UID`, or in
`/tmp/sual-$UID` when `XDG_RUNTIME_DIR` is not set. The directory is
private to you. If the directory goes away while a shell is still open, as
`$XDG_RUNTIME_DIR` does at logout under a tmux server that lives on, sual
makes it again. The hooks leave an existing `PROMPT_COMMAND` and `PS0` in
place.

## Limits

* After a command picked from a typed `sual` runs, `$?` in your next prompt
  holds the exit status of the `sual` line, not of the picked command.
* The command line of a pipeline comes from `history 1`. If your history
  settings drop the line, for example `HISTCONTROL=ignorespace` with a
  leading space, sual sends the piped output without the command line.
* If the terminal gets narrower while sual is open, sual assumes the
  terminal rewraps its lines. A terminal that does not, such as xterm, may
  leave a line behind.
* HTTP proxies are not supported. sual ignores `https_proxy` and connects
  to the provider directly. Zig 0.17's HTTP client does not start TLS inside a
  proxy tunnel, so using the proxy would send the API key in plain text.

## Development

```bash
zig build test
```

```bash
zig build && python3 test/e2e.py
```

The unit tests cover the config and loading it, the trimming, the
redaction, the request and the stream parser, the conversation (with a fake
server in place of the HTTP client: follow-ups, a failed turn, a cancelled
one), the text layout, and the frames the UI draws. Some are randomized with
a fixed seed, so a failure always reproduces: thousands of random frames
must fit the screen and the box, random input must keep the trimmer's counts
and limits, and secrets planted in random text must never survive.

The end-to-end tests need `pip install pyte`. They start a real interactive
bash in a pseudo-terminal, with a terminal emulator on the other side and a
mock server in place of the provider. They press keys, then check the screen, the
shell history, and the requests the server received. They cover the key
binding, the typed form, pipes, follow-ups, errors, a stopped request,
`SIGTERM`, the bottom of the screen, small screens, a resize, the session
context and when it is left out, redaction of piped input and of the
question, the byte limit, the config warning, writing the default config, other
providers and their key variables, a local server without a key, `$?` for
other prompt code,
expanding and scrolling, and copying. They also cover a server that fails:
an error status, an HTML page, a reply that is not an event stream, broken
JSON, an error mid-stream, a connection lost mid-answer, a stream without
`[DONE]`, events split into tiny packets, and a server that never answers.

The tests named `tmux_*` run the same way inside tmux. Each starts a tmux
server of its own, sends keys to a pane with `send-keys`, and reads the pane
with `capture-pane`. They cover the key binding, the typed form, pipes, a
split pane, a pane that inherits the settings of the shell that started
tmux, a login-shell pane that did not load the integration, a state
directory that was removed, and tmux's extended keys. They are skipped when
tmux is not installed.

Run some tests by name, without the `test_` prefix. By default up to four
run at once, each worker with a mock server of its own; `-j 1` runs them one
after the other:

```bash
python3 test/e2e.py -j 1 typed_form piped_input
```

A test that raises an unexpected error, or takes longer than two minutes,
fails on its own, and the rest still run. These variables change what is
tested:

| Variable | Meaning |
| --- | --- |
| `SUAL_TEST_BASH` | The bash to test with. Tests for a feature it lacks are skipped. |
| `SUAL_TEST_BIN_DIR` | The directory that holds the `sual` binary, instead of `zig-out/bin`. |
| `SUAL_TEST_TIMEOUT` | Seconds before a test counts as stuck. |

A test sets how the mock server answers with `ctx.scenario(name)`. The
scenarios are listed at the top of `test/mock_server.py`.

### Coverage

`test/coverage.py` measures line coverage of the unit tests and the
end-to-end tests together. It needs [kcov](https://github.com/SimonKagstrom/kcov)
43 or newer, on `PATH` or in `KCOV`:

```bash
python3 test/coverage.py
```

It builds a debug binary with LLVM (`-Doptimize=debug -Dllvm`) into
`zig-out/coverage/build`, runs the unit tests (`zig build test-exe`) and then
every call of `sual` in the end-to-end tests under kcov, and prints the
coverage of each source file. Test code is not counted. Zig compiles only the
code something uses, so code that nothing calls has no lines to count. The
HTML report is `zig-out/coverage/merged/index.html`. CI runs it in the
`coverage` job, which puts the table on the job's summary page and the
report in an artifact.

| File | Contents |
| --- | --- |
| `src/main.zig` | Arguments, config loading, piped input, and how a pick is delivered. |
| `src/config.zig` | The providers, the config file and its defaults. |
| `src/trim.zig` | Cleaning and cutting piped input. |
| `src/redact.zig` | Replacing secrets with `[REDACTED]`. |
| `src/prompt.zig` | The system prompt and the first user message. |
| `src/chat.zig` | The request, the streamed reply, and the proposal tool. |
| `src/session.zig` | One conversation, and the task that runs a request. |
| `src/tty.zig` | `/dev/tty`, raw mode, and keys. |
| `src/text.zig` | Display width and word wrapping. |
| `src/ui.zig` | The region below the prompt. |
| `src/init.bash` | The output of `sual init bash`. |

### Releases

The version is set in `build.zig.zon` only. To release, bump `.version`
there, commit, and push a matching tag:

```bash
git tag v0.2.0
```

```bash
git push origin v0.2.0
```

The release workflow runs the tests, builds static binaries for `x86_64`
and `aarch64` Linux, makes `.deb`, `.rpm` and pacman packages of them, and
publishes it all on a GitHub release with SHA-256 sums. Then it signs the
packages and updates the package repositories on GitHub Pages. It stops if
the tag does not match the version. The signing key and Pages need setting
up once, as `packaging/README.md` says.

## License

sual is under the [MIT License](LICENSE). Copyright (c) 2026 Kadirhan Özdemir.
