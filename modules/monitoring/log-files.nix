# Log files copied into the journal, line by line, as they're written, so
# they ship with it (monitoring.logs) and stay on the box with it: one
# nixhost-log-file-<name> unit per file, each line an entry with syslog
# identifier <name>. For logs a program writes only to a file, such as an
# apiserver's audit log or k3s's containerd.log.
#
# The files are often root's alone (0600), so the copier can read any file
# (CAP_DAC_READ_SEARCH), but it has no network, it's no one (DynamicUser),
# and it reads only the path it's given. fluent-bit tails the file: it
# keeps its place across restarts in its state directory, follows the file
# when it's rotated (renamed and created anew), finishing the old one first,
# and starts at the end of a file it has never read. A line longer than
# journald's LineMax (48K by default) becomes several entries.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  files = config.ethpandaops.monitoring.logs.files;
  yaml = pkgs.formats.yaml { };

  unit = name: "nixhost-log-file-${name}";

  copier =
    name: path:
    let
      settings = yaml.generate "${unit name}.yaml" {
        service = {
          flush = 1;
          log_level = "warn";
        };
        pipeline = {
          inputs = [
            {
              name = "tail";
              inherit path;
              db = "/var/lib/${unit name}/tail.db";
              # A file that appears later, as after a rotation, is read from
              # its start; one that's there on the first start, from its end.
              read_from_head = false;
              refresh_interval = 10;
              buffer_max_size = "256k";
              skip_long_lines = "on";
              # The journal not taking lines pauses the tail; it doesn't grow.
              mem_buf_limit = "8M";
            }
          ];
          outputs = [
            {
              name = "stdout";
              match = "*";
              format = "json_lines";
              json_date_key = false;
            }
          ];
        };
      };
    in
    # A stop's SIGTERM reaches this script alone (KillMode=mixed), which
    # passes it on to fluent-bit, then waits for fluent-bit to write out what
    # it has read (it won't read it again) and for jq and systemd-cat to
    # finish copying it. fluent-bit mustn't get systemd's SIGCONT too: its
    # handlers for both call localtime(), and when they interrupt each other
    # it deadlocks and ignores the stop.
    pkgs.writeShellScript (unit name) ''
      lines=$RUNTIME_DIRECTORY/lines
      rm -f "$lines"
      ${lib.getExe' pkgs.coreutils "mkfifo"} -m 0600 "$lines"
      ${lib.getExe pkgs.jq} --raw-output --unbuffered .log <"$lines" |
        ${lib.getExe' config.systemd.package "systemd-cat"} --identifier=${name} --level-prefix=false &
      ${lib.getExe pkgs.fluent-bit} --quiet --config ${settings} >"$lines" &
      fluent_bit=$!
      trap 'kill -TERM "$fluent_bit" 2>/dev/null' TERM INT
      # Until the trap, or fluent-bit stopping on its own; then until the
      # copy is done.
      wait "$fluent_bit"
      wait
    '';
in
{
  options.ethpandaops.monitoring.logs.files = lib.mkOption {
    type = lib.types.attrsOf (lib.types.strMatching "/[^*?[]*");
    default = { };
    example = {
      containerd = "/var/lib/rancher/k3s/agent/containerd/containerd.log";
    };
    description = ''
      Log files to copy into the journal, each line an entry with the name as
      its syslog identifier. A file's path, not a pattern. With
      monitoring.logs on, they ship with the journal.
    '';
  };

  config = lib.mkIf (files != { }) {
    assertions = lib.mapAttrsToList (name: _: {
      assertion = builtins.match "[a-z0-9][a-z0-9-]*" name != null;
      message = "ethpandaops.monitoring.logs.files.${name}: a name is lowercase letters, digits and dashes.";
    }) files;

    systemd.services = lib.mapAttrs' (
      name: path:
      lib.nameValuePair (unit name) {
        description = "Copy ${path} into the journal";
        wantedBy = [ "multi-user.target" ];
        startLimitIntervalSec = 0;
        serviceConfig = {
          ExecStart = copier name path;
          Restart = "always";
          RestartSec = 5;
          KillMode = "mixed";
          DynamicUser = true;
          StateDirectory = unit name;
          RuntimeDirectory = unit name;
          AmbientCapabilities = "CAP_DAC_READ_SEARCH";
          CapabilityBoundingSet = "CAP_DAC_READ_SEARCH";
          NoNewPrivileges = true;
          PrivateNetwork = true;
          RestrictAddressFamilies = "AF_UNIX";
          SystemCallFilter = "@system-service";
          # A busy file mustn't lose lines to journald's rate limit, 10,000
          # lines in 30 s unless the unit sets its own; 0 means that default,
          # not none. A million a second is more than the copy can write.
          # journald scales the burst up with free disk space, multiplying
          # it in 32 bits by as much as 48, so it stays well below 2^32 / 48.
          LogRateLimitIntervalSec = "1s";
          LogRateLimitBurst = 1000000;
        };
      }
    ) files;
  };
}
