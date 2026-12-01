# fleet eval-hosts [<config>...]: evaluates each host's whole system without
# building it: every option, type and assertion has to hold for the
# derivation to exist. One line per host; fails if any host fails, and when
# it can't list the hosts or finds none, rather than passing on nothing.
set -uo pipefail
fleet_root

if [ "$#" -gt 0 ]; then
  hosts=("$@")
else
  list=$(nix eval --json .#nixosConfigurations --apply builtins.attrNames) || {
    echo "FAILED  couldn't list the hosts: the flake doesn't evaluate (above)" >&2
    exit 1
  }
  mapfile -t hosts < <(jq -r '.[]' <<<"$list")
fi
[ "${#hosts[@]}" -gt 0 ] || {
  echo "FAILED  no hosts to evaluate: an enabled environment needs at least one" >&2
  exit 1
}

failed=0
for host in "${hosts[@]}"; do
  if out=$(nix eval --raw ".#nixosConfigurations.${host}.config.system.build.toplevel.drvPath" 2>&1 </dev/null); then
    printf 'ok      %s  %s\n' "$host" "${out##*$'\n'}"
  else
    printf 'FAILED  %s\n%s\n' "$host" "$out"
    failed=1
  fi
done
echo "${#hosts[@]} hosts, $([ "$failed" = 0 ] && echo "all evaluate" || echo "some FAILED")"
exit "$failed"
