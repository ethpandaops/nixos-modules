# host-deploy --host <host> --sha <commit> [--branch deploy]: build the host's
# system at the commit (the checkout) and fast-forward the deploy branch to
# it. comin on the box pulls that branch, so it only ever moves forward.
#
# Several runs may build side by side (no concurrency group: GitHub cancels a
# queued run when another queues, which could drop the newest commit). Each
# push is a fast-forward, so the newest commit wins and an older one finds
# the branch already past it.
#
# Under the updater (UPDATER_TASK set: fleet-deploy-auto runs it there) it
# fetches and pushes nothing. It checks the commit out when the checkout
# isn't at it (a task's checkout is its own copy, at the default branch's
# tip), reads the branch as the run's fetch left it, and when that doesn't
# contain the commit yet, builds the system and asks the pusher to move the
# branch from there to the commit, naming the system it built: the pusher
# moves a deploy branch only to a commit on the default branch, and only
# with a system valid on its host. A branch that has the commit already is
# left as it is, without a build. A dry run succeeds having moved nothing.
# A refusal fails the run, and so does a branch the run didn't fetch (the
# pusher creates no deploy branch; `fleet install` sets it first), with no
# second try: a branch that moved since the run's fetch had another writer,
# which a deploy branch under the updater shouldn't have.
host="" sha="" branch=deploy
while [ "$#" -gt 0 ]; do
  case "$1" in
  --host)
    host=$2
    shift 2
    ;;
  --sha)
    sha=$2
    shift 2
    ;;
  --branch)
    branch=$2
    shift 2
    ;;
  *)
    echo "usage: host-deploy --host <host> --sha <commit> [--branch deploy]" >&2
    exit 2
    ;;
  esac
done
if [ -z "$host" ] || [ -z "$sha" ]; then
  echo "host-deploy: --host and --sha are required" >&2
  exit 2
fi

if [ -n "${UPDATER_TASK:-}" ]; then
  if ! full=$(git rev-parse --verify -q "$sha^{commit}"); then
    echo "::error::$sha isn't a commit the run fetched"
    exit 1
  fi
  sha=$full
  # What's checked and built is the commit being deployed, as in GitHub
  # Actions, where the checkout is at it.
  if [ "$(git rev-parse --verify HEAD)" != "$sha" ]; then
    git checkout -q --detach "$sha"
  fi
  placeholders error
  if ! old=$(git rev-parse --verify -q "refs/remotes/origin/$branch"); then
    echo "::error::the run fetched no $branch: the updater's pusher creates no deploy branch, so set it first (fleet install does)"
    exit 1
  fi
  if git merge-base --is-ancestor "$sha" "$old"; then
    echo "$branch already contains $sha"
    exit 0
  fi
  toplevel=$(nix build -L --no-link --print-out-paths ".#nixosConfigurations.$host.config.system.build.toplevel")
  updater_push "refs/heads/$branch" "$old" "$sha" "$toplevel" || exit 1
  if [ -n "${dry_run:-}" ]; then
    echo "a dry run: $branch stays at $old"
  fi
  exit 0
fi

placeholders error
build_hosts "$host"
for attempt in 1 2 3; do
  git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" || true
  if git merge-base --is-ancestor "$sha" "origin/$branch" 2>/dev/null; then
    echo "$branch already contains $sha"
    exit 0
  fi
  if git push origin "$sha:refs/heads/$branch"; then
    exit 0
  fi
  echo "push $attempt rejected; looking again"
  sleep 10
done
echo "::error::$branch is neither behind nor ahead of $sha; was its source or $branch rewritten?"
exit 1
