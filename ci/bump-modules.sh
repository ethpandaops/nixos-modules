# bump-modules [--input nixos-modules] [--repo ethpandaops/nixos-modules]
#   [--min-age-hours 0] [--build "<host...>"] [--branch master]
#   [--mode push|pr]: move the input to the newest commit on the repo's
# default branch whose check run passed and that is at least --min-age-hours
# old; build the hosts, commit and land it (lib.sh), which starts check.
#
# nixos-modules' master only takes pull requests whose check passed, and a
# master commit's own check runs every VM test. A fleet with staging takes it
# at once (--min-age-hours 0): its rollout runs staging first. A single host
# with no staging waits a day, so a bad commit can be reverted first.
#
# In a fleet repository (lib.mkFleet's, with fleet.nix at its root), a
# nixos-modules that generates other files than the repository holds (its
# workflows or AGENTS.md's block) fails the fleet's checks.workflows or
# checks.agents, so a push of the bump would fail check, and neither
# GITHUB_TOKEN nor the updater's App may push workflow files anyway. Then the
# bump is proposed instead, in either mode, for a person to run
# `fleet upgrade` on its branch and merge it.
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
build_hosts "${hosts[@]}"
commit_as_bot "$message" flake.lock
if [ "${#stale[@]}" -gt 0 ]; then
  propose "$mode" "$branch" "$message" "$pr_branch"
else
  land "$mode" "$branch" "$message" "$pr_branch"
fi
