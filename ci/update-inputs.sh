# update-inputs [--branch <default branch>] [--mode push|pr]: every input of
# the flake to the newest commit of the branch or ref its flake.nix names
# (nix flake update), proposed in one pull request against the branch, with
# a link to each input's upstream changes. A person lands it once check
# passes: with the merge button (push, the default), or as their own signed
# commit (pr, for a repository whose hosts deploy only signed commits, as
# lib.sh's propose says in the pull request). When every input is current,
# the job's open proposals are closed instead.
#
# It runs as an updater task (nixosModules.updater), which holds no
# credential: the proposal is one branch per flake.lock it proposes,
# <proposal prefix>update-inputs-<12 characters of the lock's git blob id>,
# which a run creates once and never rewrites, and a run that proposes
# another lock closes the older proposals and deletes their branches
# (lib.sh's propose and close_proposal). The task's policy needs only its
# proposal prefix in refs and flake.lock in paths. The pusher refuses a lock
# that adds or removes a node, as when an input's own inputs change
# upstream: that update is a person's.
branch=${UPDATER_DEFAULT_BRANCH:-} mode=push
while [ "$#" -gt 0 ]; do
  case "$1" in
  --branch)
    branch=$2
    shift 2
    ;;
  --mode)
    mode=$2
    shift 2
    ;;
  *)
    echo "usage: update-inputs [--branch <default branch>] [--mode push|pr]" >&2
    exit 2
    ;;
  esac
done
[ -n "$branch" ] || branch=$(gh api "repos/$GH_REPO" --jq .default_branch)

# A proposal is against the branch's tip, which the checkout has to be at.
tip=$(git rev-parse --verify "$(fetched "$branch")^{commit}")
if [ "$(git rev-parse --verify HEAD)" != "$tip" ]; then
  echo "::error::update-inputs proposes against $branch's tip ${tip:0:12}, and the checkout is at $(git rev-parse --short=12 HEAD)"
  exit 1
fi

old=$(mktemp)
cp flake.lock "$old"
nix flake update
if git diff --quiet -- flake.lock; then
  echo "every input on $branch is current"
  close_proposal update-inputs "$branch" "Every input on $branch is current; nothing to update."
  exit 0
fi

# One line per input that moved: its name, the day its new commit is from,
# and its upstream changes (a GitHub compare, or the two revisions).
changes=$(jq -r --slurpfile old "$old" '
  .nodes | to_entries[] | select(.key != "root")
  | (.value.locked // {}) as $to
  | ($old[0].nodes[.key].locked // {}) as $from
  | select($from != $to)
  | "- \(.key), \($to.lastModified // 0 | todate | .[0:10]): " + (
      if $to.type == "github" and ($from.rev // "") != "" and $to.rev != null
      then "https://github.com/\($to.owner)/\($to.repo)/compare/\($from.rev)...\($to.rev)"
      else "\($from.rev // "none" | .[0:12])..\($to.rev // "none" | .[0:12])" end)' flake.lock)
message=$(mktemp)
{
  echo "flake.lock: update inputs"
  echo
  echo "$changes"
  echo
  echo "Each input is at the newest commit of the branch its flake.nix names."
  echo "Land it once check passes."
} >"$message"
cat "$message"
commit_as_bot "$message" flake.lock
pr_branch=$(proposal_branch update-inputs "$(git rev-parse HEAD:flake.lock)")
propose "$mode" "$branch" "$message" "$pr_branch"
