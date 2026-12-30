# nixos-modules

NixOS modules for ethPandaOps servers: hardened SSH access for a fixed list
of people, sops secrets, pull-based deploys with a health check that rolls
back, reboots that tell people first, and monitoring, drift checks and log
shipping over a tailnet. Every module is tested in a NixOS VM in CI.

## Use

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixos-modules = {
      url = "github:ethpandaops/nixos-modules";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
  outputs = { nixpkgs, nixos-modules, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        nixos-modules.nixosModules.default
        nixos-modules.nixosModules.static-network # bare metal with a static uplink
        nixos-modules.nixosModules.raid1-disks # two or more mirrored disks
        nixos-modules.nixosModules.reboot-interactive # a box people work on
        ./configuration.nix
      ];
    };
  };
}
```

On a DigitalOcean droplet, `digitalocean` takes the place of
`static-network` and `raid1-disks`.

`configuration.nix` sets values under `ethpandaops.*`. Read each module's
header comment and options for the details; the smallest complete example
is [tests/server.nix](tests/server.nix).

## Modules

| Module | What it does |
| --- | --- |
| `default` | `base`, `users`, `secrets`, `deploy`, `node-report` (off until a host sets `ethpandaops.kubernetes`), `reboot-detect`, `monitoring` and `banlist` (off until a host sets its mode): what every server gets |
| `base` | srvos's server profile plus key-only SSH for group `ssh-users` without agent forwarding, passwordless sudo for `wheel`, Nix GC, persistent journal, kernel and network hardening, `/dev/kvm` and the vhost devices for group `kvm` only, and the module lock (`ethpandaops.kernelModules`: collect what loads after boot, then lock) |
| `users` | `ethpandaops.users.<name>`: fixed UID, SSH keys, sudo, expiry, notify targets |
| `secrets` | sops-nix with the host's SSH ed25519 key as its age identity |
| `deploy` | comin pulls a deploy branch; after each deployment the health checks roll back to the last good system if the deploy broke the box. Checks are named and typed (`ethpandaops.checks.<name>`: a unit, an HTTP URL, this host's Kubernetes Node or pods, or a script), each health (decides rollbacks; built in: sshd, default route, firewall, DNS, git remote) or readiness (for a rollout to wait for; Kubernetes checks by default), and run at once; their results are in `/run/nixhost/checks/status.json` and `nixhost_check*`, refreshed every minute. `nixhost-boot-check` runs the health checks after every boot, without the rollback, and tells the admins when they still fail. Automatic rollbacks stop at the rollback breaker, which a kept rollback or a reverted trial trips (`nixhost-breaker status\|reset`), and never cross `ethpandaops.rollback.guard`. `ethpandaops.fingerprint` is what a rollout compares between commits to classify a change |
| `node-report` | annotates the host's own Kubernetes Node (`nixos.ethpandaops.io/*`) with its revision, boot revision, pending reboot, health, readiness, rollbacks, rollback breaker, this boot's trial and the host's own alarms, as the kubelet, for a staged rollout to read |
| `reboot-detect` | reports when the deployed system needs a reboot (kernel, initrd, modules, kernel parameters, systemd, or a system set to boot that isn't running yet), as `/run/reboot-required` for tools such as kured. With `ethpandaops.reboot.trial.enable`, reboots undo themselves: GRUB boots a new system once, as a trial, with the hardware watchdog and a deadline armed from the initrd on, and makes it the default only once `nixhost-boot-check` passes; a trial that hangs or fails comes back on the last confirmed system, and its reboot is held until a fix or `nixhost-boot retry`; while the rollback breaker is open a failing trial stays up instead (held). A system whose rollback guard differs boots without a trial, and so does one a `preArm` hook skips. A live switch that passes its health check and needs no reboot is confirmed too. Each boot's trial and check are in `/run/nixhost/boot/status.json` and `nixhost_boot_status`. Trials need /boot on a plain partition or md RAID1 metadata 1.0; elsewhere they're off and GRUB boots as usual |
| `reboot-interactive` | reboots in a nightly window when nobody is logged in, or at a deadline, with notices (a panda at each SSH login while one is pending, saying when, why and what it waits for) and `reboot-status`, `reboot-hold`, `reboot-at`, `reboot-now`; a new kernel series waits for an admin |
| `monitoring` | node-exporter and comin's exporter on the tailnet only; drift, SSH-login, kernel-protection, module-load and BPF metrics, the last two from its own audit rules with auditd keeping no file of its own (`monitoring.kernel.audit`, whether or not the journal is shipped); drives' SMART health on bare metal (smartd notices to the admins, `nixhost_smart_*` metrics, `monitoring.smart`); optional journal shipping over OTLP (`monitoring.logs.targets`), with each program a person who logged in starts, under their session's login uid, which a root shell can't change (`monitoring.logs.userCommands`, `monitoring.logs.loginuidImmutable`), and metric pushing with Prometheus remote write (`monitoring.metrics.targets`), each target by its own fluent-bit or vmagent so one that's down holds up none of the others, and a daily vulnix scan (`monitoring.vulnix`), less its triage (`monitoring.vulnix.triage`: false matches in packages as nixpkgs builds them, each a VEX not_affected justification with its evidence, pinned to the package version and expiring on a date) and the host's own whitelist; host labels (`ethpandaops.host`) |
| `banlist` | `ethpandaops.banlist`: pulls a signed fleet ban list every 30 s (by default from the endpoint of the host's one log target) and drops new connections from its sources, or only counts them in shadow mode; private, CGNAT, loopback and link-local sources (and an optional `allowFile`) are never blocked, and a list that's too wide, too large, stale, replayed or badly signed is refused |
| `k3s` | `ethpandaops.k3s`: k3s for either role from a package each cluster sets (node name, IPs, labels, taints, data dir, extra flags); a server that would start a new etcd cluster from an empty data dir refuses until a person creates its bootstrap file; scheduled etcd snapshots to S3-compatible storage with the endpoint and keys from sops, and one before a reboot into a new k3s minor; k3s version changes (and a server's unit and snapshot settings) wait for a reboot and are a rollback guard; graceful node shutdown with logind's delay to match; the `k3s`, `kubelet` and `node-ready` checks |
| `static-network` | a static, MAC-matched uplink with systemd-networkd, and a provider's recursive resolvers as its DNS servers (`resolvers = "hetzner"`); with `initrdSsh`, the same uplink and an sshd for the admins in the initrd, so a boot that stops before stage 2 can be looked at over SSH |
| `digitalocean` | a droplet installed with nixos-anywhere over one of DigitalOcean's own images: disko's layout on `/dev/vda` (a BIOS boot partition for GRUB, ext4 root), and both NICs from the droplet metadata, reached over link-local as cloud-init does, since DigitalOcean serves DHCP only to custom images. The public NIC gets IPv4, the anchor IP, IPv6, default routes and DNS; the VPC NIC its address and routes to other private networks; MACs are checked first, before `network-online.target`, and the unit is an outside health check. Nothing runs from user data or vendor data; the droplet's SSH keys log in only to `metadataKeysUser`, if set. Droplets have no hardware watchdog, so reboot trials run without one |
| `raid1-disks` | disko layout: mdadm RAID1 for the ESP and root on every listed disk (the root RAID0 with `rootLevel = 0`), GRUB on each, with `mdadm-events` |
| `mdadm-events` | mdadm's monitor events that need someone, to the admins: a failed member, a degraded or disappeared array (critical), missing spares and a resync or check that found mismatches (warning), and `mdadm --monitor --test`. Arrays appearing at boot, resync progress and a clean finish aren't sent. mdadm's daily reminder (`mdmonitor-oneshot`) sends each array that's still degraded again. With it comes the scrub (`ethpandaops.mdadm.scrub`): md's read-only check of every array with redundancy (RAID1, 4, 5, 6, 10; not RAID0), each once every 4 weeks, in a nightly window (01:00–07:00 UTC) that pauses a check at its end and resumes it in the next; at least `minSpeed` (50 MiB/s) while other I/O uses the disks, faster when they're idle. Degraded, read-only and busy arrays are left alone, and nothing is ever repaired. `nixhost-mdadm-scrub status` and `nixhost_md_scrub_*` metrics say when each array was last checked to the end and how many sectors differed |
| `microvm` | `ethpandaops.microvm.guests.<name>`: NixOS guests in Firecracker microVMs, each under Firecracker's jailer (the static musl build, with its seccomp filters) as a user of its own, in a unit with a closed device policy, a capability bounding set of what the jailer needs, and the guest's memory, CPU and task limits; nested virtualisation off on the host. Each guest gets a tmpfs root, its store as a read-only erofs image, an optional data disk, and a clean shutdown on stop (Ctrl+Alt+Del through the jailed API socket). Its network is a routed tap with a default-deny policy of its own: nothing reaches the host, egress only to its reviewed egress list out of the uplink (SNATed; never private, CGNAT, link-local or multicast ranges), with new-connection, open-connection and distinct-destination caps; only its published ports reach it (DNATed, so it sees each client's address); no IPv6; per-tap layer 2 anti-spoofing; forwarding on for the uplink and the taps alone. The rules' kernel modules are on the module lock's allowlist, and each guest is a readiness check, so it never rolls its host back |
| `updater` | `ethpandaops.updater`, for one dedicated host: jobs on timers against GitHub repositories, which hold no credential and push only through the pusher ([updater/](updater)), the one process with the GitHub App keys. Each task (`updater-<repository>-<task>`) runs as its repository's own user, fetches with a read token the pusher gives it, holds while the hold file is on the default branch, and runs its command at the default branch's tip, which calls `updater-push` for each ref it wants moved. The pusher answers only the deciders' group, tells the repository from the caller's uid and the task from its unit, and checks every update against the task's rules: its refs, the remote's ref unmoved, fast-forwards only outside the proposal prefix, deploy branches only to commits on the default branch with a system the host built, changed paths within the task's (except on state branches no host applies), and a flake.lock that keeps its inputs and their sources. Each of a task's refs is exactly one class (the default branch, a proposal, a deploy branch or a state branch), which decides its rules: evaluation fails for a ref in none or in two, and for a state branch or proposal prefix that could hold a branch hosts apply by default. Then it pushes with a token for that repository alone, or with `apply = false` answers what it would push. It also opens, updates and closes the pull request (or, where pull requests can't be opened, the issue) proposing a branch under the task's proposal prefix into the default branch (`updater-propose`), with a token for that repository's pull requests and issues that can also read its contents, as GitHub opens a pull request only for a token that can read its branch. A task's secrets (`credentials`) reach it as files systemd loads for its unit alone, each named by `<name>_FILE`; no task can read the files themselves. The daily jobs in `ci/` run as tasks ([below](#as-updater-tasks)), and so does the promoter ([below](#the-promoter-as-an-updater-task)). `updater_*` metrics: each task's outcome, last run, last success and how often its timer fires, the facts its command reports (`UPDATER_FACTS`: since when it has waited on what it can't resolve itself, such as a change it has ready or a blocked roll, since when a hold of its own has held it, and whether the upstream it follows passes its check), and the pusher's refusals |

Every box-side check writes `nixhost_*` metrics through node-exporter's
textfile collector; alert rules live with the scraper.

Log and remote write targets using basic auth require HTTPS. The ban list
requires it too, including when it takes its endpoint from a log target.
For a separately protected connection, set `allowInsecureHttp = true` on
each affected target or on `ethpandaops.banlist` itself. Keep passwords
and private keys in runtime files such as sops secrets. Each log target's
`metricsPort` defaults to a stable loopback port based on its name (2020
for `default`). Override it if two ports collide.

## Fleets

`lib.mkFleet` builds a whole fleet repository's flake from its `fleet.nix`
and `clusters/` directory: every host's configuration, the checks, thin
workflows pinned to this flake, a shared AGENTS.md block, and the `fleet`
command (new hosts, secrets, installs behind a gate, a doctor, records,
leak checks). A new fleet starts with
`nix run github:ethpandaops/nixos-modules#fleet -- init <owner>/nixos-<name>`.
[fleet/README.md](fleet/README.md) has the layout, the setup steps, moving
an existing fleet over, and the rule every check keeps.
[docs/recovery.md](docs/recovery.md) is for when a host needs a person:
it won't boot, a disk failed, its host key is gone, or the updater host
has to be rebuilt.

## Host repo CI

A host repo's workflows call the reusable ones here, pinned by commit:

| Workflow | What it does |
| --- | --- |
| `host-check.yaml` | the repo configures exactly the listed hosts, then `nix flake check`, then each installed host's system in a fleet repository, each evaluated in a process of its own |
| `host-deploy.yaml` | builds a host at a commit whose check passed and fast-forwards the branch comin pulls |
| `host-update-nixpkgs.yaml` | moves nixpkgs to the newest channel release at least a day old |
| `host-refresh-keys.yaml` | refreshes `keys/<login>.keys` from GitHub for the people already listed: a key gone from GitHub goes at once, a new one waits in a pull request for a person; with a webhook notice |
| `host-bump-modules.yaml` | moves `nixos-modules` to the newest master commit whose check passed and that is old enough |
| `host-promote.yaml` | one run of a fleet's staged rollout for one environment (below) |
| `host-cve-scan.yaml` | scans the hosts' systems with vulnix; takes a channel release at once when it fixes a critical CVE, and proposes whitelisting the critical CVEs that have evidence they don't apply, for a person to check |
| `host-kernel-series.yaml` | proposes moving the pinned kernel series once a newer one is at x.y.4 and has been in the channel 3 weeks; with `auto-merge`, lands it once its check passed |
| `host-nixos-release.yaml` | proposes moving to the next NixOS release two weeks after it's out, for a person to land after reading the release notes before the old one's support ends |
| `host-fleet-plan.yaml` | for a `lib.mkFleet` fleet: what each job acts on, from `fleet.nix`, and which hosts check on master deploys; every job that doesn't act says why |
| `host-fleet-deploy-plan.yaml` | for a `lib.mkFleet` fleet: the hosts of one environment a dispatched deploy may move, only at a commit whose check passed and that the environment before already runs |

```yaml
jobs:
  check:
    uses: ethpandaops/nixos-modules/.github/workflows/host-check.yaml@<commit>
    with:
      hosts: myhost
```

Each one runs its script from `ci/` at the `nixos-modules` commit the
caller's `flake.lock` pins (`nix run --inputs-from . nixos-modules#<script>`),
so the logic moves with the lock and the workflow pin only carries the job
wrapper; `GITHUB_TOKEN` can't edit workflow files, so pins move by hand. The
jobs run with the caller's token and permissions and get only the secrets the
caller passes; host-check, host-deploy and host-promote also narrow the token
to what they use (read-only for host-check), whatever the caller grants. Each
workflow's header has a caller example.

Deploying from master takes two paths, because the jobs that commit push
with `GITHUB_TOKEN`. That push starts no workflow, so they dispatch the
caller's `check.yaml`; and that check's completion fires no `workflow_run`
either (only `workflow_dispatch` and `repository_dispatch` start a run from
`GITHUB_TOKEN`). So:

- a commit pushed by a person deploys from a `deploy.yaml` on check's
  `workflow_run`, for `event == 'push'`;
- a dispatched check on master deploys itself: `check.yaml` has a second
  job that `needs: check` and calls `host-deploy.yaml` with `github.sha`.

Without the second job, daily updates pass check and never deploy.

The jobs that commit (update-nixpkgs, refresh-keys, bump-modules) take a
`mode`. `push`, the default, pushes to the branch, for a repo whose nodes
deploy any commit. `pr` opens or updates a pull request instead, for a repo
whose nodes deploy only commits signed by an allowed key: neither the bot's
commit nor GitHub's merge button carries one, so a person lands it as their
own signed commit (the pull request says how). host-deploy only
fast-forwards a branch to a commit that's already there, so it works either
way. With `push`, refresh-keys pushes only the keys gone from GitHub: a key
new on GitHub logs in as its person once it lands, so it waits for a person
in a proposal, as below (with `pr`, one pull request holds both); with
`--add push` it lands with the removals instead, for a caller that trusts
the listed accounts' GitHub keys as they are. The jobs
that only propose (cve-scan's whitelist, kernel-series, nixos-release, and
refresh-keys' new keys) push the change to a branch, start its check and
open a pull request in either mode; with `pr` it says how to land it signed,
and kernel-series' `auto-merge` needs `push`. Where the repo's Actions settings
don't "Allow GitHub Actions to create and approve pull requests", these
jobs, and `mode: pr`, open an issue instead, with the branch, its check and
how to land it. Callers grant `issues: write` for that.

Every job lands on the branch through check; none writes the branch comin
pulls, so a fleet's staged rollout takes their commits like any other. The
update jobs' commits carry trailers a rollout reads: `Update: nixpkgs`,
`kernel-series`, `nixos-release` or `vulnix-whitelist`, and on cve-scan's
fast path `Urgency: security` with a `Fixes: CVE-…` per CVE. Urgency may
shorten a rollout's waits but never skips its canaries or gates. Land a
proposal with its message intact (`git cherry-pick` keeps it; a squash or
reword loses the trailers).

### As updater tasks

The daily jobs (update-nixpkgs, bump-modules, refresh-keys, cve-scan,
kernel-series and nixos-release) also run as tasks of `nixosModules.updater`,
which sets `UPDATER_TASK`; without it they issue exactly the git and gh
commands they always have (`tests/fleet/test-jobs.sh` holds them to that).
A task holds no credential, so there:

- gh reads with a token the pusher gives, in gh's own environment alone;
- `mode: push` lands through `updater-push`, from the tip the run read,
  and dispatches nothing: the App's push starts check itself;
- a proposal is one branch per target under the task's `proposalPrefix`,
  such as `update/update-nixpkgs-<12 characters of the release>`, which
  the job creates once and never rewrites; `updater-propose` opens or
  updates its pull request (or issue), and the job's proposals for older
  targets are closed and their branches deleted;
- cve-scan's summary goes to `UPDATER_SUMMARY`, in the task's state
  directory; with `apply = false` every write answers dry-run and the job
  succeeds having changed nothing;
- bump-modules reports two facts for its task's metrics (`UPDATER_FACTS`):
  whether nixos-modules' newest completed check on master passed
  (`updater_upstream_check_ok`), and since when the fleet could have taken a
  newer nixos-modules than it has (`updater_waiting_since_timestamp_seconds`:
  the oldest commit after its locked one whose check passed, plus
  `--min-age-hours`; 0 when there's none or the run lands it). That time
  stays across every proposal that comes and goes, and with `apply = false`
  too, since it reads the fleet's own lock.

The task's policy has to allow what the job writes: `refs` with the default
branch for `mode: push` and the proposal prefix for proposals, and `paths`
for its files (`flake.lock`, `keys/*.keys`, the whitelist, the `.nix` files
that pin the kernel). refresh-keys takes its webhook as the task's
credential `WEBHOOK` (`credentials.WEBHOOK = "/run/secrets/…"`), which it
reads from `WEBHOOK_FILE`: a task's `environment` is in the Nix store, which
every user on the host can read, but a credential is a file systemd loads
for that task's unit alone.

Either way, a run can be replayed at the inputs it had: `UPDATER_NOW`
(epoch seconds) is the clock every cutoff and date is taken at, and
`UPDATER_PIN_NIXPKGS` (update-nixpkgs, cve-scan) and `UPDATER_PIN_MODULES`
(bump-modules) the upstream revision to take instead of looking for one,
once GitHub says it's on the channel or default branch.

A flake below the repository's root that takes the root as a relative path
input repeats the root's pins in its own lock. update-nixpkgs, bump-modules
and nixos-release move that lock in the same commit, so the task's `paths`
need it too.

`update-inputs` is a task's job only: it updates every input of the
repository's flake (`nix flake update`) and proposes the new `flake.lock`
against the default branch, one branch per lock
(`update/update-inputs-<12 characters of the lock's blob id>`), with a link
to each input's upstream changes. The merge button lands it once check
passes, or with `--mode pr` a person's own signed commit, as the pull
request then says. A run that proposes another lock closes the older
proposals and deletes their branches, and one with every input current
closes them all.
Its task needs only the proposal prefix in `refs` and `flake.lock` in
`paths`; the pusher refuses a lock that adds or removes a node, as when an
input's own inputs change upstream, which leaves that update to a person.
A task runs the host's own copy, at this module's revision, on whichever
repository it governs:

```nix
tasks.update-inputs = {
  command = [ (lib.getExe config.ethpandaops.updater.jobs.update-inputs) ];
  schedule = "Mon 03:23";
  refs = [ "refs/heads/update/*" ];
  proposalPrefix = "refs/heads/update/";
  paths = [ "flake.lock" ];
};
```

`land-updates` is a task's job only too, for a repository whose daily jobs
run with `--mode pr`: it lands the lock-file proposals of the jobs it's given
once the workflows it's given have passed on them and no other failed, by
fast-forwarding the default branch to that very commit. (`--mode push` lands
an update before its check has run.) A proposal that changes anything but
`flake.lock` files, or that somebody added a commit to, stays for a person.
So does a target whose pull request a person closed, also after its job
proposed it again. One the default branch has moved past is closed for its
job to propose again:

```nix
tasks.land-updates = {
  command = [ (lib.getExe config.ethpandaops.updater.jobs.land-updates) "--jobs" "update-nixpkgs" "--workflows" "check.yaml" ];
  schedule = "*:0/15";
  refs = [ "refs/heads/master" "refs/heads/update/*" ];
  proposalPrefix = "refs/heads/update/";
  paths = [ "flake.lock" ];
};
```

In a fleet repository, bump-modules proposes instead of landing, in either
place, when the new nixos-modules changes what `lib.mkFleet` generates
(`checks.workflows` or `checks.agents` would fail): a job can't push
workflow files, so a person runs `nix run .#fleet -- upgrade` on the
proposal's branch and merges it.

A `lib.mkFleet` fleet's deploys from master run as a task too. In GitHub
Actions, check's `deploy` job moves each installed host of an `auto`
environment once check passes on a master push; nothing starts a task on a
push, so `fleet-deploy-auto` looks every few minutes instead. It takes the
newest commit on the default branch's first-parent history (the last 30)
whose `check.yaml` run passed, and runs host-deploy for each of that
commit's `autoTargets`: a tip whose check is still running or failed
doesn't hold back an older commit that passed, even when the tip doesn't
evaluate (only the commit that deploys is evaluated), and a branch that has
the commit already stays as it is. There host-deploy fetches and pushes
nothing: it checks the commit out, builds the host's system there, and asks
`updater-push` to fast-forward the branch from where the run read it, with
`--toplevel` the system it built. A refusal fails the run, with no second
try. (Without `UPDATER_TASK` host-deploy issues the git commands it always
has, which `tests/fleet/test-jobs.sh` holds it to.) Every host is tried,
and the run fails if one failed; it deploys nothing and fails when that
commit's `fleet.nix` names another repository than the task's, or when GitHub's
answer about a commit's runs can't be had or doesn't parse. It holds no
write credential itself.

```nix
ethpandaops.updater.repositories.fleet-a.tasks.deploy =
  let
    # The deploy branches of the auto environments' installed hosts. The
    # pusher creates none: `fleet install` sets each first.
    branches = [
      "refs/heads/deploy/alpha"
      "refs/heads/deploy/bravo"
    ];
  in
  {
    schedule = "*:0/5";
    command = [ "nix" "run" "--inputs-from" "." "nixos-modules#fleet-deploy-auto" ];
    refs = branches;
    deployRefs = branches;
  };
```

While check's `deploy` job still runs in GitHub Actions, the two may both
move a branch; each only fast-forwards to a commit whose check passed, and
a run refused because the other got there first finds the branch has the
commit on its next look. Outside the updater, `fleet-deploy-auto` reads with
gh's own token and host-deploy pushes with git, as in GitHub Actions; it
checks the commit out either way, so run it in a checkout of its own.

### Self-hosted runners

Every host workflow takes `runs-on`, `ubuntu-latest` unless the caller sets
it: a label, or JSON for a list of labels or a runner group, such as
`{"group": "my-hosts", "labels": ["my-hosts"]}`. With the group named, no
runner outside it takes the job, whatever its labels. This repo's own check
stays on GitHub-hosted runners.

A job holds the caller's token, and where a repository has no branch rules
(a private one on GitHub Free) a job with `contents: write` can push any
branch, the one comin pulls included: whoever controls the runner is root on
the hosts. So a host repo's self-hosted runners:

- run one job each and are gone: a fresh VM or pod per job (an ephemeral or
  just-in-time runner). A runner that stays keeps what a job left on it, a
  backdoor say, and reads the next job's token; install-nix-action writes
  the token into `/etc/nix/nix.conf`.
- sit in a runner group only the host repos may use, with public
  repositories not allowed: a public repo's pull request from a fork runs
  anyone's code on every runner the repo can use.
- never run a fork's pull request: keep "Allow forking" or "Run workflows
  from fork pull requests" off in the host repos' settings. An `if` in the
  caller can't do it, since a fork's pull request runs the workflow as the
  fork changed it.
- are x86_64-linux with git, plus systemd, curl, xz, python3 and
  passwordless sudo for install-nix-action's multi-user install with the
  build sandbox; on a runner that has Nix, it leaves that Nix alone. No job
  here needs KVM or Docker: the VM tests are this repo's own check.

Caching works as it does on GitHub-hosted runners: `actions/cache`
(cve-scan's NVD feeds) is GitHub's service, and each job's Nix store starts
empty and substitutes from cache.nixos.org. Give the runners no store that
outlives a job and no signing key for a binary cache the hosts trust: the
first lets one job reach the next, the second reaches the hosts.

A lib.mkFleet fleet can run its check where it wouldn't run a job that
writes, such as a pool other repositories share: `ci.runners.check` is
`runs-on` for check.yaml's `check` job alone, `ci.runners.large` unless set.
That job reads and holds no secret, and only its verdict reaches a job that
writes, so a runner there can pass a commit that should fail but can't push
one. check.yaml holds its `plan` and `deploy` jobs only for a fleet with an
`auto` environment, the only one they deploy.

The runners decide who can take over a job; what a job can do is its
token's. With `ethpandaops.deploy.allowedSignersFile` (SSH keys) or
`gpgPublicKeyFiles` (GPG keys) the hosts deploy only commits signed by a
listed key, which no runner holds, and with `mode: pr`, a job that pushes
the deploy branch still deploys nothing a person didn't sign. Without
either, write access, the runners' included, is root on the hosts; and so
it is with GitHub's own GPG key (`https://github.com/web-flow.gpg`) listed,
which signs what GitHub commits for anyone with write access: its merge
button's commits, and those a job's token makes through its API.

## Staged rollouts

A fleet of Kubernetes nodes rolls a commit one node at a time instead of
moving one `deploy` branch for all: environment by environment (staging, then
production), canaries first, then groups in order, with `last` groups at the
end. With `batch`, a change that reboots nothing moves several hosts of one
wave at once, after that wave's first host soaked, never while a host in
flight reports failed health, and never two hosts carrying pods of one
Deployment, StatefulSet or PodDisruptionBudget; a
reboot always moves alone, as kured would reboot a host whose new boot is
staged even after the roll halts. Each host pulls its own `deploy/<host>`
branch, and the promoter (`rollout/promoter`, run by `host-promote.yaml`)
is the only writer of those branches and of `rollout-state`, where it keeps
what it did. A run that
finds its environment's `rollout-state` changed since it read it (another
run of the same environment, by hand or on a second runner) stops without
pushing. It reads each host's state from the annotations `node-report`
writes on its Node, so every host sets `ethpandaops.kubernetes`. It never
writes to a cluster: comin applies the commit, and kured drains and reboots.
A run that moves anything (`--apply`) needs a webhook for its notices
(`ROLLOUT_DISCORD_WEBHOOK`, host-promote's `discord-webhook`) and refuses to
start without one; `ROLLOUT_RUN_URL` gives the notices a link to the run's
log where it isn't a GitHub Actions run. When the source branch's newest
commit failed its check only because the runner of each job that didn't
succeed stopped answering (no step failed, and one never finished), a notice
says so, once per attempt, with the `gh run rerun <run> --failed` command for
a person to run: GitHub lost the runner, or the job ran it out of memory, so
from the second attempt on it asks for the job's memory to be checked first.
The promoter only reads GitHub.

- **Where a host stands:** `ethpandaops.rollout.{group,canary,lead}` and
  `ethpandaops.host.environment`. The fleet's flake exports
  `rolloutPlan = nixos-modules.lib.rolloutPlan { hosts = self.nixosConfigurations; groups = [ … ]; last = [ … ]; }`
  ([lib/rollout-plan.nix](lib/rollout-plan.nix) lists every setting: change
  classes, soaks, promotion windows, kured's timings, the alarms gate).
- **When a host moves:** the target is on the source branch and its check
  passed; when the hosts set `allowedSignersFile` or `gpgPublicKeyFiles`,
  every commit up to it is signed by a listed key (without either, write
  access is the trust line). The host's readiness checks pass, no
  PodDisruptionBudget blocks its drain, its workloads are ready, nothing in
  the cluster is worse than when the roll started, and, with `alarms`, the
  host's own recent report lists none of the alarms of the kinds listed
  (below). Health and readiness are unknown if the last checks belong
  to another system or revision or are over five minutes old.
  The host tells the promoter about itself on its Node; nothing
  outside the cluster is asked. A canary one of these blocks waits for it;
  any other host is deferred behind the rest of the roll.
- **Reboot checks** include the kernel module tree and the audit service
  when its rules are locked. Even a custom class list applies the reboot
  gate when these inputs change. From a fingerprint without them, the
  kernel, initrd, systemd, kernel parameters and modules it has decide, and
  a host with locked audit rules takes the gate.
- **When it's done:** it reports the target from its current boot (trusted
  only when the annotations' boot ID and kernel match what the kubelet
  reports), healthy, ready, no reboot pending or held, its trial boot
  confirmed, and still none of those alarms; then a canary soaks for its
  change class. Every moved host stays watched until the environment
  converges.
- **Hosts a person moved:** a host whose deploy branch is at the target, or
  past it, that the roll didn't move there is adopted: watched from then on
  as a host the promoter moved, on the commit its branch has, with the class
  of the change from the commit the environment last converged on (a reboot
  when there's none), and settled at once when it already runs that commit.
  The environment converges only once every such host has settled, the
  promoter never pushes a branch back, and a later environment's host whose
  branch already has a commit doesn't count toward the class it's staged
  with.
- **One control-plane node at a time:** a node with the
  `node-role.kubernetes.io/control-plane` label doesn't take a change that
  needs a reboot while another one isn't Ready or is rebooting. That holds
  for hosts on a bad commit too, and for a node that was down when the roll
  started. Of the hosts on a bad commit, the node that is down moves first.
- **What stops it:** among others, a rollback or trial revert, a host past its
  time budget in a state (deploy, kured's lock, drain, boot, readiness), a
  failed readiness check, a health check failing with the rollback breaker
  open, the cluster staying worse than when the roll started, a target that
  fails provenance or doesn't evaluate, and a `testing-*` branch. A cluster
  API that doesn't answer (a single server rebooting) counts as the host in
  flight not being back: it waits on the budget of the state the host was
  last seen in, then halts. A person resumes, abandons the target, or lands
  a fix; `rollout/hold` on the source branch pauses it. A halt posts again
  every `budgets.repost` minutes (240) until a person acts, and so does a
  wait past `waitNotice` while it lasts.
- **What fails a run without moving anything:** a cluster API that doesn't
  answer with no host in flight, and an environment whose installed hosts in
  the plan have none of their deploy branches on the remote (the wrong
  remote, the branches deleted, a token that can't read them), and a
  `lib.mkFleet` host that's installed (its `host.json`; `fleet install`
  pushes the branch first) without its deploy branch, which converging would
  otherwise skip. One that isn't installed yet has no branch to look for.
- **Between environments:** a later one takes a commit only after the one
  before converged on it and its promote soak passed for the worst class
  across both; a commit that brings it a change the one before didn't
  try, such as a kernel parameter set for the later one alone, waits
  for `approve`, and so does every commit for an environment listed in
  `approveEvery`. Before each host it moves, the later one
  looks at the one before again: while that has halted, or has a host that
  isn't well on the commit, nothing more moves to it, and the hosts in
  flight stay watched. A commit the one before gave up on (a person
  abandoned it, or a newer one replaced it after a halt) is taken only as
  part of a later commit it converged on. A caller whose run of the
  environment before failed gives the later one `--no-new-target`: it takes
  no other commit, and doesn't start moving hosts to one it had taken.
  `--hold REASON` keeps one run from moving any host, for a caller that sees
  why not now, such as another cluster this one depends on restarting. Only a range of `Urgency:` commits with evidence (a
  nixpkgs-only security fix, or a revert that restores the last converged
  systems, signed where the hosts require it) shortens soaks or preempts a
  roll; commits that only add or remove `rollout/hold` don't count, so a
  revert made while the roll is paused still preempts it.

### The promoter as an updater task

The promoter also runs as a task of `nixosModules.updater`, which sets
`UPDATER_TASK`; without it, in GitHub Actions, it issues the same git
pushes and gh reads as before (`rollout/promoter/test_promote.py` holds it
to a recording). As a task it holds no credential, so:

- nothing fetches: it reads the branches as the run's own fetch left them;
- gh reads with the pusher's read token, in gh's own environment alone;
- a deploy branch moves through `updater-push`, from where the run read it,
  with `--toplevel` the system it built for that host at the target;
- `rollout-state` moves the same way, from the commit the write was built
  on. A refusal stops the run without pushing anything: it can't fetch to
  rebuild, and the next run starts from a fresh fetch. So run every
  environment of a fleet, in order, in one task, as the workflow's matrix
  does: its own runs never race, and a refusal means a run outside it,
  such as one by hand, wrote first. Create `rollout-state` once beforehand
  (any commit will do): the pusher creates no branch outside a proposal
  prefix;
- with the repository's `apply = false` every write answers dry-run, and the
  run succeeds having moved nothing and posted nothing;
- its notices say to ask for `resume`, `abandon` and `approve` with the
  request workflow, below, rather than the promote workflow;
- it reports two facts for the task's metrics (`UPDATER_FACTS`), the
  earliest of its environments, 0 for none: since when a roll has waited on
  what no budget or soak ends, source branch commits whose check hasn't
  passed (from when it first saw them), a host its blockers (a
  PodDisruptionBudget the drain would break, a readiness check, an alarm)
  keep from moving, however they change, or a commit that waits for a
  person's approval (`updater_waiting_since_timestamp_seconds`), and since
  when the hold file has held it (`updater_held_since_timestamp_seconds`).
  A halt fails the run instead, which the task's last success shows.

The webhook and kubeconfig are the task's credentials:

```nix
ethpandaops.updater.repositories.fleet-a.tasks.promote = {
  schedule = "*:0/10";
  # requests first, so a resume is in the state the runs read.
  command = [ "bash" "-c" ''
    promote() { nix run --inputs-from . nixos-modules#host-promote -- "$@"; }
    status=0
    promote requests --requesters ${requesters} \
      --context staging=staging --context production=production --apply || status=1
    promote --env staging --context staging --apply || status=1
    promote --env production --context production --apply || status=1
    exit $status
  '' ];
  refs = [ "refs/heads/deploy/*" "refs/heads/rollout-state" ];
  deployRefs = [ "refs/heads/deploy/*" ];
  stateRefs = [ "refs/heads/rollout-state" ];
  credentials = {
    ROLLOUT_DISCORD_WEBHOOK = config.sops.secrets.promoter-webhook.path;
    KUBECONFIG = config.sops.secrets.promoter-kubeconfig.path;
  };
  # kubectl takes the file's path in KUBECONFIG; %d is the unit's
  # credentials directory.
  environment.KUBECONFIG = "%d/KUBECONFIG";
};
```

`requesters` is a file of the GitHub logins that may ask, one per line (`#`
comments), from the updater host's own configuration, such as
`pkgs.writeText "requesters" "alice\nbob\n"`: never from the fleet
repository, which anyone who can push to it could change.

**Asking without GitHub Actions runners.** GitHub's "Run workflow" button
runs the promote workflow on a runner; with the promoter on the updater, a
person dispatches a request workflow instead, whose one job never runs, so
it needs no runner:

```yaml
# .github/workflows/request.yaml, on the default branch
name: request
run-name: ${{ inputs.environment }} ${{ inputs.action }}${{ inputs.commit && format(' {0}', inputs.commit) || '' }}
on:
  workflow_dispatch:
    inputs:
      environment: { type: choice, options: [staging, production] }
      action: { type: choice, options: [resume, abandon, approve] }
      commit: { description: "approve: the full commit id", type: string, default: "" }
permissions: {}
jobs:
  # The request is the run's name: the job never runs (dispatch is the
  # only event), so no runner is needed.
  request:
    if: github.event_name != 'workflow_dispatch'
    runs-on: ubuntu-latest
    steps:
      - run: "true"
```

`host-promote requests` lists that workflow's runs and acts on each once,
oldest first, through `--action`, naming who asked in the notice. It takes
a run only when it was dispatched on the default branch from that file
there, by a login in the requesters file who also triggered it, under
`--max-age-hours` (24) ago, with a run-name of exactly
`<environment> resume`, `<environment> abandon` or
`<environment> approve <full commit id>`. The run's id goes into the
environment's state in the same write as the action, so neither another
pass nor a rebuilt updater host acts on it twice; one it refuses gets one
notice saying who asked for what and why not, and its id goes into
`_requests.json` on the state branch. Each record keeps the last 200 ids,
and a run older than the window is never acted on, which bounds what a lost
record could replay. Runs on other branches, from other events or other
files are ignored. Without `--apply` it says what it would do. It runs with
a plain gh token too, outside the updater.

### Alarms

`node-report` writes what the host finds wrong with itself as
`nixos.ethpandaops.io/alarms`, each `kind[:detail]`
([modules/rollout/node-report.nix](modules/rollout/node-report.nix) lists
them): drift, a protection off, an unknown SSH key or BPF loader, lost audit
records, a failing drive, a degraded array, a full system disk, a failed
unit, a log or metric target's agent or the ban list down, and
`<kind>:stale` or `<kind>:check-failed` when what a kind is read from
stopped writing or failed. `rolloutPlan`'s
`alarms` lists the kinds a host must not report to move or settle. Gate on
what makes a move unsafe and a deploy can't fix, such as
`[ "smart" "raid-degraded" "disk-full" ]`: drift, a failed unit or logs down
are often what the next commit fixes, and the gate would hold that commit.
Leave those to alerting. With any kind listed, a report that's missing,
more than 15 minutes old or dated in the future blocks too. A canary waits,
as it does for anything that blocks it; other hosts are deferred behind the
rest of the roll.

Turn it on in two steps: bump nixos-modules with `alarms` empty and let
every environment converge, then list the kinds. Listed earlier, every host
waits for a report that only the roll it blocks would bring.

The kubelet writes the report with its own credential, which can patch only
its own Node. Anything else allowed to patch Nodes (kured's service account,
an admin) could write a clean report for another host. A
ValidatingAdmissionPolicy like this one keeps the annotations to each Node's
own kubelet:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: nixos-node-report
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["UPDATE"]
        resources: ["nodes", "nodes/status"]
  variables:
    - name: new
      expression: "object.metadata.?annotations.orValue({})"
    - name: old
      expression: "oldObject.metadata.?annotations.orValue({})"
  validations:
    - expression: >-
        request.userInfo.username == 'system:node:' + object.metadata.name ||
        (variables.new.all(k, !k.startsWith('nixos.ethpandaops.io/') || (k in variables.old && variables.old[k] == variables.new[k])) &&
         variables.old.all(k, !k.startsWith('nixos.ethpandaops.io/') || k in variables.new))
      message: only a Node's own kubelet may change its nixos.ethpandaops.io/ annotations
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: nixos-node-report
spec:
  policyName: nixos-node-report
  validationActions: [Deny]
```

## Change

Pull requests only: `master` needs a green `check`. It checks every flake
check, on pull requests and master alike, and builds only those whose exact
derivation hasn't passed before, on master or earlier on the same pull
request; one that failed always runs. Each VM test builds in a job of its
own, the rest (the example server, formatting, deadnix, statix and workflow lint)
together, so a change that touches nothing a check tests starts no build.
master's runs queue rather than pile up: of the commits that land while one
runs, only the newest is checked next. `nix flake check -L` runs them all
locally on x86_64-linux with KVM. An updater task opens a weekly pull
request that updates the flake inputs ([update-inputs](#as-updater-tasks)),
and no workflow here writes to this repository. Hosts pick up a change when
their repo bumps its `nixos-modules` lock, which `host-bump-modules` does on
a schedule.
