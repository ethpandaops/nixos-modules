# fleet status: where the fleet stands against nixos-modules: the revision
# flake.lock pins and its date, how far nixos-modules' master is ahead of it
# (read from GitHub), the revision the generated workflows pin, and whether
# the generated files are in step. Read-only. Exits 1 when the generated
# files are out of step or something couldn't be read; being behind master
# is what the daily bump-modules job is for, and exits 0.
set -uo pipefail
fleet_root

status=0
node=$(jq -ec '.nodes["nixos-modules"].locked' flake.lock) || die "flake.lock has no locked nixos-modules"
rev=$(jq -r .rev <<<"$node")
when=$(date -u -d "@$(jq -r .lastModified <<<"$node")" +%Y-%m-%d 2>/dev/null || echo "?")
source_repo=$(jq -r '"\(.owner)/\(.repo)"' <<<"$node")
echo "nixos-modules: ${rev:0:12} ($when), from $source_repo"

if cmp=$(gh_json "repos/$source_repo/compare/$rev...master"); then
  ahead=$(jq -r .ahead_by <<<"$cmp")
  if [ "$ahead" = 0 ]; then
    echo "  master has nothing newer"
  else
    echo "  master is $ahead commits ahead; the daily bump-modules job proposes the newest whose check passed"
  fi
else
  echo "  couldn't read how far master is ahead" >&2
  status=1
fi

pin=$(sed -n 's/^# nixos-modules-rev: //p' .github/workflows/check.yaml 2>/dev/null)
if [ -z "$pin" ]; then
  echo "workflows: no generated check.yaml: fleet upgrade"
  status=1
elif [ "$pin" = "$rev" ]; then
  echo "workflows: pinned to the locked revision"
else
  echo "workflows: pinned to ${pin:0:12} (fine while the reusable workflows are unchanged since)"
fi

for c in workflows agents; do
  if out=$(nix build --no-link ".#checks.x86_64-linux.$c" 2>&1); then
    echo "$c: in step"
  else
    echo "$c: OUT OF STEP: fleet upgrade"
    grep -E 'error:|^  - ' <<<"$out" | head -n 8 | sed 's/^/  /'
    status=1
  fi
done
exit "$status"
