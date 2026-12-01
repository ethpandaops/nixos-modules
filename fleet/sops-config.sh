# fleet sops-config: writes .sops.yaml from fleet.nix's admins and each
# host's host.json (its age recipient). Run it after a host gains, loses or
# changes its key, then `fleet secrets updatekeys`.
set -euo pipefail
fleet_root
# The flake sees only files git tracks: a new host's directory has to be.
mapfile -t new < <(git ls-files --others --exclude-standard -- clusters)
[ "${#new[@]}" = 0 ] || git add --intent-to-add -- "${new[@]}"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
nix eval --raw .#sopsConfig >"$tmp"
if cmp -s "$tmp" .sops.yaml; then
  echo ".sops.yaml is current"
else
  cp "$tmp" .sops.yaml
  echo ".sops.yaml written; each file whose recipients changed needs \`fleet secrets updatekeys\`"
  git --no-pager diff --stat -- .sops.yaml || true
fi
