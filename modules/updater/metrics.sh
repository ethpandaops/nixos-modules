# updater-metrics <repository> <task> <apply 0|1> <outcome.json> <schedule>:
# a task unit's ExecStopPost, with full privileges, writing
# updater-<repository>-<task>.prom from the run's outcome, and how often the
# task's timer fires (its OnCalendar schedule), so an alert can tell a task
# that stopped running without a list of what to expect. The outcome is the decider's own report, read as
# untrusted: an outcome that isn't one of the known ones, or a "success" from
# a run systemd saw fail, is an error, and only booleans become values, and
# bounded timestamps among the facts. The labels come from the
# configuration, never from the file.
#
# The facts a task's command reported (UPDATER_FACTS, the outcome's .facts),
# each written only when the run reported it, or when the run held or failed
# and an earlier one did (carried over from the last file, so a hold or a
# failure doesn't hide them):
#   waiting_since      updater_waiting_since_timestamp_seconds: since when
#                      the task has waited on what it can't resolve itself,
#                      such as a change ready that its repository's default
#                      branch lacks (bump-modules), or a roll that a failed
#                      check, a blocked host or a missing approval stops
#                      (the promoter), 0 for
#                      none; an integer no older than 400 days and no later
#                      than now
#   held_since         updater_held_since_timestamp_seconds: since when a
#                      hold of the task's own, such as the promoter's hold
#                      file, has held it; the same shape
#   upstream_check_ok  updater_upstream_check_ok: whether the newest
#                      completed check on the default branch of the upstream
#                      the task follows passed; a boolean
# A value of any other shape is left out.
repository=$1 task=$2 apply=$3 file=$4 schedule=$5
name=updater-$repository-$task
now=$(date +%s)
labels="repository=\"$repository\",task=\"$task\""

outcome=$(jq -r '.outcome | if IN("moved", "proposed", "idle", "held", "dry-run", "refused", "error") then . else "error" end' "$file" 2>/dev/null) || outcome=error
case $outcome in
moved | proposed | idle | held | dry-run) success=1 ;;
*) success=0 ;;
esac
# A run stopped at its runtimeMax, or one whose wrapper failed, never
# succeeded, whatever its file says.
if [ "${SERVICE_RESULT:-}" != success ] && [ "$success" = 1 ]; then
  echo "updater-metrics: the run ended with ${SERVICE_RESULT:-no result}, but its outcome says $outcome" >&2
  outcome=error success=0
fi
flag() { jq -e "$1 == true" "$file" >/dev/null 2>&1 && echo 1 || echo 0; }
hold=$(flag .hold)
installation_ok=$(flag .installation_ok)

# The last success outlives failed runs: carried over from the last file.
if [ "$success" = 1 ]; then
  last_success=$now
else
  last_success=$(awk '$1 ~ /^updater_last_success_timestamp_seconds[{]/ && $2 ~ /^[0-9]+$/ { print $2; exit }' \
    "$METRICS_DIR/$name.prom" 2>/dev/null || true)
  last_success=${last_success:-0}
fi

# since <fact>: the fact as a timestamp, when it is one.
since() {
  jq -r --arg fact "$1" --argjson now "$now" '.facts[$fact]
    | if type == "number" and . == floor and (. == 0 or (. >= $now - 400 * 86400 and . <= $now)) then . else empty end' \
    "$file" 2>/dev/null || true
}
waiting=$(since waiting_since)
held_since=$(since held_since)
upstream_ok=$(jq -r '.facts.upstream_check_ok | if type == "boolean" then (if . then 1 else 0 end) else empty end' \
  "$file" 2>/dev/null) || upstream_ok=""
# last <metric> <value regex>: the metric's value in the last file, if it has one.
last() {
  awk -v metric="$1" -v value="$2" 'index($1, metric "{") == 1 && $2 ~ value { print $2; exit }' \
    "$METRICS_DIR/$name.prom" 2>/dev/null || true
}
if [ "$outcome" = held ] || [ "$success" = 0 ]; then
  [ -n "$waiting" ] || waiting=$(last updater_waiting_since_timestamp_seconds '^[0-9]+$')
  [ -n "$held_since" ] || held_since=$(last updater_held_since_timestamp_seconds '^[0-9]+$')
  [ -n "$upstream_ok" ] || upstream_ok=$(last updater_upstream_check_ok '^[01]$')
fi

# The gap between the schedule's next two firings: 300 for every 5 minutes,
# 86400 for daily. None for a schedule that fires once, which nothing waits
# on.
interval=""
if elapses=$(TZ=UTC systemd-analyze calendar --iterations=2 "$schedule" 2>/dev/null); then
  mapfile -t at < <(awk -F': ' '/^ *(Next elapse|Iteration #2):/ { print $2 }' <<<"$elapses")
  if [ "${#at[@]}" = 2 ] && a=$(date -d "${at[0]#* }" +%s) && b=$(date -d "${at[1]#* }" +%s) && [ "$b" -gt "$a" ]; then
    interval=$((b - a))
  fi
fi

{
  echo "# HELP updater_last_run_timestamp_seconds When the task last finished a run."
  echo "# TYPE updater_last_run_timestamp_seconds gauge"
  echo "updater_last_run_timestamp_seconds{$labels} $now"
  echo "# HELP updater_last_success_timestamp_seconds When a run of the task last succeeded (moved, proposed, idle, held or dry-run); 0 if none has."
  echo "# TYPE updater_last_success_timestamp_seconds gauge"
  echo "updater_last_success_timestamp_seconds{$labels} $last_success"
  echo "# HELP updater_outcome The last run's outcome: 1 for it, 0 for the others."
  echo "# TYPE updater_outcome gauge"
  for o in moved proposed idle held dry-run refused error; do
    echo "updater_outcome{$labels,outcome=\"$o\"} $([ "$o" = "$outcome" ] && echo 1 || echo 0)"
  done
  echo "# HELP updater_apply Whether the repository's pushes are applied (0: dry run)."
  echo "# TYPE updater_apply gauge"
  echo "updater_apply{$labels} $apply"
  echo "# HELP updater_hold Whether the last run found the hold file on the default branch."
  echo "# TYPE updater_hold gauge"
  echo "updater_hold{$labels} $hold"
  echo "# HELP updater_installation_ok Whether the GitHub App installation gave the last run a token."
  echo "# TYPE updater_installation_ok gauge"
  echo "updater_installation_ok{$labels} $installation_ok"
  if [ -n "$interval" ]; then
    echo "# HELP updater_interval_seconds How often the task's timer fires: the gap between its schedule's next two firings."
    echo "# TYPE updater_interval_seconds gauge"
    echo "updater_interval_seconds{$labels} $interval"
  fi
  if [ -n "$waiting" ]; then
    echo "# HELP updater_waiting_since_timestamp_seconds Since when the task has waited on what it can't resolve itself, as the task reported it; 0 if nothing."
    echo "# TYPE updater_waiting_since_timestamp_seconds gauge"
    echo "updater_waiting_since_timestamp_seconds{$labels} $waiting"
  fi
  if [ -n "$held_since" ]; then
    echo "# HELP updater_held_since_timestamp_seconds Since when a hold of the task's own has held it, as the task reported it; 0 if none."
    echo "# TYPE updater_held_since_timestamp_seconds gauge"
    echo "updater_held_since_timestamp_seconds{$labels} $held_since"
  fi
  if [ -n "$upstream_ok" ]; then
    echo "# HELP updater_upstream_check_ok Whether the newest completed check on the default branch of the upstream the task follows passed, as the task reported it."
    echo "# TYPE updater_upstream_check_ok gauge"
    echo "updater_upstream_check_ok{$labels} $upstream_ok"
  fi
} | write_metrics "$name"
