# Hardened Firecracker microVMs on this host (ethpandaops.microvms.<name>),
# each a NixOS guest from microvm.nix with this flake's base hardening and
# the host's own accounts. The guest is treated as hostile:
#
# - Firecracker runs as an unprivileged user with Firecracker's own seccomp
#   filters, inside a systemd sandbox as tight as its jailer's (no
#   capabilities, read-only view of the system, only /dev/kvm and
#   /dev/net/tun, no IP sockets, its own memory and task limits).
# - The guest has no share of the host's filesystem: its store is a
#   read-only erofs image built with the host's system, its root is tmpfs,
#   and only the volumes listed persist.
# - Its only network is a routed /30 on a tap device, NATed out through the
#   host. The `microvms` nftables table, loaded before any VM starts and
#   required by each (no rules, no VM), drops everything the host would
#   otherwise forward, everything a guest sends to the host itself, and
#   every guest packet to private, shared, link-local and other special
#   ranges; a guest reaches only its DNS resolvers and egress.allow, and the
#   outside reaches only its published ports. New egress connections and
#   every refused packet are logged (rate-limited) in the host's journal.
# - It can't reach the host's sshd: an admin reaches the guest over vsock
#   from the host (`ssh vsock-mux/<state dir>/<name>/notify.vsock`), with the
#   same accounts and keys as the host.
# - The guest's journal, container output included, streams over vsock to
#   a sandboxed relay on the host, which writes each entry to the host's
#   journal as identifier microvm-<name>, so it ships with the host's logs
#   and survives the guest. A guest that stops sending is visible: the
#   relay's unit is a health check.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.ethpandaops.microvms;
  stateDir = config.microvm.stateDir;
  hostConfig = config;

  tapOf = vm: "mvm${toString vm.index}";
  # The vsock port the guest streams its journal to.
  logPort = 5000;

  port = types.submodule {
    options = {
      proto = mkOption {
        type = types.enum [
          "tcp"
          "udp"
        ];
        default = "tcp";
      };
      port = mkOption { type = types.port; };
    };
  };

  vmOptions =
    { name, config, ... }:
    {
      options = {
        index = mkOption {
          type = types.ints.between 1 250;
          description = "Unique per host: the tap device mvm<index>, the guest's subnet and MAC.";
        };
        vcpu = mkOption {
          type = types.ints.positive;
          default = 2;
        };
        mem = mkOption {
          type = types.ints.positive;
          default = 2048;
          description = "Guest memory in MiB; the hypervisor's unit is capped at this plus 512 MiB.";
        };
        hostAddress = mkOption {
          type = types.str;
          default = "10.233.${toString config.index}.1";
          description = "The host's end of the guest's /30.";
        };
        guestAddress = mkOption {
          type = types.str;
          default = "10.233.${toString config.index}.2";
          description = "The guest's address, the only source its packets may have.";
        };
        volumes = mkOption {
          type = types.listOf types.attrs;
          default = [ ];
          description = "microvm.volumes: the only state that outlives the guest. Images live in the VM's state directory.";
        };
        publish = mkOption {
          type = types.listOf port;
          default = [ ];
          description = "Ports on the host's addresses (not the tailnet's) forwarded to the same port on the guest, and opened in the guest's firewall.";
        };
        egress = {
          dns = mkOption {
            type = types.listOf types.str;
            default = lib.filter (a: lib.hasInfix "." a) hostConfig.networking.nameservers;
            defaultText = lib.literalExpression "the host's IPv4 nameservers";
            description = "The resolvers the guest uses, and the only DNS it can reach.";
          };
          allow = mkOption {
            type = types.listOf (
              types.submodule {
                options = {
                  destination = mkOption {
                    type = types.str;
                    example = "0.0.0.0/0";
                    description = "An IPv4 address or prefix. Private, shared, link-local and other special ranges stay refused whatever this says.";
                  };
                  proto = mkOption {
                    type = types.enum [
                      "tcp"
                      "udp"
                    ];
                    default = "tcp";
                  };
                  ports = mkOption {
                    type = types.nonEmptyListOf types.port;
                    example = [ 443 ];
                  };
                };
              }
            );
            default = [ ];
            description = "What the guest may open connections to besides its DNS resolvers. Empty: nothing.";
          };
        };
        config = mkOption {
          type = types.deferredModule;
          description = "The guest's own NixOS configuration (its workload).";
        };
      };
    };

  special4 = [
    "0.0.0.0/8"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.0.0.0/24"
    "192.0.2.0/24"
    "192.168.0.0/16"
    "198.18.0.0/15"
    "198.51.100.0/24"
    "203.0.113.0/24"
    "224.0.0.0/4"
    "240.0.0.0/4"
  ];

  logLimit = "limit rate 10/second burst 50 packets";
  vmRules =
    name: vm:
    let
      tap = tapOf vm;
      pre = "microvm ${name}";
      # A limit is a match: the log line is rate-limited, never the verdict,
      # which is its own rule.
      logDrop = match: what: [
        ''${match} ${logLimit} log prefix "${pre} ${what}: "''
        ''${match} counter drop''
      ];
      allowRule =
        a:
        let
          match = ''iifname "${tap}" ip daddr ${a.destination} ${a.proto} dport { ${
            lib.concatMapStringsSep ", " toString a.ports
          } } ct state new'';
        in
        [
          ''${match} ${logLimit} log prefix "${pre} egress: "''
          ''${match} counter accept''
        ];
    in
    {
      dnat = map (
        p:
        ''fib daddr type local iifname != { "${tap}", "lo", "tailscale0" } ${p.proto} dport ${toString p.port} dnat ip to ${vm.guestAddress}''
      ) vm.publish;
      forward =
        # Only its own address leaves the tap.
        logDrop ''iifname "${tap}" ip saddr != ${vm.guestAddress}'' "spoofed"
        ++ [
          ''iifname "${tap}" ct state established,related accept''
          ''oifname "${tap}" ct state established,related accept''
          ''oifname "${tap}" ip daddr ${vm.guestAddress} ct status dnat ct state new accept''
        ]
        ++ logDrop ''iifname "${tap}" ip daddr @special4'' "denied"
      ++ lib.optionals (vm.egress.dns != [ ]) [
        ''iifname "${tap}" ip daddr { ${lib.concatStringsSep ", " vm.egress.dns} } meta l4proto { tcp, udp } th dport 53 accept''
      ]
      ++ lib.concatMap allowRule vm.egress.allow
      ++ logDrop ''iifname "${tap}"'' "denied";
      postrouting = [
        ''ip saddr ${vm.guestAddress} oifname != "${tap}" masquerade''
      ];
      # Replies to what the host opened (its health checks) come back; the
      # guest opens nothing on the host.
      input = [
        ''iifname "${tap}" ct state established,related accept''
      ]
      ++ logDrop ''iifname "${tap}"'' "to host";
    };

  rules = lib.mapAttrs vmRules cfg;
  all = key: lib.concatLists (lib.mapAttrsToList (_: r: r.${key}) rules);

  # Replaced whole in one transaction: declaring the table first makes the
  # delete succeed on the first load.
  ruleset = pkgs.writeText "microvms.nft" ''
    table inet microvms
    delete table inet microvms
    table inet microvms {
      set special4 {
        type ipv4_addr
        flags interval
        elements = { ${lib.concatStringsSep ", " special4} }
      }
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ${lib.concatStringsSep "\n    " (all "dnat")}
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ${lib.concatStringsSep "\n    " (all "postrouting")}
      }
      # Before the NixOS firewall: a guest reaches nothing on the host, sshd
      # included.
      chain input {
        type filter hook input priority filter - 10; policy accept;
        ${lib.concatStringsSep "\n    " (all "input")}
      }
      # The host forwards nothing but its guests' allowed traffic.
      chain forward {
        type filter hook forward priority filter - 10; policy drop;
        ct state invalid drop
        ${lib.concatStringsSep "\n    " (all "forward")}
      }
    }
  '';

  relay = pkgs.writers.writePython3 "microvm-log-relay" {
    libraries = [ pkgs.python3Packages.systemd-python ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./microvm-log-relay.py);

  sandbox = {
    NoNewPrivileges = true;
    CapabilityBoundingSet = [ "" ];
    AmbientCapabilities = [ "" ];
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
    IPAddressDeny = "any";
    RestrictAddressFamilies = [ "AF_UNIX" ];
    KeyringMode = "private";
    UMask = "0077";
  };
in
{
  options.ethpandaops = {
    microvms = mkOption {
      type = types.attrsOf (types.submodule vmOptions);
      default = { };
      description = "Hardened Firecracker microVMs on this host.";
    };
    microvmGuestModules = mkOption {
      type = types.listOf types.deferredModule;
      internal = true;
      description = "The modules every guest starts from (set by nixosModules.microvm-host).";
    };
  };

  config = lib.mkIf (cfg != { }) {
    assertions = [
      {
        assertion =
          let
            idx = lib.mapAttrsToList (_: vm: vm.index) cfg;
          in
          lib.length idx == lib.length (lib.unique idx);
        message = "ethpandaops.microvms: every VM needs its own index.";
      }
    ];

    microvm.host.enable = true;
    microvm.vms = lib.mapAttrs (name: vm: {
      config = {
        imports = config.ethpandaops.microvmGuestModules ++ [ vm.config ];
        networking.hostName = name;
        # srvos and microvm.nix each derive one.
        networking.hostId = lib.mkForce (builtins.substring 0 8 (builtins.hashString "sha256" name));
        # The host's people, with the host's keys; sshd listens on vsock only.
        ethpandaops.users = hostConfig.ethpandaops.users;
        system.stateVersion = lib.mkDefault hostConfig.system.stateVersion;
        nixpkgs.hostPlatform = hostConfig.nixpkgs.hostPlatform;

        microvm = {
          hypervisor = "firecracker";
          socket = "control.socket";
          inherit (vm) vcpu mem volumes;
          interfaces = [
            {
              type = "tap";
              id = tapOf vm;
              mac = "02:00:00:00:00:${lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString vm.index))}";
            }
          ];
          vsock.cid = 3;
          vsock.ssh.enable = true;
        };

        networking.useNetworkd = true;
        networking.useDHCP = false;
        networking.nameservers = vm.egress.dns;
        systemd.network.networks."10-uplink" = {
          matchConfig.Type = "ether";
          address = [ "${vm.guestAddress}/30" ];
          routes = [ { Gateway = vm.hostAddress; } ];
          networkConfig.IPv6AcceptRA = false;
          linkConfig.RequiredForOnline = "routable";
        };
        networking.enableIPv6 = false;
        networking.firewall.allowedTCPPorts = map (p: p.port) (lib.filter (p: p.proto == "tcp") vm.publish);
        networking.firewall.allowedUDPPorts = map (p: p.port) (lib.filter (p: p.proto == "udp") vm.publish);
        # sshd only on vsock (systemd's ssh generator), never on the network.
        services.openssh.openFirewall = false;
        services.openssh.listenAddresses = [
          {
            addr = "127.0.0.1";
            port = 22;
          }
        ];

        # Nothing builds or fetches in the guest: its store is read-only.
        nix.enable = false;
        nix.gc.automatic = lib.mkForce false;
        nix.optimise.automatic = lib.mkForce false;
        documentation.enable = false;
        # The journal lives in memory and streams to the host.
        services.journald.settings.Journal = {
          Storage = lib.mkForce "volatile";
          RuntimeMaxUse = "256M";
        };

        systemd.services.microvm-log-relay = {
          description = "Stream this guest's journal to the host over vsock";
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-journald.service" ];
          path = [
            pkgs.systemd
            pkgs.socat
          ];
          script = ''
            journalctl --output=json --follow --boot --no-tail --cursor-file=/run/microvm-log-relay.cursor |
              socat -u STDIN VSOCK-CONNECT:2:${toString logPort}
          '';
          serviceConfig = {
            Restart = "always";
            RestartSec = 2;
          };
        };
      };
    }) cfg;

    # IPv4 forwarding, for the guests only: the microvms table's forward
    # chain drops everything else.
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

    # Loaded at boot, so a later module lock doesn't stop a VM or its rules.
    ethpandaops.kernelModules.allowlist = [
      "tun"
      "nf_tables"
      "nft_chain_nat"
      "nft_ct"
      "nft_fib"
      "nft_fib_inet"
      "nft_fib_ipv4"
      "nft_limit"
      "nft_log"
      "nft_masq"
      "nft_nat"
      "nf_log_syslog"
      "nf_nat"
      "nf_conntrack"
    ];

    systemd.network.networks = lib.mapAttrs' (
      name: vm:
      lib.nameValuePair "30-microvm-${name}" {
        matchConfig.Name = tapOf vm;
        address = [ "${vm.hostAddress}/30" ];
        networkConfig = {
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
        linkConfig.RequiredForOnline = "no";
      }
    ) cfg;

    systemd.services = {
      microvm-netfilter = {
        description = "The microVMs' nftables table";
        wantedBy = [ "multi-user.target" ];
        before = [ "microvms.target" ];
        after = [ "network-pre.target" ];
        restartTriggers = [ ruleset ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.nftables}/bin/nft -f ${ruleset}";
          ExecStop = "${pkgs.nftables}/bin/nft delete table inet microvms";
        };
      };
    }
    // lib.mapAttrs' (
      name: vm:
      lib.nameValuePair "microvm@${name}" {
        overrideStrategy = "asDropin";
        # No rules, no VM: stopping or failing the table stops the VM.
        requires = [ "microvm-netfilter.service" ];
        after = [ "microvm-netfilter.service" ];
        serviceConfig = sandbox // {
          ReadWritePaths = [ "${stateDir}/${name}" ];
          PrivateDevices = false;
          DevicePolicy = "closed";
          DeviceAllow = [
            "/dev/kvm rw"
            "/dev/net/tun rw"
          ];
          MemoryMax = "${toString (vm.mem + 512)}M";
          TasksMax = 64 + 4 * vm.vcpu;
          # The serial console is the guest's to write: bound what it puts in
          # the host's journal.
          LogRateLimitIntervalSec = "30s";
          LogRateLimitBurst = 1000;
        };
      }
    ) cfg
    // lib.mapAttrs' (
      name: vm:
      lib.nameValuePair "microvm-logs-${name}" {
        description = "Relay ${name}'s journal into this host's";
        wantedBy = [ "microvm@${name}.service" ];
        bindsTo = [ "microvm@${name}.service" ];
        after = [ "microvm@${name}.service" ];
        environment = {
          MICROVM_NAME = name;
          # Firecracker connects a guest's vsock port P to <uds_path>_P.
          MICROVM_SOCKET = "${stateDir}/${name}/notify.vsock_${toString logPort}";
        };
        serviceConfig = sandbox // {
          # microvm.nix's runner deletes notify.vsock_* before it starts
          # Firecracker, which then creates its API socket: listen after that.
          ExecStartPre = pkgs.writeShellScript "microvm-logs-wait" ''
            for _ in $(seq 120); do
              [ -S ${lib.escapeShellArg "${stateDir}/${name}/control.socket"} ] && exit 0
              sleep 0.5
            done
            echo "${name}: Firecracker's API socket never appeared" >&2
            exit 1
          '';
          ExecStart = relay;
          User = "microvm";
          Group = "kvm";
          ReadWritePaths = [ "${stateDir}/${name}" ];
          PrivateDevices = true;
          MemoryMax = "256M";
          Restart = "always";
          RestartSec = 2;
          # A flooding guest loses its own lines, not the host's.
          LogRateLimitIntervalSec = "30s";
          LogRateLimitBurst = 5000;
        };
      }
    ) cfg;

    ethpandaops.checks = lib.mkMerge (
      lib.mapAttrsToList (name: _: {
        "microvm-${name}".unit = "microvm@${name}.service";
        "microvm-${name}-logs".unit = "microvm-logs-${name}.service";
      }) cfg
    );
  };
}
