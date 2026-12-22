# fleet init <owner/repo>: writes a new fleet's repository: flake.nix on
# lib.mkFleet, fleet.nix with every value only the fleet knows left as
# REPLACE, users.nix, one cluster file per environment, modules/, AGENTS.md
# and README.md, then locks the flake. Run it at the root of an empty
# checkout of the new repository, from nixos-modules itself:
#
#   gh repo create <owner>/nixos-<name> --private --clone && cd nixos-<name>
#   nix run github:ethpandaops/nixos-modules#fleet -- init <owner>/nixos-<name>
#
# Writes only in this checkout and commits nothing. Until fleet.nix has no
# REPLACE left and the first host is added (`fleet new-host`), the flake
# refuses to evaluate and says what's missing: an unfilled skeleton never
# builds.
set -euo pipefail

# Exit 2: refused before writing anything.
refuse() {
  echo "$*" >&2
  exit 2
}
usage() {
  refuse "usage: fleet init <owner/repo>   (in an empty checkout of that repository)"
}
repo=${1:-}
[ "$#" = 1 ] || usage
[[ $repo =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || refuse "$repo: give the repository as owner/name"
repo_name=${repo#*/}
name=${repo_name#nixos-}
[[ $name =~ ^[a-z0-9][a-z0-9-]*$ ]] ||
  refuse "$repo: the fleet name ($name) has to be lower case letters, digits and dashes: rename the repository"

top=$(git rev-parse --show-toplevel 2>/dev/null) || refuse "run this in a checkout of $repo (gh repo clone $repo)"
cd "$top"
written=(flake.nix fleet.nix users.nix modules/default.nix clusters/staging/cluster.nix
  clusters/production/cluster.nix vulnix-whitelist.toml .gitignore AGENTS.md README.md)
for f in "${written[@]}" flake.lock clusters .github; do
  [ ! -e "$f" ] || refuse "$top/$f exists already: fleet init only starts an empty repository (an existing fleet moves over by hand: see nixos-modules' fleet/README.md)"
done
mkdir -p modules clusters/staging clusters/production

# The release nixos-modules is locked to; the nixos-release workflow
# proposes the next one.
nixpkgs_ref=${FLEET_NIXPKGS_REF:-@nixpkgsRef@}
cat >flake.nix <<EOF
{
  # The fleet is fleet.nix and clusters/; nixos-modules' lib.mkFleet builds
  # every host, the checks and the \`fleet\` command from them.
  description = "A NixOS fleet on nixos-modules (fleet.nix)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/$nixpkgs_ref";
    nixos-modules = {
      url = "github:ethpandaops/nixos-modules";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixos-modules,
    }:
    nixos-modules.lib.mkFleet {
      inherit self nixpkgs;
      root = ./.;
    };
}
EOF

cat >fleet.nix <<EOF
# This fleet, as nixos-modules' lib.mkFleet reads it. Every key is typed
# and documented in nixos-modules' lib/fleet/schema.nix; a misspelt key or a
# value still to fill in stops evaluation.
{
  layout = 1;
  repository = "$repo";
  # The fleet label on every metric series and log record.
  name = "$name";
  # env-node: clusters/<env>/hosts/<node> is configuration <env>-<node>.
  # node: it's <node>, unique across the fleet.
  naming = "env-node";

  # In rollout order. An enabled environment needs a host, a disabled one
  # none. With staging on, set production's deploy to "manual": a person
  # dispatches it once staging has the commit.
  environments = [
    {
      name = "staging";
      enable = false;
      deploy = "auto";
    }
    {
      name = "production";
      enable = true;
      deploy = "auto";
    }
  ];

  # nixos-modules' nixosModules every host imports: add static-network and
  # raid1-disks for bare metal, digitalocean for droplets, k3s,
  # reboot-interactive for a box people log in to.
  modules = [ "default" ];

  # comin's read-only deploy key: in each host's secrets.yaml.
  deployKey = "sops";

  # Who can decrypt every secrets file: GitHub login and PGP fingerprint.
  admins = [
    {
      login = "REPLACE";
      pgp = "REPLACE";
    }
  ];

  # The names each Discord webhook must have; \`fleet secrets\` and
  # \`fleet doctor\` refuse a webhook Discord names otherwise.
  webhooks = {
    ci = "$repo_name ci";
    admin = env: "$repo_name-\${env} admin";
  };

  # The tailnet the hosts join for their exporters, or null.
  tailnet = {
    loginServer = "REPLACE";
    tags = [ "REPLACE" ];
  };

  # Where each host ships its journal over OTLP, by target name, or null.
  # Each host is user <userPrefix><configuration> at each, its password
  # otlp-password-<target> in its secrets.yaml (otlp-password for default).
  # With a second target, banlist.logTarget names the one the ban list is
  # fetched with.
  logs = {
    default = {
      endpoint = "REPLACE";
      userPrefix = "REPLACE";
    };
  };

  # Where each host pushes its metrics with Prometheus remote write, by
  # target name, as for logs (remote-write-password-<target>), besides being
  # scraped over the tailnet.
  metrics = { };

  vulnix = true;

  # Checks of systems outside this repository (an ingress user, a scrape
  # entry) that \`fleet doctor\` and \`fleet install\`'s gate run.
  externalChecks = [ ];

  # More of this fleet's own words and patterns for \`fleet leak-check\`.
  leakCheck = { };

  ci = {
    # pr: the daily jobs open pull requests a person merges.
    mode = "pr";
    minAgeHours = 24;
    jobs = {
      updateNixpkgs = true;
      refreshKeys = true;
      bumpModules = true;
      cveScan = true;
      kernelSeries = false;
      nixosRelease = true;
    };
    kernelSeriesAutoMerge = false;
    # runs-on for jobs that build nothing, and for jobs that build a host.
    runners = {
      small = "REPLACE";
      large = "REPLACE";
    };
  };
}
EOF

cat >users.nix <<'EOF'
# Who can log in to every host (nixos-modules' ethpandaops.users). Pin each
# person's keys in keys/<login>.keys, from github.com/<login>.keys; the
# refresh-keys workflow keeps them current and never adds or removes a
# person. At least one account has sudo, or no host evaluates.
#
#   ethpandaops.users.someone = {
#     uid = 1001;
#     sudo = true;
#     keyFiles = [ ./keys/someone.keys ];
#     comment = "Why this account exists";
#   };
{
  ethpandaops.users = { };
}
EOF

cat >modules/default.nix <<'EOF'
# What every host of this fleet runs, whatever its environment, on top of
# nixos-modules. Values that differ between environments go in
# clusters/<env>/cluster.nix; one host's in its own directory.
{
  nixpkgs.hostPlatform = "x86_64-linux";
}
EOF

for env in staging production; do
  cat >"clusters/$env/cluster.nix" <<EOF
# What every host of $env shares that differs between environments: an
# endpoint, a version, a reboot window. Its hosts are in hosts/<node>/
# (\`fleet new-host $env <node>\`), its admin webhook in secrets.yaml.
{
  # The fleet ban list counts what it would block and drops nothing; enforce
  # it only after its numbers have been read.
  ethpandaops.banlist.mode = "shadow";
}
EOF
done

: >vulnix-whitelist.toml

cat >.gitignore <<'EOF'
# Host keys and anything else nixos-anywhere copies onto a host at install
# (fleet new-host, fleet install). Never commit them.
install-files/
# What fleet commands write while they run: gate results, records not yet
# pushed, locks.
logs/
result
result-*
EOF

cat >AGENTS.md <<EOF
# AGENTS.md: $repo_name

## This fleet

REPLACE: what this fleet is for, its hosts and who looks after them, and the
rules that are its own, numbered on from the shared ones above.
EOF

cat >README.md <<EOF
# $repo_name

REPLACE: one paragraph on what this fleet runs.

A NixOS fleet on nixos-modules' lib.mkFleet: \`fleet.nix\` says what it is,
\`clusters/<env>/hosts/<node>/\` holds each host, and \`nix run .#fleet --
help\` lists the commands. AGENTS.md has the rules.
EOF

git add --intent-to-add -- "${written[@]}"
nix flake lock || die "nix flake lock failed: the skeleton is written, lock it once nix can reach GitHub"
git add --intent-to-add -- flake.lock

cat <<EOF

$repo: a fleet skeleton, not committed.
Next (nixos-modules' fleet/README.md, Setting a fleet up):
  1. Fill every REPLACE in fleet.nix (fleet placeholders lists them), and add
     the people who log in to users.nix and keys/.
  2. fleet new-host production <node> --address <ip>: the first host, the
     workflows and .sops.yaml.
  3. The webhooks: "$repo_name ci" and "$repo_name-<env> admin" in Discord,
     then fleet secrets ci-webhook and fleet secrets webhook <env>.
  4. nix run --inputs-from . nixos-modules#host-check, commit, push; then fleet doctor.
EOF
