# Each line typed at an interactive zsh, sent to the journal as it starts
# (preexec): the line as typed, whether or not zsh keeps it in its history.
# logger runs in the background, so a journald that has stopped reading
# doesn't hang the shell.
__nixhost_command_log() {
  local line=${1:-$3}
  # One field per line: a newline typed in the command would start another.
  print -r -l -- \
    "MESSAGE=${line//$'\n'/\\n}" \
    SYSLOG_IDENTIFIER=shell-command \
    PRIORITY=6 \
    SHELL_NAME=zsh \
    "SHELL_PID=$$" \
    "SHELL_CWD=${PWD//$'\n'/\\n}" |
    @logger@ --journald >/dev/null 2>&1 &!
}
preexec_functions+=(__nixhost_command_log)
