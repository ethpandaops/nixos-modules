# host-check --hosts "<host...>": what a host repo's check workflow runs on
# every push and pull request. The repo must configure exactly these hosts
# (everything in it is readable from each box, so it must never hold another
# server's configuration); REPLACE markers are a warning; then nix flake
# check builds every check, and in a fleet repository each installed host's
# system is built.
#
# The systems aren't flake checks: in the one evaluator `nix flake check`
# runs, every host's evaluated system stays in memory until the end, so its
# memory grows with the fleet until the runner runs out. Each is evaluated
# in a process of its own instead, as many at once as the runner has CPUs
# and memory for, and then all are built together from their derivations,
# with no evaluator holding them.
hosts=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --hosts)
    hosts=$2
    shift 2
    ;;
  *)
    echo "usage: host-check --hosts \"<host...>\"" >&2
    exit 2
    ;;
  esac
done

if [ -n "$hosts" ]; then
  want=$(printf '%s\n' "$hosts" | tr ' ' '\n' | awk NF | sort | jq -Rnc '[inputs]')
  have=$(nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -c 'sort')
  if [ "$have" != "$want" ]; then
    echo "::error::nixosConfigurations must hold only $want, found $have"
    exit 1
  fi
fi
placeholders warn
nix flake check -L

# Each installed host's whole system, as comin builds it, which includes
# sops-nix's check that every secret it declares is in its file: in a fleet
# repository (lib.mkFleet's, with fleet.nix at its root), the hosts its ci
# view lists. Another host repo's checks are its own.
[ -e fleet.nix ] || exit 0
# Not in the here-string: its failure wouldn't stop the script there, and
# hosts that can't be listed would read as none installed.
build=$(nix eval --raw .#ci.build)
read -r -a installed <<<"$build"
if [ "${#installed[@]}" = 0 ]; then
  echo "no host is installed yet: no system to build"
  exit 0
fi

# One evaluation holds a single host's system, under 1.5 GiB. A runner in a
# container has less than its machine shows: the memory limits and CPU
# quotas of its cgroup and those above it (cgroup v2) bound it too.
# HOST_CHECK_ROOT is where /proc and /sys are, for tests.
root=${HOST_CHECK_ROOT:-}
jobs=$(nproc)
free=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "$root/proc/meminfo")
free=${free:-0}
cg=$(sed -n 's/^0:://p' "$root/proc/self/cgroup" 2>/dev/null || true)
while [ -n "$cg" ]; do
  d=$root/sys/fs/cgroup${cg%/}
  if [ -r "$d/memory.max" ] && [ -r "$d/memory.current" ] && [ "$(<"$d/memory.max")" != max ]; then
    left=$((($(<"$d/memory.max") - $(<"$d/memory.current")) / 1048576))
    [ "$left" -ge "$free" ] || free=$left
  fi
  if [ -r "$d/cpu.max" ]; then
    read -r quota period <"$d/cpu.max"
    if [ "$quota" != max ]; then
      cpus=$(((quota + period - 1) / period))
      [ "$jobs" -le "$cpus" ] || jobs=$cpus
    fi
  fi
  [ "$cg" != / ] || break
  cg=$(dirname "$cg")
done
fit=$((free / 1536))
[ "$fit" -ge 1 ] || fit=1
[ "$jobs" -le "$fit" ] || jobs=$fit

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
evaluate() { # <host>: its system's derivation in $out/<host>, or why not in $out/<host>.err
  local status=0
  nix eval --raw ".#nixosConfigurations.$1.config.system.build.toplevel.drvPath" \
    >"$out/$1" 2>"$out/$1.err" </dev/null || status=$?
  [ "$status" = 0 ] && return
  rm -f "$out/$1"
  # A killed evaluation, such as one out of memory, prints no error itself.
  if [ "$status" -gt 128 ]; then
    echo "nix eval was killed by signal $((status - 128)) (exit status $status)" >>"$out/$1.err"
  else
    echo "nix eval exited with status $status" >>"$out/$1.err"
  fi
}
running=0
for h in "${installed[@]}"; do
  if [ "$running" -ge "$jobs" ]; then
    # An evaluation killed outright is reported below, as one with no result.
    wait -n || true
    running=$((running - 1))
  fi
  evaluate "$h" &
  running=$((running + 1))
done
wait

drvs=()
failed=0
for h in "${installed[@]}"; do
  if [ -s "$out/$h" ]; then
    drvs+=("$(<"$out/$h")^*")
  else
    echo "FAILED  $h"
    if [ -s "$out/$h.err" ]; then
      sed 's/^/  /' "$out/$h.err"
    else
      echo "  its evaluation stopped with neither a result nor an error: it was killed"
    fi
    failed=1
  fi
done
if [ "$failed" != 0 ]; then
  echo "::error::$((${#installed[@]} - ${#drvs[@]})) of ${#installed[@]} installed hosts' systems don't evaluate (above)"
  exit 1
fi
echo "${#drvs[@]} installed hosts' systems evaluate, $jobs at a time; building them"
nix build -L --no-link "${drvs[@]}"
echo "built the systems of ${#drvs[@]} installed hosts"
