# The counters of the agents that ship to each target, as node-exporter
# textfile metrics in $FILE.prom. For each "<target> <address>" line of
# $TARGETS, where an address is host:port or unix:<socket>:
# $UP{target="<target>"}, 1 while the agent answers at $URL_PATH and 0 while
# it doesn't, and its series of the metric families in $FAMILIES, each with
# a target label.
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

{
  echo "# HELP $UP $UP_HELP"
  echo "# TYPE $UP gauge"
  while read -r target address; do
    [ -n "$target" ] || continue
    case $address in
    unix:*) at=(--unix-socket "${address#unix:}" "http://localhost$URL_PATH") ;;
    *) at=("http://$address$URL_PATH") ;;
    esac
    if curl -sf --max-time 10 -o "$dir/$target" "${at[@]}"; then
      echo "$UP{target=\"$target\"} 1"
    else
      rm -f "$dir/$target"
      echo "$UP{target=\"$target\"} 0"
    fi
  done <<<"$TARGETS"

  # Each family once, its HELP and TYPE from the first agent that has them,
  # then every agent's series.
  shopt -s nullglob
  answered=("$dir"/*)
  [ "${#answered[@]}" = 0 ] || awk -v families="$FAMILIES" '
    BEGIN { n = split(families, f, " "); for (i = 1; i <= n; i++) want[f[i]] = 1 }
    FNR == 1 { target = FILENAME; sub(/.*\//, "", target) }
    /^# (HELP|TYPE) / {
      if (($3 in want) && !(($3, $2) in head)) head[$3, $2] = $0
      next
    }
    {
      name = $1
      sub(/[{].*/, "", name)
      if (!(name in want)) next
      line = $0
      if (index(line, name "{") == 1) sub(/[{]/, "{target=\"" target "\",", line)
      else line = name "{target=\"" target "\"}" substr(line, length(name) + 1)
      series[name] = series[name] line "\n"
    }
    END {
      for (i = 1; i <= n; i++) {
        m = f[i]
        if (series[m] == "") continue
        if ((m, "HELP") in head) print head[m, "HELP"]
        if ((m, "TYPE") in head) print head[m, "TYPE"]
        printf "%s", series[m]
      }
    }' "${answered[@]}"
} | write_metrics "$FILE"
