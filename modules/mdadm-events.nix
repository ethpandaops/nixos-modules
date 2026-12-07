# mdadm's monitor events to the admins through nixhost-notify, for any host
# with md arrays (raid1-disks imports it); it turns on boot.swraid, which
# runs the monitor. mdadm runs PROGRAM with
# <event> <md device> [<component device>] for every event; only the ones
# that need someone are sent:
#
#   Fail, FailSpare, DegradedArray, DeviceDisappeared   critical
#   SparesMissing                                       warning
#   RebuildFinished with mismatches found               warning
#   TestMessage (mdadm --monitor --test)                info
#
# The rest are mdadm's info and progress events, and they're silent:
# NewArray comes for every array each time the monitor starts (every boot);
# RebuildStarted, RebuildNN and a clean RebuildFinished come with every
# resync, such as a new array's first one after an install; SpareActive and
# MoveSpare follow a Fail, which was sent. mdadm still logs them all.
#
# The monitor sends DegradedArray once, when it first sees the array so, and
# a Fail once, when a member fails. mdadm's own daily reminder
# (mdmonitor-oneshot.timer, at 02:00, which NixOS ships but doesn't turn
# on) sends DegradedArray again for every array still degraded, so one
# stays in front of the admins until it's fixed.
#
# It also brings the scrub (mdadm-scrub.nix, ethpandaops.mdadm.scrub).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  mdadmEvent = pkgs.writeShellApplication {
    name = "nixhost-mdadm-event";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      event=$1 array=$2 member=''${3:-}
      # The mismatch count comes with a leading space.
      member=''${member# }
      case "$event" in
      Fail) severity=critical title="RAID member failed" ;;
      FailSpare) severity=critical title="RAID spare failed while rebuilding" ;;
      DegradedArray) severity=critical title="RAID array degraded" ;;
      DeviceDisappeared) severity=critical title="RAID array disappeared" ;;
      SparesMissing) severity=warning title="RAID array missing spares" ;;
      # mdadm passes " mismatches found: N (on raid level L)" as the third
      # argument when the finished resync or check counted any.
      RebuildFinished)
        case "$member" in
        *mismatches*) severity=warning title="RAID check found mismatches" ;;
        *) exit 0 ;;
        esac
        ;;
      TestMessage) severity=info title="RAID alert test" ;;
      *) exit 0 ;;
      esac
      name=$(basename "$(readlink -f "$array")")
      details="mdadm: $event on $array''${member:+ ($member)}"
      if mdstat=$(awk -v md="$name" '$1 == md { found = 1 } found && NF == 0 { exit } found' /proc/mdstat) &&
        [ -n "$mdstat" ]; then
        details+=$'\n```\n'"$mdstat"$'\n```'
      fi
      exec ${lib.getExe config.ethpandaops.notify.package} --severity "$severity" --title "$title" admins "$details"
    '';
  };
in
{
  imports = [
    ./notify.nix
    ./mdadm-scrub.nix
  ];

  config = {
    # mdadm.conf is also copied into the initrd, so PROGRAM names a stable
    # path rather than the script's store path: otherwise every change to
    # nixhost-notify would change the initrd and ask for a reboot. Nothing
    # runs PROGRAM in the initrd. mdadm uses the first PROGRAM line, so this
    # one goes first.
    environment.systemPackages = [ mdadmEvent ];
    boot.swraid = {
      # Without it NixOS has no mdadm, mdadm.conf or monitor, and nothing is sent.
      enable = lib.mkDefault true;
      mdadmConf = lib.mkBefore "PROGRAM /run/current-system/sw/bin/nixhost-mdadm-event";
    };

    # mdadm's unit: mdadm --monitor --scan --oneshot. Its ExecStartPre, a
    # helper for other distributions' settings files, isn't packaged.
    systemd.timers.mdmonitor-oneshot.wantedBy = [ "timers.target" ];
    systemd.services.mdmonitor-oneshot.serviceConfig.ExecStartPre = [ "" ];
  };
}
