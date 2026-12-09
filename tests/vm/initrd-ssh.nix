# static-network's initrdSsh: the initrd brings the uplink up by its MAC and
# answers SSH as root for accounts with sudo, with a host key of its own,
# and not for the others. Stage 2 then boots as usual, with its own host
# key. The initrd backdoor holds the server in stage 1 until switch_root.
# The uplink's address isn't the one the test network gives the server, so
# only static-network's own configuration, in the initrd too, answers on it.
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
in
{
  name = "initrd-ssh";

  nodes.server =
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

  testScript = ''
    start_all()
    client.wait_for_unit("multi-user.target")
    client.succeed("install -m 600 ${keys.snakeOilEd25519PrivateKey} /root/alice")
    client.succeed("install -m 600 ${initrdKeys + "/id_ed25519"} /root/bob")
    client.succeed("echo \"${uplink} $(cat ${
      initrdKeys + "/ssh_host_ed25519_key.pub"
    })\" >/root/initrd_known_hosts")
    # -n: never read the test driver's console as stdin. -F /dev/null: only
    # these options, none from the client's own ssh_config.
    ssh = "ssh -n -F /dev/null -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=/root/initrd_known_hosts -o StrictHostKeyChecking=yes"

    with subtest("a sudo account gets a root shell in the initrd, with the initrd's host key"):
        client.wait_until_succeeds(f"{ssh} -i /root/alice root@${uplink} true", timeout=300)
        assert "in the initrd" in client.succeed(f"{ssh} -i /root/alice root@${uplink} cat /etc/msg")

    with subtest("an account without sudo doesn't"):
        client.fail(f"{ssh} -i /root/bob root@${uplink} true")

    server.switch_root()
    server.wait_for_unit("sshd.service")

    with subtest("stage 2's sshd has the host's own key, not the initrd's"):
        client.fail(f"{ssh} -i /root/alice alice@${uplink} true")
        client.succeed("ssh -n -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /root/alice alice@${uplink} true")
  '';
}
