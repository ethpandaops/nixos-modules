# How a unit runs fluent-bit so that a stop can't deadlock it. systemd stops
# a unit with SIGTERM and then SIGCONT. fluent-bit's SIGCONT handler calls
# localtime(), as fluent-bit does on its way out after a SIGTERM; run during
# that call, it deadlocks fluent-bit until the SIGKILL at TimeoutStopSec. So
# fluent-bit runs under the unit's script, which gets the stop's signals
# alone (KillMode=mixed) and passes only the SIGTERM on. The timeout's
# SIGKILL still reaches the whole unit.
{
  # The unit's serviceConfig.KillMode.
  killMode = "mixed";

  # Lines of the unit's script that run command, a fluent-bit command line,
  # in the background, pass a stop's SIGTERM on to it and wait for it to
  # flush and exit, leaving its exit status in $status.
  run = command: ''
    status=
    ${command} &
    fluent_bit=$!
    trap 'kill -TERM "$fluent_bit" 2>/dev/null; wait "$fluent_bit"; status=$?' TERM
    wait "$fluent_bit"
    status=''${status:-$?}
  '';
}
