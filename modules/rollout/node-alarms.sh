# The Node reporter's alarms (node-report.nix): what this host finds wrong
# with itself, from its own textfile metrics ($METRICS_DIR) and state, with
# the sources $ALARMS turns on. alarms needs boot_id set to this boot's ID.
# The paths it reads can be pointed elsewhere, as the node-alarms check does.
: "${MDSTAT:=/proc/mdstat}"
: "${PROC_UPTIME:=/proc/uptime}"
: "${PROC_STAT:=/proc/stat}"
: "${AUDIT_LOST:=/run/nixhost/node-report.audit-lost}"

# How long a past event (an unknown login or BPF loader, lost audit records)
# stays an alarm, and how long after boot lost audit records don't count.
WINDOW=1800

# prom <source file> <metric>: an unlabelled metric's value, or nothing.
prom() {
  awk -v m="$2" '$1 == m { print $2; exit }' "$METRICS_DIR/$1.prom" 2>/dev/null || true
}

# prom_series <source file> <metric> <label>: "<label value>\t<value>" for
# each series of a labelled metric.
prom_series() {
  awk -v m="$2" -v l="$3" 'index($0, m "{") == 1 {
      v = ""
      if (match($0, "[{,]" l "=\"[^\"]*\"")) v = substr($0, RSTART + length(l) + 3, RLENGTH - length(l) - 4)
      print v "\t" $NF
    }' "$METRICS_DIR/$1.prom" 2>/dev/null || true
}

positive() { [[ "${1:-}" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]; }
recent() { [[ "${1:-}" =~ ^[0-9]+$ ]] && [ $(($2 - $1)) -lt "$WINDOW" ]; }
source_on() { jq -e --arg s "$1" '.sources | has($s)' "$ALARMS" >/dev/null 2>&1; }

# not_shipping <source> <file> <metric> <kind>: <kind>:<target> for each
# target whose agent doesn't answer (<metric>{target=...} isn't 1). A file
# without target labels, as logs wrote before targets (until its timer runs
# after a switch), holds one series for the lot: <kind> unless it's 1.
not_shipping() {
  local out
  source_on "$1" || return 0
  out=$(prom_series "$2" "$3" target)
  if [ -n "$out" ]; then
    awk -F'\t' -v kind="$4" '$2 != 1 { print kind ":" $1 }' <<<"$out"
  elif [ "$(prom "$2" "$3")" != 1 ]; then
    echo "$4"
  fi
}

# alarms <now>: the alarms, one per line, each kind[:detail].
alarms() {
  local now=$1 file max_age bare_metal kinds kind mtime check v at lost uptime out
  local bare=true boot_time
  ! systemd-detect-virt --quiet || bare=false
  boot_time=$(awk '$1 == "btime" { print $2 }' "$PROC_STAT" 2>/dev/null || true)
  uptime=$(cut -d. -f1 "$PROC_UPTIME" 2>/dev/null || echo 0)

  # A source on whose file is missing, stale or from before this boot is
  # an alarm of each kind it feeds, so nothing passes silently because a
  # check stopped writing.
  while IFS=$'\t' read -r file max_age bare_metal kinds; do
    [ "$bare_metal" = false ] || [ "$bare" = true ] || continue
    mtime=$(stat -c %Y "$METRICS_DIR/$file.prom" 2>/dev/null || echo 0)
    if [ $((now - mtime)) -gt "$max_age" ] || [ "$mtime" -lt "${boot_time:-0}" ]; then
      for kind in $kinds; do echo "$kind:stale"; done
    fi
  done < <(jq -r '.sources[] | [.file, (.maxAge | tostring), ((.bareMetal // false) | tostring), (.kinds | join(" "))] | @tsv' "$ALARMS")

  # Every unlabelled count drift writes is a check.
  if source_on drift; then
    awk '$1 ~ /^nixhost_drift_[a-z0-9_]+$/ && $2 ~ /^[0-9]+$/ && $2 > 0 {
        check = substr($1, 15)
        if (check != "last_run_timestamp_seconds" && check !~ /_info$/) print "drift:" check
      }' "$METRICS_DIR/nixhost_drift.prom" 2>/dev/null || true
  fi

  if source_on ssh; then
    at=$(prom_series nixhost_ssh nixhost_ssh_last_unknown_login_timestamp_seconds user | cut -f2 | sort -n | tail -n1)
    ! recent "$at" "$now" || echo "ssh-unknown-key"
  fi

  if source_on kernel; then
    local pending
    pending=$(prom_series nixhost_kernel nixhost_kernel_protection_pending check | awk -F'\t' '$2 == 1 { print $1 }')
    while IFS=$'\t' read -r check v; do
      [ -n "$check" ] && [ "$v" = 0 ] || continue
      grep -qxF -- "$check" <<<"$pending" || echo "kernel:$check"
    done < <(prom_series nixhost_kernel nixhost_kernel_protection check)
    ! positive "$(prom nixhost_kernel nixhost_audit_rules_changed)" || echo "kernel:audit_rules"
    at=$(prom_series nixhost_kernel nixhost_bpf_last_unknown_load_timestamp_seconds exe | cut -f2 | sort -n | tail -n1)
    ! recent "$at" "$now" || echo "bpf-unknown-loader"

    # Lost audit records: the counter rose in the last WINDOW. A rise in the
    # first WINDOW after boot is taken as the new baseline, not an alarm: a
    # boot loses some before auditd starts, and the first read may still be
    # the previous boot's file.
    lost=$(prom nixhost_kernel nixhost_audit_lost)
    if [[ "$lost" =~ ^[0-9]+$ ]]; then
      local seen_boot="" seen_lost=0 since=0
      [ ! -r "$AUDIT_LOST" ] || read -r seen_boot seen_lost since <"$AUDIT_LOST" || true
      if [ "$seen_boot" != "$boot_id" ]; then
        since=0
      elif [ "$lost" -gt "${seen_lost:-0}" ] && [ "$uptime" -gt "$WINDOW" ]; then
        since=$now
      fi
      mkdir -p "${AUDIT_LOST%/*}"
      printf '%s %s %s\n' "$boot_id" "$lost" "$since" >"$AUDIT_LOST"
      [ "$since" = 0 ] || ! recent "$since" "$now" || echo "audit-lost"
    fi
  fi
  if [ "$(jq -r '.auditd' "$ALARMS")" = true ] && ! systemctl is-active --quiet auditd.service; then
    echo "kernel:auditd"
  fi

  # Drives failing or unreadable, unless kept on purpose (smart.acceptedSerials).
  if source_on smart && [ "$bare" = true ]; then
    awk 'match($0, /^nixhost_smart_(healthy|read_ok|accepted)\{/) {
        name = substr($0, 15, RLENGTH - 15)
        key = $0; sub(/\}[^}]*$/, "", key); sub(/^[^{]*\{/, "", key)
        dev = ""
        if (match($0, /[{,]device="[^"]*"/)) dev = substr($0, RSTART + 9, RLENGTH - 10)
        devs[key] = dev; vals[key, name] = $NF
      }
      END {
        for (k in devs)
          if (vals[k, "accepted"] != "1" && (vals[k, "healthy"] == "0" || vals[k, "read_ok"] == "0"))
            print "smart:" devs[k]
      }' "$METRICS_DIR/smart.prom" 2>/dev/null || true
  fi

  # No /proc/mdstat means no md arrays.
  awk '/^md[^ ]* :/ { md = $1 }
    match($0, /\[[U_]+\]/) { if (index(substr($0, RSTART, RLENGTH), "_")) print "raid-degraded:" md }' "$MDSTAT" 2>/dev/null || true

  # The filesystems a NixOS switch or boot writes to: a data disk that's
  # full isn't a reason to hold the host.
  local paths=() p
  for p in / /nix /boot /var; do [ ! -e "$p" ] || paths+=("$p"); done
  if out=$(timeout 10 df --output=pcent,target "${paths[@]}" 2>/dev/null); then
    awk 'NR > 1 {
        use = $1; sub(/%/, "", use)
        target = $0; sub(/^ *[^ ]+ +/, "", target)
        if (use ~ /^[0-9]+$/ && use + 0 >= 97 && !seen[target]++) print "disk-full:" target
      }' <<<"$out"
  else
    echo "disk-full:check-failed"
  fi

  if out=$(systemctl list-units --state=failed --plain --no-legend --no-pager 2>/dev/null); then
    awk 'NF { print "failed-unit:" $1 }' <<<"$out"
  else
    echo "failed-unit:check-failed"
  fi

  not_shipping logs nixhost_logs nixhost_logs_up logs-not-shipping
  not_shipping remoteWrite nixhost_remote_write nixhost_remote_write_up remote-write-not-shipping
  if source_on banlist && [ "$(prom nixhost_banlist nixhost_banlist_ready)" != 1 ]; then
    echo "banlist-not-ready"
  fi
}
