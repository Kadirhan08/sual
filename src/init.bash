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
  # previous command and its exit status go to this call of sual only.
  __sual_widget() {
    local __sual_out __sual_last
    __sual_last=$(HISTTIMEFORMAT='' builtin history 1 2>/dev/null)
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

    # PS0 is expanded after a command line is read and before it runs.
    # Needs bash 4.4. Older versions ignore PS0. The record holds the exit
    # status of the previous command, then that command and this one.
    __sual_ps0() {
      {
        printf '%s\n' "${__sual_status-}"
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

    # The command runs from PROMPT_COMMAND itself, not from a function, so
    # that it runs at the top level of the shell like a typed command. The
    # hook goes first, so that $? is still the status of the last command.
    __sual_hook='__sual_status=$?; __sual_take && { eval -- "$__sual_line"; __sual_status=$?; }'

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
    unset __sual_hook
  else
    # Values inherited from another shell must not point sual at that shell.
    unset SUAL_SHELL_PID SUAL_STATE_DIR
    printf 'sual: cannot use %s. Commands from a typed `sual` are off.\n' "$__sual_dir" >&2
  fi
fi
