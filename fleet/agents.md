## Shared rules (nixos-modules lib.mkFleet)

This block comes from nixos-modules at the revision flake.lock pins, and
`nix run .#fleet -- upgrade` rewrites it: change it there, not here. The
fleet's own rules follow it, numbered on from these.

**A commit that reaches a host's deploy branch changes a live machine
within a minute, as root.**

1. **Checks that pass without running are the main enemy.** Anything that
   can't evaluate, read or reach what it checks fails, loudly: it never
   passes, skips or only warns. A check that passes says what it saw. A
   loop over things to check counts them first and fails on none. A
   command's output is evidence only after its exit status says it ran.
   Every new check or test comes with the case where its input is missing
   or wrong, and that case has to fail.
2. **Never push a deploy branch, `rollout-state` or `testing-*` by hand.**
   The deploy workflow, the check workflow's deploy job, the promoter and
   `fleet install` (behind a person's go) move deploy branches. A deploy
   branch only fast-forwards: comin refuses a rewound one and the host stops
   updating. Never force-push master.
3. **No secret in git, ever.** Every `secrets.yaml` is sops-encrypted to
   the admins and its hosts, or holds only `REPLACE` placeholders
   (checks.secrets-plaintext fails on anything else). `install-files/` is
   gitignored; never `git add -f` there. A person types a secret at
   `fleet secrets`' hidden prompt, never into a chat, issue, log or command
   line.
4. **A write outside this checkout needs a person's go.** `fleet` stops
   with exit 4 and a token before each (a deploy key or secret on GitHub, an
   install). Show the person what it printed; run it again with
   `FLEET_CONFIRM=<token>` only once that person gives the token. Agents
   never set `FLEET_CONFIRM` themselves.
5. **Agents read; people write** to everything outside the repository:
   provider consoles, the tailnet's control server, Discord, GitHub
   settings, other repositories, clusters. kubectl is read-only (`get`,
   `describe`, `logs`).
6. **Write access to this repository is root on every host,** and every
   host can read the whole repository and its history through its deploy
   key: nothing that isn't this fleet's goes in, not even briefly.
7. **Nothing of this fleet goes into a public repository:** no host, pool,
   fleet or private repository names, addresses, MACs, serials or internal
   URLs, and no agent trailers. Run `fleet leak-check <checkout> [<title
   and body files>]` before every push there and every title, body or
   comment; a hit blocks it.
8. Keep each host's `system.stateVersion` as it was installed.
9. **Generated files are generated.** The workflows and this block come
   from `fleet upgrade`, pointed by fleet.nix; checks.workflows and
   checks.agents fail on a hand edit. Change fleet.nix and run it again.

### Where things are

- `fleet.nix`: the fleet (repository, environments and how each deploys,
  modules, admins, webhook names, tailnet, logs, CI), typed by nixos-modules.
- `clusters/<env>/cluster.nix`, `clusters/<env>/secrets.yaml` (its
  `admin-webhook`), `clusters/<env>/pools/<pool>.nix`: one environment.
- `clusters/<env>/hosts/<node>/`: one host: `default.nix`, `host.json`
  (`installed`, `ageRecipient`, `address`), `secrets.yaml`, `facter.json`.
- `modules/`: what this fleet's hosts run; `users.nix` and `keys/`: who logs in.

A host's configuration is nixos-modules' modules, then `modules/`,
`users.nix`, `clusters/<env>/cluster.nix`, its pool and the host: put a value
at the narrowest layer where it differs.

### Commands

```bash
nix run .#fleet -- help          # every command
nix run --inputs-from . nixos-modules#host-check   # what CI runs: every check, then each installed host's system
fleet eval-hosts                 # every host evaluates, one line each
fleet same-systems master        # does this change alter any host's system?
fleet placeholders               # REPLACE markers and TODO(live) facts left
fleet doctor [--live]            # is the fleet wired up
fleet status                     # the locked nixos-modules against master
```

### Adding a host

1. `fleet new-host <env> <node> --address <ip>`; fill its `REPLACE` markers.
2. A person: `fleet secrets host <config>`; then a pull request.
3. A person: `fleet install <config> --target root@<address>`, then
   `"installed": true` in its `host.json` in a pull request, and
   `fleet doctor --live`.

### How a change reaches a host

A commit lands on master through a pull request whose check passed. An
`auto` environment's installed hosts take it once check passes on master; a
`manual` one when a person dispatches the deploy workflow, once every host
of the environment before has it (`break-glass` skips that, and says so); a
`promoter` one node by node. comin on the host pulls its branch and
switches, and the health checks roll a bad deploy back and post to the
environment's admin webhook. The daily jobs land their commits the same way.
