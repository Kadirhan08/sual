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
  # only when the hooks know that `history 1` is that command: it was
  # picked from sual, or the record of its command line says it was saved.
  __sual_widget() {
    local __sual_out __sual_last= __sual_saved=
    if [[ -n ${__sual_pick-} ]]; then
      __sual_saved=1
    elif [[ -n ${__sual_dir-} ]]; then
      local __sual_tag __sual_s __sual_p
      # 2>/dev/null comes first, so that a missing record says nothing.
      read -r __sual_tag __sual_s __sual_p __sual_saved _ 2>/dev/null <"$__sual_dir/cmdline.$$"
      [[ $__sual_tag == '#sual' && $__sual_saved == 1 ]] || __sual_saved=
    fi
    if [[ -n $__sual_saved ]]; then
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

    # Set when a command picked from sual ran at this prompt. It went into
    # history with `history -s`, not through PS0.
    __sual_pick=

    # PS0 is expanded after a command line is read and before it runs.
    # Needs bash 4.4. Older versions ignore PS0. It runs in a subshell, so
    # it keeps its state in the record:
    #
    #   #sual STATUS PREVIOUS_SAVED CURRENT_SAVED NEWEST
    #
    # then the last two history entries. STATUS is the exit status of the
    # previous command, or -. A command line is saved when the newest
    # history number goes up by one for it; HISTCONTROL, HISTIGNORE and a
    # leading space can keep a line out. (HISTCMD would say the same, but
    # before bash 5.1 it is always 1 here.) The first command line of a
    # shell has no previous one, so an old history line is never paired
    # with the status of ~/.bashrc.
    __sual_ps0() {
      local record="$__sual_dir/cmdline.$$" tag old_status old_previous old_current old_newest
      local newest current=0 previous=0
      read -r tag old_status old_previous old_current old_newest <"$record"
      read -r newest _ < <(HISTTIMEFORMAT='' builtin history 1)
      newest=${newest%\*}
      if [[ $tag != '#sual' || -z $old_newest ]]; then
        current=1
      else
        (( newest - old_newest - ${__sual_pick:-0} == 1 )) && current=1
        if [[ -n $__sual_pick ]]; then previous=1; else previous=$old_current; fi
      fi
      {
        printf '#sual %s %s %s %s\n' "${__sual_status:--}" "$previous" "$current" "$newest"
        HISTTIMEFORMAT='' builtin history 2
      } >|"$record"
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
      __sual_pick=
      # When other code runs before the hook, as with a later
      # PROMPT_COMMAND="history -a; $PROMPT_COMMAND", $? was its status.
      [[ $PROMPT_COMMAND == "$__sual_hook"* ]] || __sual_status=
    }

    # A picked command ran. It is in history (history -s), and its status is
    # the one to keep.
    __sual_picked() {
      __sual_exit=$__sual_status
      __sual_pick=1
    }

    # Leaves $? as it was for the code that runs after the hook.
    __sual_end() {
      return "${__sual_exit:-0}"
    }

    # The command runs from PROMPT_COMMAND itself, not from a function, so
    # that it runs at the top level of the shell like a typed command. The
    # hook goes first, so that $? is still the status of the last command.
    __sual_hook='__sual_status=$?; __sual_begin; __sual_take && { eval -- "$__sual_line"; __sual_status=$?; __sual_picked; }; __sual_end'

    # PROMPT_COMMAND can be an array from bash 5.1 on. `declare -p` tells,
    # on every version; ${PROMPT_COMMAND@a} is an error before bash 4.4, and
    # an error there would stop this whole block.
    if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a'* ]]; then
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
