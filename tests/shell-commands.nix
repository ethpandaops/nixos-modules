# monitoring.shellCommands' hooks in an interactive bash and zsh on a
# terminal: each line typed reaches logger once, one journal field per line,
# and journal.lua ships it with what looks like a secret redacted
# (shell-commands.lua), however long the line. Built, not a VM.
{ pkgs, lib }:
let
  # Writes what the hook gives it to a file of its own in $RECORDS.
  logger = pkgs.writeShellScript "logger" ''
    [ "$1" = --journald ] || exit 1
    cat > "$RECORDS/.$$"
    mv "$RECORDS/.$$" "$RECORDS/$$"
  '';
  hook =
    file:
    pkgs.writeText (baseNameOf file) (
      builtins.replaceStrings [ "@logger@" ] [ "${logger}" ] (builtins.readFile file)
    );
  bashInput = [
    "cd 'dir with space'"
    "echo plain"
    "for i in 1 2; do"
    ''echo "$i"''
    "done"
    "cat <<'EOF'"
    "CONTAINER_ID=injected"
    "EOF"
    "HISTCONTROL=ignorespace"
    " echo hidden"
    "export API_TOKEN=abc123"
    "exit"
  ];
  zshInput = [
    "setopt HIST_IGNORE_SPACE"
    "for i in 1 2; do"
    ''echo "$i"''
    "done"
    " echo spaced"
    "echo -H 'Authorization: Bearer abc'"
    "exit"
  ];
  # <shell>|<working directory's name>|<body>
  shipped = [
    "bash|session|cd 'dir with space'"
    "bash|dir with space|echo plain"
    ''bash|dir with space|for i in 1 2; do echo "$i"; done''
    "bash|dir with space|cat <<'EOF'\\nCONTAINER_ID=injected\\nEOF"
    "bash|dir with space|HISTCONTROL=ignorespace"
    "bash|dir with space|(not in bash's history)"
    "bash|dir with space|export API_TOKEN=[REDACTED]"
    "bash|dir with space|exit"
    "zsh|session|setopt HIST_IGNORE_SPACE"
    ''zsh|session|for i in 1 2; do\necho "$i"\ndone''
    "zsh|session| echo spaced"
    "zsh|session|echo -H 'Authorization: [REDACTED]'"
    "zsh|session|exit"
  ];
  lines = name: list: pkgs.writeText name (lib.concatLines list);
in
pkgs.runCommand "shell-commands"
  {
    nativeBuildInputs = [
      pkgs.util-linux
      pkgs.luajit
    ];
  }
  ''
    export RECORDS=$PWD/records HISTFILE=/dev/null TERM=dumb
    mkdir -p records zdotdir 'session/dir with space'
    cp ${hook ../modules/monitoring/shell-commands.zsh} zdotdir/.zshrc
    cd session
    script -qec "${pkgs.bashInteractive}/bin/bash --noprofile --rcfile ${hook ../modules/monitoring/shell-commands.bash} -i" /dev/null \
      < ${lines "bash-input" bashInput} > /dev/null
    ZDOTDIR=$PWD/../zdotdir script -qec "${pkgs.zsh}/bin/zsh -i" /dev/null \
      < ${lines "zsh-input" zshInput} > /dev/null
    cd ..
    # The hooks run logger in the background.
    for _ in $(seq 300); do
      [ "$(ls records | wc -l)" -ge ${toString (lib.length shipped)} ] && break
      sleep 0.1
    done
    # Seconds where it takes a fraction of one; a line whose redaction takes
    # time in the square of its length takes hours.
    timeout 60 luajit ${./shell-commands.lua} ${../modules/monitoring/journal.lua} ${lines "shipped" shipped} records/*
    touch $out
  ''
