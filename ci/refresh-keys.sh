# refresh-keys --host <host> [--branch master] [--mode push|pr]
# [--add propose|push]: refresh
# keys/<login>.keys from github.com/<login>.keys for the people already
# listed (never adding or removing anyone). A key gone from GitHub goes at
# once; a key new on GitHub waits for a person, since whoever gets into a
# listed GitHub account could otherwise log in to every host a day later.
# With mode push the removals land (lib.sh: build the host, commit, push,
# start check) and the additions go to a pull request or issue on the
# refresh-keys branch (lib.sh's propose), which the next run with nothing
# left to add closes. With mode pr a person lands every change anyway, so
# both go in that one proposal. --add push (mode push only) lands the
# additions with the removals instead, for a caller that trusts the listed
# accounts' GitHub keys as they are; a proposal left open then closes.
#
# WEBHOOK (a plain Discord webhook URL), or else the file WEBHOOK_FILE names
# (an updater task's credential WEBHOOK), gets every change and problem;
# without it, or with a URL of another form, the run fails before it changes
# anything rather than change keys unannounced. RUN_URL links the notice to
# the run.
#
# keys/github-ids.json pins each login to its GitHub account ID, so a renamed
# account whose old name someone else registers doesn't hand them a login.
# A fetch that fails, returns lines that aren't SSH keys or returns no keys
# at all (as after someone deletes theirs) keeps the pinned keys and fails
# the run, for a person to decide.
host="" branch=master mode=push add=propose
usage() {
  echo "usage: refresh-keys --host <host> [--branch master] [--mode push|pr] [--add propose|push]" >&2
  exit 2
}
while [ "$#" -gt 0 ]; do
  case "$1" in
  --host)
    host=$2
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
  --add)
    add=$2
    shift 2
    ;;
  *) usage ;;
  esac
done
case "$add" in propose | push) ;; *) usage ;; esac
if [ "$add" = push ] && [ "$mode" != push ]; then
  echo "refresh-keys: --add push lands the additions, which needs --mode push" >&2
  exit 2
fi
if [ -z "$host" ]; then
  echo "refresh-keys: --host is required" >&2
  exit 2
fi
from_file WEBHOOK || exit 1
if [ -z "${WEBHOOK:-}" ]; then
  echo "::error::No webhook: pass one as host-refresh-keys' webhook secret (CI_WEBHOOK in its example), or as an updater task's credential WEBHOOK. Key changes aren't deployed without a notice."
  exit 1
fi
if ! discord_webhook "$WEBHOOK"; then
  echo "::error::The webhook secret isn't a plain Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>, without /slack), so its notices would be lost. Nothing changed."
  exit 1
fi
# A pull request lands nothing; a push to the branch deploys.
[ "$mode" = pr ] || placeholders error
gh_token

work=$(mktemp -d)
: >"$work/removed"
: >"$work/added"
: >"$work/problems"
fingerprints() { ssh-keygen -lf /dev/stdin 2>/dev/null | awk '{print $2, $NF}' || true; }
problem() {
  echo "::warning::$*"
  echo "$*" >>"$work/problems"
}
changed=()
for file in keys/*.keys; do
  login=$(basename "$file" .keys)
  new=$work/$login.new
  id=$(jq -r --arg login "$login" '.[$login] // empty' keys/github-ids.json)
  if [ -z "$id" ]; then
    problem "$login has no account ID in keys/github-ids.json; kept the pinned keys"
    continue
  fi
  if ! account=$(gh api "user/$id" --jq .login); then
    problem "could not look up GitHub account $id ($login); kept the pinned keys"
    continue
  fi
  # GitHub logins ignore case.
  if [ "${account,,}" != "${login,,}" ]; then
    problem "GitHub account $id is now $account, not $login; kept the pinned keys. Rename keys/$login.keys and its users.nix and github-ids.json entries by hand."
    continue
  fi
  if ! curl -fsS --max-time 30 "https://github.com/$account.keys" >"$new"; then
    problem "could not fetch github.com/$account.keys; kept the pinned keys"
    continue
  fi
  lines=$(grep -c . "$new" || true)
  valid=$(ssh-keygen -lf "$new" 2>/dev/null | wc -l || true)
  if [ "$lines" -eq 0 ]; then
    problem "$login has no keys on GitHub; kept the pinned keys. If that's a revocation, empty keys/$login.keys by hand."
    continue
  fi
  if [ "$valid" -ne "$lines" ]; then
    problem "github.com/$account.keys returned $lines lines but $valid SSH keys; kept the pinned keys"
    continue
  fi
  if cmp -s "$file" "$new"; then
    continue
  fi
  comm -23 <(sort "$file") <(sort "$new") | fingerprints | sed "s/^/$login: /" >>"$work/removed"
  comm -13 <(sort "$file") <(sort "$new") | fingerprints | sed "s/^/$login: /" >>"$work/added"
  # The pinned keys GitHub still has, in their pinned order: the file with
  # the removals and none of the additions.
  awk 'NR == FNR { new[$0]; next } $0 in new' "$new" "$file" >"$work/$login.kept"
  changed+=("$login")
done

# What lands on the branch: the removals, and with --add push the additions.
cp "$work/removed" "$work/landing"
[ "$add" = propose ] || cat "$work/added" >>"$work/landing"
# removed: landed, failed, or nothing; proposed: new, already, failed, or nothing.
removed="" proposed=""
if [ "$mode" = push ] && [ -s "$work/landing" ]; then
  for login in "${changed[@]}"; do
    if [ "$add" = push ]; then
      cp "$work/$login.new" "keys/$login.keys"
    else
      cp "$work/$login.kept" "keys/$login.keys"
    fi
  done
  if [ "$add" = push ]; then
    {
      echo "keys: refresh from GitHub"
      echo
      [ ! -s "$work/removed" ] || { echo "Removed:"; cat "$work/removed"; echo; }
      [ ! -s "$work/added" ] || { echo "Added:"; cat "$work/added"; echo; }
    } >"$work/remove-message"
  else
    { echo "keys: remove the keys gone from GitHub"; echo; cat "$work/removed"; } >"$work/remove-message"
  fi
  cat "$work/remove-message"
  if build_hosts "$host" && git add keys && commit_as_bot "$work/remove-message" &&
    land push "$branch" "$work/remove-message"; then
    removed=landed
  else
    removed=failed
  fi
fi

if [ "$removed" != failed ] && { { [ "$add" = propose ] && [ -s "$work/added" ]; } || { [ "$mode" = pr ] && [ -s "$work/removed" ]; }; }; then
  for login in "${changed[@]}"; do
    cp "$work/$login.new" "keys/$login.keys"
  done
  {
    if [ "$mode" = pr ]; then
      echo "keys: refresh from GitHub"
      echo
      [ ! -s "$work/removed" ] || { echo "Removed:"; cat "$work/removed"; echo; }
      [ ! -s "$work/added" ] || { echo "Added:"; cat "$work/added"; echo; }
    else
      echo "keys: add the keys new on GitHub"
      echo
      cat "$work/added"
      echo
      echo "Each one logs in as its person once this lands. Check with them that the key"
      echo "is theirs before landing it. Closed, it comes back the next run while GitHub"
      echo "has the key: remove it there, or the person here, to drop it."
    fi
  } >"$work/message"
  # Under the updater a proposal is named by the keys it proposes.
  keys=$(for f in keys/*.keys; do echo "$f" && cat "$f"; done | sha256sum)
  pr_branch=$(proposal_branch refresh-keys "$keys")
  open=""
  if rev=$(fetched "$pr_branch" 2>/dev/null) && git diff --quiet "$rev" -- keys; then
    open=$(proposal "$pr_branch" "$branch") || proposed=failed
  fi
  if [ "$proposed" = failed ]; then
    :
  elif [ -n "$open" ]; then
    echo "$open already proposes these keys"
    proposed=already
  else
    cat "$work/message"
    if git add keys && commit_as_bot "$work/message" && propose "$mode" "$branch" "$work/message" "$pr_branch"; then
      proposed=new
    else
      proposed=failed
    fi
  fi
elif [ "$removed" != failed ] && [ ! -s "$work/problems" ]; then
  # Nothing left to add, and every account read: a proposal still open has
  # landed, or adds keys GitHub doesn't have any more.
  close_proposal refresh-keys "$branch" "GitHub has no key left to add." ||
    problem "could not close the refresh-keys proposal, which GitHub has no key left for"
fi
# What the proposal holds: the additions, and with mode pr the removals too.
if [ "$mode" = pr ]; then
  cat "$work/removed" "$work/added" >"$work/proposed"
else
  cp "$work/added" "$work/proposed"
fi

text=""
case "$removed" in
landed)
  if [ -n "${dry_run:-}" ]; then
    text+=$'Gone from GitHub; a dry run, so nothing was pushed (the updater doesn\'t apply this repository):\n'"$(cat "$work/landing")"$'\n'
  elif [ "$add" = push ]; then
    text+=$'Changed on GitHub, so landed; it deploys once check passes:\n'"$(cat "$work/landing")"$'\n'
  else
    text+=$'Gone from GitHub, so removed; it deploys once check passes:\n'"$(cat "$work/removed")"$'\n'
  fi
  ;;
failed) text+=$'Gone from GitHub, but the removal didn\'t land (the build, the push or starting check failed; the run says which):\n'"$(cat "$work/landing")"$'\n' ;;
esac
case "$proposed" in
new)
  if [ -n "${dry_run:-}" ]; then
    text+=$'Changed on GitHub; a dry run, so nothing was pushed or proposed (the updater doesn\'t apply this repository):\n'
  elif [ "$mode" = pr ]; then
    text+=$'Changed in a pull request; they deploy once a person lands it:\n'
  else
    text+=$'New on GitHub, so proposed; they deploy once a person who checked them lands it:\n'
  fi
  text+="$(cat "$work/proposed")"$'\n'
  ;;
failed) text+=$'Changed on GitHub but not proposed (the lookup, the commit or the proposal failed; the run says which):\n'"$(cat "$work/proposed")"$'\n' ;;
esac
if [ -s "$work/problems" ]; then
  title="SSH key refresh needs a person" color=15770634
  text+=$'Needs a person:\n'"$(cat "$work/problems")"
elif [ "$proposed" = new ] && [ "$mode" = push ]; then
  title="New SSH keys to check" color=15770634
else
  title="SSH keys changed" color=5793266
fi
if [ -n "$text" ]; then
  echo "$title"
  echo "$text"
  post_notice "$WEBHOOK" "$title" "$text" "$color" "$host" "${RUN_URL:-}"
fi
if [ -s "$work/problems" ] || [ "$removed" = failed ] || [ "$proposed" = failed ]; then
  exit 1
fi
