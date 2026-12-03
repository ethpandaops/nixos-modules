#!/usr/bin/env bash
# shellcheck disable=SC2016 # stubs are single-quoted on purpose
# fleet doctor's GitHub checks, on a made-up fleet with gh stubbed: a fleet
# at the default writer needs CI_WEBHOOK, and one whose branches move from
# outside GitHub Actions (ci.writer "external") holds no Actions secret at
# all. A secrets list that can't be read is no pass in either.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"

# A fleet repository with an origin, and its one installed host's deploy
# branch on master.
repo=$WORK/repo
git init -q --bare "$WORK/origin.git"
git init -q -b master "$repo"
echo '{ }' >"$repo/fleet.nix"
git -C "$repo" add fleet.nix
git -C "$repo" commit -q -m one
git -C "$repo" remote add origin "$WORK/origin.git"
git -C "$repo" push -q origin master master:deploy/staging-a
cd "$repo" || exit 1

export STUB=$WORK/stub
mkdir -p "$STUB"
# gh answers the repository's settings and deploy keys, and its Actions
# secrets from a file; without the file, as GitHub does without admin.
stub gh '
case "$*" in
"api repos/example/nixos-example") echo "{\"private\": true, \"allow_forking\": false}" ;;
"api repos/example/nixos-example/keys") echo "[{\"title\": \"comin staging-a\", \"read_only\": true, \"key\": \"ssh-ed25519 AAAA\"}]" ;;
"api repos/example/nixos-example/actions/secrets")
  [ -e "$STUB/secrets.json" ] || { echo "{\"message\": \"Must have admin rights to Repository.\", \"status\": \"403\"}"; exit 1; }
  cat "$STUB/secrets.json" ;;
*) echo "gh stub: no answer for $*" >&2; exit 1 ;;
esac'
# fleet <writer>: fleet.nix's view with that ci.writer.
fleet() {
  jq -n --arg w "$1" '{repository: "example/nixos-example", name: "example", ci: {writer: $w},
    environments: [{name: "staging", enable: true, deploy: "auto"}], externalChecks: []}' >"$WORK/fleet.json"
}
# secrets <name>...: the repository's Actions secrets, as GitHub lists them.
secrets() {
  jq -n '{total_count: ($ARGS.positional | length), secrets: [$ARGS.positional[] | {name: .}]}' --args "$@" >"$STUB/secrets.json"
}
jq -n '{"staging-a": {env: "staging", name: "a", installed: true, deployBranch: "deploy/staging-a", deployKey: "file"}}' >"$WORK/inventory.json"
export FLEET_FLEET=$WORK/fleet.json FLEET_INVENTORY=$WORK/inventory.json
# result <check>: the check's status in the gate's results, and whether it
# was unread.
result() { jq -r --arg c "$1" 'select(.check == $c) | "\(.status) unread=\(.unread)"' logs/example.doctor.jsonl; }

case_ "external: no Actions secret passes, and CI_WEBHOOK isn't asked for"
fleet external
secrets
expect_exit 3 fleet-doctor --only github
expect_out '^PASS  actions-secrets  the repository holds no Actions secret' && expect_out 'no Actions secret: fleet.nix ci.writer is "external"'
expect_no_out 'CI_WEBHOOK' && expect_out 'PARTIAL PASS'
[ "$(result actions-secrets)" = "pass unread=false" ] || fail_case "result: $(result actions-secrets)"

case_ "external: any Actions secret fails, named, CI_WEBHOOK included"
secrets CI_WEBHOOK SOME_TOKEN
expect_exit 1 fleet-doctor --only github
expect_out '^FAIL  example actions-secrets' && expect_out 'Actions secrets on example/nixos-example \(2\): CI_WEBHOOK, SOME_TOKEN'
[ "$(result actions-secrets)" = "fail unread=false" ] || fail_case "result: $(result actions-secrets)"

case_ "external: a secrets list that can't be read is unread, not a pass"
rm "$STUB/secrets.json"
expect_exit 1 fleet-doctor --only github
expect_out "^FAIL  example actions-secrets  .*\(couldn't read it\)" && expect_out 'needs admin on example/nixos-example'
[ "$(result actions-secrets)" = "fail unread=true" ] || fail_case "result: $(result actions-secrets)"
echo '{"total_count": 0}' >"$STUB/secrets.json"
expect_exit 1 fleet-doctor --only github && expect_out 'no list of secrets'
[ "$(result actions-secrets)" = "fail unread=true" ] || fail_case "result: $(result actions-secrets)"

case_ "default writer: CI_WEBHOOK is still required, and other secrets don't matter"
fleet workflows
secrets
expect_exit 1 fleet-doctor --only github
expect_out '^FAIL  example ci-webhook  the CI_WEBHOOK Actions secret is set' && expect_out 'no CI_WEBHOOK secret'
expect_no_out 'actions-secrets'
secrets CI_WEBHOOK SOME_TOKEN
expect_exit 3 fleet-doctor --only github
expect_out '^PASS  ci-webhook' && expect_out 'CI_WEBHOOK is set' && expect_no_out 'actions-secrets'
rm "$STUB/secrets.json"
expect_exit 1 fleet-doctor --only github && expect_out "^FAIL  example ci-webhook  .*\(couldn't read it\)"

case_ "current: a checkout at master's tip passes, in any section's run, and says the tip"
fleet external
secrets
expect_exit 3 fleet-doctor --only github
expect_out "^PASS  current  .*" && expect_out "at master's tip $(git rev-parse --short=12 HEAD)"

case_ "current: a checkout behind master fails a run that otherwise passes, with git pull as the fix"
git clone -q "$WORK/origin.git" "$WORK/other"
git -C "$WORK/other" commit -q --allow-empty -m two
git -C "$WORK/other" push -q origin master
expect_exit 1 fleet-doctor --only github
expect_out '^FAIL  example current' && expect_out "lacks 1 of master's commits" && expect_out 'fix: git pull --ff-only'
expect_no_out 'PARTIAL PASS'
[ "$(result current)" = "fail unread=false" ] || fail_case "result: $(result current)"
git pull -q --ff-only origin master
expect_exit 3 fleet-doctor --only github && expect_out '^PASS  current'

case_ "current: on another branch behind master, the fix switches to master first"
git switch -q -c old HEAD~1
expect_exit 1 fleet-doctor --only github && expect_out 'fix: git switch master && git pull --ff-only'
git switch -q master

case_ "current: commits of its own on top of master's tip pass, and are said; behind as well fails"
git commit -q --allow-empty -m mine
expect_exit 3 fleet-doctor --only github && expect_out '^PASS  current' && expect_out '1 commit of its own on top'
git -C "$WORK/other" commit -q --allow-empty -m three
git -C "$WORK/other" push -q origin master
expect_exit 1 fleet-doctor --only github && expect_out '^FAIL  example current' && expect_out 'fix: git pull --rebase origin master'
git reset -q --hard HEAD~1
git pull -q --ff-only origin master

case_ "current: an origin it can't fetch is unread, not a pass"
git remote set-url origin "$WORK/nowhere.git"
expect_exit 1 fleet-doctor --only github && expect_out "^FAIL  example current  .*\(couldn't read it\)"
expect_no_out '^PASS  current'
[ "$(result current)" = "fail unread=true" ] || fail_case "result: $(result current)"
git remote set-url origin "$WORK/origin.git"

case_ "a fleet view without ci.writer stops the doctor instead of guessing"
jq 'del(.ci)' "$WORK/fleet.json" >"$WORK/x" && mv "$WORK/x" "$WORK/fleet.json"
expect_exit 1 fleet-doctor --only github && expect_out "couldn't read fleet.nix ci.writer"

finish
