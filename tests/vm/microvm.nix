# A Firecracker guest under the jailer on a host with the kernel module lock:
# the guest reaches what its egress list allows and nothing else (not an
# unlisted port, the host, or anything from a spoofed address); a published
# port reaches it with the client's own address; Firecracker runs as the
# guest's user in a jail with seccomp on; the data disk persists across a
# restart; stopping the guest takes its tap away. Each refusal has its
# control: the same destination reached from elsewhere. Needs nested KVM:
# the host node runs the guest.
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

  guestConfig =
    { pkgs, modulesPath, ... }:
    {
      imports = [ "${modulesPath}/profiles/minimal.nix" ];
      # The published service: answers on 8080 and logs each client.
      systemd.services.web = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3.interpreter} -m http.server 8080";
          StandardError = "journal+console";
        };
      };
      # Each probe's result on the console, which is the host's journal.
      systemd.services.probe = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        path = [
          pkgs.bash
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
          probe allowed curl -sf --max-time 5 --retry 15 --retry-delay 4 --retry-all-errors http://${outsideIP}:7000/
          probe unlisted curl -sf --max-time 5 http://${outsideIP}:7001/
          probe blocked curl -sf --max-time 5 http://${blockedIP}:7000/
          probe host-tap tcp 10.231.1.1 22
          probe host-public tcp ${hostIP} 22
          dev=$(ip -o link | awk '/02:6d:76:00:01:02/ { sub(":", "", $2); print $2 }')
          ip addr add 10.231.1.99/32 dev "$dev"
          probe spoofed curl -sf --max-time 5 --interface 10.231.1.99 http://${outsideIP}:7000/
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
      ];
      systemd.services = lib.genAttrs [ "listen-7000" "listen-7001" ] (name: {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3.interpreter} -m http.server ${lib.removePrefix "listen-" name}";
      });
    };

    host =
      { config, ... }:
      {
        imports = [
          self.nixosModules.base
          self.nixosModules.microvm
        ];
        virtualisation = {
          memorySize = 2048;
          cores = 2;
        };
        ethpandaops.kernelModules.lock = true;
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
            ];
            config = guestConfig;
          };
        };
      };
  };

  testScript = ''
    import re

    def probe_lines():
        # The console comes through prefixed (time, unit): keep what follows.
        out = host.succeed("journalctl -u microvm-web -o cat")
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

    with subtest("the host can run guests at all"):
        # Without KVM in the host node, nothing below would mean anything.
        host.succeed("test -c /dev/kvm")
        host.wait_until_succeeds("[ $(cat /proc/sys/kernel/modules_disabled) = 1 ]")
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
            ("blocked", "refused"),
            ("host-tap", "refused"),
            ("host-public", "refused"),
            ("spoofed", "refused"),
        ]:
            assert f"PROBE {probe} {want}" in out[:out.index("PROBE done")], (probe, want, out)
        # The controls: each refused destination answers from elsewhere.
        client.succeed("curl -sf --max-time 5 http://${outsideIP}:7001/ >/dev/null")
        client.succeed("curl -sf --max-time 5 http://${blockedIP}:7000/ >/dev/null")
        client.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/${hostIP}/22'")
        host.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/10.231.1.1/22'")
        # The spoofed address stopped at the tap, ahead of routing: the link
        # rules' trailing counter saw it.
        link = host.succeed("${pkgs.nftables}/bin/nft list chain netdev microvm-web ingress")
        dropped = re.search(r"^\s*counter packets (\d+) bytes \d+\s*$", link, re.M)
        assert dropped and int(dropped.group(1)) > 0, link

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
