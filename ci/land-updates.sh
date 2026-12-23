# land-updates --jobs "<job...>": land the lock-file proposals of these jobs,
# such as "update-nixpkgs bump-modules", whose check passed, as an updater
# task (nixosModules.updater). mode push lands an update before its check
# has run; with mode pr and this task it lands only the very commit that
# passed, by fast-forwarding the default branch to it.
#
# It takes a proposal (<proposal prefix><job>-<target>) that is exactly one
# commit on the default branch's tip, changes flake.lock files alone, and
# whose every workflow run has completed: check.yaml's passed, and none of
# the others ended in anything but success or skipped. Anything else stays
# for a person, such as a proposal somebody added to, one whose check
# failed or one somebody closed. One the branch has moved past can't be fast-forwarded to, so it's
# closed and the job proposes it again on the new tip.
#
# At most one lands in a run, since the others are then behind. When GitHub
# doesn't say how the runs ended, the run fails and lands nothing. The task's
# refs need the default branch and the proposal prefix, its paths the lock
# files.
jobs=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --jobs)
    jobs=$2
    shift 2
    ;;
  *)
    jobs=""
    break
    ;;
  esac
done
prefix=${UPDATER_PROPOSAL_PREFIX:-}
if [ -z "$jobs" ] || [ -z "${UPDATER_TASK:-}" ] || [ -z "$prefix" ]; then
  echo "usage: land-updates --jobs \"<job...>\", as an updater task with a proposalPrefix" >&2
  exit 2
fi
branch=${UPDATER_DEFAULT_BRANCH:-master}
tip=$(git rev-parse --verify "refs/remotes/origin/$branch^{commit}")
gh_token

# verdict <commit>: passed, pending or failed, from every workflow run on it.
verdict() {
  local runs
  if ! runs=$(gh api "repos/$GH_REPO/actions/runs?head_sha=$1&per_page=100"); then
    echo "::error::couldn't read the workflow runs on ${1:0:12}" >&2
    return 1
  fi
  jq -er '
    # A workflow that ran again for the same event counts by its newest run.
    [.workflow_runs | group_by([.path, .event])[] | max_by([.run_number, .run_attempt])] as $runs
    | if .total_count > 100 then error("more runs than one page holds")
      elif any($runs[]; .status == "completed" and (.conclusion | IN("success", "skipped") | not)) then "failed"
      elif any($runs[]; .status != "completed") then "pending"
      elif any($runs[]; (.path | startswith(".github/workflows/check.yaml")) and .conclusion == "success") then "passed"
      else "pending" end' <<<"$runs"
}

read -r -a names <<<"$jobs"
for job in "${names[@]}"; do
  proposals=$(git for-each-ref --format='%(refname) %(objectname)' "refs/remotes/origin/${prefix#refs/heads/}$job-*")
  while read -r ref head; do
    [ -n "$ref" ] || continue
    name=${ref#refs/remotes/origin/}
    [[ ${name#"${prefix#refs/heads/}$job-"} =~ ^[0-9A-Za-z._]+$ ]] || continue
    base=$(git merge-base "$tip" "$head")
    if [ "$(git rev-list --count "$base..$head")" != 1 ]; then
      echo "$name isn't one commit, so a person lands it"
      continue
    fi
    if git diff --name-only "$base" "$head" | grep -qvE '(^|/)flake\.lock$'; then
      echo "$name changes more than flake.lock, so a person lands it"
      continue
    fi
    if [ "$base" != "$tip" ]; then
      echo "$name is behind $branch: $job proposes it again on ${tip:0:12}"
      updater_retire "$job" "$branch" "$branch moved on, so this can't land as it was checked. The next $job run proposes it again."
      continue
    fi
    open=$(proposal "$name" "$branch")
    if [ -z "$open" ]; then
      echo "$name isn't proposed any more: a person closed it"
      continue
    fi
    result=$(verdict "$head")
    if [ "$result" != passed ]; then
      echo "$name: its checks are $result on ${head:0:12}"
      continue
    fi
    updater_push "refs/heads/$branch" "$tip" "$head"
    updater_retire "$job" "$branch" "Landed on $branch as $head once its checks passed."
    exit 0
  done <<<"$proposals"
done
echo "nothing to land on $branch"
