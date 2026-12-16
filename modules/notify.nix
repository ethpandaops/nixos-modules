# nixhost-notify [--severity critical|warning|info|ok] [--title <title>]
# <admins|users|all> <message>: the one way the box tells people something
# (deploy rollbacks, reboot notices, RAID events). Each notice posts under the
# host's name as a Discord embed coloured by severity, with the host, fleet
# and environment, to a plain Discord webhook URL; a discord target whose URL
# has another form (such as Discord's /slack endpoint) is refused. Every
# message is also logged to the journal. Delivery failures are logged and
# never fail the caller.
#
# A notice the box can't deliver can't announce itself, so
# nixhost-notify-check.service checks every target's URL after boot and every
# 10 minutes, and fails while one can't be read or a discord target's has the
# wrong form: a failed unit, which node-exporter's systemd collector and the
# Node reporter's failed-unit alarm show off the box.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.notify;
  inherit (import ../lib/credentials.nix { inherit lib; }) outsideStore;
  target = import ./notify-target.nix { inherit lib; };

  settings = pkgs.writeText "nixhost-notify.json" (
    builtins.toJSON {
      host = config.networking.hostName;
      # From the monitoring module (ethpandaops.host), when it's imported.
      fleet = config.ethpandaops.host.fleet or null;
      environment = config.ethpandaops.host.environment or null;
      admins = cfg.admins;
      users = lib.concatLists (
        lib.mapAttrsToList (name: user: map (t: t // { user = name; }) user.notify) config.ethpandaops.users
      );
    }
  );

  package = pkgs.writeShellApplication {
    name = "nixhost-notify";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      util-linux
    ];
    text = ''
      SETTINGS=${settings}
      ${builtins.readFile ./notify.sh}
    '';
  };
in
{
  imports = [ ./users.nix ];

  options.ethpandaops.notify = {
    admins = lib.mkOption {
      type = lib.types.listOf target;
      default = [ ];
      description = "Where admin notices go.";
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = package;
      description = "The nixhost-notify command, for other modules to call.";
    };
  };

  config = {
    assertions = lib.concatMap (t: [
      (outsideStore "ethpandaops.notify.urlFile" "secret" t.urlFile)
      {
        assertion = (t.url == null) != (t.urlFile == null);
        message = "ethpandaops.notify: set exactly one of url and urlFile on every target.";
      }
    ]) (cfg.admins ++ lib.concatMap (u: u.notify) (lib.attrValues config.ethpandaops.users));
    environment.systemPackages = [ package ];

    systemd.services.nixhost-notify-check = {
      description = "Check that every notify target's URL is usable";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe package} --check";
      };
    };
    systemd.timers.nixhost-notify-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "10min";
      };
    };
  };
}
