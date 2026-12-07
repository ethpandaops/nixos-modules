# nixhost-mdadm-scrub run|status (mdadm-scrub.nix). run checks the md arrays
# with redundancy that are due, for one window: SETTINGS has the interval
# and the window's length in seconds, and minSpeed and maxSpeed. Each
# array's round is a file in STATE named by its UUID:
#   position     where the open round's next check starts (sectors), or null
#   size         the sectors md checks, as the check reports them
#   found        sectors whose copies differ, found so far in the open round
#   completedAt  when its last complete check finished (epoch seconds)
#   mismatches   what that check found
# shellcheck shell=bash

STATE=/var/lib/nixhost-mdadm-scrub
POLL=30

interval=$(jq -er .interval "$SETTINGS")
window=$(jq -er .window "$SETTINGS")
min_speed=$(jq -er .minSpeed "$SETTINGS")
max_speed=$(jq -er '.maxSpeed // "system"' "$SETTINGS")

declare -A files=() skipped=() running=() started=() at=() limits=()

# arrays: the sysfs directory of each md array with redundancy. The kernel
# gives sync_action only to levels that have it (not RAID0 or linear).
arrays() {
  local f
  for f in /sys/block/md*/md/sync_action; do
    [ ! -e "$f" ] || echo "${f%/md/sync_action}"
  done
}

# file <sys>: the array's state file, by its UUID, remembered in case the
# array goes away.
file() {
  [ -n "${files[$1]:-}" ] || files[$1]=$STATE/$(cat "$1/md/uuid").json
  echo "${files[$1]}"
}
state_of() { jq -c . "$(file "$1")" 2>/dev/null || echo '{}'; }

# set_state <sys> <jq filter> [jq args...]: change an array's state.
set_state() {
  local tmp
  tmp=$(mktemp "$STATE/.state.XXXXXX")
  state_of "$1" | jq -c "${@:3}" "$2" >"$tmp"
  mv -f "$tmp" "$(file "$1")"
}

# put <sys> <attribute> <value>: write an md attribute, saying why it failed.
put() {
  local error
  if ! error=$({ echo "$3" >"$1/md/$2"; } 2>&1); then
    echo "${1##*/}: can't write $3 to md/$2: ${error##*: }"
    return 1
  fi
}

# limit <sys> sync_speed_min|sync_speed_max: what to put back after the
# check: the array's own limit, which md shows as "<KiB/s> (local)" (such as
# one an mdadm.conf SYSFS line sets at assembly), or "system" for the
# kernel's dev.raid limit.
limit() {
  local value scope
  read -r value scope <"$1/md/$2"
  if [ "$scope" = "(local)" ]; then echo "$value"; else echo system; fi
}

# restore_limits <sys>: the limits the array had before run set its own.
restore_limits() {
  local min max
  read -r min max <<<"${limits[$1]}"
  put "$1" sync_speed_min "$min" || true
  put "$1" sync_speed_max "$max" || true
}

# skip_reason <sys>: why run leaves the array alone, or nothing.
skip_reason() {
  if [ "$(cat "$1/md/degraded")" != 0 ]; then
    echo degraded
  elif [ "$(cat "$1/md/sync_action")" != idle ]; then
    echo busy
  else
    case "$(cat "$1/md/array_state")" in
    clean | active | active-idle | write-pending) ;;
    readonly | read-auto) echo read-only ;;
    *) echo busy ;;
    esac
  fi
}

metrics() {
  local sys labels st v
  {
    echo "# HELP nixhost_md_scrub_last_run_timestamp_seconds When the scrub last looked at the arrays."
    echo "# TYPE nixhost_md_scrub_last_run_timestamp_seconds gauge"
    echo "nixhost_md_scrub_last_run_timestamp_seconds $(date +%s)"
    echo "# HELP nixhost_md_scrub_last_complete_timestamp_seconds When the array's last complete check finished, 0 if it has none."
    echo "# TYPE nixhost_md_scrub_last_complete_timestamp_seconds gauge"
    echo "# HELP nixhost_md_scrub_mismatch_sectors Sectors whose copies differed in the array's last complete check."
    echo "# TYPE nixhost_md_scrub_mismatch_sectors gauge"
    echo "# HELP nixhost_md_scrub_progress_ratio How far the array's unfinished round has got."
    echo "# TYPE nixhost_md_scrub_progress_ratio gauge"
    echo "# HELP nixhost_md_scrub_skipped 1 for an array the last run left alone, with why."
    echo "# TYPE nixhost_md_scrub_skipped gauge"
    for sys in $(arrays); do
      labels="device=\"${sys##*/}\",level=\"$(cat "$sys/md/level")\""
      st=$(state_of "$sys")
      echo "nixhost_md_scrub_last_complete_timestamp_seconds{$labels} $(jq -r '.completedAt // 0' <<<"$st")"
      v=$(jq -r '.mismatches // empty' <<<"$st")
      [ -z "$v" ] || echo "nixhost_md_scrub_mismatch_sectors{$labels} $v"
      v=$(jq -r 'if .position == null then empty elif (.size // 0) > 0 then .position / .size else 0 end' <<<"$st")
      [ -z "$v" ] || echo "nixhost_md_scrub_progress_ratio{$labels} $v"
      [ -z "${skipped[$sys]:-}" ] || echo "nixhost_md_scrub_skipped{$labels,reason=\"${skipped[$sys]}\"} 1"
    done
  } | write_metrics nixhost_md_scrub
}

# progress <sys>: note where a running check has got. sync_completed reads
# "<done> / <size>" while it runs and "delayed" while it waits its turn
# behind another array on the same disks. Its numbers are stale while md's
# thread starts and stops, when sync_speed reads "none", so it's read last.
progress() {
  local sector size speed
  read -r sector _ size <"$1/md/sync_completed" || return 0
  read -r speed <"$1/md/sync_speed" || return 0
  [[ $sector =~ ^[0-9]+$ && $size =~ ^[0-9]+$ && $speed != none ]] || return 0
  started[$1]=1
  at[$1]=$sector
  # shellcheck disable=SC2016 # jq's variables
  set_state "$1" '.position = $p | .size = $s' --argjson p "$sector" --argjson s "$size"
}

# finish <sys> complete|paused|stopped: the end of tonight's check of it.
finish() {
  local sys=$1 found=0
  # md zeroes mismatch_cnt when a check gets its turn, not while it waits:
  # one that never ran still shows the last check's count. One that ran
  # counts no further than the position kept, give or take md's last
  # few seconds.
  if [ "$2" = complete ] || [ -n "${started[$sys]:-}" ]; then
    found=$(cat "$sys/md/mismatch_cnt" 2>/dev/null || echo 0)
  fi
  # shellcheck disable=SC2016 # jq's variables
  if [ "$2" = complete ]; then
    set_state "$sys" '.mismatches = (.found // 0) + $f | .completedAt = $now | .position = null | .found = 0' \
      --argjson f "$found" --argjson now "$(date +%s)"
    echo "${sys##*/}: check complete, $(jq -r .mismatches <<<"$(state_of "$sys")") sectors differed between copies"
  else
    set_state "$sys" '.position = $p | .found = (.found // 0) + $f' --argjson p "${at[$sys]}" --argjson f "$found"
    echo "${sys##*/}: check $2 at sector ${at[$sys]}; the next window resumes it"
  fi
  unset "running[$sys]"
  # Back to the limits it had, and the start where a check by hand would
  # expect it (md resets that itself only when a check completes).
  if [ -e "$sys/md/sync_action" ]; then
    restore_limits "$sys"
    [ "$(cat "$sys/md/sync_action")" != idle ] || put "$sys" sync_min 0 || true
  fi
}

# check_on <sys>: has a check run started ended, and how?
check_on() {
  local sys=$1 action
  action=$(cat "$sys/md/sync_action" 2>/dev/null || echo gone)
  if [ "$action" = check ]; then
    progress "$sys"
  # md sets sync_min back to 0 when a check completes, and to where it had
  # got when something stops it, such as a member failing. (One stopped by
  # hand while still waiting its turn, on an array with no sync since boot,
  # also reads 0.)
  elif [ "$action" = idle ] && [ "$(cat "$sys/md/sync_min")" = 0 ] && [ "$(cat "$sys/md/degraded")" = 0 ]; then
    finish "$sys" complete
  else
    finish "$sys" stopped
  fi
}

# pause: stop every check still running, keeping its place.
pause() {
  local sys
  for sys in "${!running[@]}"; do
    if [ "$(cat "$sys/md/sync_action" 2>/dev/null)" != check ]; then
      check_on "$sys"
      continue
    fi
    # Not before a poll has seen it run: just after it starts, md's numbers
    # are the last sync's.
    [ -z "${started[$sys]:-}" ] || progress "$sys"
    put "$sys" sync_action idle || true
    for _ in $(seq 150); do
      [ "$(cat "$sys/md/sync_action" 2>/dev/null)" = check ] || break
      sleep 0.2
    done
    finish "$sys" paused
  done
}

run() {
  local sys dev st pos done_at now sleeper="" stop=""
  trap 'stop=1' TERM INT
  now=$(date +%s)
  local deadline=$((now + window))
  mkdir -p "$STATE"
  [ -n "$(arrays)" ] || echo "no md arrays with redundancy (RAID1, 4, 5, 6 or 10), so nothing to check"
  for sys in $(arrays); do
    dev=${sys##*/}
    skipped[$sys]=$(skip_reason "$sys")
    if [ -n "${skipped[$sys]}" ]; then
      echo "$dev: ${skipped[$sys]}, not checked"
      continue
    fi
    st=$(state_of "$sys")
    pos=$(jq -r '.position // empty' <<<"$st")
    if [ -z "$pos" ]; then
      done_at=$(jq -r '.completedAt // 0' <<<"$st")
      if [ $((now - done_at)) -lt "$interval" ]; then
        echo "$dev: checked $(date -u -d "@$done_at" '+%F %H:%M UTC'), not due"
        continue
      fi
      pos=0
      set_state "$sys" '.position = 0 | .found = 0'
    fi
    limits[$sys]="$(limit "$sys" sync_speed_min) $(limit "$sys" sync_speed_max)"
    if put "$sys" sync_speed_min "$min_speed" && put "$sys" sync_speed_max "$max_speed" &&
      put "$sys" sync_max max && put "$sys" sync_min "$pos" && put "$sys" sync_action check; then
      running[$sys]=1
      at[$sys]=$pos
      echo "$dev: checking from sector $pos"
    else
      # Most likely a resync that started since skip_reason looked.
      skipped[$sys]=busy
      restore_limits "$sys"
    fi
  done
  metrics

  while [ "${#running[@]}" -gt 0 ]; do
    if [ -n "$stop" ] || [ "$(date +%s)" -ge "$deadline" ]; then
      pause
      break
    fi
    sleep "$POLL" &
    sleeper=$!
    wait "$sleeper" || true
    for sys in "${!running[@]}"; do check_on "$sys"; done
    metrics
  done
  [ -z "$sleeper" ] || kill "$sleeper" 2>/dev/null || true
  metrics
}

status() {
  local sys st pos done_at reason link name
  for sys in $(arrays); do
    name=/dev/${sys##*/}
    for link in /dev/md/*; do
      [ "$(readlink -f "$link")" != "$name" ] || name="$link (${sys##*/})"
    done
    st=$(state_of "$sys")
    pos=$(jq -r '.position // empty' <<<"$st")
    done_at=$(jq -r '.completedAt // 0' <<<"$st")
    reason=$(skip_reason "$sys")
    printf '%s, %s: ' "$name" "$(cat "$sys/md/level")"
    if [ "$done_at" = 0 ]; then
      printf 'never checked to the end'
    else
      printf 'checked %s, %s sectors differed' "$(date -u -d "@$done_at" '+%F %H:%M UTC')" "$(jq -r .mismatches <<<"$st")"
    fi
    if [ "$(cat "$sys/md/sync_action")" = check ]; then
      printf '; a check is running, at %s' "$(cat "$sys/md/sync_completed")"
    else
      if [ -n "$pos" ]; then
        printf '; a round is open, %s' "$(jq -r 'if (.size // 0) > 0 then "\(.position * 100 / .size | floor)% done" else "at sector \(.position)" end' <<<"$st")"
      elif [ "$done_at" != 0 ]; then
        printf '; next due %s' "$(date -u -d "@$((done_at + interval))" '+%F')"
      fi
      [ -z "$reason" ] || printf '; left alone while %s' "$reason"
    fi
    echo
  done
}

case "${1:-}" in
run) run ;;
status) status ;;
*)
  echo "usage: nixhost-mdadm-scrub run|status" >&2
  exit 2
  ;;
esac
