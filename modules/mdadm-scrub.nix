# A scrub of the md arrays that have redundancy (RAID1, 4, 5, 6 and 10; the
# kernel gives only those a sync_action): md's read-only `check` reads every
# member end to end, rewrites a sector one member can't read from another
# member's copy, and counts the sectors whose copies differ. A sector that
# goes bad where nothing reads it, such as the second copy of a mirror,
# would otherwise first show when that copy is all that's left. A RAID0 or
# linear array has no second copy to check against, so it has nothing to
# scrub.
#
# Each array is checked once per `interval` (default 4 weeks), in a nightly
# window (default 01:00 to 07:00 UTC): a round starts in the first window
# after the last complete check is that old, at once for an array never
# checked, and continues window by window from where the last one stopped
# (md's sync_min) until it reaches the end. Arrays on the same disks take
# turns, as md runs one check per disk at a time.
#
# Throttling is md's own, per array, and only while the check runs: it goes
# as fast as maxSpeed while the disks are otherwise idle and slows to
# minSpeed (default 50 MiB/s) while anything else uses them. Then the
# array's limits are put back as they were: its own (such as an mdadm.conf
# SYSFS line's) or the kernel's dev.raid ones. md's own floor
# (1 MiB/s) would leave a busy host's large mirror unfinished month after
# month; 50 MiB/s is a small share of an NVMe drive, which a busy host
# needs, and a host on spinning disks may want less. I/O priorities (ionice
# of md's resync thread) aren't used: NVMe has no I/O scheduler to honour
# them, and BFQ's idle class could starve the check outright.
#
# It leaves alone an array that is degraded (a check of the last copy
# compares nothing and loads the one drive left; mdadm-events and the
# reminder report it), one that's read-only or auto-read-only (a check
# would make it writable; an unused swap mirror stays auto-read-only), and
# one already resyncing, recovering or being checked by someone else. It
# never repairs: which copy of a differing sector is right isn't knowable
# here, and on RAID1 and RAID10 differing copies can be harmless (a page
# that changed while it was written, as swap and memory-mapped databases
# do). A check that finds some makes mdadm send a warning through
# mdadm-events.
#
# Stopping it (`systemctl stop nixhost-mdadm-scrub`, a reboot or the
# window's end) pauses each check where it got to, and the next window
# resumes it. A switch doesn't restart a running scrub. Starting it by hand
# runs one window's length from then. `nixhost-mdadm-scrub status` shows
# each array's state.
#
# Textfile metrics (nixhost_md_scrub.prom), per array checked, by md's
# kernel name (`device`, as node-exporter's node_md_* have it) and `level`:
# - nixhost_md_scrub_last_complete_timestamp_seconds: when its last
#   complete check finished, 0 if it has none.
# - nixhost_md_scrub_mismatch_sectors: the sectors that last complete check
#   found differing between copies.
# - nixhost_md_scrub_progress_ratio: how far an unfinished round has got.
# - nixhost_md_scrub_skipped{reason}: 1 for an array the last run left
#   alone: degraded, read-only or busy.
# - nixhost_md_scrub_last_run_timestamp_seconds: when it last ran.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.mdadm.scrub;

  clock = lib.types.strMatching "([01][0-9]|2[0-3]):[0-5][0-9]";
  minutes =
    t:
    let
      m = builtins.match "([0-9]+):([0-9]+)" t;
    in
    lib.toIntBase10 (builtins.elemAt m 0) * 60 + lib.toIntBase10 (builtins.elemAt m 1);
  windowMinutes = lib.mod (minutes cfg.window.end - minutes cfg.window.start + 1440) 1440;
  days =
    d:
    let
      m = builtins.match "([0-9]+)([dw])" d;
    in
    lib.toIntBase10 (builtins.elemAt m 0) * (if builtins.elemAt m 1 == "w" then 7 else 1);

  settings = pkgs.writeText "nixhost-mdadm-scrub.json" (
    builtins.toJSON {
      interval = days cfg.interval * 86400;
      window = windowMinutes * 60;
      inherit (cfg) minSpeed maxSpeed;
    }
  );

  script = pkgs.writeShellApplication {
    name = "nixhost-mdadm-scrub";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      jq
    ];
    text = ''
      SETTINGS=${settings}
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./mdadm-scrub.sh}
    '';
  };
in
{
  imports = [ ./metrics.nix ];

  options.ethpandaops.mdadm.scrub = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Check every md array with redundancy end to end once per interval, in a nightly window.";
    };
    interval = lib.mkOption {
      type = lib.types.strMatching "[1-9][0-9]*[dw]";
      default = "4w";
      example = "2w";
      description = "How often each array is checked, in days (d) or weeks (w): a round starts in the first window after the last complete check is this old.";
    };
    window = {
      start = lib.mkOption {
        type = clock;
        default = "01:00";
        description = "When the nightly window starts, UTC (HH:MM).";
      };
      end = lib.mkOption {
        type = clock;
        default = "07:00";
        description = "When it ends, UTC; it may be earlier than start to cross midnight. A check still running then pauses until the next window.";
      };
    };
    minSpeed = lib.mkOption {
      type = lib.types.ints.positive;
      default = 51200;
      description = "KiB/s per array that a check keeps up while other I/O uses its disks (md's sync_speed_min, set only while it runs). Lower it for spinning disks.";
    };
    maxSpeed = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "KiB/s per array that a check goes at most while its disks are otherwise idle (md's sync_speed_max, set only while it runs). Null keeps the kernel's dev.raid.speed_limit_max.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.window.start != cfg.window.end;
        message = "ethpandaops.mdadm.scrub.window: start and end are the same time.";
      }
      {
        assertion = cfg.maxSpeed == null || cfg.maxSpeed >= cfg.minSpeed;
        message = "ethpandaops.mdadm.scrub: maxSpeed is below minSpeed.";
      }
    ];

    environment.systemPackages = [ script ];

    systemd.services.nixhost-mdadm-scrub = {
      description = "Check the md arrays with redundancy, for one window";
      startLimitIntervalSec = 0;
      # A deploy inside the window leaves tonight's check running, rather
      # than pausing it and starting a full window from then.
      restartIfChanged = false;
      serviceConfig = {
        Type = "exec";
        ExecStart = "${lib.getExe script} run";
        StateDirectory = "nixhost-mdadm-scrub";
        # Stopping sends SIGTERM to the script alone, which pauses each
        # check (md stops one at once) and keeps its place.
        KillMode = "mixed";
        TimeoutStopSec = "2min";
      };
    };
    systemd.timers.nixhost-mdadm-scrub = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* ${cfg.window.start}:00 UTC";
        # A window missed while the host was down waits for the next one,
        # rather than running from boot outside the window.
        Persistent = false;
      };
    };
  };
}
