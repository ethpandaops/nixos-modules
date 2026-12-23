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
#   rule with key bpf. systemd (PID 1 and users' managers), the programs in
#   bpf.knownLoaders and the executables in bpf.knownExecutables are known
#   loaders, and so is an executable in bpf.knownChildExecutables when one of
#   its parents started it; any other load is worth a look.
# - nixhost_kernel_module_late_loads_total{module}: module loads that started
#   after boot (once multi-user.target is reached and udev has settled, when
#   the lock would engage), from the audit rule with key modules. That's what security.lockKernelModules would refuse,
#   so it's the list to load at boot before turning the lock on
#   (ethpandaops.kernelModules).
# - nixhost_kernel_module_refused_loads_total{module,loader} and
#   nixhost_kernel_module_refused_load_last_timestamp_seconds: loads the
#   kernel refused with EPERM, which under the lock is every load after
#   boot, from the same rule's SYSCALL and PROCTITLE records. A refusal is
#   otherwise silent: the kernel logs nothing, and the feature that needed
#   the module stays broken until a reboot with it on the list.
#
# The audit rules those three read (keys modules and bpf) are this module's
# own, with auditd to drain the kernel's queue (kernel.audit), so they
# don't depend on log shipping: the records reach the local journal
# through journald's audit socket either way. Each rule key and that
# socket are protections too (audit_rule:<key>, journald_audit), so a
# missing source reads as 0, never as an absent or flat counter.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ethpandaops.monitoring.kernel;
  auditOn = config.security.audit.enable != false;
  auditLock = config.security.audit.enable == "lock";
  # The rules the metrics read, each key with the number of rules it has.
  auditRules = {
    # Module loads, unloads and refusals, from 64- and 32-bit processes.
    modules = [
      "-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules"
      # Loads only: nixhost-kernel tells a 64-bit unload's refusal from a
      # load's by its syscall number, and has no 32-bit ones.
      "-a always,exit -F arch=b32 -S init_module,finit_module -k modules"
    ];
    # Every BPF program loaded (bpf() with BPF_PROG_LOAD, 5), with the process
    # and login uid: root can change what the kernel does with BPF without
    # loading a module, and the kernel's own BPF record names only the
    # program. Loads by people, services and containers alike.
    bpf = [
      "-a always,exit -F arch=b64 -S bpf -F a0=5 -k bpf"
      "-a always,exit -F arch=b32 -S bpf -F a0=5 -k bpf"
    ];
  };
  fw = config.networking.firewall;
  nftables = config.networking.nftables.enable;

  # Whether the rules are loaded, by kernel.audit or by monitoring.logs.
  rulesLoaded = auditOn && lib.all (rule: lib.elem rule config.security.audit.rules) cfg.auditRules;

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
    ]
    # Where the audit metrics come from: each rule key loaded in full, and
    # journald's audit socket, which puts the records in the journal.
    ++ lib.optionals rulesLoaded (
      lib.mapAttrsToList (key: rules: {
        check = "audit_rule:${key}";
        kind = "audit-rule";
        arg = key;
        # At least these: a host may add its own rules with the same key.
        want = toString (lib.length rules);
      }) auditRules
      ++ [
        {
          check = "journald_audit";
          kind = "unit";
          arg = "systemd-journald-audit.socket";
        }
      ]
    );

  settings = pkgs.writeText "nixhost-kernel.json" (
    builtins.toJSON {
      inherit checks;
      audit = auditOn;
      lock = auditLock;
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
    audit = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Load the audit rules the BPF load and module load metrics read (keys
        bpf and modules), and run auditd to drain the kernel's audit queue,
        whether or not monitoring.logs ships the journal. auditd keeps no
        log file of its own unless security.auditd.settings.write_logs is
        set: the records reach the local journal through journald's audit
        socket. Off, those metrics have no source, and a module load that
        security.lockKernelModules refuses goes uncounted.
      '';
    };
    auditRules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      internal = true;
      default = lib.concatLists (lib.attrValues auditRules);
      description = "The audit rules the kernel metrics read, for monitoring.logs to ship when kernel.audit is off.";
    };
    bpf.knownLoaders = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default =
        lib.optionals config.virtualisation.docker.enable [
          "runc"
          "dockerd"
          "containerd"
        ]
        # k3s's containerd and runc, and k3s itself (the kubelet).
        ++ lib.optionals config.services.k3s.enable [
          "runc"
          "containerd"
          "k3s"
        ];
      defaultText = lib.literalExpression ''
        lib.optionals config.virtualisation.docker.enable [ "runc" "dockerd" "containerd" ]
        ++ lib.optionals config.services.k3s.enable [ "runc" "containerd" "k3s" ]
      '';
      example = [ "tailscaled" ];
      description = ''
        Programs whose BPF loads are expected, by executable name without
        NixOS's wrapper (.<name>-wrapped), for executables in the Nix store.
        systemd is always known, by its full path, as PID 1 and as a
        logged-in user's manager: it loads programs for units' IP filters
        and device and filesystem restrictions, and root's manager tries
        them out at each login. What a user's session or units run is not
        known by that. runc loads cgroup device filters for every container.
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
    assertions = [
      {
        assertion = cfg.audit -> config.security.auditd.enable;
        message = "ethpandaops.monitoring.kernel.audit needs auditd to drain the kernel's audit queue, but security.auditd.enable is false. Set kernel.audit = false to go without the BPF and module load metrics.";
      }
      {
        assertion = cfg.audit -> auditOn;
        message = "ethpandaops.monitoring.kernel.audit needs the kernel's audit system, but security.audit.enable is false. Set kernel.audit = false to go without the BPF and module load metrics.";
      }
      {
        # The kernel refuses a rule that's already loaded, and auditctl -R
        # stops at the first refusal: every rule after it and the final
        # enable are never loaded.
        assertion = lib.allUnique config.security.audit.rules;
        message = "security.audit.rules has a rule twice, which stops audit-rules-nixos at the second copy: ${
          toString (
            lib.filter (rule: lib.count (r: r == rule) config.security.audit.rules > 1) (
              lib.unique config.security.audit.rules
            )
          )
        }";
      }
    ];
    warnings = lib.optional (config.security.lockKernelModules && !rulesLoaded) ''
      security.lockKernelModules is on without the modules audit rule (ethpandaops.monitoring.kernel.audit or monitoring.logs): a module load the lock refuses is silent and uncounted.
    '';

    security.auditd = lib.mkIf cfg.audit {
      enable = lib.mkDefault true;
      # The journal is where the records are read (and shipped from); an
      # audit.log as well would only grow, as auditd neither rotates nor
      # caps it by default.
      settings.write_logs = lib.mkDefault false;
    };
    security.audit = lib.mkIf cfg.audit {
      enable = lib.mkDefault true;
      # Records queued for auditd. Until auditd starts at boot nothing drains
      # them, and NixOS's 1024 lost thousands on every boot on a real server;
      # RHEL's rules use 8192. Also the kernel's audit_backlog_limit= at boot.
      backlogLimit = lib.mkDefault 8192;
      rules = cfg.auditRules;
    };
    # A locked rule set (-e 2) can't be deleted or loaded until a reboot:
    # restarting the unit on a switch would only fail it. reboot-detect
    # reports a reboot needed while the booted system's rules differ, and the
    # rule checks say pending.
    systemd.services.audit-rules-nixos.restartIfChanged = lib.mkIf auditLock false;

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
