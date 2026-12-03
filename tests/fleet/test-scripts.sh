#!/usr/bin/env bash
# shellcheck disable=SC2016 # stubs and scripts for other shells are single-quoted on purpose
# The commands that decide what CI deploys or passes, on made-up fleets with
# nix and gh stubbed: every input they can't read has to stop them.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"

# A fleet repository with an origin.
repo=$WORK/repo
git init -q --bare "$WORK/origin.git"
git init -q -b master "$repo"
echo '{ }' >"$repo/fleet.nix"
git -C "$repo" add fleet.nix
git -C "$repo" commit -q -m one
git -C "$repo" remote add origin "$WORK/origin.git"
git -C "$repo" push -q origin master
one=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" commit -q --allow-empty -m two
git -C "$repo" push -q origin master
two=$(git -C "$repo" rev-parse HEAD)
# staging's host has `one`, not `two`.
git -C "$repo" push -q origin "$one:refs/heads/deploy/staging-a"
cd "$repo" || exit 1

# nix answers from files; a missing file is an evaluation that failed.
stub nix '
case "$*" in
*"eval --json .#ci"*) cat "$STUB/ci.json" ;;
*"eval --raw .#fleet.repository"*) cat "$STUB/repository" ;;
*"eval --json .#nixosConfigurations --apply"*) cat "$STUB/hosts.json" ;;
*"eval --raw .#nixosConfigurations."*)
  h=${3#.#nixosConfigurations.}; h=${h%%.*}
  [ -e "$STUB/eval-fails.$h" ] && { echo "error: assertion failed for $h" >&2; exit 1; }
  echo "/nix/store/xxx-nixos-system-$h.drv" ;;
*) echo "nix stub: no answer for $*" >&2; exit 1 ;;
esac'
export STUB=$WORK/stub
mkdir -p "$STUB"
ci() { # <staging deploy> <production deploy> [staging installed hosts json]
  jq -n --arg s "$1" --arg p "$2" --argjson si "${3:-[\"staging-a\"]}" '{
    jobs: {updateNixpkgs: true, refreshKeys: true, bumpModules: true, cveScan: true, kernelSeries: false, nixosRelease: true},
    build: "staging-a production-a", keysHost: "production-a", vulnix: true, promoter: false, mode: "pr", minAgeHours: 24,
    autoTargets: [{host: "staging-a", branch: "deploy/staging-a"}],
    environments: [
      {name: "staging", enable: true, deploy: $s, hosts: ["staging-a"], installed: $si,
       targets: ($si | map({host: ., branch: "deploy/\(.)"}))},
      {name: "production", enable: true, deploy: $p, hosts: ["production-a"], installed: ["production-a"],
       targets: [{host: "production-a", branch: "deploy/production-a"}]},
      {name: "qa", enable: false, deploy: "auto", hosts: [], installed: [], targets: []}]}' >"$STUB/ci.json"
}
gh_runs() { stub gh "echo '$1'"; }
passed='[{"conclusion": "success", "status": "completed", "databaseId": 7, "event": "push"}]'

# ---------------------------------------------------------------- fleet-deploy-plan

case_ "manual: a commit staging has, whose check passed, goes to production"
ci auto manual
gh_runs "$passed"
expect_exit 0 fleet-deploy-plan --env production --sha "$one"
expect_out 'every staging host has' && expect_out '"host":"production-a"' && expect_out "^sha=$one$"

case_ "manual: a commit staging doesn't have yet is refused"
expect_exit 1 fleet-deploy-plan --env production --sha "$two"
expect_out "doesn't have $two" && expect_no_out '^targets='

case_ "manual: master's tip by default, which staging lacks here"
expect_exit 1 fleet-deploy-plan --env production && expect_out "doesn't have $two"

case_ "manual: when GitHub's API fails, its error body is no pass"
stub gh 'echo "{\"message\": \"API rate limit exceeded\", \"status\": \"403\"}"; exit 1'
expect_exit 1 fleet-deploy-plan --env production --sha "$one"
expect_out "couldn't read check's runs" && expect_no_out '^targets='

case_ "manual: no passed check run is refused, saying what there is"
gh_runs '[{"conclusion": "failure", "status": "completed", "databaseId": 8, "event": "push"}]'
expect_exit 1 fleet-deploy-plan --env production --sha "$one" && expect_out 'no passed check run.*push: failure'
gh_runs '[]'
expect_exit 1 fleet-deploy-plan --env production --sha "$one" && expect_out 'no passed check run.*none'

case_ "manual: an environment before it with nothing installed can't vouch for a commit"
ci auto manual '[]'
gh_runs "$passed"
expect_exit 1 fleet-deploy-plan --env production --sha "$one" && expect_out 'has no installed host'

case_ "manual: a deploy branch that can't be fetched stops it"
ci auto manual
git push -q origin --delete deploy/staging-a
expect_exit 1 fleet-deploy-plan --env production --sha "$one" && expect_out "can't fetch staging-a"
git push -q origin "$one:refs/heads/deploy/staging-a"

case_ "an option without its value is a usage error, not a loop"
expect_exit 2 timeout 20 fleet-deploy-plan --env && expect_out 'usage'
expect_exit 2 timeout 20 fleet-deploy-plan --env production --sha && expect_out 'usage'
expect_exit 2 timeout 20 fleet-install a --target && expect_out 'usage'

case_ "a commit that isn't on master is refused, break-glass or not"
git switch -q -c side
git commit -q --allow-empty -m side
side=$(git rev-parse HEAD)
git push -q origin side
git switch -q master
expect_exit 1 fleet-deploy-plan --env production --sha "$side" --break-glass && expect_out "isn't on master"

case_ "break-glass skips the check and staging, and says so"
stub gh 'echo "gh must not be asked" >&2; exit 1'
expect_exit 0 fleet-deploy-plan --env production --sha "$two" --break-glass
expect_out 'BREAK-GLASS' && expect_out '"host":"production-a"'

case_ "an auto environment by hand needs a passed check, not the one before"
ci auto auto
gh_runs "$passed"
expect_exit 0 fleet-deploy-plan --env production --sha "$two" && expect_no_out 'every staging host'

case_ "an environment that's off, missing or the promoter's is refused"
expect_exit 1 fleet-deploy-plan --env qa && expect_out 'is off'
expect_exit 1 fleet-deploy-plan --env nowhere && expect_out 'no environment nowhere'
ci auto promoter
expect_exit 1 fleet-deploy-plan --env production && expect_out 'promoter'

case_ "a fleet that doesn't evaluate plans nothing and fails"
rm -f "$STUB/ci.json"
expect_exit 1 fleet-deploy-plan --env production && expect_out "doesn't evaluate" && expect_no_out '^targets='

# ---------------------------------------------------------------- fleet-plan

case_ "fleet-plan: a fleet.nix naming another repository fails"
ci auto manual
echo -n example/nixos-other >"$STUB/repository"
expect_exit 1 env GITHUB_REPOSITORY=example/nixos-this fleet-plan && expect_out 'fleet.nix says repository'

case_ "fleet-plan: in its own repository, each job acts or says why not"
echo -n example/nixos-this >"$STUB/repository"
expect_exit 0 env GITHUB_REPOSITORY=example/nixos-this fleet-plan
expect_out '"updateNixpkgs":true' && expect_out 'kernelSeries: \*\*off\*\*' && expect_out '"autoTargets":\[\{"host":"staging-a"'

case_ "fleet-plan: with nothing installed, the building jobs don't act, and say so"
jq '.build = "" | .keysHost = ""' "$STUB/ci.json" >"$STUB/x" && mv "$STUB/x" "$STUB/ci.json"
expect_exit 0 env GITHUB_REPOSITORY=example/nixos-this fleet-plan
expect_out '"act":\{"updateNixpkgs":false,"refreshKeys":false,"bumpModules":false,"cveScan":false' && expect_out 'no installed host yet'

case_ "fleet-plan: the promoter acts on its schedule only with an installed host in a promoter environment, and only if fleet.nix lets it"
ci auto manual
jq '.promoter = true | .promoterInstalled = true | .jobs.promote = true' "$STUB/ci.json" >"$STUB/x" && mv "$STUB/x" "$STUB/ci.json"
expect_exit 0 env GITHUB_REPOSITORY=example/nixos-this fleet-plan && expect_out '"promote":true'
jq '.promoterInstalled = false' "$STUB/ci.json" >"$STUB/x" && mv "$STUB/x" "$STUB/ci.json"
expect_exit 0 env GITHUB_REPOSITORY=example/nixos-this fleet-plan && expect_out '"promote":false' &&
  expect_out 'promote: \*\*nothing to act on\*\*: no installed host in a promoter'
jq '.promoterInstalled = true | .jobs.promote = false' "$STUB/ci.json" >"$STUB/x" && mv "$STUB/x" "$STUB/ci.json"
expect_exit 0 env GITHUB_REPOSITORY=example/nixos-this fleet-plan && expect_out '"promote":false' && expect_out 'promote: \*\*off\*\*'

case_ "fleet-plan: a fleet that doesn't evaluate fails"
rm -f "$STUB/ci.json"
expect_exit 1 env GITHUB_REPOSITORY=example/nixos-this fleet-plan

# ---------------------------------------------------------------- fleet eval-hosts

case_ "eval-hosts: every host evaluates"
echo '["a", "b"]' >"$STUB/hosts.json"
expect_exit 0 fleet-eval-hosts && expect_out '^ok +a ' && expect_out '2 hosts, all evaluate'

case_ "eval-hosts: one that doesn't fails the run, and the others are still listed"
touch "$STUB/eval-fails.a"
expect_exit 1 fleet-eval-hosts && expect_out '^FAILED +a' && expect_out '^ok +b '
rm -f "$STUB/eval-fails.a"

case_ "eval-hosts: no hosts at all is a failure, not a pass"
echo '[]' >"$STUB/hosts.json"
expect_exit 1 fleet-eval-hosts && expect_out 'no hosts to evaluate'

case_ "eval-hosts: a host list that can't be read is a failure"
rm -f "$STUB/hosts.json"
expect_exit 1 fleet-eval-hosts && expect_out "couldn't list the hosts"

case_ "eval-hosts: outside a fleet repository it refuses"
expect_exit 1 bash -c "cd '$WORK' && fleet-eval-hosts" && expect_out 'inside a fleet repository'

# ---------------------------------------------------------------- fleet leak-check

pub=$WORK/public
git init -q -b master "$pub"
echo "# a public module" >"$pub/README.md"
git -C "$pub" add README.md
git -C "$pub" commit -q -m init
git -C "$pub" update-ref refs/remotes/origin/master HEAD
cat >"$WORK/fleet.json" <<'JSON'
{"name": "blue", "repository": "example/nixos-blue", "repoName": "nixos-blue",
 "tailnet": {"loginServer": "https://login.internal.example.org", "tags": ["tag:x"]}, "logs": null,
 "leakCheck": {"terms": ["Project Orion"], "patterns": ["example/nixos-[a-z0-9-]+"], "allow": ["example/nixos-modules", "server"]}}
JSON
cat >"$WORK/inventory.json" <<'JSON'
{"staging-blue-007": {"name": "blue-007", "env": "staging"}}
JSON
mkdir -p "$repo/clusters/staging/hosts/blue-007"
cat >"$repo/clusters/staging/hosts/blue-007/default.nix" <<'NIX'
{
  ethpandaops.network.mac = "0a:1b:2c:3d:4e:5f";
  ethpandaops.network.ipv6.address = "2001:db8:42:7::2/64";
  ethpandaops.network.ipv6.secondary = "2001:db8::2/64";
  # Seven hextets and a "::" for the one zero hextet left.
  ethpandaops.network.ipv6.third = "2001:db8:43:9:1:2:3::/64";
  ethpandaops.raid1Disks.disks = [
    "/dev/disk/by-id/nvme-EXVENDOR_EXMODEL0420-00A00_XSN0TEST4242_1"
    "/dev/disk/by-id/nvme-eui.0123456789abcdef"
  ];
}
NIX
echo '{"hardware": {"disk": [{"serial": "FCT8SN42"}, {"serial": "Not Specified"}]}}' >"$repo/clusters/staging/hosts/blue-007/facter.json"
# A provider's published resolvers, as a host lists them, put together so
# this file holds no public address.
hz4a=$(printf "%s.%s.%s.%s" 185 12 64 1) hz4b=$(printf "%s.%s.%s.%s" 185 12 64 2)
hz6a=$(printf "%s:%s:%s::%s:%s" 2a01 4ff ff00 add 1) hz6b=$(printf "%s:%s:%s::%s:%s" 2a01 4ff ff00 add 2)
printf '{ networking.nameservers = [ "%s" "%s" "%s" "%s" ]; }\n' "$hz4a" "$hz4b" "$hz6a" "$hz6b" >"$repo/clusters/staging/hosts/blue-007/dns.nix"
mkdir -p "$repo/clusters/staging/pools"
echo '{ }' >"$repo/clusters/staging/pools/server.nix"
echo '{ }' >"$repo/clusters/staging/pools/gpu-orion.nix"
echo '{ }' >"$repo/clusters/staging/pools/server-storage.nix"
git add clusters && git commit -q -m hosts
export FLEET_FLEET=$WORK/fleet.json FLEET_INVENTORY=$WORK/inventory.json
leak() { # <file content> [commit message]
  git -C "$pub" reset -q --hard origin/master
  printf '%s\n' "$1" >"$pub/change.txt"
  git -C "$pub" add change.txt
  git -C "$pub" commit -q -m "${2:-a change}"
  fleet-leak-check "$pub"
}

case_ "leak-check: a change about nothing of the fleet's is clean"
expect_exit 0 leak "a generic option, tested on 192.0.2.10 and 10.0.0.1, like example/nixos-modules" && expect_out '^clean: 1 added lines, 1 commit'

case_ "leak-check: a host's name, the fleet's repository, a MAC from clusters/ each block"
expect_exit 1 leak "fixes blue-007's boot" && expect_out 'LEAK in lines added'
expect_exit 1 leak "as example/nixos-blue needs" && expect_out 'nixos-blue'
expect_exit 1 leak "the card 0a:1b:2c:3d:4e:5f" && expect_out 'LEAK'

case_ "leak-check: a drive's serial, model or EUI from its by-id name, a facter serial, a neighbour in a host's IPv6 /64 each block"
expect_exit 1 leak "swapped the drive XSN0TEST4242" && expect_out ':XSN0TEST4242'
expect_exit 1 leak "an EXMODEL0420 that failed" && expect_out ':EXMODEL0420'
expect_exit 1 leak "eui 0123456789abcdef" && expect_out ':0123456789abcdef'
expect_exit 1 leak "serial FCT8SN42 in smartctl" && expect_out ':FCT8SN42'
expect_exit 1 leak "its gateway 2001:db8:42:7::1" && expect_out ':2001:db8:42:7'
# The documentation prefix itself, another /64 and facter's filler words are clean.
expect_exit 0 leak "addresses from 2001:db8::/32, such as 2001:db8:42:8::1, where a serial is Not Specified" && expect_out '^clean'

case_ "leak-check: the resolvers a provider publishes are clean, even where clusters/ lists them; their neighbours still block"
expect_exit 0 leak "resolves through $hz4a, $hz4b, $hz6a and $hz6b" && expect_out '^clean'
expect_exit 0 leak "over IPv6 through $hz6a and $hz6b" && expect_out '^clean'
# The same two however they're written: expanded, with a /128, in capitals.
hz6full=$(printf "%s:%s:%s:0:0:0:%s:%s" 2a01 04ff ff00 0add 1)
expect_exit 0 leak "or as $hz6full, $hz6a/128 and ${hz6b^^}" && expect_out '^clean'
# Public neighbours, one the published pattern would match unanchored.
next4=$(printf "%s.%s.%s.%s" 185 12 64 3) longer4=$(printf "%s.%s.%s.%s" 185 12 64 10)
expect_exit 1 leak "seen from $next4" && expect_out ":$next4"
expect_exit 1 leak "seen from $longer4" && expect_out ":$longer4"
# The IPv6 resolvers' /64 still points at what clusters/ lists: only the two
# published addresses are clean.
next6=$(printf "%s:%s:%s::%s:%s" 2a01 4ff ff00 add 3)
expect_exit 1 leak "seen from $next6" && expect_out ":$next6"

case_ "leak-check: a host's IPv6 /64 blocks however it's spelled, and only that /64"
# The host's 2001:db8::2/64 is 2001:db8:0:0::/64, not 2001:db8::/32.
expect_exit 1 leak "it answers on 2001:db8::1" && expect_out ':2001:db8::1'
expect_exit 1 leak "or on 2001:0DB8:0000:0000:0000:0000:0000:0009" && expect_out ':2001:0DB8:0000'
expect_exit 1 leak "the host's net, 2001:db8:42:7::/64" && expect_out ':2001:db8:42:7::/64'
expect_exit 1 leak "its last 32 bits dotted, 2001:db8:42:7:0:0:192.0.2.1" && expect_out ':2001:db8:42:7:0:0:192.0.2.1'
expect_exit 1 leak "one zero hextet as ::, 2001:db8:42:7:1:2:3::" && expect_out ':2001:db8:42:7:1:2:3::'
expect_exit 1 leak "the host recorded that way, at 2001:db8:43:9::5" && expect_out ':2001:db8:43:9::5'
expect_exit 1 leak "or 2001:db8:42:7::1: a colon after it" && expect_out ':2001:db8:42:7::1:'
expect_exit 1 leak "addr:2001:db8:42:7::1, a colon before it" && expect_out ':2001:db8:42:7::1'
expect_exit 1 leak "2001:db8:42:7:::, a colon after a trailing ::" && expect_out ':2001:db8:42:7:::'
expect_exit 1 leak "on 2001:db8:42:7:0:0:0:1:443, all eight hextets and a port" && expect_out ':2001:db8:42:7:0:0:0:1:443'
expect_exit 0 leak "but 2001:db8:1::5, 2001:db8:42:8::1, 2001:db8:42:8:0:0:192.0.2.1 and ::1 are other networks" && expect_out '^clean'

case_ "leak-check: a public address, an endpoint, a term, a pattern, an agent trailer each block"
# A public address, put together so this file holds none.
public=$(printf "%s." 8 8 4 4); public=${public%.}
expect_exit 1 leak "seen from $public" && expect_out "$public"
expect_exit 1 leak "joins login.internal.example.org" && expect_out 'LEAK'
expect_exit 1 leak "for Project Orion" && expect_out 'LEAK'
expect_exit 1 leak "like example/nixos-otherfleet does" && expect_out 'nixos-otherfleet'
expect_exit 1 leak "generic" $'a change\n\nAgent-Thread-''ID: T-1' && expect_out 'commit messages'
expect_exit 1 leak "see https://agent.example.org/threads/T-""0123abcd-0000" && expect_out 'threads/T-0123abcd'

case_ "leak-check: the special-purpose ranges a deny list names are clean, a public neighbour still blocks"
expect_exit 0 leak "refuses 0.0.0.0/8, 192.0.0.0/24, 224.0.0.0/4 and 240.0.0.0/4" && expect_out '^clean'
expect_exit 0 leak "the anycast relays 192.31.196.7, 192.52.193.9, 192.88.99.2 and 192.175.48.1" && expect_out '^clean'
# Two public neighbours of allowed blocks, put together so this file holds none.
below=$(printf "%s.%s.%s.%s" 223 255 255 6)
between=$(printf "%s.%s.%s.%s" 192 0 1 5)
expect_exit 1 leak "seen from $below" && expect_out "$below"
expect_exit 1 leak "seen from $between" && expect_out "$between"

case_ "leak-check: a pool named by a word fleet.nix allows doesn't block prose; another pool, or a host on the same line, does"
expect_exit 0 leak "the loginServer of a server's resolvers" && expect_out '^clean'
expect_exit 1 leak "for the gpu-orion pool" && expect_out 'gpu-orion'
expect_exit 1 leak "a server like blue-007" && expect_out 'blue-007' && expect_no_out ':server'
expect_exit 1 leak "the server-storage pool" && expect_out ':server-storage'

case_ "leak-check: a pull request body given as a file is checked too"
echo "Ported from blue-007" >"$WORK/body.md"
git -C "$pub" reset -q --hard origin/master
expect_exit 1 fleet-leak-check "$pub" "$WORK/body.md" && expect_out "file $WORK/body.md"

case_ "leak-check: what it can't read is no clean result"
expect_exit 2 env FLEET_LEAK_BASE=origin/nowhere fleet-leak-check "$pub" && expect_no_out '^clean'
expect_exit 2 fleet-leak-check "$pub" "$WORK/missing.md" && expect_no_out '^clean'
# A pattern grep can't compile would otherwise match nothing, every time.
jq '.leakCheck.patterns += ["example/(nixos-"]' "$WORK/fleet.json" >"$WORK/fleet-bad-pattern.json"
FLEET_FLEET=$WORK/fleet-bad-pattern.json
expect_exit 2 leak "like example/nixos-otherfleet does" && expect_out 'leakCheck.patterns' && expect_no_out '^clean'
unset FLEET_FLEET FLEET_INVENTORY

# ---------------------------------------------------------------- fleet new-host

stub nix '
case "$*" in
"eval --json .#fleet") cat "$STUB/fleet.json" ;;
"eval --json .#inventory.staging-b") echo "{\"env\": \"staging\", \"name\": \"b\"}" ;;
"eval --json .#inventory.staging-e") echo "{\"env\": \"staging\", \"name\": \"e\"}" ;;
"eval --json .#inventory.staging-g") echo "{\"env\": \"staging\", \"name\": \"g\"}" ;;
"eval --json .#inventory.staging-i") echo "{\"env\": \"staging\", \"name\": \"i\"}" ;;
*) echo "nix stub: no answer for $*" >&2; exit 1 ;;
esac'
nh=$WORK/new-host
git init -q "$nh"
cd "$nh" || exit 1
echo '{ }' >fleet.nix
# staging is off, so new-host writes the host and stops before the
# generated files.
fleet_json() { # [nixosRelease json]
  jq -n --argjson r "${1:-\"26.11\"}" '{environments: [{name: "staging", enable: false, deploy: "auto"}],
    naming: "env-node", modules: ["default", "static-network"], deployKey: "sops", logs: null,
    tailnet: null, hosts: {staging: []}, nixosRelease: $r}' >"$STUB/fleet.json"
}

case_ "new-host: a new host's stateVersion is the locked nixpkgs's release"
fleet_json
expect_exit 0 fleet-new-host staging a --address 198.51.100.10
grep -qx '  system.stateVersion = "26.11";' clusters/staging/hosts/a/default.nix ||
  fail_case "default.nix: $(grep stateVersion clusters/staging/hosts/a/default.nix), want 26.11"

case_ "new-host --from: the copy gets the locked release, not the source host's"
mkdir -p clusters/staging/hosts/b
printf '# b: a host\n{\n  system.stateVersion = "25.11";\n}\n' >clusters/staging/hosts/b/default.nix
expect_exit 0 fleet-new-host staging c --from staging-b
grep -qx '  system.stateVersion = "26.11";' clusters/staging/hosts/c/default.nix ||
  fail_case "default.nix: $(grep stateVersion clusters/staging/hosts/c/default.nix), want 26.11"

case_ "new-host --from: a source whose stateVersion isn't in the template's form fails, and writes nothing"
mkdir -p clusters/staging/hosts/e
printf '# e: a host\n{\n  system = {\n    stateVersion = "25.11";\n  };\n}\n' >clusters/staging/hosts/e/default.nix
expect_exit 1 fleet-new-host staging f --from staging-e && expect_out 'stateVersion'
[ ! -e clusters/staging/hosts/f ] && [ ! -e install-files/staging-f ] || fail_case "it wrote host f anyway"
mkdir -p clusters/staging/hosts/g
printf '# g: a host\n{\n  system.stateVersion = lib.mkDefault "25.11";\n}\n' >clusters/staging/hosts/g/default.nix
expect_exit 1 fleet-new-host staging h --from staging-g && expect_out 'stateVersion'
[ ! -e clusters/staging/hosts/h ] && [ ! -e install-files/staging-h ] || fail_case "it wrote host h anyway"
# A comment naming the fleet's release isn't the line that sets it.
mkdir -p clusters/staging/hosts/i
printf '# i: a host\n{\n  # system.stateVersion = "26.11";\n  system = {\n    stateVersion = "25.11";\n  };\n}\n' >clusters/staging/hosts/i/default.nix
expect_exit 1 fleet-new-host staging j --from staging-i && expect_out 'stateVersion'
[ ! -e clusters/staging/hosts/j ] && [ ! -e install-files/staging-j ] || fail_case "it wrote host j anyway"

case_ "new-host --from: after a refusal, the same command goes through once the source is fixed"
printf '# i: a host\n{\n  system.stateVersion = "25.11";\n}\n' >clusters/staging/hosts/i/default.nix
expect_exit 0 fleet-new-host staging j --from staging-i
grep -qx '  system.stateVersion = "26.11";' clusters/staging/hosts/j/default.nix ||
  fail_case "default.nix: $(grep stateVersion clusters/staging/hosts/j/default.nix), want 26.11"

case_ "new-host: a fleet that doesn't say its release gets no host"
fleet_json null
expect_exit 1 fleet-new-host staging d && expect_out 'NixOS release'
[ ! -e clusters/staging/hosts/d ] && [ ! -e install-files/staging-d ] || fail_case "it wrote host d anyway"

# ---------------------------------------------------------------- fleet doctor

cd "$repo" || exit 1
cat >"$WORK/doctor-fleet.json" <<'JSON'
{"name": "blue", "repository": "example/nixos-blue", "repoName": "nixos-blue",
 "environments": [{"name": "production", "enable": true}]}
JSON
cat >"$WORK/doctor-inventory.json" <<'JSON'
{"blue-1": {"name": "blue-1", "env": "production", "installed": true, "address": "192.0.2.10",
  "deployKey": "file", "deployKeyFile": "/var/lib/comin/deploy_key", "deployBranch": "deploy/blue-1"}}
JSON
key=ssh-ed25519' AAAAC3NzaC1lZDI1NTE5AAAAIBlueOneKeyNotARealKeyAAAAAAAAAAAAAAAAAA'
stub gh 'case "$*" in *"/keys"*) cat "$STUB/keys.json" ;; *) echo "{}" ;; esac'
# The host answers ssh-keygen -y with its deploy key's public half, unless
# it can't be reached; anything else it's asked fails.
stub ssh 'case "$*" in *"ssh-keygen -y"*) [ -e "$STUB/host-down" ] && exit 255; cat "$STUB/host-pub" ;; *) exit 1 ;; esac'
echo "$key root@blue-1" >"$STUB/host-pub"
doctor() { env FLEET_FLEET="$WORK/doctor-fleet.json" FLEET_INVENTORY="$WORK/doctor-inventory.json" FLEET_SSH_USER=admin fleet-doctor "$@"; }

case_ "doctor: a deploy key that's a file on the host isn't passed in the github section without comparing it"
echo "[{\"title\": \"comin blue-1\", \"read_only\": true, \"key\": \"$key\"}]" >"$STUB/keys.json"
expect_exit nonzero doctor --only github && expect_no_out 'deploy-key-blue-1'

case_ "doctor --live: GitHub's comin <config> is the key the host holds"
expect_exit nonzero doctor --only live && expect_out 'PASS +deploy-key-blue-1' &&
  expect_out 'read-only "comin blue-1" is the key in /var/lib/comin/deploy_key on the host'

case_ "doctor --live: the host's key under another title, or a key that can write, fails"
echo "[{\"title\": \"comin on blue-1 (read-only)\", \"read_only\": true, \"key\": \"$key\"}]" >"$STUB/keys.json"
expect_exit nonzero doctor --only live && expect_out 'FAIL +blue +deploy-key-blue-1' && expect_out 'no read-only "comin blue-1"'
echo "[{\"title\": \"comin blue-1\", \"read_only\": false, \"key\": \"$key\"}]" >"$STUB/keys.json"
expect_exit nonzero doctor --only live && expect_out 'FAIL +blue +deploy-key-blue-1'

case_ "doctor --live: a host it can't read the key from is unread, not a pass"
echo "[{\"title\": \"comin blue-1\", \"read_only\": true, \"key\": \"$key\"}]" >"$STUB/keys.json"
touch "$STUB/host-down"
expect_exit nonzero doctor --only live && expect_out 'FAIL +blue +deploy-key-blue-1.*couldn.t read it' && expect_no_out 'PASS +deploy-key-blue-1'
rm -f "$STUB/host-down"

# ---------------------------------------------------------------- fleet init

stub nix '[ "$1 $2" = "flake lock" ] && [ ! -e "$STUB/lock-fails" ] && echo "{}" >flake.lock'
new=$WORK/new
git init -q "$new"
cd "$new" || exit 1

case_ "init: a fleet's own names are its repository's, and every value only it knows is REPLACE"
expect_exit 0 env FLEET_NIXPKGS_REF=nixos-test fleet-init example/nixos-green
expect_out 'example/nixos-green: a fleet skeleton'
grep -q 'repository = "example/nixos-green";' fleet.nix && grep -q 'name = "green";' fleet.nix &&
  grep -q 'ci = "nixos-green ci";' fleet.nix && grep -qF 'admin = env: "nixos-green-${env} admin";' fleet.nix &&
  grep -q 'nixpkgs/nixos-test"' flake.nix && [ -e flake.lock ] || fail_case "fleet.nix or flake.nix isn't what init writes"
[ "$(grep -c '"REPLACE"' fleet.nix)" = 8 ] || fail_case "fleet.nix has $(grep -c '"REPLACE"' fleet.nix) REPLACE values, want 8"

case_ "init: once its REPLACE values are filled, nothing it wrote holds back the deploy workflow or fleet placeholders"
sed -i 's/"REPLACE"/"filled"/g' fleet.nix
# What host-deploy and the other pushing workflows refuse to run past.
expect_exit 0 bash -c 'source "$1"; placeholders error' _ "$ROOT/ci/lib.sh"
expect_exit 0 fleet-placeholders && expect_out '^REPLACE markers: 0$'

case_ "init: a checkout that has a fleet already is refused, and nothing changes"
before=$(cat fleet.nix)
expect_exit 2 env FLEET_NIXPKGS_REF=nixos-test fleet-init example/nixos-green && expect_out 'exists already'
[ "$(cat fleet.nix)" = "$before" ] || fail_case "fleet.nix changed"

case_ "init: a repository name that makes no fleet name is refused"
rm -rf "$new" && git init -q "$new" && cd "$new"
expect_exit 2 fleet-init example/nixos-Green && expect_out 'lower case'
expect_exit 2 fleet-init nixos-green && expect_out 'owner/name'
[ ! -e fleet.nix ] || fail_case "init wrote fleet.nix after refusing"

case_ "init: a lock that fails fails init"
touch "$STUB/lock-fails"
expect_exit 1 env FLEET_NIXPKGS_REF=nixos-test fleet-init example/nixos-green && expect_out 'nix flake lock failed'

# ---------------------------------------------------------------- fleet install's gate

# Only the gate runs: every check that needs the network or a key fails, so
# the install stops there; what's asserted is the placeholders check's line.
stub nix 'exit 1'
stub gh 'exit 1'
stub ssh 'exit 255'
inst=$WORK/install
git init -q "$inst"
cd "$inst" || exit 1
mkdir -p clusters/production/hosts/h1 clusters/production/hosts/h2 "$WORK/install-record"
echo '{ }' >fleet.nix
echo '{ }' >clusters/production/cluster.nix
printf '{\n  ethpandaops.network.mac = "02:00:00:00:00:0a"; # REPLACE: the uplink MAC\n  # REPLACE: the deploy key, which ./secrets.yaml holds\n}\n' >clusters/production/hosts/h1/default.nix
echo 'comin-deploy-key: REPLACE' >clusters/production/hosts/h1/secrets.yaml
printf '{ x = 1; } # REPLACE: another host'"'"'s\n' >clusters/production/hosts/h2/default.nix
git add -A && git commit -q -m fleet
jq -n '{repository: "example/nixos-blue", externalChecks: []}' >"$WORK/install-fleet.json"
jq -n '{h1: {name: "h1", env: "production", installed: false, address: "198.51.100.7",
  deployKey: "sops", deployBranch: "deploy/h1", ageRecipient: "age1example", secrets: {}}}' >"$WORK/install-inventory.json"
install_gate() {
  env FLEET_FLEET="$WORK/install-fleet.json" FLEET_INVENTORY="$WORK/install-inventory.json" \
    FLEET_RECORD_DIR="$WORK/install-record" timeout 120 fleet-install h1 --target root@198.51.100.7
}

case_ "install: a REPLACE marker in the host's files stops the gate, and names the line"
expect_exit 2 install_gate && expect_out '^FAIL .*placeholders' &&
  expect_out 'clusters/production/hosts/h1/default.nix:2:.*REPLACE: the uplink MAC' &&
  expect_out 'clusters/production/hosts/h1/default.nix:3:.*which ./secrets.yaml holds'
expect_no_out 'hosts/h2/' && expect_no_out 'hosts/h1/secrets.yaml'

case_ "install: so do markers in fleet.nix and the environment's own files"
echo '# REPLACE: the fleet' >>fleet.nix
echo '# REPLACE: the environment' >>clusters/production/cluster.nix
sed -i -e 's/"02:00:00:00:00:0a"; # REPLACE: the uplink MAC/"02:00:00:00:00:0a";/' -e '/which .\/secrets.yaml holds/d' clusters/production/hosts/h1/default.nix
git commit -q -am markers
expect_exit 2 install_gate && expect_out '^FAIL .*placeholders' && expect_out '^ *fleet.nix:2:' &&
  expect_out 'clusters/production/cluster.nix:2:'

case_ "install: with none left in what configures the host, the check passes and says what it read"
git checkout -q HEAD~1 -- fleet.nix clusters/production/cluster.nix
git commit -q -am filled
expect_exit 2 install_gate && expect_out '^PASS .*placeholders' && expect_out 'none in 3 files'
# A host directory holding no secrets.yaml is counted all the same.
git rm -q clusters/production/hosts/h1/secrets.yaml && git commit -q -m no-secrets
expect_exit 2 install_gate && expect_out '^PASS .*placeholders' && expect_out 'none in 3 files'

finish
