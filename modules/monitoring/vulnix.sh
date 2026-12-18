# Scan the running system's runtime closure with vulnix and export what it
# reports (CVEs whitelisted in the configuration aside) as nixhost_vulnix_*.
# The results stay until the next successful scan; nixhost_vulnix_last_run_ok
# says whether the latest one worked.
now=$(date +%s)
report=$(mktemp)
err=$(mktemp)
trap 'rm -f "$report" "$err"' EXIT

args=(--closure --json --cache-dir "$CACHE_DIRECTORY")
[ -z "$TRIAGE" ] || args+=(--whitelist "$TRIAGE")
[ -z "$WHITELIST" ] || args+=(--whitelist "$WHITELIST")
system=$(readlink -f /run/current-system)

# vulnix asks NVD for its feeds before it scans (unless it recorded an update
# in the last 2 hours), and fails on the first request NVD doesn't answer
# within 10 s or answers with an error. NVD's feed server does that now and
# then, so a run that fails that way is tried again, TRIES times in all,
# waiting RETRY_SECONDS and then twice as long each time. The retry covers
# the run that scans, not an update before it: vulnix records an update only
# when a feed has changed, so while NVD answers "not modified" every run asks
# again. A failed update leaves the cache as it was (vulnix commits one only
# once it has every feed). Any other failure, such as a closure vulnix can't
# read, isn't tried again.
for ((try = 1; ; try++)); do
  # 0: nothing found, 2: something found (or an error, which prints no JSON).
  vulnix "${args[@]}" "$system" >"$report" 2>"$err" || true
  cat "$err" >&2
  jq -e 'type == "array"' "$report" >/dev/null 2>&1 && break
  # vulnix doesn't catch requests' errors, so its traceback ends with one.
  last=$(tail -n 1 "$err")
  [[ $last == requests.exceptions.* ]] || break
  if [ "$try" -ge "$TRIES" ]; then
    echo "vulnix couldn't reach NVD in $TRIES tries, so nothing was scanned" >&2
    break
  fi
  delay=$((RETRY_SECONDS << (try - 1)))
  echo "try $try of $TRIES: vulnix couldn't reach NVD ($last); trying again in $delay s" >&2
  sleep "$delay"
done

ok=0
if jq -e 'type == "array"' "$report" >/dev/null 2>&1; then
  ok=1
  jq -r --argjson max "$MAX_SERIES" --argjson now "$now" '
    def severity: if . == null then "unknown" elif . >= 9 then "critical" elif . >= 7 then "high"
      elif . >= 4 then "medium" else "low" end;
    # One entry per package name and CVE, with its CVSS v3 score if NVD has one.
    [.[] | . as $p | .affected_by[] | {package: $p.name, cve: ., score: $p.cvssv3_basescore[.]}]
    | unique_by([.package, .cve]) as $hits
    | ($hits | group_by(.package) | map({package: .[0].package, cves: length, max: (map(.score // 0) | max)})
       | sort_by(-.max, -.cves, .package)) as $packages
    | "# HELP nixhost_vulnix_vulnerable_packages Packages in the running system with CVEs vulnix reports.",
      "# TYPE nixhost_vulnix_vulnerable_packages gauge",
      "nixhost_vulnix_vulnerable_packages \($packages | length)",
      "# HELP nixhost_vulnix_cves CVEs reported per package, by CVSS v3 severity (critical >= 9, high >= 7, medium >= 4).",
      "# TYPE nixhost_vulnix_cves gauge",
      (["critical", "high", "medium", "low", "unknown"][] as $s
        | "nixhost_vulnix_cves{severity=\"\($s)\"} \([$hits[] | select((.score | severity) == $s)] | length)"),
      "# HELP nixhost_vulnix_package_cves CVEs per package, the most severe packages first, at most \($max).",
      "# TYPE nixhost_vulnix_package_cves gauge",
      ($packages[:$max][] | "nixhost_vulnix_package_cves{package=\"\(.package)\",max_cvss=\"\(.max)\"} \(.cves)"),
      "# HELP nixhost_vulnix_cve_info Critical and high CVEs, the most severe first, at most \($max).",
      "# TYPE nixhost_vulnix_cve_info gauge",
      ([$hits[] | select(.score != null and .score >= 7)] | sort_by(-.score, .package, .cve)
        | .[:$max][] | "nixhost_vulnix_cve_info{package=\"\(.package)\",cve=\"\(.cve)\",cvss=\"\(.score)\",severity=\"\(.score | severity)\"} 1"),
      "# HELP nixhost_vulnix_last_success_timestamp_seconds When the last successful scan finished.",
      "# TYPE nixhost_vulnix_last_success_timestamp_seconds gauge",
      "nixhost_vulnix_last_success_timestamp_seconds \($now)"
  ' "$report" | write_metrics nixhost_vulnix
fi

{
  echo "# HELP nixhost_vulnix_last_run_ok Whether the latest vulnix scan produced a report."
  echo "# TYPE nixhost_vulnix_last_run_ok gauge"
  echo "nixhost_vulnix_last_run_ok $ok"
  echo "# HELP nixhost_vulnix_last_run_timestamp_seconds When vulnix last ran."
  echo "# TYPE nixhost_vulnix_last_run_timestamp_seconds gauge"
  echo "nixhost_vulnix_last_run_timestamp_seconds $now"
  echo "# HELP nixhost_vulnix_triage_until_timestamp_seconds When each triage entry expires, after which vulnix reports its CVEs again."
  echo "# TYPE nixhost_vulnix_triage_until_timestamp_seconds gauge"
  jq -r 'to_entries[] | "\(.key) \(.value)"' "$TRIAGE_UNTIL" | while read -r package until; do
    echo "nixhost_vulnix_triage_until_timestamp_seconds{package=\"$package\"} $(date -u -d "$until" +%s)"
  done
} | write_metrics nixhost_vulnix_run
# A scan without a report fails the unit, after the metrics say so and the
# last report's metrics stay: the next run retries.
if [ "$ok" != 1 ]; then
  echo "vulnix produced no report; see its output above" >&2
  exit 1
fi
