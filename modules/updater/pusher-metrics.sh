# updater-pusher-metrics: updater_pusher_refusals_total from the pusher's
# refusals.json ({repository: {task: count}}), run with full privileges
# after each pusher instance and when the socket starts. Every configured
# repository and task has a series from the start, and so does "" for
# requests naming no configured task or coming from no repository's user;
# names from anywhere else are never labels. TASKS is {repository: [task]}.
counts=$(cat "$STATE/refusals.json" 2>/dev/null || echo '{}')
jq -r --argjson counts "$counts" '
  def count($r; $t): ($counts[$r][$t] | numbers) // 0;
  "# HELP updater_pusher_refusals_total Push requests the pusher refused under its rules, by the repository and task they came from; not one that lost a race to a ref that moved.",
  "# TYPE updater_pusher_refusals_total counter",
  (to_entries[] | .key as $r | (.value + [""])[] as $t
    | "updater_pusher_refusals_total{repository=\"\($r)\",task=\"\($t)\"} \(count($r; $t))"),
  "updater_pusher_refusals_total{repository=\"\",task=\"\"} \(count(""; ""))"
' "$TASKS" | write_metrics updater-pusher
