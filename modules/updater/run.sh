# updater-run <command...>: one run of a task, as its repository's user,
# which holds no credential. It asks the pusher for a read token, fetches the
# repository into $STATE_DIRECTORY/<task>/checkout with it, stops if the hold
# file is on the default branch's tip, and otherwise runs the task's command
# at that tip with updater-push and updater-propose on PATH, then writes what
# happened to outcome.json beside the checkout for the unit's ExecStopPost.
# The command may write the run's summary to UPDATER_SUMMARY, summary.md
# beside it, and facts for the task's metrics to UPDATER_FACTS, facts.json
# beside it (one JSON object; metrics.sh says which it reads), each emptied
# at each run's start.
#
# The unit sets UPDATER_REPOSITORY, UPDATER_TASK, UPDATER_APPLY (0 or 1),
# UPDATER_REMOTE, UPDATER_GIT_URL, UPDATER_DEFAULT_BRANCH,
# UPDATER_PROPOSAL_PREFIX and UPDATER_HOLD_FILE (empty for none); CLIENT is
# the pusher's client. Exits 0 for moved, proposed, idle, held and dry-run,
# 1 for refused and error.
dir=$STATE_DIRECTORY/$UPDATER_TASK
checkout=$dir/checkout
outcome=$dir/outcome.json
answers=$dir/answers.jsonl
summary=$dir/summary.md
facts=$dir/facts.json
mkdir -p "$dir"
rm -f "$outcome"
: >"$answers"
: >"$summary"
: >"$facts"

read_sha=""
installation_ok=false
hold=false
status=null
written=false

# finish <outcome>: write outcome.json and exit with the outcome's status.
finish() {
  local result=$1 recorded reported
  # updater-push appends one JSON object per push it asked for.
  if ! recorded=$(jq -cs '.' "$answers" 2>/dev/null); then
    echo "updater-run: $answers isn't JSON lines" >&2
    recorded='[]'
    result=error
  fi
  # The command's facts, if it wrote any: the run's outcome doesn't depend
  # on them.
  if ! reported=$(jq -cs 'if length == 0 then {} elif length == 1 and (.[0] | type) == "object" then .[0] else error("not one object") end' "$facts" 2>/dev/null); then
    echo "updater-run: $facts isn't one JSON object; its facts are left out" >&2
    reported='{}'
  fi
  jq -n \
    --arg repository "$UPDATER_REPOSITORY" \
    --arg task "$UPDATER_TASK" \
    --arg read "$read_sha" \
    --arg outcome "$result" \
    --argjson apply "$([ "$UPDATER_APPLY" = 1 ] && echo true || echo false)" \
    --argjson hold "$hold" \
    --argjson installation_ok "$installation_ok" \
    --argjson status "$status" \
    --argjson answers "$recorded" \
    --argjson facts "$reported" \
    --argjson finished "$(date +%s)" \
    '{repository: $repository, task: $task, read: (if $read == "" then null else $read end),
      outcome: $outcome, apply: $apply, hold: $hold, installation_ok: $installation_ok,
      command_status: $status, pushes: ($answers | length), answers: $answers, facts: $facts,
      finished: $finished}' \
    >"$outcome.tmp"
  mv -f "$outcome.tmp" "$outcome"
  written=true
  echo "updater-run: $UPDATER_REPOSITORY $UPDATER_TASK: $result"
  case $result in
  moved | proposed | idle | held | dry-run) exit 0 ;;
  *) exit 1 ;;
  esac
}
# Anything that stops the run early still writes an outcome: an error. (The
# last run's was removed above, so it can't be read as this one's.)
trap '[ "$written" = true ] || finish error' EXIT

# The read token stays in this shell and in git's environment: printf is a
# builtin, so it's in no process's argv and in no file.
if ! answer=$(python3 "$CLIENT" read-token); then
  printf '%s' "$answer" | jq -c '{result, reasons}' >&2 || true
  finish error
fi
installation_ok=true
basic=$(printf '%s' "$answer" | jq -j '"x-access-token:" + .token' | base64 -w0)
unset answer
git_auth() {
  GIT_TERMINAL_PROMPT=0 \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="http.${UPDATER_GIT_URL%/}/.extraHeader" \
    GIT_CONFIG_VALUE_0="Authorization: Basic $basic" \
    git "$@"
}

if [ ! -e "$checkout/.git" ]; then
  rm -rf "$checkout"
  git init --quiet "$checkout"
  git -C "$checkout" remote add origin "$UPDATER_REMOTE"
fi
git -C "$checkout" remote set-url origin "$UPDATER_REMOTE"
git_auth -C "$checkout" fetch --quiet --prune --no-tags origin '+refs/heads/*:refs/remotes/origin/*'
unset basic
read_sha=$(git -C "$checkout" rev-parse --verify "refs/remotes/origin/$UPDATER_DEFAULT_BRANCH^{commit}")

if [ -n "$UPDATER_HOLD_FILE" ] && git -C "$checkout" cat-file -e "$read_sha:$UPDATER_HOLD_FILE" 2>/dev/null; then
  hold=true
  echo "updater-run: $UPDATER_HOLD_FILE is on $UPDATER_DEFAULT_BRANCH at ${read_sha:0:12}; holding"
  finish held
fi

# Whatever the last run left in the checkout goes.
git -C "$checkout" checkout --quiet --force --detach "$read_sha"
git -C "$checkout" clean -ffdxq

set +e
(cd "$checkout" && UPDATER_ANSWERS=$answers UPDATER_SUMMARY=$summary UPDATER_FACTS=$facts "$@")
status=$?
set -e

# A proposal's pull request opened, updated or closed (updater-propose)
# answers ok.
finish "$(jq -rs --argjson status "$status" '
  if any(.[]; .answer.result == "refused") then "refused"
  elif any(.[]; .answer.result | IN("pushed", "dry-run", "ok") | not) or $status != 0 then "error"
  elif length == 0 then "idle"
  elif any(.[]; .answer.result == "dry-run") then "dry-run"
  elif any(.[] | .answer.updates[]?; .proposal | not) then "moved"
  else "proposed" end' "$answers" 2>/dev/null || echo error)"
