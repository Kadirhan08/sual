# sual integration for bash. Install it with this line in ~/.bashrc:
#
#   eval "$(sual init bash)"
#
# It does three things:
#   1. Ctrl+G opens sual. A chosen command lands on the prompt line.
#   2. A command chosen from a typed `sual ...` or `command | sual ...` is
#      shown on a prompt-like line. Enter runs it in this shell.
#   3. PS0 records each command line and the exit status of the one before
#      it, so sual knows what was piped to it and what ran last.

if [[ $- != *i* ]]; then
  : # Not an interactive shell. There is nothing to set up.
elif [[ -z ${BASH_VERSINFO[0]-} ]] || ((BASH_VERSINFO[0] < 4)); then
  printf 'sual: the shell integration needs bash 4.0 or newer. This is bash %s.\n' \
    "${BASH_VERSION-unknown}" >&2
else

  # --- Key binding ---------------------------------------------------------

  # Runs from readline, so nothing is typed and nothing enters history.
  # sual draws on /dev/tty and prints the chosen command on stdout. The
  # previous command and its exit status go to this call of sual only, and
  # only when the hooks know that `history 1` is that command.
  __sual_widget() {
    local __sual_out __sual_last=
    if [[ -n ${__sual_saved-} ]]; then
      __sual_last=$(HISTTIMEFORMAT='' builtin history 1 2>/dev/null)
    fi
    __sual_out=$(SUAL_LAST_COMMAND=$__sual_last SUAL_LAST_STATUS=${__sual_status-} \
      command sual --widget -- "$READLINE_LINE") || return 0
    if [[ -n $__sual_out ]]; then
      READLINE_LINE=$__sual_out
      READLINE_POINT=${#__sual_out}
    fi
  }

  bind -m emacs -x '"\C-g": __sual_widget'
  bind -m vi-insert -x '"\C-g": __sual_widget'
  bind -m vi-command -x '"\C-g": __sual_widget'
  # Ctrl+G as some terminals and multiplexers send it when extended keys
  # are on: the kitty form and the xterm modifyOtherKeys form.
  for __sual_map in emacs vi-insert vi-command; do
    bind -m "$__sual_map" -x '"\e[103;5u": __sual_widget'
    bind -m "$__sual_map" -x '"\e[27;5;103~": __sual_widget'
  done
  unset __sual_map

  # --- Hooks for the typed form --------------------------------------------

  # A private directory for the files that sual and this shell exchange.
  __sual_dir="${XDG_RUNTIME_DIR:-/tmp}/sual-$UID"
  command mkdir -p -m 700 -- "$__sual_dir" 2>/dev/null

  if [[ -d $__sual_dir && -O $__sual_dir && ! -L $__sual_dir ]]; then
    command rm -f -- "$__sual_dir/pending.$$" "$__sual_dir/cmdline.$$"

    # These tell sual that this shell can take a chosen command.
    export SUAL_SHELL_PID=$$
    export SUAL_STATE_DIR=$__sual_dir

    # HISTCMD is one more than the newest history number, and goes up only
    # when a command line is saved. HISTCONTROL, HISTIGNORE and a leading
    # space can keep a line out. __sual_hc is HISTCMD at the last prompt,
    # and __sual_saved says whether the last command line was saved, which
    # means that `history 1` is that command. Both are empty until the
    # first prompt, so a new shell never pairs an old history line with the
    # status of ~/.bashrc.
    __sual_hc=
    __sual_saved=

    # PS0 is expanded after a command line is read and before it runs.
    # Needs bash 4.4. Older versions ignore PS0. The record starts with the
    # exit status of the previous command (or -), whether the previous
    # command line was saved, and whether this one was. Then come the last
    # two history entries.
    __sual_ps0() {
      local __sual_now=0
      [[ -n $__sual_hc ]] && ((HISTCMD > __sual_hc)) && __sual_now=1
      {
        printf '#sual %s %s %s\n' "${__sual_status:--}" "${__sual_saved:-0}" "$__sual_now"
        HISTTIMEFORMAT='' builtin history 2
      } >|"$__sual_dir/cmdline.$$"
    } 2>/dev/null

    # Reads a chosen command, if sual saved one, and lets the user confirm
    # it on a line that looks like the prompt. Returns 0 when the command
    # in __sual_line should run.
    __sual_take() {
      local __sual_file="$__sual_dir/pending.$$" __sual_cmd __sual_prompt='$ '
      [[ -s $__sual_file ]] || return 1
      __sual_cmd=$(<"$__sual_file")
      command rm -f -- "$__sual_file"
      [[ -n $__sual_cmd ]] || return 1

      if ((BASH_VERSINFO[0] > 4 || BASH_VERSINFO[1] >= 4)); then
        __sual_prompt=${PS1@P}
      fi
      # Ctrl+C or Ctrl+D here runs nothing. So does an empty line.
      IFS= read -r -e -i "$__sual_cmd" -p "$__sual_prompt" __sual_line || return 1
      [[ $__sual_line == *[![:space:]]* ]] || return 1
      builtin history -s -- "$__sual_line"
    }

    # Runs first in the hook, right after $? is saved.
    __sual_begin() {
      __sual_exit=$__sual_status
      if [[ -n $__sual_hc ]] && ((HISTCMD > __sual_hc)); then
        __sual_saved=1
      else
        __sual_saved=
      fi
      __sual_hc=$HISTCMD
      # When other code runs before the hook, as with a later
      # PROMPT_COMMAND="history -a; $PROMPT_COMMAND", $? was its status.
      [[ $PROMPT_COMMAND == "$__sual_hook"* ]] || __sual_status=
    }

    # A picked command ran. It is in history (history -s), and its status is
    # the one to keep.
    __sual_picked() {
      __sual_exit=$__sual_status
      __sual_saved=1
      __sual_hc=$HISTCMD
    }

    # Leaves $? as it was for the code that runs after the hook.
    __sual_end() {
      return "${__sual_exit:-0}"
    }

    # The command runs from PROMPT_COMMAND itself, not from a function, so
    # that it runs at the top level of the shell like a typed command. The
    # hook goes first, so that $? is still the status of the last command.
    __sual_hook='__sual_status=$?; __sual_begin; __sual_take && { eval -- "$__sual_line"; __sual_status=$?; __sual_picked; }; __sual_end'

    if [[ ${PROMPT_COMMAND@a} == *a* ]] 2>/dev/null; then
      # PROMPT_COMMAND is an array (bash 5.1 or newer).
      if [[ " ${PROMPT_COMMAND[*]} " != *__sual_take* ]]; then
        PROMPT_COMMAND=("$__sual_hook" "${PROMPT_COMMAND[@]}")
      fi
    elif [[ ${PROMPT_COMMAND-} != *__sual_take* ]]; then
      PROMPT_COMMAND="$__sual_hook${PROMPT_COMMAND:+$'\n'$PROMPT_COMMAND}"
    fi

    if [[ ${PS0-} != *__sual_ps0* ]]; then
      PS0='$(__sual_ps0)'"${PS0-}"
    fi
  else
    # Values inherited from another shell must not point sual at that shell.
    unset SUAL_SHELL_PID SUAL_STATE_DIR
    printf 'sual: cannot use %s. Commands from a typed `sual` are off.\n' "$__sual_dir" >&2
  fi
fi
