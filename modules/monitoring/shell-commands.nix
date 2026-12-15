# Each line people type at an interactive bash or zsh, in the journal as it
# starts: syslog identifier shell-command, the line as the message, and the
# shell, its PID and its working directory as fields. journald adds who sent
# it (uid, login uid, audit session), which the sender can't set. With
# monitoring.logs on, it ships like any entry, with what looks like a secret
# on the line redacted first (journal.lua); the local journal keeps it as
# typed.
#
# It records what was typed, before expansion: builtins, pipelines, loops and
# assignments as well as commands, and $TOKEN rather than its value. It isn't
# tamper-proof: whoever types can turn it off for their own shell (unset
# PS0, bash --norc), and nothing typed at another program (a REPL, an
# editor) or run without an interactive shell (ssh host command, a script's
# commands) is a line typed at one. A command run as root after sudo or in a
# root login is in monitoring.logs' root-exec audit records either way.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  hook =
    file:
    builtins.replaceStrings [ "@logger@" ] [ (lib.getExe' pkgs.util-linux "logger") ] (
      builtins.readFile file
    );
in
{
  options.ethpandaops.monitoring.shellCommands.enable =
    lib.mkEnableOption "recording each line typed at an interactive bash or zsh in the journal";

  config = lib.mkIf config.ethpandaops.monitoring.shellCommands.enable {
    programs.bash.interactiveShellInit = hook ./shell-commands.bash;
    programs.zsh.interactiveShellInit = hook ./shell-commands.zsh;
  };
}
