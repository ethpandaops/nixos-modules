# A Firecracker guest under the jailer on a host with the kernel module lock:
# the guest reaches what its egress list allows and nothing else (not an
# unlisted port, the host, or anything from a spoofed address); a published
# port reaches it with the client's own address; Firecracker runs as the
# guest's user in a jail with seccomp on; the data disk persists across a
# restart; stopping the guest takes its tap away. A second guest is out of
# the first's reach; a guest that changes its MAC sends nothing; and the
# guests start only once the kernel module lock is on, so the rules load
# with no module but the allowlist's. Each refusal has its control: the same
# destination reached from elsewhere, or the same packet without the
# change. Needs nested KVM: the host node runs the guests.
#
# Not one of the flake's checks: Firecracker runs inside the test's host
# node, so it needs KVM nested one level under bare metal. GitHub's runners
# are VMs themselves; there a guest printed nothing in five minutes. Run it
# on a host with KVM, after a change to the module or its Firecracker:
#   nix build -L .#tests.microvm-firecracker
# The checks' microvm test covers the network policy without Firecracker.
{
  self,
  lib,
  pkgs,
  ...
}:
let
  # The test driver numbers nodes in name order on 192.168.1.0/24.
  clientIP = "192.168.1.1";
  hostIP = "192.168.1.2";
  outsideIP = "192.168.1.3";
  # A second address on the outside node: on the guest's egress list, and
  # blocked as well.
  blockedIP = "192.168.1.4";
  # One Ethernet frame holding one UDP datagram, from the MAC given.
  frameScript = pkgs.writeText "frame.py" ''
    import socket, struct, sys
    dev, src, dst, sip, dip, dport, payload = sys.argv[1:]
    mac = lambda m: bytes.fromhex(m.replace(":", ""))
    data = payload.encode()
    udp = struct.pack("!HHHH", 40000, int(dport), 8 + len(data), 0) + data
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0x4000, 64, 17, 0,
                     socket.inet_aton(sip), socket.inet_aton(dip))
    sum_ = sum(struct.unpack("!10H", ip))
    sum_ = (sum_ & 0xFFFF) + (sum_ >> 16)
    ip = ip[:10] + struct.pack("!H", ~sum_ & 0xFFFF) + ip[12:]
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
    s.bind((dev, 0))
    s.send(mac(dst) + mac(src) + b"\x08\x00" + ip + udp)
  '';

  # The second guest, index 2.
  otherIP = "10.231.2.2";

  # Answers on 8080 and logs each client; says on the console once it does.
  listener =
    { pkgs, ... }:
    {
      systemd.services.web = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3.interpreter} -m http.server 8080";
          StandardError = "journal+console";
        };
      };
      systemd.services.listening = {
        wantedBy = [ "multi-user.target" ];
        after = [ "web.service" ];
        path = [ pkgs.curl ];
        serviceConfig = {
          Type = "oneshot";
          StandardOutput = "journal+console";
        };
        script = ''
          until curl -sf --max-time 2 http://127.0.0.1:8080/ >/dev/null; do sleep 1; done
          echo "PROBE listening"
        '';
      };
    };

  guestConfig =
    { pkgs, modulesPath, ... }:
    {
      imports = [
        "${modulesPath}/profiles/minimal.nix"
        listener
      ];
      # Each probe's result on the console, which is the host's journal.
      # One open connection, a line a second up it, for as long as it lasts.
      systemd.services.tick = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        path = [ pkgs.coreutils ];
        serviceConfig = {
          Restart = "always";
          RestartSec = 2;
        };
        script = ''
          exec 3<>/dev/tcp/${outsideIP}/7003
          i=0
          while :; do
            i=$((i + 1))
            echo "tick-$i" >&3
            sleep 1
          done
        '';
      };
      systemd.services.probe = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        path = [
          pkgs.bash
          pkgs.iputils
          pkgs.python3
          pkgs.curl
          pkgs.iproute2
          pkgs.gawk
          pkgs.coreutils
        ];
        serviceConfig = {
          Type = "oneshot";
          StandardOutput = "journal+console";
        };
        script = ''
          boots=$(( $(cat /var/lib/boots 2>/dev/null || echo 0) + 1 ))
          echo "$boots" >/var/lib/boots
          echo "PROBE boot $boots"
          probe() {
            name=$1; shift
            if "$@"; then echo "PROBE $name ok"; else echo "PROBE $name refused"; fi
          }
          tcp() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2"; }
          # The outside node may still be starting: retry what should pass.
          probe allowed curl -sf -o /dev/null --max-time 5 --retry 15 --retry-delay 4 --retry-all-errors http://${outsideIP}:7000/
          probe unlisted curl -sf --max-time 5 http://${outsideIP}:7001/
          probe icmp ping -c 1 -W 3 ${outsideIP}
          probe blocked curl -sf --max-time 5 http://${blockedIP}:7000/
          probe host-tap tcp 10.231.1.1 22
          probe host-public tcp ${hostIP} 22
          dev=$(ip -o link | awk '/02:6d:76:00:01:02/ { sub(":", "", $2); print $2 }')
          ip addr add 10.231.1.99/32 dev "$dev"
          probe spoofed curl -sf --max-time 5 --interface 10.231.1.99 http://${outsideIP}:7000/
          # The other guest, already listening (the test starts it first).
          probe peer curl -sf --max-time 5 http://${otherIP}:8080/
          # Datagrams need no reply, so what reaches the outside node is
          # what left the tap. Built by hand, the same frame but for its
          # source MAC: the guest's, another, then the guest's again.
          gw=$(ip neigh show 10.231.1.1 dev "$dev" | awk '{ print $3 }')
          frame() { python3 ${frameScript} "$dev" "$1" "$gw" 10.231.1.2 ${outsideIP} 7002 "$2-$boots"; }
          frame 02:6d:76:00:01:02 mac-before
          frame 02:6d:76:00:01:99 mac-spoofed
          frame 02:6d:76:00:01:99 mac-spoofed
          frame 02:6d:76:00:01:02 mac-after
          ip -4 addr; ip -4 route; ip neigh
          echo "PROBE done"
        '';
      };
    };
in
{
  name = "microvm";

  nodes = {
    client = { };

    outside = {
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
        {
          address = blockedIP;
          prefixLength = 24;
        }
      ];
      networking.firewall.allowedTCPPorts = [
        7000
        7001
        7003
      ];
      networking.firewall.allowedUDPPorts = [ 7002 ];
      systemd.services =
        lib.genAttrs [ "listen-7000" "listen-7001" ] (name: {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3.interpreter} -m http.server ${lib.removePrefix "listen-" name}";
        })
        // {
          # Each line on a connection to 7003 in the journal.
          listen-tick = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig.ExecStart = "${pkgs.python3.interpreter} -u ${pkgs.writeText "tick.py" ''
              import socketserver

              class Lines(socketserver.StreamRequestHandler):
                  def handle(self):
                      for line in self.rfile:
                          print("TICK", line.decode().strip(), flush=True)

              socketserver.ThreadingTCPServer.allow_reuse_address = True
              socketserver.ThreadingTCPServer(("0.0.0.0", 7003), Lines).serve_forever()
            ''}";
          };
          # Each datagram on 7002, with its sender, in the journal.
          listen-udp = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig.ExecStart = "${pkgs.python3.interpreter} -u ${pkgs.writeText "udp.py" ''
              import socket
              s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
              s.bind(("0.0.0.0", 7002))
              while True:
                  data, (addr, _) = s.recvfrom(256)
                  print("UDP", data.decode().strip(), addr)
            ''}";
          };
        };
    };

    host =
      { config, ... }:
      {
        imports = [
          self.nixosModules.base
          self.nixosModules.microvm
        ];
        virtualisation = {
          memorySize = 3072;
          cores = 2;
        };
        ethpandaops.kernelModules.lock = true;
        # Nothing of the module's runs before the lock: the test starts it.
        systemd.services = lib.genAttrs [ "microvm-firewall" "microvm-web" "microvm-other" ] (_: {
          wantedBy = lib.mkForce [ ];
        });
        ethpandaops.microvm = {
          uplink = "eth1";
          address = hostIP;
          # The defaults less 192.168.0.0/16, the test network, but for one
          # address on the guest's egress list.
          blockedDestinations = [
            "10.0.0.0/8"
            "172.16.0.0/12"
            "192.0.0.0/24"
            "198.18.0.0/15"
            "${blockedIP}/32"
          ];
          guests.web = {
            index = 1;
            console = true;
            memoryMiB = 384;
            dataDisk.sizeMiB = 64;
            publish = [
              {
                protocol = "tcp";
                port = 80;
                guestPort = 8080;
              }
            ];
            egress = [
              {
                address = "${outsideIP}/32";
                protocol = "tcp";
                port = 7000;
              }
              {
                address = "${blockedIP}/32";
                protocol = "tcp";
                port = 7000;
              }
              {
                address = "${outsideIP}/32";
                protocol = "udp";
                port = 7002;
              }
              {
                address = "${outsideIP}/32";
                protocol = "tcp";
                port = 7003;
              }
            ];
            config = guestConfig;
          };
          guests.other = {
            index = 2;
            console = true;
            memoryMiB = 320;
            publish = [
              {
                protocol = "tcp";
                port = 81;
                guestPort = 8080;
              }
            ];
            config =
              { modulesPath, ... }:
              {
                imports = [
                  "${modulesPath}/profiles/minimal.nix"
                  listener
                ];
              };
          };
        };
      };
  };

  testScript = ''
    import re
    import time

    def probe_lines(unit="microvm-web"):
        # The console comes through prefixed (time, unit): keep what follows.
        out = host.succeed(f"journalctl -u {unit} -o cat")
        return [m.group(1) for m in re.finditer(r"(PROBE \S+(?: \S+)?)\s*$", out, re.M)]

    def wait_probes(boot):
        def done(_):
            lines = probe_lines()
            if f"PROBE boot {boot}" not in lines:
                return False
            return "PROBE done" in lines[lines.index(f"PROBE boot {boot}"):]
        retry(done, timeout_seconds=300)
        lines = probe_lines()
        return lines[lines.index(f"PROBE boot {boot}"):]

    start_all()
    host.wait_for_unit("multi-user.target")

    with subtest("the host can run guests at all, with the module lock on first"):
        # Without KVM in the host node, nothing below would mean anything.
        host.succeed("test -c /dev/kvm")
        host.wait_until_succeeds("[ $(cat /proc/sys/kernel/modules_disabled) = 1 ]")
        # The lock holds, and nothing of the module's has run yet: the rules
        # load below with what the allowlist loaded at boot, and no more.
        host.fail("modprobe dummy")
        host.fail("systemctl is-active microvm-firewall.service")
        host.fail("${pkgs.nftables}/bin/nft list table inet microvm")
        # The other guest first, listening, so the first's probe of it can't
        # be refused for want of it.
        host.succeed("systemctl start microvm-other.service")
        host.wait_until_succeeds("journalctl -u microvm-other -o cat | grep -q 'PROBE listening'", timeout=300)
        host.succeed("curl -sf --max-time 5 http://${otherIP}:8080/ >/dev/null")
        host.succeed("systemctl start microvm-web.service")
        host.wait_for_unit("microvm-firewall.service")
        host.wait_for_unit("microvm-web.service")

    with subtest("the guest reaches its egress list and nothing else"):
        out = wait_probes(1)
        # What the host had, for when a probe isn't what it should be.
        print(host.succeed(
            "${pkgs.nftables}/bin/nft list ruleset; ip -4 addr; ip -4 route; ip neigh;"
            " grep . /proc/sys/net/ipv4/conf/*/forwarding"
        ))
        for probe, want in [
            ("allowed", "ok"),
            ("unlisted", "refused"),
            ("icmp", "refused"),
            ("blocked", "refused"),
            ("host-tap", "refused"),
            ("host-public", "refused"),
            ("spoofed", "refused"),
            ("peer", "refused"),
        ]:
            assert f"PROBE {probe} {want}" in out[:out.index("PROBE done")], (probe, want, out)
        # The controls: each refused destination answers from elsewhere.
        client.succeed("curl -sf --max-time 5 http://${outsideIP}:7001/ >/dev/null")
        client.succeed("ping -c 1 -W 3 ${outsideIP}")
        client.succeed("curl -sf --max-time 5 http://${blockedIP}:7000/ >/dev/null")
        client.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/${hostIP}/22'")
        host.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/10.231.1.1/22'")
        # The spoofed address stopped at the tap, ahead of routing: the link
        # rules' trailing counter saw it.
        link = host.succeed("${pkgs.nftables}/bin/nft list chain netdev microvm-web ingress")
        dropped = re.search(r"^\s*counter packets (\d+) bytes \d+\s*$", link, re.M)
        assert dropped and int(dropped.group(1)) > 0, link

    with subtest("a frame from another MAC gets nowhere, the same frame from the guest's does"):
        outside.wait_until_succeeds("journalctl -u listen-udp -o cat | grep -q 'UDP mac-after-1 ${hostIP}'", timeout=30)
        got = outside.succeed("journalctl -u listen-udp -o cat")
        assert "UDP mac-before-1 ${hostIP}" in got, got
        assert "mac-spoofed" not in got, got

    with subtest("a destination taken off the egress list stops getting an open connection's packets"):
        nft = "${pkgs.nftables}/bin/nft"
        element = "inet microvm egress_web { ${outsideIP} . tcp . 7003 }"
        ticks = lambda: int(outside.succeed("journalctl -u listen-tick -o cat | grep -c '^TICK ' || true").strip())
        outside.wait_until_succeeds("journalctl -u listen-tick -o cat | grep -q '^TICK '", timeout=60)
        host.succeed(f"{nft} delete element {element}")
        time.sleep(3)
        stopped = ticks()
        time.sleep(8)
        assert ticks() == stopped, (stopped, ticks())
        # Back on the list, the same connection's held lines come through.
        host.succeed(f"{nft} add element {element}")
        outside.wait_until_succeeds(f"[ $(journalctl -u listen-tick -o cat | grep -c '^TICK ') -gt {stopped} ]", timeout=60)

    with subtest("the guests can't reach each other"):
        # The peer probe's control is above: the host reached the other
        # guest's port before the first guest started. And from outside:
        client.succeed("curl -sf --max-time 5 http://${hostIP}:81/ >/dev/null")
        assert "PROBE listening" in probe_lines("microvm-other")

    with subtest("a published port reaches the guest with the client's own address"):
        client.wait_until_succeeds("curl -sf --max-time 5 http://${hostIP}/ >/dev/null", timeout=60)
        host.wait_until_succeeds("journalctl -u microvm-web -o cat | grep -q '${clientIP} - - .*\"GET / '", timeout=30)
        # Only what's published: the guest's other ports, and the host's own.
        client.fail("curl -sf --max-time 5 http://${hostIP}:8080/")

    with subtest("forwarding is on for the uplink and the tap alone"):
        assert host.succeed("cat /proc/sys/net/ipv4/ip_forward").strip() == "0"
        for dev, want in [("eth1", "1"), ("mvm-web", "1"), ("eth0", "0")]:
            got = host.succeed(f"cat /proc/sys/net/ipv4/conf/{dev}/forwarding").strip()
            assert got == want, (dev, got)
        assert host.succeed("cat /proc/sys/net/ipv6/conf/mvm-web/disable_ipv6").strip() == "1"
        assert host.succeed("cat /sys/module/kvm_*/parameters/nested").strip() in ("0", "N")

    with subtest("Firecracker runs as the guest's user, jailed, with seccomp"):
        pid = host.succeed("systemctl show -p MainPID --value microvm-web").strip()
        uid = host.succeed("id -u microvm-web").strip()
        status = host.succeed(f"cat /proc/{pid}/status")
        assert re.search(rf"^Uid:\s+{uid}\s+{uid}\s+{uid}\s+{uid}$", status, re.M), status
        assert re.search(r"^Seccomp:\s+2$", status, re.M), status
        assert re.search(r"^NoNewPrivs:\s+1$", status, re.M), status
        assert re.search(r"^CapEff:\s+0+$", status, re.M), status
        root = sorted(host.succeed(f"ls /proc/{pid}/root/").split())
        assert "etc" not in root and "nix" not in root, root
        assert {"vmlinux", "initrd", "store.img", "vm.json", "data.img", "dev"} <= set(root), root

    with subtest("the data disk persists across a restart"):
        host.succeed("systemctl restart microvm-web.service")
        wait_probes(2)

    with subtest("stopping the guest takes its tap away"):
        host.succeed("systemctl stop microvm-web.service")
        # The setup unit stops after the guest's (PartOf), as its own job.
        host.wait_until_fails("ip link show mvm-web", timeout=30)
        host.fail("${pkgs.nftables}/bin/nft list table netdev microvm-web")
        # The policy stays, as does forwarding on the uplink.
        host.succeed("${pkgs.nftables}/bin/nft list table inet microvm >/dev/null")
  '';
}
