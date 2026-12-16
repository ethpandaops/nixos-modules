# The host writes its NixOS state onto its own Kubernetes Node, so a
# rollout reads every host's state with one read-only call. Every minute,
# when a value changed or every 10 minutes, it sets these annotations
# (nixos.ethpandaops.io/<key>) with `kubectl annotate node`, as the
# kubelet (ethpandaops.kubernetes): annotating its own Node is the only
# write.
#
#   revision          the running system's configuration revision, or unknown
#   boot-revision     that of the bootloader's default
#   reboot-required   true or false (true while held too), from reboot-detect
#   reboot-held       why the reboot is held (trial-reverted, trial-not-armed), or empty
#   health            ok, failed or unknown: the checks' status
#                     (/run/nixhost/checks/status.json), unknown if over five
#                     minutes old or for a different system or revision
#   readiness         ok, pending, failed or unknown, from the same
#   readiness-failing the readiness checks failing, comma-separated
#   rollbacks         deploy rollbacks plus trial reverts
#   rollback-breaker  open or closed: whether automatic rollbacks are off
#   boot-id           this boot's ID, which the kubelet reports too
#   kernel            the running kernel (uname -r), which the kubelet reports too
#   trial             this boot's trial (none, pending, confirmed, reverted, held)
#   boot-check        this boot's boot check (none, pending, ok, failed)
#   alarms            what the host finds wrong with itself, comma-separated,
#                     or empty: what a rollout shouldn't move it onto (below)
#   reported-at       when it sampled the report, UTC (2026-11-25T10:00:00Z)
#
# alarms, each kind[:detail], from the host's own textfile metrics and state
# (node-alarms.sh); lib.rolloutPlan's `alarms` names the kinds a rollout
# gates on:
#   drift:<check>         a drift finding (monitoring.drift)
#   ssh-unknown-key       a login with an unpinned key in the last 30 min
#   kernel:<check>        a kernel, firewall or audit protection off, audit
#                         rules changed, or auditd not running
#   bpf-unknown-loader    a BPF load by an unknown program in the last 30 min
#   audit-lost            audit records lost in the last 30 min, counting
#                         only rises after the first 30 min of a boot
#   smart:<device>        a drive failing or unreadable, not in smart.acceptedSerials
#   raid-degraded:<md>    an md array missing a member
#   disk-full:<mount>     /, /nix, /boot or /var's filesystem 97 % full or more
#   failed-unit:<unit>    a systemd unit in the failed state
#   logs-not-shipping:<target>  a target's fluent-bit not answering (monitoring.logs)
#   remote-write-not-shipping:<target>  a target's vmagent not answering
#                         (monitoring.metrics.targets)
#   banlist-not-ready     the ban list's chain not in place (banlist)
#   <kind>:stale          the metrics a kind is read from missing, older than
#                         about five of their writer's periods, or written
#                         before this boot
#   <kind>:check-failed   the command a kind is read from failing (df, systemctl)
# A source counts only when its module is on, so a missing file is an alarm,
# not silence.
#
# On when ethpandaops.kubernetes.kubeconfig and nodeName are set; it also
# needs ethpandaops.kubernetes.unit, the unit that runs the kubelet.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  k8s = config.ethpandaops.kubernetes;
  monitoring = name: lib.attrByPath [ "ethpandaops" "monitoring" name "enable" ] false config;
  metricTargets = lib.attrByPath [ "ethpandaops" "monitoring" "metrics" "targets" ] { } config;
  banlist = lib.attrByPath [ "ethpandaops" "banlist" ] { } config;

  # The textfile sources the alarms read, each only when its module is on,
  # with the alarm kinds it feeds and the age past which its file counts as
  # stale (about five of its writer's periods). smart doesn't run in a
  # virtual machine, so it counts only on bare metal.
  alarmSettings = pkgs.writeText "nixhost-alarms.json" (
    builtins.toJSON {
      sources = lib.mapAttrs (_: s: removeAttrs s [ "enable" ]) (
        lib.filterAttrs (_: s: s.enable) {
          drift = {
            enable = monitoring "drift";
            file = "nixhost_drift";
            kinds = [ "drift" ];
            maxAge = 1500;
          };
          ssh = {
            enable = monitoring "drift";
            file = "nixhost_ssh";
            kinds = [ "ssh-unknown-key" ];
            maxAge = 300;
          };
          kernel = {
            enable = monitoring "kernel";
            file = "nixhost_kernel";
            kinds = [
              "kernel"
              "bpf-unknown-loader"
              "audit-lost"
            ];
            maxAge = 300;
          };
          smart = {
            enable = monitoring "smart";
            file = "smart";
            kinds = [ "smart" ];
            maxAge = 3000;
            bareMetal = true;
          };
          logs = {
            enable = monitoring "logs";
            file = "nixhost_logs";
            kinds = [ "logs-not-shipping" ];
            maxAge = 300;
          };
          remoteWrite = {
            enable = metricTargets != { };
            file = "nixhost_remote_write";
            kinds = [ "remote-write-not-shipping" ];
            maxAge = 300;
          };
          banlist = {
            enable = (banlist.mode or "off") != "off";
            file = "nixhost_banlist";
            kinds = [ "banlist-not-ready" ];
            maxAge = lib.max 300 (5 * (banlist.interval or 30));
          };
        }
      );
      auditd = config.security.auditd.enable;
    }
  );

  report = pkgs.writeShellApplication {
    name = "nixhost-node-report";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      gnugrep
      jq
      systemd
      k8s.package
    ];
    text = ''
      KUBECONFIG_FILE=${lib.escapeShellArg k8s.kubeconfig}
      NODE=${lib.escapeShellArg k8s.nodeName}
      ALARMS=${alarmSettings}
      ${config.ethpandaops.lib.shell}
      ${config.ethpandaops.lib.bootDefault}
      ${builtins.readFile ./node-alarms.sh}
      ${builtins.readFile ./node-report.sh}
    '';
  };
in
{
  imports = [
    ../checks
    ../metrics.nix
  ];

  config = lib.mkIf (k8s.kubeconfig != null && k8s.nodeName != null) {
    assertions = [
      {
        assertion = k8s.unit != null;
        message = "The Node reporter needs ethpandaops.kubernetes.unit, the unit that runs the kubelet (such as k3s.service).";
      }
    ];
    systemd.services.nixhost-node-report = {
      description = "Report this host's NixOS state on its Kubernetes Node";
      startLimitIntervalSec = 0;
      after = [
        "nixhost-checks.service"
        "nixhost-reboot-detect.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe report;
      };
    };
    # Ordered after the kubelet's unit and restarted with it, so the first
    # report comes 30 s after it starts (a node back from a reboot shows its
    # revision soon), then every minute. timers.target wants it too: a live
    # switch starts a new unit only through the targets it starts, and the
    # kubelet's unit, still running, pulls in nothing.
    systemd.timers.nixhost-node-report = {
      wantedBy = [
        "timers.target"
        k8s.unit
      ];
      after = [ k8s.unit ];
      partOf = [ k8s.unit ];
      timerConfig = {
        OnActiveSec = "30s";
        OnUnitActiveSec = "1min";
        AccuracySec = "5s";
      };
    };
  };
}
