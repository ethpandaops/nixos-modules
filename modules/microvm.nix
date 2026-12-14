# NixOS guests in Firecracker microVMs (ethpandaops.microvm.guests), each
# confined by Firecracker's jailer, on a routed tap with a default-deny
# network policy of its own. What a guest runs stays inside the VM; the host
# runs only the VMM.
#
# Confinement, outermost first:
# - The unit: Firecracker's jailer starts as root in a systemd unit with its
#   own mount namespace (an empty tmpfs as the jail, the guest's kernel,
#   initrd, store image and config bound in read-only), a closed device
#   policy (/dev/kvm, /dev/net/tun, /dev/urandom), a capability bounding set
#   of what the jailer needs, and the guest's memory, CPU and task limits.
# - The jailer: chroot into the jail, a new mount namespace, then the
#   guest's own unprivileged user (microvm-<name>) for Firecracker, which
#   execs in place so the unit tracks it. Firecracker runs with its default
#   seccomp filters, which only the static musl build has: nixpkgs' glibc
#   build falls back to an allow-all filter, so `package` is pkgsStatic's,
#   and a glibc one is refused.
# - The VM: KVM, with nested virtualisation off on the host (kvm_amd
#   defaults to on), so a guest can't run guests of its own against the
#   host's KVM. It goes off when KVM loads, at boot: until then no guest
#   starts.
#
# Network, per guest: a tap (mvm-<name>) owned by the guest's user, the host
# at hostAddress and the guest at address in 10.231.<index>.0/30. In
# table inet microvm:
# - Nothing from a tap reaches the host itself except replies to what the
#   host started.
# - A guest sends only TCP and UDP to destinations in its egress list, each
#   packet checked and not only a connection's first, out of the
#   uplink, SNATed to the host's address and to source ports the host's own
#   connections don't use; never to private, CGNAT,
#   link-local, loopback or multicast ranges (blockedDestinations), and so
#   never into the tailnet or the provider's private network. New
#   connections are rate-limited and capped (limits), and so is the number
#   of distinct destinations it reaches, which fails closed when full.
# - Only the ports in its publish list reach it, DNATed from the host's
#   address on the uplink, so the guest sees each client's own address.
# - No IPv6 at all, and the uplink forwards nothing else.
# Per tap, table netdev microvm-<name> drops any frame that isn't IPv4 or
# ARP from the guest's own MAC and address, ahead of everything else.
# IPv4 forwarding is turned on for the uplink and the taps alone, never
# with ip_forward, which would turn it on for every interface.
#
# Policy changes are reviewed changes to egress and publish: nothing here
# takes rules from anywhere else. The rules load in one nft transaction; a
# load that fails, including for a module the kernel module lock refuses,
# leaves the guests stopped. The modules they need are on
# ethpandaops.kernelModules.allowlist. Settings that would take the policy
# away or around it are refused: a flushed nftables ruleset, forwarding on
# every interface (ip_forward, NAT, a container runtime), a published port
# the host listens on itself.
#
# Each guest is a NixOS system: a tmpfs root, its store closure as a
# read-only erofs image, and an optional data disk (dataDisk) that persists
# across restarts. A guest that reboots or panics exits Firecracker, and the
# unit starts it again; a guest that powers off halts until the unit is
# restarted, as Firecracker on x86 has no power-off exit. Stopping the unit
# shuts the guest down cleanly (Ctrl+Alt+Del) within stopTimeout. A change
# to a guest restarts it at the next deploy.
{
  config,
  lib,
  pkgs,
  options,
  utils,
  ...
}:
let
  cfg = config.ethpandaops.microvm;
  guests = lib.attrValues cfg.guests;
  jailBase = "/var/lib/microvm-jail";
  # Never a guest's destination, whatever blockedDestinations says: this
  # network, loopback, CGNAT (the tailnet), link-local and multicast.
  alwaysBlocked = [
    "0.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "224.0.0.0/3"
  ];
  # The ports guests' connections leave from, after the host's ephemeral
  # range (ip_local_port_range, 32768-60999 by default): a guest can't take
  # a source port the host's own connections use.
  snatPorts = "61000-65535";

  sysctlOff =
    v:
    lib.elem v [
      null
      false
      0
      "0"
    ];
  hostPorts =
    protocol:
    if protocol == "tcp" then
      config.networking.firewall.allowedTCPPorts ++ config.services.openssh.ports
    else
      config.networking.firewall.allowedUDPPorts;
  arg = lib.escapeShellArg;

  # Pairs of a guest's egress entries that overlap: the same protocol, and
  # addresses and ports that meet. Of overlapping elements of an interval
  # set, nft and the kernel refuse some, depending on their order, which
  # fails the whole ruleset, and drop others without a word. So none is
  # accepted.
  overlappingEgress =
    guest:
    let
      # first and last, as integers: an address or CIDR, and a port or range.
      addresses =
        a:
        let
          parts = lib.splitString "/" a;
          value = lib.foldl' (n: octet: n * 256 + lib.toIntBase10 octet) 0 (
            lib.splitString "." (lib.head parts)
          );
          bits = 32 - (if lib.length parts == 2 then lib.toIntBase10 (lib.last parts) else 32);
          size = lib.foldl' (n: _: n * 2) 1 (lib.range 1 bits);
          first = value - lib.mod value size;
        in
        {
          inherit first;
          last = first + size - 1;
        };
      ports =
        p:
        if lib.isInt p then
          {
            first = p;
            last = p;
          }
        else
          let
            ends = map lib.toIntBase10 (lib.splitString "-" p);
          in
          {
            first = lib.head ends;
            last = lib.last ends;
          };
      meet = a: b: a.first <= b.last && b.first <= a.last;
      overlap =
        a: b:
        a.protocol == b.protocol
        && meet (addresses a.address) (addresses b.address)
        && meet (ports a.port) (ports b.port);
    in
    lib.concatLists (
      lib.imap0 (
        i: a: map (b: { inherit a b; }) (lib.filter (overlap a) (lib.drop (i + 1) guest.egress))
      ) guest.egress
    );
  egressEntry = e: "${e.address} ${e.protocol} ${toString e.port}";

  # Firecracker's rate limiter: one bucket refilled every second, or none.
  bucket = perSecond: {
    size = perSecond;
    refill_time = 1000;
  };
  rateLimiter =
    {
      bytesPerSecond ? null,
      opsPerSecond ? null,
    }:
    lib.filterAttrs (_: v: v != null) {
      bandwidth = if bytesPerSecond == null then null else bucket bytesPerSecond;
      ops = if opsPerSecond == null then null else bucket opsPerSecond;
    };

  # What a guest needs to boot as a microVM: no boot loader, its store from
  # the first disk, its uplink matched by MAC.
  guestProfile =
    guest:
    { lib, modulesPath, ... }:
    {
      boot.loader.grub.enable = false;
      boot.initrd.availableKernelModules = [
        "virtio_pci"
        "virtio_blk"
        "virtio_net"
        "virtio_rng"
        "erofs"
      ];
      boot.initrd.kernelModules = [
        "virtio_pci"
        "virtio_blk"
      ];
      boot.kernelParams = [
        "reboot=k"
        "panic=1"
      ]
      ++ (if guest.console then [ "console=ttyS0" ] else [ "8250.nr_uarts=0" ]);

      fileSystems = {
        "/" = {
          device = "none";
          fsType = "tmpfs";
          options = [
            "mode=0755"
            "size=50%"
          ];
        };
        "/nix/store" = {
          device = "/dev/vda";
          fsType = "erofs";
          options = [ "ro" ];
          neededForBoot = true;
        };
      }
      // lib.optionalAttrs (guest.dataDisk != null) {
        ${guest.dataDisk.mountPoint} = {
          device = "/dev/vdb";
          fsType = "ext4";
          autoFormat = true;
          options = [
            "nosuid"
            "nodev"
          ];
        };
      };

      # The store is read-only and has no database: nothing builds here.
      nix.enable = false;
      documentation.enable = false;
      system.stateVersion = lib.mkDefault config.system.stateVersion;

      networking.hostName = lib.mkDefault guest.name;
      networking.useNetworkd = true;
      networking.useDHCP = false;
      systemd.network.networks."10-host" = {
        matchConfig.MACAddress = guest.mac;
        networkConfig = {
          DHCP = "no";
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
        addresses = [ { Address = "${guest.address}/30"; } ];
        routes = [ { Gateway = guest.hostAddress; } ];
        linkConfig.RequiredForOnline = "routable";
      };
      # The ports published to it, open in its own firewall too.
      networking.firewall = {
        allowedTCPPorts = map (p: p.guestPort) (lib.filter (p: p.protocol == "tcp") guest.publish);
        allowedUDPPorts = map (p: p.guestPort) (lib.filter (p: p.protocol == "udp") guest.publish);
      };
    };

  guestSystem =
    guest:
    import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = null;
      modules = [
        { nixpkgs.pkgs = pkgs; }
        (guestProfile guest)
        guest.config
      ];
    };

  # Everything a guest boots, by name in its jail.
  guestFiles =
    guest:
    let
      system = (guestSystem guest).config;
      toplevel = system.system.build.toplevel;
      closure = pkgs.closureInfo { rootPaths = [ toplevel ]; };
      store = pkgs.runCommand "microvm-${guest.name}-store.img" { } (
        import "${pkgs.path}/nixos/lib/erofs-store-image.nix" {
          hostPkgs = pkgs;
          storePaths = "${closure}/store-paths";
          label = "nix-store";
          destination = "$out";
        }
      );
      vmConfig = pkgs.writeText "microvm-${guest.name}.json" (
        builtins.toJSON {
          boot-source = {
            kernel_image_path = "/vmlinux";
            initrd_path = "/initrd";
            boot_args = toString ([ "init=${toplevel}/init" ] ++ system.boot.kernelParams);
          };
          drives = [
            {
              drive_id = "store";
              path_on_host = "/store.img";
              is_root_device = false;
              is_read_only = true;
            }
          ]
          ++ lib.optional (guest.dataDisk != null) {
            drive_id = "data";
            path_on_host = "/data.img";
            is_root_device = false;
            is_read_only = false;
            rate_limiter = rateLimiter {
              inherit (guest.dataDisk) bytesPerSecond opsPerSecond;
            };
          };
          machine-config = {
            vcpu_count = guest.vcpus;
            mem_size_mib = guest.memoryMiB;
            smt = false;
          };
          network-interfaces = [
            {
              iface_id = "eth0";
              host_dev_name = guest.tap;
              guest_mac = guest.mac;
              tx_rate_limiter = rateLimiter { bytesPerSecond = guest.network.txBytesPerSecond; };
              rx_rate_limiter = rateLimiter { bytesPerSecond = guest.network.rxBytesPerSecond; };
            }
          ];
          entropy = { };
        }
      );
    in
    {
      "vmlinux" = "${system.boot.kernelPackages.kernel.dev}/vmlinux";
      "initrd" = "${system.system.build.initialRamdisk}/${system.system.boot.loader.initrdFile}";
      "store.img" = "${store}";
      "vm.json" = "${vmConfig}";
    };

  # nft's element syntax for a port or a range.
  port = p: if lib.isInt p then toString p else p;
  elements = xs: "{ ${lib.concatStringsSep ", " xs} }";

  ruleset = pkgs.writeText "microvm.nft" ''
    # One transaction: the table goes and comes back whole, or not at all.
    table inet microvm {}
    delete table inet microvm
    table inet microvm {
      set blocked {
        type ipv4_addr
        flags interval
        auto-merge
        elements = ${elements (alwaysBlocked ++ cfg.blockedDestinations)}
      }
    ${lib.concatMapStrings (guest: ''
      ${lib.optionalString (guest.egress != [ ]) ''
        set egress_${guest.name} {
          type ipv4_addr . inet_proto . inet_service
          flags interval
          elements = ${elements (map (e: "${e.address} . ${e.protocol} . ${port e.port}") guest.egress)}
        }
      ''}
        set destinations_${guest.name} {
          type ipv4_addr
          size ${toString guest.limits.destinations}
          flags dynamic, timeout
          timeout ${toString guest.limits.destinationTimeout}s
        }
    '') guests}
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
    ${lib.concatMapStrings (
      guest:
      lib.concatMapStrings (p: ''
        iifname ${cfg.uplink} ip daddr ${cfg.address} ${p.protocol} dport ${toString p.port} dnat ip to ${guest.address}:${toString p.guestPort}
      '') guest.publish
    ) guests}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
    ${lib.concatMapStrings (guest: ''
      ip saddr ${guest.address} oifname ${cfg.uplink} meta l4proto { tcp, udp } snat ip to ${cfg.address}:${snatPorts}
      ip saddr ${guest.address} oifname ${cfg.uplink} snat ip to ${cfg.address}
    '') guests}
      }

      # Nothing from a guest reaches the host but replies to what the host
      # started.
      chain input {
        type filter hook input priority filter - 10; policy accept;
    ${lib.concatMapStrings (guest: ''
      iifname ${guest.tap} ip daddr ${guest.hostAddress} ct state established,related accept
    '') guests}
        iifname "mvm-*" counter drop
      }

      chain forward {
        type filter hook forward priority filter - 10; policy accept;
        iifname "mvm-*" jump from_guest
        oifname "mvm-*" jump to_guest
        # The uplink forwards for the guests and nothing else.
        iifname ${cfg.uplink} counter drop
      }

      chain to_guest {
        meta nfproto != ipv4 counter drop
        ct state invalid counter drop
        ct state established,related accept
        iifname ${cfg.uplink} ct state new ct status dnat accept
        counter drop
      }

      chain from_guest {
        meta nfproto != ipv4 counter drop
        ct state invalid counter drop
        # Ahead of any ct accept: an ICMP error the guest crafts about someone
        # else's connection is RELATED to it, and would otherwise go there.
        oifname != ${cfg.uplink} counter drop
        # Replies on a published port's connections, to whoever opened them:
        # a client in blockedDestinations gets its answer too. Established
        # only: an ICMP error the guest crafts is never let through here.
        ct state established ct direction reply ct status dnat accept
        ip daddr @blocked counter drop
        # Everything else the guest sends, every packet and not only a
        # connection's first, against its egress list: a destination taken
        # off the list stops getting even an open connection's packets.
    ${lib.concatMapStrings (guest: ''
      iifname ${guest.tap} ip saddr ${guest.address} jump egress_${guest.name}
    '') guests}
        counter drop
      }
    ${lib.concatMapStrings (guest: ''
      chain egress_${guest.name} {
        ${
          if guest.egress == [ ] then
            "counter drop"
          else
            ''
              meta l4proto != { tcp, udp } counter drop
                  ip daddr . meta l4proto . th dport != @egress_${guest.name} counter drop
                  ct state established accept
                  ct state new limit rate over ${toString guest.limits.newConnectionsPerSecond}/second burst ${
                    toString (2 * guest.limits.newConnectionsPerSecond)
                  } packets counter drop
                  ct state new ct count over ${toString guest.limits.connections} counter drop
                  ct state new update @destinations_${guest.name} { ip daddr } accept
                  counter drop''
        }
      }
    '') guests}
    }
  '';

  # Ahead of the inet table: only IPv4 and ARP from the guest's own MAC and
  # address. Positive matches under a drop policy, since a payload match on a
  # frame without that header doesn't match rather than drop.
  linkRuleset =
    guest:
    pkgs.writeText "microvm-${guest.name}-link.nft" ''
      table netdev microvm-${guest.name} {}
      delete table netdev microvm-${guest.name}
      table netdev microvm-${guest.name} {
        chain ingress {
          type filter hook ingress device ${guest.tap} priority -500; policy drop;
          ether saddr ${guest.mac} ip saddr ${guest.address} accept
          ether saddr ${guest.mac} arp htype 1 arp ptype ip arp saddr ether ${guest.mac} arp saddr ip ${guest.address} accept
          ether type ip6 drop
          # What's left: another MAC or address, or ARP for one.
          counter
        }
      }
    '';

  forwarding = dev: "/proc/sys/net/ipv4/conf/${dev}/forwarding";

  # Load the rules, then forward on the uplink, and on no interface but it
  # and the guests' taps: a former uplink stops at the next reload. Refuses
  # while ip_forward is on, which forwards on every interface.
  firewallUp = ''
    if [ "$(cat /proc/sys/net/ipv4/ip_forward)" != 0 ]; then
      echo "net.ipv4.ip_forward is on: every interface forwards, past the guests' policy" >&2
      exit 1
    fi
    nft -f ${ruleset}
    for f in /proc/sys/net/ipv4/conf/*/forwarding; do
      dev=''${f#/proc/sys/net/ipv4/conf/}
      dev=''${dev%/forwarding}
      case "$dev" in
      all | default | ${cfg.uplink} | mvm-*) ;;
      *) [ "$(cat "$f")" = 0 ] || echo 0 >"$f" ;;
      esac
    done
    echo 1 >${forwarding cfg.uplink}
  '';
  uplinkDevice = "${utils.escapeSystemdPath "/sys/subsystem/net/devices/${cfg.uplink}"}.device";

  # The data disk, then the tap and its link rules (microvm-<name>-setup).
  setup =
    guest:
    pkgs.writeShellScript "microvm-${guest.name}-setup" ''
      set -euo pipefail
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.iproute2
          pkgs.nftables
          pkgs.util-linux
        ]
      }
      user=microvm-${guest.name}
      ${lib.optionalString (!cfg.nestedVirtualisation) ''
        # The modprobe options apply when KVM loads, which under the module
        # lock is only at boot.
        for nested in /sys/module/kvm_amd/parameters/nested /sys/module/kvm_intel/parameters/nested; do
          [ -r "$nested" ] || continue
          case "$(cat "$nested")" in
          1 | Y)
            echo "nested virtualisation is on ($nested); it goes off at the next reboot" >&2
            exit 1
            ;;
          esac
        done
      ''}
      ${lib.optionalString (guest.dataDisk != null) ''
        disk=/var/lib/microvm/${guest.name}/data.img
        install -d -m 0700 /var/lib/microvm/${guest.name}
        if [ ! -e "$disk" ]; then
          # Allocated now, so guests can't together fill the host's disk.
          fallocate -l ${toString guest.dataDisk.sizeMiB}MiB "$disk"
        fi
        chown "$user:$user" "$disk"
        chmod 0600 "$disk"
      ''}
      tap=${guest.tap}
      ip link del "$tap" 2>/dev/null || true
      ip tuntap add dev "$tap" mode tap user "$user" group "$user"
      echo 1 >/proc/sys/net/ipv6/conf/$tap/disable_ipv6
      echo 1 >/proc/sys/net/ipv4/conf/$tap/arp_ignore
      nft -f ${linkRuleset guest}
      echo 1 >${forwarding "$tap"}
      ip addr add ${guest.hostAddress}/30 dev "$tap"
      ip link set "$tap" up
    '';
  teardown =
    guest:
    pkgs.writeShellScript "microvm-${guest.name}-teardown" ''
      set -euo pipefail
      PATH=${
        lib.makeBinPath [
          pkgs.iproute2
          pkgs.nftables
        ]
      }
      if ip link show ${guest.tap} >/dev/null 2>&1; then
        ip link del ${guest.tap}
      fi
      if nft list table netdev microvm-${guest.name} >/dev/null 2>&1; then
        nft delete table netdev microvm-${guest.name}
      fi
    '';

  start =
    guest:
    pkgs.writeShellScript "microvm-${guest.name}-start" ''
      set -euo pipefail
      user=microvm-${guest.name}
      exec ${cfg.package}/bin/jailer \
        --id ${guest.name} \
        --exec-file ${cfg.package}/bin/firecracker \
        --uid "$(${pkgs.coreutils}/bin/id -u "$user")" \
        --gid "$(${pkgs.coreutils}/bin/id -g "$user")" \
        --chroot-base-dir ${jailBase} \
        --cgroup-version 2 \
        --resource-limit no-file=${toString guest.limits.files} \
        -- \
        --config-file /vm.json \
        --api-sock /run/firecracker.socket \
        --enable-pci
    '';

  # A clean stop: Ctrl+Alt+Del through the API socket in the jail, reached
  # through Firecracker's /proc root, so the guest shuts down and flushes its
  # disks; it then reboots, which ends Firecracker. Past the unit's stop
  # timeout systemd kills it as before. The request goes as the guest's own
  # user, with no capabilities: the jail is that user's, and a symlink it
  # put there leads only where that user could connect anyway.
  stop =
    guest:
    pkgs.writeShellScript "microvm-${guest.name}-stop" ''
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.curl
          pkgs.util-linux
        ]
      }
      [ -n "''${MAINPID:-}" ] || exit 0
      user=microvm-${guest.name}
      setpriv --reuid="$(id -u "$user")" --regid="$(id -g "$user")" --clear-groups \
        --inh-caps=-all --bounding-set=-all \
        curl -sf --max-time 5 --unix-socket "/proc/$MAINPID/root/run/firecracker.socket" \
        -X PUT http://localhost/actions -H 'Content-Type: application/json' \
        -d '{"action_type": "SendCtrlAltDel"}' || exit 0
      tail --pid="$MAINPID" -f /dev/null
    '';

  # The jail's root, as the jailer lays it out.
  jailRoot = guest: "${jailBase}/firecracker/${guest.name}/root";

  guestType = lib.types.submodule (
    { name, config, ... }:
    {
      options = {
        name = lib.mkOption {
          # No hyphen, and not "firewall": no guest's units can be another's,
          # or the policy's (microvm-firewall).
          type = lib.types.addCheck (lib.types.strMatching "[a-z0-9]{1,11}") (n: n != "firewall") // {
            description = "lowercase letters and digits, at most 11, not \"firewall\"";
          };
          default = name;
          readOnly = true;
          description = "The guest's name: its unit (microvm-<name>), user, tap (mvm-<name>) and jail.";
        };
        index = lib.mkOption {
          type = lib.types.ints.between 1 254;
          description = "A number unique to the guest on this host, from which its addresses and MAC come.";
        };
        address = lib.mkOption {
          type = lib.types.str;
          default = "10.231.${toString config.index}.2";
          readOnly = true;
          description = "The guest's IPv4 address on its tap, in 10.231.<index>.0/30.";
        };
        hostAddress = lib.mkOption {
          type = lib.types.str;
          default = "10.231.${toString config.index}.1";
          readOnly = true;
          description = "The host's IPv4 address on the guest's tap, the guest's gateway, in 10.231.<index>.0/30.";
        };
        mac = lib.mkOption {
          type = lib.types.str;
          default = "02:6d:76:00:${
            lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString config.index))
          }:02";
          readOnly = true;
          description = "The guest's MAC address.";
        };
        tap = lib.mkOption {
          type = lib.types.str;
          default = "mvm-${name}";
          readOnly = true;
          description = "The guest's tap device on the host.";
        };
        config = lib.mkOption {
          type = lib.types.deferredModule;
          default = { };
          description = "The guest's NixOS configuration.";
        };
        vcpus = lib.mkOption {
          type = lib.types.ints.between 1 32;
          default = 1;
        };
        memoryMiB = lib.mkOption {
          type = lib.types.ints.positive;
          default = 512;
          description = "The guest's memory. The unit's MemoryMax is this plus memoryOverheadMiB, for the VMM.";
        };
        memoryOverheadMiB = lib.mkOption {
          type = lib.types.ints.positive;
          default = 128;
        };
        stopTimeout = lib.mkOption {
          type = lib.types.ints.positive;
          default = 60;
          description = "Seconds a stopping guest gets to shut down cleanly before it is killed, which loses what it hasn't written to its data disk.";
        };
        console = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Give the guest a serial console at boot. Its output, and
            Firecracker's own messages, go to the unit's journal on the host,
            rate-limited (LogRateLimitBurst). Off, the guest boots without a
            serial port, but root in the guest can bring it back: the rate
            limit is what bounds it either way.
          '';
        };
        dataDisk = lib.mkOption {
          default = null;
          description = "A disk that persists across restarts, /var/lib/microvm/<name>/data.img on the host, formatted ext4 by the guest at its first boot.";
          type = lib.types.nullOr (
            lib.types.submodule {
              options = {
                sizeMiB = lib.mkOption { type = lib.types.ints.positive; };
                mountPoint = lib.mkOption {
                  type = lib.types.str;
                  default = "/var/lib";
                };
                bytesPerSecond = lib.mkOption {
                  type = lib.types.nullOr lib.types.ints.positive;
                  default = null;
                };
                opsPerSecond = lib.mkOption {
                  type = lib.types.nullOr lib.types.ints.positive;
                  default = null;
                };
              };
            }
          );
        };
        network = {
          txBytesPerSecond = lib.mkOption {
            type = lib.types.nullOr lib.types.ints.positive;
            default = 12500000;
            description = "Firecracker's limit on what the guest sends, in bytes a second (12500000: 100 Mbit/s); null for none.";
          };
          rxBytesPerSecond = lib.mkOption {
            type = lib.types.nullOr lib.types.ints.positive;
            default = null;
            description = "Firecracker's limit on what the guest receives, in bytes a second; null for none.";
          };
        };
        egress = lib.mkOption {
          default = [ ];
          description = ''
            Where the guest may connect, out of the uplink: everything else is
            dropped. blockedDestinations stay blocked whatever this says.
          '';
          example = [
            {
              address = "198.51.100.53/32";
              protocol = "udp";
              port = 53;
            }
          ];
          type = lib.types.listOf (
            lib.types.submodule {
              options = {
                address = lib.mkOption {
                  type = lib.types.strMatching "([0-9]{1,3}\\.){3}[0-9]{1,3}(/[0-9]{1,2})?";
                  default = "0.0.0.0/0";
                  description = "An IPv4 address or CIDR. Entries of one protocol whose addresses and ports overlap are refused (nft would refuse or drop one): merge them.";
                };
                protocol = lib.mkOption {
                  type = lib.types.enum [
                    "tcp"
                    "udp"
                  ];
                };
                port = lib.mkOption {
                  type = lib.types.either lib.types.port (lib.types.strMatching "[0-9]+-[0-9]+");
                  description = "A port, or a range as from-to.";
                };
              };
            }
          );
        };
        publish = lib.mkOption {
          default = [ ];
          description = "The host's ports, on ethpandaops.microvm.address, that reach the guest, DNATed so the guest sees each client's address.";
          type = lib.types.listOf (
            lib.types.submodule (
              { config, ... }:
              {
                options = {
                  protocol = lib.mkOption {
                    type = lib.types.enum [
                      "tcp"
                      "udp"
                    ];
                  };
                  port = lib.mkOption { type = lib.types.port; };
                  guestPort = lib.mkOption {
                    type = lib.types.port;
                    default = config.port;
                  };
                };
              }
            )
          );
        };
        limits = {
          newConnectionsPerSecond = lib.mkOption {
            type = lib.types.ints.positive;
            default = 50;
            description = "New outbound connections a second, with twice that as a burst.";
          };
          connections = lib.mkOption {
            type = lib.types.ints.positive;
            default = 2048;
            description = "Outbound connections open at once, which also bounds the guest's share of the host's conntrack table.";
          };
          destinations = lib.mkOption {
            type = lib.types.ints.positive;
            default = 4096;
            description = "Distinct addresses the guest can open new connections to within destinationTimeout; past it, new connections are dropped.";
          };
          destinationTimeout = lib.mkOption {
            type = lib.types.ints.positive;
            default = 600;
            description = "Seconds an address counts towards destinations after the guest last opened a connection to it.";
          };
          tasks = lib.mkOption {
            type = lib.types.ints.positive;
            default = 64;
            description = "The unit's TasksMax: the jailer, Firecracker and its vCPU threads.";
          };
          files = lib.mkOption {
            type = lib.types.ints.positive;
            default = 2048;
            description = "Firecracker's open file limit (the jailer's no-file).";
          };
        };
      };
    }
  );
in
{
  options.ethpandaops.microvm = {
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.pkgsStatic.firecracker;
      defaultText = lib.literalExpression "pkgs.pkgsStatic.firecracker";
      description = ''
        Firecracker with its jailer. The static musl build is the one with
        Firecracker's seccomp filters and the one the jailer supports; a
        glibc build runs with an allow-all filter.
      '';
    };
    uplink = lib.mkOption {
      type = lib.types.str;
      example = "eth0";
      description = "The interface guests reach the internet through, and that published ports arrive on.";
    };
    address = lib.mkOption {
      type = lib.types.str;
      default = config.ethpandaops.network.ipv4.address or null;
      defaultText = lib.literalExpression "config.ethpandaops.network.ipv4.address";
      description = "The host's IPv4 address on the uplink: what guests' traffic leaves from, and where published ports are.";
    };
    blockedDestinations = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "10.0.0.0/8"
        "172.16.0.0/12"
        "192.0.0.0/24"
        "192.168.0.0/16"
        "198.18.0.0/15"
      ];
      description = ''
        Where no guest may connect whatever its egress list says: by
        default the private, reserved and benchmarking ranges. On top of
        these, always: this network (0.0.0.0/8), loopback, CGNAT (the
        tailnet), link-local and multicast.
      '';
    };
    nestedVirtualisation = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Let guests use virtualisation themselves (kvm_amd and kvm_intel's nested). Firecracker's host guidance is to leave it off.";
    };
    guests = lib.mkOption {
      type = lib.types.attrsOf guestType;
      default = { };
    };
  };

  config = lib.mkIf (cfg.guests != { }) (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = cfg.address != null;
            message = "ethpandaops.microvm.address is required: the host's IPv4 address on the uplink.";
          }
          {
            assertion = lib.allUnique (map (g: g.index) guests);
            message = "ethpandaops.microvm.guests each need an index of their own.";
          }
        ]
        ++ map (guest: {
          assertion = overlappingEgress guest == [ ];
          message = "ethpandaops.microvm.guests.${guest.name}.egress has entries that overlap, which the policy can't load whole (nft refuses some overlaps and drops others): ${
            lib.concatMapStringsSep "; " (pair: "${egressEntry pair.a} and ${egressEntry pair.b}") (
              overlappingEgress guest
            )
          }. Merge each pair into one entry.";
        }) guests
        ++ [
          {
            assertion = lib.allUnique (
              lib.concatMap (g: map (p: "${p.protocol}/${toString p.port}") g.publish) guests
            );
            message = "ethpandaops.microvm.guests publish a port more than once.";
          }
          {
            # It would turn forwarding on for every interface, past this
            # module's per-interface setting.
            assertion =
              !config.networking.nat.enable
              && !(lib.elem (config.services.tailscale.useRoutingFeatures or "none") [
                "server"
                "both"
              ])
              && lib.all (k: sysctlOff (config.boot.kernel.sysctl.${k} or null)) [
                "net.ipv4.ip_forward"
                "net.ipv4.conf.all.forwarding"
                "net.ipv4.conf.default.forwarding"
              ]
              && lib.all (o: !(lib.attrByPath o false config)) [
                [
                  "virtualisation"
                  "docker"
                  "enable"
                ]
                [
                  "virtualisation"
                  "podman"
                  "enable"
                ]
                [
                  "virtualisation"
                  "libvirtd"
                  "enable"
                ]
                [
                  "virtualisation"
                  "incus"
                  "enable"
                ]
                [
                  "services"
                  "k3s"
                  "enable"
                ]
              ];
            message = "ethpandaops.microvm forwards on the uplink and the guests' taps alone; networking.nat, tailscale's routing features, the ip_forward, all.forwarding or default.forwarding sysctls, or a container runtime or k3s (which turn ip_forward on as they start) would forward on every interface.";
          }
          {
            # Ahead of the module's own tables, which a flush would take with
            # it while forwarding stayed on.
            assertion = !(config.networking.nftables.enable && config.networking.nftables.flushRuleset);
            message = "ethpandaops.microvm's tables would go with networking.nftables.flushRuleset at each reload; set it false.";
          }
          {
            # The glibc build's seccomp filters allow every system call.
            assertion = cfg.package.stdenv.hostPlatform.isMusl;
            message = "ethpandaops.microvm.package must be a musl build of Firecracker (pkgsStatic.firecracker): only those carry its seccomp filters.";
          }
          {
            assertion = lib.all (p: !(lib.elem p.port (hostPorts p.protocol))) (
              lib.concatMap (g: g.publish) guests
            );
            message = "ethpandaops.microvm.guests publish a port the host itself listens on (the firewall's open ports, or sshd's).";
          }
          {
            assertion = !config.networking.firewall.filterForward;
            message = "ethpandaops.microvm's forward rules are its own table's; networking.firewall.filterForward would drop the guests' traffic.";
          }
        ];

        boot.extraModprobeConfig = lib.mkIf (!cfg.nestedVirtualisation) ''
          options kvm_amd nested=0
          options kvm_intel nested=0
        '';

        # What the rules and taps need once the module lock is on. kvm_amd or
        # kvm_intel load at boot with the hardware; Firecracker's vsock and
        # virtio devices are its own, in user space.
        ethpandaops.kernelModules.allowlist = [
          "tun"
          "nf_tables"
          "nf_conntrack"
          "nf_nat"
          "nft_ct"
          "nft_nat"
          "nft_chain_nat"
          "nft_limit"
          "nft_connlimit"
        ];

        users.groups = lib.mapAttrs' (name: _: lib.nameValuePair "microvm-${name}" { }) cfg.guests;
        users.users = lib.mapAttrs' (
          name: _:
          lib.nameValuePair "microvm-${name}" {
            isSystemUser = true;
            group = "microvm-${name}";
          }
        ) cfg.guests;

        systemd.tmpfiles.rules = [
          "d /var/lib/microvm 0700 root root -"
          "d ${jailBase} 0755 root root -"
        ];

        # The rules, before any guest. Stopping turns the uplink's forwarding
        # off first, then takes the table away once no guest's tap is left
        # (the guests stop before it): the module turned off leaves nothing.
        systemd.services = {
          microvm-firewall = {
            description = "Network policy for the microVM guests";
            wantedBy = [ "multi-user.target" ];
            requires = [ uplinkDevice ];
            after = [
              uplinkDevice
              "systemd-modules-load.service"
            ];
            reloadIfChanged = true;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            path = [
              pkgs.nftables
              pkgs.iproute2
            ];
            script = firewallUp;
            reload = firewallUp;
            preStop = "echo 0 >${forwarding cfg.uplink}";
            postStop = ''
              if ! ip -o link show | grep -q ': mvm-'; then
                nft delete table inet microvm 2>/dev/null || true
              fi
            '';
          };
        }
        // lib.mapAttrs' (
          name: guest:
          let
            files = guestFiles guest;
          in
          lib.nameValuePair "microvm-${name}" {
            description = "microVM ${name}";
            wantedBy = [ "multi-user.target" ];
            requires = [
              "microvm-firewall.service"
              "microvm-${name}-setup.service"
            ];
            after = [
              "microvm-firewall.service"
              "microvm-${name}-setup.service"
            ];
            serviceConfig = {
              Type = "simple";
              ExecStart = start guest;
              ExecStop = "+${stop guest}";
              TimeoutStopSec = guest.stopTimeout;
              # A guest that reboots or panics exits Firecracker with 0.
              Restart = "always";
              RestartSec = 5;

              # The jail: empty at every start, with only the guest's files.
              TemporaryFileSystem = "${jailBase}:mode=0755,dev";
              BindReadOnlyPaths = lib.mapAttrsToList (file: src: "${src}:${jailRoot guest}/${file}") files;
              BindPaths = lib.optional (
                guest.dataDisk != null
              ) "/var/lib/microvm/${name}/data.img:${jailRoot guest}/data.img";

              # The jailer needs root to build the jail; Firecracker runs as
              # microvm-<name> inside it.
              CapabilityBoundingSet = [
                "CAP_SYS_ADMIN"
                "CAP_SYS_CHROOT"
                "CAP_MKNOD"
                "CAP_CHOWN"
                "CAP_FOWNER"
                "CAP_DAC_OVERRIDE"
                "CAP_SETUID"
                "CAP_SETGID"
                "CAP_SYS_RESOURCE"
              ];
              NoNewPrivileges = true;
              DevicePolicy = "closed";
              # m: the jailer makes its own nodes inside the jail. userfaultfd
              # is made when the host has it, for snapshots, which nothing
              # here uses: the node, but no access to it.
              DeviceAllow = [
                "/dev/kvm rwm"
                "/dev/net/tun rwm"
                "/dev/urandom rm"
                "/dev/userfaultfd m"
              ];
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectKernelLogs = true;
              ProtectControlGroups = true;
              ProtectClock = true;
              ProtectHostname = true;
              RestrictNamespaces = "mnt";
              RestrictAddressFamilies = "AF_UNIX";
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              LockPersonality = true;
              SystemCallArchitectures = "native";
              UMask = "0077";

              MemoryMax = "${toString (guest.memoryMiB + guest.memoryOverheadMiB)}M";
              MemorySwapMax = 0;
              CPUQuota = "${toString (guest.vcpus * 100)}%";
              TasksMax = guest.limits.tasks;

              # The serial console comes here; the guest decides how much.
              LogRateLimitIntervalSec = "30s";
              LogRateLimitBurst = 1000;
            };
          }
        ) cfg.guests
        # The data disk, then the tap and its link rules, as root on the host,
        # before the guest's unit sets up its jail: its namespace binds the
        # disk in, so the disk has to exist first. Stopping or restarting the
        # guest's unit does the same here (PartOf), which takes the tap away.
        // lib.mapAttrs' (
          name: guest:
          lib.nameValuePair "microvm-${name}-setup" {
            description = "Data disk and tap for microVM ${name}";
            partOf = [ "microvm-${name}.service" ];
            requires = [ "microvm-firewall.service" ];
            after = [ "microvm-firewall.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = setup guest;
              ExecStop = teardown guest;
            };
          }
        ) cfg.guests;
      }
      (lib.optionalAttrs (options ? ethpandaops.checks) {
        ethpandaops.checks = lib.mapAttrs' (
          # Readiness: whether a guest runs says nothing about the host's
          # deploy, and a guest must not be able to roll the host back.
          name: _:
          lib.nameValuePair "microvm-${name}" {
            unit = "microvm-${name}.service";
            kind = "readiness";
          }
        ) cfg.guests;
      })
    ]
  );
}
