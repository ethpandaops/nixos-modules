#!/usr/bin/env bash
# shellcheck disable=SC2016 # stubs are single-quoted on purpose
# fleet deploy, on a made-up fleet with nix, gh and host-deploy stubbed: it
# moves nothing without a person's go, refuses what the deploy workflow's
# gates or a host's comin would refuse, and then runs host-deploy once for
# each host with that host's branch.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"

# The SSH keys that sign commits: `signer` is on the list the hosts run,
# `newkey` and `other` aren't.
for k in signer newkey other; do
  ssh-keygen -q -t ed25519 -N '' -C "$k" -f "$WORK/$k"
done
signers_line() { echo "test@example.org $(cut -d' ' -f1,2 "$WORK/$1.pub")"; }
# sign <key> <commit arguments...>: a commit signed with the key.
sign() {
  local key=$1
  shift
  git -c gpg.format=ssh -c user.signingkey="$WORK/$key" commit -q -S "$@"
}
# The GPG keys that sign commits, in the person's own keyring, which trusts
# both: `listed` is in the hosts' GPG key files (gpg/listed.asc), `outsider`
# isn't.
mkdir -m 700 "$WORK/gnupg"
for k in listed outsider; do
  GNUPGHOME=$WORK/gnupg gpg -q --batch --passphrase '' --quick-gen-key "$k <$k@example.org>" ed25519 sign never 2>/dev/null
done
# gpg_sign <key> <commit arguments...>: a commit signed with the GPG key.
gpg_sign() {
  local key=$1
  shift
  GNUPGHOME=$WORK/gnupg git -c gpg.program=gpg -c user.signingkey="<$key@example.org>" commit -q -S "$@"
}

# A fleet repository with an origin, and staging's two hosts and
# production's one at the first commit, whose allowed_signers lists `signer`
# and whose gpg/ holds `listed`'s public key.
repo=$WORK/repo
git init -q --bare "$WORK/origin.git"
git init -q -b master "$repo"
echo '{ }' >"$repo/fleet.nix"
signers_line signer >"$repo/allowed_signers"
mkdir "$repo/gpg"
GNUPGHOME=$WORK/gnupg gpg --armor --export "<listed@example.org>" >"$repo/gpg/listed.asc"
git -C "$repo" add fleet.nix allowed_signers gpg
git -C "$repo" commit -q -m one
git -C "$repo" remote add origin "$WORK/origin.git"
git -C "$repo" push -q origin master
one=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" commit -q --allow-empty -m two
git -C "$repo" push -q origin master
two=$(git -C "$repo" rev-parse HEAD)
for h in staging-a staging-b production-a; do
  git -C "$repo" push -q origin "$one:refs/heads/deploy/$h"
done
cd "$repo" || exit 1

export STUB=$WORK/stub
mkdir -p "$STUB"
cat "$repo/gpg/listed.asc" <(GNUPGHOME=$WORK/gnupg gpg --armor --export "<outsider@example.org>") >"$STUB/two-blocks.asc"
{ echo x | GNUPGHOME=$WORK/gnupg gpg --batch --armor --local-user "<listed@example.org>" --detach-sign; GNUPGHOME=$WORK/gnupg gpg --armor --export "<outsider@example.org>"; } >"$STUB/sig-first.asc"
# nix answers .#ci from a file, and the keys a host's comin takes at a
# commit as the flake at that commit would: its allowedSignersFile read, from
# that commit's allowed_signers for a host marked signed.<host> (null for the
# others), and its gpgPublicKeyFiles read, that commit's gpg/* for a host
# marked gpg.<host> ([ ] for the others), a file that isn't a key after
# them for one marked gpg-bad.<host>, one of two armored blocks, `listed`'s
# then `outsider`'s, for one marked gpg-second.<host>, and one whose first
# block is a signature and second `outsider`'s key for one marked
# gpg-sig-first.<host>. The expression has to take a
# missing gpgPublicKeyFiles as none: a flake locked to a nixos-modules older
# than the option has none.
stub nix '
case "$*" in
*"eval --json .#ci"*) cat "$STUB/ci.json" ;;
*"#nixosConfigurations."*".config.ethpandaops.deploy --apply"*)
  ref=$3
  case "$ref" in "git+file://$PWD?rev="*) ;; *) echo "nix stub: unexpected flake $ref" >&2; exit 1 ;; esac
  case "$5" in *"gpgPublicKeyFiles or [ ]"*) ;; *) echo "nix stub: $5 fails where there is no gpgPublicKeyFiles" >&2; exit 1 ;; esac
  rev=${ref#*\?rev=} rev=${rev%%#*}
  h=${ref#*#nixosConfigurations.} h=${h%%.*}
  [ ! -e "$STUB/eval-fails.$h" ] || { echo "error: the flake at $rev does not evaluate" >&2; exit 1; }
  ssh=null gpg="[]"
  if [ -e "$STUB/signed.$h" ]; then
    list=$(git show "$rev:allowed_signers") || exit 1
    ssh=$(printf "%s\n" "$list" | jq -Rs .) || exit 1
  fi
  if [ -e "$STUB/gpg.$h" ]; then
    gpg=$(git ls-tree --name-only "$rev" gpg/ | while read -r f; do git show "$rev:$f" | jq -Rs . || exit 1; done | jq -s .) || exit 1
  fi
  [ ! -e "$STUB/gpg-bad.$h" ] || gpg=$(jq ". + [\"not a key\n\"]" <<<"$gpg")
  [ ! -e "$STUB/gpg-second.$h" ] || gpg=$(jq --rawfile two "$STUB/two-blocks.asc" ". + [\$two]" <<<"$gpg")
  [ ! -e "$STUB/gpg-sig-first.$h" ] || gpg=$(jq --rawfile two "$STUB/sig-first.asc" ". + [\$two]" <<<"$gpg")
  jq -n --argjson ssh "$ssh" --argjson gpg "$gpg" "{gpg: \$gpg, ssh: \$ssh}" ;;
*) echo "nix stub: no answer for $*" >&2; exit 1 ;;
esac'
stub gh 'echo "[{\"conclusion\": \"success\", \"status\": \"completed\", \"databaseId\": 7, \"event\": \"push\"}]"'
# host-deploy records how it was called, and fails for a host told to.
stub host-deploy '
echo "$*" >>"$STUB/host-deploy.calls"
h=$2
[ ! -e "$STUB/host-deploy-fails.$h" ] || { echo "error: builder for $h failed" >&2; exit 1; }
echo "deployed $h"'

jq -n '{repository: "example/nixos-example", environments: [
  {name: "staging", enable: true, deploy: "auto"},
  {name: "production", enable: true, deploy: "manual"},
  {name: "qa", enable: false, deploy: "manual"},
  {name: "nodes", enable: true, deploy: "promoter"}]}' >"$WORK/fleet.json"
jq -n '{environments: [
  {name: "staging", enable: true, deploy: "auto", installed: ["staging-a", "staging-b"],
   targets: [{host: "staging-a", branch: "deploy/staging-a"}, {host: "staging-b", branch: "deploy/staging-b"}]},
  {name: "production", enable: true, deploy: "manual", installed: ["production-a"],
   targets: [{host: "production-a", branch: "deploy/production-a"}]},
  {name: "qa", enable: false, deploy: "manual", installed: [], targets: []},
  {name: "nodes", enable: true, deploy: "promoter", installed: ["nodes-a"],
   targets: [{host: "nodes-a", branch: "deploy/nodes-a"}]}]}' >"$STUB/ci.json"
jq -n '{"staging-a": {env: "staging"}, "staging-b": {env: "staging"}, "production-a": {env: "production"}}' >"$WORK/inventory.json"
export FLEET_FLEET=$WORK/fleet.json FLEET_INVENTORY=$WORK/inventory.json
unset FLEET_CONFIRM
calls() { cat "$STUB/host-deploy.calls" 2>/dev/null; }
token() { sed -n 's/.*FLEET_CONFIRM=//p' <<<"$OUT"; }

case_ "an environment the promoter moves is refused, and nothing is deployed"
expect_exit 2 fleet-deploy nodes && expect_out 'promoter'
[ -z "$(calls)" ] || fail_case "host-deploy ran: $(calls)"

case_ "an environment that's off or missing is refused, and an option without its value is a usage error"
expect_exit 2 fleet-deploy qa && expect_out 'qa is off'
expect_exit 2 fleet-deploy nowhere && expect_out 'no environment nowhere'
expect_exit 2 timeout 20 fleet-deploy staging --sha && expect_out 'usage'

case_ "without a go it stops with exit 4 and a token, having shown what each branch takes"
expect_exit 4 fleet-deploy staging
expect_out "NEEDS A PERSON'S GO: Deploy ${two:0:12} to staging: staging-a staging-b"
expect_out '^staging-a: deploy/staging-a moves from .* taking:' && expect_out '^ +[0-9a-f]+ two$'
expect_out "^staging-b: its comin takes any commit on deploy/staging-b \(no allowedSignersFile or gpgPublicKeyFiles at ${one:0:12}\)"
[[ $(token) =~ ^deploy-[0-9a-f]{6}$ ]] || fail_case "no token: $(token)"
[ -z "$(calls)" ] || fail_case "host-deploy ran without a go: $(calls)"

case_ "a go for the deploy isn't one for the same deploy with break-glass"
other=$(token)
expect_exit 4 env FLEET_CONFIRM="$other" fleet-deploy staging --break-glass && expect_out 'BREAK-GLASS'
[ "$(token)" != "$other" ] || fail_case "break-glass has the same token"

case_ "a gate of the deploy workflow refuses it: no passed check run"
stub gh 'echo "[]"'
expect_exit 2 fleet-deploy staging && expect_out 'no passed check run' && expect_out 'gates'
stub gh 'echo "[{\"conclusion\": \"success\", \"status\": \"completed\", \"databaseId\": 7, \"event\": \"push\"}]"'

case_ "a manual environment takes only what the one before has, unless break-glass"
expect_exit 2 fleet-deploy production && expect_out "doesn't have $two"
stub gh 'echo "gh must not be asked" >&2; exit 1'
expect_exit 4 fleet-deploy production --break-glass && expect_out 'BREAK-GLASS'
stub gh 'echo "[{\"conclusion\": \"success\", \"status\": \"completed\", \"databaseId\": 7, \"event\": \"push\"}]"'

case_ "hosts that have the commit already are left, and with none to move there's nothing to do"
git switch -q --detach "$one"
expect_exit 0 fleet-deploy production --sha "$one"
expect_out 'deploy/production-a has .* already' && expect_out 'nothing to do' && expect_no_out 'NEEDS A PERSON'
git switch -q master
[ -z "$(calls)" ] || fail_case "host-deploy ran: $(calls)"

case_ "a checkout that isn't the commit, or isn't clean, is refused: host-deploy builds the checkout"
expect_exit 2 fleet-deploy staging --sha "$one" && expect_out "HEAD is .*, not ${one:0:12}"
echo dirty >>fleet.nix
expect_exit 2 fleet-deploy staging && expect_out 'commit or stash'
git checkout -q fleet.nix

case_ "a deploy branch that has commits the commit doesn't is refused"
git switch -q -c elsewhere "$one"
git commit -q --allow-empty -m elsewhere
git push -q origin "HEAD:refs/heads/deploy/staging-a"
git switch -q master
expect_exit 2 fleet-deploy staging && expect_out 'staging-a: deploy/staging-a has commits .* only fast-forwards'
git push -q -f origin "$one:refs/heads/deploy/staging-a"

# From here on, comin on staging-b takes only commits signed by a key on the
# allowed_signers of the commit it runs.
touch "$STUB/signed.staging-b"

case_ "an unsigned tip is refused for a host whose comin takes only signed commits"
expect_exit 2 fleet-deploy staging
expect_out "staging-b: ${two:0:12} isn't signed by a key comin on staging-b takes at ${one:0:12} \(no SSH signature\)"
expect_out 'it would refuse the tip and stay where it is' && expect_no_out 'NEEDS A PERSON'
[ -z "$(calls)" ] || fail_case "host-deploy ran: $(calls)"

case_ "which keys a host's comin takes, unread, is no pass"
touch "$STUB/eval-fails.staging-b"
expect_exit 2 fleet-deploy staging
expect_out "staging-b: couldn't read which keys comin on staging-b takes at ${one:0:12}" && expect_no_out 'NEEDS A PERSON'
rm "$STUB/eval-fails.staging-b"

case_ "a tip signed by a key on the list the host runs passes, and the range it vouches for is shown"
sign signer --allow-empty -m three
git push -q origin master
expect_exit 4 fleet-deploy staging
expect_out "staging-b: $(git rev-parse --short=12 HEAD) is signed by an SSH key comin on staging-b takes at ${one:0:12}"
expect_out '^ +[0-9a-f]+ two$' && expect_out '^ +[0-9a-f]+ three$'

case_ "a key the tip adds to the list can't approve the tip: comin checks with the list it runs"
signers_line newkey >>allowed_signers
sign newkey -am "four: add newkey"
git push -q origin master
expect_exit 2 fleet-deploy staging
expect_out "staging-b: $(git rev-parse --short=12 HEAD) isn't signed by a key comin on staging-b takes at ${one:0:12}"

case_ "a key on the list the host runs approves a tip that takes that key off"
signers_line newkey >allowed_signers
sign signer -am "five: only newkey"
git push -q origin master
expect_exit 4 fleet-deploy staging
expect_out "staging-b: $(git rev-parse --short=12 HEAD) is signed by an SSH key comin on staging-b takes at ${one:0:12}"

case_ "a signature by a key on neither list is refused"
sign other --allow-empty -m six
git push -q origin master
expect_exit 2 fleet-deploy staging && expect_out "isn't signed by a key comin on staging-b takes"

# From here on the person's own keyring, the one git uses, trusts both GPG
# keys.
export GNUPGHOME=$WORK/gnupg

case_ "a GPG signature the person's own keyring trusts is no pass for a host with no GPG keys"
gpg_sign outsider --allow-empty -m gpg-signed
git verify-commit HEAD 2>/dev/null || fail_case "git itself doesn't take the GPG signature, so this case tests nothing"
git push -q origin master
expect_exit 2 fleet-deploy staging && expect_out "staging-b: .* isn't signed by a key comin on staging-b takes"

# From here on comin on staging-b also takes commits signed by a GPG key in
# the gpg/ of the commit it runs, and comin on staging-a takes only those.
touch "$STUB/gpg.staging-a" "$STUB/gpg.staging-b"

case_ "a host whose comin takes only GPG keys has its tips checked: an SSH signature is no pass there"
sign signer --allow-empty -m ssh-signed
git push -q origin master
expect_exit 2 fleet-deploy staging
expect_out "staging-a: $(git rev-parse --short=12 HEAD) isn't signed by a key comin on staging-a takes at ${one:0:12} \(no GPG signature\)"
expect_out "staging-b: $(git rev-parse --short=12 HEAD) is signed by an SSH key comin on staging-b takes at ${one:0:12}"
expect_no_out 'staging-a: its comin takes any commit' && expect_no_out 'NEEDS A PERSON'

case_ "a GPG signature by a key the host doesn't list is refused, though it lists another and the person's own keyring trusts this one"
gpg_sign outsider --allow-empty -m gpg-outsider
git verify-commit HEAD 2>/dev/null || fail_case "git itself doesn't take the GPG signature, so this case tests nothing"
git push -q origin master
expect_exit 2 fleet-deploy staging
expect_out "staging-a: $(git rev-parse --short=12 HEAD) isn't signed by a key comin on staging-a takes at ${one:0:12} \(gpg: "
expect_out "staging-b: $(git rev-parse --short=12 HEAD) isn't signed by a key comin on staging-b takes at ${one:0:12} \(no SSH signature; gpg: "
expect_no_out 'NEEDS A PERSON'

case_ "a GPG key file whose first armored block is a signature is no pass, though its second holds the signer's key"
touch "$STUB/gpg-sig-first.staging-a"
expect_exit 2 fleet-deploy staging
expect_out "staging-a: couldn't import GPG key 2 of the 2 comin on staging-a takes at ${one:0:12}"
expect_no_out 'NEEDS A PERSON'
rm "$STUB/gpg-sig-first.staging-a"

case_ "a GPG key in a file's second armored block is no pass: comin reads the first alone"
touch "$STUB/gpg-second.staging-a"
expect_exit 2 fleet-deploy staging
expect_out "staging-a: $(git rev-parse --short=12 HEAD) isn't signed by a key comin on staging-a takes at ${one:0:12} \(gpg: "
expect_no_out 'NEEDS A PERSON'
rm "$STUB/gpg-second.staging-a"

case_ "a tip signed by a GPG key the host lists passes, and says it's a GPG key"
gpg_sign listed --allow-empty -m gpg-listed
git push -q origin master
expect_exit 4 fleet-deploy staging
expect_out "staging-a: $(git rev-parse --short=12 HEAD) is signed by a GPG key comin on staging-a takes at ${one:0:12}"
expect_out "staging-b: $(git rev-parse --short=12 HEAD) is signed by a GPG key comin on staging-b takes at ${one:0:12}"

case_ "a GPG key file of the host's that doesn't import is no pass"
touch "$STUB/gpg-bad.staging-b"
expect_exit 2 fleet-deploy staging
expect_out "staging-b: couldn't import GPG key 2 of the 2 comin on staging-b takes at ${one:0:12}" && expect_no_out 'NEEDS A PERSON'
rm "$STUB/gpg-bad.staging-b" "$STUB/gpg.staging-a" "$STUB/gpg.staging-b"
gpgconf --kill all 2>/dev/null
unset GNUPGHOME

case_ "with the go, host-deploy runs once for each host, with its branch"
sign signer --allow-empty -m seven
git push -q origin master
tip=$(git rev-parse HEAD)
expect_exit 4 fleet-deploy staging
expect_exit 0 env FLEET_CONFIRM="$(token)" fleet-deploy staging
expect_out 'go given' && expect_out "Deployed ${tip:0:12} to staging"
# The check above read the lists at staging-b's branch; a host that rolled
# back runs older ones, so the run doesn't promise what comin will do, not
# even in its first line.
expect_no_out 'comin on each host takes it within a minute' &&
  expect_out "comin on each takes it within a minute if it accepts the tip's signature"
expect_out "comin on staging-b checks the signature against the keys listed by the system it runs \(its allowedSignersFile and gpgPublicKeyFiles\)" &&
  expect_out "unless the host runs an older system \\(a rollback\\)"
want="--host staging-a --sha $tip --branch deploy/staging-a
--host staging-b --sha $tip --branch deploy/staging-b"
[ "$(calls)" = "$want" ] || fail_case "host-deploy was called with: $(calls)"

case_ "a host whose deploy fails fails the run, by name, and the others still go"
: >"$STUB/host-deploy.calls"
touch "$STUB/host-deploy-fails.staging-a"
expect_exit 4 fleet-deploy staging
expect_exit 1 env FLEET_CONFIRM="$(token)" fleet-deploy staging
expect_out 'FAILED: staging-a' && expect_out 'or past it: staging-b'
[ "$(calls | wc -l)" = 2 ] || fail_case "host-deploy ran $(calls | wc -l) times, want 2"

finish
