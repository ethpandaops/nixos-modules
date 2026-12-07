# Kernel tampering, as textfile metrics (nixhost-kernel, every minute):
# - nixhost_kernel_protection{check}: each protection the configuration turns
#   on, 1 while in force: kernel module loading off (lockKernelModules), kexec
#   off (protectKernelImage), the kernel command line's nohibernate and
#   audit=1, the audit system enabled, and the NixOS firewall's rules loaded
#   (a failed firewall reload takes them out). A command-line protection that the
#   booted system didn't have yet is nixhost_kernel_protection_pending until
#   the reboot.
# - nixhost_audit_rules_changed{,_info}: audit rules added or deleted since
#   audit-rules-nixos loaded them, nixhost_audit_lost and nixhost_audit_backlog:
#   how someone would hide what the audit rules record.
# - nixhost_bpf_loads_total{loader,known}: BPF programs loaded, from the audit
#   rule with key bpf (monitoring.logs). systemd (PID 1), the programs in
#   bpf.knownLoaders and the executables in bpf.knownExecutables are known
#   loaders, and so is an executable in bpf.knownChildExecutables when one of
#   its parents started it; any other load is worth a look.
# - nixhost_kernel_module_late_loads_total{module}: module loads that started
#   after boot (once multi-user.target is reached and udev has settled, when
#   the lock would engage), from the audit rule with key modules
#   (monitoring.logs). That's what security.lockKernelModules would refuse,
#   so it's the list to load at boot before turning the lock on
#   (ethpandaops.kernelModules).
# - nixhost_kernel_module_refused_loads_total{module,loader} and
#   nixhost_kernel_module_refused_load_last_timestamp_seconds: loads the
#   kernel refused with EPERM, which under the lock is every load after
#   boot, from the same rule's SYSCALL and PROCTITLE records. A refusal is
#   otherwise silent: the kernel logs nothing, and the feature that needed
#   the module stays broken until a reboot with it on the list.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.monitoring.kernel;
  auditOn = config.security.audit.enable != false;
  fw = config.networking.firewall;
  nftables = config.networking.nftables.enable;

  checks =
    lib.optional config.security.lockKernelModules {
      check = "modules_disabled";
      kind = "sysctl";
      arg = "kernel/modules_disabled";
      want = "1";
    }
    ++ lib.optionals config.security.protectKernelImage [
      {
        check = "kexec_load_disabled";
        kind = "sysctl";
        arg = "kernel/kexec_load_disabled";
        want = "1";
      }
      {
        check = "cmdline:nohibernate";
        kind = "cmdline";
        arg = "nohibernate";
      }
    ]
    ++ lib.optional fw.enable {
      check = "firewall";
      kind = "firewall";
      # The commands whose rules jump to nixos-fw, or nftables.
      arg =
        if nftables then
          "nftables"
        else
          lib.concatStringsSep " " ([ "iptables" ] ++ lib.optional config.networking.enableIPv6 "ip6tables");
    }
    ++ lib.optionals auditOn [
      {
        check = "cmdline:audit=1";
        kind = "cmdline";
        arg = "audit=1";
      }
      {
        check = "audit_enabled";
        kind = "audit";
        want = if config.security.audit.enable == "lock" then "2" else "1";
      }
    ];

  settings = pkgs.writeText "nixhost-kernel.json" (
    builtins.toJSON {
      inherit checks;
      audit = auditOn;
      inherit (cfg.bpf) knownLoaders knownExecutables knownChildExecutables;
    }
  );

  script = pkgs.writeShellApplication {
    name = "nixhost-kernel";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      # modprobe -R: the module an alias in a refused load's command line names.
      pkgs.kmod
      pkgs.systemd
    ]
    ++ lib.optional auditOn config.security.audit.package
    ++ lib.optional fw.enable (if nftables then pkgs.nftables else fw.package);
    text = ''
      SETTINGS=${settings}
      ${config.ethpandaops.lib.shell}
      ${builtins.readFile ./drift-common.sh}
      ${builtins.readFile ./kernel.sh}
    '';
  };
in
{
  imports = [ ../metrics.nix ];

  options.ethpandaops.monitoring.kernel = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Report kernel protections, the audit system and BPF program loads as textfile metrics.";
    };
    bpf.knownLoaders = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optionals config.virtualisation.docker.enable [
        "runc"
        "dockerd"
        "containerd"
      ];
      defaultText = lib.literalExpression ''lib.optionals config.virtualisation.docker.enable [ "runc" "dockerd" "containerd" ]'';
      example = [ "tailscaled" ];
      description = ''
        Programs whose BPF loads are expected, by executable name without
        NixOS's wrapper (.<name>-wrapped), for executables in the Nix store.
        systemd (PID 1) is always known: it loads programs for units' IP
        filters and device and filesystem restrictions. runc loads cgroup
        device filters for every container.
      '';
    };
    bpf.knownExecutables = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/usr/bin/falco" ];
      description = ''
        Executables whose BPF loads are expected, by exact path as the audit
        record shows it, for loaders outside the Nix store. Inside a container
        that is the path in its image, such as /usr/bin/falco. Any container
        can put a program at that path, so this quiets an expected loader; it
        doesn't prove which program loaded.
      '';
    };
    bpf.knownChildExecutables = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str);
      default = { };
      example = {
        "/usr/bin/bpftool" = [ "/usr/bin/agent" ];
      };
      description = ''
        Executables whose BPF loads are expected only when one of the given
        parents runs them, all by exact path as the audit record shows it.
        For a general tool that a known loader runs: in bpf.knownExecutables
        it would be known whoever ran it. A load counts as known when the
        loading process's parent made a known BPF load (systemd,
        bpf.knownLoaders or bpf.knownExecutables) as one of those parents,
        in the same boot and at most 10 minutes before: a parent that loads
        only when it starts covers its children for 10 minutes, and a
        process that reuses an exited parent's PID passes only within them.
        The parent is the process's parent at the load, so the tool run
        through a shell stays unknown, but an orphan's parent is whatever
        adopted it: the first process of its PID namespace, or a subreaper.
        A listed parent that is either, such as a container's entrypoint,
        also covers the tool when someone runs it by hand in that container
        and leaves it orphaned. Run any other way, such as by hand in the
        same container, the same executable stays unknown.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.nixhost-kernel = {
      description = "Check kernel protections, the audit system and BPF loads";
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe script;
        StateDirectory = "nixhost-kernel";
        StateDirectoryMode = "0700";
      };
    };
    systemd.timers.nixhost-kernel = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
    };
    # When security.lockKernelModules would lock: NixOS's
    # disable-kernel-module-loading runs after multi-user.target and waits
    # for udev to settle, so drivers udev is still loading at
    # multi-user.target aren't refused. Module loads count as late from here.
    systemd.services.nixhost-module-lock-point = {
      description = "Mark when security.lockKernelModules locks module loading";
      wants = [ "systemd-udevd.service" ];
      wantedBy = [ config.systemd.defaultUnit ];
      after = [
        "firewall.service"
        "systemd-modules-load.service"
        "disable-kernel-module-loading.service"
        config.systemd.defaultUnit
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutSec = 180;
      };
      script = "${config.systemd.package}/bin/udevadm settle || true";
    };
  };
}
