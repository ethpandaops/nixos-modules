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

# ---------------------------------------------------------------- workflows-read-only

# What lib.mkFleet generates for ci.writer = "external", and a workflow of
# the fleet's own that reads only.
ok=$WORK/read-only
mkdir -p "$ok/.github/workflows"
cat >"$ok/.github/workflows/check.yaml" <<'YAML'
# nixos-modules-rev: 0123456789abcdef0123456789abcdef01234567
name: check
on:
  push:
    branches: [master]
  pull_request:
permissions:
  contents: read
jobs:
  check:
    uses: example/nixos-modules/.github/workflows/host-check.yaml@0123456789abcdef0123456789abcdef01234567
    with:
      hosts: staging-a
YAML
cat >"$ok/.github/workflows/lint.yml" <<'YAML'
name: lint
on: pull_request
permissions: read-all
jobs:
  lint:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: none
    steps:
      - run: echo "reads the checkout only"
YAML
# read_only_with <file> <text>: the passing set and one more workflow.
read_only_with() {
  rm -rf "$WORK/wf" && cp -r "$ok" "$WORK/wf"
  printf '%s\n' "$2" >"$WORK/wf/.github/workflows/$1"
  workflows-read-only "$WORK/wf"
}
job='jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: make'

case_ "workflows-read-only: workflows that only read pass, and it says how many it read"
expect_exit 0 workflows-read-only "$ok" && expect_out '^2 workflows, each read-only'

case_ "workflows-read-only: no top-level permissions fails: the repository's default may be write"
expect_exit 1 read_only_with extra.yaml "on: push
$job" && expect_out 'FAIL .github/workflows/extra.yaml: has no top-level permissions'

case_ "workflows-read-only: write at the top, write in a job, or write-all fails"
expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: write
$job" && expect_out 'extra.yaml: permissions.contents is write'
expect_exit 1 read_only_with extra.yml "on: push
permissions: {}
$job
    permissions:
      contents: read
      id-token: write" && expect_out 'extra.yml: jobs.build.permissions.id-token is write'
expect_exit 1 read_only_with extra.yaml "on: push
permissions: write-all
$job" && expect_out 'extra.yaml: permissions is write-all'
expect_exit 1 read_only_with extra.yaml "on: push
permissions: read-all
$job
    permissions: write-all" && expect_out 'jobs.build.permissions is write-all'

case_ "workflows-read-only: a write behind a YAML anchor counts where it's used"
expect_exit 1 read_only_with extra.yaml "on: push
x-grant: &grant
  contents: write
permissions: *grant
$job" && expect_out 'extra.yaml: permissions.contents is write'

case_ "workflows-read-only: a YAML merge key fails, written inline (which yq reads as empty) or from an anchor"
expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: read
$job
    permissions: {<<: &grant {contents: write}}" && expect_out 'extra.yaml: uses a YAML merge key'
expect_exit 1 read_only_with extra.yaml "on: push
x-read: &read
  contents: read
permissions:
  <<: *read
$job" && expect_out 'extra.yaml: uses a YAML merge key'

case_ "workflows-read-only: each way of naming a secret fails"
for ref in '${{ secrets.CI_WEBHOOK }}' "\${{ secrets['CI_WEBHOOK'] }}" '${{ toJSON(secrets) }}' '${{ secrets }}' '${{secrets}}' \
  '${{ Secrets.CI_WEBHOOK }}' '${{ SECRETS }}' "\${{ format('{0}', secrets.CI_WEBHOOK) }}"; do
  expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: read
$job
        env:
          X: $ref" && expect_out 'extra.yaml: names a secret in jobs.build.steps.0.env.X'
done
expect_exit 1 read_only_with extra.yaml 'on: push
permissions:
  contents: read
jobs:
  call:
    uses: example/other/.github/workflows/x.yaml@main
    secrets: inherit' && expect_out 'extra.yaml: jobs.call.secrets is a secrets key'
expect_exit 1 read_only_with extra.yaml 'on: push
permissions:
  contents: read
jobs:
  call:
    uses: example/other/.github/workflows/x.yaml@main
    secrets:
      token: ${{ github.token }}' && expect_out 'extra.yaml: jobs.call.secrets is a secrets key'

case_ "workflows-read-only: a secret named across lines, or in an if condition, fails"
# The expression syntax ignores whitespace between tokens: no one line of
# these names the secret the way a text search looks for it.
expect_exit 1 read_only_with extra.yaml 'on: push
permissions:
  contents: read
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          echo "${{ secrets
            .DEPLOY_KEY }}"
      - run: echo "${{ toJSON(
          secrets
          ) }}"' && expect_out 'names a secret in jobs.build.steps.0.run: secrets .DEPLOY_KEY' &&
  expect_out 'names a secret in jobs.build.steps.1.run: toJSON\( secrets \)'
expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: read
$job
        if: SECRETS.DEPLOY_KEY != ''" && expect_out 'names a secret in jobs.build.steps.0.if'

case_ "workflows-read-only: a }} inside a string literal doesn't end the expression"
# format() escapes a brace by doubling it, and a quote doubles to escape.
for ref in "\${{ format('{{\"content\":\"{0}\"}}', secrets.WEBHOOK) }}" \
  "\${{ format('it''s }} {0}', secrets.WEBHOOK) }}"; do
  expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: read
$job
        env:
          X: $ref" && expect_out 'extra.yaml: names a secret in jobs.build.steps.0.env.X: format'
done

case_ "workflows-read-only: a \${{ that never closes fails: it can't be read"
expect_exit 1 read_only_with extra.yaml "on: push
permissions:
  contents: read
$job
        env:
          X: \${{ secrets.WEBHOOK" && expect_out "extra.yaml: has a \\$\\{\\{ in jobs.build.steps.0.env.X that never closes"

case_ "workflows-read-only: the word outside an expression, or a property called secrets, passes"
expect_exit 0 read_only_with extra.yaml 'on: push
permissions:
  contents: read
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      # A comment about secrets.CI_WEBHOOK is no reference.
      - run: echo "this job reads no secrets. ${{ inputs.secrets }} ${{ env.SECRETS_DIR }}"
      - run: echo "${{ format('{{x}}', inputs.a) }} keeps secrets out"' &&
  expect_out '^3 workflows, each read-only'

case_ "workflows-read-only: a workflow that doesn't parse fails"
expect_exit 1 read_only_with extra.yaml 'on: [push
permissions: {}' && expect_out "extra.yaml: doesn't parse as YAML"
expect_exit 1 read_only_with extra.yaml '- just
- a list' && expect_out 'extra.yaml: is no workflow: array at its top level'
expect_exit 1 read_only_with extra.yaml '' && expect_out 'extra.yaml: is no workflow: null at its top level'

case_ "workflows-read-only: no workflows, or no directory, is a failure, not a pass"
mkdir -p "$WORK/empty/.github/workflows"
expect_exit 1 workflows-read-only "$WORK/empty" && expect_out 'no workflows in'
expect_exit 1 workflows-read-only "$WORK/nothing" && expect_out 'nothing to check'
expect_exit 2 workflows-read-only && expect_out 'usage'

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
 "tailnet": {"loginServer": "https://login.internal.example.org", "tags": ["tag:x"]},
 "logs": {"main": {"endpoint": "https://otlp.internal.example.org", "userPrefix": "h-"}, "archive": {"endpoint": "http://archive.internal.example.net:4318", "userPrefix": "h-"}},
 "metrics": {"main": {"url": "https://vm.internal.example.org/api/v1/write", "userPrefix": "h-"}},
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
expect_exit 1 leak "ships to archive.internal.example.net" && expect_out 'LEAK'
expect_exit 1 leak "pushes to vm.internal.example.org" && expect_out 'LEAK'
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

case_ "leak-check: a repository's name in any case blocks; the public one, in any case, doesn't"
expect_exit 1 leak "as EXAMPLE/Nixos-OtherFleet needs" && expect_out ':EXAMPLE/Nixos-OtherFleet'
expect_exit 0 leak "like Example/NixOS-Modules" && expect_out '^clean'

case_ "leak-check: the person's git settings (colour, line numbers, an external diff) hide nothing"
printf '[color]\n\tui = always\n[grep]\n\tlineNumber = true\n[diff]\n\texternal = true\n' >"$WORK/person.gitconfig"
export GIT_CONFIG_GLOBAL=$WORK/person.gitconfig
expect_exit 1 leak "fixes blue-007's boot" && expect_out ':blue-007'
expect_exit 1 leak "the card 0a:1b:2c:3d:4e:5f" && expect_out ':0a:1b:2c:3d:4e:5f'
export GIT_CONFIG_GLOBAL=/dev/null

case_ "leak-check: a commit's author or committer, and the branch's name, block"
GIT_AUTHOR_NAME="root on blue-007" expect_exit 1 leak "generic" && expect_out 'LEAK in commit authors' && expect_out ':blue-007'
GIT_COMMITTER_EMAIL=ops@login.internal.example.org expect_exit 1 leak "generic" && expect_out ':login.internal.example.org'
git -C "$pub" checkout -q -b fix-blue-007
expect_exit 1 leak "generic" && expect_out "LEAK in the branch's name" && expect_out ':blue-007'
git -C "$pub" checkout -q master
git -C "$pub" branch -q -D fix-blue-007
expect_exit 0 leak "generic" && expect_out 'and their authors, branch master'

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
FLEET_FLEET=$WORK/fleet.json

# ---------------------------------------------------------------- fleet published

# gh answers each API path from a file named after it, and fails as GitHub
# does without one: a list comes as --slurp gives it, an array of pages.
stub gh '
for a in "$@"; do case "$a" in repos/*) path=${a%%\?*} ;; *vnd.github.diff) diff=.diff ;; esac; done
f=$STUB/gh/${path//\//_}${diff:-}
[ -e "$f" ] || { echo "{\"message\": \"Not Found\", \"status\": \"404\"}"; exit 1; }
cat "$f"'
mkdir -p "$STUB/gh"
api() { cat >"$STUB/gh/repos_example_public_${1//\//_}"; }
api issues <<<'[[{"number": 3, "title": "A question", "body": "Seen on blue-007"},
  {"number": 4, "title": "boot: a generic fix", "body": null, "pull_request": {}}], []]'
api issues/comments <<<'[[{"id": 11, "issue_url": "https://api.github.com/repos/example/public/issues/4", "body": "Thanks"}]]'
api pulls/comments <<<'[[{"id": 12, "pull_request_url": "https://api.github.com/repos/example/public/pulls/4", "body": "as on 0a:1b:2c:3d:4e:5f?"}]]'
api pulls/4 <<<'{"number": 4, "head": {"ref": "fix-boot"}}'
api pulls/4/commits <<<'[[{"sha": "0123456789abcdef0123", "commit": {"message": "boot: a fix",
  "author": {"name": "A Person", "email": "person@example.org"}, "committer": {"name": "ops", "email": "ops@login.internal.example.org"}}}]]'
api pulls/4/reviews <<<'[[{"id": 13, "body": ""}, {"id": 14, "body": "for the gpu-orion pool"}]]'
printf '%s\n' 'diff --git a/m.nix b/m.nix' '--- a/m.nix' '+++ b/m.nix' '-old' '+as XSN0TEST4242 does' >"$STUB/gh/repos_example_public_pulls_4.diff"

case_ "published: an issue, a pull request (branch, commits, reviews, lines added) and comments; leak-check finds the fleet's in each"
expect_exit 0 fleet-published example/public "$WORK/published" "2026-12-01"
expect_out 'since 2026-12-01T00:00:00Z: 2 issues and pull requests \(1 pull requests\), 1 comments, 1 review comments'
git -C "$pub" reset -q --hard origin/master
expect_exit 1 fleet-leak-check "$pub" "$WORK"/published/*
expect_out 'LEAK in file .*/issue-3.txt' && expect_out '^4:blue-007$'
expect_out 'LEAK in file .*/pull-4.txt' && expect_out ':login.internal.example.org' && expect_out ':gpu-orion' && expect_out ':XSN0TEST4242'
expect_out 'LEAK in file .*/comments.txt' && expect_out ':0a:1b:2c:3d:4e:5f'
expect_no_out ':A Person|:fix-boot|:Thanks'

case_ "published: nothing updated is a clean record that says so; what GitHub doesn't answer is no record"
api issues <<<'[[]]'
api issues/comments <<<'[]'
api pulls/comments <<<'[[]]'
expect_exit 0 fleet-published example/public "$WORK/quiet" && expect_out ': 0 issues and pull requests \(0 pull requests\), 0 comments, 0 review comments'
expect_exit 0 fleet-leak-check "$pub" "$WORK"/quiet/* && expect_out '^clean'
api issues <<<'[[{"number": 4, "title": "t", "body": "b", "pull_request": {}}]]'
rm "$STUB/gh/repos_example_public_pulls_4_reviews"
expect_exit 2 fleet-published example/public "$WORK/broken" && expect_out 'pulls/4/reviews' && expect_no_out '^published'
rm "$STUB/gh/repos_example_public_pulls_4.diff"
api pulls/4/reviews <<<'[[]]'
expect_exit 2 fleet-published example/public "$WORK/broken" && expect_out "#4's diff"
api pulls/comments <<<'{"message": "Bad credentials"}'
expect_exit 2 fleet-published example/public "$WORK/broken" && expect_no_out '^published'
expect_exit 2 fleet-published example/public "$WORK/broken" "not a date"
expect_exit 2 fleet-published "example public" "$WORK/broken"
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
 "environments": [{"name": "production", "enable": true}], "ci": {"writer": "workflows"},
 "migratesInPlace": false}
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

case_ "doctor: an origin URL that names fleet.nix's repository passes, in each form git writes"
for url in git@github.com:example/nixos-blue.git https://github.com/example/nixos-blue.git \
  https://github.com/example/nixos-blue ssh://git@github.com/example/nixos-blue.git git@github.com:Example/nixos-blue.git; do
  git remote set-url origin "$url"
  expect_exit nonzero doctor --only repo && expect_out '^PASS +origin' && expect_out 'origin is example/nixos-blue$'
done

case_ "doctor: an origin URL that names another repository fails"
for url in git@github.com:example/nixos-blue-old.git https://github.com/other/nixos-blue.git \
  https://gitlab.com/example/nixos-blue.git git@github.com:example/nixos-blue.git.bak; do
  git remote set-url origin "$url"
  expect_exit nonzero doctor --only repo && expect_out '^FAIL +blue +origin' && expect_out "origin is $url, fleet.nix says example/nixos-blue"
done
git remote set-url origin "$WORK/origin.git"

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

# Secrets: real sops files, encrypted to a throwaway age key.
age-keygen -o "$WORK/age.key" 2>/dev/null
export SOPS_AGE_KEY_FILE=$WORK/age.key
sops_file() { # <path> <json object>
  mkdir -p "$(dirname "$1")"
  printf '%s' "$2" | sops encrypt --age "$(age-keygen -y "$WORK/age.key")" --input-type json --output-type yaml \
    --filename-override "$1" /dev/stdin >"$1"
}
cat >"$WORK/doctor-inventory.json" <<'JSON'
{"blue-1": {"name": "blue-1", "env": "production", "installed": true, "address": "192.0.2.10",
  "deployKey": "file", "deployKeyFile": "/var/lib/comin/deploy_key", "deployBranch": "deploy/blue-1",
  "secrets": {"host": ["tailscale-authkey"], "cluster": ["cloud-token", "k3s-token"]}}}
JSON
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "tskey-auth-0123456789"}'
sops_file clusters/production/secrets.yaml '{"cloud-token": "dop_v1_0123456789abcdef", "k3s-token": "6f1c0e5a9b"}'

case_ "doctor: an environment's and a host's secrets that are all real values pass"
expect_exit 3 doctor --only secrets && expect_out 'PASS +secrets-production' && expect_out 'PASS +secrets-blue-1' &&
  expect_out '2 keys, each a real value: cloud-token k3s-token'

case_ "doctor: a PENDING value in the environment's file fails, named by key, and isn't printed"
sops_file clusters/production/secrets.yaml '{"cloud-token": "PENDING", "k3s-token": "6f1c0e5a9b"}'
expect_exit 1 doctor --only secrets && expect_out 'FAIL +blue +secrets-production' &&
  expect_out 'cloud-token hold a placeholder' && expect_out 'fleet secrets set production' && expect_no_out '6f1c0e5a9b'

case_ "doctor: a host's PENDING or missing key fails"
sops_file clusters/production/secrets.yaml '{"cloud-token": "dop_v1_0123456789abcdef", "k3s-token": "6f1c0e5a9b"}'
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "PENDING"}'
expect_exit 1 doctor --only secrets && expect_out 'FAIL +blue +secrets-blue-1' && expect_out 'tailscale-authkey hold a placeholder'
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"other": "x"}'
expect_exit 1 doctor --only secrets && expect_out 'has no tailscale-authkey'

case_ "doctor: secrets it can't decrypt are unread, not a pass"
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "tskey-auth-0123456789"}'
SOPS_AGE_KEY_FILE=/nonexistent expect_exit 1 doctor --only secrets && expect_out 'couldn.t decrypt' && expect_no_out 'PASS +secrets-'

# fleet install's gate: every check runs, so the secrets check's line is
# there whatever the others say; the gate refuses (2) with any FAIL.
jq '."blue-1".installed = false | ."blue-1".ageRecipient = "'"$(age-keygen -y "$WORK/age.key")"'"' \
  "$WORK/doctor-inventory.json" >"$WORK/install-inventory.json"
install_gate() {
  env FLEET_FLEET="$WORK/doctor-fleet.json" FLEET_INVENTORY="$WORK/install-inventory.json" \
    FLEET_RECORD_DIR="$WORK/record" fleet-install blue-1 --target root@192.0.2.10
}
mkdir -p "$WORK/record"

case_ "install gate: secrets whose values are all real pass the secrets check"
expect_exit 2 install_gate && expect_out 'PASS +secrets ' && expect_out "none a placeholder"

case_ "install gate: a PENDING value in the environment's file or the host's refuses the install, naming the key and its fix"
sops_file clusters/production/secrets.yaml '{"cloud-token": "PENDING", "k3s-token": "6f1c0e5a9b"}'
expect_exit 2 install_gate && expect_out 'FAIL +blue-1 +secrets ' && expect_out 'cloud-token is a placeholder' &&
  expect_out 'fix: fleet secrets set production cloud-token' && expect_no_out '6f1c0e5a9b'
sops_file clusters/production/secrets.yaml '{"cloud-token": "dop_v1_0123456789abcdef", "k3s-token": "6f1c0e5a9b"}'
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "REPLACE"}'
expect_exit 2 install_gate && expect_out 'tailscale-authkey is a placeholder' && expect_out 'fix: fleet secrets host blue-1'

case_ "install gate: keys a file lacks aren't called real values, and the fix names each problem's command"
sops_file clusters/production/secrets.yaml '{"cloud-token": "dop_v1_0123456789abcdef"}'
mv clusters/production/hosts/blue-1/secrets.yaml "$WORK/blue-1-secrets.yaml"
echo 'tailscale-authkey: REPLACE' >clusters/production/hosts/blue-1/secrets.yaml
expect_exit 2 install_gate && expect_out 'clusters/production/secrets.yaml: cloud-token, none a placeholder' &&
  expect_out 'secrets.yaml has no k3s-token' && expect_out 'hosts/blue-1/secrets.yaml isn.t encrypted' &&
  expect_out 'fix: fleet secrets host blue-1; fleet secrets set production k3s-token'
sops_file clusters/production/secrets.yaml '{"cloud-token": "PENDING"}'
expect_exit 2 install_gate && expect_out 'cloud-token is a placeholder' &&
  expect_out 'fix: fleet secrets host blue-1; fleet secrets set production cloud-token; fleet secrets set production k3s-token'
mv "$WORK/blue-1-secrets.yaml" clusters/production/hosts/blue-1/secrets.yaml
sops_file clusters/production/secrets.yaml '{"cloud-token": "dop_v1_0123456789abcdef", "k3s-token": "6f1c0e5a9b"}'

case_ "install gate: secrets it can't decrypt are unread, not passed"
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "tskey-auth-0123456789"}'
SOPS_AGE_KEY_FILE=/nonexistent expect_exit 2 install_gate && expect_out 'FAIL +blue-1 +secrets .*couldn.t read it' && expect_no_out 'PASS +secrets '

case_ "secrets host: a key holding a placeholder counts as lacking, so the fix the gate names fixes it"
# setsid: a session of its own, with no terminal to prompt at, so a prompt
# fails here as it does in CI rather than waiting for a person to type.
secrets_host() { setsid -w env FLEET_FLEET="$WORK/doctor-fleet.json" FLEET_INVENTORY="$WORK/install-inventory.json" fleet-secrets host blue-1; }
printf 'creation_rules:\n  - path_regex: secrets\\.yaml$\n    age: %s\n' "$(age-keygen -y "$WORK/age.key")" >.sops.yaml
mkdir -p install-files/blue-1/var/lib/comin && echo key >install-files/blue-1/var/lib/comin/deploy_key
expect_exit 0 secrets_host && expect_out 'has every secret it reads from its own file: tailscale-authkey'
sops_file clusters/production/hosts/blue-1/secrets.yaml '{"tailscale-authkey": "PENDING"}'
# It asks for the value at a terminal, which this session hasn't got.
expect_exit nonzero secrets_host && expect_out 'lacks, or holds a placeholder for: tailscale-authkey'
SOPS_AGE_KEY_FILE=/nonexistent expect_exit 1 secrets_host && expect_out "couldn't decrypt"
rm -r .sops.yaml install-files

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
jq -n '{repository: "example/nixos-blue", externalChecks: [], migratesInPlace: false}' >"$WORK/install-fleet.json"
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

# ---------------------------------------------------------------- fleet install, hosts that migrate in place

# A host that isn't installed, at master's tip, that evaluates and answers
# as a live machine on another system: every check --facter runs passes,
# so one go would kexec it. Only fleet.nix's migratesInPlace may stop that.
git init -q --bare "$WORK/live-origin.git"
git init -q -b master "$WORK/live"
cd "$WORK/live" || exit 1
mkdir -p clusters/production/hosts/h1 "$WORK/live-record" "$WORK/kexec/kexec"
echo '{ }' >fleet.nix
echo '{ }' >clusters/production/hosts/h1/default.nix
printf 'logs/\ninstall-files/\n' >.gitignore
git add -A && git commit -q -m fleet
git remote add origin "$WORK/live-origin.git"
git push -q origin master
echo 'exec /nix/store/xxx-nixos-system-nixos-installer/init' >"$WORK/kexec/kexec/run"
tar -czf "$WORK/kexec/nixos-kexec-installer-noninteractive-x86_64-linux.tar.gz" -C "$WORK/kexec" kexec
stub nix "case \"\$*\" in
*'eval --raw .#nixosConfigurations.h1.'*) echo /nix/store/xxx-nixos-system-h1.drv ;;
*'build --no-link --print-out-paths'*) echo $WORK/kexec ;;
*) exit 1 ;;
esac"
stub ssh 'case "${*: -1}" in
*uname*) echo "Linux 6.8.0 x86_64"; echo "Ubuntu 24.04.1 LTS" ;;
*readlink*) ;;
*) echo "Ubuntu 24.04.1 LTS" ;;
esac'
stub nixos-anywhere "echo \"\$*\" >>$WORK/nixos-anywhere.log"
live_fleet() { # <jq filter on fleet.nix's view>
  jq -n '{repository: "example/nixos-blue", system: "x86_64-linux", externalChecks: [], migratesInPlace: false}' |
    jq "$1" >"$WORK/live-fleet.json"
}
live_inventory() { # <installed>
  jq -n --argjson i "$1" '{h1: {name: "h1", env: "production", installed: $i, address: "198.51.100.7",
    deployKey: "sops", deployBranch: "deploy/h1", ageRecipient: "age1example", secrets: {}}}' >"$WORK/live-inventory.json"
}
live_install() {
  env FLEET_FLEET="$WORK/live-fleet.json" FLEET_INVENTORY="$WORK/live-inventory.json" \
    FLEET_RECORD_DIR="$WORK/live-record" timeout 120 fleet-install h1 --target root@198.51.100.7 "$@"
}

case_ "install: --facter on a host that isn't installed passes its gate, warns that what the host runs stops, and kexecs it on the go"
live_fleet . && live_inventory false
expect_exit 4 live_install --facter && expect_out '^PASS +in-place' && expect_out 'RESULT install h1: PASS, 6 checks' &&
  expect_out 'Whatever it runs now stops'
token=$(sed -n 's/.*FLEET_CONFIRM=//p' <<<"$OUT")
[ -n "$token" ] || fail_case "no token in the request for a go"
FLEET_CONFIRM=$token expect_exit 0 live_install --facter
grep -q -- '--phases kexec' "$WORK/nixos-anywhere.log" || fail_case "the go didn't reach nixos-anywhere's kexec"
rm -f "$WORK/nixos-anywhere.log"

case_ "install: a fleet whose hosts migrate in place refuses --facter with the go given, and nixos-anywhere never runs"
live_fleet '.migratesInPlace = true'
FLEET_CONFIRM=$token expect_exit 2 live_install --facter && expect_out '^FAIL +h1 +in-place ' &&
  expect_out 'sets migratesInPlace' && expect_no_out 'go given' && expect_no_out '^PASS +in-place'
[ ! -e "$WORK/nixos-anywhere.log" ] || fail_case "nixos-anywhere ran: $(cat "$WORK/nixos-anywhere.log")"

case_ "install: so does the install, and a reinstall of a host that's installed, disks kept or not"
expect_exit 2 live_install && expect_out '^FAIL +h1 +in-place '
live_inventory true
expect_exit 2 live_install --reinstall --keep-disks && expect_out '^FAIL +h1 +in-place '
expect_exit 2 live_install --reinstall && expect_out '^FAIL +h1 +in-place '
[ ! -e "$WORK/nixos-anywhere.log" ] || fail_case "nixos-anywhere ran: $(cat "$WORK/nixos-anywhere.log")"

case_ "install: a view of fleet.nix without migratesInPlace is unread, not a pass"
live_fleet 'del(.migratesInPlace)' && live_inventory false
FLEET_CONFIRM=$token expect_exit 2 live_install --facter && expect_out '^FAIL +h1 +in-place .*couldn.t read it' &&
  expect_no_out '^PASS +in-place'
[ ! -e "$WORK/nixos-anywhere.log" ] || fail_case "nixos-anywhere ran: $(cat "$WORK/nixos-anywhere.log")"

# ---------------------------------------------------------------- host-check

# nix for host-check: flake check passes unless flake-check-fails exists, the
# installed hosts are $STUB/build, a host's system evaluates unless
# eval-fails.<host> exists, or is killed if eval-killed.<host> does (each
# evaluation logs its host and how many ran at once), and builds are
# logged unless build-fails exists.
cd "$repo" || exit 1
stub nix '
case "$*" in
"eval --json .#nixosConfigurations --apply builtins.attrNames") cat "$STUB/hosts.json" ;;
"flake check -L") [ ! -e "$STUB/flake-check-fails" ] || { echo "error: a check failed" >&2; exit 1; } ;;
"eval --raw .#ci.build") cat "$STUB/build" ;;
"eval --raw .#nixosConfigurations."*)
  h=${3#.#nixosConfigurations.}; h=${h%%.*}
  [ ! -e "$STUB/eval-killed.$h" ] || kill -9 $$
  mkdir "$STUB/running.$h"
  echo "$h $(find "$STUB" -maxdepth 1 -name "running.*" | wc -l)" >>"$STUB/evals"
  sleep 0.2
  rmdir "$STUB/running.$h"
  [ ! -e "$STUB/eval-fails.$h" ] || { echo "error: assertion failed for $h" >&2; exit 1; }
  printf "/nix/store/xxx-nixos-system-%s.drv" "$h" ;;
"build -L --no-link "*)
  [ ! -e "$STUB/build-fails" ] || { echo "error: a builder failed" >&2; exit 1; }
  shift 3 && echo "$*" >>"$STUB/builds" ;;
*) echo "nix stub: no answer for $*" >&2; exit 1 ;;
esac'
host_check() { # <installed hosts>: a fresh run's state, then host-check
  rm -f "$STUB"/evals "$STUB"/builds "$STUB"/flake-check-fails "$STUB"/eval-fails.* "$STUB"/eval-killed.* "$STUB"/build-fails
  echo '["a", "b", "c"]' >"$STUB/hosts.json"
  printf '%s' "$1" >"$STUB/build"
}
drv_of() { echo "/nix/store/xxx-nixos-system-$1.drv^*"; }

case_ "host-check: each installed host's system evaluates in a process of its own, then they all build in one go"
host_check "a b c"
expect_exit 0 host-check --hosts "a b c" && expect_out "3 installed hosts' systems evaluate" &&
  expect_out 'built the systems of 3 installed hosts'
[ "$(cut -d' ' -f1 "$STUB/evals" | sort | tr '\n' ' ')" = "a b c " ] || fail_case "evaluated $(cat "$STUB/evals")"
[ "$(cat "$STUB/builds")" = "$(drv_of a) $(drv_of b) $(drv_of c)" ] || fail_case "built $(cat "$STUB/builds")"

case_ "host-check: no more evaluations at once than it has CPUs"
host_check "a b c d e"
stub nproc 'echo 2'
expect_exit 0 host-check
most=$(cut -d' ' -f2 "$STUB/evals" | sort -n | tail -n 1)
[ "$most" = 2 ] || fail_case "at most $most at once, want 2: $(cat "$STUB/evals")"
rm -f "$BIN/nproc"

case_ "host-check: in a container, its cgroups' memory limit and CPU quota bound the evaluations at once"
# A machine with 16 CPUs and 64 GiB free, and the container's cgroup
# below a pod's, which has 3 GiB left: two evaluations fit.
fake_root=$WORK/root
mkdir -p "$fake_root/proc/self" "$fake_root/sys/fs/cgroup/pod/runner"
echo "MemAvailable:   67108864 kB" >"$fake_root/proc/meminfo"
echo "0::/pod/runner" >"$fake_root/proc/self/cgroup"
echo max >"$fake_root/sys/fs/cgroup/pod/runner/memory.max"
echo 0 >"$fake_root/sys/fs/cgroup/pod/runner/memory.current"
echo 4294967296 >"$fake_root/sys/fs/cgroup/pod/memory.max"
echo 1073741824 >"$fake_root/sys/fs/cgroup/pod/memory.current"
stub nproc 'echo 16'
host_check "a b c d e"
HOST_CHECK_ROOT=$fake_root expect_exit 0 host-check && expect_out "evaluate, 2 at a time"
most=$(cut -d' ' -f2 "$STUB/evals" | sort -n | tail -n 1)
[ "$most" = 2 ] || fail_case "at most $most at once, want 2: $(cat "$STUB/evals")"
# A CPU quota of one and a half CPUs, and no memory limit: two at once.
echo max >"$fake_root/sys/fs/cgroup/pod/memory.max"
echo "150000 100000" >"$fake_root/sys/fs/cgroup/pod/runner/cpu.max"
host_check "a b c d e"
HOST_CHECK_ROOT=$fake_root expect_exit 0 host-check && expect_out "evaluate, 2 at a time"
# Outside any cgroup limit, the machine's: 16 CPUs, 64 GiB, so all five.
rm "$fake_root/sys/fs/cgroup/pod/runner/cpu.max"
host_check "a b c d e"
HOST_CHECK_ROOT=$fake_root expect_exit 0 host-check && expect_out "evaluate, 16 at a time"
rm -f "$BIN/nproc"

case_ "host-check: a system that doesn't evaluate fails the check, says which and why, and nothing builds"
host_check "a b c"
touch "$STUB/eval-fails.b"
expect_exit 1 host-check && expect_out '^FAILED +b' && expect_out 'assertion failed for b' &&
  expect_out "1 of 3 installed hosts' systems don't evaluate" && expect_no_out '^FAILED +[ac]'
[ ! -e "$STUB/builds" ] || fail_case "built $(cat "$STUB/builds")"

case_ "host-check: a killed evaluation fails the check and says it was killed"
host_check "a b c"
touch "$STUB/eval-killed.b"
expect_exit 1 host-check && expect_out '^FAILED +b' && expect_out 'killed by signal 9 \(exit status 137\)' &&
  expect_no_out '^FAILED +[ac]'
[ ! -e "$STUB/builds" ] || fail_case "built $(cat "$STUB/builds")"

case_ "host-check: a system that fails to build fails the check"
host_check "a b c"
touch "$STUB/build-fails"
expect_exit nonzero host-check && expect_out 'a builder failed' && expect_no_out 'built the systems'

case_ "host-check: a failed flake check stops it before any system"
host_check "a b c"
touch "$STUB/flake-check-fails"
expect_exit nonzero host-check
[ ! -e "$STUB/evals" ] || fail_case "evaluated $(cat "$STUB/evals")"

case_ "host-check: an installed-host list that can't be read fails, not a pass with nothing built"
host_check "a b c"
rm -f "$STUB/build"
expect_exit nonzero host-check && expect_no_out 'no host is installed'
[ ! -e "$STUB/builds" ] || fail_case "built $(cat "$STUB/builds")"

case_ "host-check: with no host installed, no system builds, and it says so"
host_check ""
expect_exit 0 host-check && expect_out 'no host is installed yet'
[ ! -e "$STUB/evals" ] || fail_case "evaluated $(cat "$STUB/evals")"

case_ "host-check: a host repository that isn't a fleet's builds only its flake checks"
host_check "a b c"
git init -q -b master "$WORK/single"
expect_exit 0 bash -c "cd '$WORK/single' && host-check"
[ ! -e "$STUB/evals" ] || fail_case "evaluated $(cat "$STUB/evals")"

finish
