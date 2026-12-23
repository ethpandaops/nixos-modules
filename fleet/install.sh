# fleet install <config> --target <user@address> [--facter] [--reinstall] [--keep-disks]:
# installs a host with nixos-anywhere, behind a preflight gate and a
# person's go, and records the attempt (fleet record).
#
#   without --facter  the gate, then, with a person's go, the install: the
#                     host's deploy branch at this commit, nixos-anywhere
#                     (kexec, disko, install, reboot), and a wait until the
#                     host answers with its own key, comin runs and its
#                     health checks pass
#   --facter          only nixos-facter's hardware report, into the host's
#                     facter.json, by kexec'ing the target into the
#                     installer (it stays there, in RAM). Commit the report;
#                     the install then goes on from the installer
#   --reinstall       install over a host that's installed already (its data
#                     goes unless --keep-disks)
#   --keep-disks      disko mounts the disks as they are instead of wiping them
#
# The gate checks, without changing anything: fleet.nix doesn't say its
# hosts migrate in place (migratesInPlace: then it refuses every host, as
# each is a live machine), the checkout is master's tip and clean, its check
# passed, the host evaluates, its host key in install-files/ is the one its
# secrets are encrypted to, every secret it reads is there and none is a
# placeholder (decrypted with your key), its deploy key is on GitHub,
# fleet.nix's external checks pass for it, and the target answers. Each
# check that can't read what it checks fails. Exit statuses as lib.sh's: 4
# is waiting for the go, which a person gives with FLEET_CONFIRM.
#
# The installer, which nixos-anywhere hands the host's private key, is
# nixos-images' kexec installer from a pinned commit, built here and
# uploaded: nixos-anywhere's default is the newest release, which the target
# downloads unchecked. The gate refuses a target already in another
# installer.
set -uo pipefail
fleet_root

usage() {
  echo "usage: fleet install <config> --target <user@address> [--facter] [--reinstall] [--keep-disks]" >&2
  exit 2
}
cfg=${1:-}
[ -n "$cfg" ] && [ "${cfg#-}" = "$cfg" ] || usage
shift
target="" facter=0 reinstall=0 keep=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --target)
    # shift 2 with one argument left moves nothing, and the loop would spin.
    [ "$#" -ge 2 ] || usage
    target=$2
    shift 2
    ;;
  --facter)
    facter=1
    shift
    ;;
  --reinstall)
    reinstall=1
    shift
    ;;
  --keep-disks)
    keep=1
    shift
    ;;
  *) usage ;;
  esac
done
[ -n "$target" ] || usage

if [ -z "${FLEET_RECORD_DIR:-}" ]; then
  again=("$cfg" --target "$target")
  [ "$facter" = 0 ] || again+=(--facter)
  [ "$reinstall" = 0 ] || again+=(--reinstall)
  [ "$keep" = 0 ] || again+=(--keep-disks)
  record_self "$cfg" "$([ "$facter" = 1 ] && echo facter || echo install)" "$0" "${again[@]}"
fi

fleet_load
host=$(host_json "$cfg") || exit 2
dir=$(host_dir "$host")
repo=$(jq -er .repository "$FLEET_FLEET")
files=install-files/$cfg
key=$files/etc/ssh/ssh_host_ed25519_key
installer_flake='github:nix-community/nixos-images/ed9810b6974495c29fe70647f48d967f61466dd7?narHash=sha256-WSmefUX5G0reNyshUfVGeeL0JEcfzz7ZH9dGRHiSBuk='
lock_take "install-$cfg"
trap lock_release EXIT

# ---------------------------------------------------------------- the gate

# A fleet whose hosts migrate in place has no empty machine for this to
# install: each runs another system, live, until it's moved over, and even
# --facter's kexec stops it.
not_in_place() {
  case "$(jq -c .migratesInPlace "$FLEET_FLEET")" in
  false) echo "fleet.nix's migratesInPlace is false: fleet install sets its hosts up" ;;
  true)
    echo "fleet.nix sets migratesInPlace: $cfg moves to its configuration in place, by the fleet's own means"
    echo "fix: migrate it the fleet's way; fleet install would stop what it runs (--facter too) or wipe its disks"
    return 1
    ;;
  *)
    echo "couldn't read migratesInPlace in fleet.nix (nix eval .#fleet)"
    return 2
    ;;
  esac
}

at_master() {
  git fetch -q origin +refs/heads/master:refs/remotes/origin/master || {
    echo "couldn't fetch master"
    return 2
  }
  checkout_clean 2>&1 || {
    echo "fix: commit or stash; the install is of a commit, not a working tree"
    return 1
  }
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/master)" ] || {
    echo "HEAD is $(git rev-parse --short HEAD), master's tip is $(git rev-parse --short origin/master)"
    echo "fix: git switch master && git pull --ff-only: a host installs what master holds"
    return 1
  }
  echo "clean, at master's tip $(git rev-parse --short HEAD)"
}

not_installed() {
  if [ "$(field "$host" .installed)" = true ]; then
    if [ "$reinstall" = 1 ]; then
      echo "$cfg is installed already; --reinstall$([ "$keep" = 1 ] && echo " --keep-disks" || echo ": ITS DISKS ARE WIPED")"
      return "$OVERRIDDEN"
    fi
    echo "$cfg is installed (host.json): installing again wipes it"
    echo "fix: --reinstall if that's meant (with --keep-disks to keep its data)"
    return 1
  fi
  echo "$cfg isn't installed yet (host.json)"
}

evaluates() {
  local drv
  drv=$(nix eval --raw ".#nixosConfigurations.$cfg.config.system.build.toplevel.drvPath" 2>&1) || {
    tail -n 5 <<<"$drv"
    return 1
  }
  echo "${drv##*$'\n'}"
}

facter_report() {
  if grep -q 'facter.json' "$dir/default.nix" && ! grep -qE '^\s*#.*facter\.json' "$dir/default.nix"; then
    git ls-files --error-unmatch "$dir/facter.json" >/dev/null 2>&1 || {
      echo "default.nix reads ./facter.json, which git doesn't have"
      echo "fix: fleet install $cfg --target $target --facter, then commit it"
      return 1
    }
    echo "facter.json is committed ($(jq -r '.hardware.system // .system // "a report"' "$dir/facter.json" 2>/dev/null))"
  else
    echo "default.nix doesn't read a facter.json"
    echo "note: a bare-metal host usually needs one for its disks' and network card's drivers"
  fi
}

# What `fleet placeholders --strict` holds an installed host to, before it
# is installed: no REPLACE marker in its own files, its environment's
# outside hosts/, or fleet.nix. A placeholder MAC or gateway installs a box
# that never comes back on the network.
no_placeholders() {
  local env files all rc=0 found
  env=$(field "$host" .env) || return 2
  # Which files is decided here, not with exclude pathspecs: git ls-files
  # 2.55 can list nothing under a .../production/hosts/<host> directory
  # given ':!*/secrets.yaml'. secrets.yaml placeholders are the secrets
  # check's, which decrypts the values.
  mine() {
    {
      grep -e "^$dir/" -e '^fleet.nix' <<<"$1"
      grep "^clusters/$env/" <<<"$1" | grep -v "^clusters/$env/hosts/"
    } | grep -v -E '^[^:]*/secrets\.yaml(:|$)' | sort -u
  }
  files=$(git ls-files -- fleet.nix "clusters/$env") || return 2
  files=$(mine "$files")
  [ -n "$files" ] || {
    echo "git lists none of fleet.nix, $dir or clusters/$env"
    return 2
  }
  all=$(git grep -n -I -e 'REPLACE' -- fleet.nix "clusters/$env") || rc=$?
  [ "$rc" -le 1 ] || {
    echo "git grep failed (status $rc)"
    return 2
  }
  found=$(mine "$all")
  if [ -n "$found" ]; then
    echo "$found"
    echo "fix: fill each from the host (its default.nix says where from), then merge that first"
    return 1
  fi
  echo "none in $(grep -c . <<<"$files") files: fleet.nix, $dir and clusters/$env outside hosts/"
}

host_key() {
  local age
  [ -f "$key" ] || {
    echo "no $key"
    echo "fix: the host key is made once, by fleet new-host; restore it from where it was kept"
    return 2
  }
  [ "$(stat -c %a "$key")" = 600 ] || {
    echo "$key is mode $(stat -c %a "$key"), not 600: sshd refuses it"
    return 1
  }
  age=$(ssh-to-age <"$key.pub") || return 2
  [ "$age" = "$(field "$host" .ageRecipient)" ] || {
    echo "the key's age recipient $age isn't host.json's $(field "$host" .ageRecipient)"
    echo "fix: its secrets are encrypted to host.json's: find that key, don't make a new one"
    return 1
  }
  echo "$key is host.json's $age"
}

secrets_ready() {
  local file keys held k want env unread=0 status placeholders problems=() fixes=()
  want=$(field "$host" .ageRecipient) || return 2
  env=$(field "$host" .env) || return 2
  # fill <key>: what puts a key's value in its file: the host's own are
  # fleet secrets host's, the environment's each its own command.
  fill() {
    if [ "$scope" = host ]; then
      fixes+=("fleet secrets host $cfg")
    elif [ "$1" = admin-webhook ]; then
      fixes+=("fleet secrets webhook $env")
    else
      fixes+=("fleet secrets set $env $1")
    fi
  }
  for scope in host cluster; do
    if [ "$scope" = host ]; then file=$dir/secrets.yaml; else file=clusters/$env/secrets.yaml; fi
    mapfile -t keys < <(jq -r --arg s "$scope" '.secrets[$s][]?' <<<"$host")
    [ "${#keys[@]}" -gt 0 ] || continue
    if ! encrypted "$file"; then
      problems+=("$file isn't encrypted")
      for k in "${keys[@]}"; do fill "$k"; done
      continue
    fi
    held=()
    for k in "${keys[@]}"; do
      if yq -e "has(\"$k\")" "$file" >/dev/null 2>&1; then
        held+=("$k")
      else
        problems+=("$file has no $k")
        fill "$k"
      fi
    done
    if ! yq -r '.sops.age[]?.recipient' "$file" | grep -qx -- "$want"; then
      problems+=("$file isn't encrypted to $cfg's key")
      fixes+=("fleet secrets updatekeys")
    fi
    [ "${#held[@]}" -gt 0 ] || continue
    # The values too: a key that holds a placeholder would reach the host as
    # its secret. Decrypted with your key; only key names are printed.
    status=0
    placeholders=$(placeholder_values "$file" "${held[@]}") || status=$?
    case "$status" in
    0) echo "$file: ${held[*]}, none a placeholder" ;;
    1)
      while IFS= read -r k; do
        problems+=("$file: $k is a placeholder (empty, REPLACE or PENDING)")
        fill "$k"
      done <<<"$placeholders"
      ;;
    *)
      echo "couldn't decrypt $file to check its values (your key, or the file)"
      unread=1
      ;;
    esac
  done
  if [ "${#problems[@]}" -gt 0 ]; then
    printf '%s\n' "${problems[@]}"
    printf 'fix: %s\n' "$(printf '%s\n' "${fixes[@]}" | sort -u | paste -sd ';' | sed 's/;/; /g')"
    return 1
  fi
  [ "$unread" = 0 ] || return 2
}

deploy_key() {
  local keys title="comin $cfg" pub=""
  keys=$(gh_json "repos/$repo/keys") || {
    echo "fix: this needs admin on $repo"
    return 2
  }
  jq -e --arg t "$title" 'any(.[]; .title == $t and .read_only == true)' <<<"$keys" >/dev/null || {
    echo "no read-only deploy key \"$title\" on $repo"
    echo "fix: fleet secrets deploy-key $cfg"
    return 1
  }
  if [ "$(field "$host" .deployKey)" = file ]; then
    pub=$(ssh-keygen -y -f "$files$(field "$host" .deployKeyFile)" 2>/dev/null | cut -d' ' -f1,2) || true
  else
    pub=$(sops decrypt --extract '["comin-deploy-key"]' "$dir/secrets.yaml" 2>/dev/null | ssh-keygen -y -f /dev/stdin 2>/dev/null | cut -d' ' -f1,2) || true
  fi
  [ -n "$pub" ] || {
    echo "couldn't read the host's deploy key (install-files/ or secrets.yaml, with your PGP key)"
    return 2
  }
  jq -e --arg t "$title" --arg k "$pub" 'any(.[]; .title == $t and (.key | startswith($k)))' <<<"$keys" >/dev/null || {
    echo "GitHub's \"$title\" isn't the key the host gets"
    return 1
  }
  echo "GitHub's read-only \"$title\" is the key the host gets"
}

check_passed() {
  local runs sha
  sha=$(git rev-parse HEAD)
  runs=$(gh run list -R "$repo" --workflow check.yaml --commit "$sha" --limit 50 --json conclusion,status,databaseId) || {
    echo "couldn't read check's runs"
    return 2
  }
  jq -e 'any(.[]; .status == "completed" and .conclusion == "success")' <<<"$runs" >/dev/null || {
    echo "no passed check run for $sha"
    echo "fix: wait for it, or fix what it says"
    return 1
  }
  echo "check passed for ${sha:0:12}"
}

# external <index>: fleet.nix's externalChecks[index] for this host.
external() {
  local spec words=() status=0
  spec=$(jq -c ".externalChecks[$1]" "$FLEET_FLEET") || return 2
  read_lines words jq -r '.command[]' <<<"$spec" || return 2
  "${words[@]}" "$FLEET_INVENTORY" "$cfg" || status=$?
  return "$status"
}

target_answers() {
  local out
  # shellcheck disable=SC2016 # expands on the target
  out=$(FLEET_SSH_TIMEOUT=60 ssh_to -o StrictHostKeyChecking=accept-new "$target" \
    'uname -srm; . /etc/os-release; echo "$PRETTY_NAME ${VARIANT_ID:-}"') || {
    echo "$target doesn't answer over SSH"
    return 2
  }
  echo "$out"
}

# installer_tarball: builds the installer and prints its tarball.
installer_tarball() {
  local system out name
  system=$(jq -er .system "$FLEET_FLEET") || return 2
  out=$(nix build --no-link --print-out-paths "$installer_flake#packages.$system.kexec-installer-nixos-stable-noninteractive" 2>&1) || {
    tail -n 5 <<<"$out"
    return 2
  }
  name=${out##*$'\n'}/nixos-kexec-installer-noninteractive-$system.tar.gz
  [ -f "$name" ] || {
    echo "the build has no $name"
    return 2
  }
  echo "$name"
}

installer() {
  local tarball run want running
  tarball=$(installer_tarball) || {
    echo "$tarball"
    return 2
  }
  run=$(tar -xzOf "$tarball" kexec/run) || {
    echo "couldn't read kexec/run in $tarball"
    return 2
  }
  want=$(grep -o -m1 '/nix/store/[^/ ]*-nixos-system-[^/ ]*' <<<"$run") || {
    echo "$tarball's kexec/run names no NixOS system"
    return 2
  }
  echo "$tarball boots $want"
  # shellcheck disable=SC2016 # expands on the target
  running=$(FLEET_SSH_TIMEOUT=60 ssh_to -o StrictHostKeyChecking=accept-new "$target" \
    '. /etc/os-release; [ "${VARIANT_ID:-}" != installer ] || readlink /run/current-system || echo unknown') || {
    echo "$target doesn't answer over SSH"
    return 2
  }
  if [ -z "$running" ]; then
    echo "$target isn't in an installer: nixos-anywhere boots it into this one"
  elif [ "$running" = "$want" ]; then
    echo "$target runs this installer already"
  else
    echo "$target runs another installer, $running: nixos-anywhere would use it, and hand it the host's private key"
    echo "fix: reboot $target into its own system, then run this again"
    return 1
  fi
}

deploy_branch() {
  local branch
  branch=$(field "$host" .deployBranch) || return 2
  if git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
    git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" || return 2
    git merge-base --is-ancestor "origin/$branch" HEAD || {
      echo "$branch has commits master doesn't: a deploy branch only fast-forwards"
      return 1
    }
    echo "$branch exists and fast-forwards to HEAD"
  else
    echo "$branch doesn't exist yet: the install creates it at HEAD"
  fi
}

gate_start install "$cfg"
check in-place "the fleet's hosts don't migrate in place (fleet.nix migratesInPlace)" not_in_place
check checkout "the checkout is master's tip, clean" at_master
check host "$cfg may be installed" not_installed
check evaluates "$cfg's system evaluates" evaluates
check target "$target answers over SSH" target_answers
check installer "the installer is built from its pinned commit, and the target runs no other" installer
if [ "$facter" = 0 ]; then
  check placeholders "no REPLACE marker is left in what configures $cfg" no_placeholders
  check facter "the hardware report the configuration reads is committed" facter_report
  check host-key "the host key in install-files/ is the one its secrets are encrypted to" host_key
  check secrets "every secret $cfg reads is encrypted to it and isn't a placeholder" secrets_ready
  check deploy-key "its read-only deploy key is on GitHub and is the one it gets" deploy_key
  check check-passed "check passed for this commit" check_passed
  check deploy-branch "its deploy branch can point at this commit" deploy_branch
  n=$(jq '.externalChecks | length' "$FLEET_FLEET") || die "couldn't read fleet.nix externalChecks"
  [ "$n" != 0 ] || check external "the systems outside this repository $cfg reports to" no_external_checks
  for i in $(seq 0 $((n - 1))); do
    check "$(jq -r ".externalChecks[$i].name" "$FLEET_FLEET")" "$(jq -r ".externalChecks[$i].description" "$FLEET_FLEET")" external "$i"
  done
fi
gate_end || {
  record_outcome "refused: the install gate failed; nothing changed"
  exit 2
}

# ---------------------------------------------------------------- the install

sha=$(git rev-parse HEAD)
# shellcheck disable=SC2016 # expands on the target
os=$(FLEET_SSH_TIMEOUT=60 ssh_to "$target" '. /etc/os-release; echo "$PRETTY_NAME ${VARIANT_ID:-}"' 2>/dev/null || echo unknown)
kexec=$(installer_tarball) || die "the installer didn't build: $kexec"
args=(--flake ".#$cfg" --target-host "$target" --kexec "$kexec")

if [ "$facter" = 1 ]; then
  confirm "$(confirm_token facter "$cfg" "$target")" \
    "Kexec $target ($os) into the installer, in RAM, and write its hardware report to $dir/facter.json. Whatever it runs now stops; its disks aren't touched, and it stays in the installer until the install or a reset."
  say "nixos-anywhere: kexec and the hardware report"
  nixos-anywhere "${args[@]}" --phases kexec --generate-hardware-config nixos-facter "$dir/facter.json" || exit 1
  record_outcome "hardware report written to $dir/facter.json; the target is in the installer"
  echo "Commit $dir/facter.json with hardware.facter.reportPath = ./facter.json in default.nix, merge it, then run this without --facter."
  exit 0
fi

[ "$keep" = 0 ] || args+=(--disko-mode mount)
case "$os" in *installer*) args+=(--phases "disko,install,reboot") ;; esac
what="install $cfg at ${sha:0:12} on $target ($os)"
if [ "$keep" = 1 ]; then what="$what, mounting its disks as they are"; else what="WIPE the disks $cfg's configuration names and $what"; fi
confirm "$(confirm_token install "$cfg" "$target" "$sha" "$keep")" "${what^}. Its deploy branch is set to ${sha:0:12} first."

branch=$(field "$host" .deployBranch)
say "deploy branch $branch at ${sha:0:12}"
git push origin "$sha:refs/heads/$branch" || {
  echo "couldn't push $branch: nothing was installed" >&2
  exit 1
}

say "nixos-anywhere"
nixos-anywhere "${args[@]}" --extra-files "$files" || {
  record_outcome "stopped: nixos-anywhere failed (its output above); the target may be in the installer"
  exit 1
}

say "the host after its first boot"
address=$(field "$host" .address) || address=${target#*@}
known=$(mktemp)
echo "$address $(cut -d' ' -f1,2 "$key.pub")" >"$known"
# GitHub keeps a login's capitals; the hosts' account names are lower case.
admin=${FLEET_SSH_USER:-$(gh api user --jq '.login | ascii_downcase' 2>/dev/null || echo "$USER")}
first_boot() {
  local out
  out=$(FLEET_SSH_TIMEOUT=30 ssh_to -o "UserKnownHostsFile=$known" -o StrictHostKeyChecking=yes "$admin@$address" \
    'systemctl is-active comin; sudo -n jq -r .health /run/nixhost/checks/status.json') || {
    echo "no answer from $admin@$address with $cfg's host key yet"
    return 1
  }
  [ "$out" = $'active\nok' ] || {
    echo "comin and health: $(tr '\n' ' ' <<<"$out")"
    return 1
  }
  echo "comin active, health checks pass"
}
wait_for first-boot 1800 first_boot || {
  record_outcome "installed, but $cfg didn't come back healthy within 30 minutes: see its journal and comin's state"
  exit 1
}
record_outcome "installed $cfg at ${sha:0:12}; it answers with its own key and its health checks pass"
cat <<EOF

$cfg is installed. Now:
  1. Set "installed": true in $dir/host.json and open a pull request: deploys
     to it start when that lands.
  2. fleet doctor --live once its external checks pass.
  3. Delete $files once you've kept the host key where admins keep them.
EOF
