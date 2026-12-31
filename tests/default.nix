# Everything `nix flake check` runs. The VM tests need KVM; GitHub's hosted
# Linux runners have it.
#
# CI (check.yaml) builds only the checks whose derivation hasn't passed
# before, so a check here depends on what it tests and nothing else: the
# deploy module's commit stamp is pinned (vm/modules-stamp.nix), and a check
# that reads the repository reads only its own files.
{
  self,
  pkgs,
  lib,
  nixpkgs,
  disko,
}:
let
  # Every module together, the way a server configuration uses them.
  server = nixpkgs.lib.nixosSystem {
    modules = [
      self.nixosModules.default
      self.nixosModules.static-network
      self.nixosModules.raid1-disks
      self.nixosModules.reboot-interactive
      ./server.nix
      ./vm/modules-stamp.nix
    ];
  };

  # Files of the repository, for a check that reads them.
  source =
    fileset:
    lib.fileset.toSource {
      root = ../.;
      inherit fileset;
    };

  vmTest =
    file:
    pkgs.testers.runNixOSTest {
      imports = [ (import file { inherit self lib pkgs; }) ];
      defaults = ./vm/modules-stamp.nix;
      # Fail with a log well before CI's job timeout cancels the run.
      globalTimeout = 1200;
    };
  raid1Test =
    efi: rootLevel:
    import ./vm/raid1-disks.nix {
      inherit
        self
        pkgs
        nixpkgs
        disko
        efi
        rootLevel
        ;
    };
  trialTest =
    efi: scenario:
    import ./vm/reboot-trial.nix {
      inherit
        self
        pkgs
        nixpkgs
        disko
        efi
        scenario
        ;
    };
in
{
  server = server.config.system.build.toplevel;

  base = vmTest ./vm/base.nix;
  reboot-policy = vmTest ./vm/reboot-policy.nix;
  health-check = vmTest ./vm/health-check.nix;
  checks = vmTest ./vm/checks.nix;
  k3s-checks = vmTest ./vm/k3s-checks.nix;
  monitoring = vmTest ./vm/monitoring.nix;
  drift = vmTest ./vm/drift.nix;
  # raid1-disks alone, its root striped, and its mdadm alerts. The reboot
  # trials (core) install and boot its default layout, both arrays
  # mirrored, under BIOS and UEFI.
  raid1-disks-raid0-uefi = raid1Test true 0;
  mdadm-scrub = vmTest ./vm/mdadm-scrub.nix;
  reboot-trial-bios = trialTest false "core";
  reboot-trial-uefi = trialTest true "core";
  reboot-trial-hangs = trialTest false "hangs";
  reboot-trial-boot-md12 = trialTest false "md12";
  reboot-trial-boot-md10 = trialTest false "md10";
  comin-ssh = vmTest ./vm/comin-ssh.nix;
  banlist = vmTest ./vm/banlist.nix;
  k3s = vmTest ./vm/k3s.nix;
  digitalocean = vmTest ./vm/digitalocean.nix;
  updater = vmTest ./vm/updater.nix;
  microvm = vmTest ./vm/microvm.nix;
  digitalocean-disk = import ./vm/digitalocean-disk.nix {
    inherit
      self
      pkgs
      nixpkgs
      disko
      ;
  };

  # The k3s module's agents and joining servers, which the VM test's single
  # server doesn't show. Evaluated, not built.
  k3s-roles =
    let
      node =
        settings:
        (server.extendModules {
          modules = [
            self.nixosModules.k3s
            {
              ethpandaops.k3s = {
                package = pkgs.k3s;
              }
              // settings;
            }
          ];
        }).config;
      join = {
        serverAddr = "https://192.0.2.1:6443";
        tokenFile = "/run/k3s-token";
      };
      snapshots = {
        enable = true;
        bucket = "etcd";
        folder = "example";
      };
      agent = node ({ role = "agent"; } // join);
      first = node {
        role = "server";
        etcdSnapshots = snapshots;
      };
      joining = node ({ role = "server"; } // join);

      execStart = c: c.systemd.services.k3s.serviceConfig.ExecStart;
      guarded =
        c:
        lib.hasInfix "k3s-etcd-guard" (toString (c.systemd.services.k3s.serviceConfig.ExecStartPre or [ ]));
      inhibitors = c: lib.filter (lib.hasPrefix "k3s") (lib.attrNames c.system.switch.inhibitors);
      kubeletConfigRefused =
        flags:
        refused "ethpandaops.k3s.extraFlags sets the kubelet's config file" (node {
          role = "server";
          extraFlags = flags;
        });
      results = {
        "every spelling of the kubelet's config file in extraFlags is refused" =
          lib.all kubeletConfigRefused
            [
              [ "--kubelet-arg=config=/x" ]
              [
                "--kubelet-arg"
                "config=/x"
              ]
              [ "--kubelet-arg config=/x" ]
              [ "--kubelet-arg=--config=/x" ]
            ];
        "other kubelet args are accepted" =
          !kubeletConfigRefused [
            "--kubelet-arg=max-pods=200"
            "--node-label=config=x"
          ];
        "agent registers with its server" = lib.hasInfix "--server https://192.0.2.1:6443" (
          execStart agent
        );
        "agent restarts on a switch" = agent.systemd.services.k3s.restartIfChanged;
        "agent has no etcd guard" = !guarded agent;
        "agent has no pre-minor snapshot" = !(agent.systemd.services ? k3s-pre-minor-snapshot);
        "agent's switch inhibitors" = inhibitors agent == [ "k3s-version" ];
        "agent's rollback guard" = lib.attrNames agent.ethpandaops.rollback.guard == [ "k3s-minor" ];
        "agent's k3s checks are outside health checks" =
          lib.all (c: agent.ethpandaops.checks.${c}.kind == "health" && agent.ethpandaops.checks.${c}.outside)
            [
              "k3s"
              "kubelet"
            ];
        "server's k3s checks are readiness checks" =
          lib.all
            (c: first.ethpandaops.checks.${c}.kind == "readiness" && !first.ethpandaops.checks.${c}.outside)
            [
              "k3s"
              "kubelet"
            ];
        "first server starts etcd" = lib.hasInfix "--cluster-init" (execStart first);
        "first server has the etcd guard" = guarded first;
        "first server waits for a reboot" = !first.systemd.services.k3s.restartIfChanged;
        "first server's switch inhibitors" =
          inhibitors first == [
            "k3s-server-snapshots"
            "k3s-server-unit"
            "k3s-version"
          ];
        "joining server joins" =
          lib.hasInfix "--server https://192.0.2.1:6443" (execStart joining)
          && !lib.hasInfix "--cluster-init" (execStart joining);
        "joining server has no etcd guard" = !guarded joining;
        "joining server's snapshot inhibitor is off" =
          joining.system.switch.inhibitors.k3s-server-snapshots == "off";
      };
      # Settings the module refuses, each by the start of its message.
      refusals = {
        "ethpandaops.k3s.serverAddr is required" = node { role = "agent"; };
        "ethpandaops.k3s.tokenFile is required" = node {
          role = "agent";
          serverAddr = "https://192.0.2.1:6443";
        };
        "ethpandaops.k3s.dataDir is" =
          (server.extendModules {
            modules = [
              self.nixosModules.k3s
              {
                ethpandaops.k3s = {
                  package = pkgs.k3s;
                  role = "server";
                  dataDir = "/srv/k3s";
                };
                services.k3s.manifests.example.content = { };
              }
            ];
          }).config;
      };
      refused = message: c: lib.any (a: !a.assertion && lib.hasPrefix message a.message) c.assertions;
      failed =
        lib.attrNames (lib.filterAttrs (_: ok: !ok) results)
        ++ map (m: "accepted: ${m}") (lib.attrNames (lib.filterAttrs (m: c: !refused m c) refusals));
    in
    pkgs.runCommand "k3s-roles" { failed = lib.concatStringsSep "; " failed; } ''
      if [ -n "$failed" ]; then
        echo "k3s-roles failed: $failed"
        exit 1
      fi
      touch $out
    '';

  # The kernel metrics' audit rules: what a host can't combine with them is
  # refused, log shipping alone loads them too, a lock without them warns,
  # a locked rule set evaluates, isn't reloaded on a switch, and needs a
  # reboot when it changes, log shipping alone brings the rule for a
  # person's commands and the login uid lock, set before any rule, each of
  # which turns off, an executable to leave out must come from a package,
  # and a k3s host knows k3s's BPF loaders.
  # Evaluated, not built.
  kernel-audit =
    let
      host =
        extra:
        (server.extendModules {
          modules = [ extra ];
        }).config;
      logs = {
        ethpandaops.monitoring.logs = {
          enable = true;
          targets.main = {
            endpoint = "https://otlp.example.org";
            user = "example";
            passwordFile = "/run/otlp-password";
          };
        };
      };
      kernelRules = (host { }).ethpandaops.monitoring.kernel.auditRules;
      hasKernelRules = c: lib.all (rule: lib.elem rule c.security.audit.rules) kernelRules;
      warns = c: lib.any (lib.hasInfix "a module load the lock refuses is silent") c.warnings;
      refused = message: c: lib.any (a: !a.assertion && lib.hasPrefix message a.message) c.assertions;
      refusals = {
        "ethpandaops.monitoring.kernel.audit needs the kernel's audit system" = host {
          security.audit.enable = lib.mkForce false;
        };
        "ethpandaops.monitoring.kernel.audit needs auditd" = host {
          security.auditd.enable = lib.mkForce false;
        };
        "security.audit.rules has a rule twice" = host {
          security.audit.rules = [
            "-w /etc/example -p wa -k example"
            "-w /etc/example -p wa -k example"
          ];
        };
        # A store path typed in, which no package puts on the host.
        "ethpandaops.monitoring.logs.userCommands.excludeExecutables:" = host {
          imports = [ logs ];
          ethpandaops.monitoring.logs.userCommands.excludeExecutables = [
            "/nix/store/00000000000000000000000000000000-git-2.56.1/bin/git"
          ];
        };
      };
      plain = host { ethpandaops.kernelModules.lock = true; };
      logsOnly = host {
        imports = [ logs ];
        ethpandaops.monitoring.kernel.audit = false;
        ethpandaops.kernelModules.lock = true;
      };
      neither = host {
        ethpandaops.monitoring.kernel.audit = false;
        ethpandaops.kernelModules.lock = true;
      };
      locked = host {
        imports = [ logs ];
        security.audit.enable = "lock";
      };
      results = {
        "the kernel rules load by default" = hasKernelRules plain && !warns plain;
        "log shipping loads them with kernel.audit off, without a warning" =
          hasKernelRules logsOnly && !warns logsOnly;
        "neither loads them, and the lock warns" = !hasKernelRules neither && warns neither;
        "a locked rule set evaluates and isn't reloaded on a switch" =
          locked.security.audit.enable == "lock"
          && !locked.systemd.services.audit-rules-nixos.restartIfChanged;
        "a change to a locked rule set needs a reboot, an unlocked one doesn't" =
          lib.elem "etc/systemd/system/audit-rules-nixos.service" locked.ethpandaops.reboot.detect.components
          && !lib.elem "etc/systemd/system/audit-rules-nixos.service" plain.ethpandaops.reboot.detect.components
          &&
            locked.ethpandaops.fingerprint.rebootInputs != (host {
              imports = [ logs ];
              security.audit.enable = "lock";
              security.audit.rules = [ "-w /etc/example -p wa -k example" ];
            }).ethpandaops.fingerprint.rebootInputs;
        "each rule once with log shipping" = lib.allUnique (host logs).security.audit.rules;
        "log shipping alone records a person's commands and locks login uids, first, and each turns off" =
          let
            userExec = c: lib.any (lib.hasSuffix "-k user-exec") c.security.audit.rules;
            immutable = c: lib.elem "--loginuid-immutable" c.security.audit.rules;
            off = host {
              imports = [ logs ];
              ethpandaops.monitoring.logs = {
                userCommands.enable = false;
                loginuidImmutable = false;
              };
            };
          in
          userExec (host logs)
          # Before any rule, which could fail to load and stop auditctl.
          && lib.head (host logs).security.audit.rules == "--loginuid-immutable"
          && !userExec plain
          && !immutable plain
          && !userExec off
          && !immutable off;
        "an executable a package puts on the host can be left out" =
          !refused "ethpandaops.monitoring.logs.userCommands.excludeExecutables:" (host {
            imports = [ logs ];
            ethpandaops.monitoring.logs.userCommands.excludeExecutables = [ (lib.getExe pkgs.git) ];
          });
        # runc loads a BPF program for every container it starts.
        "a k3s host knows runc, containerd and k3s as BPF loaders, a host without k3s doesn't" =
          let
            known = c: c.ethpandaops.monitoring.kernel.bpf.knownLoaders;
            k3s = host { services.k3s.enable = true; };
          in
          lib.subtractLists (known k3s) [
            "runc"
            "containerd"
            "k3s"
          ] == [ ]
          && !lib.elem "k3s" (known plain);
      };
      failed =
        lib.attrNames (lib.filterAttrs (_: ok: !ok) results)
        ++ map (m: "accepted: ${m}") (lib.attrNames (lib.filterAttrs (m: c: !refused m c) refusals));
    in
    pkgs.runCommand "kernel-audit" { failed = lib.concatStringsSep "; " failed; } ''
      if [ -n "$failed" ]; then
        echo "kernel-audit failed: $failed"
        exit 1
      fi
      touch $out
    '';

  # monitoring.logs.targets and monitoring.metrics.targets: each target
  # gets a service of its own that shares no state, port or credential with
  # another's, the options from before targets make targets.default, which
  # keeps the unit and state directory they had, the ban list follows the
  # one log target or the one it names, what a target can't be is refused,
  # and each service's own command passes fluent-bit's or vmagent's dry run.
  monitoring-targets =
    let
      host =
        extra:
        (server.extendModules {
          modules = [ extra ];
        }).config;
      # Two log targets, one with a password and a CA.
      twoLogs = {
        enable = true;
        targets.main = {
          endpoint = "https://otlp.example.org";
          user = "host-example";
          passwordFile = "/run/otlp-main";
          tls.caFile = "/etc/ssl/example-ca.pem";
        };
        targets.archive.endpoint = "http://192.0.2.7:4318";
      };
      two = host {
        ethpandaops.monitoring = {
          logs = twoLogs;
          metrics.targets.main = {
            url = "https://metrics.example.org/api/v1/write";
            user = "host-example";
            passwordFile = "/run/remote-write-main";
            tls = {
              certFile = "/run/client.pem";
              keyFile = "/run/client.key";
            };
          };
        };
      };
      legacy = host {
        ethpandaops.monitoring.logs = {
          enable = true;
          endpoint = "https://otlp.example.org";
          user = "host-example";
          passwordFile = "/run/otlp-password";
        };
      };
      units =
        c:
        lib.filter (u: builtins.match "(fluent-bit|vmagent)(-.*)?" u != null) (
          lib.attrNames c.systemd.services
        );
      unit = c: u: c.systemd.services.${u}.serviceConfig;
      superseded =
        c: lib.any (lib.hasInfix "superseded by ethpandaops.monitoring.logs.targets") c.warnings;
      logsTo =
        targets:
        host {
          ethpandaops.monitoring.logs = {
            enable = true;
            inherit targets;
          };
        };
      refusals = {
        "ethpandaops.monitoring.logs is on with no targets" = host {
          ethpandaops.monitoring.logs.enable = true;
        };
        "ethpandaops.monitoring.logs.targets.x.endpoint must look like" = logsTo {
          x.endpoint = "otlp.example.org";
        };
        "ethpandaops.monitoring.logs.targets.x: user and passwordFile go together" = logsTo {
          x = {
            endpoint = "https://otlp.example.org";
            user = "host-example";
          };
        };
        "ethpandaops.monitoring.logs.targets.x: tls.certFile and tls.keyFile go together" = logsTo {
          x = {
            endpoint = "https://otlp.example.org";
            tls.certFile = "/run/client.pem";
          };
        };
        "ethpandaops.monitoring.logs.targets.x: tls settings need an https:// address" = logsTo {
          x = {
            endpoint = "http://otlp.example.org";
            tls.caFile = "/etc/ssl/example-ca.pem";
          };
        };
        "ethpandaops.monitoring.logs.targets.Main: a target's name is" = logsTo {
          Main.endpoint = "https://otlp.example.org";
        };
        "ethpandaops.monitoring.metrics.targets.x.url must look like" = host {
          ethpandaops.monitoring.metrics.targets.x.url = "metrics.example.org/api/v1/write";
        };
        "ethpandaops.banlist.logTarget is nowhere, which isn't one of" = host {
          ethpandaops.monitoring.logs = twoLogs;
          ethpandaops.banlist = {
            mode = "shadow";
            logTarget = "nowhere";
          };
        };
        "ethpandaops.monitoring.logs.targets.x: basic auth needs HTTPS" = logsTo {
          x = plainAuth // {
            endpoint = "http://otlp.example.org";
          };
        };
        "ethpandaops.monitoring.metrics.targets.x: basic auth needs HTTPS" = host {
          ethpandaops.monitoring.metrics.targets.x = plainAuth // {
            url = "http://metrics.example.org/api/v1/write";
          };
        };
        # The target's allowInsecureHttp isn't the ban list's.
        "ethpandaops.banlist.url needs HTTPS" = host {
          ethpandaops.monitoring.logs = insecureLogs;
          ethpandaops.banlist.mode = "shadow";
        };
        "ethpandaops.monitoring.logs.targets.creds.endpoint must look like" = logsTo {
          creds.endpoint = "https://secret-token@otlp.example.org";
        };
        "ethpandaops.monitoring.metrics.targets.creds.url must look like" = host {
          ethpandaops.monitoring.metrics.targets.creds.url =
            "https://host-example:secret@metrics.example.org/api/v1/write";
        };
        "ethpandaops.monitoring.logs.targets.x.passwordFile is in the Nix store" = logsTo {
          x = plainAuth // {
            endpoint = "https://otlp.example.org";
            passwordFile = "${builtins.storeDir}/00000000000000000000000000000000-otlp-password";
          };
        };
        "ethpandaops.monitoring.metrics.targets.x.tls.keyFile is in the Nix store" = host {
          ethpandaops.monitoring.metrics.targets.x = {
            url = "https://metrics.example.org/api/v1/write";
            tls = {
              certFile = "/run/client.pem";
              keyFile = "${builtins.storeDir}/00000000000000000000000000000000-client.key";
            };
          };
        };
        "ethpandaops.banlist.passwordFile is in the Nix store" = host {
          ethpandaops.banlist = {
            mode = "shadow";
            url = "https://otlp.example.org/banlist/v1";
            user = "host-example";
            passwordFile = "${builtins.storeDir}/00000000000000000000000000000000-otlp-password";
          };
        };
        "ethpandaops.monitoring.logs: duplicate metrics ports" = logsTo {
          default.endpoint = "https://otlp.example.org";
          archive = {
            endpoint = "https://otlp.example.net";
            metricsPort = 2020;
          };
        };
      };
      plainAuth = {
        user = "host-example";
        passwordFile = "/run/otlp-password";
      };
      insecureLogs = {
        enable = true;
        targets.x = plainAuth // {
          endpoint = "http://otlp.example.org";
          allowInsecureHttp = true;
        };
      };
      port = c: name: c.ethpandaops.monitoring.logs.targets.${name}.metricsPort;
      named = name: { ${name}.endpoint = "https://otlp.example.org"; };
      # default with a target whose name sorts before it.
      paired = logsTo (named "default" // named "archive");
      refused = message: c: lib.any (a: !a.assertion && lib.hasPrefix message a.message) c.assertions;
      results = {
        "a service per target, and none without targets" =
          units two == [
            "fluent-bit-archive"
            "fluent-bit-main"
            "vmagent-main"
          ]
          && units (host { }) == [ ];
        "each target's own state and only its own credentials" =
          (unit two "fluent-bit-main").StateDirectory == "fluent-bit-main"
          && (unit two "fluent-bit-archive").StateDirectory == "fluent-bit-archive"
          && (unit two "vmagent-main").StateDirectory == "vmagent-main"
          &&
            (unit two "fluent-bit-main").LoadCredential == [
              "ca:/etc/ssl/example-ca.pem"
              "password:/run/otlp-main"
            ]
          && (unit two "fluent-bit-archive").LoadCredential == [ ]
          &&
            (unit two "vmagent-main").LoadCredential == [
              "cert:/run/client.pem"
              "key:/run/client.key"
              "password:/run/remote-write-main"
            ];
        # So a host that shipped before targets carries on from its journal
        # position and buffer.
        "endpoint, user and passwordFile alone are targets.default, as fluent-bit.service with its state, with a warning" =
          units legacy == [ "fluent-bit" ]
          && (unit legacy "fluent-bit").StateDirectory == "fluent-bit"
          && lib.attrNames legacy.ethpandaops.monitoring.logs.targets == [ "default" ]
          && legacy.ethpandaops.monitoring.logs.targets.default.endpoint == "https://otlp.example.org"
          && legacy.ethpandaops.monitoring.logs.targets.default.user == "host-example"
          && (unit legacy "fluent-bit").LoadCredential == [ "password:/run/otlp-password" ]
          && superseded legacy
          && !superseded two;
        # The ban list comes from the endpoint of the one log target; with
        # two, nothing guesses which, and logTarget names one.
        "the ban list's defaults are the one log target's, none with two, and logTarget's" =
          legacy.ethpandaops.banlist.url == "https://otlp.example.org/banlist/v1"
          && legacy.ethpandaops.banlist.user == "host-example"
          && legacy.ethpandaops.banlist.passwordFile == "/run/otlp-password"
          && two.ethpandaops.banlist.url == null
          && two.ethpandaops.banlist.user == null
          && (
            let
              named =
                (host {
                  ethpandaops.monitoring.logs = twoLogs;
                  ethpandaops.banlist.logTarget = "main";
                }).ethpandaops.banlist;
            in
            named.url == "https://otlp.example.org/banlist/v1"
            && named.user == "host-example"
            && named.passwordFile == two.ethpandaops.monitoring.logs.targets.main.passwordFile
          );
        # allowInsecureHttp on the target and on the ban list each accept
        # the HTTP address they're set on.
        "allowInsecureHttp lets basic auth over HTTP, the ban list's separately" =
          let
            c = host {
              ethpandaops.monitoring.logs = insecureLogs;
              ethpandaops.banlist = {
                mode = "shadow";
                allowInsecureHttp = true;
              };
            };
          in
          !refused "ethpandaops.monitoring.logs.targets.x: basic auth needs HTTPS" c
          && !refused "ethpandaops.banlist.url needs HTTPS" c
          && c.ethpandaops.banlist.url == "http://otlp.example.org/banlist/v1";
        # A target's port is its own: no other target, added or removed,
        # moves it, so its alarms and counters stay put.
        "default serves its counters on 2020 and each other target on a port its name alone decides" =
          port (logsTo (named "default")) "default" == 2020
          && port paired "default" == 2020
          && port (logsTo (named "main")) "main" == port (logsTo (named "archive" // named "main")) "main"
          && port (logsTo (named "main")) "main" >= 20000
          && port (logsTo (named "main")) "main" != port (logsTo (named "archive")) "archive";
        "a metricsPort below 1024, which fluent-bit can't bind, is refused" =
          let
            at =
              p:
              port (logsTo {
                x = {
                  endpoint = "https://otlp.example.org";
                  metricsPort = p;
                };
              }) "x";
          in
          !(builtins.tryEval (at 1023)).success && at 1024 == 1024;
        "credentials in an https endpoint are refused for that, not as basic auth over HTTP" =
          let
            c = logsTo {
              creds = plainAuth // {
                endpoint = "https://secret-token@otlp.example.org";
              };
            };
          in
          refused "ethpandaops.monitoring.logs.targets.creds.endpoint must look like" c
          && !refused "ethpandaops.monitoring.logs.targets.creds: basic auth needs HTTPS" c;
      };
      failed =
        lib.attrNames (lib.filterAttrs (_: ok: !ok) results)
        ++ map (m: "accepted: ${m}") (lib.attrNames (lib.filterAttrs (m: c: !refused m c) refusals));
      start = u: (unit two u).ExecStart;
    in
    pkgs.runCommand "monitoring-targets" { failed = lib.concatStringsSep "; " failed; } ''
      if [ -n "$failed" ]; then
        echo "monitoring-targets failed: $failed"
        exit 1
      fi
      export STATE_DIRECTORY=$TMPDIR/state CREDENTIALS_DIRECTORY=$TMPDIR/credentials
      mkdir -p "$STATE_DIRECTORY" "$CREDENTIALS_DIRECTORY"
      echo example >"$CREDENTIALS_DIRECTORY/password"
      ${start "fluent-bit-main"} --dry-run
      ${start "fluent-bit-archive"} --dry-run
      ${start "vmagent-main"} -dryRun
      # Each fluent-bit serves its counters on its own port.
      ports=$(grep -ho -- '--config [^ ]*' ${start "fluent-bit-main"} ${start "fluent-bit-archive"} |
        cut -d' ' -f2 | xargs grep -h 'http_port:' | sort -u | wc -l)
      if [ "$ports" != 2 ]; then
        echo "monitoring-targets failed: the two fluent-bits share a port"
        exit 1
      fi
      # Each fluent-bit serves on its target's metricsPort.
      served() {
        grep -ho -- '--config [^ ]*' "$1" | cut -d' ' -f2 | xargs grep -h 'http_port:' | awk '{ print $2 }'
      }
      if [ "$(served ${(unit paired "fluent-bit").ExecStart})" != 2020 ] ||
        [ "$(served ${(unit paired "fluent-bit-archive").ExecStart})" != ${toString (port paired "archive")} ]; then
        echo "monitoring-targets failed: a fluent-bit doesn't serve on its target's metricsPort"
        exit 1
      fi
      touch $out
    '';

  # static-network's resolvers preset becomes the host's DNS servers, a host's
  # own networking.nameservers win over it, and with neither the module still
  # refuses the host.
  static-network-resolvers =
    let
      host =
        extra:
        (nixpkgs.lib.nixosSystem {
          modules = [
            self.nixosModules.static-network
            {
              nixpkgs.hostPlatform = "x86_64-linux";
              system.stateVersion = lib.trivial.release;
              ethpandaops.network = {
                mac = "02:00:00:00:00:01";
                ipv4 = {
                  address = "192.0.2.10";
                  gateway = "192.0.2.1";
                };
              };
            }
            extra
          ];
        }).config;
      refused = c: lib.any (a: !a.assertion && lib.hasInfix "no DNS servers" a.message) c.assertions;
      preset = host { ethpandaops.network.resolvers = "hetzner"; };
      own = host {
        ethpandaops.network.resolvers = "hetzner";
        networking.nameservers = [ "192.0.2.53" ];
      };
      none = host { };
      problems =
        lib.optional (
          preset.networking.nameservers != [
            "185.12.64.1"
            "185.12.64.2"
            "2a01:4ff:ff00::add:1"
            "2a01:4ff:ff00::add:2"
          ]
          || refused preset
        ) "the hetzner preset isn't Hetzner's four resolvers"
        ++ lib.optional (
          own.networking.nameservers != [ "192.0.2.53" ]
        ) "the preset overrode a host's own nameservers"
        ++ lib.optional (!refused none) "a host with no DNS servers was accepted";
    in
    pkgs.runCommand "static-network-resolvers" { } (
      if problems == [ ] then
        "touch $out"
      else
        "echo ${lib.escapeShellArg (lib.concatStringsSep "; " problems)}; exit 1"
    );

  # microvm refuses what would take its policy away or around it, or that it
  # couldn't load whole, and accepts a plain host.
  microvm-refusals =
    let
      host =
        extra:
        (nixpkgs.lib.nixosSystem {
          modules = [
            self.nixosModules.microvm
            {
              nixpkgs.hostPlatform = "x86_64-linux";
              system.stateVersion = lib.trivial.release;
              ethpandaops.microvm = {
                uplink = "eth0";
                address = "192.0.2.10";
                guests.web = {
                  index = 1;
                  config = { };
                };
              };
            }
            extra
          ];
        }).config;
      refused = message: c: lib.any (a: !a.assertion && lib.hasInfix message a.message) c.assertions;
      # A name the option type refuses fails evaluation outright.
      nameRefused =
        name:
        !(builtins.tryEval
          (host {
            ethpandaops.microvm.guests.${name} = {
              index = 2;
              config = { };
            };
          }).ethpandaops.microvm.guests.${name}.name
        ).success;
      cases = [
        {
          what = "a glibc Firecracker";
          ok = refused "musl build" (host {
            ethpandaops.microvm.package = lib.mkForce (import nixpkgs { system = "x86_64-linux"; }).firecracker;
          });
        }
        {
          what = "nftables flushing its ruleset";
          ok = refused "flushRuleset" (host {
            networking.nftables = {
              enable = true;
              flushRuleset = true;
            };
          });
        }
        {
          what = "publishing sshd's port";
          ok = refused "the host itself listens on" (host {
            services.openssh.enable = true;
            ethpandaops.microvm.guests.web.publish = [
              {
                protocol = "tcp";
                port = 22;
              }
            ];
          });
        }
        {
          what = "docker";
          ok = refused "forwards on the uplink" (host {
            virtualisation.docker.enable = true;
          });
        }
        {
          what = "default.forwarding";
          ok = refused "forwards on the uplink" (host {
            boot.kernel.sysctl."net.ipv4.conf.default.forwarding" = 1;
          });
        }
        {
          what = "a guest named firewall";
          ok = nameRefused "firewall";
        }
        {
          what = "a guest name with a hyphen";
          ok = nameRefused "web-setup";
        }
        {
          what = "egress entries that overlap";
          ok = refused "has entries that overlap" (host {
            ethpandaops.microvm.guests.web.egress = [
              {
                address = "198.51.100.0/24";
                protocol = "tcp";
                port = "1000-2000";
              }
              {
                address = "198.51.100.7";
                protocol = "tcp";
                port = 1500;
              }
            ];
          });
        }
        {
          what = "a plain host (accepted, ip_forward = false too, egress entries that only touch)";
          ok =
            !lib.any (a: !a.assertion && lib.hasPrefix "ethpandaops.microvm" a.message)
              (host {
                boot.kernel.sysctl."net.ipv4.ip_forward" = false;
                ethpandaops.microvm.guests.web.egress = [
                  {
                    address = "198.51.100.0/25";
                    protocol = "tcp";
                    port = 443;
                  }
                  {
                    address = "198.51.100.128/25";
                    protocol = "tcp";
                    port = 443;
                  }
                  {
                    address = "198.51.100.0/24";
                    protocol = "udp";
                    port = 443;
                  }
                  {
                    address = "198.51.100.7";
                    protocol = "tcp";
                    port = "1000-1999";
                  }
                  {
                    address = "198.51.100.7";
                    protocol = "tcp";
                    port = 2000;
                  }
                ];
              }).assertions;
        }
      ];
      failed = map (c: c.what) (lib.filter (c: !c.ok) cases);
    in
    pkgs.runCommand "microvm-refusals" { } (
      if failed == [ ] then
        "echo ${toString (lib.length cases)} cases; touch $out"
      else
        "echo 'not as expected: '${lib.escapeShellArg (lib.concatStringsSep "; " failed)}; exit 1"
    );

  # raid1-disks refuses a kernel that can't assemble arrays made by a newer one.
  raid1-rejects-old-kernel =
    let
      failed =
        lib.filter (a: !a.assertion)
          (server.extendModules {
            modules = [ { boot.kernelPackages = lib.mkForce pkgs.linuxPackages_6_18; } ];
          }).config.assertions;
    in
    pkgs.runCommand "raid1-rejects-old-kernel" { } (
      if lib.any (a: lib.hasInfix "can't assemble md arrays" a.message) failed then
        "touch $out"
      else
        "echo 'raid1-disks accepted a 6.18 kernel'; exit 1"
    );

  # raid1-disks' rootLevel changes the root array's level and nothing else:
  # the ESP stays a metadata-1.0 mirror and GRUB installs the same way.
  raid1-root-level =
    let
      striped = (server.extendModules { modules = [ { ethpandaops.raid1.rootLevel = 0; } ]; }).config;
      md = c: c.disko.devices.mdadm;
      # What the layout declares for the ESP (disko adds derived scripts).
      esp = c: {
        inherit ((md c).esp) level metadata;
        inherit ((md c).esp.content) format mountpoint mountOptions;
      };
      grub = c: {
        inherit (c.boot.loader.grub)
          efiSupport
          efiInstallAsRemovable
          devices
          mirroredBoots
          ;
      };
      problems =
        lib.optional ((md server.config).root.level != 1) "the default root isn't RAID1"
        ++ lib.optional ((md striped).root.level != 0) "rootLevel = 0 didn't stripe the root"
        ++ lib.optional (esp striped != esp server.config) "rootLevel changed the ESP's array"
        ++ lib.optional (grub striped != grub server.config) "rootLevel changed how GRUB installs"
        ++ lib.optional (
          (md striped).esp.level != 1 || (md striped).esp.metadata != "1.0"
        ) "the ESP isn't a metadata-1.0 RAID1";
    in
    pkgs.runCommand "raid1-root-level" { } (
      if problems == [ ] then
        "echo 'root RAID1 by default, RAID0 with rootLevel = 0; ESP and GRUB unchanged'; touch $out"
      else
        "echo ${lib.escapeShellArg (lib.concatStringsSep "; " problems)}; exit 1"
    );

  # fingerprint.toplevel ignores the configuration revision and the
  # nixos-modules commit in /etc/nixhost/modules.json, which change the
  # system itself (nixos-version and the deploy lag metrics report them).
  # Evaluated, not built. That every key the rollouts read is there is
  # rollout-plan's: its default classes name them all, and a plan whose hosts
  # lack one is refused.
  fingerprint-revision =
    let
      at =
        rev:
        (server.extendModules {
          modules = [
            {
              system.configurationRevision = rev;
              # Over the pinned stamp (vm/modules-stamp.nix).
              environment.etc."nixhost/modules.json".text = lib.mkOverride 40 (builtins.toJSON { inherit rev; });
            }
          ];
        }).config;
      a = at "1111111111111111111111111111111111111111";
      b = at "2222222222222222222222222222222222222222";
    in
    pkgs.runCommand "fingerprint-revision" { } (
      if a.ethpandaops.fingerprint.toplevel != b.ethpandaops.fingerprint.toplevel then
        "echo 'fingerprint.toplevel changes with the configuration revision or the nixos-modules commit'; exit 1"
      else if a.system.build.toplevel.drvPath == b.system.build.toplevel.drvPath then
        "echo 'the revisions do not change the system, so this proves nothing'; exit 1"
      else
        "touch $out"
    );

  # fleet deploy's expression for the keys a host's comin takes
  # (fleet/deploy-keys.nix), applied to ethpandaops.deploy as a host
  # evaluates it. It takes a missing option as none, for hosts locked to an
  # older nixos-modules, so one that names an option the module doesn't
  # declare reads no keys and only this shows it. Evaluated, not built.
  deploy-keys =
    let
      keysOf =
        deploy:
        import ../fleet/deploy-keys.nix
          (server.extendModules { modules = [ { ethpandaops.deploy = deploy; } ]; })
          .config.ethpandaops.deploy;
      signers = builtins.toFile "allowed_signers" "alice@example.org ssh-ed25519 AAAAC3NzaC1lZDI1NTE5\n";
      gpg = builtins.toFile "alice.asc" "-----BEGIN PGP PUBLIC KEY BLOCK-----\n";
      none = keysOf { };
      both = keysOf {
        allowedSignersFile = signers;
        gpgPublicKeyFiles = [ gpg ];
      };
      show = v: lib.escapeShellArg (builtins.toJSON v);
    in
    pkgs.runCommand "deploy-keys" { } (
      if
        none != {
          ssh = null;
          gpg = [ ];
        }
      then
        "echo 'with no keys set it read '${show none}; exit 1"
      else if
        both != {
          ssh = builtins.readFile signers;
          gpg = [ (builtins.readFile gpg) ];
        }
      then
        "echo 'with allowedSignersFile and gpgPublicKeyFiles set it read '${show both}; exit 1"
      else
        "touch $out"
    );

  # lib.rolloutPlan over a small fleet made from the example server: the
  # order it promises (canaries cheapest group first and a `last` group's
  # after them, groups in order with their lead host first, a list of groups
  # as one wave in the list's order, `last` groups at the end), and the JSON
  # the promoter's tests check they can step through (promoter, PLAN_JSON).
  rollout-plan =
    let
      host =
        name: env: group: extra:
        server.extendModules {
          modules = [
            {
              networking.hostName = lib.mkForce name;
              ethpandaops.host = {
                fleet = "example";
                environment = lib.mkForce env;
              };
              ethpandaops.deploy.branch = "deploy/${name}";
              ethpandaops.rollout = {
                inherit group;
              }
              // extra;
            }
          ];
        };
      hosts = {
        s-small-1 = host "s-small-1" "staging" "small" { };
        s-server = host "s-server" "staging" "server" { };
        p-large-1 = host "p-large-1" "production" "large" { canary = true; };
        p-large-2 = host "p-large-2" "production" "large" { };
        p-small-1 = host "p-small-1" "production" "small" { canary = true; };
        p-small-2 = host "p-small-2" "production" "small" { };
        p-small-3 = host "p-small-3" "production" "small" { lead = true; };
        p-server = host "p-server" "production" "server" { };
        p-precious = host "p-precious" "production" "precious" { };
        p-precious-0 = host "p-precious-0" "production" "precious" { canary = true; };
      };
      alarms = [
        "smart"
        "raid-degraded"
        "disk-full"
      ];
      # Alarms are kinds the Node reporter writes, in a list.
      refused =
        a:
        !(builtins.tryEval
          (self.lib.rolloutPlan {
            inherit hosts;
            alarms = a;
          }).fleet
        ).success;
      # batch maps classes before reboot to 1 or more.
      refusedBatch =
        b:
        !(builtins.tryEval
          (self.lib.rolloutPlan {
            inherit hosts;
            batch = b;
          }).fleet
        ).success;
      # approveEvery lists environments after the first.
      refusedApproval =
        e:
        !(builtins.tryEval
          (self.lib.rolloutPlan {
            inherit hosts;
            approveEvery = e;
          }).fleet
        ).success;
      # Classes checked on stand-in hosts, which have just what rolloutPlan
      # reads (a whole system per variant would cost minutes), each with
      # nixos-modules' fingerprint keys plus the ones it's given. A class of
      # a fleet's own has its minutes, so only the class can refuse a plan.
      standIn = keys: standInWith (fingerprintOf (lib.genAttrs keys (_: "x")));
      # A fingerprint as the real option merges it: nixos-modules' own keys
      # and the definitions given.
      fingerprintOf =
        defs:
        (lib.evalModules {
          modules = [
            {
              options.ethpandaops.fingerprint =
                (import ../modules/fingerprint.nix {
                  inherit lib;
                  config = { };
                  extendModules = null;
                }).options.ethpandaops.fingerprint;
            }
            {
              config.ethpandaops.fingerprint =
                lib.genAttrs (lib.attrNames hosts.p-small-1.config.ethpandaops.fingerprint) (_: "x") // defs;
            }
          ];
        }).config.ethpandaops.fingerprint;
      standInWith = fingerprint: name: {
        config.ethpandaops = {
          host = {
            fleet = "example";
            environment = "production";
          };
          rollout = {
            group = "small";
            canary = false;
            lead = false;
          };
          kubernetes.nodeName = name;
          deploy = {
            branch = "deploy/${name}";
            allowedSignersFile = null;
            gpgPublicKeyFiles = [ ];
          };
          checks = { };
          inherit fingerprint;
        };
      };
      every = [
        "a"
        "b"
        "c"
      ];
      withKey = names: lib.genAttrs every (n: standIn (lib.optional (lib.elem n names) "k3sVersion") n);
      withClass =
        hs: class:
        (builtins.tryEval
          (self.lib.rolloutPlan {
            hosts = hs;
            environments = [ "production" ];
            groups = [ "small" ];
            classes = [
              { name = "switch"; }
              {
                name = "reboot";
                fields = [
                  "kernel"
                  "initrd"
                  "systemd"
                  "kernelParams"
                  "kernelModules"
                  "inhibitors"
                ];
              }
              class
            ];
            soak.production.${class.name} = 10;
            canaryExtra.${class.name} = 10;
            promote.${class.name} = 10;
          }).fleet
        ).success;
      minor = {
        name = "k3s-minor";
        series = [ "k3sVersion" ];
      };
      classesChecked =
        withClass (withKey every) minor
        && !withClass (withKey [ ]) minor
        && !withClass (withKey [
          "a"
          "b"
        ]) minor
        && !withClass (withKey every) (
          removeAttrs minor [ "series" ]
          // {
            serie = [ "k3sVersion" ];
          }
        )
        && !withClass (withKey every) { name = "k3s-minor"; }
        && !withClass (withKey every) (minor // { alone = [ "kernal" ]; })
        # A fleet's key whose only definition is a mkIf that's false: the
        # option lists it, reading it throws, and the promoter couldn't read
        # the fingerprint. Refused whether a class names it or not.
        && !withClass (lib.genAttrs every (
          standInWith (fingerprintOf {
            k3sVersion = lib.mkIf false "1.35.10+k3s1";
          })
        )) minor
        && !withClass (lib.genAttrs every (
          standInWith (fingerprintOf {
            k3sVersion = "1.35.10+k3s1";
            k3sUnit = lib.mkIf false "x";
          })
        )) minor
        && withClass (lib.genAttrs every (
          standInWith (fingerprintOf {
            k3sVersion = lib.mkIf true "1.35.10+k3s1";
          })
        )) minor;
      # The hosts' GPG key files reach the promoter as text, and every host
      # must list the same.
      gpgKeysOf =
        files:
        builtins.tryEval
          (self.lib.rolloutPlan {
            hosts = lib.mapAttrs (
              name: f: lib.recursiveUpdate (standIn [ ] name) { config.ethpandaops.deploy.gpgPublicKeyFiles = f; }
            ) files;
            environments = [ "production" ];
            groups = [ "small" ];
          }).gpgPublicKeys;
      gpgKey = builtins.toFile "key.asc" "a key\n";
      gpgChecked =
        gpgKeysOf {
          a = [ gpgKey ];
          b = [ gpgKey ];
        } == {
          success = true;
          value = [ "a key\n" ];
        }
        && !(gpgKeysOf {
          a = [ gpgKey ];
          b = [ ];
        }).success;
      plan = self.lib.rolloutPlan {
        inherit hosts alarms;
        groups = [
          [
            "small"
            "large"
          ]
          "server"
        ];
        last = [ "precious" ];
        batch.switch = 3;
        windows.production = {
          start = "07:00";
          end = "16:00";
        };
      };
      waves = env: map (w: [ w.name ] ++ w.hosts) plan.environments.${env}.waves;
      expected = {
        staging = [
          [
            "small+large"
            "s-small-1"
          ]
          [
            "server"
            "s-server"
          ]
        ];
        production = [
          [
            "canary"
            "p-small-1"
            "p-large-1"
            "p-precious-0"
          ]
          [
            "small+large"
            "p-small-3"
            "p-small-2"
            "p-large-2"
          ]
          [
            "server"
            "p-server"
          ]
          [
            "precious"
            "p-precious"
          ]
        ];
      };
      ok =
        waves "staging" == expected.staging
        && waves "production" == expected.production
        && plan.hosts.p-small-2.deployBranch == "deploy/p-small-2"
        && plan.windows.production.start == 420
        && plan.alarms == alarms
        && refused true
        && refused [ "smart:sda" ]
        && !refused [ "failed-unit" ]
        && plan.budgets.repost == 240
        && plan.batch == { switch = 3; }
        && refusedBatch { reboot = 2; }
        && refusedBatch { switch = 0; }
        && refusedBatch { swtich = 2; }
        && !refusedBatch { switch = 2; }
        && plan.approveEvery == [ ]
        && refusedApproval [ "staging" ]
        && refusedApproval [ "elsewhere" ]
        && refusedApproval "production"
        && !refusedApproval [ "production" ]
        && classesChecked
        && gpgChecked;
    in
    pkgs.writeText "rollout-plan.json" (
      assert lib.assertMsg classesChecked
        "rolloutPlan let a class through that never fires (a fingerprint key no host or not every host has, a misspelt attribute, or nothing to compare) or a fingerprint key with no value (a mkIf that's false), or refused one that's fine";
      assert lib.assertMsg ok
        "rolloutPlan: ${
          builtins.toJSON {
            staging = waves "staging";
            production = waves "production";
          }
        }";
      builtins.toJSON plan
    );

  node-alarms = import ./node-alarms.nix { inherit pkgs; };

  # The promoter's tests: its decisions, and promote.py against a real git
  # remote with SSH- and GPG-signed commits and fake nix, kubectl and gh.
  promoter =
    pkgs.runCommand "promoter"
      {
        nativeBuildInputs = with pkgs; [
          python3
          ruff
          git
          openssh
          gnupg
        ];
        PLAN_JSON = self.checks.x86_64-linux.rollout-plan;
      }
      ''
        export HOME=$TMPDIR
        cp -r ${../rollout/promoter} promoter
        chmod -R u+w promoter
        cd promoter
        ruff check --no-cache .
        ruff format --no-cache --check .
        PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v
        touch $out
      '';

  # The updater's pusher (updater/): every rule against real git
  # repositories, the App JWT and token request against a fake GitHub that
  # checks them, and requests from the real client over a Unix socket.
  updater-pusher =
    pkgs.runCommand "updater-pusher"
      {
        nativeBuildInputs = with pkgs; [
          python3
          ruff
          git
          openssl
        ];
      }
      ''
        export HOME=$TMPDIR
        cp -r ${../updater} updater
        chmod -R u+w updater
        cd updater
        ruff check --no-cache .
        ruff format --no-cache --check .
        PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v
        touch $out
      '';

  # The updater's settings it refuses, each by the start of its message, and
  # the units a valid one makes: no credential but the pusher's, the keys
  # out of the deciders' reach. Evaluated, with the scripts built (which
  # shellchecks them); the updater VM test runs them.
  updater-config =
    let
      configWith =
        repositories:
        (server.extendModules {
          modules = [
            self.nixosModules.updater
            {
              ethpandaops.updater = {
                enable = true;
                inherit repositories;
              };
            }
          ];
        }).config;
      task = {
        command = [
          "nix"
          "run"
          ".#update"
        ];
        schedule = "daily";
        refs = [ "refs/heads/master" ];
      };
      repo = name: {
        slug = "example/fleet-${name}";
        appId = 1;
        installationId = 2;
        keyFile = "/run/keys/${name}.pem";
        tasks.bump = task;
      };
      a = repo "a";
      refused =
        message: repositories:
        lib.any (x: !x.assertion && lib.hasPrefix message x.message) (configWith repositories).assertions;
      # A setting its option's type refuses.
      invalid =
        settings:
        !(builtins.tryEval (
          builtins.deepSeq
            (configWith {
              a = a // {
                tasks.bump = task // settings;
              };
            }).ethpandaops.updater.repositories
            null
        )).success;
      # Repository a with its task's settings changed.
      withTask = settings: {
        a = a // {
          tasks.bump = task // settings;
        };
      };
      refusedTask =
        message: settings:
        refused "ethpandaops.updater.repositories.a.tasks.bump.${message}" (withTask settings);
      good = configWith {
        inherit a;
        b = repo "b";
      };
      # Every class, a state branch among them.
      classed = configWith (withTask {
        refs = [
          "refs/heads/master"
          "refs/heads/update/*"
          "refs/heads/deploy/*"
          "refs/heads/rollout-state"
          "refs/heads/deployed/*"
        ];
        proposalPrefix = "refs/heads/update/";
        deployRefs = [ "refs/heads/deploy/*" ];
        # deployed/ is no deploy branch: overlap is by whole prefix.
        stateRefs = [
          "refs/heads/rollout-state"
          "refs/heads/deployed/*"
        ];
      });
      unit = good.systemd.services.updater-a-bump.serviceConfig;
      pusher = good.systemd.services."updater-pusher@".serviceConfig;
      socket = good.systemd.sockets.updater-pusher.socketConfig;
      # a's task with a credential; b's has none.
      credentialed = configWith {
        a = a // {
          tasks.bump = task // {
            credentials.WEBHOOK = "/run/secrets/webhook";
          };
        };
        b = repo "b";
      };
      withCredential = credentialed.systemd.services.updater-a-bump;
      without = credentialed.systemd.services.updater-b-bump;
      results = {
        "a key in the store is refused" =
          refused "ethpandaops.updater.repositories.a.keyFile is in the Nix store"
            {
              a = a // {
                keyFile = "${pkgs.hello}/key.pem";
              };
            };
        "a key as a Nix path is refused" =
          refused "ethpandaops.updater.repositories.a.keyFile is a Nix path"
            {
              a = a // {
                keyFile = ./server.nix;
              };
            };
        "a name that can't be a user is refused" = refused "ethpandaops.updater.repositories.\"Fleet_A\"" {
          Fleet_A = a;
        };
        "the pusher's name is refused" = refused "ethpandaops.updater.repositories.\"pusher\"" {
          pusher = a;
        };
        "a task name that can't be a unit is refused" =
          refused "ethpandaops.updater.repositories.a.tasks.\"Bump\""
            {
              a = a // {
                tasks.Bump = task;
              };
            };
        "names that make one unit are refused" =
          refused "ethpandaops.updater: two repository and task names make the same unit name"
            {
              a = a // {
                tasks.b-c = task;
              };
              a-b = repo "x" // {
                tasks.c = task;
              };
            };
        "a ref that isn't a branch is refused" = invalid { refs = [ "master" ]; };
        "a wildcard inside a ref is refused" = invalid { refs = [ "refs/heads/up*" ]; };
        "a proposal prefix without its slash is refused" = invalid {
          proposalPrefix = "refs/heads/update";
        };
        "a ref in no class is refused" = refusedTask "refs: refs/heads/other is in no class" {
          refs = [
            "refs/heads/master"
            "refs/heads/other"
          ];
        };
        "a ref only partly in a class is refused" =
          refusedTask "refs: refs/heads/env/* is only partly in one class (deploy)"
            {
              refs = [ "refs/heads/env/*" ];
              deployRefs = [ "refs/heads/env/live" ];
            };
        "a ref that's deploy and state is refused" =
          refusedTask "refs: refs/heads/env/* is in more than one class (deploy and state)"
            {
              refs = [ "refs/heads/env/*" ];
              deployRefs = [ "refs/heads/env/*" ];
              stateRefs = [ "refs/heads/env/state" ];
            };
        "a ref that's the default branch and state is refused" =
          refusedTask "refs: refs/heads/master is in more than one class (default and state)"
            { stateRefs = [ "refs/heads/master" ]; };
        "a ref that's a proposal and deploy is refused" =
          refusedTask "refs: refs/heads/env/* is in more than one class (deploy and proposal)"
            {
              refs = [ "refs/heads/env/*" ];
              proposalPrefix = "refs/heads/env/";
              deployRefs = [ "refs/heads/env/live" ];
            };
        "a state ref over the deploy branches is refused" =
          refusedTask "stateRefs: refs/heads/deploy/* could hold refs/heads/deploy/*,"
            {
              refs = [ "refs/heads/deploy/*" ];
              stateRefs = [ "refs/heads/deploy/*" ];
            };
        "a state ref that's the deploy branch is refused" =
          refusedTask "stateRefs: refs/heads/deploy could hold refs/heads/deploy,"
            {
              refs = [ "refs/heads/deploy" ];
              stateRefs = [ "refs/heads/deploy" ];
            };
        "a state ref that's a testing branch is refused" =
          refusedTask "stateRefs: refs/heads/testing-a could hold refs/heads/testing-*,"
            {
              refs = [ "refs/heads/testing-a" ];
              stateRefs = [ "refs/heads/testing-a" ];
            };
        "a proposal prefix over the deploy branches is refused" =
          refusedTask "proposalPrefix: refs/heads/deploy/ could hold refs/heads/deploy/*,"
            {
              refs = [ "refs/heads/deploy/*" ];
              proposalPrefix = "refs/heads/deploy/";
            };
        "a proposal prefix over testing branches is refused" =
          refusedTask "proposalPrefix: refs/heads/testing-update/ could hold refs/heads/testing-*,"
            {
              refs = [ "refs/heads/testing-update/*" ];
              proposalPrefix = "refs/heads/testing-update/";
            };
        "every class, a state branch among them, passes" = lib.all (x: x.assertion) classed.assertions;
        "a valid configuration passes" = lib.all (x: x.assertion) good.assertions;
        "a task runs as its repository's user" = unit.User == "updater-a";
        "a task has no credential" = !(unit ? LoadCredential);
        "a task can't reach any key" =
          unit.InaccessiblePaths == [
            "-/run/keys/a.pem"
            "-/run/keys/b.pem"
          ];
        "the pusher has every key" =
          pusher.LoadCredential == [
            "a-key:/run/keys/a.pem"
            "b-key:/run/keys/b.pem"
          ];
        "the pusher runs as its own user" = pusher.User == "updater-pusher";
        "only the updater group opens the socket" =
          socket.SocketGroup == "updater" && socket.SocketMode == "0660" && socket.Accept;
        "deciders are in the updater group" = good.users.users.updater-a.extraGroups == [ "updater" ];
        "the pusher isn't" = good.users.users.updater-pusher.extraGroups == [ ];
        "a missed run runs at boot" = good.systemd.timers.updater-a-bump.timerConfig.Persistent;
        "a task is dry-run by default" =
          good.systemd.services.updater-a-bump.environment.UPDATER_APPLY == "0";
        "a task without proposals has no proposal prefix" =
          good.systemd.services.updater-a-bump.environment.UPDATER_PROPOSAL_PREFIX == "";
        "a task's proposal prefix reaches it" =
          (configWith {
            a = a // {
              tasks.bump = task // {
                proposalPrefix = "refs/heads/update/";
              };
            };
          }).systemd.services.updater-a-bump.environment.UPDATER_PROPOSAL_PREFIX == "refs/heads/update/";
        "a task's gh reads its own repository" =
          good.systemd.services.updater-a-bump.environment.GH_REPO == "example/fleet-a";
        "a task can ask the pusher to push, propose and read" =
          lib.subtractLists (map (p: p.name or "") good.systemd.services.updater-a-bump.path) [
            "updater-push"
            "updater-propose"
            "updater-read-token"
          ] == [ ];
        "a task's limit stops it" = unit.TimeoutStartSec == "1h" && unit.MemoryMax == "4G";
        "a credential in the store is refused" = refusedTask "credentials.WEBHOOK is in the Nix store" {
          credentials.WEBHOOK = "${pkgs.hello}/webhook";
        };
        "a credential as a Nix path is refused" = refusedTask "credentials.WEBHOOK is a Nix path" {
          credentials.WEBHOOK = ./server.nix;
        };
        "a credential that can't name a variable is refused" = refusedTask "credentials.\"web-hook\"" {
          credentials."web-hook" = "/run/secrets/webhook";
        };
        "a valid credential passes" = lib.all (x: x.assertion) credentialed.assertions;
        "a credential reaches its task's unit as a file" =
          withCredential.serviceConfig.LoadCredential == [ "WEBHOOK:/run/secrets/webhook" ]
          && withCredential.environment.WEBHOOK_FILE == "%d/WEBHOOK";
        # NixOS writes Environment= unescaped, so systemd expands %d.
        "the file's variable names the credentials directory" =
          lib.hasInfix ''Environment="WEBHOOK_FILE=%d/WEBHOOK"''
            credentialed.systemd.units."updater-a-bump.service".text;
        "another repository's task gets no credential" =
          !(without.serviceConfig ? LoadCredential) && !(without.environment ? WEBHOOK_FILE);
        "no task reaches a credential's file" =
          lib.all
            (
              s:
              s.serviceConfig.InaccessiblePaths == [
                "-/run/keys/a.pem"
                "-/run/keys/b.pem"
                "-/run/secrets/webhook"
              ]
            )
            [
              withCredential
              without
            ];
        "the updater's users may use the daemon" =
          lib.subtractLists good.nix.settings.allowed-users [
            "@users"
            "@updater"
            "updater-pusher"
          ] == [ ];
      };
      failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) results);
    in
    pkgs.runCommand "updater-config"
      {
        nativeBuildInputs = [ pkgs.jq ];
        failed = lib.concatStringsSep "; " failed;
        # The pusher's configuration, the last argument of its ExecStart.
        policy = lib.last (
          lib.splitString " " classed.systemd.services."updater-pusher@".serviceConfig.ExecStart
        );
        # Builds the scripts behind them, which shellchecks them.
        scripts = [
          unit.ExecStart
          unit.ExecStopPost
          pusher.ExecStart
          pusher.ExecStopPost
          socket.ExecStartPost
        ]
        ++ lib.filter (
          p: lib.hasPrefix "updater-" (p.name or "")
        ) good.systemd.services.updater-a-bump.path;
      }
      ''
        if [ -n "$failed" ]; then
          echo "updater-config failed: $failed"
          exit 1
        fi
        # The pusher gets each pattern's class, not the settings to work it
        # out from again.
        jq -e '.repositories.a.tasks.bump | .refs == {
          "refs/heads/master": "default",
          "refs/heads/update/*": "proposal",
          "refs/heads/deploy/*": "deploy",
          "refs/heads/rollout-state": "state",
          "refs/heads/deployed/*": "state"
        } and (has("proposalPrefix") or has("deployRefs") or has("stateRefs") | not)' "$policy" || {
          echo "updater-config failed: the pusher's policy isn't each pattern with its class:"
          jq .repositories.a.tasks.bump "$policy"
          exit 1
        }
        echo "${toString (lib.length (lib.attrNames results) + 1)} checks"
        touch $out
      '';

  # cve-scan's evidence, on NVD's records of CVEs vulnix matched to the wrong
  # package (each gets the reason a person found when triaging it) and of the
  # same CVEs against versions they do affect (no reason, so no whitelist
  # entry: a wrong one would hide a real CVE).
  cve-evidence =
    pkgs.runCommand "cve-evidence"
      {
        nativeBuildInputs = [ self.packages.x86_64-linux.cve-evidence ];
        nvd = ./fixtures/nvd;
        patch = ./fixtures/2.42-master.patch;
      }
      ''
        # check <expected kinds> <cve> <pname> <version> <source url> [patch]
        check() {
          local want=$1 cve=$2 got
          shift 2
          got=$(cve-evidence "$nvd/$cve.json" "$@" | cut -d: -f1 | paste -sd' ' -)
          if [ "$got" != "$want" ]; then
            echo "$cve $1 $2: got '$got', want '$want'"
            cve-evidence "$nvd/$cve.json" "$@"
            exit 1
          fi
        }
        zlib=https://github.com/madler/zlib/releases/download/v1.3.2/zlib-1.3.2.tar.gz
        brotli=https://github.com/google/brotli/archive/refs/tags/v1.2.1.tar.gz
        perl=mirror://cpan/src/5.0/perl-5.42.3.tar.xz
        glibc=mirror://gnu/glibc/glibc-2.42.tar.xz

        # Ruby's zlib gem, not the C library.
        check "vendor" CVE-2026-27820 zlib 1.3.2 $zlib
        # Go's brotli; Google's was fixed in 1.2.1.
        check "vendor version version" CVE-2026-111497 brotli 1.2.1 $brotli
        check "" CVE-2026-111497 brotli 1.2.0 $brotli
        check "" CVE-2026-111497 brotli 1.2.0 ""
        # Fixed in 5.42.3-RC1, though NVD's range runs to 5.43.10.
        check "version" CVE-2026-8376 perl 5.42.3 $perl
        check "version" CVE-2026-13221 perl 5.42.3-env ""
        check "" CVE-2026-8376 perl 5.42.2 $perl
        check "" CVE-2026-8376 perl 5.40.4 $perl
        check "" CVE-2026-8376 perl 5.43.10 $perl
        # Fixed by a patch nixpkgs applies.
        check "patch" CVE-2026-5450 glibc 2.42-103 $glibc $patch
        check "" CVE-2026-5450 glibc 2.42-103 $glibc
        touch $out
      '';

  # The vulnix triage: its entries render to a whitelist vulnix itself loads
  # and merges with the host's, a host replaces or drops one, an entry stops
  # applying on its until date, a malformed one doesn't evaluate, and a host
  # whitelist entry for the same package warns.
  vulnix-triage =
    let
      configWith =
        modules:
        (server.extendModules {
          modules = [ { ethpandaops.monitoring.vulnix.enable = true; } ] ++ modules;
        }).config;
      vulnixOf = modules: (configWith modules).ethpandaops.monitoring.vulnix;
      entry = {
        cve = [ "CVE-2026-0001" ];
        justification = "vulnerable_code_not_in_execute_path";
        comment = "A made-up reason.";
        until = "2020-01-01";
      };
      # Test-owned entries that stay in force, so a check that one doesn't
      # cover something can't pass because it expired.
      live = entry // {
        until = "2099-12-31";
      };
      # The shipped entries a host replaces and drops, taken from the shipped
      # triage rather than named here: once a refresh of the triage dropped
      # or renamed a named one, those checks would pass with nothing to
      # replace or drop.
      shipped = lib.attrNames (vulnixOf [ ]).triage;
      replaced = builtins.elemAt shipped 0;
      dropped = builtins.elemAt shipped 1;
      changed = vulnixOf [
        {
          ethpandaops.monitoring.vulnix.triage = {
            ${dropped} = lib.mkForce null;
            ${replaced} = {
              cve = [ "CVE-2026-0006" ];
              justification = "inline_mitigations_already_exist";
              comment = "A host's own reason.";
              until = "2099-12-31";
              issueUrl = "https://example.org/issues/1";
            };
            "example-1.0" = entry;
            "examplelib-1.2.1" = live // {
              cve = [ "CVE-2026-0004" ];
            };
            # A name whose whole version is "1", as NixOS's dbus-1
            # configuration directory has.
            "exampleconf-1" = live // {
              cve = [ "CVE-2026-0005" ];
            };
          };
        }
      ];
      # A malformed entry fails its option type as soon as it's rendered.
      rejected =
        attrs:
        !(builtins.tryEval (
          builtins.deepSeq
            (vulnixOf [ { ethpandaops.monitoring.vulnix.triage."example-1.0" = entry // attrs; } ])
            .triageWhitelist
            null
        )).success;
      keyRejected =
        key:
        lib.any (a: !a.assertion && lib.hasInfix "vulnix.triage" a.message)
          (configWith [
            { ethpandaops.monitoring.vulnix.triage.${key} = entry; }
          ]).assertions;
      # Whether a host whitelist with this section warns that vulnix merges
      # it with the triage's examplelib-1.2.1 entry.
      mergeWarned =
        section:
        lib.any (lib.hasInfix "\"examplelib-1.2.1\"")
          (configWith [
            {
              ethpandaops.monitoring.vulnix.triage."examplelib-1.2.1" = live;
              ethpandaops.monitoring.vulnix.whitelist = ''
                ${section}
                cve = ["CVE-2026-0002"]
              '';
            }
          ]).warnings;
      python = pkgs.python3.withPackages (ps: [ (ps.toPythonModule pkgs.vulnix) ]);
    in
    assert lib.length shipped >= 2;
    assert rejected { until = "2027-13-01"; };
    assert rejected { until = "2027-02-31"; };
    assert rejected { until = "2027-02-29"; };
    assert !rejected { until = "2028-02-29"; };
    assert rejected { until = "0000-01-01"; };
    assert rejected { justification = "not_affected"; };
    assert rejected { cve = [ "2026-0001" ]; };
    assert rejected { cve = [ ]; };
    assert rejected { comment = " "; };
    assert rejected { issueUrl = "example.org/issues/1"; };
    assert keyRejected "example";
    assert keyRejected "example-1.0\\";
    assert keyRejected "example++-1.0";
    assert !keyRejected "glibc-2.42-103";
    assert mergeWarned "[\"examplelib-1.2.1\"]";
    assert !mergeWarned "[\"examplelib-1.2.2\"]";
    pkgs.runCommand "vulnix-triage"
      {
        nativeBuildInputs = [ python ];
        inherit replaced dropped;
        defaults = pkgs.writeText "defaults.toml" (vulnixOf [ ]).triageWhitelist;
        changed = pkgs.writeText "changed.toml" changed.triageWhitelist;
        host = pkgs.writeText "host.toml" ''
          ["examplelib-1.2.1"]
          cve = ["CVE-2026-0002"]
        '';
      }
      ''
        python3 - <<'EOF'
        import collections, datetime, logging, os, types
        from vulnix.whitelist import Whitelist

        warnings = []
        logging.getLogger("vulnix.whitelist").addHandler(
            type("H", (logging.Handler,), {"emit": lambda self, r: warnings.append(r.getMessage())})()
        )

        def load(*names):
            w = Whitelist()
            for name in names:
                with open(os.environ[name]) as f:
                    w.merge(Whitelist.load(f))
            return w

        Vuln = collections.namedtuple("Vuln", "cve_id")

        def covers(w, name, version, cve):
            """Whether vulnix's filter masks the CVE for the package."""
            return not w.find(types.SimpleNamespace(pname=name, version=version), {Vuln(cve)}).report

        justifications = {"component_not_present", "vulnerable_code_not_present", "vulnerable_code_not_in_execute_path",
                          "vulnerable_code_cannot_be_controlled_by_adversary", "inline_mitigations_already_exist"}
        # The shipped entries' shape only: whether one still covers today
        # is their until's business, not this check's.
        w = load("defaults")
        for name, rule in w.entries.items():
            assert rule.cve, name
            assert isinstance(rule.until, datetime.date), (name, rule.until)
            assert rule.comment[0].split(": ", 1)[0] in justifications, (name, rule.comment)

        replaced, dropped = os.environ["replaced"], os.environ["dropped"]
        assert {replaced, dropped} <= set(w.entries), (replaced, dropped, list(w.entries))

        c = load("changed")
        assert dropped not in c.entries, (dropped, list(c.entries))
        r = c[replaced]
        assert r.cve == {"CVE-2026-0006"}, r.cve
        assert r.comment == ["inline_mitigations_already_exist: A host's own reason."], r.comment
        assert r.issue_url == {"https://example.org/issues/1"}
        assert covers(c, r.pname, r.version, "CVE-2026-0006")
        assert covers(c, "examplelib", "1.2.1", "CVE-2026-0004")
        assert not covers(c, "examplelib", "1.2.2", "CVE-2026-0004"), "an entry covers another version"
        assert not covers(c, "examplelib", "1.2.1", "CVE-2026-0003"), "an entry covers another CVE"
        assert covers(c, "exampleconf", "1", "CVE-2026-0005")
        assert not covers(c, "exampleconf", "1.12.20", "CVE-2026-0005"), "a version-1 entry covers another version"
        assert not covers(c, "example", "1.0", "CVE-2026-0001"), "an entry past its until still applies"

        merged = load("changed", "host")
        assert merged["examplelib-1.2.1"].cve == {"CVE-2026-0004", "CVE-2026-0002"}, merged["examplelib-1.2.1"].cve
        assert merged["examplelib-1.2.1"].until == c["examplelib-1.2.1"].until

        assert not warnings, warnings
        EOF
        touch $out
      '';

  # The CI scripts build, which shellchecks them.
  ci = pkgs.symlinkJoin {
    name = "ci";
    paths = lib.attrValues self.packages.x86_64-linux;
  };

  # `fleet` for a Mac evaluates: a Linux-only tool in one of its commands
  # fails this. Linux runners can't build it, so this doesn't.
  fleet-darwin = pkgs.writeText "fleet-darwin" (
    builtins.unsafeDiscardStringContext self.packages.aarch64-darwin.fleet.drvPath
  );

  # The fleet commands' and plans' own tests (tests/fleet): the gate runner,
  # lib.sh, and the commands that decide what CI deploys or passes, each
  # against the inputs that must stop it; and the daily jobs, host-deploy
  # and fleet-deploy-auto (ci/), which issue the same git and gh commands in
  # GitHub Actions as before and write only through the pusher as updater
  # tasks.
  fleet-scripts =
    pkgs.runCommand "fleet-scripts"
      {
        nativeBuildInputs = with pkgs; [
          bash
          coreutils
          diffutils
          findutils
          gawk
          git
          gnugrep
          gnused
          gnupg # GPG-signed commits fleet deploy takes or refuses
          age
          hostname
          jq
          openssh
          procps
          # cve-scan reads TOML with it, and fleet doctor is written in it.
          python3
          ruff
          sops
          ssh-to-age
          util-linux
          yq-go
        ];
      }
      ''
        cd ${
          source (
            lib.fileset.unions [
              ../ci
              ../fleet
              ./fleet
            ]
          )
        }
        ruff check --no-cache --line-length 160 --select E4,E7,E9,F fleet/doctor.py
        ruff format --no-cache --check --line-length 160 fleet/doctor.py
        bash tests/fleet/run.sh
        touch $out
      '';

  # lib.mkFleet refuses each malformed layout in tests/fleet/fixtures with
  # the problem it has, and builds the one that's fine.
  fleet-rules =
    let
      fixture =
        name:
        self.lib.mkFleet {
          self = { };
          inherit nixpkgs;
          root = ./fleet/fixtures + "/${name}";
        };
      refused = {
        disabled-with-hosts = "staging is disabled in fleet.nix but has hosts";
        enabled-without-hosts = "staging is enabled in fleet.nix but has no hosts";
        orphan-environment = "clusters/qa isn't an environment in fleet.nix";
        missing-cluster-nix = "clusters/production/cluster.nix is missing";
        missing-host-json = "clusters/production/hosts/a/host.json is missing";
        bad-host-json = "clusters/production/hosts/a/host.json needs \"installed\"";
        installed-without-age = "an installed host has an age recipient";
        duplicate-names = "two hosts are both configuration a";
        unknown-layout = "fleet.nix is for layout 2";
        unfilled = "fleet.nix: logs.default.endpoint is still REPLACE";
        banlist-unknown-target = "fleet.nix: banlist.logTarget is main, which isn't one of its logs targets";
      };
      results =
        lib.mapAttrsToList (
          name: want:
          let
            f = fixture name;
          in
          {
            inherit name;
            ok =
              !(builtins.tryEval (builtins.attrNames f.nixosConfigurations)).success
              && lib.any (lib.hasInfix want) f.fleetProblems;
            saw = f.fleetProblems;
          }
        ) refused
        ++ [
          {
            name = "typo";
            ok = !(builtins.tryEval (fixture "typo").fleet.name).success;
            saw = [ "a misspelt key in fleet.nix should stop evaluation" ];
          }
          {
            name = "example";
            ok =
              (fixture "example").fleetProblems == [ ]
              &&
                builtins.attrNames (fixture "example").nixosConfigurations == [
                  "production-node-001"
                  "staging-node-001"
                ];
            saw = (fixture "example").fleetProblems;
          }
          # Before its first host a fleet has no secrets file a host reads,
          # so no check of them; a secrets.yaml under clusters/ is still
          # checked for plaintext, and a fleet with hosts has both checks.
          (
            let
              checksOf = name: (fixture name).checks.x86_64-linux;
            in
            {
              name = "no-hosts";
              ok =
                (fixture "no-hosts").fleetProblems == [ ]
                && (fixture "no-hosts").nixosConfigurations == { }
                && !(checksOf "no-hosts" ? secrets)
                && !(checksOf "no-hosts" ? secrets-plaintext)
                && !(checksOf "no-hosts-secrets" ? secrets)
                && checksOf "no-hosts-secrets" ? secrets-plaintext
                && checksOf "example" ? secrets
                && checksOf "example" ? secrets-plaintext;
              saw = lib.concatMap (name: [ "${name}: ${toString (lib.attrNames (checksOf name))}" ]) [
                "no-hosts"
                "no-hosts-secrets"
                "example"
              ];
            }
          )
        ];
      bad = lib.filter (r: !r.ok) results;
    in
    assert lib.assertMsg (bad == [ ]) (
      "lib.mkFleet let these fixtures through, or refused them for something else: "
      + lib.concatMapStringsSep "; " (r: "${r.name}: ${toString r.saw}") bad
    );
    pkgs.writeText "fleet-rules" "${toString (builtins.length results)} fixtures\n";

  # The example fleet as lib.mkFleet builds it: each host's system
  # evaluates (instantiated, not built), the build-free views and
  # .sops.yaml are what scripts expect, and the workflows it generates lint.
  fleet-example =
    let
      example = self.lib.mkFleet {
        self = { };
        inherit nixpkgs;
        root = ./fleet/fixtures/example;
      };
      # Each file records the hash of the reusable workflows it calls.
      files = example.fleetRender {
        rev = "0123456789abcdef0123456789abcdef01234567";
      };
      calledHash =
        path: lib.head (builtins.match ".*# nixos-modules-workflows: ([0-9a-f]+)\n.*" files.${path});
      # A fleet whose deploy branches move from outside GitHub Actions gets
      # only the check workflow, which can't push or read a secret.
      external = self.lib.mkFleet {
        self = { };
        inherit nixpkgs;
        root = ./fleet/fixtures/external;
      };
      externalFiles = external.fleetRender {
        rev = "0123456789abcdef0123456789abcdef01234567";
        hash = "0";
      };
      externalCheck = externalFiles.".github/workflows/check.yaml";
      # A module the fleet's flake passes reaches every host, after the
      # host's own directory.
      extended = self.lib.mkFleet {
        self = { };
        inherit nixpkgs;
        root = ./fleet/fixtures/example;
        modules = [ { environment.etc."from-the-flake".text = "every host"; } ];
      };
      # A fleet whose environments all deploy with the promoter has no deploy
      # workflow: its environment choice would have no options.
      promoterFiles =
        (self.lib.mkFleet {
          self = { };
          inherit nixpkgs;
          root = ./fleet/fixtures/promoter;
        }).fleetRender
          {
            rev = "0123456789abcdef0123456789abcdef01234567";
            hash = "0";
          };
      # With fleet.nix's promote job off, it runs only by dispatch.
      promoterOffFiles =
        (self.lib.mkFleet {
          self = { };
          inherit nixpkgs;
          root = ./fleet/fixtures/promoter-off;
        }).fleetRender
          {
            rev = "0123456789abcdef0123456789abcdef01234567";
            hash = "0";
          };
      views =
        assert lib.assertMsg (
          example.inventory.staging-node-001.deployBranch == "deploy/staging-node-001"
          &&
            example.inventory.staging-node-001.secrets == {
              cluster = [ "admin-webhook" ];
              host = [
                "comin-deploy-key"
                "otlp-password"
                "otlp-password-archive"
                "remote-write-password-default"
                "tailscale-authkey"
              ];
            }
          # Each log and metric target: the host's user there, and the unit
          # its password restarts.
          &&
            example.inventory.staging-node-001.logUsers == {
              default = "host-staging-node-001";
              archive = "archive-staging-node-001";
            }
          && example.inventory.staging-node-001.logsUser == null
          &&
            example.inventory.staging-node-001.metricUsers == {
              default = "host-staging-node-001";
            }
          &&
            lib.mapAttrs (_: s: s.restartUnits) (
              lib.getAttrs [
                "otlp-password"
                "otlp-password-archive"
                "remote-write-password-default"
              ] example.nixosConfigurations.staging-node-001.config.sops.secrets
            ) == {
              otlp-password = [ "fluent-bit.service" ];
              otlp-password-archive = [ "fluent-bit-archive.service" ];
              # Only a log target named default has the key from before targets.
              remote-write-password-default = [ "vmagent-default.service" ];
            }
          # banlist.logTarget: the ban list is fetched with that target's
          # endpoint and credentials, one of two.
          && (
            let
              host = example.nixosConfigurations.staging-node-001.config;
            in
            host.ethpandaops.banlist.url == "https://logs.example.org/banlist/v1"
            && host.ethpandaops.banlist.user == "host-staging-node-001"
            && host.ethpandaops.banlist.passwordFile == host.sops.secrets.otlp-password.path
          )
          # fleet.nix's logs as one { endpoint; userPrefix; }, from before it
          # could list several: the target default, with otlp-password and
          # the unit it had.
          && external.inventory.staging-node-001.logsUser == "host-staging-node-001"
          &&
            external.nixosConfigurations.staging-node-001.config.sops.secrets.otlp-password.restartUnits == [
              "fluent-bit.service"
            ]
          # Each host reports how its deploy branch follows master: its
          # environment's deploy.
          && example.nixosConfigurations.staging-node-001.config.ethpandaops.deploy.sourceMode == "auto"
          && example.nixosConfigurations.production-node-001.config.ethpandaops.deploy.sourceMode == "manual"
          && example.ci.autoTargets == [ ]
          && calledHash ".github/workflows/check.yaml" != calledHash ".github/workflows/cve-scan.yaml"
          && files ? ".github/workflows/deploy.yaml"
          && !(promoterFiles ? ".github/workflows/deploy.yaml")
          && promoterFiles ? ".github/workflows/promote.yaml"
          && lib.hasInfix "schedule:" promoterFiles.".github/workflows/promote.yaml"
          && !(lib.hasInfix "schedule:" promoterOffFiles.".github/workflows/promote.yaml")
          && lib.hasInfix "workflow_dispatch:" promoterOffFiles.".github/workflows/promote.yaml"
          && example.fleet.webhooks.admin.production == "example-production admin"
          # fleet.nix lists no leakCheck; the owner's nixos-* repositories are derived.
          && example.fleet.leakCheck.patterns == [ "example/nixos-[a-z0-9-]+" ]
          && example.fleet.leakCheck.allow == [ "example/nixos-modules" ]
          && lib.hasInfix "clusters/production/secrets\\.yaml$" example.sopsConfig
          && example.ci.writer == "workflows"
          # fleet install's gate reads it from this view, and refuses a host
          # when it can't.
          && example.fleet.migratesInPlace == false
          && !(example.checks.x86_64-linux ? workflows-read-only)
          && lib.all (h: h.config.environment.etc."from-the-flake".text == "every host") (
            lib.attrValues extended.nixosConfigurations
          )
          && !(example.nixosConfigurations.staging-node-001.config.environment.etc ? "from-the-flake")
        ) "lib.mkFleet's views of the example fleet aren't what its scripts expect";
        builtins.toJSON {
          inherit (example) inventory ci;
        };
      externalViews =
        assert lib.assertMsg (
          external.fleetProblems == [ ]
          && external.ci.writer == "external"
          &&
            lib.attrNames externalFiles == [
              ".github/actionlint.yaml"
              ".github/workflows/check.yaml"
            ]
          && !lib.hasInfix "write" externalCheck
          && !lib.hasInfix "secrets" externalCheck
          && !lib.hasInfix "host-deploy" externalCheck
          && external.checks.x86_64-linux ? workflows-read-only
        ) "a fleet with ci.writer = \"external\" generates more than a check that only reads";
        builtins.toJSON (lib.attrNames externalFiles);
    in
    pkgs.runCommand "fleet-example"
      {
        nativeBuildInputs = [
          pkgs.actionlint
          pkgs.jq
          pkgs.shellcheck
          pkgs.yq-go
        ];
        # Each system instantiated at evaluation, counted: the drvPaths
        # themselves would make the check change with every nixos-modules
        # commit (modules.json), and their context would build each system.
        systems = lib.length (
          lib.filter (d: d != "") (
            lib.mapAttrsToList (_: h: h.config.system.build.toplevel.drvPath) example.nixosConfigurations
          )
        );
        inherit views externalViews;
        files = builtins.toJSON files;
        promoterFiles = builtins.toJSON promoterFiles;
        externalFiles = builtins.toJSON externalFiles;
        promoterOffFiles = builtins.toJSON promoterOffFiles;
        passAsFile = [
          "files"
          "promoterFiles"
          "externalFiles"
          "promoterOffFiles"
        ];
      }
      ''
        # write <json file> <dir>: each generated file, parsed, then actionlint.
        write() {
          mkdir -p "$2" && (
            cd "$2"
            n=$(jq -e 'length' "$1")
            [ "$n" -gt 0 ] || { echo "no generated files"; exit 1; }
            jq -r 'keys[]' "$1" >../paths
            while IFS= read -r path; do
              mkdir -p "$(dirname "$path")"
              jq -er --arg p "$path" '.[$p]' "$1" >"$path"
              yq 'true' "$path" >/dev/null || { echo "$path doesn't parse"; exit 1; }
            done <../paths
            [ "$(find . -type f | wc -l)" -eq "$n" ] || { echo "wrote $(find . -type f | wc -l) of $n files"; exit 1; }
            actionlint -config-file .github/actionlint.yaml .github/workflows/*.yaml
          )
        }
        write "$filesPath" repo
        write "$promoterFilesPath" promoter
        write "$promoterOffFilesPath" promoter-off
        write "$externalFilesPath" external
        expect() {
          got=$(yq -o json -I0 "$3" "$4") || { echo "$4: $3 doesn't read"; exit 1; }
          [ "$got" = "$2" ] || { echo "$1: $3 in $4 is $got, want $2"; exit 1; }
        }
        expect "check runs on large unless ci.runners.check is set" '"[\"self-hosted\", \"large\"]"' \
          '.jobs.check.with["runs-on"]' repo/.github/workflows/check.yaml
        expect "check runs on ci.runners.check" '"[\"shared\", \"large\"]"' \
          '.jobs.check.with["runs-on"]' promoter/.github/workflows/check.yaml
        expect "the promoter stays on large" '"[\"self-hosted\", \"large\"]"' \
          '.jobs.promote.with["runs-on"]' promoter/.github/workflows/promote.yaml
        expect "the daily jobs stay on large" '"[\"self-hosted\", \"large\"]"' \
          '.jobs["bump-modules"].with["runs-on"]' promoter/.github/workflows/bump-modules.yaml
        expect "an auto environment keeps check's plan and deploy" '["check","deploy","plan"]' \
          '.jobs | keys | sort' repo/.github/workflows/check.yaml
        expect "with no auto environment, check only checks" '["check"]' \
          '.jobs | keys | sort' promoter/.github/workflows/check.yaml
        expect "actionlint knows ci.runners.check's labels" '["ubuntu-latest","self-hosted","large","shared"]' \
          '.["self-hosted-runner"].labels' promoter/.github/actionlint.yaml
        # checks.workflows-read-only passes what an external fleet
        # generates, and fails what a fleet whose workflows push generates.
        ${lib.getExe self.packages.x86_64-linux.workflows-read-only} external
        if ${lib.getExe self.packages.x86_64-linux.workflows-read-only} repo >read-only.out; then
          echo "workflows-read-only passed workflows that push"; exit 1
        fi
        grep -q 'contents is write' read-only.out || { cat read-only.out; exit 1; }
        echo "workflows-read-only refuses the workflows that push: $(grep -c '^FAIL' read-only.out) problems"
        n=$(jq length "$filesPath")
        echo "$n generated files, $systems systems instantiated"
        touch $out
      '';

  formatting =
    pkgs.runCommand "formatting"
      {
        nativeBuildInputs = [
          pkgs.nixfmt
          pkgs.deadnix
          pkgs.statix
        ];
      }
      ''
        cd ${source (lib.fileset.fileFilter (f: f.hasExt "nix") ../.)}
        find . -name '*.nix' -print0 | xargs -0 nixfmt --check
        deadnix --fail .
        statix check --config ${../statix.toml} .
        touch $out
      '';

  workflows =
    pkgs.runCommand "workflows"
      {
        nativeBuildInputs = [
          pkgs.actionlint
          # actionlint runs it over every run: script.
          pkgs.shellcheck
        ];
      }
      ''
        cd ${source ../.github/workflows}
        actionlint .github/workflows/*.yaml
        touch $out
      '';
}
