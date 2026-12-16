# Paths relative to a system, paired with what the promoter can compare
# before building it. Taking just the names for reboot-detect stays lazy.
{ config, lib }:
{
  kernel = config.boot.kernelPackages.kernel.drvPath;
  initrd = config.system.build.initialRamdisk.drvPath;
  kernel-modules = config.system.modulesTree.drvPath;
  kernel-params = config.boot.kernelParams;
  systemd = config.systemd.package.drvPath;
}
// lib.optionalAttrs config.security.lockKernelModules {
  "etc/modules-load.d/nixos.conf" = config.boot.kernelModules;
}
// lib.optionalAttrs (config.security.audit.enable == "lock") {
  # The unit names the rules file. A locked rule set changes only at boot.
  "etc/systemd/system/audit-rules-nixos.service" =
    config.systemd.units."audit-rules-nixos.service".unit.drvPath;
}
