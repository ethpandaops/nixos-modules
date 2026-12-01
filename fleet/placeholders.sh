# fleet placeholders [--strict]: what's still to fill in: REPLACE markers (a
# value that must come from a person, a host or the provider) and TODO(live)
# notes (a fact to confirm, each with the read-only command that confirms
# it). Exits 0; with --strict, 1 while any marker is left in fleet.nix or an
# installed host's files. nixos-modules' pushing workflows refuse to run
# while a "# REPLACE" comment is left in *.nix or .sops.yaml.
set -euo pipefail
fleet_root

strict=0
[ "${1:-}" != --strict ] || strict=1

replace=$(git grep -n -I -e 'REPLACE' -- fleet.nix clusters modules users.nix .sops.yaml ':!*/secrets.yaml' || true)
todo=$(git grep -n -I -e 'TODO(live)' -- ':!docs' ':!*.md' || true)
count() { grep -c . <<<"$1" || true; }

echo "REPLACE markers: $(count "$replace")"
[ -z "$replace" ] || sed 's/^/  /' <<<"$replace"
echo "TODO(live) facts to confirm: $(count "$todo")"
[ -z "$todo" ] || sed 's/^/  /' <<<"$todo"

[ "$strict" = 1 ] || exit 0
fleet_load
blocking=$(grep '^fleet.nix:' <<<"$replace" || true)
installed=()
read_lines installed hosts_list '.installed' || die "couldn't list the installed hosts"
for host in "${installed[@]}"; do
  json=$(host_json "$host")
  env=$(field "$json" .env)
  # The host's own files, and its environment's outside hosts/ (cluster.nix, pools).
  blocking+=$'\n'$(grep -e "^$(host_dir "$json")/" <<<"$replace" || true)
  blocking+=$'\n'$(grep "^clusters/$env/" <<<"$replace" | grep -v "^clusters/$env/hosts/" || true)
done
blocking=$(sed '/^$/d' <<<"$blocking" | sort -u)
if [ -n "$blocking" ]; then
  echo
  echo "STRICT: $(count "$blocking") REPLACE markers in fleet.nix or an installed host's files"
  exit 1
fi
