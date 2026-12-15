# Each line typed at an interactive bash, sent to the journal as it starts:
# PS0 is expanded after bash reads a line and before it runs it. The text is
# bash's history entry for the line; a line bash keeps out of its history
# (HISTCONTROL, HISTIGNORE, set +o history) is recorded without its text.

# At each prompt, the history number the next line takes if bash keeps it.
__nixhost_command_next=0
__nixhost_command_mark() { __nixhost_command_next=$HISTCMD; }
PROMPT_COMMAND+=(__nixhost_command_mark)

# Runs in PS0's command substitution, a subshell. logger runs in the
# background, so a journald that has stopped reading doesn't hang the shell,
# and ignores SIGHUP from before it starts, so the hangup that follows exit
# doesn't kill it before it has sent the last line.
__nixhost_command_log() {
  trap '' HUP
  local line="(not in bash's history)" entry n
  if ((HISTCMD > __nixhost_command_next)); then
    entry=$(HISTTIMEFORMAT='' builtin history 1)
    entry=${entry#"${entry%%[![:space:]]*}"}
    n=${entry%%[!0-9]*}
    # "<n><* if edited> <line>"
    line=${entry:${#n}+2}
  fi
  # One field per line: a newline typed in the command would start another.
  printf '%s\n' \
    "MESSAGE=${line//$'\n'/\\n}" \
    SYSLOG_IDENTIFIER=shell-command \
    PRIORITY=6 \
    SHELL_NAME=bash \
    "SHELL_PID=$$" \
    "SHELL_CWD=${PWD//$'\n'/\\n}" |
    @logger@ --journald >/dev/null 2>&1 &
}
# shellcheck disable=SC2016 # PS0 expands it at each line.
PS0='$(__nixhost_command_log)'"${PS0-}"
