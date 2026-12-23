# Shared by the host repo CI scripts (ci/*.sh). They run in a checkout of the
# host repo, from the reusable workflows in .github/workflows/host-*.yaml and
# friends, with the runner's nix and git, and GH_TOKEN and GH_REPO set.
#
# The daily jobs, and host-deploy under fleet-deploy-auto, also run as tasks
# of nixosModules.updater, which sets UPDATER_TASK. A task holds no
# credential, so there:
# - gh reads with a token the pusher gives, which only gh's own environment
#   gets (gh below), and pull requests and issues aren't read at all: a
#   proposal's branch, named by its target, is the proposal
#   (proposal_branch);
# - nothing fetches: the run fetched every branch before it started;
# - every write goes through the pusher: updater-push for refs (land,
#   propose, and a deploy branch with the system built for it),
#   updater-propose for pull requests and issues. An App's push starts
#   workflows by itself, so nothing dispatches check;
# - a job may report facts for its task's metrics (updater_fact), which
#   GitHub Actions has nowhere to put, so it doesn't look them up there.
# Without UPDATER_TASK each of these does exactly what it did before.
#
# Inputs a run can be replayed at, in either place: UPDATER_NOW (epoch
# seconds) is the clock (utc), and UPDATER_PIN_NIXPKGS and
# UPDATER_PIN_MODULES the upstream revision a job would pick (pinned).
#
# A command that fails inside $( ) stops the substitution, as it would stop
# the script: without this, bash runs the rest of it, and a lookup that
# failed reads as one that found nothing. It doesn't reach a substitution
# in an if, && or || (errexit is off there), so a function that may run in
# one, such as land or propose under refresh-keys' if, checks each step
# itself.
shopt -s inherit_errexit

# gh: gh, and under the updater gh with a read token for the task's
# repository (contents, metadata and actions; any token reads public
# repositories). The token stays in this shell, unexported, and only gh's
# own environment gets it; it's asked for again with under 10 minutes left,
# since a run can outlast the hour a token lasts.
gh() {
  if [ -z "${UPDATER_TASK:-}" ]; then
    command gh "$@"
    return
  fi
  if [ "$(date -u +%s)" -ge "${updater_token_until:-0}" ]; then
    updater_read_token || return 1
  fi
  GH_TOKEN=$updater_token command gh "$@"
}

# gh_token: under the updater, take gh's read token now, in the script's own
# shell, so the gh calls it makes in subshells ($( ), < <( )) share it
# instead of each asking the pusher for one. Nothing in GitHub Actions.
gh_token() {
  [ -z "${UPDATER_TASK:-}" ] || updater_read_token
}

# updater_read_token: a read token from the pusher, in updater_token. The
# answer goes through jq on stdin, never argv, a file or the log.
updater_read_token() {
  local answer expires
  if ! answer=$(updater-read-token); then
    echo "::error::the updater's pusher gave no read token: $(printf '%s' "$answer" | jq -c '{result, reasons}' 2>/dev/null)" >&2
    return 1
  fi
  if ! updater_token=$(printf '%s' "$answer" | jq -er .token); then
    echo "::error::the updater's pusher answered without a token" >&2
    return 1
  fi
  expires=$(printf '%s' "$answer" | jq -r '.expires_at // ""')
  if [ -n "$expires" ] && updater_token_until=$(date -u -d "$expires" +%s 2>/dev/null); then
    updater_token_until=$((updater_token_until - 600))
  else
    # No expiry to go by: a new token for each call.
    updater_token_until=0
  fi
}

# from_file <name>: when the variable is empty and <name>_FILE names a file,
# the variable gets the file's content, unexported, so no command's
# environment carries it: an updater task's secrets arrive as files
# (nixosModules.updater's credentials, <name>_FILE in the credentials
# directory), never in its environment. A file that can't be read fails.
# Otherwise, as in GitHub Actions, nothing changes.
from_file() {
  local from_file_var="$1_FILE" from_file_value
  if [ -n "${!1:-}" ] || [ -z "${!from_file_var:-}" ]; then
    return 0
  fi
  if ! from_file_value=$(cat -- "${!from_file_var}"); then
    echo "::error::$from_file_var names ${!from_file_var}, which can't be read"
    return 1
  fi
  printf -v "$1" '%s' "$from_file_value"
  export -n "${1?}"
}

# utc <format> [relative]: date -u, now or at the relative time from now
# ("-24 hours"). Now is UPDATER_NOW (epoch seconds) when it's set: a run's
# clock is one of its inputs, so it can be replayed later as it ran.
utc() {
  local format=$1 relative=${2:-} base
  if [ -z "${UPDATER_NOW:-}" ]; then
    if [ -n "$relative" ]; then
      date -u -d "$relative" "$format"
    else
      date -u "$format"
    fi
    return
  fi
  if ! [[ $UPDATER_NOW =~ ^[0-9]+$ ]]; then
    echo "::error::UPDATER_NOW is \"$UPDATER_NOW\", not epoch seconds" >&2
    return 2
  fi
  base=$(date -u -d "@$UPDATER_NOW" '+%Y-%m-%d %H:%M:%S UTC')
  date -u -d "$base $relative" "$format"
}

# pinned <variable> <owner/repo> <branch>: the commit the variable pins,
# once GitHub says it's on the repository's branch. A pin stands in for the
# upstream revision the job would pick, so a run can be replayed later at
# the inputs it had; one that isn't a commit of that branch stops the run
# rather than lock something the branch never had.
pinned() {
  local name=$1 repo=$2 branch=$3 pin=${!1:-} status
  if ! [[ $pin =~ ^[0-9a-f]{40}$ ]]; then
    echo "::error::$name is \"$pin\", not a full commit id" >&2
    return 1
  fi
  if ! status=$(gh api "repos/$repo/compare/$branch...$pin" --jq .status); then
    echo "::error::GitHub couldn't compare $name=$pin with $repo's $branch" >&2
    return 1
  fi
  case "$status" in
  identical | behind) echo "$pin" ;;
  *)
    echo "::error::$name=$pin isn't a commit of $repo's $branch (GitHub says it's $status)" >&2
    return 1
    ;;
  esac
}

# placeholders <warn|error>: REPLACE markers left in *.nix or .sops.yaml. The
# workflows whose push leads to a deploy refuse to run while one is left.
placeholders() {
  if git grep -n -e '# REPLACE' -- '*.nix' .sops.yaml; then
    if [ "$1" = error ]; then
      echo "::error::REPLACE markers are left"
      exit 1
    fi
    echo "::warning::REPLACE markers are left; the pushing workflows refuse to run until they're gone"
  fi
}

# build_hosts <host...>: build each host's system.
build_hosts() {
  local host
  for host in "$@"; do
    nix build -L --no-link ".#nixosConfigurations.$host.config.system.build.toplevel" || return 1
  done
}

# land <mode> <branch> <message file> [pr branch]: get the commit at HEAD to
# the branch and start its check run. Pushes made with GITHUB_TOKEN start no
# workflow, so check is started by dispatch. That run's completion fires no
# workflow_run either, so the caller's check.yaml deploys a dispatched run on
# master itself (host-check.yaml's header).
# - push pushes it to the branch: for a repo whose nodes deploy any commit.
# - pr pushes it to the pr branch and opens or updates a pull request that a
#   person lands as their own signed commit: for a repo whose nodes deploy
#   only commits signed by an allowed key, which neither this bot's commit
#   nor GitHub's merge button has.
#
# Under the updater, push asks the pusher to move the branch from the tip
# this run read to HEAD; the App's push starts check itself.
land() {
  local mode=$1 branch=$2 message=$3 pr_branch=${4:-} old new
  case "$mode" in
  push)
    if [ -n "${UPDATER_TASK:-}" ]; then
      old=$(git rev-parse --verify "refs/remotes/origin/$branch") || return 1
      new=$(git rev-parse --verify HEAD) || return 1
      updater_push "refs/heads/$branch" "$old" "$new"
      return
    fi
    git push origin "HEAD:refs/heads/$branch" || return 1
    gh workflow run check.yaml --ref "$branch"
    ;;
  pr)
    propose pr "$branch" "$message" "$pr_branch"
    ;;
  *)
    echo "unknown mode $mode" >&2
    exit 2
    ;;
  esac
}

# propose <mode> <branch> <message file> <pr branch>: push the commit at HEAD
# to the pr branch, start its check, and open or update a pull request for it
# against the branch (the message's subject as title, the rest as body). For
# the jobs that only ever propose (kernel-series, nixos-release, cve-scan's
# whitelist), mode is the repo's: push means the merge button lands it, pr
# adds how to land it as your own signed commit. Either way the commit
# message, trailers included, is what lands.
#
# A repository can refuse GitHub Actions pull requests ("Allow GitHub Actions
# to create and approve pull requests" off). There an issue proposes the
# branch instead, with the same text, its check and how to land it; issues
# need no such setting.
#
# Under the updater the pr branch is proposal_branch's, one per target, and
# updater_propose proposes it.
propose() {
  local mode=$1 branch=$2 message=$3 pr_branch=$4 title open body out
  case "$mode" in
  push | pr) ;;
  *)
    echo "unknown mode $mode" >&2
    exit 2
    ;;
  esac
  if [ -n "${UPDATER_TASK:-}" ]; then
    updater_propose "$mode" "$branch" "$message" "$pr_branch"
    return
  fi
  git push --force origin "HEAD:refs/heads/$pr_branch" || return 1
  gh workflow run check.yaml --ref "$pr_branch" || return 1
  title=$(head -n1 "$message")
  open=$(proposal "$pr_branch" "$branch") || return 1
  body=$(mktemp)
  if [[ $open != issue* ]]; then
    proposal_body "$mode" "$branch" "$message" "$pr_branch" pr >"$body"
    if [ -n "$open" ]; then
      gh pr edit "${open##*#}" --title "$title" --body-file "$body"
      return
    fi
    if out=$(gh pr create --base "$branch" --head "$pr_branch" --title "$title" --body-file "$body" 2>&1); then
      echo "$out"
      return
    fi
    if [[ $out != *"not permitted to create or approve pull requests"* ]]; then
      echo "$out" >&2
      exit 1
    fi
    echo "::notice::GitHub Actions may not open pull requests in $GH_REPO, so an issue proposes $pr_branch"
  fi
  proposal_body "$mode" "$branch" "$message" "$pr_branch" issue >"$body"
  if [ -n "$open" ]; then
    gh issue edit "${open##*#}" --title "$title" --body-file "$body"
  else
    gh issue create --title "$title" --body-file "$body"
  fi
}

# proposal_body <mode> <branch> <message file> <pr branch> <pr|issue>: the
# text of the pull request or issue that proposes the pr branch.
proposal_body() {
  local mode=$1 branch=$2 message=$3 pr_branch=$4 kind=$5 server=${GITHUB_SERVER_URL:-${UPDATER_GIT_URL:-https://github.com}}
  server=${server%/}
  if [ "$kind" = issue ]; then
    proposal_marker "$pr_branch" "$branch"
  fi
  tail -n +3 "$message"
  if [ "$kind" = issue ]; then
    echo
    echo "---"
    echo "The change is the branch \`$pr_branch\`; its check:"
    echo "$server/$GH_REPO/actions/workflows/check.yaml?query=branch%3A$pr_branch"
    if [ "$mode" = push ]; then
      echo
      echo "Land it once check passes: open a pull request from"
      echo "$server/$GH_REPO/compare/$branch...$pr_branch?expand=1 and merge it, or"
      echo
      echo "    git fetch origin $pr_branch && git switch $branch && git pull --ff-only"
      echo "    git cherry-pick FETCH_HEAD"
      echo "    git push origin $branch"
      echo
      echo "Keep the commit message: its trailers tell a staged rollout what the change is."
      echo "The next run closes this issue once there's nothing left to propose."
    fi
  fi
  if [ "$mode" = pr ]; then
    echo
    [ "$kind" = issue ] || echo "---"
    echo "Land this as your own signed commit, not with the merge button: nodes that"
    echo "deploy only signed commits refuse this bot's commit and GitHub's merge."
    echo
    echo "    git fetch origin $pr_branch && git switch $branch && git pull --ff-only"
    echo "    git cherry-pick -S FETCH_HEAD"
    echo "    git push origin $branch"
    echo
    echo "Then close this $([ "$kind" = issue ] && echo issue || echo "pull request"); the next run opens a new one when there's more."
  fi
}

# proposal_marker <pr branch> <branch>: the line that marks the issue
# proposing the pr branch (an HTML comment, hidden on GitHub).
proposal_marker() {
  echo "<!-- proposal: $1 -> $2 -->"
}

# proposal <pr branch> <branch>: the open pull request from the pr branch into
# the branch ("pull request #12"), or else the open issue that proposes it
# ("issue #12"), or nothing. It fails when GitHub (or the pusher) doesn't
# answer: an unknown proposal isn't a missing one, which a caller would open
# again or leave open.
#
# Under the updater, the pr branch is named by what it proposes, and the
# pusher says whether a pull request or issue for it is open (the task has
# no token that reads them): a proposal a person closed, leaving its branch,
# is none, so the next run proposes the branch again, as GitHub Actions'
# run opens a new pull request.
proposal() {
  local number answer
  if [ -n "${UPDATER_TASK:-}" ]; then
    git rev-parse --verify -q "refs/remotes/origin/$1" >/dev/null || return 0
    answer=$(updater-propose --task "$UPDATER_TASK" --find --head "refs/heads/$1" --base "$2" </dev/null) || true
    case "$(printf '%s' "$answer" | jq -r '.action // empty' 2>/dev/null)" in
    found) printf '%s' "$answer" | jq -r '"\(.kind) #\(.number)"' ;;
    none) ;;
    *)
      echo "::error::the updater's pusher didn't say whether $1 is proposed: $(printf '%s' "$answer" | jq -c '{result, reasons}' 2>/dev/null)" >&2
      return 1
      ;;
    esac
    return
  fi
  if ! number=$(gh pr list --head "$1" --base "$2" --state open --json number --jq '.[0].number // empty'); then
    echo "::error::couldn't read $GH_REPO's open pull requests from $1, so whether one proposes it is unknown" >&2
    return 1
  fi
  if [ -n "$number" ]; then
    echo "pull request #$number"
    return
  fi
  if ! number=$(gh api "repos/$GH_REPO/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" \
    --jq "[.[] | select(.pull_request == null and (.body // \"\" | contains(\"$(proposal_marker "$1" "$2")\")))][0].number // empty"); then
    echo "::error::couldn't read $GH_REPO's open issues, so whether one proposes $1 is unknown" >&2
    return 1
  fi
  [ -z "$number" ] || echo "issue #$number"
}

# close_proposal <pr branch> <branch> <comment>: close the pull request or
# issue that proposes the pr branch, if one is open. Under the updater the
# pr branch is the job's name, and every proposal of the job is closed and
# its branch deleted (updater_retire).
close_proposal() {
  local open
  if [ -n "${UPDATER_TASK:-}" ]; then
    updater_retire "$1" "$2" "$3"
    return
  fi
  open=$(proposal "$1" "$2") || return 1
  case "$open" in
  "pull request #"*) gh pr close "${open##*#}" --comment "$3" ;;
  "issue #"*) gh issue close "${open##*#}" --comment "$3" ;;
  esac
}

# fetched <branch>: a revision to read the remote's branch at, or a failure
# when the remote has no such branch. In GitHub Actions it fetches it
# (FETCH_HEAD); under the updater the run's own fetch brought every branch
# already, and the task has no credential to fetch with.
fetched() {
  if [ -n "${UPDATER_TASK:-}" ]; then
    git rev-parse --verify -q "refs/remotes/origin/$1"
  else
    git fetch -q origin "refs/heads/$1" && echo FETCH_HEAD
  fi
}

# proposal_branch <job> <target>: the branch that proposes the job's change
# to target (a revision, a kernel series, a release, or a hash of what it
# proposes). In GitHub Actions it's the job's own branch, which each run
# force-pushes. Under the updater it's one branch per proposal,
# <proposal prefix><job>-<target, to 12 characters>: a run creates it once,
# never rewrites what a person may have added to it, and deletes it when a
# later target supersedes it.
proposal_branch() {
  local job=$1 target=${2:0:12} prefix=${UPDATER_PROPOSAL_PREFIX:-}
  if [ -z "${UPDATER_TASK:-}" ]; then
    echo "$job"
  elif [[ $target =~ ^[0-9A-Za-z._]+$ ]]; then
    echo "${prefix#refs/heads/}$job-$target"
  else
    echo "::error::$job: \"$2\" can't name a proposal's branch" >&2
    return 1
  fi
}

# updater_push <ref> <old> <new, or nothing to delete> [toplevel]: ask the
# pusher to move one of the task's refs from where this run saw it, and
# print its answer; for a deploy branch, toplevel is the system this host
# built from new, which the pusher wants valid on its host. Fails unless it
# pushed or, with the repository's apply off, would have (a dry run: nothing
# changes, and dry_run is set). A push moves the checkout's origin/<branch>
# as git push would, so a later step (cve-scan's whitelist after its fast
# path) starts from what was pushed.
updater_push() {
  local ref=$1 old=$2 new=$3 toplevel=${4:-} answer args tracking=refs/remotes/origin/${1#refs/heads/}
  args=(--task "$UPDATER_TASK" --ref "$ref" --old "$old")
  if [ -n "$new" ]; then
    args+=(--new "$new")
  else
    args+=(--delete)
  fi
  if [ -n "$toplevel" ]; then
    args+=(--toplevel "$toplevel")
  fi
  if ! answer=$(updater-push "${args[@]}" </dev/null); then
    echo "::error::the updater's pusher didn't move $ref: ${answer:-no answer}"
    return 1
  fi
  echo "updater-push $ref: $answer"
  case "$(jq -r .result <<<"$answer")" in
  pushed)
    if [ -n "$new" ]; then
      git update-ref "$tracking" "$new"
    else
      git update-ref -d "$tracking"
    fi
    ;;
  dry-run)
    # shellcheck disable=SC2034 # refresh-keys' notice says so
    dry_run=1
    ;;
  *)
    echo "::error::the updater's pusher answered neither pushed nor dry-run for $ref"
    return 1
    ;;
  esac
}

# updater_propose <mode> <branch> <message file> <pr branch>: propose under
# the updater. The pr branch (proposal_branch's) is created at HEAD unless
# it's there already, in which case it proposes this same target and stays
# as it is; the pusher then opens or updates its pull request (or the issue
# where pull requests can't be opened, with proposal_body's texts), and the
# job's proposals for other targets, which this one supersedes, are closed
# and their branches deleted.
updater_propose() {
  local mode=$1 branch=$2 message=$3 pr_branch=$4 prefix=${UPDATER_PROPOSAL_PREFIX:-} old new body issue job answer
  if [ -z "$prefix" ]; then
    echo "::error::the updater's task $UPDATER_TASK has no proposalPrefix, which every proposal's branch is under"
    return 1
  fi
  if [[ refs/heads/$pr_branch != "$prefix"?* ]]; then
    echo "::error::$pr_branch isn't under the task's proposalPrefix $prefix"
    return 1
  fi
  if [ "$branch" != "${UPDATER_DEFAULT_BRANCH:-}" ]; then
    echo "::error::a proposal is against the repository's default branch, ${UPDATER_DEFAULT_BRANCH:-unknown}, not $branch"
    return 1
  fi
  if old=$(git rev-parse --verify -q "refs/remotes/origin/$pr_branch"); then
    echo "$pr_branch is there already, at ${old:0:12}: it proposes this target, so it stays as it is"
  else
    new=$(git rev-parse --verify HEAD) || return 1
    updater_push "refs/heads/$pr_branch" 0000000000000000000000000000000000000000 "$new" || return 1
  fi
  body=$(mktemp)
  issue=$(mktemp)
  proposal_body "$mode" "$branch" "$message" "$pr_branch" pr >"$body"
  proposal_body "$mode" "$branch" "$message" "$pr_branch" issue >"$issue"
  if ! answer=$(updater-propose --task "$UPDATER_TASK" --head "refs/heads/$pr_branch" --base "$branch" \
    --title "$(head -n1 "$message")" --body-file "$body" --issue-body-file "$issue" </dev/null); then
    echo "::error::the updater's pusher didn't propose $pr_branch: ${answer:-no answer}"
    return 1
  fi
  echo "updater-propose $pr_branch: $answer"
  # A branch that was there already moved nothing: the answer says whether
  # the run was a dry run.
  # shellcheck disable=SC2034 # refresh-keys' notice says so
  [ "$(jq -r .result <<<"$answer")" != dry-run ] || dry_run=1
  job=${pr_branch#"${prefix#refs/heads/}"}
  updater_retire "${job%-*}" "$branch" "Superseded by $pr_branch." "$pr_branch"
}

# updater_retire <job> <branch> <comment> [keep]: close the pull request or
# issue of each of the job's proposals (<proposal prefix><job>-<target>, as
# the run fetched them) but keep's, with the comment, and delete its branch:
# deleted, not force-pushed, so nothing of it is rewritten.
updater_retire() {
  local job=$1 branch=$2 comment=$3 keep=${4:-} prefix=${UPDATER_PROPOSAL_PREFIX:-} refs ref sha short
  # A task without proposals has none to close.
  [ -n "$prefix" ] || return 0
  prefix=${prefix#refs/heads/}
  refs=$(git for-each-ref --format='%(refname) %(objectname)' "refs/remotes/origin/$prefix$job-*") || return 1
  while read -r ref sha <&3; do
    short=${ref#refs/remotes/origin/}
    # Another job's whose name starts with this one's (bump-nixos, bump-nixos-modules) isn't this job's.
    [[ ${short#"$prefix$job-"} =~ ^[0-9A-Za-z._]+$ ]] && [ "$short" != "$keep" ] || continue
    updater-propose --task "$UPDATER_TASK" --close --head "refs/heads/$short" --base "$branch" --comment "$comment" </dev/null || return 1
    updater_push "refs/heads/$short" "$sha" "" || return 1
  done 3<<<"$refs"
}

# updater_facts: whether this run can report facts (under the updater,
# which gives it UPDATER_FACTS).
updater_facts() {
  [ -n "${UPDATER_TASK:-}" ] && [ -n "${UPDATER_FACTS:-}" ]
}

# updater_fact <name> <JSON value>: a fact for the task's metrics, in
# UPDATER_FACTS, replacing any earlier value of the same name;
# nixosModules.updater's metrics.sh says which it reads. Nothing outside the
# updater.
updater_fact() {
  local facts
  updater_facts || return 0
  facts=$(jq -cs --arg name "$1" --argjson value "$2" \
    '(.[0] // {} | if type == "object" then . else {} end) + {($name): $value}' "$UPDATER_FACTS" 2>/dev/null) ||
    facts=$(jq -nc --arg name "$1" --argjson value "$2" '{($name): $value}')
  printf '%s\n' "$facts" >"$UPDATER_FACTS"
}

# follow_root_lock: after the root's flake.lock moved, bring along the lock of
# every flake below it that takes the root as a relative path input: such a
# lock repeats the root's pins, so it would keep building the old ones. An
# input at any other path stays as it is. Sets locks to every lock to
# commit, the root's first.
follow_root_lock() {
  local lock dir inputs input path
  locks=(flake.lock)
  while read -r lock; do
    dir=$(dirname "$lock")
    inputs=$(jq -r '.nodes as $n | $n.root.inputs // {} | to_entries[]
      | select((.value | type) == "string") | [.key, $n[.value].original]
      | select(.[1].type == "path") | "\(.[0]) \(.[1].path)"' "$lock") || return 1
    while read -r input path; do
      [ -n "$input" ] && [ "$(realpath -m "$dir/$path")" = "$(realpath .)" ] || continue
      (cd "$dir" && nix flake update "$input") || return 1
      locks+=("$lock")
    done <<<"$inputs"
  done < <(find . -mindepth 2 -name flake.lock -not -path './.*' | sort)
}

# commit_as_bot <message file> [paths...]: commit as github-actions[bot].
commit_as_bot() {
  local message=$1
  shift
  git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -q -F "$message" "$@"
}

# discord_webhook <url>: whether the URL is a plain Discord webhook,
# <scheme>://<host>/api[/v<n>]/webhooks/<id>/<token>, with any query. Its
# /slack and /github forms take another body, and post_notice refuses them.
discord_webhook() {
  local rest=${1%%[?#]*}
  [[ $rest =~ ^https?://[^/]+/api(/v[0-9]+)?/webhooks/[0-9]+/[A-Za-z0-9_-]+/?$ ]]
}

# post_notice <webhook url> <title> <text> <colour> <host> [run url]: a Discord
# embed posted under the host's name, like nixhost-notify's, to a plain
# Discord webhook URL; any other URL fails without posting. The URL goes in
# on stdin.
post_notice() {
  local url=$1 title=$2 text=$3 color=$4 host=$5 run=${6:-} fields body
  if ! discord_webhook "$url"; then
    echo "::error::The webhook isn't a plain Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>), so the notice wasn't posted."
    return 1
  fi
  fields=$(jq -nc --arg host "$host" --arg run "$run" \
    '[{name: "Host", value: $host, inline: true}] + (if $run == "" then [] else [{name: "Run", value: "[GitHub Actions](\($run))", inline: true}] end)')
  body=$(jq -nc --arg host "$host" --arg title "$title" --arg text "${text:0:3900}" --argjson color "$color" --argjson fields "$fields" \
    '{username: $host, allowed_mentions: {parse: []}, embeds: [{title: $title, description: $text, color: $color, fields: $fields}]}')
  printf 'url = "%s"\n' "${url//\"/%22}" |
    curl -fsS -H "Content-Type: application/json" --data-binary "$body" --config -
}
