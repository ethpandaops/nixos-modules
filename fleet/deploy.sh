# fleet deploy <environment> [--sha <commit>] [--break-glass]: moves every
# installed host of an environment to a commit (master's tip by default)
# from a person's own checkout, with their git credentials: what the deploy
# workflow does, for a fleet whose workflows can't push (fleet.nix
# ci.writer = "external"), or by hand in any fleet.
#
# Before changing anything it checks: the environment is on and isn't the
# promoter's (those move node by node); the checkout is clean and at the
# commit, since host-deploy builds the checkout; the deploy workflow's
# gates (fleet-deploy-plan: the commit is on master, its check passed, and
# for a "manual" environment every installed host of the environment before
# it has it; --break-glass skips the last two and says so); each host's
# deploy branch fast-forwards to it; and, for a host whose comin takes only
# signed commits, the commit is signed by a key its branch's current commit
# lists: an SSH key in allowedSignersFile or a GPG key in gpgPublicKeyFiles,
# the two lists comin takes signatures from (so a key the commit adds itself
# doesn't count). Those are the lists comin checks with once the host runs
# that commit; a host behind its branch (a rollback) runs older ones, which
# this can't see from here, and the run says so. comin checks only the tip, so
# it shows the commits each branch takes with it. A host whose branch has
# the commit already is left as it is. Then, with a person's go, host-deploy
# builds each host's system and fast-forwards its branch, one host after
# another, going on past a host that fails. Exit statuses as lib.sh's: 4 is
# waiting for the go.
set -uo pipefail
fleet_root

usage() {
  echo "usage: fleet deploy <environment> [--sha <commit>] [--break-glass]" >&2
  exit 2
}
refuse() {
  echo "refused, nothing changed: $*" >&2
  exit 2
}
environment=${1:-}
[ -n "$environment" ] && [ "${environment#-}" = "$environment" ] || usage
shift
sha="" break_glass=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --sha)
    # shift 2 with one argument left moves nothing, and the loop would spin.
    [ "$#" -ge 2 ] || usage
    sha=$2
    shift 2
    ;;
  --break-glass)
    break_glass=1
    shift
    ;;
  *) usage ;;
  esac
done

fleet_load
repo=$(jq -er .repository "$FLEET_FLEET") || refuse "couldn't read fleet.nix's repository"
# gh asks the fleet's repository, whatever other remotes the checkout has.
export GH_REPO=$repo

# The environments the deploy workflow offers: on, and not the promoter's.
e=$(jq -c --arg env "$environment" '.environments[] | select(.name == $env)' "$FLEET_FLEET") ||
  refuse "couldn't read fleet.nix's environments"
[ -n "$e" ] || refuse "fleet.nix has no environment $environment"
[ "$(jq -r .enable <<<"$e")" = true ] || refuse "$environment is off in fleet.nix: it has no hosts to deploy"
[ "$(jq -r .deploy <<<"$e")" != promoter ] ||
  refuse "$environment's hosts move with the promoter, node by node behind rollout/plan.nix's gates, not by hand"

say "the checkout"
git fetch -q origin +refs/heads/master:refs/remotes/origin/master || refuse "couldn't fetch master"
want=${sha:-origin/master}
sha=$(git rev-parse --verify "$want^{commit}" 2>/dev/null) || refuse "$want isn't a commit here"
checkout_clean || refuse "commit or stash first: host-deploy builds the checkout, so it has to be the commit"
[ "$(git rev-parse HEAD)" = "$sha" ] ||
  refuse "HEAD is $(git rev-parse --short HEAD), not ${sha:0:12}, and host-deploy builds the checkout: git switch --detach ${sha:0:12} first (for master's tip, git switch master && git pull --ff-only)"
echo "clean, at ${sha:0:12}"

say "the deploy workflow's gates (fleet-deploy-plan)"
args=(--env "$environment" --sha "$sha")
if [ "$break_glass" = 1 ]; then
  args+=(--break-glass)
  echo "BREAK-GLASS: ${sha:0:12} goes to $environment without its check run or the environment before it, on a person's word alone"
fi
status=0
plan=$(env -u GITHUB_OUTPUT fleet-deploy-plan "${args[@]}") || status=$?
grep -v -e '^sha=' -e '^targets=' <<<"$plan" | sed -E 's/^::(error|warning|notice)::/\1: /'
[ "$status" = 0 ] || refuse "the gates don't let ${sha:0:12} go to $environment (above)"
[ "$(sed -n 's/^sha=//p' <<<"$plan")" = "$sha" ] || refuse "fleet-deploy-plan planned another commit than ${sha:0:12}"
targets=$(sed -n 's/^targets=//p' <<<"$plan")
pairs=()
read_lines pairs jq -r '.[] | "\(.host) \(.branch)"' <<<"$targets" || refuse "couldn't read the plan's hosts"
(require_some "hosts in the plan" "${#pairs[@]}") || exit 2

say "each host's deploy branch"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
signers=$tmp/allowed_signers gnupg=$tmp/gnupg
# The keys a host's comin takes: its allowedSignersFile read (null for none)
# and each of its gpgPublicKeyFiles read (deploy-keys.nix, which
# tests/default.nix evaluates against the real options). A host on a
# nixos-modules older than gpgPublicKeyFiles has none of those.
lists='@deployKeys@'
moving=() hosts=() problems=() signed=()
for hb in "${pairs[@]}"; do
  h=${hb% *} b=${hb#* }
  if ! git fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b"; then
    problems+=("$h: couldn't fetch its deploy branch $b")
    continue
  fi
  if git merge-base --is-ancestor "$sha" "origin/$b"; then
    echo "$h: $b has ${sha:0:12} already, so it's left as it is"
    continue
  fi
  if ! git merge-base --is-ancestor "origin/$b" "$sha"; then
    problems+=("$h: $b has commits ${sha:0:12} doesn't, and a deploy branch only fast-forwards (comin refuses a rewound one)")
    continue
  fi
  # comin checks only the tip's signature: the tip vouches for all of these.
  echo "$h: $b moves from $(git rev-parse --short "origin/$b") to ${sha:0:12}, taking:"
  git log --oneline "origin/$b..$sha" | sed 's/^/    /'
  # comin checks a new tip against the keys of the system it runs, not the
  # tip's own, so a key the tip adds can't approve the tip. The keys are the
  # ones at the branch's current commit: what comin runs once it took it. A
  # host that rolled back runs older ones and checks against those, so this
  # check can pass a tip that host then refuses; the closing message says
  # so, and comin stays the one that decides. Read from that commit's own
  # flake, whatever nixos-modules it's locked to.
  running=$(git rev-parse "origin/$b")
  if ! keys=$(nix eval --json "git+file://$PWD?rev=$running#nixosConfigurations.$h.config.ethpandaops.deploy" \
    --apply "$lists") ||
    ! jq -e '(.ssh | . == null or type == "string") and (.gpg | type == "array" and all(type == "string"))' \
      <<<"$keys" >/dev/null; then
    problems+=("$h: couldn't read which keys comin on $h takes at ${running:0:12}")
    continue
  fi
  if [ "$(jq '.ssh == null and .gpg == []' <<<"$keys")" = true ]; then
    echo "$h: its comin takes any commit on $b (no allowedSignersFile or gpgPublicKeyFiles at ${running:0:12})"
  else
    # comin takes an SSH signature by a key in allowedSignersFile and a GPG
    # one by a key in gpgPublicKeyFiles, and nothing else: no x509, and no
    # key the person's own keyring trusts. So SSH is checked with GPG off,
    # and GPG with SSH off, in a keyring made anew for each host that holds
    # the host's GPG keys alone, whatever their trust (no-autostart: checking
    # needs no agent, so none is left running in it). Either one passes.
    has_ssh=$(jq '.ssh != null' <<<"$keys") gpg_keys=$(jq '.gpg | length' <<<"$keys")
    rm -rf "$gnupg"
    if ! jq -j '.ssh // ""' <<<"$keys" >"$signers" || ! mkdir -m 700 "$gnupg" ||
      ! echo no-autostart >"$gnupg/gpg.conf"; then
      problems+=("$h: couldn't read which keys comin on $h takes at ${running:0:12}")
      continue
    fi
    # comin reads a file's first armored block alone, whatever its type
    # (gpgPublicKeyFiles), as the promoter does: a key in a later block
    # doesn't count, and a first block that isn't a key doesn't import.
    for ((i = 0; i < gpg_keys; i++)); do
      if ! out=$(jq -j ".gpg[$i]" <<<"$keys" | awk '!done { print } /-----END PGP [A-Z ]+-----/ { done = 1 }' |
        GNUPGHOME=$gnupg gpg -q --batch --import 2>&1); then
        problems+=("$h: couldn't import GPG key $((i + 1)) of the $gpg_keys comin on $h takes at ${running:0:12}: $(tail -n 1 <<<"$out")")
        continue 2
      fi
    done
    by="" why=()
    if [ "$has_ssh" = true ]; then
      if out=$(git -c gpg.ssh.allowedSignersFile="$signers" -c gpg.program=false -c gpg.openpgp.program=false \
        -c gpg.x509.program=false verify-commit "$sha" 2>&1); then
        by="an SSH key"
      else
        out=$(tail -n 1 <<<"$out")
        why+=("${out:-no SSH signature}")
      fi
    fi
    if [ -z "$by" ] && [ "$gpg_keys" -gt 0 ]; then
      if out=$(GNUPGHOME=$gnupg git -c gpg.program=gpg -c gpg.openpgp.program=gpg -c gpg.minTrustLevel=undefined \
        -c gpg.ssh.program=false -c gpg.ssh.allowedSignersFile=/dev/null -c gpg.x509.program=false \
        verify-commit "$sha" 2>&1); then
        by="a GPG key"
      else
        out=$(tail -n 1 <<<"$out")
        why+=("${out:-no GPG signature}")
      fi
    fi
    if [ -z "$by" ]; then
      printf -v out '%s; ' "${why[@]}"
      problems+=("$h: ${sha:0:12} isn't signed by a key comin on $h takes at ${running:0:12} (${out%; }): it would refuse the tip and stay where it is")
      continue
    fi
    echo "$h: ${sha:0:12} is signed by $by comin on $h takes at ${running:0:12}: $(tail -n 1 <<<"$out")"
    signed+=("$h")
  fi
  moving+=("$hb")
  hosts+=("$h")
done
if [ "${#problems[@]}" -gt 0 ]; then
  printf '%s\n' "${problems[@]}" >&2
  refuse "${#problems[@]} of ${#pairs[@]} hosts can't take ${sha:0:12} (above)"
fi
if [ "${#moving[@]}" = 0 ]; then
  echo "every installed host of $environment has ${sha:0:12} on its deploy branch already: nothing to do"
  exit 0
fi

what="Deploy ${sha:0:12} to $environment: ${hosts[*]}. Each host's system is built here, then its deploy branch is pushed with your git credentials, and comin on it switches within a minute."
[ "$break_glass" = 0 ] || what="BREAK-GLASS, without its check run or the environment before it. $what"
confirm "$(confirm_token deploy "$environment" "$sha" "$break_glass" "${hosts[@]}")" "$what"

deployed=() failed=()
for hb in "${moving[@]}"; do
  h=${hb% *} b=${hb#* }
  say "$h: build, then $b to ${sha:0:12}"
  if host-deploy --host "$h" --sha "$sha" --branch "$b" </dev/null; then
    deployed+=("$h")
  else
    failed+=("$h")
  fi
done

echo
[ "${#deployed[@]}" = 0 ] || echo "deploy branch at ${sha:0:12} or past it: ${deployed[*]}"
if [ "${#failed[@]}" -gt 0 ]; then
  echo "FAILED: ${failed[*]}: host-deploy stopped before moving their branches (its output above says why)" >&2
  exit 1
fi
if [ "${#signed[@]}" = 0 ]; then
  echo "Deployed ${sha:0:12} to $environment. comin on each host takes it within a minute; fleet doctor --live shows each runs it and is healthy."
else
  echo "Deployed ${sha:0:12} to $environment: each host's deploy branch has it. comin on each takes it within a minute if it accepts the tip's signature; fleet doctor --live shows which commit each host runs and whether it's healthy."
  echo "comin on ${signed[*]} checks the signature against the keys listed by the system it runs (its allowedSignersFile and gpgPublicKeyFiles). Those are the lists checked above, at its branch's previous commit, unless the host runs an older system (a rollback): then it may refuse ${sha:0:12}, keep what it runs and report the unsigned tip. fleet doctor --live shows which commit each host runs."
fi
