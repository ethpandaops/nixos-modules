# fleet upgrade: brings what lib.mkFleet generates into the repository in
# step with the nixos-modules revision flake.lock pins: the workflows (each
# a thin caller pinned to that revision), .github/actionlint.yaml, and
# AGENTS.md's block of shared rules. Changes nothing else; review the diff
# and commit it. checks.workflows and checks.agents fail until it's run
# whenever a bump of nixos-modules changes what they generate.
set -euo pipefail
fleet_root

files=$(nix eval --json .#fleetFiles) || die "the fleet doesn't evaluate: fix that first"
block=$(nix eval --raw .#fleetAgentsBlock) || die "the fleet doesn't evaluate: fix that first"
paths=()
read_lines paths jq -r 'keys[]' <<<"$files" || die "couldn't read what lib.mkFleet generates"
require_some "generated files" "${#paths[@]}"

written=()
for p in "${paths[@]}"; do
  mkdir -p "$(dirname "$p")"
  jq -j --arg p "$p" '.[$p]' <<<"$files" >"$p.tmp"
  if cmp -s "$p.tmp" "$p"; then rm "$p.tmp"; else
    mv "$p.tmp" "$p"
    written+=("$p")
  fi
done

# Workflows generated before that aren't generated any more.
for f in .github/workflows/*.yaml; do
  [ -e "$f" ] || continue
  grep -q '^# nixos-modules-rev: ' "$f" || continue
  jq -e --arg p "$f" 'has($p)' <<<"$files" >/dev/null && continue
  git rm -q --cached "$f" 2>/dev/null || true
  rm -f "$f"
  written+=("$f (deleted: no longer generated)")
done

begin=$(head -n 1 <<<"$block")
end=$(tail -n 1 <<<"$block")
if [ ! -e AGENTS.md ]; then
  printf '# AGENTS.md\n\n%s\n\n## This fleet\n\nREPLACE: what this fleet is, its hosts, and the rules that are its own.\n' "$block" >AGENTS.md
  written+=("AGENTS.md (new)")
elif grep -qxF "$begin" AGENTS.md && grep -qxF "$end" AGENTS.md; then
  {
    sed "/^$(sed 's/[][\.*^$/]/\\&/g' <<<"$begin")\$/,\$d" AGENTS.md
    printf '%s\n' "$block"
    sed "1,/^$(sed 's/[][\.*^$/]/\\&/g' <<<"$end")\$/d" AGENTS.md
  } >AGENTS.md.tmp
  if cmp -s AGENTS.md.tmp AGENTS.md; then rm AGENTS.md.tmp; else
    mv AGENTS.md.tmp AGENTS.md
    written+=(AGENTS.md)
  fi
else
  # The block goes after the title line, above the fleet's own text.
  { head -n 1 AGENTS.md; printf '\n%s\n' "$block"; tail -n +2 AGENTS.md; } >AGENTS.md.tmp
  mv AGENTS.md.tmp AGENTS.md
  written+=("AGENTS.md (block added after its title)")
fi

rev=$(jq -r '.nodes["nixos-modules"].locked.rev // "?"' flake.lock)
if [ "${#written[@]}" = 0 ]; then
  echo "in step with nixos-modules ${rev:0:12}: nothing to write"
else
  echo "in step with nixos-modules ${rev:0:12} now; written:"
  printf '  %s\n' "${written[@]}"
  echo "Review git diff, run nix run --inputs-from . nixos-modules#host-check (what CI runs), and commit."
fi
