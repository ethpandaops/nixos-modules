# What every server gets on top of srvos's server profile
# (srvos.nixosModules.server, imported by nixosModules.base). srvos already
# sets immutable users, passwordless sudo for wheel only (execWheelOnly),
# key-only SSH reading keys only from /etc/ssh/authorized_keys.d, flakes, the
# firewall, UTC and pinned GitHub host keys. This adds the rest.
#
# srvos also makes @wheel a trusted Nix user. That is kept: wheel is root
# through sudo anyway, and it lets an admin use `nixos-rebuild --target-host`
# as a break-glass deploy.
{ lib, options, ... }:
{
  services.openssh = {
    authorizedKeysInHomedir = false;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # Only accounts from ethpandaops.users are in this group.
      AllowGroups = [ "ssh-users" ];
      # Whoever is root on the host can use a forwarded agent while the
      # session lasts, to open every host its keys open. ProxyJump reaches a
      # host behind another without it. A root that runs its own sshd can
      # still accept one, so admins keep ForwardAgent off as well.
      AllowAgentForwarding = false;

      # sshd's own limits per source address (OpenSSH 9.8+; invaliduser
      # needs 10.x). A source is an IPv4 address or an IPv6 /64, which one
      # subscriber holds whole.
      PerSourceNetBlockSize = lib.mkDefault "32:64";
      # Unauthenticated connections one source may hold, so a burst from
      # one address can't fill MaxStartups' 10 slots and lock admins out.
      PerSourceMaxStartups = lib.mkDefault 3;
      # Refuse new connections from a source for a while after it misbehaves.
      # Only two of OpenSSH's defaults change. invaliduser (5s by default):
      # a connection that names a user who doesn't exist or isn't in
      # AllowGroups, such as root or admin, refuses its source for 5 minutes.
      # Scanners do nothing else; a person who mistypes the user name waits
      # 5 minutes or comes over the tailnet. max (10m by default): penalties
      # that pile up, from parallel connections, last at most an hour. A
      # wrong key for a real account keeps the 5s default (authfail), and
      # sshd refuses a source only once its penalties add up to more than
      # 15s (min), so fumbling a key costs seconds.
      PerSourcePenalties = lib.mkDefault "invaliduser:5m max:1h";
      # Never the tailnet (Tailscale's CGNAT and ULA ranges), admins' way in.
      PerSourcePenaltyExemptList = lib.mkDefault "100.64.0.0/10,fd7a:115c:a1e0::/48";
    };
  };
  users.groups.ssh-users = { };

  security.sudo = {
    execWheelOnly = true;
    wheelNeedsPassword = false;
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = lib.mkDefault "--delete-older-than 30d";
  };
  nix.optimise.automatic = true;

  boot.loader.grub.configurationLimit = 10;
  boot.loader.systemd-boot.configurationLimit = 10;

  # NixOS 26.11 replaced storage and extraConfig with settings.Journal, and
  # fails evaluation on extraConfig; 26.05 has no settings. A host sets
  # SystemMaxUse the same way to override it.
  services.journald =
    if options.services.journald ? settings then
      {
        settings.Journal = {
          Storage = "persistent";
          SystemMaxUse = lib.mkDefault "2G";
        };
      }
    else
      {
        storage = "persistent";
        extraConfig = lib.mkDefault "SystemMaxUse=2G\n";
      };

  # srvos enables the firewall; openssh opens 22. Everything else stays closed
  # unless a host opens it, and monitoring opens its ports on tailscale0 only.
  networking.firewall.enable = true;
  # Strict reverse-path filtering, as NixOS defaulted to before 26.11, whose
  # default is loose. A host whose routing is asymmetric (a CNI's tunnels)
  # sets "loose" itself.
  networking.firewall.checkReversePath = lib.mkDefault "strict";

  # Hardening beyond the defaults, which already cover most of the usual list:
  # the kernel is built with init_on_alloc, stack offset randomisation, freelist
  # hardening, unprivileged BPF off and dmesg restricted; NixOS sets
  # kptr_restrict and maximum ASLR entropy; systemd sets the protected_*
  # links and files, loose rp_filter and no source routing.

  # No kexec, so root can't swap the running kernel for another without a
  # firmware reboot, and no hibernation. Reinstalling with nixos-anywhere has
  # to start from the rescue system rather than the running one.
  security.protectKernelImage = true;

  # Network protocols nothing here uses, which any process, including a
  # container or a service account, could otherwise have the kernel load by
  # opening a socket: the ones Ubuntu and the CIS benchmarks disable that this
  # kernel builds. A blacklist stops only that autoloading; root can still
  # modprobe them by name.
  boot.blacklistedKernelModules = [
    "sctp"
    "rds"
    "x25"
    "can"
    "atm"
    "ieee802154_socket"
  ];

  boot.kernel.sysctl = {
    # Only CAP_SYS_MODULE loads tty line disciplines, so a container's pty
    # can't pull in n_gsm or n_hdlc, both with privilege escalation bugs.
    "dev.tty.ldisc_autoload" = 0;
    # Ignore ICMP redirects, which a neighbour on the provider's network
    # segment can forge, and send none. The glob also covers interfaces that
    # existed before sysctl ran, such as the uplink; all and default alone
    # don't.
    "net.ipv4.conf.*.accept_redirects" = 0;
    "net.ipv6.conf.*.accept_redirects" = 0;
    "net.ipv4.conf.*.send_redirects" = 0;
  };

  # The virtualisation devices for group kvm alone. systemd's default rules
  # make /dev/kvm, /dev/vhost-net and /dev/vhost-vsock 0666, so any process,
  # a service account's or a container's included, can run guests or drive
  # vhost, whose kernel code is a large, exposed surface. A VMM's user joins
  # group kvm instead. Each rule repeats static_node, so the static nodes
  # udev sets up at start, before the modules load, get the same mode; a
  # later rule's MODE wins over 50-udev-default's.
  services.udev.extraRules = ''
    KERNEL=="kvm", GROUP="kvm", MODE="0660", OPTIONS+="static_node=kvm"
    KERNEL=="vhost-net", GROUP="kvm", MODE="0660", OPTIONS+="static_node=vhost-net"
    KERNEL=="vhost-vsock", GROUP="kvm", MODE="0660", OPTIONS+="static_node=vhost-vsock"
  '';

  # Only people's accounts (group users) use the Nix daemon, besides root and
  # wheel, which srvos trusts. Service accounts can't, which keeps them away
  # from bugs like the 2025 daemon privilege escalations. Add a service's user
  # here if it needs Nix.
  nix.settings.allowed-users = [ "@users" ];
}
