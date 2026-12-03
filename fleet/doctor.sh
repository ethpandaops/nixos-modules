# fleet doctor [--live] [--only <sections>]: is the fleet wired up end to
# end? Read-only checks of the repository, its secrets, GitHub and Discord,
# the fleet's own external checks (fleet.nix externalChecks) and, with
# --live, the installed hosts, as one gate (gate.sh): each check says what
# it verified and what it saw, and one that can't read what it checks (no
# key to decrypt with, no admin on GitHub, an external system or a host that
# doesn't answer) FAILS. Nothing here writes anywhere but logs/.
#
#   fleet doctor                    repo, secrets, github, external
#   fleet doctor --live             and the installed hosts over SSH: each
#                                   runs its branch's tip, and a host whose
#                                   deploy key is a file on it (fleet.nix
#                                   deployKey) holds GitHub's "comin <config>"
#   fleet doctor --only repo,github only those sections: a pass is PARTIAL and
#                                   exits 3, never 0
#
# Every run first checks that the checkout has origin's master tip: one
# behind it would run the checks its own flake.lock pins against an older
# fleet.nix, and fails with `git pull` as the fix.
#
# Exit: 0 every check of a full run passed; 1 a check failed or couldn't
# read; 3 a partial run passed. --live needs SSH to the hosts as
# FLEET_SSH_USER (your GitHub login, in lower case, by default) with sudo.
set -uo pipefail
fleet_root

all_sections=(repo secrets github external)
sections=("${all_sections[@]}")
partial=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --live)
    sections+=(live)
    shift
    ;;
  --only)
    IFS=, read -r -a sections <<<"${2:?--only needs sections: repo,secrets,github,external,live}"
    partial=1
    shift 2
    ;;
  *)
    sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'
    exit 2
    ;;
  esac
done
for s in "${sections[@]}"; do
  case "$s" in repo | secrets | github | external | live) ;; *) die "unknown section $s" ;; esac
done
on() { [[ " ${sections[*]} " == *" $1 "* ]]; }

fleet_load
repo=$(jq -er .repository "$FLEET_FLEET") || die "fleet.nix has no repository"
writer=$(jq -er .ci.writer "$FLEET_FLEET") || die "couldn't read fleet.nix ci.writer"
fleet=$(jq -er .name "$FLEET_FLEET")
installed=() envs=()
read_lines installed hosts_list '.installed' || die "couldn't list the installed hosts"
read_lines envs jq -r '.environments[] | select(.enable) | .name' "$FLEET_FLEET" || die "couldn't list the environments"
gate_start doctor "$fleet"

# ---------------------------------------------------------------- repo

evaluates() {
  fleet-eval-hosts || {
    echo "fix: fix what it says; nothing deploys while a host doesn't evaluate"
    return 1
  }
}

origin_is_fleet() {
  local url got=""
  url=$(git remote get-url origin 2>/dev/null) || {
    echo "no git remote origin"
    return 2
  }
  # owner/name of https://github.com/o/n, git@github.com:o/n or
  # ssh://git@github.com/o/n, each with or without .git. Bash's =~ is ERE,
  # which has no lazy +?, so .git is cut off after the match; GitHub's
  # names are case-insensitive.
  if [[ $url =~ github\.com[:/]([^/]+/[^/]+)/?$ ]]; then got=${BASH_REMATCH[1]%.git}; fi
  if [ -n "$got" ] && [ "${got,,}" = "${repo,,}" ]; then
    echo "origin is $repo"
  else
    echo "origin is $url, fleet.nix says $repo"
    echo "fix: fleet.nix repository is what comin on every host pulls: make them agree"
    return 1
  fi
}

no_placeholders() {
  local out
  out=$(fleet-placeholders --strict) && {
    echo "none in fleet.nix or an installed host's files"
    return 0
  }
  grep -e '^STRICT' -e '^  fleet.nix' <<<"$out"
  echo "fix: fill them (fleet placeholders lists all); the pushing workflows refuse to run while one is left"
  return 1
}

built_check() {
  local out
  out=$(nix build --no-link -L ".#checks.x86_64-linux.$1" 2>&1) && {
    grep "^$1> " <<<"$out" | tail -n 5
    echo "nix build .#checks.x86_64-linux.$1 passed"
    return 0
  }
  grep -v -e '^warning' -e '^copying' -e '^building' -e '^this derivation' -e '^  /nix/store' <<<"$out" | tail -n 15
  return 1
}

# checkout_current: the checkout has master's tip, so this run's checks and
# the fleet.nix they read are master's. One behind it runs the doctor its
# own flake.lock pins, which can pass what master's fails, so it fails, in
# every section's run. Commits of its own on top (a branch that's about to
# be a pull request) are said, not refused; uncommitted changes aren't
# looked at.
checkout_current() {
  local tip behind ahead branch
  git fetch -q origin +refs/heads/master:refs/remotes/origin/master || {
    echo "couldn't fetch origin's master, so whether this checkout is current is unknown"
    return 2
  }
  tip=$(git rev-parse --short=12 origin/master) &&
    behind=$(git rev-list --count HEAD..origin/master) &&
    ahead=$(git rev-list --count origin/master..HEAD) || return 2
  if [ "$behind" != 0 ]; then
    echo "the checkout lacks $behind of master's commits (HEAD $(git rev-parse --short=12 HEAD), master's tip $tip): this run's checks and fleet.nix are older than master's"
    branch=$(git symbolic-ref -q --short HEAD || true)
    if [ "$ahead" != 0 ]; then
      echo "fix: git pull --rebase origin master, then run it again"
    elif [ "$branch" = master ]; then
      echo "fix: git pull --ff-only, then run it again"
    else
      echo "fix: git switch master && git pull --ff-only, then run it again"
    fi
    return 1
  fi
  if [ "$ahead" = 0 ]; then
    echo "at master's tip $tip"
  else
    echo "master's tip $tip, with $ahead commit$([ "$ahead" = 1 ] || echo s) of its own on top"
    echo "note: those aren't on master, so no host runs them yet"
  fi
}

check current "the checkout has master's tip, so these are master's checks" checkout_current

some_installed() {
  [ "${#installed[@]}" -gt 0 ] || {
    echo "no host is installed (host.json): the doctor checks a running fleet"
    echo "note: until a host is installed, \`fleet install\`'s gate is the one that applies"
    return 1
  }
  echo "${#installed[@]} installed: ${installed[*]}"
}

check installed "the fleet has installed hosts to check" some_installed
if on repo; then
  check origin "the checkout's origin is fleet.nix's repository" origin_is_fleet
  check evaluates "every host's system evaluates" evaluates
  check placeholders "no REPLACE left where it blocks (fleet.nix, installed hosts)" no_placeholders
  check sops-config ".sops.yaml is what fleet.nix and host.json give" built_check sops-config
  check secrets-files "each secrets file's recipients and keys (without decrypting)" built_check secrets
  check secrets-plaintext "no real value in an unencrypted secrets.yaml" built_check secrets-plaintext
  check workflows "the generated workflows are fleet.nix's and in step with nixos-modules" built_check workflows
  check agents "AGENTS.md carries nixos-modules' block" built_check agents
fi

# ---------------------------------------------------------------- secrets

# decrypted <file> <key>: the value, for a comparison in a pipe; never
# printed by a caller.
decrypted() {
  sops decrypt --extract "[\"$2\"]" "$1" 2>/dev/null
}

admin_webhook() {
  local env=$1 file=clusters/$1/secrets.yaml url name want
  want=$(jq -er --arg e "$env" '.webhooks.admin[$e]' "$FLEET_FLEET") || return 2
  encrypted "$file" || {
    echo "$file isn't encrypted"
    echo "fix: fleet secrets webhook $env"
    return 1
  }
  url=$(decrypted "$file" admin-webhook) || {
    echo "couldn't decrypt admin-webhook from $file (your PGP key, or the key is missing)"
    return 2
  }
  discord_webhook_form "$url" || {
    echo "admin-webhook isn't a plain Discord webhook URL (a /slack suffix, another host, or a placeholder)"
    echo "fix: fleet secrets webhook $env"
    return 1
  }
  name=$(discord_webhook_name "$url") || return 2
  [ "$name" = "$want" ] || {
    echo "Discord calls it \"$name\""
    echo "fix: rename it in Discord to \"$want\""
    return 1
  }
  echo "Discord has it, named \"$name\""
}

# secrets_values <file> <fix> <key>...: the keys the file must hold, each
# there and none a placeholder (lib.sh's placeholder_values, decrypted with
# your key).
secrets_values() {
  local file=$1 fix=$2 k status=0 found missing=()
  shift 2
  encrypted "$file" || {
    echo "$file isn't encrypted"
    echo "fix: $fix"
    return 1
  }
  for k in "$@"; do
    yq -e "has(\"$k\")" "$file" >/dev/null 2>&1 || missing+=("$k")
  done
  found=$(placeholder_values "$file" "$@") || status=$?
  [ "$status" != 2 ] || {
    echo "couldn't decrypt $file (your key, or the file)"
    return 2
  }
  if [ "${#missing[@]}" -gt 0 ] || [ "$status" = 1 ]; then
    [ "${#missing[@]}" = 0 ] || echo "$file has no ${missing[*]}"
    [ "$status" != 1 ] || echo "$file: $(paste -sd ' ' <<<"$found") hold a placeholder (empty, REPLACE or PENDING)"
    echo "fix: $fix"
    return 1
  fi
  echo "$file: $# keys, each a real value: $*"
}

host_secrets() {
  local cfg=$1 host keys=()
  host=$(host_json "$cfg") || return 2
  read_lines keys jq -r '.secrets.host[]?' <<<"$host" || return 2
  [ "${#keys[@]}" -gt 0 ] || {
    echo "$cfg reads nothing from its own file"
    return 0
  }
  secrets_values "$(host_dir "$host")/secrets.yaml" "fleet secrets host $cfg" "${keys[@]}"
}

# cluster_secrets <env>: the environment's file holds every key its
# installed hosts read from it, none a placeholder.
cluster_secrets() {
  local env=$1 keys=()
  # shellcheck disable=SC2016 # jq's variables
  read_lines keys jq -r --arg e "$env" '[.[] | select(.env == $e and .installed) | .secrets.cluster[]?] | unique | .[]' "$FLEET_INVENTORY" || return 2
  secrets_values "clusters/$env/secrets.yaml" "fleet secrets set $env <key> (fleet secrets webhook $env for admin-webhook)" "${keys[@]}"
}

if on secrets; then
  for env in "${envs[@]}"; do
    # Environments with an installed host that reads the webhook from there.
    if jq -e --arg e "$env" '[.[] | select(.env == $e and .installed and ((.secrets.cluster // []) | index("admin-webhook")))] | length > 0' "$FLEET_INVENTORY" >/dev/null; then
      check "admin-webhook-$env" "$env's admin webhook decrypts, is plain Discord, and Discord names it as the fleet's convention says" admin_webhook "$env"
    fi
  done
  for env in "${envs[@]}"; do
    # Environments whose installed hosts read something from their file.
    if jq -e --arg e "$env" '[.[] | select(.env == $e and .installed) | .secrets.cluster[]?] | length > 0' "$FLEET_INVENTORY" >/dev/null; then
      check "secrets-$env" "$env's own secrets decrypt to real values" cluster_secrets "$env"
    fi
  done
  for cfg in "${installed[@]}"; do
    check "secrets-$cfg" "$cfg's own secrets decrypt to real values" host_secrets "$cfg"
  done
fi

# ---------------------------------------------------------------- github

repo_settings() {
  local r
  r=$(gh_json "repos/$repo") || return 2
  jq -e '.private == true' <<<"$r" >/dev/null || {
    echo "$repo is public: every host's configuration and its people are readable by anyone"
    return 1
  }
  jq -e '.allow_forking == false' <<<"$r" >/dev/null || {
    echo "forking is allowed: a fork's pull request runs anyone's code on the shared runners"
    echo "fix: Settings, General: turn off Allow forking"
    return 1
  }
  echo "private, forking off"
}

ci_webhook_secret() {
  local s
  s=$(gh_json "repos/$repo/actions/secrets") || {
    echo "fix: this needs admin on $repo"
    return 2
  }
  jq -e 'any(.secrets[]; .name == "CI_WEBHOOK")' <<<"$s" >/dev/null || {
    echo "no CI_WEBHOOK secret: refresh-keys and the promoter's applying runs fail without it"
    echo "fix: fleet secrets ci-webhook"
    return 1
  }
  if jq -e 'any(.secrets[]; .name == "KEYS_WEBHOOK")' <<<"$s" >/dev/null; then
    echo "KEYS_WEBHOOK, CI_WEBHOOK's old name, is still set"
    echo "fix: delete KEYS_WEBHOOK once CI_WEBHOOK holds the same webhook"
    return 1
  fi
  echo "CI_WEBHOOK is set (its value can't be read back; fleet secrets ci-webhook checked it when set)"
}

# no_actions_secrets: for a fleet whose branches move from outside GitHub
# Actions (ci.writer "external"), the repository holds no Actions secret.
# No workflow there may read one, and one left there is readable by any
# workflow a writer pushes.
no_actions_secrets() {
  local s n
  s=$(gh_json "repos/$repo/actions/secrets") || {
    echo "fix: this needs admin on $repo"
    return 2
  }
  # A list, or it's no answer: an empty count from a missing list isn't none.
  n=$(jq -e '.secrets | arrays | length' <<<"$s") || {
    echo "GitHub's answer has no list of secrets"
    return 2
  }
  [ "$n" = 0 ] || {
    echo "Actions secrets on $repo ($n): $(jq -r '[.secrets[].name] | join(", ")' <<<"$s")"
    echo "fix: delete them (gh secret delete <name> -R $repo): with fleet.nix ci.writer \"external\" no workflow may read one"
    return 1
  }
  echo "no Actions secret: fleet.nix ci.writer is \"external\", and no workflow may read one"
}

deploy_keys() {
  local keys cfg missing=() n=0
  keys=$(gh_json "repos/$repo/keys") || {
    echo "fix: this needs admin on $repo"
    return 2
  }
  if jq -e 'any(.[]; .read_only != true)' <<<"$keys" >/dev/null; then
    echo "deploy keys with write access: $(jq -r '[.[] | select(.read_only != true) | .title] | join(", ")' <<<"$keys")"
    echo "fix: a host's key is read-only; delete these"
    return 1
  fi
  for cfg in "${installed[@]}"; do
    if jq -e --arg t "comin $cfg" 'any(.[]; .title == $t)' <<<"$keys" >/dev/null; then n=$((n + 1)); else missing+=("$cfg"); fi
  done
  [ "${#missing[@]}" = 0 ] || {
    echo "no read-only deploy key \"comin <config>\" for: ${missing[*]}"
    echo "fix: fleet secrets deploy-key <config> (or rename the key on GitHub to the convention)"
    return 1
  }
  echo "$n installed hosts each have a read-only key \"comin <config>\"; $(jq length <<<"$keys") keys in all, none writable"
}

# ssh_user: who --live logs in to hosts as.
ssh_user() {
  echo "${FLEET_SSH_USER:-$(gh api user --jq '.login | ascii_downcase' 2>/dev/null || echo "$USER")}"
}

# deploy_key_matches <config>: GitHub's "comin <config>" is the key the host
# holds: the one in its secrets.yaml (deployKey sops), or, with deployKey
# file, the one on the host, read over SSH, so it's a --live check then.
deploy_key_matches() {
  local cfg=$1 host keys pub where address file
  host=$(host_json "$cfg") || return 2
  keys=$(gh_json "repos/$repo/keys") || {
    echo "fix: this needs admin on $repo"
    return 2
  }
  if [ "$(field "$host" .deployKey)" = sops ]; then
    where="its secrets.yaml"
    pub=$(decrypted "$(host_dir "$host")/secrets.yaml" comin-deploy-key | ssh-keygen -y -f /dev/stdin 2>/dev/null | cut -d' ' -f1,2) || true
  else
    file=$(field "$host" .deployKeyFile) || return 2
    address=$(field "$host" .address) || {
      echo "host.json has no address to read $file from"
      return 2
    }
    where="$file on the host"
    pub=$(FLEET_SSH_TIMEOUT=60 ssh_to "$(ssh_user)@$address" "sudo -n ssh-keygen -y -f $(printf %q "$file")" | cut -d' ' -f1,2) || true
  fi
  [ -n "$pub" ] || {
    echo "couldn't derive the public key from $where"
    return 2
  }
  jq -e --arg t "comin $cfg" --arg k "$pub" 'any(.[]; .title == $t and .read_only == true and (.key | startswith($k)))' <<<"$keys" >/dev/null || {
    echo "GitHub has no read-only \"comin $cfg\" with the key in $where"
    if [ "$(field "$host" .deployKey)" = sops ]; then
      echo "fix: fleet secrets deploy-key $cfg after deleting the stale one on GitHub"
    else
      echo "fix: on GitHub, delete the host's key under any other title and add its public key (ssh-keygen -y -f $file on the host) as \"comin $cfg\", read-only"
    fi
    return 1
  }
  echo "GitHub's read-only \"comin $cfg\" is the key in $where"
}

deploy_branches() {
  local cfg branch n=0 problems=()
  git fetch -q origin "+refs/heads/master:refs/remotes/origin/master" || {
    echo "couldn't fetch master"
    return 2
  }
  for cfg in "${installed[@]}"; do
    branch=$(host_json "$cfg" | jq -er .deployBranch) || return 2
    if ! git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null; then
      problems+=("$cfg: no branch $branch on origin")
    elif ! git merge-base --is-ancestor "origin/$branch" origin/master; then
      problems+=("$cfg: $branch has commits master doesn't")
    else
      n=$((n + 1))
    fi
  done
  [ "${#problems[@]}" = 0 ] || {
    printf '%s\n' "${problems[@]}"
    echo "fix: a host's branch is created at install (fleet install) and only fast-forwards from master"
    return 1
  }
  echo "$n deploy branches exist and are on master"
}

if on github; then
  check repo-settings "$repo is private and can't be forked" repo_settings
  if [ "$writer" = external ]; then
    check actions-secrets "the repository holds no Actions secret" no_actions_secrets
  else
    check ci-webhook "the CI_WEBHOOK Actions secret is set" ci_webhook_secret
  fi
  check deploy-keys "each installed host has its read-only deploy key, and no key can write" deploy_keys
  # A host whose key is a file on it is compared in --live, over SSH.
  for cfg in "${installed[@]}"; do
    [ "$(host_json "$cfg" | jq -r .deployKey)" = sops ] || continue
    check "deploy-key-$cfg" "GitHub's deploy key is the one $cfg holds" deploy_key_matches "$cfg"
  done
  check deploy-branches "each installed host's deploy branch exists and is on master" deploy_branches
fi

# ---------------------------------------------------------------- external

# external <index>: fleet.nix's externalChecks[index], run with the inventory
# and the installed hosts. Its exit status is the gate's: 0 pass, 1 a
# problem, 2 couldn't read.
external() {
  local spec words=() status=0
  spec=$(jq -c ".externalChecks[$1]" "$FLEET_FLEET") || return 2
  read_lines words jq -r '.command[]' <<<"$spec" || return 2
  "${words[@]}" "$FLEET_INVENTORY" "${installed[*]}" || status=$?
  return "$status"
}

if on external; then
  n=$(jq '.externalChecks | length' "$FLEET_FLEET") || die "couldn't read fleet.nix externalChecks"
  [ "$n" != 0 ] || check external "the systems outside this repository the fleet relies on" no_external_checks
  for i in $(seq 0 $((n - 1))); do
    check "$(jq -r ".externalChecks[$i].name" "$FLEET_FLEET")" "$(jq -r ".externalChecks[$i].description" "$FLEET_FLEET")" external "$i"
  done
fi

# ---------------------------------------------------------------- live

live_host() {
  local cfg=$1 host address user out deployed branch
  host=$(host_json "$cfg") || return 2
  address=$(field "$host" .address) || {
    echo "host.json has no address"
    return 2
  }
  user=$(ssh_user)
  out=$(FLEET_SSH_TIMEOUT=60 ssh_to "$user@$address" \
    'sudo -n cat /var/lib/nixhost-deploy/deployed.json; echo ---; sudo -n cat /run/nixhost/checks/status.json; echo ---; systemctl is-active comin') || {
    echo "couldn't read the host over SSH as $user@$address"
    return 2
  }
  deployed=$(awk '/^---$/ { exit } { print }' <<<"$out" | jq -er '.sha | select(length == 40)') || {
    echo "deployed.json has no commit (.sha)"
    return 2
  }
  branch=$(field "$host" .deployBranch)
  git fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" || return 2
  [ "$(git rev-parse "origin/$branch")" = "$deployed" ] || {
    echo "it runs $deployed, its branch $branch is at $(git rev-parse --short "origin/$branch")"
    echo "note: comin polls every minute; a gap that stays is a failed deploy (journalctl -u comin)"
    return 1
  }
  awk 'f == 1 { print } /^---$/ { f++ }' <<<"$out" | sed '/^---$/,$d' | jq -e '.health == "ok"' >/dev/null || {
    echo "its health checks don't all pass, or status.json couldn't be read: sudo cat /run/nixhost/checks/status.json on the host"
    return 1
  }
  [ "$(tail -n 1 <<<"$out")" = active ] || {
    echo "comin isn't active"
    return 1
  }
  echo "runs $branch's tip ${deployed:0:12}, health checks pass, comin active"
}

if on live; then
  require_some "installed hosts to check live" "${#installed[@]}"
  for cfg in "${installed[@]}"; do
    check "live-$cfg" "$cfg runs its deploy branch's tip and its health checks pass" live_host "$cfg"
    [ "$(host_json "$cfg" | jq -r .deployKey)" != file ] ||
      check "deploy-key-$cfg" "GitHub's deploy key is the one $cfg holds" deploy_key_matches "$cfg"
  done
fi

gate_end
status=$?
[ "$status" = 0 ] || exit 1
missing=()
for s in "${all_sections[@]}"; do on "$s" || missing+=("$s"); done
if [ "$partial" = 1 ] && [ "${#missing[@]}" -gt 0 ]; then
  echo "PARTIAL PASS: these sections didn't run: ${missing[*]}. That isn't a doctor pass."
  exit 3
fi
exit 0
