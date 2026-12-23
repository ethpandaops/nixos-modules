#!/usr/bin/env bash
# shellcheck disable=SC2016 # stubs and jq filters are single-quoted on purpose
# The daily jobs (ci/: update-nixpkgs, bump-modules, refresh-keys, cve-scan,
# kernel-series, nixos-release, and lib.sh's land and propose), host-deploy,
# fleet-deploy-auto, update-inputs and land-updates on made-up repositories, with nix, gh, curl and
# vulnix stubbed and git recorded, in both places they run:
# - GitHub Actions (no UPDATER_TASK): each case's git and gh commands are
#   compared with fixtures/jobs/<case>.gha, which the scripts recorded as
#   they were before they could run under the updater, so they still issue
#   exactly those.
# - a task of nixosModules.updater: nothing fetched or pushed with git, no
#   dispatch, pull request or issue call of their own, every write through
#   updater-push and updater-propose (stubs here: updater/ tests the
#   pusher), gh reading with the pusher's token in gh's environment alone,
#   and a dry run that succeeds having done nothing.
#
# JOBS_CI=<dir> runs another revision's ci/; JOBS_RECORD=1 writes the .gha
# files instead of comparing; JOBS_MODES=gha leaves the updater out, for
# scripts from before it.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"

CI=${JOBS_CI:-$ROOT/ci}
MODES=${JOBS_MODES:-gha updater}
FIXTURES=$ROOT/tests/fleet/fixtures/jobs
for name in update-nixpkgs bump-modules refresh-keys cve-scan kernel-series nixos-release host-deploy fleet-deploy-auto update-inputs land-updates; do
  { echo "#!$BASH"; echo "set -euo pipefail"; cat "$CI/lib.sh" "$CI/$name.sh"; } >"$BIN/$name"
  chmod +x "$BIN/$name"
done

REAL_GIT=$(command -v git) REAL_DATE=$(command -v date)
TEST_NOW=$("$REAL_DATE" -u -d 2026-12-01T12:00:00Z +%s)
export REAL_GIT REAL_DATE TEST_NOW
# Fixed dates make every commit, and so every recording, the same each run.
export GIT_AUTHOR_DATE=2026-11-01T00:00:00Z GIT_COMMITTER_DATE=2026-11-01T00:00:00Z
export STUB=$WORK/stub TMPDIR=$WORK/tmp XDG_CACHE_HOME=$WORK/cache JOB_PROBLEMS=$WORK/problems
mkdir -p "$STUB/api" "$TMPDIR" "$XDG_CACHE_HOME"
export READ_TOKEN=ghs_0000000000000000000000000000readtoken
sha() { printf '%040d\n' 0 | tr 0 "$1"; }
NIXPKGS_OLD=$(sha 1) MODULES_OLD=$(sha 2) NIXPKGS_NEWEST=$(sha 3) NIXPKGS_NEW=$(sha 4) NIXPKGS_OLDER=$(sha 5)
MODULES_NEW=$(sha 6) MODULES_PIN=$(sha 7) NIXPKGS_PIN=$(sha 8) NIXPKGS_ELSEWHERE=$(sha 9) TAG=$(sha a)
ZERO=$(sha 0)

# stub_file <name>: an executable on PATH from stdin, run by this bash.
stub_file() {
  { echo "#!$BASH"; cat; } >"$BIN/$1"
  chmod +x "$BIN/$1"
}

# Every git command a job runs, then the real git.
stub_file git <<'EOF'
if [ -n "${JOB_LOG:-}" ]; then { printf git; printf ' %q' "$@"; echo; } >>"$JOB_LOG"; fi
exec "$REAL_GIT" "$@"
EOF

# The clock at TEST_NOW: now, and times relative to it ("-24 hours").
stub_file date <<'EOF'
args=() given=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = -d ]; then
    given=1 when=$2
    case "$when" in [-+]*) when="$("$REAL_DATE" -u -d "@$TEST_NOW" '+%Y-%m-%d %H:%M:%S UTC') $when" ;; esac
    args+=(-d "$when")
    shift 2
  else
    args+=("$1")
    shift
  fi
done
[ -n "$given" ] || args+=(-d "@$TEST_NOW")
exec "$REAL_DATE" "${args[@]}"
EOF

# gh answers from $STUB/api/<path, / as _>.json through --jq, as gh does,
# and pr list from $STUB/pr-list.json; with <that file>.fail there, GitHub
# fails to answer, as it does in an outage.
stub_file gh <<'EOF'
{ printf gh; printf ' %q' "$@"; echo; } >>"${JOB_LOG:-/dev/null}"
[ "${GH_TOKEN:-}" = "${WANT_TOKEN:-}" ] || echo "gh $1 $2 ran without the token it should have" >>"$JOB_PROBLEMS"
arg() { # <option>: its value among the arguments
  local i j
  for ((i = 1; i < ${#args[@]}; i++)); do
    if [ "${args[i - 1]}" = "$1" ]; then echo "${args[i]}"; fi
  done
}
args=("$@")
filter=$(arg --jq)
answer() {
  [ ! -e "$1.fail" ] || { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
  [ -e "$1" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
  if [ -n "$filter" ]; then jq -r "$filter" "$1"; else cat "$1"; fi
}
case "$1 $2" in
"api "*) path=${2%%\?*} && answer "$STUB/api/${path//\//_}.json" ;;
"pr list") answer "$STUB/pr-list.json" ;;
"pr create")
  cp "$(arg --body-file)" "$STUB/pr-body.md"
  echo "https://github.com/example/fleet-a/pull/7"
  ;;
"workflow run" | "pr edit" | "pr close" | "issue create" | "issue edit" | "issue close") ;;
# check's runs for a commit, from $STUB/runs/<commit> (ran), or none; an
# error body and a failure from runs-fail.<commit>.
"run list")
  commit=$(arg --commit)
  if [ -e "$STUB/runs-fail.$commit" ]; then
    echo '{"message": "Server Error", "status": "502"}'
    exit 1
  fi
  cat "$STUB/runs/$commit" 2>/dev/null || echo '[]'
  ;;
*)
  echo "gh stub: no answer for $*" >&2
  exit 1
  ;;
esac
EOF

stub_file nix <<'EOF'
{ printf nix; printf ' %q' "$@"; echo; } >>"${JOB_LOG:-/dev/null}"
if [ -n "${UPDATER_TASK:-}" ] && [ -n "${GH_TOKEN:-}" ]; then echo "nix ran with GH_TOKEN" >>"$JOB_PROBLEMS"; fi
case "$*" in
"flake lock --override-input "*)
  rev=${5##*/}
  jq --arg input "$4" --arg rev "$rev" --argjson modified "$(cat "$STUB/modified.$rev" 2>/dev/null || echo 300)" \
    '.nodes[.nodes.root.inputs[$input]].locked |= (.rev = $rev | .lastModified = $modified)' flake.lock >flake.lock.new
  mv flake.lock.new flake.lock
  ;;
# A nested flake's lock repeats the pins of the root it takes by path.
"flake update root")
  jq --slurpfile root ../flake.lock '.nodes.nixpkgs = $root[0].nodes.nixpkgs' flake.lock >flake.lock.new
  mv flake.lock.new flake.lock
  ;;
# Every input to what $STUB/upstream.json says each one's branch has now
# ({"<node>": {"rev": ..., "lastModified": ...}}); none moves without it.
"flake update")
  if [ -e "$STUB/upstream.json" ]; then
    jq --slurpfile up "$STUB/upstream.json" '.nodes |= with_entries(if $up[0][.key] then .value.locked += $up[0][.key] else . end)' flake.lock >flake.lock.new
    mv flake.lock.new flake.lock
  fi
  ;;
"flake lock")
  ref=$(grep -o 'nixos-[0-9][0-9]\.[0-9][0-9]' flake.nix | head -n1)
  jq --arg ref "$ref" '.nodes.nixpkgs.original.ref = $ref' flake.lock >flake.lock.new
  mv flake.lock.new flake.lock
  ;;
# A system's path names the host and the commit it was built at.
"build -L --no-link --print-out-paths .#nixosConfigurations."*)
  host=${5#.#nixosConfigurations.} && host=${host%%.*}
  [ ! -e "$STUB/build-fails.$host" ] || { echo "error: $host doesn't build" >&2 && exit 1; }
  echo "/nix/store/00000000000000000000000000000000-nixos-system-$host-$("$REAL_GIT" rev-parse --short=12 HEAD)"
  ;;
"build -L --no-link .#nixosConfigurations."*)
  host=${4#.#nixosConfigurations.} && host=${host%%.*}
  [ ! -e "$STUB/build-fails.$host" ] || { echo "error: $host doesn't build" >&2 && exit 1; }
  ;;
# A fleet's, from fleet.json at the checkout's commit (fleet_seed).
"eval --json .#ci")
  ! jq -e .evalFails fleet.json >/dev/null || { echo "error: the flake doesn't evaluate" >&2 && exit 1; }
  jq -c .ci fleet.json
  ;;
"eval --raw .#fleet.repository") jq -j .repository fleet.json ;;
"eval --raw .#nixosConfigurations."*".kernel.version")
  if grep -qw linuxPackages_7_3 hosts/a.nix; then echo 7.3.5; else echo 7.1.12; fi
  ;;
"eval --raw .#nixosConfigurations."*".vulnix.triageWhitelist") ;;
"eval --raw .#nixosConfigurations."*".vulnix.whitelist") cat vulnix-whitelist.toml 2>/dev/null || true ;;
"eval --inputs-from . --json nixpkgs#legacyPackages"*) echo '["7.1.12", "7.3.5", "7.4.1"]' ;;
"eval --inputs-from . --json github:NixOS/nixpkgs/"*) echo '["7.1.10", "7.3.1"]' ;;
"derivation show "*) echo '{"/nix/store/00000000000000000000000000000000-openssl-3.0.0.drv": {"env": {}, "inputDrvs": {}}}' ;;
"eval --raw .#fleet.system") printf x86_64-linux ;;
"eval --raw .#checks.x86_64-linux."*".drvPath")
  check=${3#.#checks.x86_64-linux.} && check=${check%.drvPath}
  if [ -e "$STUB/stale.$check" ]; then
    echo "error: the generated workflows are out of step; run \`nix run .#fleet -- upgrade\`:" >&2
    exit 1
  fi
  if [ -e "$STUB/broken.$check" ]; then
    echo "error: attribute 'runners' missing" >&2
    exit 1
  fi
  printf '/nix/store/00000000000000000000000000000000-%s.drv' "$check"
  ;;
*)
  echo "nix stub: no answer for $*" >&2
  exit 1
  ;;
esac
EOF

# vulnix, each run counted in $STUB/vulnix-runs, asks NVD for its feeds
# first, as it does on every run while NVD answers "not modified": NVD times
# out on a run when the next line of $STUB/nvd says timeout, and answers
# otherwise. Then it fails as a closure it can't read does when
# $STUB/vulnix-fails exists, or reports the case's report, less what a
# whitelist file names.
stub_file vulnix <<'EOF'
echo "$*" >>"$STUB/vulnix-runs"
answer=$(head -n 1 "$STUB/nvd" 2>/dev/null || true)
if [ -s "$STUB/nvd" ]; then
  tail -n +2 "$STUB/nvd" >"$STUB/nvd.rest" && mv "$STUB/nvd.rest" "$STUB/nvd"
fi
if [ "$answer" = timeout ]; then
  echo "Traceback (most recent call last):" >&2
  echo "requests.exceptions.ReadTimeout: HTTPSConnectionPool(host='nvd.nist.gov', port=443): Read timed out. (read timeout=10)" >&2
  exit 1
fi
if [ -e "$STUB/vulnix-fails" ]; then
  echo "vulnix: the closure can't be read" >&2
  exit 2
fi
for a in "$@"; do
  if [[ $a == *.toml ]] && grep -q CVE-2026-0001 "$a"; then
    echo '[]'
    exit 0
  fi
done
cat "${VULNIX_REPORT:-$STUB/vulnix.json}"
exit 2
EOF
stub_file cve-evidence <<'EOF'
echo "NVD's CPEs are another vendor's product"
EOF
stub_file sleep ':'
# curl: GitHub's keys, NVD, and Discord (the URL on stdin, kept in
# notice-urls, the body in argv). A webhook read from WEBHOOK_FILE reaches
# no command's environment.
stub_file curl <<'EOF'
if [ -n "${WEBHOOK_FILE:-}" ] && [ -n "${WEBHOOK:-}" ]; then echo "curl ran with WEBHOOK from WEBHOOK_FILE in its environment" >>"$JOB_PROBLEMS"; fi
case "$*" in
*"https://github.com/"*".keys") u=${!#} && u=${u##*/} && cat "$STUB/github-${u%.keys}.keys" ;;
*services.nvd.nist.gov*) while [ "$1" != -o ]; do shift; done && echo '{"totalResults": 1}' >"$2" ;;
*"--config -"*) cat >>"$STUB/notice-urls" && printf '%s\n' "$*" >>"$STUB/notices" ;;
*) exit 22 ;;
esac
EOF

# The pusher's client, as its tests show it answers.
stub_file updater-read-token <<'EOF'
echo token >>"$STUB/read-tokens"
printf '{"result": "ok", "token": "%s", "expires_at": "2099-01-01T00:00:00Z"}\n' "$READ_TOKEN"
EOF
stub_file updater-push <<'EOF'
{ printf updater-push; printf ' %q' "$@"; echo; } >>"$JOB_LOG"
[ -z "${GH_TOKEN:-}" ] || echo "updater-push ran with GH_TOKEN" >>"$JOB_PROBLEMS"
ref="" old="" new="" toplevel="" delete=false
while [ "$#" -gt 0 ]; do
  case "$1" in
  --task) [ "$2" = "$UPDATER_TASK" ] || echo "updater-push for task $2" >>"$JOB_PROBLEMS" && shift 2 ;;
  --ref) ref=$2 && shift 2 ;;
  --old) old=$2 && shift 2 ;;
  --new) new=$2 && shift 2 ;;
  --toplevel) toplevel=$2 && shift 2 ;;
  --delete) delete=true && shift ;;
  *) echo "updater-push: $1?" >>"$JOB_PROBLEMS" && exit 2 ;;
  esac
done
[[ $old =~ ^[0-9a-f]{40}$ ]] || echo "updater-push --old $old isn't a commit id" >>"$JOB_PROBLEMS"
$delete || [[ $new =~ ^[0-9a-f]{40}$ ]] || echo "updater-push --new $new isn't a commit id" >>"$JOB_PROBLEMS"
[ "$("$REAL_GIT" -C "$ORIGIN" rev-parse -q --verify "$ref" || echo 0000000000000000000000000000000000000000)" = "$old" ] ||
  echo "updater-push --old $old isn't where $ref is" >>"$JOB_PROBLEMS"
# A deploy branch, as the pusher's rules take one: a commit on master, and
# the system built from it.
if [[ $ref == refs/heads/deploy/* ]]; then
  "$REAL_GIT" -C "$ORIGIN" merge-base --is-ancestor "$new" refs/heads/master 2>/dev/null ||
    echo "updater-push $ref --new $new isn't on master" >>"$JOB_PROBLEMS"
  [[ $toplevel =~ ^/nix/store/[0-9a-z]{32}-[^/]+$ ]] || echo "updater-push $ref without the system built (--toplevel $toplevel)" >>"$JOB_PROBLEMS"
elif [ -n "$toplevel" ]; then
  echo "updater-push $ref with --toplevel" >>"$JOB_PROBLEMS"
fi
if [ -e "$STUB/refuse" ]; then
  echo '{"result": "refused", "reasons": ["refused by the test"]}'
  exit 1
fi
if [ "$UPDATER_APPLY" = 1 ]; then
  if $delete; then "$REAL_GIT" push -q "$ORIGIN" ":$ref"; else "$REAL_GIT" push -q --force "$ORIGIN" "$new:$ref"; fi
  result=pushed
else
  result=dry-run
fi
jq -nc --arg result "$result" --arg ref "$ref" --arg old "$old" --arg new "${new:-0000000000000000000000000000000000000000}" --argjson delete "$delete" \
  '{result: $result, updates: [{ref: $ref, old: $old, new: $new, delete: $delete, proposal: ($ref | startswith("refs/heads/update/"))}]}'
EOF
# --find answers with the proposal's pull request open, or with none when
# $STUB/proposal-closed says a person closed it, with that pull request as
# declined when $STUB/declined names it, or with the pusher's refusal
# when $STUB/find-refused exists; whatever the apply, as the pusher does.
stub_file updater-propose <<'EOF'
{ printf updater-propose; printf ' %q' "$@"; echo; } >>"$JOB_LOG"
[ -z "${GH_TOKEN:-}" ] || echo "updater-propose ran with GH_TOKEN" >>"$JOB_PROBLEMS"
find=false
while [ "$#" -gt 0 ]; do
  case "$1" in
  --body-file) cp "$2" "$STUB/proposal-body.md" && shift 2 ;;
  --issue-body-file) cp "$2" "$STUB/proposal-issue.md" && shift 2 ;;
  --close) shift ;;
  --find) find=true && shift ;;
  --task | --head | --base | --title | --comment) shift 2 ;;
  *) echo "updater-propose: $1?" >>"$JOB_PROBLEMS" && exit 2 ;;
  esac
done
if $find; then
  if [ -e "$STUB/find-refused" ]; then echo '{"result": "refused", "reasons": ["refused by the test"]}' && exit 1; fi
  if [ -e "$STUB/proposal-closed" ]; then echo '{"result": "ok", "action": "none"}'; else echo '{"result": "ok", "action": "found", "kind": "pull request", "number": 7}'; fi |
    jq -c --arg declined "$(cat "$STUB/declined" 2>/dev/null)" 'if $declined == "" then . else .declined = ($declined | tonumber) end'
  exit 0
fi
if [ "$UPDATER_APPLY" = 1 ]; then echo '{"result": "ok", "action": "opened"}'; else echo '{"result": "dry-run"}'; fi
EOF

# GitHub's answers.
api() { # <path> <json>
  printf '%s\n' "$2" >"$STUB/api/${1//\//_}.json"
}
bot() { # <after> <timestamp>
  jq -nc --arg after "$1" --arg t "$2" '{after: $after, timestamp: $t, actor: {login: "nixos-channel-bot"}}'
}
api repos/NixOS/nixpkgs/activity "[$(bot "$NIXPKGS_NEWEST" 2026-11-30T20:00:00Z), $(bot "$NIXPKGS_NEW" 2026-11-29T10:00:00Z), $(bot "$NIXPKGS_OLDER" 2026-11-01T00:00:00Z)]"
api repos/NixOS/nixpkgs/compare/nixos-26.11..."$NIXPKGS_PIN" '{"status": "behind"}'
api repos/NixOS/nixpkgs/compare/nixos-26.11..."$NIXPKGS_ELSEWHERE" '{"status": "diverged"}'
api repos/ethpandaops/nixos-modules '{"default_branch": "master"}'
api repos/ethpandaops/nixos-modules/commits "[{\"sha\": \"$MODULES_NEW\", \"commit\": {\"committer\": {\"date\": \"2026-11-30T00:00:00Z\"}}}]"
api repos/ethpandaops/nixos-modules/commits/"$MODULES_NEW"/check-runs '{"check_runs": [{"conclusion": "success"}]}'
api repos/ethpandaops/nixos-modules/compare/master..."$MODULES_PIN" '{"status": "behind"}'
for rev in "$MODULES_NEW" "$MODULES_PIN"; do
  api repos/ethpandaops/nixos-modules/compare/"$MODULES_OLD...$rev" '{"commits": [{"commit": {"message": "fleet: a change\n\nwith a body"}}]}'
done
api user/1001 '{"login": "alice"}'
api repos/NixOS/nixpkgs/git/ref/tags/26.11 "{\"object\": {\"type\": \"tag\", \"sha\": \"$TAG\"}}"
api repos/NixOS/nixpkgs/git/tags/"$TAG" '{"tagger": {"date": "2026-10-01T00:00:00Z"}}'
api repos/example/fleet-a/issues '[]'
echo '[]' >"$STUB/pr-list.json"
jq -n '[{name: "openssl-3.0.0", pname: "openssl", version: "3.0.0", derivation: "/nix/store/00000000000000000000000000000000-openssl-3.0.0.drv",
  affected_by: ["CVE-2026-0001"], cvssv3_basescore: {"CVE-2026-0001": 9.8}}]' >"$STUB/vulnix.json"
echo '[]' >"$STUB/vulnix-clear.json"
ssh-keygen -q -t ed25519 -N '' -C alice-old -f "$STUB/alice-old"
ssh-keygen -q -t ed25519 -N '' -C alice-new -f "$STUB/alice-new"
cp "$STUB/alice-new.pub" "$STUB/github-alice.keys"
WEBHOOK="https://discord.com/api/webhooks/123456789012345678/$(printf 'a%.0s' {1..68})"

# seed <case> [command]: the case's origin with master: a host repo, plus
# what the command adds in it.
seed() {
  local src=$WORK/$1/src
  mkdir -p "$src/hosts" "$src/keys"
  (
    cd "$src" || exit 1
    git init -q -b master
    printf '%s\n' '{' '  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";' \
      '  inputs.nixos-modules.url = "github:ethpandaops/nixos-modules";' '  outputs = _: { };' '}' >flake.nix
    jq -n --arg np "$NIXPKGS_OLD" --arg nm "$MODULES_OLD" '{nodes: {
      nixpkgs: {locked: {type: "github", owner: "NixOS", repo: "nixpkgs", rev: $np, lastModified: 100},
        original: {type: "github", owner: "NixOS", repo: "nixpkgs", ref: "nixos-26.11"}},
      "nixos-modules": {locked: {type: "github", owner: "ethpandaops", repo: "nixos-modules", rev: $nm, lastModified: 100},
        original: {type: "github", owner: "ethpandaops", repo: "nixos-modules"}},
      root: {inputs: {nixpkgs: "nixpkgs", "nixos-modules": "nixos-modules"}}}, root: "root", version: 7}' >flake.lock
    echo '{ pkgs, ... }: { boot.kernelPackages = pkgs.linuxPackages_7_1; }' >hosts/a.nix
    cp "$STUB/alice-old.pub" keys/alice.keys
    echo '{"alice": 1001}' >keys/github-ids.json
    if [ "$#" -gt 1 ]; then "${@:2}"; fi
    git add -A
    git commit -q -m start
  ) || exit 1
  git init -q --bare "$WORK/$1/origin.git"
  git -C "$src" push -q "$WORK/$1/origin.git" master
}

# nested: a flake below the root that takes the root by path, one that takes
# another path, and one that takes none.
nested() {
  mkdir -p sub other aside
  echo '{ inputs.root.url = "path:.."; outputs = _: { }; }' >sub/flake.nix
  jq '.nodes.root0 = {locked: {type: "path", path: ".."}, original: {type: "path", path: ".."}, parent: []}
    | .nodes.root.inputs = {root: "root0"}' flake.lock >sub/flake.lock
  cp flake.nix flake.lock other/
  cp sub/flake.nix aside/
  jq '.nodes.root0.locked.path = "../other" | .nodes.root0.original.path = "../other"' sub/flake.lock >aside/flake.lock
}

# with_branch <case> <branch>: a proposal on the origin, one commit past master.
with_branch() {
  git -C "$WORK/$1/src" switch -q -c "$2" master
  echo "$2" >"$WORK/$1/src/proposal.txt"
  git -C "$WORK/$1/src" add proposal.txt
  git -C "$WORK/$1/src" commit -q -m "$2"
  git -C "$WORK/$1/src" push -q "$WORK/$1/origin.git" "$2"
  git -C "$WORK/$1/src" switch -q master
}

# checkouts <case>: GitHub Actions' clone, on master, of an origin of its
# own (gha-origin.git), and the updater's checkout as updater-run leaves
# it: every branch of origin.git fetched, master's tip detached, and an
# origin the task can't fetch from or push to.
checkouts() {
  git clone -q --mirror "$WORK/$1/origin.git" "$WORK/$1/gha-origin.git"
  git clone -q "$WORK/$1/gha-origin.git" "$WORK/$1/gha"
  git init -q "$WORK/$1/updater"
  git -C "$WORK/$1/updater" remote add origin "$WORK/$1/no-credential.git"
  git -C "$WORK/$1/updater" fetch -q "$WORK/$1/origin.git" '+refs/heads/*:refs/remotes/origin/*'
  git -C "$WORK/$1/updater" checkout -q --detach refs/remotes/origin/master
}

# run <case> <mode> <exit status> [VAR=value...] <job> [args...]: the job
# in the case's checkout for the mode; its output in OUT, its commands in
# $WORK/<case>/<mode>.log.
run() {
  local case=$1 mode=$2 want=$3 env
  shift 3
  if [ "$mode" = gha ]; then
    env=(-u UPDATER_TASK GH_TOKEN=gha-token WANT_TOKEN=gha-token GITHUB_SERVER_URL=https://github.com
      GITHUB_STEP_SUMMARY="$WORK/$case/step-summary.md")
  else
    env=(-u GH_TOKEN -u GITHUB_STEP_SUMMARY -u GITHUB_OUTPUT UPDATER_TASK=daily UPDATER_REPOSITORY=fleet-a UPDATER_APPLY=1
      UPDATER_DEFAULT_BRANCH=master UPDATER_PROPOSAL_PREFIX=refs/heads/update/ UPDATER_GIT_URL=https://github.com
      UPDATER_SUMMARY="$WORK/$case/summary.md" UPDATER_FACTS="$WORK/$case/facts.json" WANT_TOKEN="$READ_TOKEN" ORIGIN="$WORK/$case/origin.git")
  fi
  : >"$JOB_PROBLEMS"
  : >"$WORK/$case/$mode.log"
  rm -f "$STUB/read-tokens" "$STUB/notices" "$STUB/notice-urls" "$STUB/pr-body.md" "$STUB/proposal-body.md" "$STUB/proposal-issue.md" "$WORK/$case/facts.json"
  cd "$WORK/$case/$mode" || exit 1
  expect_exit "$want" env "${env[@]}" GH_REPO=example/fleet-a JOB_LOG="$WORK/$case/$mode.log" "$@"
  cd "$WORK" || exit 1
  if [ -s "$JOB_PROBLEMS" ]; then fail_case "$(cat "$JOB_PROBLEMS")"; fi
  if [ "$mode" = updater ]; then
    expect_no_out "$READ_TOKEN"
    ! grep -qF "$READ_TOKEN" "$WORK/$case/$mode.log" || fail_case "the read token is in a command's arguments"
    # No credential, so nothing of git's own reaches the remote, and
    # nothing reads pull requests or issues, nor writes anything, with gh.
    expect_none "$case" updater '^git (fetch|push|pull|ls-remote)|^gh (workflow|pr|issue)|^gh api repos/example/fleet-a/issues'
  fi
}

# log <case> <mode>: the commands that run issued.
log() { cat "$WORK/$1/$2.log"; }
# expect_line <case> <mode> <line>: the run issued exactly this command.
expect_line() {
  grep -qxF -- "$3" "$WORK/$1/$2.log" || {
    fail_case "no command $3"
    sed 's/^/    | /' "$WORK/$1/$2.log" | tail -n 20
  }
}
# expect_part <case> <mode> <text>: a command the run issued has this text.
expect_part() {
  grep -qF -- "$3" "$WORK/$1/$2.log" || {
    fail_case "no command with $3"
    sed 's/^/    | /' "$WORK/$1/$2.log" | tail -n 20
  }
}
# expect_none <case> <mode> <regex>: no command the run issued matches it.
expect_none() {
  ! grep -qE -- "$3" "$WORK/$1/$2.log" || {
    fail_case "commands match /$3/, and mustn't:"
    grep -E -- "$3" "$WORK/$1/$2.log" | sed 's/^/    | /'
  }
}
# expect_fact <case> <name> <JSON value, or null for none>: the fact the
# case's last updater run reported.
expect_fact() {
  local got
  got=$(jq -c --arg name "$2" '.[$name]' "$WORK/$1/facts.json" 2>/dev/null || echo null)
  [ "$got" = "$3" ] || fail_case "fact $2 is $got, want $3"
}
# q <args...>: how the log writes these arguments.
q() { printf '%q ' "$@" | sed 's/ $//'; }
# tip <case> <ref> [gha]: the updater's (or GitHub Actions') origin's ref,
# or nothing.
tip() { git -C "$WORK/$1/${3:+gha-}origin.git" rev-parse -q --verify "$2" || true; }

# check_gha <case>: the case's GitHub Actions run issued the git and gh
# commands in fixtures/jobs/<case>.gha (or, with JOBS_RECORD=1, those are
# written there).
check_gha() {
  local want=$FIXTURES/$1.gha got=$WORK/$1/gha.recorded
  grep -E '^(git|gh) ' "$WORK/$1/gha.log" | sed -E "s#$TMPDIR/tmp\\.[A-Za-z0-9]+#<tmp>#g" >"$got"
  [ -s "$got" ] || fail_case "the GitHub Actions run issued no git or gh command"
  if [ -n "${JOBS_RECORD:-}" ]; then
    mkdir -p "$FIXTURES" && cp "$got" "$want"
  elif ! diff -u "$want" "$got" >"$WORK/diff"; then
    fail_case "the GitHub Actions run's git and gh commands aren't those of $1.gha:"
    sed 's/^/    | /' "$WORK/diff" | head -n 40
  fi
}

has() { [[ " $MODES " == *" $1 "* ]]; }

# ---------------------------------------------------------------- update-nixpkgs

seed nixpkgs-push && checkouts nixpkgs-push
start=$(tip nixpkgs-push refs/heads/master)
if has gha; then
  case_ "update-nixpkgs in GitHub Actions: pushes and dispatches check, as before"
  run nixpkgs-push gha 0 update-nixpkgs --build a
  check_gha nixpkgs-push
fi
if has updater; then
  case_ "update-nixpkgs under the updater: the pusher moves master from the tip the run read"
  run nixpkgs-push updater 0 update-nixpkgs --build a
  new=$(git -C "$WORK/nixpkgs-push/updater" rev-parse HEAD)
  expect_line nixpkgs-push updater "updater-push $(q --task daily --ref refs/heads/master --old "$start" --new "$new")"
  [ "$(tip nixpkgs-push refs/heads/master)" = "$new" ] || fail_case "master isn't at the job's commit"
  [ "$(git -C "$WORK/nixpkgs-push/updater" rev-parse refs/remotes/origin/master)" = "$new" ] ||
    fail_case "the checkout's origin/master didn't move with the push"
  expect_line nixpkgs-push updater "nix $(q flake lock --override-input nixpkgs "github:NixOS/nixpkgs/$NIXPKGS_NEW")"
  [ "$(wc -l <"$STUB/read-tokens")" = 1 ] || fail_case "asked the pusher for $(wc -l <"$STUB/read-tokens") read tokens, want 1"

  case_ "update-nixpkgs: the lock of a nested flake that takes the root by path moves with the root's, and no other"
  seed nixpkgs-nested nested && checkouts nixpkgs-nested
  run nixpkgs-nested updater 0 update-nixpkgs --build a
  at() { git -C "$WORK/nixpkgs-nested/updater" show "HEAD:$1" | jq -r .nodes.nixpkgs.locked.rev; }
  [ "$(at flake.lock) $(at sub/flake.lock) $(at other/flake.lock) $(at aside/flake.lock)" = "$NIXPKGS_NEW $NIXPKGS_NEW $NIXPKGS_OLD $NIXPKGS_OLD" ] ||
    fail_case "locks at $(at flake.lock) $(at sub/flake.lock) $(at other/flake.lock) $(at aside/flake.lock)"

  case_ "update-nixpkgs under the updater, as a dry run: succeeds, and nothing moves"
  seed nixpkgs-dry && checkouts nixpkgs-dry
  start=$(tip nixpkgs-dry refs/heads/master)
  run nixpkgs-dry updater 0 UPDATER_APPLY=0 update-nixpkgs --build a
  expect_out '"result": ?"dry-run"'
  [ "$(tip nixpkgs-dry refs/heads/master)" = "$start" ] || fail_case "a dry run moved master"
  [ "$(git -C "$WORK/nixpkgs-dry/updater" rev-parse refs/remotes/origin/master)" = "$start" ] || fail_case "a dry run moved origin/master"

  case_ "update-nixpkgs under the updater: a refused push fails the run"
  seed nixpkgs-refused && checkouts nixpkgs-refused
  touch "$STUB/refuse"
  run nixpkgs-refused updater 1 update-nixpkgs --build a
  rm "$STUB/refuse"
  expect_out "pusher didn't move refs/heads/master"
fi

seed nixpkgs-pr && with_branch nixpkgs-pr update/update-nixpkgs-555555555555 &&
  with_branch nixpkgs-pr update/update-nixpkgs-extra-555555555555 && checkouts nixpkgs-pr
if has gha; then
  case_ "update-nixpkgs --mode pr in GitHub Actions: force-pushes its branch and opens a pull request, as before"
  run nixpkgs-pr gha 0 update-nixpkgs --build a --mode pr
  check_gha nixpkgs-pr
fi
if has updater; then
  case_ "update-nixpkgs --mode pr under the updater: a branch for the release, its pull request, the superseded one closed and deleted"
  superseded=$(tip nixpkgs-pr refs/heads/update/update-nixpkgs-555555555555)
  other=$(tip nixpkgs-pr refs/heads/update/update-nixpkgs-extra-555555555555)
  run nixpkgs-pr updater 0 update-nixpkgs --build a --mode pr
  new=$(git -C "$WORK/nixpkgs-pr/updater" rev-parse HEAD)
  head=refs/heads/update/update-nixpkgs-${NIXPKGS_NEW:0:12}
  expect_line nixpkgs-pr updater "updater-push $(q --task daily --ref "$head" --old "$ZERO" --new "$new")"
  expect_part nixpkgs-pr updater "updater-propose $(q --task daily --head "$head" --base master \
    --title "flake.lock: nixpkgs nixos-26.11 ${NIXPKGS_OLD:0:12}..${NIXPKGS_NEW:0:12}" --body-file)"
  expect_line nixpkgs-pr updater "updater-propose $(q --task daily --close --head refs/heads/update/update-nixpkgs-555555555555 --base master --comment "Superseded by ${head#refs/heads/}.")"
  expect_line nixpkgs-pr updater "updater-push $(q --task daily --ref refs/heads/update/update-nixpkgs-555555555555 --old "$superseded" --delete)"
  [ "$(tip nixpkgs-pr "$head")" = "$new" ] && [ -z "$(tip nixpkgs-pr refs/heads/update/update-nixpkgs-555555555555)" ] ||
    fail_case "the proposal isn't at the new branch alone"
  # update-nixpkgs-extra is another job's name; its branch isn't this job's.
  [ "$(tip nixpkgs-pr refs/heads/update/update-nixpkgs-extra-555555555555)" = "$other" ] || fail_case "another job's proposal moved"
  [ "$(tip nixpkgs-pr refs/heads/master)" = "$(git -C "$WORK/nixpkgs-pr/src" rev-parse master)" ] || fail_case "master moved"
  grep -qxF "<!-- proposal: ${head#refs/heads/} -> master -->" "$STUB/proposal-issue.md" || fail_case "the issue's text has no marker"
  grep -q 'Land this as your own signed commit' "$STUB/proposal-body.md" || fail_case "the pull request doesn't say how to land it signed"

  case_ "update-nixpkgs --mode pr under the updater, again: the branch for the release stays, its pull request is updated"
  git -C "$WORK/nixpkgs-pr/updater" checkout -q --detach refs/remotes/origin/master
  run nixpkgs-pr updater 0 update-nixpkgs --build a --mode pr
  expect_none nixpkgs-pr updater '^updater-push'
  expect_part nixpkgs-pr updater "updater-propose $(q --task daily --head "$head" --base master --title)"
  [ "$(tip nixpkgs-pr "$head")" = "$new" ] || fail_case "the proposal's branch was rewritten"
fi

if has updater; then
  case_ "UPDATER_NOW is update-nixpkgs' clock: the release a day older than it"
  seed nixpkgs-now && checkouts nixpkgs-now
  run nixpkgs-now updater 0 UPDATER_NOW="$("$REAL_DATE" -u -d 2026-11-30T00:00:00Z +%s)" update-nixpkgs --build a
  expect_part nixpkgs-now updater 2026-11-29T00:00:00Z
  expect_none nixpkgs-now updater 2026-11-30T12:00:00Z
  expect_line nixpkgs-now updater "nix $(q flake lock --override-input nixpkgs "github:NixOS/nixpkgs/$NIXPKGS_OLDER")"

  case_ "UPDATER_NOW that isn't epoch seconds stops the run"
  seed nixpkgs-badnow && checkouts nixpkgs-badnow
  run nixpkgs-badnow updater nonzero UPDATER_NOW=yesterday update-nixpkgs --build a
  expect_out 'UPDATER_NOW is "yesterday", not epoch seconds' && expect_none nixpkgs-badnow updater '^(gh|nix|updater-push) '

  case_ "UPDATER_PIN_NIXPKGS: the pinned release, once GitHub says the channel has it, and nothing looked up"
  seed nixpkgs-pin && checkouts nixpkgs-pin
  run nixpkgs-pin updater 0 UPDATER_PIN_NIXPKGS="$NIXPKGS_PIN" update-nixpkgs --build a
  expect_line nixpkgs-pin updater "gh $(q api "repos/NixOS/nixpkgs/compare/nixos-26.11...$NIXPKGS_PIN" --jq .status)"
  expect_line nixpkgs-pin updater "nix $(q flake lock --override-input nixpkgs "github:NixOS/nixpkgs/$NIXPKGS_PIN")"
  expect_none nixpkgs-pin updater 'activity'

  case_ "UPDATER_PIN_NIXPKGS that the channel doesn't have, or that isn't a commit, stops the run before anything changes"
  seed nixpkgs-badpin && checkouts nixpkgs-badpin
  run nixpkgs-badpin updater 1 UPDATER_PIN_NIXPKGS="$NIXPKGS_ELSEWHERE" update-nixpkgs --build a
  expect_out "isn't a commit of NixOS/nixpkgs's nixos-26.11 \\(GitHub says it's diverged\\)"
  expect_none nixpkgs-badpin updater '^(nix flake lock|updater-push)'
  run nixpkgs-badpin updater 1 UPDATER_PIN_NIXPKGS=nixos-26.11 update-nixpkgs --build a
  expect_out 'UPDATER_PIN_NIXPKGS is "nixos-26.11", not a full commit id' && expect_none nixpkgs-badpin updater '^(gh|nix flake lock|updater-push)'
fi

# ---------------------------------------------------------------- bump-modules

fleet_nix() { echo '{ }' >fleet.nix; }
seed modules-push fleet_nix && checkouts modules-push
if has gha; then
  case_ "bump-modules in GitHub Actions, generated files in step: pushes and dispatches check, as before"
  run modules-push gha 0 bump-modules --build a
  check_gha modules-push
fi
if has updater; then
  case_ "bump-modules under the updater, generated files in step: the pusher moves master"
  start=$(tip modules-push refs/heads/master)
  run modules-push updater 0 bump-modules --build a
  expect_line modules-push updater "updater-push $(q --task daily --ref refs/heads/master --old "$start" --new "$(git -C "$WORK/modules-push/updater" rev-parse HEAD)")"
  expect_line modules-push updater "nix $(q eval --raw .#checks.x86_64-linux.workflows.drvPath)"
  expect_line modules-push updater "nix $(q eval --raw .#checks.x86_64-linux.agents.drvPath)"
  expect_none modules-push updater '^updater-propose'
  # The checks for its commits share one read token.
  [ "$(wc -l <"$STUB/read-tokens")" = 1 ] || fail_case "asked the pusher for $(wc -l <"$STUB/read-tokens") read tokens, want 1"
  # Landed, so nothing waits.
  expect_fact modules-push upstream_check_ok true
  expect_fact modules-push waiting_since 0

  case_ "bump-modules under the updater with apply off: the push is a dry run, so the fleet still waits"
  seed modules-dry fleet_nix && checkouts modules-dry
  run modules-dry updater 0 UPDATER_APPLY=0 bump-modules --build a
  expect_out 'dry-run'
  # Since its one commit after the locked one, which passed; no minimum age.
  expect_fact modules-dry waiting_since "$("$REAL_DATE" -u -d 2026-11-30T00:00:00Z +%s)"
  expect_fact modules-dry upstream_check_ok true

  case_ "UPDATER_PIN_MODULES: the pinned commit, once GitHub says it's on the default branch, and no other looked at"
  seed modules-pin fleet_nix && checkouts modules-pin
  run modules-pin updater 0 UPDATER_PIN_MODULES="$MODULES_PIN" bump-modules --build a
  expect_line modules-pin updater "gh $(q api "repos/ethpandaops/nixos-modules/compare/master...$MODULES_PIN" --jq .status)"
  expect_line modules-pin updater "nix $(q flake lock --override-input nixos-modules "github:ethpandaops/nixos-modules/$MODULES_PIN")"
  expect_none modules-pin updater 'nixos-modules/commits'
  # A replay says nothing about what the default branch has now.
  expect_fact modules-pin waiting_since null
  expect_fact modules-pin upstream_check_ok null
fi

if [ -z "${JOBS_RECORD:-}" ]; then
  touch "$STUB/stale.workflows"
  seed modules-stale fleet_nix && checkouts modules-stale
  for mode in $MODES; do
    case_ "bump-modules in $mode, generated files out of step: proposes, saying to run fleet upgrade, and lands nothing"
    start=$(tip modules-stale refs/heads/master "${mode/updater/}")
    run modules-stale "$mode" 0 bump-modules --build a
    [ "$(tip modules-stale refs/heads/master "${mode/updater/}")" = "$start" ] || fail_case "master moved"
    if [ "$mode" = gha ]; then
      expect_line modules-stale gha "git $(q push --force origin HEAD:refs/heads/bump-nixos-modules)"
      expect_line modules-stale gha "gh $(q workflow run check.yaml --ref bump-nixos-modules)"
      body=$STUB/pr-body.md branch=bump-nixos-modules
    else
      branch=update/bump-nixos-modules-${MODULES_NEW:0:12}
      expect_line modules-stale updater "updater-push $(q --task daily --ref "refs/heads/$branch" --old "$ZERO" --new "$(git -C "$WORK/modules-stale/updater" rev-parse HEAD)")"
      expect_none modules-stale updater "^updater-push .*refs/heads/master"
      body=$STUB/proposal-body.md
    fi
    if ! grep -q 'nix run .#fleet -- upgrade' "$body" || ! grep -q "$branch" "$body" || ! grep -q 'checks.workflows' "$body"; then
      fail_case "the proposal doesn't say to run fleet upgrade on $branch: $(cat "$body" 2>/dev/null)"
    fi

    case_ "bump-modules in $mode, generated files out of step, again: the proposal has the commit, so it's left for the person"
    if [ "$mode" = gha ]; then
      git -C "$WORK/modules-stale/gha" reset -q --hard origin/master
    else
      git -C "$WORK/modules-stale/updater" checkout -q --detach refs/remotes/origin/master
    fi
    proposal=$(tip modules-stale "refs/heads/$branch" "${mode/updater/}")
    [ -n "$proposal" ] || fail_case "there's no $branch"
    run modules-stale "$mode" 0 bump-modules --build a
    expect_out "$branch already has ${MODULES_NEW:0:12}"
    expect_none modules-stale "$mode" '^(git push|gh workflow|gh pr|updater-push)|^updater-propose (.* )?--(title|close)'
    [ "$(tip modules-stale "refs/heads/$branch" "${mode/updater/}")" = "$proposal" ] || fail_case "the proposal's branch was rewritten"
    if [ "$mode" = updater ]; then
      # The pusher said its pull request is open: that's what left it.
      expect_line modules-stale updater "updater-propose $(q --task daily --find --head "refs/heads/$branch" --base master)"

      case_ "bump-modules under the updater, its proposal closed with the branch left: proposed again, from that branch as it is"
      git -C "$WORK/modules-stale/updater" checkout -q -f --detach refs/remotes/origin/master
      touch "$STUB/proposal-closed"
      run modules-stale updater 0 bump-modules --build a
      rm "$STUB/proposal-closed"
      expect_out "$branch is there already"
      expect_part modules-stale updater "updater-propose $(q --task daily --head "refs/heads/$branch" --base master --title)"
      expect_none modules-stale updater '^updater-push'
      [ "$(tip modules-stale "refs/heads/$branch")" = "$proposal" ] || fail_case "the proposal's branch was rewritten"

      case_ "bump-modules under the updater, when the pusher won't say whether the proposal is open: fails, and proposes nothing"
      git -C "$WORK/modules-stale/updater" checkout -q -f --detach refs/remotes/origin/master
      touch "$STUB/find-refused"
      run modules-stale updater 1 bump-modules --build a
      rm "$STUB/find-refused"
      expect_out "the updater's pusher didn't say whether $branch is proposed"
      expect_none modules-stale updater '^updater-push|^updater-propose (.* )?--(title|close)'
    fi
  done
  rm "$STUB/stale.workflows"

  touch "$STUB/broken.agents"
  seed modules-broken fleet_nix && checkouts modules-broken
  for mode in $MODES; do
    case_ "bump-modules in $mode, a fleet check that doesn't evaluate for another reason: fails, and nothing is pushed or proposed"
    run modules-broken "$mode" 1 bump-modules --build a
    expect_out "checks.agents doesn't evaluate" && expect_out "attribute 'runners' missing"
    expect_none modules-broken "$mode" '^(git push|gh workflow|gh pr|updater-push|updater-propose)'
  done
  rm "$STUB/broken.agents"
fi

# A lookup GitHub doesn't answer is no answer, not "no commit passed".
seed modules-unread fleet_nix && checkouts modules-unread
for mode in $MODES; do
  for lookup in commits/"$MODULES_NEW"/check-runs commits; do
    case_ "bump-modules in $mode, GitHub not answering for nixos-modules/${lookup##*/}: fails, saying so, and moves nothing"
    answer=$STUB/api/repos_ethpandaops_nixos-modules_${lookup//\//_}.json
    mv "$answer" "$WORK/held.json"
    run modules-unread "$mode" 1 bump-modules --build a
    mv "$WORK/held.json" "$answer"
    expect_out "::error::couldn't read"
    expect_none modules-unread "$mode" '^(nix flake lock|git push|gh workflow|gh pr|updater-push|updater-propose)'
  done
done

# The facts under the updater, on a default branch with more history than
# the other cases': newest first, a commit whose check still runs, one whose
# check failed (both newer than the minimum age), the new commit, one that
# passed, one that failed, the locked one, and an older one that passed.
# The fleet has waited since the oldest commit after its locked one that
# passed (not the newest, nor one that failed, nor the locked one or older)
# was 24 hours old; the newest completed check, past the one still running,
# failed.
if [ -z "${JOBS_RECORD:-}" ]; then
  epoch() { "$REAL_DATE" -u -d "$1" +%s; }
  C_RUNNING=$(sha b) C_RED=$(sha c) C_PASSED=$(sha d) C_FAILED=$(sha e) C_ANCIENT=$(sha f)
  locked_at=$(epoch 2026-11-27T00:00:00Z)
  api repos/ethpandaops/nixos-modules/commits "$(
    for c in "$C_RUNNING 2026-12-01T10:00:00Z" "$C_RED 2026-12-01T06:00:00Z" "$MODULES_NEW 2026-11-30T00:00:00Z" \
      "$C_PASSED 2026-11-28T18:00:00Z" "$C_FAILED 2026-11-28T00:00:00Z" "$MODULES_OLD 2026-11-27T00:00:00Z" "$C_ANCIENT 2026-11-20T00:00:00Z"; do
      jq -nc --arg sha "${c% *}" --arg date "${c#* }" '{sha: $sha, commit: {committer: {date: $date}}}'
    done | jq -sc .
  )"
  checks() { api "repos/ethpandaops/nixos-modules/commits/$1/check-runs" "$(jq -nc --argjson c "$2" '{check_runs: [$c[] | {conclusion: .}]}')"; }
  checks "$C_RUNNING" '[null]'
  checks "$C_RED" '["failure"]'
  checks "$C_PASSED" '["failure", "success"]'
  checks "$C_FAILED" '["failure"]'
  checks "$MODULES_OLD" '["success"]'
  checks "$C_ANCIENT" '["success"]'
  epoch 2026-11-30T00:00:00Z >"$STUB/modified.$MODULES_NEW"
  locked_nov27() { jq --argjson t "$locked_at" '.nodes["nixos-modules"].locked.lastModified = $t' flake.lock >lock.new && mv lock.new flake.lock; }
  seed modules-waiting locked_nov27 && checkouts modules-waiting
  waited=$(($(epoch 2026-11-28T18:00:00Z) + 24 * 3600))

  if has gha; then
    case_ "bump-modules in GitHub Actions looks up no facts"
    run modules-waiting gha 0 bump-modules --build a --mode pr --min-age-hours 24
    expect_none modules-waiting gha 'per_page=20|since='
    for c in "$C_RUNNING" "$C_RED" "$C_PASSED" "$C_FAILED"; do expect_none modules-waiting gha "commits/$c"; done
  fi
  if has updater; then
    case_ "bump-modules under the updater, proposing: waiting since the oldest newer commit that passed was old enough, and master red"
    run modules-waiting updater 0 bump-modules --build a --mode pr --min-age-hours 24
    expect_part modules-waiting updater "updater-propose $(q --task daily --head "refs/heads/update/bump-nixos-modules-${MODULES_NEW:0:12}" --base master --title)"
    expect_fact modules-waiting waiting_since "$waited"
    expect_fact modules-waiting upstream_check_ok false
    expect_out "the newest completed check failed, at ${C_RED:0:12}"

    case_ "bump-modules under the updater, its proposal open: still waiting since then"
    git -C "$WORK/modules-waiting/updater" checkout -q -f --detach refs/remotes/origin/master
    run modules-waiting updater 0 bump-modules --build a --mode pr --min-age-hours 24
    expect_out "already has ${MODULES_NEW:0:12}"
    expect_fact modules-waiting waiting_since "$waited"
    expect_fact modules-waiting upstream_check_ok false

    for c in "$C_RED" "$C_FAILED"; do
      case_ "bump-modules under the updater, GitHub not answering for ${c:0:12}'s checks: that fact left out, and the bump goes on"
      git -C "$WORK/modules-waiting/updater" checkout -q -f --detach refs/remotes/origin/master
      touch "$STUB/api/repos_ethpandaops_nixos-modules_commits_${c}_check-runs.json.fail"
      run modules-waiting updater 0 bump-modules --build a --mode pr --min-age-hours 24
      rm "$STUB/api/repos_ethpandaops_nixos-modules_commits_${c}_check-runs.json.fail"
      expect_out "::warning::couldn't read the check runs of ethpandaops/nixos-modules commit ${c:0:12}"
      expect_out "already has ${MODULES_NEW:0:12}"
      if [ "$c" = "$C_RED" ]; then
        expect_fact modules-waiting upstream_check_ok null
        expect_fact modules-waiting waiting_since "$waited"
      else
        expect_fact modules-waiting upstream_check_ok false
        expect_fact modules-waiting waiting_since null
      fi
    done
  fi
  rm "$STUB/modified.$MODULES_NEW"
  api repos/ethpandaops/nixos-modules/commits "[{\"sha\": \"$MODULES_NEW\", \"commit\": {\"committer\": {\"date\": \"2026-11-30T00:00:00Z\"}}}]"
fi

# ---------------------------------------------------------------- refresh-keys

# keys_at <origin> <ref>: alice's pinned keys at the ref by their comments
# (alice-old, alice-new), or "missing" when the ref has no keys/alice.keys.
keys_at() {
  git -C "$1" cat-file -e "$2:keys/alice.keys" 2>/dev/null || {
    echo missing
    return
  }
  git -C "$1" show "$2:keys/alice.keys" | awk '{print $3}' | paste -sd ' ' -
}
# origin_of <case> <mode>: the origin the mode's run writes to.
origin_of() { if [ "$2" = gha ]; then echo "$WORK/$1/gha-origin.git"; else echo "$WORK/$1/origin.git"; fi; }
# proposal_of <case> <mode>: the branch that proposes refresh-keys' additions.
proposal_of() {
  if [ "$2" = gha ]; then
    echo refs/heads/refresh-keys
  else
    git -C "$WORK/$1/origin.git" for-each-ref --format='%(refname)' 'refs/heads/update/refresh-keys-*'
  fi
}
pin_both() { cat "$STUB/alice-old.pub" "$STUB/alice-new.pub" >keys/alice.keys; }

# The pin has alice-old and GitHub alice-new: one key gone, one new.
seed keys-push && checkouts keys-push
if has gha; then
  case_ "refresh-keys in GitHub Actions: the key gone from GitHub is pushed and check started, and the new one proposed"
  run keys-push gha 0 WEBHOOK="$WEBHOOK" refresh-keys --host a
  check_gha keys-push
  [ "$(keys_at "$WORK/keys-push/gha-origin.git" master)" = "" ] || fail_case "master's keys/alice.keys isn't empty: $(keys_at "$WORK/keys-push/gha-origin.git" master)"
  [ "$(keys_at "$WORK/keys-push/gha-origin.git" refresh-keys)" = alice-new ] || fail_case "refresh-keys doesn't add alice-new alone"
  git -C "$WORK/keys-push/gha-origin.git" merge-base --is-ancestor master refresh-keys || fail_case "refresh-keys isn't on top of master"
  grep -q 'New SSH keys to check' "$STUB/notices" || fail_case "no notice of a key to check"
fi
if has updater; then
  case_ "refresh-keys under the updater: the pusher moves master to the removal alone, the addition is a proposal, and one read token serves every lookup"
  start=$(tip keys-push refs/heads/master)
  run keys-push updater 0 WEBHOOK="$WEBHOOK" refresh-keys --host a
  removal=$(git -C "$WORK/keys-push/updater" rev-parse HEAD~1) addition=$(git -C "$WORK/keys-push/updater" rev-parse HEAD)
  head=$(proposal_of keys-push updater)
  expect_line keys-push updater "updater-push $(q --task daily --ref refs/heads/master --old "$start" --new "$removal")"
  expect_line keys-push updater "updater-push $(q --task daily --ref "$head" --old "$ZERO" --new "$addition")"
  expect_part keys-push updater "updater-propose $(q --task daily --head "$head" --base master --title 'keys: add the keys new on GitHub')"
  [ "$(keys_at "$WORK/keys-push/origin.git" master)" = "" ] || fail_case "master's keys/alice.keys isn't empty"
  [ "$(keys_at "$WORK/keys-push/origin.git" "$head")" = alice-new ] || fail_case "the proposal doesn't add alice-new alone"
  expect_line keys-push updater "gh $(q api user/1001 --jq .login)"
  [ "$(wc -l <"$STUB/read-tokens")" = 1 ] || fail_case "asked the pusher for $(wc -l <"$STUB/read-tokens") read tokens, want 1"
  grep -q 'so removed; it deploys once check passes' "$STUB/notices" || fail_case "the notice doesn't say the removal deploys"
  grep -q 'so proposed; they deploy once a person who checked them lands it' "$STUB/notices" || fail_case "the notice doesn't say the addition waits"

  case_ "refresh-keys under the updater, as a dry run: its notice says nothing was pushed"
  seed keys-dry && checkouts keys-dry
  run keys-dry updater 0 WEBHOOK="$WEBHOOK" UPDATER_APPLY=0 refresh-keys --host a
  grep -q 'a dry run, so nothing was pushed' "$STUB/notices" || fail_case "the notice doesn't say it was a dry run: $(cat "$STUB/notices")"
  [ "$(tip keys-dry refs/heads/master)" = "$(git -C "$WORK/keys-dry/src" rev-parse master)" ] || fail_case "a dry run moved master"

  case_ "refresh-keys under the updater, its webhook a credential: the notice posts to WEBHOOK_FILE's URL, in no command's arguments or environment"
  seed keys-file && checkouts keys-file
  printf '%s\n' "$WEBHOOK" >"$STUB/webhook"
  run keys-file updater 0 WEBHOOK= WEBHOOK_FILE="$STUB/webhook" refresh-keys --host a
  grep -qF "url = \"$WEBHOOK\"" "$STUB/notice-urls" || fail_case "the notice didn't go to the file's URL: $(cat "$STUB/notice-urls" 2>/dev/null)"
  grep -q 'New SSH keys to check' "$STUB/notices" || fail_case "no notice"
  ! grep -qF "$WEBHOOK" "$WORK/keys-file/updater.log" "$STUB/notices" || fail_case "the webhook is in a command's arguments"

  case_ "refresh-keys under the updater, a WEBHOOK_FILE that can't be read: fails before it changes anything"
  seed keys-nofile && checkouts keys-nofile
  run keys-nofile updater 1 WEBHOOK_FILE="$STUB/no-such-webhook" refresh-keys --host a
  expect_out "WEBHOOK_FILE names $STUB/no-such-webhook, which can't be read"
  expect_none keys-nofile updater '^(gh|updater-push|nix) '

  case_ "refresh-keys --mode pr under the updater: the removal and the addition in one proposal, and master as it was"
  seed keys-pr-dry && checkouts keys-pr-dry
  run keys-pr-dry updater 0 WEBHOOK="$WEBHOOK" refresh-keys --host a --mode pr
  expect_none keys-pr-dry updater '^updater-push (.* )?--ref refs/heads/master'
  [ "$(keys_at "$WORK/keys-pr-dry/origin.git" "$(proposal_of keys-pr-dry updater)")" = alice-new ] || fail_case "the proposal isn't GitHub's keys"

  case_ "refresh-keys --mode pr under the updater, as a dry run, its proposal's branch there already and its pull request closed: its notice says nothing was pushed"
  git -C "$WORK/keys-pr-dry/updater" checkout -q -f --detach refs/remotes/origin/master
  touch "$STUB/proposal-closed"
  run keys-pr-dry updater 0 WEBHOOK="$WEBHOOK" UPDATER_APPLY=0 refresh-keys --host a --mode pr
  rm "$STUB/proposal-closed"
  expect_out "update/refresh-keys-[0-9a-f]+ is there already"
  expect_none keys-pr-dry updater '^updater-push'
  grep -q 'a dry run, so nothing was pushed' "$STUB/notices" || fail_case "the notice doesn't say it was a dry run: $(cat "$STUB/notices")"
fi

# A key gone from GitHub and none new: the removal lands, nothing is
# proposed, and what proposed an addition before is closed.
seed keys-removed pin_both && checkouts keys-removed
with_branch keys-removed update/refresh-keys-abcdef012345 && git -C "$WORK/keys-removed/updater" fetch -q "$WORK/keys-removed/origin.git" '+refs/heads/*:refs/remotes/origin/*'
echo '[{"number": 7}]' >"$STUB/pr-list.json"
for mode in $MODES; do
  case_ "refresh-keys in $mode, a key gone from GitHub and none new: lands the removal, and closes the proposal of an addition"
  start=$(tip keys-removed refs/heads/master "${mode/updater/}")
  run keys-removed "$mode" 0 WEBHOOK="$WEBHOOK" refresh-keys --host a
  [ "$(keys_at "$(origin_of keys-removed "$mode")" master)" = alice-new ] || fail_case "master doesn't keep alice-new alone"
  [ "$(git -C "$(origin_of keys-removed "$mode")" rev-parse master~1)" = "$start" ] || fail_case "master didn't move by one commit"
  expect_none keys-removed "$mode" '^(gh pr create|gh pr edit|gh issue (create|edit))|^updater-propose (.* )?--title'
  if [ "$mode" = gha ]; then
    expect_line keys-removed gha "gh $(q pr close 7 --comment 'GitHub has no key left to add.')"
  else
    expect_line keys-removed updater "updater-propose $(q --task daily --close --head refs/heads/update/refresh-keys-abcdef012345 --base master --comment 'GitHub has no key left to add.')"
  fi
  grep -q 'SSH keys changed' "$STUB/notices" || fail_case "no notice"
done

# The same, with GitHub not answering for alice's account: nothing is known
# about her keys, so the proposal stays open.
seed keys-unread && with_branch keys-unread update/refresh-keys-abcdef012345 && checkouts keys-unread
mv "$STUB/api/user_1001.json" "$WORK/held.json"
for mode in $MODES; do
  case_ "refresh-keys in $mode, GitHub not answering for an account: fails, changes nothing, and closes no proposal"
  start=$(tip keys-unread refs/heads/master "${mode/updater/}")
  run keys-unread "$mode" 1 WEBHOOK="$WEBHOOK" refresh-keys --host a
  [ "$(tip keys-unread refs/heads/master "${mode/updater/}")" = "$start" ] || fail_case "master moved"
  expect_none keys-unread "$mode" '^(git push|gh workflow|gh (pr|issue) close|updater-push)|^updater-propose (.* )?--close'
  grep -q 'could not look up GitHub account 1001' "$STUB/notices" || fail_case "the notice doesn't say what failed"
done
mv "$WORK/held.json" "$STUB/api/user_1001.json"
echo '[]' >"$STUB/pr-list.json"

# A key new on GitHub and none gone: nothing reaches master.
cat "$STUB/alice-old.pub" "$STUB/alice-new.pub" >"$STUB/github-alice.keys"
seed keys-added && checkouts keys-added
for mode in $MODES; do
  case_ "refresh-keys in $mode, a key new on GitHub and none gone: master stays as it is, and the key is proposed"
  start=$(tip keys-added refs/heads/master "${mode/updater/}")
  run keys-added "$mode" 0 WEBHOOK="$WEBHOOK" refresh-keys --host a
  [ "$(tip keys-added refs/heads/master "${mode/updater/}")" = "$start" ] || fail_case "master moved"
  expect_none keys-added "$mode" '^git push origin HEAD:refs/heads/master|^updater-push (.* )?--ref refs/heads/master'
  [ "$(keys_at "$(origin_of keys-added "$mode")" "$(proposal_of keys-added "$mode")")" = "alice-old alice-new" ] || fail_case "the proposal isn't GitHub's keys"
  grep -q 'New SSH keys to check' "$STUB/notices" || fail_case "no notice of a key to check"

  case_ "refresh-keys in $mode, the same key new again with its proposal open: pushes nothing and posts nothing"
  if [ "$mode" = gha ]; then
    git -C "$WORK/keys-added/gha" checkout -q -f -B master origin/master
    echo '[{"number": 7}]' >"$STUB/pr-list.json"
  else
    git -C "$WORK/keys-added/updater" checkout -q -f --detach refs/remotes/origin/master
  fi
  proposal=$(tip keys-added "$(proposal_of keys-added "$mode")" "${mode/updater/}")
  run keys-added "$mode" 0 WEBHOOK="$WEBHOOK" refresh-keys --host a
  echo '[]' >"$STUB/pr-list.json"
  expect_out 'pull request #7 already proposes these keys'
  expect_none keys-added "$mode" '^(git push|gh workflow|gh pr (create|edit)|gh issue (create|edit)|updater-push)|^updater-propose (.* )?--title'
  [ "$(tip keys-added "$(proposal_of keys-added "$mode")" "${mode/updater/}")" = "$proposal" ] || fail_case "the proposal's branch moved"
  [ ! -e "$STUB/notices" ] || fail_case "posted a notice: $(cat "$STUB/notices")"
done

# The same key new on GitHub, with --add push: it lands on master, and the
# proposal of it left open closes.
seed keys-add-push && with_branch keys-add-push update/refresh-keys-abcdef012345 && checkouts keys-add-push
if has updater; then
  case_ "refresh-keys --add push under the updater, a key new on GitHub: the pusher moves master to it, and the proposal left open closes"
  start=$(tip keys-add-push refs/heads/master)
  run keys-add-push updater 0 WEBHOOK="$WEBHOOK" refresh-keys --host a --add push
  [ "$(keys_at "$WORK/keys-add-push/origin.git" master)" = "alice-old alice-new" ] || fail_case "master's keys aren't GitHub's: $(keys_at "$WORK/keys-add-push/origin.git" master)"
  [ "$(git -C "$WORK/keys-add-push/origin.git" rev-parse master~1)" = "$start" ] || fail_case "master didn't move by one commit"
  expect_none keys-add-push updater '^updater-propose (.* )?--title'
  expect_line keys-add-push updater "updater-propose $(q --task daily --close --head refs/heads/update/refresh-keys-abcdef012345 --base master --comment 'GitHub has no key left to add.')"
  grep -q 'so landed; it deploys once check passes' "$STUB/notices" || fail_case "the notice doesn't say the key landed: $(cat "$STUB/notices" 2>/dev/null)"

  case_ "refresh-keys --add push with --mode pr: refused before it reads or writes anything"
  run keys-add-push updater 2 WEBHOOK="$WEBHOOK" refresh-keys --host a --mode pr --add push
  expect_out '--add push lands the additions, which needs --mode push'
  expect_none keys-add-push updater '^(gh|updater-push|updater-propose|nix) '
fi
cp "$STUB/alice-new.pub" "$STUB/github-alice.keys"

if has gha; then
  case_ "refresh-keys in GitHub Actions, the removal's push refused: fails, and its notice says it didn't land"
  seed keys-refused && checkouts keys-refused
  git -C "$WORK/keys-refused/src" commit -q --allow-empty -m moved
  git -C "$WORK/keys-refused/src" push -q "$WORK/keys-refused/gha-origin.git" master
  run keys-refused gha 1 WEBHOOK="$WEBHOOK" refresh-keys --host a
  expect_none keys-refused gha '^gh workflow run|^git push --force'
  grep -q "the removal didn't land" "$STUB/notices" || fail_case "the notice doesn't say the removal didn't land: $(cat "$STUB/notices")"

  case_ "refresh-keys in GitHub Actions, GitHub not answering for its pull requests: the removal lands, and the run fails"
  seed keys-unlisted && with_branch keys-unlisted refresh-keys && checkouts keys-unlisted
  git -C "$WORK/keys-unlisted/src" switch -q refresh-keys
  cp "$STUB/alice-new.pub" "$WORK/keys-unlisted/src/keys/alice.keys"
  git -C "$WORK/keys-unlisted/src" commit -q -am "the addition, proposed already"
  git -C "$WORK/keys-unlisted/src" push -q -f "$WORK/keys-unlisted/gha-origin.git" refresh-keys
  git -C "$WORK/keys-unlisted/src" switch -q master
  touch "$STUB/pr-list.json.fail"
  run keys-unlisted gha 1 WEBHOOK="$WEBHOOK" refresh-keys --host a
  rm "$STUB/pr-list.json.fail"
  expect_out "couldn't read example/fleet-a's open pull requests from refresh-keys"
  [ "$(keys_at "$WORK/keys-unlisted/gha-origin.git" master)" = "" ] || fail_case "the removal didn't land"
  expect_none keys-unlisted gha '^git push --force|^gh (pr|issue) (create|edit)'
  grep -q 'not proposed' "$STUB/notices" || fail_case "the notice doesn't say the addition wasn't proposed: $(cat "$STUB/notices")"
fi

# ---------------------------------------------------------------- cve-scan

seed cve-whitelist && checkouts cve-whitelist
if has gha; then
  case_ "cve-scan in GitHub Actions: proposes the whitelist on its branch, as before"
  run cve-whitelist gha 0 cve-scan --hosts a
  check_gha cve-whitelist
  grep -q 'Critical CVEs left: 1' "$WORK/cve-whitelist/step-summary.md" || fail_case "no step summary"
fi
if has updater; then
  case_ "cve-scan under the updater: a branch named by the entries it proposes, and the summary in the task's state"
  run cve-whitelist updater 0 cve-scan --hosts a
  branch=update/vulnix-whitelist-$(echo "openssl-3.0.0 CVE-2026-0001" | sha256sum | cut -c1-12)
  expect_line cve-whitelist updater "updater-push $(q --task daily --ref "refs/heads/$branch" --old "$ZERO" --new "$(git -C "$WORK/cve-whitelist/updater" rev-parse HEAD)")"
  expect_part cve-whitelist updater "updater-propose $(q --task daily --head "refs/heads/$branch" --base master --title 'vulnix whitelist: CVE-2026-0001')"
  git -C "$WORK/cve-whitelist/origin.git" show "$branch:vulnix-whitelist.toml" | grep -q CVE-2026-0001 || fail_case "the branch has no whitelist entry"
  grep -q 'Critical CVEs left: 1' "$WORK/cve-whitelist/summary.md" || fail_case "no summary in UPDATER_SUMMARY"
fi

seed cve-clear && with_branch cve-clear update/vulnix-whitelist-abcdef012345 && checkouts cve-clear
if has gha; then
  case_ "cve-scan in GitHub Actions with nothing to whitelist: closes its proposal, as before"
  run cve-clear gha 0 VULNIX_REPORT="$STUB/vulnix-clear.json" cve-scan --hosts a
  check_gha cve-clear
fi
if has updater; then
  case_ "cve-scan under the updater with nothing to whitelist: closes the job's proposal and deletes its branch"
  proposal=$(tip cve-clear refs/heads/update/vulnix-whitelist-abcdef012345)
  run cve-clear updater 0 VULNIX_REPORT="$STUB/vulnix-clear.json" cve-scan --hosts a
  expect_line cve-clear updater "updater-propose $(q --task daily --close --head refs/heads/update/vulnix-whitelist-abcdef012345 --base master --comment 'No critical CVE left with evidence to whitelist.')"
  expect_line cve-clear updater "updater-push $(q --task daily --ref refs/heads/update/vulnix-whitelist-abcdef012345 --old "$proposal" --delete)"
  [ -z "$(tip cve-clear refs/heads/update/vulnix-whitelist-abcdef012345)" ] || fail_case "the proposal's branch is still there"
fi

seed cve-nvd && checkouts cve-nvd
if has updater; then
  # A scan that relied on NVD's first answer to cover the next run would
  # fail on the second timeout.
  case_ "cve-scan with NVD timing out, answering, then timing out again: tries each run that timed out again, and scans"
  printf '%s\n' timeout answer timeout >"$STUB/nvd"
  rm -f "$STUB/vulnix-runs"
  run cve-nvd updater 0 VULNIX_REPORT="$STUB/vulnix-clear.json" cve-scan --hosts a
  expect_out "::warning::try 1 of 5: vulnix couldn't reach NVD \(requests.exceptions.ReadTimeout: .*\); trying again in 60 s"
  expect_out 'Critical CVEs left: 0'
  [ ! -s "$STUB/nvd" ] || fail_case "NVD's last answer went unasked: vulnix ran $(wc -l <"$STUB/vulnix-runs") times"
  rm -f "$STUB/nvd"

  case_ "cve-scan with NVD timing out 5 times, each wait twice the last: fails, saying so, and reports nothing"
  printf '%s\n' timeout timeout timeout timeout timeout >"$STUB/nvd"
  rm -f "$STUB/vulnix-runs"
  run cve-nvd updater 1 cve-scan --hosts a
  expect_out "trying again in 480 s"
  expect_out "::error::vulnix couldn't reach NVD in 5 tries"
  expect_out '::error::vulnix produced no report for a'
  expect_no_out 'Critical CVEs left'
  [ "$(wc -l <"$STUB/vulnix-runs")" = 5 ] || fail_case "vulnix ran $(wc -l <"$STUB/vulnix-runs") times, not 5"
  expect_none cve-nvd updater '^updater-(push|propose)'
  rm -f "$STUB/nvd"

  case_ "cve-scan with vulnix failing otherwise: fails at once, without trying again"
  touch "$STUB/vulnix-fails"
  rm -f "$STUB/vulnix-runs"
  run cve-nvd updater 1 cve-scan --hosts a
  expect_out '::error::vulnix produced no report for a'
  expect_no_out "couldn't reach NVD"
  [ "$(wc -l <"$STUB/vulnix-runs")" = 1 ] || fail_case "vulnix ran $(wc -l <"$STUB/vulnix-runs") times, not once"
  rm "$STUB/vulnix-fails"
fi

# ---------------------------------------------------------------- kernel-series

seed kernel && checkouts kernel
if has gha; then
  case_ "kernel-series in GitHub Actions: proposes the next series on its branch, as before"
  run kernel gha 0 kernel-series --build a
  check_gha kernel
fi
if has updater; then
  case_ "kernel-series under the updater: a branch named by the series"
  run kernel updater 0 kernel-series --build a
  expect_line kernel updater "updater-push $(q --task daily --ref refs/heads/update/kernel-series-7_3 --old "$ZERO" --new "$(git -C "$WORK/kernel/updater" rev-parse HEAD)")"
  expect_part kernel updater "updater-propose $(q --task daily --head refs/heads/update/kernel-series-7_3 --base master --title)"
  git -C "$WORK/kernel/origin.git" show update/kernel-series-7_3:hosts/a.nix | grep -qw linuxPackages_7_3 || fail_case "the branch doesn't move the pin"
fi

# The channel's releases as GitHub lists them, newest first. TEST_NOW is
# 2026-12-01T12:00:00Z, so a release qualifies at 2026-11-10T12:00:00Z or
# before. The other jobs' answer comes back after these cases.
activity=$(cat "$STUB/api/repos_NixOS_nixpkgs_activity.json")
seed kernel-young && with_branch kernel-young update/kernel-series-7_3 && checkouts kernel-young
api repos/NixOS/nixpkgs/activity "[$(bot "$NIXPKGS_NEWEST" 2026-11-30T20:00:00Z), $(bot "$NIXPKGS_NEW" 2026-11-10T12:00:01Z)]"
young='all 2 of its releases, the first from 2026-11-10T12:00:01Z, so none can qualify before 2026-12-01T12:00:01Z'
if has gha; then
  case_ "kernel-series in GitHub Actions, a channel whose whole history is under 3 weeks old: nothing to do yet, and when that ends"
  run kernel-young gha 0 kernel-series --build a
  expect_out "$young"
  expect_none kernel-young gha '^git push|^gh (pr|issue|workflow) '
fi
if has updater; then
  case_ "kernel-series under the updater, a channel whose whole history is under 3 weeks old: nothing to do yet, and its proposal stays"
  proposal=$(tip kernel-young refs/heads/update/kernel-series-7_3)
  run kernel-young updater 0 kernel-series --build a
  expect_out "$young"
  expect_none kernel-young updater '^updater-'
  [ "$(tip kernel-young refs/heads/update/kernel-series-7_3)" = "$proposal" ] || fail_case "the open proposal's branch moved or went"

  case_ "kernel-series, a release exactly 3 weeks old qualifies"
  seed kernel-boundary && checkouts kernel-boundary
  api repos/NixOS/nixpkgs/activity "[$(bot "$NIXPKGS_NEWEST" 2026-11-30T20:00:00Z), $(bot "$NIXPKGS_NEW" 2026-11-10T12:00:00Z)]"
  run kernel-boundary updater 0 kernel-series --build a
  expect_out "21 days old: ${NIXPKGS_NEW:0:12} \(2026-11-10T12:00:00Z\)"
  expect_part kernel-boundary updater "updater-push $(q --task daily --ref refs/heads/update/kernel-series-7_3 --old "$ZERO")"

  case_ "kernel-series, a full page of releases all under 3 weeks old fails: older ones it didn't list may qualify"
  page=$(for i in $(seq 1 100); do bot "$(printf '%040x' "$i")" 2026-11-20T00:00:00Z; done | jq -sc .)
  api repos/NixOS/nixpkgs/activity "$page"
  run kernel-young updater 1 kernel-series --build a
  expect_out 'all 100 nixos-26.11 releases GitHub listed are under 21 days old'
  expect_none kernel-young updater '^updater-'

  case_ "kernel-series, an answer that isn't a list of releases fails: an empty one, or one without commits"
  api repos/NixOS/nixpkgs/activity '[]'
  run kernel-young updater 1 kernel-series --build a
  expect_out "GitHub's answer isn't a list of nixos-26.11's releases"
  api repos/NixOS/nixpkgs/activity '[{"timestamp": "2026-11-01T00:00:00Z", "actor": {"login": "nixos-channel-bot"}}]'
  run kernel-young updater 1 kernel-series --build a
  expect_out "GitHub's answer isn't a list of nixos-26.11's releases"
  expect_none kernel-young updater '^updater-'
fi
rm "$STUB/api/repos_NixOS_nixpkgs_activity.json"
for mode in $MODES; do
  case_ "kernel-series in $mode, GitHub not answering: fails, and nothing is proposed or closed"
  run kernel-young "$mode" 1 kernel-series --build a
  expect_out "couldn't read nixos-26.11's releases from GitHub"
  expect_none kernel-young "$mode" '^updater-|^git push|^gh (pr|issue|workflow) '
done
printf '%s\n' "$activity" >"$STUB/api/repos_NixOS_nixpkgs_activity.json"

# ---------------------------------------------------------------- nixos-release

release_26_05() {
  sed -i 's/nixos-26.11/nixos-26.05/' flake.nix
  jq '.nodes.nixpkgs.original.ref = "nixos-26.05"' flake.lock >flake.lock.new && mv flake.lock.new flake.lock
}
seed release release_26_05 && checkouts release
if has gha; then
  case_ "nixos-release in GitHub Actions: proposes the next release a month after it's out, as before"
  run release gha 0 nixos-release
  check_gha release
fi
if has updater; then
  case_ "nixos-release under the updater: a branch named by the release"
  run release updater 0 nixos-release
  expect_line release updater "updater-push $(q --task daily --ref refs/heads/update/nixos-release-26.11 --old "$ZERO" --new "$(git -C "$WORK/release/updater" rev-parse HEAD)")"
  git -C "$WORK/release/origin.git" show update/nixos-release-26.11:flake.nix | grep -q nixos-26.11 || fail_case "the branch doesn't move the release"

  case_ "UPDATER_NOW is nixos-release's clock too: ten days after the release, it waits"
  seed release-now release_26_05 && checkouts release-now
  run release-now updater 0 UPDATER_NOW="$("$REAL_DATE" -u -d 2026-10-11T00:00:00Z +%s)" nixos-release
  expect_out 'proposing it from 2026-10-15' && expect_none release-now updater '^updater-'

  case_ "nixos-release, twenty days after the release: proposes it, inside the month the previous release is still supported"
  run release-now updater 0 UPDATER_NOW="$("$REAL_DATE" -u -d 2026-10-21T00:00:00Z +%s)" nixos-release
  expect_part release-now updater "updater-push $(q --task daily --ref refs/heads/update/nixos-release-26.11 --old "$ZERO")"
fi

# GitHub's answer for the next release's tag: only "no such tag" means it
# isn't out.
seed release-newest && with_branch release-newest update/nixos-release-27.05 && with_branch release-newest nixos-release &&
  checkouts release-newest
echo '[{"number": 7}]' >"$STUB/pr-list.json"
for mode in $MODES; do
  case_ "nixos-release in $mode on the newest release: the next isn't out, and what proposed it is closed"
  run release-newest "$mode" 0 nixos-release
  expect_out "NixOS 27.05 isn't out yet"
  if [ "$mode" = gha ]; then
    expect_line release-newest gha "gh $(q pr close 7 --comment 'flake.nix follows nixos-26.11, the newest release out 14 days.')"
  else
    expect_part release-newest updater "updater-propose $(q --task daily --close --head refs/heads/update/nixos-release-27.05)"
  fi

  case_ "nixos-release in $mode, GitHub failing to answer for the next release's tag: fails, and closes nothing"
  seed "release-unread-$mode" && with_branch "release-unread-$mode" update/nixos-release-27.05 && checkouts "release-unread-$mode"
  touch "$STUB/api/repos_NixOS_nixpkgs_git_ref_tags_27.05.json.fail"
  run "release-unread-$mode" "$mode" 1 nixos-release
  rm "$STUB/api/repos_NixOS_nixpkgs_git_ref_tags_27.05.json.fail"
  expect_out "couldn't look up nixpkgs' 27.05 tag on GitHub" && expect_out 'HTTP 502'
  expect_no_out "isn't out yet"
  expect_none "release-unread-$mode" "$mode" '^gh (pr|issue)|^updater-(propose|push)'
done
echo '[]' >"$STUB/pr-list.json"

if has gha; then
  for answer in pr-list issues; do
    case_ "nixos-release in GitHub Actions, GitHub failing to answer for its open $answer: fails before it pushes or proposes anything"
    seed "release-$answer" release_26_05 && checkouts "release-$answer"
    if [ "$answer" = pr-list ]; then fail=$STUB/pr-list.json.fail; else fail=$STUB/api/repos_example_fleet-a_issues.json.fail; fi
    touch "$fail"
    run "release-$answer" gha 1 nixos-release
    rm "$fail"
    expect_out "::error::couldn't read example/fleet-a's open"
    expect_none "release-$answer" gha '^git push|^gh (workflow|pr create|pr edit|issue)'
  done
fi

api repos/NixOS/nixpkgs/git/tags/"$TAG" '{"tagger": {"date": "2026-11-20T00:00:00Z"}}'
seed release-wait release_26_05 && checkouts release-wait
if has gha; then
  case_ "nixos-release in GitHub Actions, a release out less than a month: closes any proposal and waits, as before"
  run release-wait gha 0 nixos-release
  check_gha release-wait
fi

# ---------------------------------------------------------------- host-deploy

# fleet_seed <case> [jq filter]: a fleet's origin. master's first-parent
# history is start, two, three (merging side, a commit off two) and four;
# each commit has the fleet's .#ci and repository in fleet.json, which the
# nix stub reads at the checkout's commit, less the filter's changes: alpha
# and bravo deploy from every commit, charlie from four on. Where the
# filter sets .replace, the commit has a REPLACE marker in fleet.nix.
# deploy/alpha, deploy/bravo and deploy/charlie are at start. Its commits
# are the same each run, and so are the recordings that name them.
fleet_seed() {
  local src=$WORK/$1/src filter=${2:-.}
  git init -q -b master "$src"
  fleet_json() { # <commit> <hosts...>
    jq -n --arg n "$1" '{repository: "example/fleet-a", ci: {autoTargets: ($ARGS.positional | map({host: ., branch: "deploy/\(.)"}))}, commit: $n}' \
      --args "${@:2}" | jq "$filter" >"$src/fleet.json"
    git -C "$src" add fleet.json
    if jq -e .replace "$src/fleet.json" >/dev/null; then
      echo '{ } # REPLACE' >"$src/fleet.nix" && git -C "$src" add fleet.nix
    else
      git -C "$src" rm -q --ignore-unmatch fleet.nix
    fi
  }
  fleet_json start alpha bravo && git -C "$src" commit -q -m start
  fleet_json two alpha bravo && git -C "$src" commit -q -m two
  git -C "$src" switch -q -c side
  echo side >"$src/side.txt" && git -C "$src" add side.txt && git -C "$src" commit -q -m side
  git -C "$src" switch -q master
  git -C "$src" merge -q --no-ff --no-commit side >/dev/null 2>&1
  fleet_json three alpha bravo && git -C "$src" commit -q -m three
  fleet_json four alpha bravo charlie && git -C "$src" commit -q -m four
  git init -q --bare "$WORK/$1/origin.git"
  git -C "$src" push -q "$WORK/$1/origin.git" master side \
    master~3:refs/heads/deploy/alpha master~3:refs/heads/deploy/bravo master~3:refs/heads/deploy/charlie
}
# at <case> <commit>: the case's commit of that name (start, two, side,
# three or four).
at() { git -C "$WORK/$1/src" log --all --format='%H %s' | awk -v n="$2" '$2 == n { print $1 }'; }

# seed_deploy <case> [deploy/alpha's commit] [jq filter]: fleet_seed, and the
# checkouts, at four.
seed_deploy() {
  fleet_seed "$1" "${3:-.}"
  if [ -n "${2:-}" ]; then git -C "$WORK/$1/origin.git" update-ref refs/heads/deploy/alpha "$(at "$1" "$2")"; fi
  checkouts "$1"
}
# system <case> <host> <commit>: the system the nix stub builds for the host
# at the commit.
system() { echo "/nix/store/00000000000000000000000000000000-nixos-system-$2-$(at "$1" "$3" | cut -c1-12)"; }

seed_deploy deploy
if has gha; then
  case_ "host-deploy in GitHub Actions: builds and fast-forwards the deploy branch, as before"
  run deploy gha 0 host-deploy --host alpha --sha "$(at deploy four)" --branch deploy/alpha
  check_gha deploy
  [ "$(tip deploy refs/heads/deploy/alpha gha)" = "$(at deploy four)" ] || fail_case "deploy/alpha isn't at four"
fi

seed_deploy deploy-contained four
if has gha; then
  case_ "host-deploy in GitHub Actions, the branch past the commit already: says so and pushes nothing, as before"
  git -C "$WORK/deploy-contained/gha" checkout -q --detach "$(at deploy-contained three)"
  run deploy-contained gha 0 host-deploy --host alpha --sha "$(at deploy-contained three)" --branch deploy/alpha
  check_gha deploy-contained
  expect_out "deploy/alpha already contains $(at deploy-contained three)"
fi

seed_deploy deploy-retry
if has gha; then
  case_ "host-deploy in GitHub Actions, a rejected push: looks again and pushes, as before"
  # The remote turns the first push away, as one that lost a race would be.
  printf '#!%s\n[ -e "$GIT_DIR/rejected" ] && exit 0\n: >"$GIT_DIR/rejected"\necho "rejected by the test" >&2\nexit 1\n' "$BASH" \
    >"$WORK/deploy-retry/gha-origin.git/hooks/pre-receive"
  chmod +x "$WORK/deploy-retry/gha-origin.git/hooks/pre-receive"
  run deploy-retry gha 0 host-deploy --host alpha --sha "$(at deploy-retry four)" --branch deploy/alpha
  check_gha deploy-retry
  expect_out 'push 1 rejected; looking again'
  [ "$(tip deploy-retry refs/heads/deploy/alpha gha)" = "$(at deploy-retry four)" ] || fail_case "deploy/alpha isn't at four"
fi

if has updater; then
  case_ "host-deploy under the updater: checks the commit out, builds it there, and the pusher moves the branch from where the run read it, naming the system"
  seed_deploy deploy-push
  three=$(at deploy-push three)
  run deploy-push updater 0 host-deploy --host alpha --sha "$three" --branch deploy/alpha
  expect_line deploy-push updater "updater-push $(q --task daily --ref refs/heads/deploy/alpha --old "$(at deploy-push start)" --new "$three" \
    --toplevel "$(system deploy-push alpha three)")"
  expect_line deploy-push updater "nix $(q build -L --no-link --print-out-paths .#nixosConfigurations.alpha.config.system.build.toplevel)"
  [ "$(git -C "$WORK/deploy-push/updater" rev-parse HEAD)" = "$three" ] || fail_case "the checkout isn't at the commit deployed"
  [ "$(tip deploy-push refs/heads/deploy/alpha)" = "$three" ] || fail_case "deploy/alpha isn't at three"
  [ "$(git -C "$WORK/deploy-push/updater" rev-parse refs/remotes/origin/deploy/alpha)" = "$three" ] ||
    fail_case "the checkout's origin/deploy/alpha didn't move with the push"
  [ "$(tip deploy-push refs/heads/deploy/bravo)" = "$(at deploy-push start)" ] || fail_case "deploy/bravo moved"

  case_ "host-deploy under the updater: a REPLACE marker at the commit stops it, though the tip has none"
  seed_deploy deploy-replace "" 'if .commit == "three" then .replace = true else . end'
  run deploy-replace updater 1 host-deploy --host alpha --sha "$(at deploy-replace three)" --branch deploy/alpha
  expect_out 'REPLACE markers are left'
  expect_none deploy-replace updater '^(updater-push|nix build)'

  case_ "host-deploy under the updater, the branch past the commit already: says so, builds nothing and asks the pusher nothing"
  seed_deploy deploy-has four
  run deploy-has updater 0 host-deploy --host alpha --sha "$(at deploy-has three)" --branch deploy/alpha
  expect_out "deploy/alpha already contains $(at deploy-has three)"
  expect_none deploy-has updater '^(updater-push|nix build)'
  [ "$(tip deploy-has refs/heads/deploy/alpha)" = "$(at deploy-has four)" ] || fail_case "deploy/alpha moved"

  case_ "host-deploy under the updater: a refused push fails the run, with no second try"
  seed_deploy deploy-refused
  touch "$STUB/refuse"
  run deploy-refused updater 1 host-deploy --host alpha --sha "$(at deploy-refused four)" --branch deploy/alpha
  rm "$STUB/refuse"
  expect_out "pusher didn't move refs/heads/deploy/alpha"
  [ "$(grep -c '^updater-push ' "$WORK/deploy-refused/updater.log")" = 1 ] || fail_case "asked the pusher $(grep -c '^updater-push ' "$WORK/deploy-refused/updater.log") times, want 1"
  [ "$(tip deploy-refused refs/heads/deploy/alpha)" = "$(at deploy-refused start)" ] || fail_case "deploy/alpha moved"

  case_ "host-deploy under the updater, as a dry run: succeeds, and nothing moves"
  seed_deploy deploy-dry
  run deploy-dry updater 0 UPDATER_APPLY=0 host-deploy --host alpha --sha "$(at deploy-dry four)" --branch deploy/alpha
  expect_out '"result": ?"dry-run"' && expect_out 'a dry run: deploy/alpha stays at'
  expect_part deploy-dry updater "updater-push $(q --task daily --ref refs/heads/deploy/alpha)"
  [ "$(tip deploy-dry refs/heads/deploy/alpha)" = "$(at deploy-dry start)" ] || fail_case "a dry run moved deploy/alpha"
  [ "$(git -C "$WORK/deploy-dry/updater" rev-parse refs/remotes/origin/deploy/alpha)" = "$(at deploy-dry start)" ] ||
    fail_case "a dry run moved origin/deploy/alpha"

  case_ "host-deploy under the updater, no deploy branch fetched: fails, and asks the pusher nothing"
  seed_deploy deploy-none
  git -C "$WORK/deploy-none/updater" update-ref -d refs/remotes/origin/deploy/alpha
  run deploy-none updater 1 host-deploy --host alpha --sha "$(at deploy-none four)" --branch deploy/alpha
  expect_out 'the run fetched no deploy/alpha' && expect_none deploy-none updater '^updater-push'
fi

# ---------------------------------------------------------------- fleet-deploy-auto

# ran <case> <commit> <passed|failed|pending...>: check's runs for the
# commit, as gh run list answers.
ran() {
  local commit n=0 state runs=()
  commit=$(at "$1" "$2")
  for state in "${@:3}"; do
    n=$((n + 1))
    case "$state" in
    passed) runs+=("{\"status\": \"completed\", \"conclusion\": \"success\", \"databaseId\": $n, \"event\": \"push\"}") ;;
    failed) runs+=("{\"status\": \"completed\", \"conclusion\": \"failure\", \"databaseId\": $n, \"event\": \"push\"}") ;;
    pending) runs+=("{\"status\": \"in_progress\", \"conclusion\": \"\", \"databaseId\": $n, \"event\": \"push\"}") ;;
    esac
  done
  (IFS=, && echo "[${runs[*]}]") >"$STUB/runs/$commit"
}
# no_runs: no commit has a check run yet, and every one answers.
no_runs() {
  rm -rf "$STUB/runs" "$STUB"/runs-fail.* "$STUB"/build-fails.*
  mkdir -p "$STUB/runs"
}
# deployed <case> <mode> <commit> <host...>: the run moved each host's
# deploy branch to the commit (for the updater, through the pusher, from
# start, with the system built there), and no other.
deployed() {
  local case=$1 mode=$2 commit=$3 host want
  want=$(at "$case" "$commit")
  shift 3
  for host in "$@"; do
    if [ "$mode" = updater ]; then
      expect_line "$case" updater "updater-push $(q --task daily --ref "refs/heads/deploy/$host" --old "$(at "$case" start)" --new "$want" \
        --toplevel "$(system "$case" "$host" "$commit")")"
    fi
    [ "$(tip "$case" "refs/heads/deploy/$host" "${mode/updater/}")" = "$want" ] || fail_case "deploy/$host isn't at $commit"
  done
  [ "$(grep -c '^updater-push ' "$WORK/$case/$mode.log")" = "$([ "$mode" = updater ] && echo $# || echo 0)" ] ||
    fail_case "$(grep -c '^updater-push ' "$WORK/$case/$mode.log") pusher calls, want one each for $*"
}
# deployed_nothing <case> <mode>: no deploy branch moved, and nothing was built.
deployed_nothing() {
  local host
  expect_none "$1" "$2" '^(updater-push|nix build|git push)'
  for host in alpha bravo charlie; do
    [ "$(tip "$1" "refs/heads/deploy/$host" "${2/updater/}")" = "$(at "$1" start)" ] || fail_case "deploy/$host moved"
  done
}

if has updater; then
  case_ "fleet-deploy-auto: the newest commit whose check passed, over a tip whose check is running, to that commit's auto hosts"
  seed_deploy auto-pending && no_runs
  ran auto-pending four pending && ran auto-pending three passed && ran auto-pending two passed
  run auto-pending updater 0 fleet-deploy-auto
  # charlie deploys from four on, so not at three.
  deployed auto-pending updater three alpha bravo
  expect_none auto-pending updater 'charlie'
  expect_line auto-pending updater "gh $(q run list --workflow check.yaml --commit "$(at auto-pending four)" --limit 50 --json conclusion,status,databaseId,event)"
  [ "$(git -C "$WORK/auto-pending/updater" rev-parse HEAD)" = "$(at auto-pending three)" ] || fail_case "the checkout isn't at three"
  [ "$(wc -l <"$STUB/read-tokens")" = 1 ] || fail_case "asked the pusher for $(wc -l <"$STUB/read-tokens") read tokens, want 1"

  case_ "fleet-deploy-auto: past a failed tip and a running commit, an older one whose check passed in one of its runs"
  seed_deploy auto-failed && no_runs
  ran auto-failed four failed && ran auto-failed three pending && ran auto-failed two failed passed
  run auto-failed updater 0 fleet-deploy-auto
  deployed auto-failed updater two alpha bravo

  case_ "fleet-deploy-auto: a tip that doesn't evaluate, whose check failed, doesn't hold back an older commit that passed"
  seed_deploy auto-broken "" 'if .commit == "four" then .evalFails = true else . end' && no_runs
  ran auto-broken four failed && ran auto-broken three passed
  run auto-broken updater 0 fleet-deploy-auto
  deployed auto-broken updater three alpha bravo
  expect_no_out "doesn't evaluate"

  case_ "fleet-deploy-auto: a tip whose check passed goes to every target, even when the first fails; then the run fails"
  seed_deploy auto-partial && no_runs
  ran auto-partial four passed
  touch "$STUB/build-fails.alpha"
  run auto-partial updater 1 fleet-deploy-auto
  deployed auto-partial updater four bravo charlie
  expect_out "alpha: deploying $(at auto-partial four) to deploy/alpha failed" && expect_out "didn't deploy to alpha"

  case_ "fleet-deploy-auto: no commit on master's first-parent history passed (a merged branch's commit did): nothing deployed, and that's no failure"
  seed_deploy auto-none && no_runs
  ran auto-none four failed && ran auto-none three failed && ran auto-none two pending && ran auto-none side passed
  run auto-none updater 0 fleet-deploy-auto
  expect_out 'nothing to deploy' && deployed_nothing auto-none updater

  case_ "fleet-deploy-auto: a commit's runs gh can't read, or that don't parse, stop it before anything deploys"
  seed_deploy auto-gh && no_runs
  ran auto-gh four pending && ran auto-gh two passed
  touch "$STUB/runs-fail.$(at auto-gh three)"
  run auto-gh updater 1 fleet-deploy-auto
  expect_out "couldn't read check's runs for $(at auto-gh three)" && deployed_nothing auto-gh updater
  no_runs
  echo 'not json' >"$STUB/runs/$(at auto-gh four)"
  ran auto-gh three passed
  run auto-gh updater 1 fleet-deploy-auto
  expect_out "check's runs for $(at auto-gh four) didn't parse" && deployed_nothing auto-gh updater

  case_ "fleet-deploy-auto: a fleet.nix that names another repository, at the tip or at the commit, deploys nothing and fails"
  seed_deploy auto-elsewhere "" '.repository = "example/fleet-b"' && no_runs
  ran auto-elsewhere four passed
  run auto-elsewhere updater 1 fleet-deploy-auto
  expect_out 'fleet.nix says repository = "example/fleet-b", but this is example/fleet-a'
  deployed_nothing auto-elsewhere updater
  seed_deploy auto-elsewhere-then "" 'if .commit == "three" then .repository = "example/fleet-b" else . end' && no_runs
  ran auto-elsewhere-then four pending && ran auto-elsewhere-then three passed
  run auto-elsewhere-then updater 1 fleet-deploy-auto
  expect_out 'fleet.nix says repository = "example/fleet-b"' && deployed_nothing auto-elsewhere-then updater

  case_ "fleet-deploy-auto: no installed host in an auto environment at the commit that passed is nothing to deploy"
  seed_deploy auto-empty "" '.ci.autoTargets = []' && no_runs
  ran auto-empty four passed
  run auto-empty updater 0 fleet-deploy-auto
  expect_out "$(at auto-empty four) has no installed host in an auto environment: nothing to deploy"
  deployed_nothing auto-empty updater
fi

if has gha && [ -z "${JOBS_RECORD:-}" ]; then
  case_ "fleet-deploy-auto outside the updater: gh reads with its own token, and host-deploy pushes the commit it checked out"
  seed_deploy auto-gha && no_runs
  ran auto-gha four pending && ran auto-gha three passed
  run auto-gha gha 0 fleet-deploy-auto
  deployed auto-gha gha three alpha bravo
  expect_line auto-gha gha "git $(q push origin "$(at auto-gha three):refs/heads/deploy/alpha")"
  [ "$(git -C "$WORK/auto-gha/gha" rev-parse HEAD)" = "$(at auto-gha three)" ] || fail_case "the checkout isn't at three"
fi


# ---------------------------------------------------------------- update-inputs

if has updater; then
  # Every input's branch has moved on, to a commit of 2026-11-30.
  upstream() {
    jq -n --arg np "$NIXPKGS_NEW" --arg nm "$MODULES_NEW" --argjson t "$("$REAL_DATE" -u -d 2026-11-30T06:00:00Z +%s)" \
      '{nixpkgs: {rev: $np, lastModified: $t}, "nixos-modules": {rev: $nm, lastModified: $t}}' >"$STUB/upstream.json"
  }
  upstream

  case_ "update-inputs under the updater: a branch for the new lock, its pull request linking each input's changes, the older proposal closed and deleted"
  seed inputs && with_branch inputs update/update-inputs-555555555555 && checkouts inputs
  older=$(tip inputs refs/heads/update/update-inputs-555555555555)
  start=$(tip inputs refs/heads/master)
  run inputs updater 0 update-inputs
  new=$(git -C "$WORK/inputs/updater" rev-parse HEAD)
  head=refs/heads/update/update-inputs-$(git -C "$WORK/inputs/updater" rev-parse "$new:flake.lock" | cut -c1-12)
  expect_line inputs updater "nix $(q flake update)"
  expect_line inputs updater "updater-push $(q --task daily --ref "$head" --old "$ZERO" --new "$new")"
  expect_part inputs updater "updater-propose $(q --task daily --head "$head" --base master --title "flake.lock: update inputs" --body-file)"
  expect_line inputs updater "updater-propose $(q --task daily --close --head refs/heads/update/update-inputs-555555555555 --base master --comment "Superseded by ${head#refs/heads/}.")"
  expect_line inputs updater "updater-push $(q --task daily --ref refs/heads/update/update-inputs-555555555555 --old "$older" --delete)"
  [ "$(tip inputs "$head")" = "$new" ] && [ -z "$(tip inputs refs/heads/update/update-inputs-555555555555)" ] ||
    fail_case "the proposal isn't at the new branch alone"
  [ "$(tip inputs refs/heads/master)" = "$start" ] || fail_case "master moved"
  [ "$(git -C "$WORK/inputs/updater" show -s --format=%P "$new")" = "$start" ] || fail_case "the proposal isn't on master's tip"
  [ "$(git -C "$WORK/inputs/updater" diff --name-only "$start" "$new")" = flake.lock ] || fail_case "the proposal changes more than flake.lock"
  [ "$(jq -r '.nodes.nixpkgs.locked.rev' <(git -C "$WORK/inputs/updater" show "$new:flake.lock"))" = "$NIXPKGS_NEW" ] ||
    fail_case "the proposed lock doesn't have nixpkgs' new commit"
  for want in "- nixpkgs, 2026-11-30: https://github.com/NixOS/nixpkgs/compare/$NIXPKGS_OLD...$NIXPKGS_NEW" \
    "- nixos-modules, 2026-11-30: https://github.com/ethpandaops/nixos-modules/compare/$MODULES_OLD...$MODULES_NEW"; do
    grep -qxF -- "$want" "$STUB/proposal-body.md" || fail_case "the pull request has no line $want"
  done
  ! grep -q 'Land this as your own signed commit' "$STUB/proposal-body.md" || fail_case "the merge button's pull request says to land it signed"

  case_ "update-inputs --mode pr under the updater, again with the same lock: its branch stays as it is, and its pull request says to land it signed"
  git -C "$WORK/inputs/updater" checkout -q --detach refs/remotes/origin/master
  run inputs updater 0 update-inputs --mode pr
  expect_none inputs updater '^updater-push'
  expect_part inputs updater "updater-propose $(q --task daily --head "$head" --base master --title "flake.lock: update inputs" --body-file)"
  [ "$(tip inputs "$head")" = "$new" ] || fail_case "the proposal's branch was rewritten"
  grep -q 'Land this as your own signed commit' "$STUB/proposal-body.md" || fail_case "the pull request doesn't say how to land it signed"

  case_ "update-inputs under the updater with every input current: its proposals are closed and their branches deleted, and nothing is proposed"
  rm "$STUB/upstream.json"
  seed inputs-current && with_branch inputs-current update/update-inputs-555555555555 && checkouts inputs-current
  older=$(tip inputs-current refs/heads/update/update-inputs-555555555555)
  run inputs-current updater 0 update-inputs
  expect_out "every input on master is current"
  expect_line inputs-current updater "updater-propose $(q --task daily --close --head refs/heads/update/update-inputs-555555555555 --base master --comment "Every input on master is current; nothing to update.")"
  expect_line inputs-current updater "updater-push $(q --task daily --ref refs/heads/update/update-inputs-555555555555 --old "$older" --delete)"
  expect_none inputs-current updater '^updater-propose .*--title'
  [ -z "$(tip inputs-current refs/heads/update/update-inputs-555555555555)" ] || fail_case "the proposal's branch is still there"
  upstream

  case_ "update-inputs under the updater, as a dry run: succeeds, and nothing moves"
  seed inputs-dry && checkouts inputs-dry
  run inputs-dry updater 0 UPDATER_APPLY=0 update-inputs
  expect_out '"result": ?"dry-run"'
  [ -z "$(git -C "$WORK/inputs-dry/origin.git" for-each-ref refs/heads/update)" ] || fail_case "a dry run pushed a proposal"
  rm "$STUB/upstream.json"
fi

# ----------------------------------------------------------------- land-updates

if has updater; then
  # lock_branch <case> <job-target> [file]: a proposal as a job makes one, a
  # commit on master that moves the lock, and with a file that too.
  lock_branch() {
    local src=$WORK/$1/src
    git -C "$src" switch -q -c "update/$2" master
    jq --arg rev "$NIXPKGS_NEW" '.nodes.nixpkgs.locked.rev = $rev' "$src/flake.lock" >"$src/flake.lock.new"
    mv "$src/flake.lock.new" "$src/flake.lock"
    [ -z "${3:-}" ] || echo more >"$src/$3"
    git -C "$src" add -A
    git -C "$src" commit -q -m "$2"
    git -C "$src" push -q "$WORK/$1/origin.git" "update/$2"
    git -C "$src" switch -q master
  }
  # runs <workflow:event:number:status:conclusion>...: what GitHub says ran.
  runs() {
    api repos/example/fleet-a/actions/runs "$(printf '%s\n' "$@" | jq -Rnc '[inputs | split(":")
      | {path: ".github/workflows/\(.[0]).yaml", event: .[1], run_number: (.[2] | tonumber), run_attempt: 1, status: .[3], conclusion: (.[4] | select(. != "") // null)}]
      | {total_count: length, workflow_runs: .}')"
  }
  land=(land-updates --jobs "update-nixpkgs bump-modules" --workflows "check.yaml image.yaml")
  bump=update/bump-modules-666666666666
  # stays <case> <output>: the run succeeds, says why, and moves nothing.
  stays() {
    local master proposal
    master=$(tip "$1" refs/heads/master) proposal=$(tip "$1" "refs/heads/$bump")
    run "$1" updater 0 "${land[@]}"
    expect_out "$2"
    expect_none "$1" updater '^updater-push'
    [ "$(tip "$1" refs/heads/master)" = "$master" ] && [ "$(tip "$1" "refs/heads/$bump")" = "$proposal" ] || fail_case "something moved"
  }

  case_ "land-updates: a proposal whose checks passed becomes master's tip, the same commit, and its branch goes"
  seed land && lock_branch land bump-modules-666666666666 && checkouts land
  start=$(tip land refs/heads/master) head=$(tip land "refs/heads/$bump")
  runs check:push:1:completed:success check:pull_request:2:completed:success image:push:1:completed:success deploy:push:1:completed:skipped
  run land updater 0 "${land[@]}"
  expect_line land updater "updater-push $(q --task daily --ref refs/heads/master --old "$start" --new "$head")"
  expect_line land updater "updater-push $(q --task daily --ref "refs/heads/$bump" --old "$head" --delete)"
  [ "$(tip land refs/heads/master)" = "$head" ] && [ -z "$(tip land "refs/heads/$bump")" ] || fail_case "master isn't the proposal's commit alone"

  seed waits && lock_branch waits bump-modules-666666666666 && checkouts waits
  case_ "land-updates: nothing lands before check has run"
  runs image:push:1:completed:success
  stays waits "its checks are pending"
  case_ "land-updates: nothing lands while another workflow still runs"
  runs check:push:1:completed:success image:push:1:in_progress:
  stays waits "its checks are pending"
  case_ "land-updates: nothing lands when check failed for one event and passed for the other"
  runs check:push:1:completed:failure check:pull_request:2:completed:success
  stays waits "its checks are failed"
  case_ "land-updates: nothing lands when a workflow beside check was cancelled"
  runs check:push:1:completed:success image:push:1:completed:cancelled
  stays waits "its checks are failed"
  case_ "land-updates: nothing lands when a workflow it names never started, however long check has passed"
  runs check:push:1:completed:success
  stays waits "its checks are pending"
  case_ "land-updates: a target whose pull request a person closed stays theirs, also once it's proposed again"
  runs check:push:1:completed:failure check:push:2:completed:success image:push:1:completed:success
  echo 5 >"$STUB/declined"
  stays waits "a person closed pull request #5"
  touch "$STUB/proposal-closed"
  stays waits "a person closed pull request #5"
  rm "$STUB/declined"
  stays waits "isn't proposed"
  rm "$STUB/proposal-closed"
  case_ "land-updates: the pusher not saying who closed what fails the run and lands nothing"
  touch "$STUB/find-refused"
  run waits updater 1 "${land[@]}"
  expect_none waits updater '^updater-push'
  rm "$STUB/find-refused"
  case_ "land-updates: GitHub not answering fails the run and lands nothing"
  touch "$STUB/api/repos_example_fleet-a_actions_runs.json.fail"
  run waits updater 1 "${land[@]}"
  expect_none waits updater '^updater-push'
  rm "$STUB/api/repos_example_fleet-a_actions_runs.json.fail"
  case_ "land-updates: a dry run succeeds and moves nothing"
  run waits updater 0 UPDATER_APPLY=0 "${land[@]}"
  expect_out '"result": ?"dry-run"'
  [ -n "$(tip waits "refs/heads/$bump")" ] || fail_case "a dry run deleted the proposal"

  runs check:push:1:completed:success image:push:1:completed:success
  case_ "land-updates: a proposal that changes more than locks waits for a person"
  seed extra && lock_branch extra bump-modules-666666666666 hosts/b.nix && checkouts extra
  stays extra "changes more than flake.lock"
  case_ "land-updates: a proposal somebody added to waits for a person"
  seed added && lock_branch added bump-modules-666666666666
  git -C "$WORK/added/src" switch -q "$bump" && jq .version=8 "$WORK/added/src/flake.lock" >"$WORK/added/lock" && cp "$WORK/added/lock" "$WORK/added/src/flake.lock"
  git -C "$WORK/added/src" commit -qam more && git -C "$WORK/added/src" push -q "$WORK/added/origin.git" "$bump"
  checkouts added
  stays added "isn't one commit"
  case_ "land-updates: another job's proposal, and one whose name only starts like the job's, wait for a person"
  seed other-jobs && lock_branch other-jobs kernel-series-7_3 && lock_branch other-jobs bump-modules-extra-1 && checkouts other-jobs
  stays other-jobs "nothing to land"

  case_ "land-updates: a proposal master has moved past stays when a person closed its pull request, and is otherwise closed and deleted, for its job to propose again"
  seed behind && lock_branch behind bump-modules-666666666666
  echo more >"$WORK/behind/src/README" && git -C "$WORK/behind/src" add -A && git -C "$WORK/behind/src" commit -qm more && git -C "$WORK/behind/src" push -q "$WORK/behind/origin.git" master
  checkouts behind
  echo 5 >"$STUB/declined"
  stays behind "a person closed pull request #5"
  rm "$STUB/declined"
  start=$(tip behind refs/heads/master)
  run behind updater 0 "${land[@]}"
  expect_out "is behind master"
  expect_part behind updater "updater-propose $(q --task daily --close --head "refs/heads/$bump" --base master --comment)"
  [ "$(tip behind refs/heads/master)" = "$start" ] && [ -z "$(tip behind "refs/heads/$bump")" ] || fail_case "master moved, or the proposal is still there"

  case_ "land-updates: of two that passed, one lands, the first job's"
  seed two && lock_branch two bump-modules-666666666666 && lock_branch two update-nixpkgs-444444444444 && checkouts two
  head=$(tip two refs/heads/update/update-nixpkgs-444444444444)
  run two updater 0 "${land[@]}"
  [ "$(tip two refs/heads/master)" = "$head" ] && [ -n "$(tip two "refs/heads/$bump")" ] || fail_case "not exactly update-nixpkgs' proposal landed"
fi

finish
