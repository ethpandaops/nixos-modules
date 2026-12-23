# bump-modules [--input nixos-modules] [--repo ethpandaops/nixos-modules]
#   [--min-age-hours 0] [--build "<host...>"] [--branch master]
#   [--mode push|pr]: move the input to the newest commit on the repo's
# default branch whose check run passed and that is at least --min-age-hours
# old; build the hosts, commit and land it (lib.sh), which starts check.
#
# nixos-modules' master only takes pull requests whose check passed, and a
# master commit's own check passes every check (one whose exact derivation
# passed on master before isn't built again). Of commits that land together
# only the newest may have a check: this takes the newest one that passed. A
# fleet with staging takes it at once (--min-age-hours 0): its rollout runs
# staging first. A single host with no staging waits a day, so a bad commit
# can be reverted first.
#
# In a fleet repository (lib.mkFleet's, with fleet.nix at its root), a
# nixos-modules that generates other files than the repository holds (its
# workflows or AGENTS.md's block) fails the fleet's checks.workflows or
# checks.agents, so a push of the bump would fail check, and neither
# GITHUB_TOKEN nor the updater's App may push workflow files anyway. Then the
# bump is proposed instead, in either mode, for a person to run
# `fleet upgrade` on its branch and merge it.
#
# Under the updater a run also reports two facts for its task's metrics
# (lib.sh's updater_fact), which GitHub Actions has nowhere to put and so
# doesn't look up:
# - upstream_check_ok: whether the newest completed check on the repo's
#   default branch passed, whatever its age. While it's red, no fleet takes
#   anything newer than the last commit that passed.
# - waiting_since: since when the fleet could have taken a newer commit than
#   it has: the commit date of the oldest commit after the locked one whose
#   check passed, plus --min-age-hours. 0 when there's none, or when this run
#   lands it. A proposal waiting for a person, a person closing it, or a run
#   failing all leave it where it was, so it says how long the fleet has
#   gone without, across every proposal that came and went.
# A fact GitHub doesn't answer for is left out, with a warning: the bump
# doesn't depend on it. A pinned run reports neither.
#
# UPDATER_NOW (epoch seconds) is the clock the age is measured at, and
# UPDATER_PIN_MODULES the commit to take instead of looking for one (it has
# to be on the repo's default branch), so a run can be replayed at its
# inputs.
input=nixos-modules repo=ethpandaops/nixos-modules min_age=0 build="" branch=master mode=push
while [ "$#" -gt 0 ]; do
  case "$1" in
  --input)
    input=$2
    shift 2
    ;;
  --repo)
    repo=$2
    shift 2
    ;;
  --min-age-hours)
    min_age=$2
    shift 2
    ;;
  --build)
    build=$2
    shift 2
    ;;
  --branch)
    branch=$2
    shift 2
    ;;
  --mode)
    mode=$2
    shift 2
    ;;
  *)
    echo "usage: bump-modules [--input nixos-modules] [--repo ethpandaops/nixos-modules] [--min-age-hours 0] [--build \"<host...>\"] [--branch master] [--mode push|pr]" >&2
    exit 2
    ;;
  esac
done
read -r -a hosts <<<"$build"

# check_verdict <commit>: success when one of the commit's check runs passed
# (a re-run that passed counts, as it does for the commit the bump takes),
# failure when they all completed otherwise, nothing while none has
# completed.
check_verdict() {
  gh api "repos/$repo/commits/$1/check-runs?check_name=check" \
    --jq '[.check_runs[] | select(.conclusion != null) | .conclusion]
      | if length == 0 then empty elif any(. == "success") then "success" else "failure" end'
}

# report_upstream: upstream_check_ok, from the newest of the default
# branch's commits whose check has completed.
report_upstream() {
  local shas sha verdict
  if ! shas=$(gh api "repos/$repo/commits?sha=$default&per_page=20" --jq '.[].sha'); then
    echo "::warning::couldn't read $repo's newest $default commits, so whether its check passes isn't reported"
    return 0
  fi
  while read -r sha; do
    [ -n "$sha" ] || continue
    if ! verdict=$(check_verdict "$sha"); then
      echo "::warning::couldn't read the check runs of $repo commit ${sha:0:12}, so whether its check passes isn't reported"
      return 0
    fi
    case "$verdict" in
    success)
      echo "$repo $default: the newest completed check passed, at ${sha:0:12}"
      updater_fact upstream_check_ok true
      return 0
      ;;
    failure)
      echo "$repo $default: the newest completed check failed, at ${sha:0:12}"
      updater_fact upstream_check_ok false
      return 0
      ;;
    esac
  done <<<"$shas"
  echo "::warning::none of $repo's newest $default commits has a completed check, so whether it passes isn't reported"
}

# report_waiting <commit time of the locked one> <new commit> <its commit
# date>: waiting_since, from the oldest commit after the locked one whose
# check passed, which at the latest is the new one.
report_waiting() {
  local locked_at=$1 new=$2 new_date=$3 since list committed sha at verdict
  if [ "$(date -u -d "$new_date" +%s)" -le "$locked_at" ]; then
    updater_fact waiting_since 0
    return 0
  fi
  since=$(date -u -d "@$locked_at" +%Y-%m-%dT%H:%M:%SZ)
  if ! list=$(gh api "repos/$repo/commits?sha=$default&since=$since&until=$cutoff&per_page=100" --paginate \
    --jq '.[] | "\(.commit.committer.date) \(.sha)"'); then
    echo "::warning::couldn't read $repo's $default commits since ${since}, so since when the fleet could take one isn't reported"
    return 0
  fi
  while read -r committed sha; do
    [ -n "$sha" ] || continue
    at=$(date -u -d "$committed" +%s)
    { [ "$at" -gt "$locked_at" ] && [[ $committed < "$cutoff" || $committed == "$cutoff" ]]; } || continue
    if [ "$sha" != "$new" ]; then
      if ! verdict=$(check_verdict "$sha"); then
        echo "::warning::couldn't read the check runs of $repo commit ${sha:0:12}, so since when the fleet could take one isn't reported"
        return 0
      fi
      [ "$verdict" = success ] || continue
    fi
    updater_fact waiting_since "$((at + min_age * 3600))"
    return 0
  done < <(sort <<<"$list")
  # The listing missed the new one: it's there all the same.
  updater_fact waiting_since "$(($(date -u -d "$new_date" +%s) + min_age * 3600))"
}

# A pull request lands nothing; a push to the branch deploys.
[ "$mode" = pr ] || placeholders error
gh_token
old_rev=$(jq -r --arg input "$input" '.nodes[.nodes.root.inputs[$input]].locked.rev' flake.lock)
old_modified=$(jq -r --arg input "$input" '.nodes[.nodes.root.inputs[$input]].locked.lastModified' flake.lock)
cutoff=$(utc +%Y-%m-%dT%H:%M:%SZ "-$min_age hours")
default=$(gh api "repos/$repo" --jq .default_branch)
new_rev=""
if [ -n "${UPDATER_PIN_MODULES:-}" ]; then
  new_rev=$(pinned UPDATER_PIN_MODULES "$repo" "$default")
else
  # A lookup GitHub doesn't answer fails the run: it's no answer, not "no
  # commit passed".
  commits=$(gh api "repos/$repo/commits?sha=$default&until=$cutoff&per_page=30" --jq '.[] | "\(.sha) \(.commit.committer.date)"') || {
    echo "::error::couldn't read $repo's $default commits from GitHub"
    exit 1
  }
  while read -r sha committed; do
    [ -n "$sha" ] || continue
    [[ $committed < "$cutoff" || $committed == "$cutoff" ]] || continue
    passed=$(gh api "repos/$repo/commits/$sha/check-runs?check_name=check" \
      --jq '[.check_runs[] | select(.conclusion == "success")] | length') || {
      echo "::error::couldn't read the check runs of $repo commit ${sha:0:12} from GitHub"
      exit 1
    }
    if [ "$passed" -gt 0 ]; then
      new_rev=$sha
      break
    fi
  done <<<"$commits"
fi
reporting=false
if [ -z "${UPDATER_PIN_MODULES:-}" ] && updater_facts; then
  reporting=true
  report_upstream
  if [ -z "$new_rev" ] || [ "$new_rev" = "$old_rev" ]; then
    updater_fact waiting_since 0
  else
    # committed is the new commit's: the loop stopped at it.
    report_waiting "$old_modified" "$new_rev" "$committed"
  fi
fi
if [ -z "$new_rev" ]; then
  echo "::warning::no commit on $repo $default with a passing check among the last 30 that are $min_age hours old or more"
  exit 0
fi
if [ "$new_rev" = "$old_rev" ]; then
  echo "$input ${old_rev:0:12} is the newest $repo commit with a passing check and $min_age hours old or more"
  exit 0
fi
pr_branch=$(proposal_branch "bump-$input" "$new_rev")
# proposes <revision>: whether the bump's branch has the new commit already.
proposes() {
  [ "$(git show "$1:flake.lock" | jq -r --arg input "$input" '.nodes[.nodes.root.inputs[$input]].locked.rev')" = "$new_rev" ]
}
# left_open: what proposes the new commit already, which the run leaves as
# it is: the bump's branch having it, in GitHub Actions; under the updater,
# the branch's open pull request or issue, as one a person closed, leaving
# the branch, is proposed again from it (proposal). Nothing when neither.
left_open() {
  local rev found
  rev=$(fetched "$pr_branch" 2>/dev/null) && proposes "$rev" || return 0
  if [ -z "${UPDATER_TASK:-}" ]; then
    echo "$pr_branch"
    return
  fi
  found=$(proposal "$pr_branch" "$branch") || return 1
  [ -z "$found" ] || echo "$found from $pr_branch"
}
if [ "$mode" = pr ]; then
  open=$(left_open)
  if [ -n "$open" ]; then
    echo "$open already has ${new_rev:0:12}"
    exit 0
  fi
fi
nix flake lock --override-input "$input" "github:$repo/$new_rev"
if [ "$(jq -r --arg input "$input" '.nodes[.nodes.root.inputs[$input]].locked.lastModified' flake.lock)" -le "$old_modified" ]; then
  echo "::notice::the locked $input ${old_rev:0:12} is newer than ${new_rev:0:12}; leaving it"
  git checkout -- flake.lock
  exit 0
fi

# A fleet's generated files, held to the bumped nixos-modules by the fleet's
# own checks: evaluating each check's derivation runs its comparison. One
# that fails for anything but generated files out of step (its message says
# to run fleet upgrade) stops the run, as it would stop check.
stale=()
if [ -f fleet.nix ]; then
  system=$(nix eval --raw .#fleet.system)
  for check in workflows agents; do
    if ! out=$(nix eval --raw ".#checks.$system.$check.drvPath" 2>&1); then
      if [[ $out != *"fleet -- upgrade"* ]]; then
        printf '%s\n' "$out"
        echo "::error::the fleet's checks.$check doesn't evaluate with $input ${new_rev:0:12}"
        exit 1
      fi
      stale+=("checks.$check")
    fi
  done
fi
# A person may have run fleet upgrade on the proposal already: it stays.
if [ "${#stale[@]}" -gt 0 ] && [ "$mode" != pr ]; then
  open=$(left_open)
  if [ -n "$open" ]; then
    echo "$open already has ${new_rev:0:12}, for a person to run fleet upgrade on and merge"
    exit 0
  fi
fi

message=$(mktemp)
{
  echo "flake.lock: $input ${old_rev:0:12}..${new_rev:0:12}"
  echo
  echo "https://github.com/$repo/compare/$old_rev...$new_rev"
  echo
  gh api "repos/$repo/compare/$old_rev...$new_rev" --jq '.commits[] | "- \(.commit.message | split("\n")[0])"'
  if [ "${#stale[@]}" -gt 0 ]; then
    echo
    echo "This $input generates other files than the repository holds (${stale[*]}"
    echo "fail without them), and this job may not push workflow files, so it proposes"
    echo "the bump instead of landing it. A person runs \`nix run .#fleet -- upgrade\` on"
    echo "$pr_branch, commits what it writes, and merges once check passes."
  fi
} >"$message"
cat "$message"
follow_root_lock
build_hosts "${hosts[@]}"
commit_as_bot "$message" "${locks[@]}"
if [ "${#stale[@]}" -gt 0 ]; then
  propose "$mode" "$branch" "$message" "$pr_branch"
else
  land "$mode" "$branch" "$message" "$pr_branch"
  # Pushed, the fleet has what it could take; a pull request waits.
  if $reporting && [ "$mode" = push ] && [ -z "${dry_run:-}" ]; then
    updater_fact waiting_since 0
  fi
fi
