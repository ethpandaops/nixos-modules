#!/usr/bin/env bash
# shellcheck disable=SC2016 # stubs and scripts for other shells are single-quoted on purpose
# fleet/lib.sh: the helpers whose failure would let a script go ahead on
# something it didn't check. Each case is one way that happened, or nearly.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"
cd "$WORK" || exit 1

case_ "a dev shell's variable, grown big, doesn't reach the commands a script runs"
# nix develop exports `out` (its derivation's output path). A script that
# then puts over 128 KiB in `out` hands it to every command it runs, and
# each exec fails with "Argument list too long".
grow='out=$(head -c 200000 /dev/zero | tr "\\0" a); jq -n 1 >/dev/null && echo ran'
expect_exit 0 env IN_NIX_SHELL=impure out=/nix/store/x bash -c "source '$ROOT/fleet/lib.sh'; $grow"
expect_out '^ran$'
# Without lib.sh the same script fails: the case above tests something.
expect_exit nonzero env IN_NIX_SHELL=impure out=/nix/store/x bash -c "$grow"
expect_no_out '^ran$'

# shellcheck source=fleet/lib.sh
source "$ROOT/fleet/lib.sh"

case_ "gh_json: an HTTP error's body on stdout isn't an answer"
stub gh 'echo "{\"message\": \"Not Found\", \"status\": \"404\"}"; exit 1'
expect_exit 1 gh_json repos/x/y && expect_out 'failed'

case_ "gh_json: output that isn't JSON isn't an answer"
stub gh 'echo "rate limited, try later"'
expect_exit 1 gh_json repos/x/y && expect_out "didn't return JSON"

case_ "gh_json: JSON from a successful call is"
stub gh 'echo "[{\"title\": \"comin a\"}]"'
expect_exit 0 gh_json repos/x/y && expect_out 'comin a'

case_ "ssh_to inside a while-read loop reaches every item, not just the first"
# Like ssh, the stub reads its stdin to the end unless that's a terminal.
stub ssh '[ -t 0 ] || cat >/dev/null; echo "checked ${!#}"'
each() {
  while read -r h; do ssh_to "$h" "check $h"; done < <(printf '%s\n' h1 h2 h3)
}
expect_exit 0 each && expect_out 'check h3'
[ "$(grep -c '^checked' <<<"$OUT")" = 3 ] || fail_case "checked $(grep -c '^checked' <<<"$OUT") of 3"

case_ "ssh_pipe hands the caller's stdin to the remote command"
stub ssh 'cat'
pipe() { echo "a script" | ssh_pipe host bash -s; }
expect_exit 0 pipe && expect_out '^a script$'

case_ "confirm without a go stops with exit 4 and the token"
unset FLEET_CONFIRM
token=$(confirm_token install host-a abc123)
expect_exit 4 bash -c "source '$ROOT/fleet/lib.sh'; confirm $token 'wipe host-a'; echo went-on"
expect_out "FLEET_CONFIRM=$token" && expect_no_out 'went-on'

case_ "confirm with another write's token stops too"
other=$(confirm_token install host-b abc123)
[ "$token" != "$other" ] || fail_case "two writes have the same token"
expect_exit 4 env FLEET_CONFIRM="$other" bash -c "source '$ROOT/fleet/lib.sh'; confirm $token 'wipe host-a'; echo went-on"
expect_no_out 'went-on'

case_ "confirm with its own token goes on"
expect_exit 0 env FLEET_CONFIRM="unrelated $token" bash -c "source '$ROOT/fleet/lib.sh'; confirm $token 'wipe host-a'; echo went-on"
expect_out 'went-on'

case_ "require_some: an empty list fails"
expect_exit 1 require_some hosts 0 && expect_out 'not a pass'
expect_exit 0 require_some hosts 2

case_ "hosts_list fails without an inventory instead of listing nothing"
expect_exit nonzero bash -c "source '$ROOT/fleet/lib.sh'; unset FLEET_INVENTORY; hosts_list"
cat >"$WORK/inventory.json" <<'JSON'
{"staging-a": {"env": "staging", "name": "a", "installed": true},
 "staging-b": {"env": "staging", "name": "b", "installed": false}}
JSON
export FLEET_INVENTORY=$WORK/inventory.json
expect_exit 0 hosts_list '.installed' && expect_out '^staging-a$' && expect_no_out 'staging-b'
expect_exit 1 host_json staging-c && expect_out 'no host staging-c'

case_ "discord_webhook_form takes the plain form only"
plain="https://discord.com/api/webhooks/123456789012345678/$(printf 'a%.0s' {1..68})"
expect_exit 0 discord_webhook_form "$plain"
for bad in "$plain/slack" "$plain?wait=true" "${plain/https/http}" "${plain/discord.com/example.org}" \
  "https://discord.com/api/webhooks/123456789012345678/short" REPLACE ""; do
  discord_webhook_form "$bad" && fail_case "took $bad"
done

case_ "discord_webhook_name reads the name, and fails when Discord doesn't answer with one"
stub curl 'cat >/dev/null; echo "{\"name\": \"example-staging admin\", \"channel_id\": \"1\"}"'
expect_exit 0 discord_webhook_name "$plain" && expect_out '^example-staging admin$'
stub curl 'cat >/dev/null; echo "curl: (22) 404" >&2; exit 22'
expect_exit 1 discord_webhook_name "$plain" && expect_out "didn't return the webhook"
stub curl 'cat >/dev/null; echo "{\"message\": \"Unknown Webhook\"}"'
expect_exit 1 discord_webhook_name "$plain" && expect_out 'no webhook name'

case_ "the webhook URL reaches curl on stdin, never its command line"
stub curl 'echo "args: $*"; cat >"'"$WORK"'/curl.stdin"; echo "{\"name\": \"x\"}" >&2'
discord_webhook_name "$plain" >"$WORK/curl.out" 2>&1 || true
grep -q 'webhooks' "$WORK/curl.out" && fail_case "the URL was on curl's command line"
grep -q "$plain" "$WORK/curl.stdin" || fail_case "the URL didn't reach curl's config on stdin"

case_ "redact takes out keys, tokens, passwords and webhook tokens, and keeps the rest"
expect_exit 0 bash -c "source '$ROOT/fleet/lib.sh'; redact" <<'EOF' || true
EOF
input=$'-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----\nAGE-SECRET-KEY-1QQQQQQQQ\npassword: hunter2\ntoken=abc123\nhttps://discord.com/api/webhooks/123/SECRETTOKEN\nhost staging-a is fine'
OUT=$(redact <<<"$input")
expect_no_out 'b3BlbnNzaC1rZXk|1QQQQQQQQ|hunter2|abc123|SECRETTOKEN'
expect_out 'redacted private key' && expect_out 'host staging-a is fine'

case_ "lock_take: a second run on the same lock waits (exit 3)"
mkdir -p "$WORK/locks" && cd "$WORK/locks" || exit 1
lock_take thing
expect_exit 3 bash -c "source '$ROOT/fleet/lib.sh'; lock_take thing"
lock_release
expect_exit 0 bash -c "source '$ROOT/fleet/lib.sh'; lock_take thing; lock_release; echo took"
cd "$WORK" || exit 1

case_ "no_external_checks: hosts that report outside with nothing checking that side is unread, not a pass"
echo '{"logs": {"endpoint": "https://logs.example.org", "userPrefix": "host-"}, "tailnet": null}' >"$WORK/fleet.json"
expect_exit 2 env FLEET_FLEET="$WORK/fleet.json" bash -c "source '$ROOT/fleet/lib.sh'; no_external_checks"
expect_out 'no externalChecks entry'
echo '{"logs": null, "tailnet": null, "metrics": {"main": {"url": "https://metrics.example.org/api/v1/write", "userPrefix": "host-"}}}' >"$WORK/fleet.json"
expect_exit 2 env FLEET_FLEET="$WORK/fleet.json" bash -c "source '$ROOT/fleet/lib.sh'; no_external_checks"
expect_out 'no externalChecks entry'
echo '{"logs": null, "tailnet": null, "metrics": {}}' >"$WORK/fleet.json"
expect_exit 0 env FLEET_FLEET="$WORK/fleet.json" bash -c "source '$ROOT/fleet/lib.sh'; no_external_checks"
expect_out 'report nowhere outside'
expect_exit nonzero env FLEET_FLEET="$WORK/missing.json" bash -c "source '$ROOT/fleet/lib.sh'; no_external_checks"
expect_no_out 'report nowhere outside'

# A sops file encrypted to a throwaway age key, as fleet secrets writes one.
age-keygen -o "$WORK/age.key" 2>/dev/null
export SOPS_AGE_KEY_FILE=$WORK/age.key
sops_file() { # <path> <json object>
  printf '%s' "$2" | sops encrypt --age "$(age-keygen -y "$WORK/age.key")" --input-type json --output-type yaml \
    --filename-override "$1" /dev/stdin >"$1"
}

case_ "placeholder_values: real values aren't placeholders, and nothing is printed"
sops_file "$WORK/real.yaml" '{"k3s-token": "6f1c0e5a9b", "deploy": "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n"}'
expect_exit 0 placeholder_values "$WORK/real.yaml" k3s-token deploy
[ -z "$OUT" ] || fail_case "printed: $OUT"

case_ "placeholder_values: PENDING, REPLACE, empty and blank values are listed by key, never by value"
sops_file "$WORK/mixed.yaml" '{"do-token": "PENDING", "auth": "REPLACE: from the provider", "webhook": "", "blank": " \n", "k3s-token": "6f1c0e5a9b"}'
expect_exit 1 placeholder_values "$WORK/mixed.yaml" do-token auth webhook blank k3s-token
[ "$OUT" = $'do-token\nauth\nwebhook\nblank' ] || fail_case "listed: $OUT"
expect_no_out 'from the provider|6f1c0e5a9b'

case_ "placeholder_values: a key the file doesn't hold isn't its to report"
expect_exit 0 placeholder_values "$WORK/real.yaml" k3s-token not-there

case_ "placeholder_values: a file it can't decrypt is unread (2), not clean"
expect_exit 2 env SOPS_AGE_KEY_FILE=/nonexistent bash -c "source '$ROOT/fleet/lib.sh'; placeholder_values '$WORK/mixed.yaml' do-token"
expect_exit 2 placeholder_values "$WORK/missing.yaml" do-token
printf 'do-token: PENDING\n' >"$WORK/plain.yaml"
expect_exit 2 placeholder_values "$WORK/plain.yaml" do-token

finish
