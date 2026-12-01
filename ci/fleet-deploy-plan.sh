# fleet-deploy-plan --env <environment> [--sha <commit>] [--break-glass]:
# which hosts a fleet's deploy workflow moves by hand, to which commit
# (lib.mkFleet's `nix eval .#ci`): every installed host of the environment,
# to the commit (master's tip by default). The commit must be on master, its
# check must have passed, and for a "manual" environment every installed
# host of the enabled environment before it must have it on its deploy
# branch already. --break-glass skips the check and the environment before,
# and says so. Writes sha=<commit> and targets=<json list of {host, branch}>
# to $GITHUB_OUTPUT (or stdout). After check passes on master, the check
# workflow deploys the "auto" environments itself (fleet-plan's
# autoTargets).
#
# Everything it can't establish (a failed GitHub API call, a branch it can't
# fetch, an environment with nothing installed before it) stops it: it never
# deploys because something couldn't be checked. Needs a full clone and
# GH_TOKEN with actions: read.
usage() {
  echo "usage: fleet-deploy-plan --env <environment> [--sha <commit>] [--break-glass]" >&2
  exit 2
}
env="" sha="" break_glass=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --env)
    # shift 2 with one argument left moves nothing, and the loop would spin.
    [ "$#" -ge 2 ] || usage
    env=$2
    shift 2
    ;;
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
[ -n "$env" ] || usage

out() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >>"$GITHUB_OUTPUT"; else echo "$1"; fi
}
fail() {
  echo "::error::$*"
  exit 1
}

ci=$(nix eval --json .#ci) || fail "the fleet doesn't evaluate at $(git rev-parse --short HEAD)"

e=$(jq -c --arg env "$env" '.environments[] | select(.name == $env)' <<<"$ci")
[ -n "$e" ] || fail "fleet.nix has no environment $env"
[ "$(jq -r .enable <<<"$e")" = true ] || fail "$env is off in fleet.nix: it has no hosts to deploy"
deploy=$(jq -r .deploy <<<"$e")
[ "$deploy" != promoter ] || fail "$env's hosts move with the promoter, not the deploy workflow"
targets=$(jq -c .targets <<<"$e")
[ "$targets" != "[]" ] || fail "$env has no installed host to deploy to (host.json installed)"

git fetch -q origin +refs/heads/master:refs/remotes/origin/master || fail "can't fetch master"
[ -n "$sha" ] || sha=$(git rev-parse origin/master)
sha=$(git rev-parse --verify "$sha^{commit}" 2>/dev/null) || fail "$sha isn't a commit here"
git merge-base --is-ancestor "$sha" origin/master || fail "$sha isn't on master: only master's commits deploy"

if [ "$break_glass" = 1 ]; then
  echo "::warning::BREAK-GLASS: deploying $sha to $env without checking its check run or the environment before it."
else
  # gh's exit status first: on an HTTP error it still prints the error body.
  runs=$(gh run list --workflow check.yaml --commit "$sha" --limit 50 --json conclusion,status,databaseId,event) ||
    fail "couldn't read check's runs for $sha: no deploy without knowing its check passed"
  jq -e 'type == "array"' <<<"$runs" >/dev/null || fail "check's runs for $sha didn't parse"
  passed=$(jq -r '[.[] | select(.status == "completed" and .conclusion == "success")] | first | .databaseId // empty' <<<"$runs")
  [ -n "$passed" ] || fail "no passed check run for $sha ($(jq -r 'map("\(.event): \(.conclusion // .status)") | join(", ") | if . == "" then "none" else . end' <<<"$runs")): wait for it, or fix it"
  echo "check passed for $sha (run $passed)"

  if [ "$deploy" = manual ]; then
    before=$(jq -c --arg env "$env" '
      [.environments[] | select(.enable)] as $on
      | ($on | map(.name) | index($env)) as $i
      | if $i == null or $i == 0 then null else $on[$i - 1] end' <<<"$ci")
    if [ "$before" != null ]; then
      bname=$(jq -r .name <<<"$before")
      [ "$(jq '.targets | length' <<<"$before")" -gt 0 ] ||
        fail "$bname comes before $env but has no installed host, so nothing shows $sha ran there: install one, or use break-glass"
      mapfile -t branches < <(jq -r '.targets[] | "\(.host) \(.branch)"' <<<"$before")
      for hb in "${branches[@]}"; do
        h=${hb% *} b=${hb#* }
        git fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b" || fail "can't fetch $h's deploy branch $b"
        git merge-base --is-ancestor "$sha" "origin/$b" ||
          fail "$h ($bname) doesn't have $sha on $b yet: $env takes a commit only after $bname had it"
      done
      echo "every $bname host has $sha: ${#branches[@]} checked"
    fi
  fi
fi

echo "Deploying $sha to $env: $(jq -r 'map("\(.host) (\(.branch))") | join(", ")' <<<"$targets")"
out "sha=$sha"
out "targets=$targets"
