# Install the raid1-disks layout with disko onto two blank disks, boot the
# result in BIOS or UEFI mode, and check both arrays came up at their levels.
# Like nixos-anywhere, the installer runs the newest kernel.
{
  self,
  pkgs,
  nixpkgs,
  disko,
  efi,
  rootLevel ? 1,
}:
let
  diskoLib = import "${disko}/lib" {
    inherit (pkgs) lib;
    makeTest = import "${nixpkgs}/nixos/tests/make-test-python.nix";
    eval-config = import "${nixpkgs}/nixos/lib/eval-config.nix";
    qemu-common = import "${nixpkgs}/nixos/lib/qemu-common.nix";
  };
in
diskoLib.testLib.makeDiskoTest {
  inherit pkgs efi;
  name = "raid1-disks-${if rootLevel == 0 then "raid0-" else ""}${if efi then "uefi" else "bios"}";
  disko-config = import ../../modules/raid1-layout.nix {
    disks = [
      "/dev/disk/by-id/disk-a"
      "/dev/disk/by-id/disk-b"
    ];
    inherit rootLevel;
  };
  extraInstallerConfig.boot.kernelPackages = pkgs.linuxPackages_latest;
  extraSystemConfig = {
    imports = [ self.nixosModules.raid1-disks ];
    # The harness sets these per firmware mode; the module installs for both
    # in either mode, which is what this test checks.
    boot.loader.grub.efiSupport = pkgs.lib.mkForce true;
    boot.loader.grub.efiInstallAsRemovable = pkgs.lib.mkForce true;
    # The test harness swaps in its own device names.
    ethpandaops.raid1.disks = [
      "/dev/disk/by-id/disk-a"
      "/dev/disk/by-id/disk-b"
    ];
    ethpandaops.raid1.rootLevel = rootLevel;
  };
  extraTestScript = ''
    machine.succeed("test -b /dev/md/root")
    machine.succeed("test -b /dev/md/esp")
    machine.succeed("mountpoint /boot")
    # The ESP is a two-disk mirror whatever the root's level.
    machine.succeed("test \"$(cat /sys/block/$(basename $(readlink -f /dev/md/esp))/md/level)\" = raid1")
    machine.succeed("grep -A1 '^md' /proc/mdstat | grep -q '\\[UU\\]'")
    machine.succeed("test \"$(cat /sys/block/$(basename $(readlink -f /dev/md/root))/md/level)\" = raid${toString rootLevel}")
    machine.succeed("findmnt -n -o SOURCE / | grep -q '^/dev/md'")
    # mdadm alerts reach nixhost-notify. mdadm uses the first PROGRAM line;
    # the test harness adds one of its own after ours.
    machine.succeed("test \"$(awk '/^PROGRAM/ {print $2; exit}' /etc/mdadm.conf)\" = /run/current-system/sw/bin/nixhost-mdadm-event")
    machine.succeed("test -x /run/current-system/sw/bin/nixhost-mdadm-event")
    machine.succeed("mdadm --monitor --scan --oneshot --test")
    machine.wait_until_succeeds("journalctl -t nixhost-notify | grep -q 'RAID alert test: mdadm: TestMessage on /dev/md'")
    # Events that need someone are sent, at their severity.
    machine.succeed(
        "nixhost-mdadm-event Fail /dev/md/esp /dev/vdz2",
        "nixhost-mdadm-event RebuildFinished /dev/md/root ' mismatches found: 128 (on raid level 1)'",
    )
    machine.wait_until_succeeds("journalctl -t nixhost-notify | grep -q 'critical: RAID member failed: mdadm: Fail on /dev/md/esp (/dev/vdz2)'")
    machine.wait_until_succeeds("journalctl -t nixhost-notify | grep -q 'warning: RAID check found mismatches: mdadm: RebuildFinished on /dev/md/root'")
    # Arrays appearing at boot, resyncs that start, progress and finish
    # cleanly, and spares that follow a failure aren't news.
    machine.succeed(
        "nixhost-mdadm-event NewArray /dev/md/root",
        "nixhost-mdadm-event RebuildStarted /dev/md/root",
        "nixhost-mdadm-event Rebuild40 /dev/md/root",
        "nixhost-mdadm-event RebuildFinished /dev/md/root",
        "nixhost-mdadm-event SpareActive /dev/md/esp /dev/vdz2",
        "nixhost-mdadm-event MoveSpare /dev/md/esp /dev/md/root",
        # journald takes logger's lines in after logger exits; once it has
        # this one, it has any notice logged before.
        "logger -t nixhost-notify marker-after-silent-events",
    )
    machine.wait_until_succeeds("journalctl -t nixhost-notify | grep -q marker-after-silent-events")
    machine.fail("journalctl -t nixhost-notify | grep -qE 'NewArray|RebuildStarted|Rebuild40|RebuildFinished on /dev/md/root$|SpareActive|MoveSpare'")
    # A member failing for real: mdadm's own monitor finds the ESP degraded
    # and sends it, naming the array by its kernel node (/dev/mdNNN), as a
    # monitor started with --scan does.
    machine.succeed(
        "m=$(basename $(readlink -f /dev/md/esp)); d=$(ls -d /sys/block/$m/md/dev-* | head -n1); mdadm /dev/md/esp --fail /dev/''${d##*/dev-}",
        "mdadm --monitor --scan --oneshot",
    )
    machine.wait_until_succeeds("journalctl -t nixhost-notify | grep -q \"critical: RAID array degraded: mdadm: DegradedArray on $(readlink -f /dev/md/esp)\"")
  '';
}
