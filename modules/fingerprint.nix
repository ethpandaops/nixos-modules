# What decides how disruptive a change to the system is, for a rollout to
# compare between two commits without building them:
#   nix eval --json .#nixosConfigurations.<host>.config.ethpandaops.fingerprint
# toplevel changes with anything but the configuration revision
# (system.configurationRevision, which a host repo sets to its commit) and
# the nixos-modules commit the deploy module stamps into
# /etc/nixhost/modules.json, so a commit or a bump of nixos-modules that
# changes nothing else keeps it, and a rollout skips the host instead of
# moving it with a soak. kernel, initrd, systemd, kernelParams and
# kernelModules (loaded at boot) apply only after a reboot, as
# reboot-detect counts them, and so do switch inhibitors: comin
# deploys a change to one with `boot`. kernelVersion and nixosRelease name
# the kernel and the NixOS release. A fleet adds its own keys, such as a k3s
# version.
{
  config,
  lib,
  extendModules,
  ...
}:
{
  options.ethpandaops.fingerprint = lib.mkOption {
    # Lazy: listing the keys (lib.rolloutPlan checks every class's) mustn't
    # evaluate toplevel, a second evaluation of the whole system. A lazy
    # attribute set keeps a key whose only definition is a mkIf that's
    # false, unreadable, so a fleet defines its keys unconditionally;
    # lib.rolloutPlan refuses one that doesn't read. Its ownKeys lists the
    # keys defined below.
    type = lib.types.lazyAttrsOf lib.types.unspecified;
    description = "Store paths and values a rollout compares between two commits to classify a change. Fleets may add keys, each defined unconditionally on every host.";
  };

  config.ethpandaops.fingerprint = {
    toplevel =
      (extendModules {
        modules = [
          {
            system.configurationRevision = lib.mkForce null;
            environment.etc."nixhost/modules.json".enable = lib.mkForce false;
          }
        ];
      }).config.system.build.toplevel.drvPath;
    kernel = config.boot.kernelPackages.kernel.drvPath;
    kernelVersion = config.boot.kernelPackages.kernel.version;
    initrd = config.system.build.initialRamdisk.drvPath;
    systemd = config.systemd.package.drvPath;
    kernelParams = config.boot.kernelParams;
    kernelModules = config.boot.kernelModules;
    nixosRelease = config.system.nixos.release;
    inherit (config.system.switch) inhibitors;
  };
}
