# fleet same-systems <base> [<commit>]: does a change alter any host's
# system? Evaluates each host's system derivation at two commits (<commit>
# defaults to the working tree), each from a plain copy of its tree, without
# git, so the revision stamped into a system is the same on both sides, and
# compares them. A refactor, a move between layouts or an upgrade of the
# generated files should leave every host the same: then nothing deploys,
# reboots or restarts.
#
# Exits 0 when every host of both sides is the same, 1 when one differs or
# is only on one side, 2 when either side doesn't evaluate. Hosts are
# matched by configuration name, so a rename shows a host as gone and
# added: that's a real change for comin.
set -uo pipefail
fleet_root

base=${1:?usage: fleet same-systems <base> [<commit>]}
head=${2:-}
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT

tree() { # <dir> <commit, or "" for the working tree>
  mkdir -p "$1"
  if [ -n "$2" ]; then
    git archive "$2" | tar -x -C "$1" || return 1
  else
    git ls-files -z --cached --others --exclude-standard | xargs -0 tar -c | tar -x -C "$1" || return 1
  fi
}
systems() { # <dir>: "<host> <drv>" per host
  local names h drv
  names=$(nix eval --json "path:$1#nixosConfigurations" --apply builtins.attrNames 2>/dev/null) || return 1
  for h in $(jq -r '.[]' <<<"$names"); do
    drv=$(nix eval --raw "path:$1#nixosConfigurations.$h.config.system.build.toplevel.drvPath" 2>/dev/null </dev/null) || return 1
    echo "$h $drv"
  done
}

tree "$work/a" "$base" || {
  echo "can't read $base" >&2
  exit 2
}
tree "$work/b" "$head" || {
  echo "can't read ${head:-the working tree}" >&2
  exit 2
}
a=$(systems "$work/a") || {
  echo "$base doesn't evaluate" >&2
  exit 2
}
b=$(systems "$work/b") || {
  echo "${head:-the working tree} doesn't evaluate" >&2
  exit 2
}
[ -n "$a$b" ] || {
  echo "no hosts on either side: nothing was compared" >&2
  exit 2
}

status=0
for h in $(printf '%s\n%s\n' "$a" "$b" | awk 'NF { print $1 }' | sort -u); do
  da=$(awk -v h="$h" '$1 == h { print $2 }' <<<"$a")
  db=$(awk -v h="$h" '$1 == h { print $2 }' <<<"$b")
  if [ -z "$da" ]; then
    echo "added    $h"
    status=1
  elif [ -z "$db" ]; then
    echo "gone     $h"
    status=1
  elif [ "$da" = "$db" ]; then
    echo "same     $h  ${db#/nix/store/}"
  else
    echo "differs  $h  ${da#/nix/store/} -> ${db#/nix/store/}"
    status=1
  fi
done
exit "$status"
