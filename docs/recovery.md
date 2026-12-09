# Recovery

Use this when a host needs a person at the machine: it won't boot, a disk
failed, its host key is gone, or the updater host has to be rebuilt. The
commands assume a fleet repository built with `lib.mkFleet` and its
`fleet` command, a host with `raid1-disks` or `digitalocean`, and GRUB,
which both use. None of these procedures runs in CI, so read each one
through before you need it.

A bad deploy usually needs none of this. The health check rolls a running
host back to its last good system by itself, and with
`ethpandaops.reboot.trial.enable` a reboot into a broken system comes back
on the confirmed one. What follows is for a host whose confirmed system
stopped booting, or whose trouble isn't its system.

## Get a shell on a host that won't boot

Accounts log in with SSH keys and have no password, so a console helps only
before stage 2 starts: GRUB's menu, and the initrd's emergency shell where
a host turns it on.

- **With a console** (the provider's KVM, or a droplet's Recovery
  Console): pick an older system from GRUB's menu
  ([below](#boot-an-older-system)).
- **With SSH in the initrd** (`boot.initrd.network.ssh`): a boot that
  stops before stage 2, such as a root array that won't assemble, answers
  SSH as root with the initrd's own host key.
- **Otherwise, the provider's rescue system**, which runs from RAM and
  leaves the disks alone:
  - Hetzner Robot: activate the rescue system for the server with your SSH
    key, then reset it. Log in as root.
  - DigitalOcean: power the droplet off, then under Settings, Recovery
    mode, choose Boot from Recovery ISO and power it on. The Recovery
    Console shows a root password; `ssh-import-id gh:<login>` there lets
    you log in with your key instead. The droplet's root is `/dev/vda2`
    (`/dev/vda1` is GRUB's BIOS boot partition), so mount it yourself
    rather than with the menu's option 1. Set Recovery mode back to Boot
    from Hard Drive before the last reboot.

`raid1-disks` arrays were made by a 6.19 or newer kernel, and an older one
rejects every member (`modules/raid1-disks.nix` says why). If the rescue
system's `uname -r` is older than 6.19, kexec into NixOS's installer from
there, which runs a newer kernel and has `nixos-enter`. Take a
nix-community/nixos-images release that has the installer:

```bash
curl -fsSL https://github.com/nix-community/nixos-images/releases/download/nixos-<release>/nixos-kexec-installer-noninteractive-x86_64-linux.tar.gz | tar -xzf - -C /root
/root/kexec/run
# a minute later: ssh root@<address>, with the key the rescue system took
```

## Boot an older system

From GRUB's menu: open **NixOS - All configurations** and pick the newest
system older than the broken one. GRUB keeps the last 10.

From a rescue shell, make an older system GRUB's default. On a
`raid1-disks` host, assemble the arrays first; `/proc/mdstat` names them,
as `/dev/md/root` and `/dev/md/esp` or as numbered devices:

```bash
mdadm --assemble --scan && cat /proc/mdstat
mount /dev/md/root /mnt && mount /dev/md/esp /mnt/boot   # a droplet: mount /dev/vda2 /mnt
mkdir -p /nix && mount --bind /mnt/nix /nix              # the system's store paths, where they expect to be
ls -l /nix/var/nix/profiles/                             # system-<N>-link, one per generation, with its date
old=/nix/var/nix/profiles/system-<N>-link
$old/sw/bin/nixos-enter --root /mnt --system $old -- $old/bin/switch-to-configuration boot
umount /nix && umount -R /mnt && reboot
```

Before the host comes back, land a revert of the bad change on master and
move the host's deploy branch to it with the deploy workflow or
`fleet deploy`. comin builds the branch's tip within a minute of boot. If
the tip is still the broken commit, comin switches to it again. A commit
that breaks only booting passes the health check, so it waits for the next
reboot.

## Replace a failed disk (raid1-disks)

With a RAID1 root, the host runs and boots from the remaining disk;
mdadm-events tells the admins the array is degraded. With `rootLevel = 0`,
one disk failing loses the root: swap it, then reinstall with
`fleet install`.

1. Find the failed member: `cat /proc/mdstat` and
   `sudo mdadm --detail /dev/md/root`, and note its serial
   (`ls -l /dev/disk/by-id/`). If md still lists it, fail and remove it
   from both arrays (`mdadm /dev/md/root --fail <part> --remove <part>`,
   then the same for `/dev/md/esp`).
2. Have the provider replace that disk. On Hetzner, that's a support
   request naming the failed disk's serial and saying the other stays.
3. Copy the survivor's partition table to the new disk, give it new GUIDs,
   and add its partitions to the arrays. Each disk's partition 2 belongs
   to the ESP and partition 3 to root; check with `lsblk` first:

   ```bash
   sgdisk --replicate=/dev/disk/by-id/<new> /dev/disk/by-id/<survivor>
   sgdisk --randomize-guids /dev/disk/by-id/<new>
   mdadm /dev/md/esp --add /dev/disk/by-id/<new>-part2
   mdadm /dev/md/root --add /dev/disk/by-id/<new>-part3
   ```

4. In the fleet repository, replace the old disk's path in
   `ethpandaops.raid1.disks` with the new one and deploy it. The switch
   installs GRUB to the new disk's BIOS boot partition; the ESP's copy
   comes with its array. Without this step, the new disk can't boot the
   host on its own.
5. Wait for the resync to finish (`/proc/mdstat`) before you touch the
   other disk.

## Replace a host key that's lost or leaked

`/etc/ssh/ssh_host_ed25519_key` is the host's sops identity. Its own
`secrets.yaml` and its environment's are encrypted to the age recipient
in its `host.json`.

If a copy was kept where the admins keep host keys, a reinstall puts it
back: copy it to `install-files/<config>/etc/ssh/` and run
`fleet install`, and nothing else changes. Otherwise make a new key:

1. In the host's `host.json`, set `"installed": false` and
   `"ageRecipient": null`, then run `fleet new-host <env> <node>`. For a
   host that's there already, it writes only a new key under
   `install-files/` and its recipient, and rewrites `.sops.yaml`.
2. `fleet secrets updatekeys` re-encrypts every secrets file to the new
   recipient and drops the old one. This needs an admin whose PGP key
   decrypts them.
3. If the key leaked, change every value those files hold: the old key
   still decrypts them from git history. `fleet secrets deploy-key
   <config>` makes a new deploy key (delete the old one on GitHub), and
   `fleet secrets set` replaces each other value.
4. Bring the host onto the new key:
   - **To reinstall:** merge, then `fleet install <config> --target
     root@<address>`. Give the host a fresh tailnet key, since its old
     node is gone. Then set `"installed": true` in a second pull request.
   - **To keep a running host:** set `"installed": true` again in the same
     pull request. Before it merges, copy the new key into
     `/etc/ssh/ssh_host_ed25519_key` on the host and restart sshd, so the
     host decrypts the re-encrypted files when the change deploys.
5. Admins drop the old key from their `known_hosts`.

## Rebuild the updater host

The updater host holds every GitHub App key its tasks push with. Rebuild it
as a new host with the same configuration:

1. A new machine. For a droplet, create one from a DigitalOcean image, as
   `modules/digitalocean.nix` describes.
2. A new host key, as [above](#replace-a-host-key-thats-lost-or-leaked),
   with `--address` for the new machine. `fleet secrets updatekeys`
   re-encrypts the App keys and the tasks' credentials to it.
3. If the old host may have been compromised, generate a new private key
   for each GitHub App in the App's settings and delete the old one. Then
   store the new keys with `fleet secrets set` and change the tasks'
   credentials as well.
4. Give it a fresh tailnet key, and point whatever checks or scrapes the
   host (the fleet's `externalChecks`) at the new address.
5. `fleet install`, then `"installed": true` in a pull request. Each task
   starts again on its next timer; a repository's hold file still holds its
   tasks.
