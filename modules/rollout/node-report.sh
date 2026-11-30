# nixhost-node-report: this host's NixOS state as annotations on its own
# Node, written as the kubelet (KUBECONFIG_FILE, NODE). See node-report.nix.
PREFIX=nixos.ethpandaops.io/
LAST=/run/nixhost/node-report.last
CHECKS_STATUS=/run/nixhost/checks/status.json
BOOT_STATUS=/run/nixhost/boot/status.json
REBOOT=/run/nixhost/reboot/required.json
BREAKER=/var/lib/nixhost-deploy/breaker.json

if [ ! -r "$KUBECONFIG_FILE" ]; then
  echo "no kubeconfig at $KUBECONFIG_FILE yet"
  exit 0
fi

# revision <system>: its configuration revision, or unknown.
revision() {
  "$1/sw/bin/nixos-version" --configuration-revision 2>/dev/null || echo unknown
}

# field <file> <jq filter> <default>: from a JSON file, or the default if it
# can't be read.
field() {
  jq -r "$2" "$1" 2>/dev/null || echo "$3"
}

# metric <name> <textfile>: a metric's value, or 0.
metric() {
  local value
  value=$(awk -v m="$1" '$1 == m { print $2; exit }' "$METRICS_DIR/$2.prom" 2>/dev/null || true)
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    echo "$value"
  else
    echo 0
  fi
}

# Alarms (node-report.nix): what this host finds wrong with itself. WINDOW is
# how long a past event (an unknown login or BPF loader, lost audit records)
# stays an alarm.
WINDOW=1800
AUDIT_LOST=/run/nixhost/node-report.audit-lost
MDSTAT=/proc/mdstat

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

# alarms <now>: the alarms, one per line, each name[:detail].
alarms() {
  local now=$1 src file max_age bare_metal mtime check v at lost uptime
  local bare=true
  ! systemd-detect-virt --quiet || bare=false

  # A source on whose file is missing or stale counts, so nothing passes
  # silently because a check stopped writing.
  while IFS=$'\t' read -r src file max_age bare_metal; do
    [ "$bare_metal" = false ] || [ "$bare" = true ] || continue
    mtime=$(stat -c %Y "$METRICS_DIR/$file.prom" 2>/dev/null || echo 0)
    [ $((now - mtime)) -le "$max_age" ] || echo "stale:$src"
  done < <(jq -r '.sources | to_entries[] | [.key, .value.file, (.value.maxAge | tostring), ((.value.bareMetal // false) | tostring)] | @tsv' "$ALARMS")

  if source_on drift; then
    for check in unexpected_users uid0_users unexpected_group_members etc_modified_files \
      etc_unmanaged_files home_authorized_keys unexpected_listeners firewall_rules; do
      ! positive "$(prom nixhost_drift "nixhost_drift_$check")" || echo "drift:$check"
    done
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

    # Lost audit records: the counter rose in the last WINDOW, once the
    # host has been up that long (a boot loses some before auditd starts).
    lost=$(prom nixhost_kernel nixhost_audit_lost)
    if [[ "$lost" =~ ^[0-9]+$ ]]; then
      local seen_boot="" seen_lost=0 since=0
      [ ! -r "$AUDIT_LOST" ] || read -r seen_boot seen_lost since <"$AUDIT_LOST" || true
      if [ "$seen_boot" != "$boot_id" ]; then
        since=0
      elif [ "$lost" -gt "${seen_lost:-0}" ]; then
        since=$now
      fi
      mkdir -p "${AUDIT_LOST%/*}"
      printf '%s %s %s\n' "$boot_id" "$lost" "$since" >"$AUDIT_LOST"
      uptime=$(cut -d. -f1 /proc/uptime)
      [ "$since" = 0 ] || [ "$uptime" -le "$WINDOW" ] || ! recent "$since" "$now" || echo "audit-lost"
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

  awk '/^md[^ ]* :/ { md = $1 }
    match($0, /\[[U_]+\]/) { if (index(substr($0, RSTART, RLENGTH), "_")) print "raid-degraded:" md }' "$MDSTAT" 2>/dev/null || true

  timeout 10 df -P -l -x tmpfs -x devtmpfs -x overlay -x squashfs -x ramfs -x efivarfs 2>/dev/null |
    awk 'NR > 1 { use = $5; sub(/%/, "", use); if (use + 0 >= 97) print "disk-full:" $6 }' || true

  systemctl list-units --state=failed --plain --no-legend --no-pager 2>/dev/null |
    awk 'NF { print "failed-unit:" $1 }' || true

  if source_on logs && [ "$(prom nixhost_logs nixhost_logs_up)" != 1 ]; then
    echo "logs-not-shipping"
  fi
  if source_on banlist && [ "$(prom nixhost_banlist nixhost_banlist_ready)" != 1 ]; then
    echo "banlist-not-ready"
  fi
}

boot_id=$(</proc/sys/kernel/random/boot_id)
now=$(date +%s)
# comin switches with its own profile, so the bootloader's default entry is
# what boots, not /nix/var/nix/profiles/system.
boot=$(boot_default 2>/dev/null || true)
trial=none
check=none
if [ "$(field "$BOOT_STATUS" .bootId "")" = "$boot_id" ]; then
  trial=$(field "$BOOT_STATUS" '.trial // "none"' none)
  check=$(field "$BOOT_STATUS" '.check // "none"' none)
fi

annotations=(
  "${PREFIX}revision=$(revision /run/current-system)"
  "${PREFIX}boot-revision=$(revision "${boot:-/run/current-system}")"
  "${PREFIX}reboot-required=$(field "$REBOOT" 'if .required == true then "true" else "false" end' false)"
  "${PREFIX}reboot-held=$(field "$REBOOT" '.held // ""' "")"
  "${PREFIX}health=$(field "$CHECKS_STATUS" '.health // "unknown"' unknown)"
  "${PREFIX}readiness=$(field "$CHECKS_STATUS" '.readiness // "unknown"' unknown)"
  "${PREFIX}readiness-failing=$(field "$CHECKS_STATUS" '[.checks // {} | to_entries[] | select(.value.kind == "readiness" and .value.ok != true) | .key] | join(",")' "")"
  "${PREFIX}rollbacks=$(($(metric nixhost_healthcheck_rollbacks_total nixhost_healthcheck) + $(metric nixhost_boot_reverts_total nixhost_boot)))"
  "${PREFIX}rollback-breaker=$(field "$BREAKER" 'if .open == true then "open" else "closed" end' closed)"
  "${PREFIX}boot-id=$boot_id"
  "${PREFIX}kernel=$(uname -r)"
  "${PREFIX}trial=$trial"
  "${PREFIX}boot-check=$check"
  # Commas separate alarms, so none may carry one.
  "${PREFIX}alarms=$(alarms "$now" | tr ',' '_' | sort -u | paste -sd, -)"
)

# Write when something changed, and every 10 minutes so reported-at shows
# the host is alive.
values=$(printf '%s\n' "${annotations[@]}")
if [ -r "$LAST" ] && [ "$(tail -n +2 "$LAST")" = "$values" ] &&
  [ $((now - $(head -n1 "$LAST"))) -lt 600 ]; then
  exit 0
fi

kubectl --kubeconfig "$KUBECONFIG_FILE" --request-timeout=10s --cache-dir=/run/nixhost/kubectl-cache \
  annotate node "$NODE" --overwrite "${annotations[@]}" \
  "${PREFIX}reported-at=$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
mkdir -p "${LAST%/*}"
printf '%s\n%s\n' "$now" "$values" >"$LAST"
echo "reported: ${annotations[*]#"$PREFIX"}"
