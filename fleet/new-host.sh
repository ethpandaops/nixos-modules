# fleet new-host <env> <node> [--address <ip or name>] [--from <config>]:
# adds a host: its directory, its SSH host key and age recipient, and its
# place in .sops.yaml and the check workflow's host list. Writes only in
# this checkout (the key under install-files/, which is gitignored) and
# commits nothing.
#
#   --address  where people and `fleet install` reach it over SSH
#   --from     copy default.nix from this host (same pool or hardware)
#
# A directory that's there already with host.json saying installed false
# and ageRecipient null, written before its key, gets only the key and its
# recipient.
#
# Then: fill the REPLACE markers it leaves (`fleet placeholders`), encrypt
# its secrets (`fleet secrets host`), and open a pull request. It stays
# "installed": false until `fleet install` has installed it.
set -euo pipefail
fleet_root

usage() {
  echo "usage: $0 <env> <node> [--address <ip or name>] [--from <config>]" >&2
  exit 2
}
env=${1:-}
node=${2:-}
[ -n "$env" ] && [ -n "$node" ] || usage
shift 2
address="" from=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --address)
    address=${2:?--address needs a value}
    shift 2
    ;;
  --from)
    from=${2:?--from needs a host}
    shift 2
    ;;
  *) usage ;;
  esac
done
[[ $node =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "$node: a host name is lower case letters, digits and dashes"

fleet=$(nix eval --json .#fleet) || die "the fleet doesn't evaluate: fix that first"
jq -e --arg e "$env" '.environments[] | select(.name == $e)' <<<"$fleet" >/dev/null ||
  die "fleet.nix has no environment $env ($(jq -r '[.environments[].name] | join(", ")' <<<"$fleet"))"
if [ "$(jq -r '.naming' <<<"$fleet")" = node ]; then config=$node; else config=$env-$node; fi
# A new host's stateVersion is the release it's installed with: the locked
# nixpkgs's, never a fixed one or another host's.
release=$(jq -er '.nixosRelease | select(type == "string" and test("^[0-9]{2}\\.[0-9]{2}$"))' <<<"$fleet") ||
  die "the fleet doesn't say its NixOS release (nix eval .#fleet.nixosRelease): bump nixos-modules, or say which release in the host's default.nix yourself"
dir=clusters/$env/hosts/$node
# A host directory written before its key (installed false, no age
# recipient) gets only the key and its recipient: the rest is there already.
existing=0
if [ -e "$dir" ]; then
  jq -e '.installed == false and .ageRecipient == null' "$dir/host.json" >/dev/null ||
    die "$dir exists already, and isn't a host waiting for its key (host.json: installed false, ageRecipient null)"
  [ -z "$from" ] || die "$dir exists already: --from only writes a new host's default.nix"
  existing=1
elif [ "$(jq -r 'any(.hosts[][]; . == $c)' --arg c "$config" <<<"$fleet")" = true ]; then
  die "the fleet has a host $config already"
fi

if [ -n "$from" ]; then
  src=$(nix eval --json ".#inventory.$from" 2>/dev/null | jq -er '"clusters/\(.env)/hosts/\(.name)"') ||
    die "no host $from to copy (nix eval .#inventory lists them)"
  copy=$(sed -E -e "1s/^# [^:]*:/# $node:/" \
    -e "s/^( *system\.stateVersion = )\"[^\"]*\";/\1\"$release\";/" "$src/default.nix") ||
    die "couldn't read $src/default.nix"
  # The sed only rewrites the template's form. A source that writes its
  # stateVersion any other way (nested, mkDefault, a second line, one in a
  # comment) would keep its own release in the copy while this reports the
  # fleet's, so the copy has to have exactly one uncommented line naming
  # stateVersion, and that line is the assignment. Checked before the key
  # and the directory exist, so a refusal leaves nothing to clean up.
  if [ "$(grep -cE '^[^#]*stateVersion' <<<"$copy")" != 1 ] ||
    ! grep -qxE " *system\.stateVersion = \"${release//./\\.}\"; *(#.*)?" <<<"$copy"; then
    die "$src/default.nix doesn't set its stateVersion on one line of the form system.stateVersion = \"...\";, so the copy can't be given $release. Nothing was written: put it in that form there, or run this without --from and copy what differs by hand"
  fi
fi

key=install-files/$config/etc/ssh/ssh_host_ed25519_key
[ ! -e "$key" ] || die "$key exists: a host key is made once. Move it aside if it belongs to nothing."
mkdir -p "$(dirname "$key")"
chmod 0700 "install-files/$config"
ssh-keygen -q -t ed25519 -N "" -C "root@$config" -f "$key"
age=$(ssh-to-age <"$key.pub")

if [ "$existing" = 1 ]; then
  jq --arg age "$age" --arg address "$address" \
    '.ageRecipient = $age | if $address == "" then . else .address = $address end' "$dir/host.json" >"$dir/host.json.tmp"
  mv "$dir/host.json.tmp" "$dir/host.json"
  echo "$dir/host.json: its age recipient, from the new host key"
else
  mkdir -p "$dir"
  if [ -n "$from" ]; then
    printf '%s\n' "$copy" >"$dir/default.nix"
    echo "$dir/default.nix: copied from $from, stateVersion $release; change what differs"
  else
    modules=$(jq -r '.modules | join(" ")' <<<"$fleet")
    {
      echo "# $node: REPLACE: what this host is for, its hardware, and what the"
      echo "# next person needs to know about it. \`fleet new-host\` wrote this file."
      echo "{"
      echo "  # A pool (clusters/<env>/pools/<pool>.nix) holds what one hardware class"
      echo "  # shares; import it here."
      echo "  # imports = [ ../../pools/<pool>.nix ];"
      echo
      echo "  # The NixOS release the host was installed with. Never change it."
      echo "  system.stateVersion = \"$release\";"
      if [[ " $modules " == *" raid1-disks "* ]] || [[ " $modules " == *" static-network "* ]]; then
        echo
        echo "  # nixos-anywhere --generate-hardware-config nixos-facter writes it at"
        echo "  # install (fleet install --facter); commit it, and uncomment this. A bare"
        echo "  # metal host without it may not find its disks or network card."
        echo "  # hardware.facter.reportPath = ./facter.json;"
      fi
      if [[ " $modules " == *" raid1-disks "* ]]; then
        echo
        echo "  # Every disk of the root mirror, by id: nixos-anywhere's disko wipes"
        echo "  # exactly these at install."
        echo "  ethpandaops.raid1.disks = ["
        echo "    \"/dev/disk/by-id/nvme-REPLACE-1\" # REPLACE: the first disk"
        echo "    \"/dev/disk/by-id/nvme-REPLACE-2\" # REPLACE: the second disk"
        echo "  ];"
      fi
      if [[ " $modules " == *" static-network "* ]]; then
        echo
        echo "  ethpandaops.network = {"
        echo "    mac = \"02:00:00:00:00:01\"; # REPLACE: the uplink's MAC"
        if [ -n "$address" ]; then
          echo "    ipv4.address = \"$address\";"
        else
          echo "    ipv4.address = \"192.0.2.10\"; # REPLACE: the public IPv4 address"
        fi
        echo "    ipv4.gateway = \"192.0.2.1\"; # REPLACE: its gateway"
        echo "  };"
      fi
      echo "}"
    } >"$dir/default.nix"
  fi

  jq -n --arg age "$age" --arg address "$address" \
    '{installed: false, ageRecipient: $age} + (if $address == "" then {} else {address: $address} end)' >"$dir/host.json"

  # The keys nixosModules.fleet reads from the host's own file, as placeholders.
  {
    echo "# A placeholder: \`fleet secrets\` replaces it with the sops-encrypted file."
    echo "# Never put a real value here (checks.secrets-plaintext fails on one)."
    [ "$(jq -r .deployKey <<<"$fleet")" != sops ] || echo "comin-deploy-key: REPLACE"
    # Each log and metric target's password.
    jq -r '[(.logs // {})[], (.metrics // {})[]] | map(.passwordSecret) | unique[] | "\(.): REPLACE"' <<<"$fleet"
    [ "$(jq -r .tailnet <<<"$fleet")" = null ] || echo "tailscale-authkey: REPLACE"
  } >"$dir/secrets.yaml"
fi
[ -e "clusters/$env/secrets.yaml" ] || printf '%s\n' \
  "# A placeholder: \`fleet secrets webhook $env\` replaces it with the" \
  "# sops-encrypted file. Never put a real value here." \
  "admin-webhook: REPLACE" >"clusters/$env/secrets.yaml"

git add --intent-to-add -- "$dir" "clusters/$env/secrets.yaml"

if [ "$(jq -r --arg e "$env" '.environments[] | select(.name == $e) | .enable' <<<"$fleet")" != true ]; then
  echo "NOTE: $env is off in fleet.nix. Set enable = true in the same change, or the fleet won't evaluate."
else
  # The check workflow's host list, which host-check holds the repository
  # to: check.yaml again, at the revision it pins now.
  check=.github/workflows/check.yaml
  if [ ! -e "$check" ]; then
    # A new fleet's first host: the generated files can be written now.
    fleet-upgrade || die "the fleet doesn't evaluate with $config added (above): fix that, then run \`fleet upgrade\`"
  fi
  rev=$(sed -n 's/^# nixos-modules-rev: //p' "$check" 2>/dev/null)
  hash=$(sed -n 's/^# nixos-modules-workflows: //p' "$check" 2>/dev/null)
  [ -n "$rev" ] && [ -n "$hash" ] || die "$check has no generated header: \`fleet upgrade\` writes it"
  nix eval --raw .#fleetRender --apply "r: (r { rev = \"$rev\"; hash = \"$hash\"; }).\".github/workflows/check.yaml\"" >"$check.tmp" ||
    die "the fleet doesn't evaluate with $config added: fix $dir, then run \`fleet upgrade\`"
  mv "$check.tmp" "$check"
  fleet-sops-config
fi

cat <<EOF

$config: $dir
  host key   $key (gitignored; nixos-anywhere copies it at install)
  age        $age
Next:
  1. Fill the REPLACE markers in $dir/default.nix (fleet placeholders).
  2. fleet secrets host $config   (its deploy key and the rest it reads)
  3. fleet eval-hosts $config, then a pull request.
  4. Once it's merged: fleet install $config --target root@<address>.
EOF
