# fleet-deploy-auto: what a lib.mkFleet fleet's check workflow deploys once
# check passes on master, from the fleet's checkout, for an updater task to
# run every few minutes: nothing starts a task on a push, so it looks.
#   nix run --inputs-from . nixos-modules#fleet-deploy-auto
# It takes the newest commit on the default branch's first-parent history
# (refs/remotes/origin/$UPDATER_DEFAULT_BRANCH, master by default, as the
# checkout has it; the last 30) with a check.yaml run that passed, checks it
# out, and runs host-deploy for each of that commit's autoTargets (`nix eval
# .#ci`: every installed host of an enabled "auto" environment), as GitHub
# Actions would have when that commit's check passed. A tip whose check is
# still running or failed doesn't hold an older passed commit back, and a
# branch that has the commit already stays as it is (host-deploy).
#
# Every target is tried, and the run fails if any failed. Before anything
# deploys, it fails when fleet.nix names another repository than GH_REPO
# (every host's comin pulls the one fleet.nix names), and when GitHub's
# answer about a commit's runs can't be had or doesn't parse: it never
# deploys because something couldn't be checked. No installed host in an
# auto environment, or no passed commit in the window, is nothing to do.
#
# It holds no write credential and pushes nothing itself. Under the updater
# (UPDATER_TASK) gh reads with the pusher's read token and host-deploy moves
# each branch through the pusher, so the task's refs and deployRefs name the
# deploy branches. Without it gh reads with its own token (GH_TOKEN, or gh's
# login) and host-deploy pushes with git, as in GitHub Actions. Either way
# it checks the commit out: run it in a checkout of its own.
[ "$#" -eq 0 ] || {
  echo "usage: fleet-deploy-auto" >&2
  exit 2
}

fail() {
  echo "::error::$*"
  exit 1
}

# plan: the checkout's autoTargets, as JSON in targets, once its fleet.nix
# names this repository.
plan() {
  local ci repo
  ci=$(nix eval --json .#ci) || fail "the fleet doesn't evaluate at $(git rev-parse --short HEAD)"
  repo=$(nix eval --raw .#fleet.repository) || fail "the fleet's repository doesn't evaluate at $(git rev-parse --short HEAD)"
  if [ "$repo" != "${GH_REPO:-}" ]; then
    fail "fleet.nix says repository = \"$repo\", but this is ${GH_REPO:-no repository (GH_REPO is unset)}: comin pulls the repository fleet.nix names, so nothing deploys"
  fi
  targets=$(jq -ce '.autoTargets | arrays' <<<"$ci") || fail ".#ci has no list of autoTargets"
}

plan
if [ "$targets" = "[]" ]; then
  echo "No installed host in an auto environment: nothing to deploy."
  exit 0
fi

default=${UPDATER_DEFAULT_BRANCH:-master}
tip=$(git rev-parse --verify -q "refs/remotes/origin/$default^{commit}") || fail "the checkout has no origin/$default"
commits=$(git rev-list --first-parent --max-count=30 "$tip") || fail "can't list $default's commits"

# One read token for every gh call below (lib.sh).
gh_token
sha=""
for c in $commits; do
  # gh's exit status first: on an HTTP error it still prints the error body.
  runs=$(gh run list --workflow check.yaml --commit "$c" --limit 50 --json conclusion,status,databaseId,event) ||
    fail "couldn't read check's runs for $c: no deploy without knowing which commit passed"
  jq -e 'type == "array"' <<<"$runs" >/dev/null 2>&1 || fail "check's runs for $c didn't parse"
  passed=$(jq -r '[.[] | select(.status == "completed" and .conclusion == "success")] | first | .databaseId // empty' <<<"$runs")
  if [ -n "$passed" ]; then
    sha=$c
    echo "check passed for $c (run $passed)"
    break
  fi
  echo "$c: no passed check run ($(jq -r 'map("\(.event): \(if .status == "completed" then .conclusion else .status end)") | join(", ") | if . == "" then "none" else . end' <<<"$runs"))"
done
if [ -z "$sha" ]; then
  echo "No passed check run for any of the last $(wc -w <<<"$commits") commits on $default: nothing to deploy."
  exit 0
fi

# The commit's own fleet.nix says which hosts take it, as the plan at that
# commit did in GitHub Actions.
if [ "$(git rev-parse --verify HEAD)" != "$sha" ]; then
  git checkout -q --detach "$sha"
  plan
  if [ "$targets" = "[]" ]; then
    echo "$sha has no installed host in an auto environment: nothing to deploy."
    exit 0
  fi
fi

echo "Deploying $sha: $(jq -r 'map("\(.host) (\(.branch))") | join(", ")' <<<"$targets")"
mapfile -t list < <(jq -r '.[] | "\(.host) \(.branch)"' <<<"$targets")
failed=()
for hb in "${list[@]}"; do
  host=${hb% *} branch=${hb#* }
  if ! host-deploy --host "$host" --sha "$sha" --branch "$branch"; then
    echo "::error::$host: deploying $sha to $branch failed"
    failed+=("$host")
  fi
done
[ "${#failed[@]}" = 0 ] || fail "$sha didn't deploy to ${failed[*]}"
echo "Every auto host's deploy of $sha went through."
