# fleet secrets: puts each secret where its host reads it, without a
# plaintext value on disk, on a command line or in the terminal. Values a
# person holds are typed at a hidden prompt; deploy keys are made fresh.
# Every write to GitHub asks for a person's go (lib.sh's confirm).
#
#   fleet secrets webhook <env>        the environment's admin Discord webhook into
#                                      clusters/<env>/secrets.yaml (admin-webhook)
#   fleet secrets ci-webhook           the CI Discord webhook as the repository's
#                                      CI_WEBHOOK Actions secret
#   fleet secrets deploy-key <config>  a new read-only deploy key "comin <config>" on
#                                      GitHub, its private half for the host
#   fleet secrets set <config|env> <key>
#                                      any other value, typed at a hidden prompt, into
#                                      the host's or the environment's secrets.yaml
#   fleet secrets host <config>        each secret the host reads that its file lacks,
#                                      or holds only a placeholder for
#   fleet secrets updatekeys           re-encrypt every secrets file to the recipients
#                                      .sops.yaml names now
#
# Both webhooks are checked before they're stored: the plain Discord form
# (no /slack suffix), and the name Discord has for each, read with a GET
# that posts nothing, against fleet.nix's webhooks.ci and webhooks.admin.
# Needs sops and a key that can decrypt (an admin's PGP key), and gh with
# admin on the repository for ci-webhook and deploy-key.
set -euo pipefail
fleet_root

# prompt <what>: a value typed by a person, hidden, on stdout.
prompt() {
  local value
  [ -t 0 ] || [ -r /dev/tty ] || die "$1 has to be typed by a person at a terminal"
  read -rsp "$1 (not shown): " value </dev/tty
  echo >/dev/tty
  [ -n "$value" ] || die "nothing typed: nothing stored"
  printf '%s' "$value"
}

# sops_put <file> <key>: the value on stdin into the file, encrypted by
# .sops.yaml's rule for it. A file that's still a placeholder becomes an
# encrypted one holding this key; `fleet doctor` lists what's missing.
sops_put() {
  local file=$1 key=$2 value
  # Keeps a trailing newline (a private key file has one).
  value=$(
    cat
    echo x
  )
  value=${value%x}
  if encrypted "$file"; then
    printf '%s' "$value" | jq -Rs . | sops set --value-stdin "$file" "[\"$key\"]"
  else
    printf '%s' "$value" | jq -Rs --arg k "$key" '{($k): .}' |
      sops encrypt --filename-override "$file" --input-type json --output-type yaml /dev/stdin >"$file.tmp"
    mv "$file.tmp" "$file"
  fi
  echo "$file: $key set"
}

# has_key <file> <key>: the encrypted file holds the key (names are plain
# text in sops YAML, so this decrypts nothing).
has_key() {
  encrypted "$1" && yq -e "has(\"$2\")" "$1" >/dev/null 2>&1
}

webhook_checked() {
  local url=$1 want=$2 name
  discord_webhook_form "$url" ||
    die "that isn't a plain Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>, without /slack)"
  name=$(discord_webhook_name "$url") || exit 1
  [ "$name" = "$want" ] ||
    die "Discord calls this webhook \"$name\"; fleet.nix wants \"$want\". Rename it in Discord (channel settings, Integrations, Webhooks), then run this again."
  echo "Discord has the webhook, named \"$name\""
}

# host_ready <config>: sets host and dir, once the host has a key its
# secrets can be encrypted to.
host_ready() {
  host=$(host_json "$1") || exit 1
  dir=$(host_dir "$host")
  [ "$(field "$host" '.ageRecipient // "none"')" != none ] ||
    die "$1 has no age recipient in host.json: \`fleet new-host\` makes its key first"
  grep -q -- "$(field "$host" .ageRecipient)" .sops.yaml || die ".sops.yaml doesn't list $1's key: fleet sops-config"
}

cmd=${1:-}
shift || true
fleet_load
repo=$(jq -er .repository "$FLEET_FLEET")

case "$cmd" in
webhook)
  env=${1:?usage: fleet secrets webhook <env>}
  jq -e --arg e "$env" '.environments[] | select(.name == $e and .enable)' "$FLEET_FLEET" >/dev/null ||
    die "$env isn't an enabled environment in fleet.nix"
  want=$(jq -er --arg e "$env" '.webhooks.admin[$e]' "$FLEET_FLEET")
  echo "$env's admin webhook: a Discord webhook named \"$want\", used for nothing else."
  url=$(prompt "Its URL")
  webhook_checked "$url" "$want"
  printf '%s' "$url" | sops_put "clusters/$env/secrets.yaml" admin-webhook
  unset url
  echo "Hosts read it at their next notice once a deploy carries it."
  ;;

ci-webhook)
  want=$(jq -er '.webhooks.ci' "$FLEET_FLEET")
  echo "The CI webhook: a Discord webhook named \"$want\", used for nothing else, never on a host."
  url=$(prompt "Its URL")
  webhook_checked "$url" "$want"
  confirm "$(confirm_token ci-webhook "$repo")" "Set the Actions secret CI_WEBHOOK on $repo to the \"$want\" webhook."
  printf '%s' "$url" | gh secret set CI_WEBHOOK -R "$repo"
  unset url
  echo "$repo: CI_WEBHOOK set."
  ;;

deploy-key)
  cfg=${1:?usage: fleet secrets deploy-key <config>}
  host_ready "$cfg"
  title="comin $cfg"
  keys=$(gh_json "repos/$repo/keys") || die "couldn't list $repo's deploy keys (it needs admin on the repository): nothing done"
  if jq -e --arg t "$title" 'any(.[]; .title == $t)' <<<"$keys" >/dev/null; then
    die "$repo has a deploy key \"$title\" already. Delete it on GitHub first if it's being replaced."
  fi
  work=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/deploy-key.XXXXXX")
  chmod 0700 "$work"
  trap 'rm -rf "$work"' EXIT
  ssh-keygen -q -t ed25519 -N "" -C "$title" -f "$work/key"
  confirm "$(confirm_token deploy-key "$repo" "$cfg" "$(cut -d' ' -f2 "$work/key.pub")")" \
    "Add a read-only deploy key \"$title\" to $repo (fingerprint $(ssh-keygen -lf "$work/key.pub" | cut -d' ' -f2))."
  gh repo deploy-key add "$work/key.pub" --title "$title" -R "$repo"
  if [ "$(field "$host" .deployKey)" = sops ]; then
    sops_put "$dir/secrets.yaml" comin-deploy-key <"$work/key"
  else
    dest=install-files/$cfg$(field "$host" .deployKeyFile)
    install -D -m 0400 "$work/key" "$dest"
    chmod 0700 "$(dirname "$dest")"
    echo "$dest: written (gitignored); nixos-anywhere copies it at install"
  fi
  ;;

set)
  target=${1:?usage: fleet secrets set <config|env> <key>}
  key=${2:?usage: fleet secrets set <config|env> <key>}
  [[ $key =~ ^[A-Za-z0-9_-]+$ ]] || die "$key: a key is letters, digits, - and _"
  if jq -e --arg e "$target" '.environments[] | select(.name == $e and .enable)' "$FLEET_FLEET" >/dev/null; then
    file=clusters/$target/secrets.yaml
  else
    host_ready "$target"
    file=$dir/secrets.yaml
  fi
  value=$(prompt "$key for $target")
  printf '%s' "$value" | sops_put "$file" "$key"
  unset value
  ;;

host)
  cfg=${1:?usage: fleet secrets host <config>}
  host_ready "$cfg"
  file=$dir/secrets.yaml
  missing=()
  if [ "$(field "$host" .deployKey)" = file ]; then
    [ -s "install-files/$cfg$(field "$host" .deployKeyFile)" ] || missing+=(deploy-key)
  fi
  keys=()
  read_lines keys jq -r '.secrets.host[]?' <<<"$host" || die "couldn't read $cfg's secrets from the inventory"
  # A key that holds a placeholder (empty, REPLACE, PENDING) is as good as
  # missing: fleet install and fleet doctor refuse it.
  placeholders=""
  if encrypted "$file"; then
    status=0
    placeholders=$(placeholder_values "$file" "${keys[@]}") || status=$?
    [ "$status" != 2 ] || die "couldn't decrypt $file to see which values are placeholders (your key?)"
  fi
  for k in "${keys[@]}"; do
    if has_key "$file" "$k" && ! grep -qxF -- "$k" <<<"$placeholders"; then continue; fi
    if [ "$k" = comin-deploy-key ]; then missing+=(deploy-key); else missing+=("set:$k"); fi
  done
  if [ "${#missing[@]}" = 0 ]; then
    echo "$cfg has every secret it reads from its own file: ${keys[*]}"
    exit 0
  fi
  echo "$cfg lacks, or holds a placeholder for: ${missing[*]#set:}"
  for m in "${missing[@]}"; do
    case "$m" in
    deploy-key)
      say "deploy key"
      fleet-secrets deploy-key "$cfg"
      ;;
    set:*)
      say "${m#set:}"
      fleet-secrets set "$cfg" "${m#set:}"
      ;;
    esac
  done
  ;;

updatekeys)
  all=()
  read_lines all git ls-files 'clusters/*secrets.yaml' || die "couldn't list the secrets files"
  files=()
  for f in "${all[@]}"; do encrypted "$f" && files+=("$f"); done
  require_some "encrypted secrets files" "${#files[@]}"
  for f in "${files[@]}"; do
    sops updatekeys -y "$f"
  done
  echo "${#files[@]} files re-encrypted to .sops.yaml's recipients"
  ;;

*)
  echo "usage: fleet secrets webhook <env> | ci-webhook | deploy-key <config> | set <config|env> <key> | host <config> | updatekeys" >&2
  exit 2
  ;;
esac
