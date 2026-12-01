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

case_ "workflows-read-only: the word outside an expression, or a property called secrets, passes"
expect_exit 0 read_only_with extra.yaml 'on: push
permissions:
  contents: read
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      # A comment about secrets.CI_WEBHOOK is no reference.
      - run: echo "this job reads no secrets. ${{ inputs.secrets }} ${{ env.SECRETS_DIR }}"' &&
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
 "tailnet": {"loginServer": "https://login.internal.example.org", "tags": ["tag:x"]}, "logs": null,
 "leakCheck": {"terms": ["Project Orion"], "patterns": ["example/nixos-[a-z0-9-]+"], "allow": ["example/nixos-modules", "server"]}}
JSON
cat >"$WORK/inventory.json" <<'JSON'
{"staging-blue-007": {"name": "blue-007", "env": "staging"}}
JSON
mkdir -p "$repo/clusters/staging/hosts/blue-007"
printf '{ ethpandaops.network.mac = "0a:1b:2c:3d:4e:5f"; }\n' >"$repo/clusters/staging/hosts/blue-007/default.nix"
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

case_ "leak-check: a public address, an endpoint, a term, a pattern, an agent trailer each block"
# A public address, put together so this file holds none.
public=$(printf "%s." 8 8 4 4); public=${public%.}
expect_exit 1 leak "seen from $public" && expect_out "$public"
expect_exit 1 leak "joins login.internal.example.org" && expect_out 'LEAK'
expect_exit 1 leak "for Project Orion" && expect_out 'LEAK'
expect_exit 1 leak "like example/nixos-otherfleet does" && expect_out 'nixos-otherfleet'
expect_exit 1 leak "generic" $'a change\n\nAgent-Thread-''ID: T-1' && expect_out 'commit messages'
expect_exit 1 leak "see https://agent.example.org/threads/T-""0123abcd-0000" && expect_out 'threads/T-0123abcd'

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
unset FLEET_FLEET FLEET_INVENTORY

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

finish
