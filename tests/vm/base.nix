# What base, users and static-network's initrd SSH promise on booted
# servers, in one run.
#
# Who can log in (server): ethpandaops.users accounts with keys, sudo only
# for sudo users, nobody after their expiry date, and never root or accounts
# outside ethpandaops.users. A source that names a user who can't log in is
# refused for a while, unless it's on the exempt list.
#
# What base's hardening promises (server): no interface accepts or sends
# ICMP redirects, including those that existed before sysctl ran; an
# ordinary user can't have the kernel load an unused protocol or tty line
# discipline; people's accounts can use the Nix daemon and service accounts
# can't; only group kvm can open the virtualisation devices.
#
# static-network's initrdSsh (initrd): the initrd brings the uplink up by its
# MAC and answers SSH as root for accounts with sudo, with a host key of its
# own, and not for the others. Stage 2 then boots as usual, with its own host
# key. The initrd backdoor holds the node in stage 1 until switch_root. The
# uplink's address isn't the one the test network gives the node, so only
# static-network's own configuration, in the initrd too, answers on it.
{
  self,
  pkgs,
  lib,
  ...
}:
let
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  initrdKeys = pkgs.path + "/nixos/tests/initrd-network-ssh";
  uplink = "192.168.1.20";
  qemu = import "${pkgs.path}/nixos/lib/qemu-common.nix" {
    inherit lib;
    inherit (pkgs) stdenv;
  };

  # Each of these would make the kernel load a module for the caller: an
  # SCTP socket (sctp, by its alias) and the N_HDLC line discipline on a pty
  # (n_hdlc). Being refused is the point, so only report.
  probe = pkgs.writeText "autoload-probe.py" ''
    import fcntl, os, socket, struct

    try:
        socket.socket(socket.AF_INET, socket.SOCK_STREAM, socket.IPPROTO_SCTP)
        print("sctp socket opened")
    except OSError as e:
        print(f"sctp socket refused: {e}")

    _, terminal = os.openpty()
    try:
        fcntl.ioctl(terminal, 0x5423, struct.pack("i", 13))  # TIOCSETD, N_HDLC
        print("n_hdlc set")
    except OSError as e:
        print(f"n_hdlc refused: {e}")
  '';
in
{
  name = "base";

  nodes.server =
    { nodes, ... }:
    {
      imports = [
        self.nixosModules.base
        self.nixosModules.users
      ];
      ethpandaops.users = {
        alice = {
          uid = 1001;
          sudo = true;
          keys = [ keys.snakeOilPublicKey ];
          comment = "sudo user";
        };
        bob = {
          uid = 1002;
          keys = [ keys.snakeOilPublicKey ];
        };
        carol = {
          uid = 1003;
          keys = [ keys.snakeOilPublicKey ];
          expires = "2000-01-01";
        };
      };
      users.users.dave = {
        isNormalUser = true;
        openssh.authorizedKeys.keys = [ keys.snakeOilPublicKey ];
      };
      users.users.root.openssh.authorizedKeys.keys = [ keys.snakeOilPublicKey ];
      # The client tries users who can't log in, then must still get in.
      services.openssh.settings.PerSourcePenaltyExemptList = lib.concatStringsSep "," [
        "100.64.0.0/10"
        "fd7a:115c:a1e0::/48"
        nodes.client.networking.primaryIPAddress
        nodes.client.networking.primaryIPv6Address
      ];
    };

  nodes.initrd =
    { config, nodes, ... }:
    {
      imports = [
        self.nixosModules.base
        self.nixosModules.users
        self.nixosModules.static-network
      ];
      testing.initrdBackdoor = true;
      boot.initrd.systemd.contents."/etc/msg".text = "in the initrd";
      ethpandaops.users = {
        alice = {
          uid = 1001;
          sudo = true;
          keys = [ keys.snakeOilEd25519PublicKey ];
        };
        bob = {
          uid = 1002;
          keyFiles = [ (initrdKeys + "/id_ed25519.pub") ];
        };
      };
      ethpandaops.network = {
        mac = lib.toLower (qemu.qemuNicMac 1 config.virtualisation.test.nodeNumber);
        ipv4 = {
          address = uplink;
          gateway = nodes.client.networking.primaryIPAddress;
        };
        initrdSsh = {
          enable = true;
          hostKey = initrdKeys + "/ssh_host_ed25519_key";
        };
      };
      networking.nameservers = [ nodes.client.networking.primaryIPAddress ];
      # The client's refused host key mustn't lock it out of the next try.
      services.openssh.settings.PerSourcePenaltyExemptList = nodes.client.networking.primaryIPAddress;
    };

  nodes.client = { };
  nodes.scanner = { };

  testScript =
    { nodes, ... }:
    ''
      start_all()
      server.wait_for_unit("sshd.service")
      # The client's network too: an early ssh finds it unreachable.
      client.wait_for_unit("multi-user.target")
      client.succeed("install -m 600 ${keys.snakeOilPrivateKey} /root/key")
      # -n: never read the test driver's console as stdin.
      ssh = "ssh -n -i /root/key -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10"

      with subtest("a user with a key logs in; sudo works only for sudo users"):
          client.succeed(f"{ssh} alice@server true")
          client.succeed(f"{ssh} alice@server sudo -n true")
          client.succeed(f"{ssh} bob@server true")
          client.fail(f"{ssh} bob@server sudo -n true")

      with subtest("an expired account can't log in"):
          server.succeed("getent shadow carol | cut -d: -f8 | grep -qx 10957")
          client.fail(f"{ssh} carol@server true")

      with subtest("accounts outside ethpandaops.users and root can't log in"):
          client.fail(f"{ssh} dave@server true")
          client.fail(f"{ssh} root@server true")

      with subtest("an agent the client forwards never reaches the server"):
          agent = "SSH_AUTH_SOCK=/root/agent.sock"
          client.succeed(f"ssh-agent -a /root/agent.sock && {agent} ssh-add /root/key && {agent} ssh-add -l")
          out = client.succeed(f"{agent} {ssh} -A alice@server 'echo sock=$SSH_AUTH_SOCK'")
          assert out.strip() == "sock=", out

      with subtest("only public keys are offered, and keys in home directories are ignored"):
          out = client.fail(f"{ssh} -o PubkeyAuthentication=no alice@server true 2>&1")
          assert "Permission denied (publickey)" in out, out
          client.succeed('ssh-keygen -q -t ed25519 -N "" -f /root/other')
          server.succeed("install -d -o bob ~bob/.ssh")
          pub = client.succeed("cat /root/other.pub").strip()
          server.succeed(f"echo '{pub}' > ~bob/.ssh/authorized_keys && chown bob ~bob/.ssh/authorized_keys")
          client.fail("ssh -n -i /root/other -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10 bob@server true")

      with subtest("a source that names a user who can't log in is refused for 5 minutes; an exempt one isn't"):
          # Over IPv6, so sshd penalises the scanner's whole /64, which the
          # client shares.
          scanner_ip = "${nodes.scanner.networking.primaryIPv6Address}"
          # As the scanners do: user root, and no key the server would check.
          scan = "ssh -6 -n -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10 -o PubkeyAuthentication=no root@server true 2>&1"
          scanner.wait_for_unit("multi-user.target")
          out = scanner.fail(scan)
          assert "Permission denied" in out, out
          # sshd penalises the source once the refused connection's process has exited.
          server.wait_until_succeeds(f"journalctl -u sshd.service | grep -qF 'new {scanner_ip}/64 active penalty of 300.000 seconds'")
          out = scanner.fail(scan)
          assert "Permission denied" not in out, out
          server.wait_until_succeeds(f"journalctl -u sshd.service | grep -q 'drop connection #[0-9]* from \\[{scanner_ip}\\]:[0-9]* on .* penalty: attempted authentication by invalid user'")
          # The client named carol, dave and root above and is in the scanner's
          # /64, but it's on the exempt list.
          client.succeed(f"{ssh} alice@server true")

      with subtest("no interface accepts or sends ICMP redirects"):
          out = server.succeed(
              "grep . /proc/sys/net/ipv4/conf/*/accept_redirects"
              " /proc/sys/net/ipv6/conf/*/accept_redirects"
              " /proc/sys/net/ipv4/conf/*/send_redirects"
          )
          # Real interfaces, not only all and default; lo exists before
          # systemd-sysctl runs, as an uplink can.
          assert "/lo/" in out and "/eth1/" in out, out
          wrong = [line for line in out.splitlines() if not line.endswith(":0")]
          assert not wrong, wrong

      with subtest("an ordinary user can't have the kernel load an unused protocol or line discipline"):
          print(server.succeed("su - bob -c '${pkgs.python3.interpreter} ${probe}'"))
          loaded = server.succeed("cut -d' ' -f1 /proc/modules").split()
          for module in ["sctp", "n_hdlc"]:
              assert module not in loaded, f"{module} was loaded"

      with subtest("people's accounts can use the Nix daemon; service accounts can't"):
          server.succeed("su - bob -c 'nix-store --query --references /run/current-system'")
          server.fail(
              "systemd-run --wait --pipe -p DynamicUser=yes"
              " /run/current-system/sw/bin/nix-store --query --references /run/current-system"
          )
          server.succeed("journalctl -u nix-daemon.service | grep -q 'is not allowed to connect to the Nix daemon'")

      with subtest("only group kvm can open the virtualisation devices"):
          # Static nodes udev sets up before any module loads, then vhost_net's
          # own node once the module is in: both paths have to get the mode.
          devices = ["/dev/kvm", "/dev/vhost-net", "/dev/vhost-vsock"]
          server.succeed("modprobe vhost_net")
          out = server.succeed("stat -c '%n %a %U %G' " + " ".join(devices))
          modes = dict(line.split(" ", 1) for line in out.splitlines())
          assert sorted(modes) == sorted(devices), out
          wrong = {d: m for d, m in modes.items() if m != "660 root kvm"}
          assert not wrong, wrong
          # Opening it is the point, not the mode bits: a service account
          # without the group is refused, one with it gets in.
          open_device = "${pkgs.python3.interpreter} -c 'open(\"/dev/vhost-net\", \"rb\", buffering=0)'"
          out = server.fail(
              "systemd-run --wait --pipe -p DynamicUser=yes " + open_device + " 2>&1"
          )
          assert "Permission denied" in out, out
          server.succeed(
              "systemd-run --wait --pipe -p DynamicUser=yes -p SupplementaryGroups=kvm " + open_device
          )

      client.succeed("install -m 600 ${keys.snakeOilEd25519PrivateKey} /root/alice")
      client.succeed("install -m 600 ${initrdKeys + "/id_ed25519"} /root/bob")
      client.succeed("echo \"${uplink} $(cat ${
        initrdKeys + "/ssh_host_ed25519_key.pub"
      })\" >/root/initrd_known_hosts")
      # -F /dev/null: only these options, none from the client's own ssh_config.
      initrd_ssh = "ssh -n -F /dev/null -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=/root/initrd_known_hosts -o StrictHostKeyChecking=yes"

      with subtest("a sudo account gets a root shell in the initrd, with the initrd's host key"):
          client.wait_until_succeeds(f"{initrd_ssh} -i /root/alice root@${uplink} true", timeout=300)
          assert "in the initrd" in client.succeed(f"{initrd_ssh} -i /root/alice root@${uplink} cat /etc/msg")

      with subtest("an account without sudo doesn't"):
          client.fail(f"{initrd_ssh} -i /root/bob root@${uplink} true")

      initrd.switch_root()
      initrd.wait_for_unit("sshd.service")

      with subtest("stage 2's sshd has the host's own key, not the initrd's"):
          client.fail(f"{initrd_ssh} -i /root/alice alice@${uplink} true")
          client.succeed("ssh -n -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /root/alice alice@${uplink} true")
    '';
}
