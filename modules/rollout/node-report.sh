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

# Read one snapshot. A switch can finish before its checks do, and a
# stopped timer must not keep a previous success alive. Allow five periods.
system=$(readlink -f /run/current-system)
rev=$(revision "$system")
verdict=$(jq -er --arg system "$system" --arg rev "$rev" --argjson now "$now" '
  select(.system == $system and .revision == $rev and
    (.updatedAt | type == "number") and .updatedAt <= $now and .updatedAt >= $now - 300)
  | [.health // "unknown", .readiness // "unknown",
     ([.checks // {} | to_entries[] | select(.value.kind == "readiness" and .value.ok != true) | .key] | join(","))]
  | @tsv
' "$CHECKS_STATUS" 2>/dev/null) || verdict=$'unknown\tunknown'
IFS=$'\t' read -r health readiness failing <<<"$verdict"

annotations=(
  "${PREFIX}revision=$rev"
  "${PREFIX}boot-revision=$(revision "${boot:-/run/current-system}")"
  "${PREFIX}reboot-required=$(field "$REBOOT" 'if .required == true then "true" else "false" end' false)"
  "${PREFIX}reboot-held=$(field "$REBOOT" '.held // ""' "")"
  "${PREFIX}health=$health"
  "${PREFIX}readiness=$readiness"
  "${PREFIX}readiness-failing=$failing"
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
# A clock that stepped back since the last write writes now too.
last=$(head -n1 "$LAST" 2>/dev/null || echo 0)
if [ "$(tail -n +2 "$LAST" 2>/dev/null)" = "$values" ] &&
  [ "$now" -ge "$last" ] && [ $((now - last)) -lt 600 ]; then
  exit 0
fi

# The API is away for a while when the kubelet's unit restarts under a live
# switch, which restarts this timer with it, and when an API server restarts.
# So a write that fails is retried for 3 minutes, and only an API that stays
# away fails the unit.
give_up=$(($(cut -d. -f1 /proc/uptime) + 180))
until err=$(kubectl --kubeconfig "$KUBECONFIG_FILE" --request-timeout=10s --cache-dir=/run/nixhost/kubectl-cache \
  annotate node "$NODE" --overwrite "${annotations[@]}" \
  "${PREFIX}reported-at=$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ)" 2>&1 >/dev/null); do
  if [ "$(cut -d. -f1 /proc/uptime)" -ge "$give_up" ]; then
    echo "$err" >&2
    exit 1
  fi
  echo "the API didn't take the report, retrying in 10 s: ${err##*$'\n'}"
  sleep 10
done
mkdir -p "${LAST%/*}"
printf '%s\n%s\n' "$now" "$values" >"$LAST"
echo "reported: ${annotations[*]#"$PREFIX"}"
