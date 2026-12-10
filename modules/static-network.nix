# Static addressing for a server's uplink with systemd-networkd. The NIC is
# matched by MAC, so a renamed interface keeps its network. IPv4 is a /32
# with the gateway as point-to-point peer, which works whether or not the
# gateway is in the address's subnet. IPv6 is optional. Nothing comes from
# DHCP, so DNS servers are networking.nameservers, or a provider's
# recursive resolvers from `resolvers`. `initrdSsh` brings the same uplink
# up in the initrd, with an sshd for the admins, so a boot that stops before
# stage 2 can be looked at over the network.
{ config, lib, ... }:
let
  cfg = config.ethpandaops.network;
  initrdUsers = map (name: config.ethpandaops.users.${name}) cfg.initrdSsh.users;
  # Each provider's resolvers for its own servers, IPv4 first.
  resolvers = {
    # docs.hetzner.com/robot/dedicated-server/general-information/recursive-name-servers
    hetzner = [
      "185.12.64.1"
      "185.12.64.2"
      "2a01:4ff:ff00::add:1"
      "2a01:4ff:ff00::add:2"
    ];
  };
in
{
  options.ethpandaops.network = {
    mac = lib.mkOption {
      type = lib.types.strMatching "([0-9a-f]{2}:){5}[0-9a-f]{2}";
      description = "MAC address of the uplink NIC, lower case.";
    };
    ipv4 = {
      address = lib.mkOption {
        type = lib.types.str;
        example = "192.0.2.10";
        description = "The IPv4 address, without a prefix.";
      };
      gateway = lib.mkOption {
        type = lib.types.str;
        example = "192.0.2.1";
      };
    };
    ipv6 = {
      address = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "2001:db8::2/64";
        description = "An IPv6 address with its prefix, or null for none.";
      };
      gateway = lib.mkOption {
        type = lib.types.str;
        default = "fe80::1";
      };
    };
    resolvers = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (lib.attrNames resolvers));
      default = null;
      example = "hetzner";
      description = "A provider whose recursive resolvers become networking.nameservers' default (hetzner: ${lib.concatStringsSep ", " resolvers.hetzner}). Null for none: set networking.nameservers.";
    };
    initrdSsh = {
      enable = lib.mkEnableOption ''
        SSH into the initrd as root, for the accounts in `users`, over the
        same uplink as stage 2. The root filesystem's device is waited for
        without a timeout, since the initrd's emergency mode would stop
        sshd and the network
      '';
      users = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = lib.attrNames (lib.filterAttrs (_: user: user.sudo) config.ethpandaops.users);
        defaultText = lib.literalMD "every `ethpandaops.users` account with sudo";
        description = "The ethpandaops.users accounts whose SSH keys log in to the initrd, as root.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 22;
        description = "The initrd's sshd port. Its sshd stops before stage 2's starts, so both can use 22.";
      };
      hostKey = lib.mkOption {
        type = lib.types.either lib.types.str lib.types.path;
        default = "/etc/ssh/initrd_ssh_host_ed25519_key";
        description = ''
          The initrd sshd's host key. It sits unencrypted in the initrd on
          /boot, so it's a key of its own, never the host's main key, which
          decrypts its secrets; keep it in a known_hosts file of its own. A
          path string must exist on the host whenever the bootloader is
          installed, or the switch fails: copy it in at install
          (nixos-anywhere --extra-files), or make it on an installed host
          (ssh-keygen -t ed25519 -N "" -f <path>) before deploying this. A
          Nix path puts the key in the world-readable store: for tests only.
        '';
      };
      kernelModules = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "igc" ];
        description = "The uplink NIC's driver, when nothing else puts it in the initrd.";
      };
    };
  };

  config = {
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.nameservers = lib.mkIf (cfg.resolvers != null) (
      lib.mkDefault resolvers.${cfg.resolvers}
    );

    systemd.network.networks."10-uplink" = {
      matchConfig.MACAddress = cfg.mac;
      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = false;
      };
      addresses = [
        {
          Address = "${cfg.ipv4.address}/32";
          Peer = "${cfg.ipv4.gateway}/32";
        }
      ]
      ++ lib.optional (cfg.ipv6.address != null) { Address = cfg.ipv6.address; };
      routes = [
        { Gateway = cfg.ipv4.gateway; }
      ]
      ++ lib.optional (cfg.ipv6.address != null) { Gateway = cfg.ipv6.gateway; };
      linkConfig.RequiredForOnline = "routable";
    };

    boot.initrd = lib.mkIf cfg.initrdSsh.enable {
      availableKernelModules = cfg.initrdSsh.kernelModules;
      network = {
        enable = true;
        ssh = {
          enable = true;
          inherit (cfg.initrdSsh) port;
          hostKeys = [ cfg.initrdSsh.hostKey ];
          authorizedKeys = lib.concatMap (user: user.keys) initrdUsers;
          authorizedKeyFiles = lib.concatMap (user: user.keyFiles) initrdUsers;
        };
      };
      systemd.network.networks."10-uplink" = config.systemd.network.networks."10-uplink";
    };
    fileSystems."/" = lib.mkIf cfg.initrdSsh.enable {
      options = lib.mkAfter [ "x-systemd.device-timeout=0" ];
    };

    assertions = [
      {
        assertion =
          cfg.initrdSsh.enable -> lib.all (name: config.ethpandaops.users ? ${name}) cfg.initrdSsh.users;
        message = "ethpandaops.network.initrdSsh.users names an account that isn't in ethpandaops.users.";
      }
      {
        assertion = config.networking.nameservers != [ ];
        message = "ethpandaops.network gets no DNS servers from DHCP; set networking.nameservers, or ethpandaops.network.resolvers.";
      }
    ];
  };
}
