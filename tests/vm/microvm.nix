# The microVM network policy, with a stand-in for each guest's Firecracker:
# a network namespace on the end of the guest's tap, whose frames a relay
# carries as Firecracker's virtio-net would. Everything of the module's but
# Firecracker runs as on a host: the taps and link rules (setup), the
# policy (microvm-firewall), forwarding and NAT, under the kernel module
# lock. So it runs on CI's runners; tests.microvm-firecracker, run by hand
# on a host with KVM, boots real guests.
#
# A guest reaches what its egress list allows and nothing else: not an
# unlisted port, ICMP, another protocol's empty packet, a blocked address,
# the host, the other guest, or anything from a spoofed address or MAC. A
# destination taken off the list stops an open connection. A published
# port reaches the guest with the client's own address, and a client in
# blockedDestinations gets its answers. The rules load after the lock, with
# the allowlist's modules alone. Each refusal has its control: the same
# destination reached from elsewhere, or the same packet without the change.
{
  self,
  lib,
  pkgs,
  ...
}:
let
  # The test driver numbers nodes in name order on 192.168.1.0/24.
  hostIP = "192.168.1.1";
  outsideIP = "192.168.1.2";
  # A second address on the outside node: on the guest's egress list, and
  # blocked as well.
  blockedIP = "192.168.1.3";

  # Frames between a guest's tap and a veth whose peer is the guest's eth0.
  relay = pkgs.writeText "relay.py" ''
    import fcntl, os, select, socket, struct, sys

    tap, veth = sys.argv[1:]
    fd = os.open("/dev/net/tun", os.O_RDWR)
    # TUNSETIFF, IFF_TAP | IFF_NO_PI: the tap setup made, as Firecracker opens it.
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH", tap.encode(), 0x0002 | 0x1000))
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003))
    s.bind((veth, 0))
    while True:
        for r in select.select([fd, s], [], [])[0]:
            if r == fd:
                s.send(os.read(fd, 65536))
            else:
                frame, addr = s.recvfrom(65536)
                # Not a frame this socket itself sent towards the guest.
                if addr[2] != socket.PACKET_OUTGOING:
                    os.write(fd, frame)
  '';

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

  # An IPv4 packet of protocol 253 (for experiments) and no payload, its IP
  # ID set so the outside node can tell who sent it.
  emptyPacket = pkgs.writeText "empty.py" ''
    import socket, struct, sys
    dst, ident = sys.argv[1], int(sys.argv[2])
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20, ident, 0, 64, 253, 0,
                     bytes(4), socket.inet_aton(dst))
    s.sendto(ip, (dst, 0))
  '';
in
{
  name = "microvm";

  nodes = {
    host =
      { config, ... }:
      let
        guests = config.ethpandaops.microvm.guests;
        # In place of microvm-<name>'s Firecracker: the guest's namespace,
        # its eth0 with the guest's MAC and address, and the relay.
        standIn = name: guest: {
          description = "Stand-in for microVM ${name}";
          requires = [
            "microvm-firewall.service"
            "microvm-${name}-setup.service"
          ];
          after = [
            "microvm-firewall.service"
            "microvm-${name}-setup.service"
          ];
          path = [
            pkgs.iproute2
            pkgs.ethtool
          ];
          # Before the relay starts, so what's after this unit finds the
          # namespace.
          preStart = ''
            ip netns del ${name} 2>/dev/null || true
            ip link del v${name} 2>/dev/null || true
            ip netns add ${name}
            ip link add v${name} type veth peer name eth0 netns ${name}
            ip link set v${name} up
            ip -n ${name} link set lo up
            ip -n ${name} link set eth0 address ${guest.mac}
            ip -n ${name} addr add ${guest.address}/30 dev eth0
            ip -n ${name} link set eth0 up
            ip -n ${name} route add default via ${guest.hostAddress}
            # Whole, checksummed frames, as a guest's virtio-net sends them.
            ip netns exec ${name} ethtool -K eth0 tx off tso off gso off sg off >/dev/null
          '';
          script = "exec ${pkgs.python3.interpreter} ${relay} ${guest.tap} v${name}";
        };
        # What the guest serves on 8080, logging each client.
        web = name: {
          requires = [ "standin-${name}.service" ];
          after = [ "standin-${name}.service" ];
          serviceConfig.ExecStart = "${pkgs.iproute2}/bin/ip netns exec ${name} ${pkgs.python3.interpreter} -m http.server 8080";
        };
      in
      {
        imports = [
          self.nixosModules.base
          self.nixosModules.microvm
        ];
        ethpandaops.kernelModules = {
          lock = true;
          # The stand-ins' veth pairs and the relay's packet socket.
          allowlist = [
            "veth"
            "af_packet"
          ];
        };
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
          };
          guests.other = {
            index = 2;
            publish = [
              {
                protocol = "tcp";
                port = 81;
                guestPort = 8080;
              }
            ];
          };
        };
        systemd.services = {
          # No Firecracker: the stand-ins take the guests' place.
          microvm-web.enable = false;
          microvm-other.enable = false;
          # Nothing of the module's runs before the lock: the test starts it.
          microvm-firewall.wantedBy = lib.mkForce [ ];
          standin-web = standIn "web" guests.web;
          standin-other = standIn "other" guests.other;
          web-web = web "web";
          web-other = web "other";
          # One open connection from the guest, a line a second up it.
          tick = {
            requires = [ "standin-web.service" ];
            after = [ "standin-web.service" ];
            path = [
              pkgs.iproute2
              pkgs.bash
              pkgs.coreutils
            ];
            serviceConfig = {
              Restart = "always";
              RestartSec = 2;
            };
            script = ''
              exec ip netns exec web bash -c '
                exec 3<>/dev/tcp/${outsideIP}/7003
                i=0
                while :; do
                  i=$((i + 1))
                  echo "tick-$i" >&3
                  sleep 1
                done'
            '';
          };
        };
        environment.systemPackages = [
          pkgs.curl
          pkgs.nftables
          pkgs.iputils
        ];
      };

    outside = {
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
        {
          address = blockedIP;
          prefixLength = 24;
        }
      ];
      # Whatever arrives reaches the listeners: what the host's policy
      # lets through is the question.
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.curl ];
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
          # Each protocol 253 packet, with its sender and IP ID.
          listen-253 = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig.ExecStart = "${pkgs.python3.interpreter} -u ${pkgs.writeText "raw.py" ''
              import socket, struct
              s = socket.socket(socket.AF_INET, socket.SOCK_RAW, 253)
              while True:
                  packet, (addr, _) = s.recvfrom(256)
                  print("RAW", struct.unpack("!H", packet[4:6])[0], addr)
            ''}";
          };
        };
    };
  };

  testScript = ''
    import re
    import time

    def web(command):
        return f"ip netns exec web {command}"

    tcp = lambda address, port: f"timeout 5 bash -c 'exec 3<>/dev/tcp/{address}/{port}'"

    start_all()
    outside.wait_for_unit("multi-user.target")
    host.wait_for_unit("multi-user.target")

    with subtest("the policy loads after the module lock, with the allowlist's modules"):
        host.wait_until_succeeds("[ $(cat /proc/sys/kernel/modules_disabled) = 1 ]")
        host.fail("modprobe dummy")
        host.fail("nft list table inet microvm")
        host.succeed("systemctl start web-web.service web-other.service")
        host.wait_for_unit("microvm-firewall.service")
        host.wait_for_unit("web-web.service")
        host.wait_for_unit("web-other.service")
        host.succeed("nft list table inet microvm >/dev/null")
        host.succeed("nft list table netdev microvm-web >/dev/null")

    with subtest("a guest reaches its egress list and nothing else"):
        host.succeed(web("curl -sf -o /dev/null --max-time 5 --retry 15 --retry-delay 2 --retry-all-errors http://${outsideIP}:7000/"))
        host.wait_until_succeeds("curl -sf -o /dev/null --max-time 5 http://10.231.2.2:8080/", timeout=60)
        for probe, command in [
            ("unlisted", "curl -sf -o /dev/null --max-time 5 http://${outsideIP}:7001/"),
            ("icmp", "ping -c 1 -W 3 ${outsideIP}"),
            ("blocked", "curl -sf -o /dev/null --max-time 5 http://${blockedIP}:7000/"),
            ("host-tap", tcp("10.231.1.1", 22)),
            ("host-public", tcp("${hostIP}", 22)),
            ("peer", "curl -sf -o /dev/null --max-time 5 http://10.231.2.2:8080/"),
        ]:
            with subtest(f"refused: {probe}"):
                host.fail(web(command))
        # The controls: each answers from elsewhere.
        host.succeed("curl -sf -o /dev/null --max-time 5 http://${outsideIP}:7001/")
        host.succeed("ping -c 1 -W 3 ${outsideIP}")
        host.succeed("curl -sf -o /dev/null --max-time 5 http://${blockedIP}:7000/")
        host.succeed(tcp("10.231.1.1", 22))
        outside.succeed(tcp("${hostIP}", 22))
        host.succeed("curl -sf -o /dev/null --max-time 5 http://10.231.2.2:8080/")

    with subtest("nothing but TCP and UDP, not even an empty packet of another protocol"):
        # The guest's (IP ID 1), then the same from the host (2), which
        # nothing filters: the host's arrives, the guest's doesn't. The host's
        # goes to the outside node's other address: a portless protocol's
        # packets from the host to one address are all one connection, which
        # a guest's SNATed to the same tuple would take first.
        host.succeed(web("${pkgs.python3.interpreter} ${emptyPacket} ${outsideIP} 1"))
        host.succeed("${pkgs.python3.interpreter} ${emptyPacket} ${blockedIP} 2")
        outside.wait_until_succeeds("journalctl -u listen-253 -o cat | grep -q '^RAW 2 '", timeout=30)
        got = outside.succeed("journalctl -u listen-253 -o cat")
        assert "RAW 1 " not in got, got

    with subtest("a spoofed source address stops at the tap"):
        host.succeed(web("ip addr add 10.231.1.99/32 dev eth0"))
        host.fail(web("curl -sf -o /dev/null --max-time 5 --interface 10.231.1.99 http://${outsideIP}:7000/"))
        host.succeed(web("ip addr del 10.231.1.99/32 dev eth0"))
        link = host.succeed("nft list chain netdev microvm-web ingress")
        dropped = re.search(r"^\s*counter packets (\d+) bytes \d+\s*$", link, re.M)
        assert dropped and int(dropped.group(1)) > 0, link

    with subtest("a frame from another MAC gets nowhere, the same frame from the guest's does"):
        gw = host.succeed(web("ip neigh show 10.231.1.1 dev eth0")).split()[2]
        for mac, payload in [
            ("02:6d:76:00:01:02", "mac-before"),
            ("02:6d:76:00:01:99", "mac-spoofed"),
            ("02:6d:76:00:01:99", "mac-spoofed"),
            ("02:6d:76:00:01:02", "mac-after"),
        ]:
            host.succeed(web(f"${pkgs.python3.interpreter} ${frameScript} eth0 {mac} {gw} 10.231.1.2 ${outsideIP} 7002 {payload}"))
        outside.wait_until_succeeds("journalctl -u listen-udp -o cat | grep -q 'UDP mac-after ${hostIP}'", timeout=30)
        got = outside.succeed("journalctl -u listen-udp -o cat")
        assert "UDP mac-before ${hostIP}" in got, got
        assert "mac-spoofed" not in got, got

    with subtest("a destination taken off the egress list stops getting an open connection's packets"):
        host.succeed("systemctl start tick.service")
        element = "inet microvm egress_web { ${outsideIP} . tcp . 7003 }"
        ticks = lambda: int(outside.succeed("journalctl -u listen-tick -o cat | grep -c '^TICK ' || true").strip())
        outside.wait_until_succeeds("journalctl -u listen-tick -o cat | grep -q '^TICK '", timeout=60)
        host.succeed(f"nft delete element {element}")
        time.sleep(3)
        stopped = ticks()
        time.sleep(8)
        assert ticks() == stopped, (stopped, ticks())
        # Back on the list, the same connection's held lines come through.
        host.succeed(f"nft add element {element}")
        outside.wait_until_succeeds(f"[ $(journalctl -u listen-tick -o cat | grep -c '^TICK ') -gt {stopped} ]", timeout=60)

    with subtest("a published port reaches its guest with the client's own address"):
        outside.succeed("curl -sf -o /dev/null --max-time 5 http://${hostIP}/")
        host.wait_until_succeeds("journalctl -u web-web -o cat | grep -q '^${outsideIP} - - .*\"GET / '", timeout=30)
        outside.succeed("curl -sf -o /dev/null --max-time 5 http://${hostIP}:81/")
        host.wait_until_succeeds("journalctl -u web-other -o cat | grep -q '^${outsideIP} - - .*\"GET / '", timeout=30)
        # Only what's published: the guest's own port isn't.
        outside.fail("curl -sf -o /dev/null --max-time 5 http://${hostIP}:8080/")

    with subtest("a client in blockedDestinations gets a published port's answers"):
        outside.succeed("curl -sf -o /dev/null --max-time 5 --interface ${blockedIP} http://${hostIP}/")
        host.wait_until_succeeds("journalctl -u web-web -o cat | grep -q '^${blockedIP} - - .*\"GET / '", timeout=30)

    with subtest("forwarding is on for the uplink and the taps alone"):
        assert host.succeed("cat /proc/sys/net/ipv4/ip_forward").strip() == "0"
        for dev, want in [("eth1", "1"), ("mvm-web", "1"), ("mvm-other", "1"), ("eth0", "0")]:
            got = host.succeed(f"cat /proc/sys/net/ipv4/conf/{dev}/forwarding").strip()
            assert got == want, (dev, got)
        assert host.succeed("cat /proc/sys/net/ipv6/conf/mvm-web/disable_ipv6").strip() == "1"

    with subtest("stopping a guest's setup takes its tap and link rules away, not the policy"):
        host.succeed("systemctl stop standin-web.service microvm-web-setup.service")
        host.fail("ip link show mvm-web")
        host.fail("nft list table netdev microvm-web")
        host.succeed("nft list table inet microvm >/dev/null")
  '';
}
