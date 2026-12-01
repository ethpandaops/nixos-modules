# fleet record: what was done to the fleet's hosts, one directory per host
# per attempt (an install, a reinstall, a step of a fleet's own procedure),
# kept on the `records` branch, so what happened to a host is in the
# repository whether or not the attempt got anywhere. master never changes,
# so no record moves HEAD or deploys anything. Every file goes through
# lib.sh's redact first.
#
#   fleet record start <config> <kind> [args...]  a new attempt; prints its directory
#   fleet record save <dir> [<label>]             push <dir> (README.md rewritten first)
#   fleet record finish <dir> <status>            the outcome from the exit status,
#                                                 unless the run wrote its own; then save
#   fleet record show [<config>]                  the index, or a host's latest README
#
# Locally an attempt is logs/records/<env>/<node>/<attempt>/; on the branch,
# <env>/<node>/<attempt>/, with INDEX.md listing every attempt. A run under
# lib.sh's record_self writes into it as it goes (run.log, the gates'
# results), and finish pushes it however the run ended. A push that fails
# leaves the directory and says so: `save` pushes it later.
set -euo pipefail
fleet_root

branch=records
root=logs/records

meta() { sed -n "s/^$2=//p" "$1/meta" 2>/dev/null | head -n 1; }

start() {
  local cfg=$1 kind=$2 host base dir n=1
  shift 2
  fleet_load
  host=$(host_json "$cfg")
  base=$root/$(field "$host" .env)/$(field "$host" .name)/$(date -u +%Y%m%dT%H%M%SZ)-$kind
  mkdir -p "$(dirname "$base")"
  dir=$base
  until mkdir "$dir" 2>/dev/null; do
    n=$((n + 1))
    dir=$base-$n
  done
  {
    echo "config=$cfg"
    echo "kind=$kind"
    echo "started=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "operator=$(git config user.name || echo "$USER")"
    echo "rev=$(git rev-parse HEAD)"
    echo "args=$*"
    echo "host=$(hostname)"
  } >"$dir/meta"
  echo "in progress" >"$dir/outcome"
  echo "$dir"
}

readme() {
  local dir=$1 f b
  {
    echo "# $(meta "$dir" config): $(meta "$dir" kind), $(basename "$dir")"
    echo
    echo "**Outcome:** $(cat "$dir/outcome" 2>/dev/null || echo unknown)"
    echo
    echo "- started $(meta "$dir" started) by $(meta "$dir" operator), at commit $(meta "$dir" rev)"
    [ -z "$(meta "$dir" args)" ] || echo "- arguments: \`$(meta "$dir" args)\`"
    echo "- saved $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if ls "$dir"/*.jsonl >/dev/null 2>&1; then
      echo
      echo "## Gates"
      echo
      jq -r 'select(.summary == true) | "- \(.gate): **\(.status)**, \(.checks) checks"
        + (if .failed != [] then "; failed: \(.failed | join(", "))" else "" end)
        + (if .overridden != [] then "; OVERRIDDEN: \(.overridden | join(", "))" else "" end)' "$dir"/*.jsonl
      jq -r 'select(.summary != true and .status == "fail") | "  - `\(.check)` \(.detail | first // "")"' "$dir"/*.jsonl
    fi
    if [ -s "$dir/run.log" ]; then
      echo
      echo "## Steps (UTC)"
      echo
      grep -E '^[0-9:]+Z == ' "$dir/run.log" | sed -E 's/^([0-9:]+Z) == /- \1 /' || true
    fi
    echo
    echo "## Files"
    echo
    for f in "$dir"/*; do
      b=$(basename "$f")
      case "$b" in README.md | meta | outcome | *.tmp) continue ;; esac
      echo "- [$b]($b) ($((($(wc -c <"$f") + 1023) / 1024)) KiB)"
    done
  } >"$dir/README.md"
}

index() {
  echo "# Records"
  echo
  echo "One directory per host per attempt; its README.md says what happened. Newest first."
  echo
  echo "| attempt (UTC) | host | outcome |"
  echo "| --- | --- | --- |"
  git ls-files -s | awk '$4 ~ /\/outcome$/ { print $2, $4 }' | while read -r blob path; do
    path=${path%/outcome}
    printf '| [%s](%s/README.md) | %s | %s |\n' "${path##*/}" "$path" "${path%/*}" "$(git cat-file blob "$blob" | head -n 1 | tr '|' '/')"
  done | sort -r
}

save() {
  local dir=${1%/} label=${2:-saved} rel try tmp parent tree commit f blob parents
  [ -d "$dir" ] || die "no $dir"
  rel=${dir#"$root"/}
  readme "$dir"
  for try in 1 2 3; do
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || true
    parent=$(git rev-parse -q --verify "refs/remotes/origin/$branch^{commit}" || true)
    tmp=$(mktemp -u)
    if (
      export GIT_INDEX_FILE=$tmp
      if [ -n "$parent" ]; then git read-tree "$parent"; else git read-tree --empty; fi
      for f in "$dir"/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in *.tmp) continue ;; esac
        blob=$(redact <"$f" | git hash-object -w --stdin)
        git update-index --add --cacheinfo "100644,$blob,$rel/$(basename "$f")"
      done
      blob=$(index | git hash-object -w --stdin)
      git update-index --add --cacheinfo "100644,$blob,INDEX.md"
      tree=$(git write-tree)
      parents=()
      [ -z "$parent" ] || parents=(-p "$parent")
      # commit-tree ignores commit.gpgSign: sign as your commits are.
      if [ "$(git config --bool commit.gpgsign || true)" != true ] ||
        ! commit=$(git commit-tree -S "$tree" "${parents[@]}" -m "$rel: $label" 2>/dev/null); then
        commit=$(git commit-tree "$tree" "${parents[@]}" -m "$rel: $label")
      fi
      git push -q origin "$commit:refs/heads/$branch" 2>/dev/null
    ); then
      rm -f "$tmp"
      echo "  record ($label): $branch:$rel"
      return 0
    fi
    rm -f "$tmp"
    sleep "$try"
  done
  echo "WARNING: couldn't push the record; it stays in $dir. Push it later: fleet record save $dir" >&2
  return 1
}

finish() {
  local dir=$1 status=$2 last
  if [ "$(cat "$dir/outcome" 2>/dev/null)" = "in progress" ]; then
    if [ "$status" = 0 ]; then
      echo "finished" >"$dir/outcome"
    else
      last=$(grep -vE '^[0-9:]+Z *$' "$dir/run.log" 2>/dev/null | tail -n 1 | sed -E 's/^[0-9:]+Z //' || true)
      echo "stopped (exit $status): ${last:-no output}" | head -c 400 >"$dir/outcome"
      echo >>"$dir/outcome"
    fi
  fi
  save "$dir" "$(head -n 1 "$dir/outcome")"
}

show() {
  local host latest
  git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" || die "no $branch branch on origin yet"
  if [ -z "${1:-}" ]; then
    git show "origin/$branch:INDEX.md"
    return
  fi
  fleet_load
  host=$(host_json "$1")
  latest=$(git ls-tree --name-only "origin/$branch:$(field "$host" .env)/$(field "$host" .name)/" 2>/dev/null | sort | tail -n 1)
  [ -n "$latest" ] || die "no record for $1 yet"
  git show "origin/$branch:$(field "$host" .env)/$(field "$host" .name)/$latest/README.md"
}

cmd=${1:-}
shift || true
case "$cmd" in
start | save | finish | show) "$cmd" "$@" ;;
*)
  sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
  exit 2
  ;;
esac
