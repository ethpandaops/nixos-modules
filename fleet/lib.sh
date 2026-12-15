# Shared by the `fleet` commands, each of which is this file, gate.sh and
# its own script, in that order (fleet/default.nix). They run in a fleet
# repository: a git checkout with fleet.nix at its root (lib.mkFleet).
# shellcheck shell=bash
#
# The rule every script here keeps (fleet/README.md, Checks that pass
# without running): what can't be read
# fails, loudly. A command whose output is the evidence has its exit status
# checked before its output is believed; a loop over things to check counts
# them first and fails on none; nothing that went unchecked is reported as
# fine.
#
# Exit statuses of the scripts that change something:
#   0  done, or nothing to do
#   1  failed or stopped part way: the output says where and what next
#   2  refused before changing anything: usage, a dirty checkout, a precondition
#   3  waiting on something else: a pull request to merge, another run
#   4  needs a person's go (FLEET_CONFIRM, below)

# nix develop exports the dev shell derivation's attributes (out, name,
# system, shell and the rest, lower case), and so does a nix build of the
# checks that run these scripts. A variable a script then assigns under one
# of those names goes into every command's environment, and one holding more
# than 128 KiB (the kernel's limit on one environment string) fails every
# command after it with "Argument list too long". So they're unexported;
# proxy variables stay. (nixpkgs' bash has no compgen, so names come from
# env.)
if [ -n "${IN_NIX_SHELL:-}${NIX_BUILD_TOP:-}" ]; then
  while IFS= read -r -d '' v; do
    v=${v%%=*}
    case "$v" in
    *_proxy) ;;
    [[:lower:]_]*) export -n "${v?}" ;;
    esac
  done < <(env -0)
  unset v
fi

say() {
  printf '\n== %s\n' "$*"
}

die() {
  echo "$*" >&2
  exit 1
}

# fleet_root: into the root of the fleet repository the command runs in.
fleet_root() {
  local top
  top=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this inside a fleet repository: a git checkout with fleet.nix at its root"
  cd "$top" || die "can't enter $top"
  [ -f fleet.nix ] || die "$top has no fleet.nix: run this inside a fleet repository"
}

# fleet_load: evaluates the flake's build-free views once into files,
# FLEET_FLEET (nix eval .#fleet) and FLEET_INVENTORY (.#inventory), unless
# they're set already (as the tests set them). Call it in the script, not in
# $( ), so the variables stay. A failed evaluation stops the script.
fleet_load() {
  if [ -z "${FLEET_FLEET:-}" ]; then
    FLEET_FLEET=$(mktemp)
    nix eval --json .#fleet >"$FLEET_FLEET" || die "nix eval .#fleet failed: the fleet doesn't evaluate"
  fi
  if [ -z "${FLEET_INVENTORY:-}" ]; then
    FLEET_INVENTORY=$(mktemp)
    nix eval --json .#inventory >"$FLEET_INVENTORY" || die "nix eval .#inventory failed: the fleet doesn't evaluate"
  fi
  export FLEET_FLEET FLEET_INVENTORY
}

# repo_name: the repository's name part (fleet.nix repository).
repo_name() {
  jq -er '.repoName' "${FLEET_FLEET:?call fleet_load first}"
}

# host_json <config>: one host's inventory entry; fails for a host the
# fleet doesn't have.
host_json() {
  jq -e --arg h "$1" '.[$h]' "${FLEET_INVENTORY:?call fleet_load first}" || {
    echo "no host $1 in this fleet (nix eval .#inventory)" >&2
    return 1
  }
}

# hosts_list [jq filter]: the configuration names whose inventory entry the
# filter selects, one a line, sorted. An empty selection prints nothing and
# is the caller's to judge (require_some); a filter or file jq can't read
# fails.
hosts_list() {
  jq -r "[to_entries[] | select(.value | ${1:-.}) | .key] | sort | .[]" "${FLEET_INVENTORY:?call fleet_load first}"
}

# field <json> <jq path>: one value, failing when it's null or missing.
field() {
  jq -er "$2" <<<"$1"
}

host_dir() {
  echo "clusters/$(field "$1" .env)/hosts/$(field "$1" .name)"
}

# require_some <what> <count>: a list about to be checked or acted on has
# something in it. An empty list is how a check passes without checking.
require_some() {
  [ "$2" -gt 0 ] || die "nothing to check: no $1. That's a failure, not a pass."
}

# no_external_checks: the gate check that stands in for fleet.nix's
# externalChecks when it lists none. A fleet whose hosts ship logs or
# metrics or join a tailnet relies on users and keys outside this
# repository, and with nothing checking them a host would install and then
# fail to report without a word, so that's unread (2), not a pass.
no_external_checks() {
  # jq -e: 0 true, 1 false, anything else couldn't read.
  local status=0
  jq -e '.logs != null or .tailnet != null or (.metrics // {}) != {}' "${FLEET_FLEET:?call fleet_load first}" >/dev/null || status=$?
  case "$status" in
  0)
    echo "fleet.nix sends logs or metrics or joins a tailnet, and no externalChecks entry confirms the other side has each host's user and key: add one"
    return 2
    ;;
  1) echo "fleet.nix lists no external checks, and its hosts report nowhere outside it (logs and tailnet are null, metrics empty)" ;;
  *)
    echo "couldn't read fleet.nix's logs, metrics and tailnet"
    return 2
    ;;
  esac
}

# Every ssh, scp and nix copy: nothing prompts, a dead connection ends
# within a minute, and each call has a deadline, FLEET_SSH_TIMEOUT seconds
# (600).
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

# bounded <command...>: runs it with the deadline, and says so when it's
# hit (exit 124). It stays in the terminal's process group: a command moved
# out of it is stopped by the kernel the moment it touches the terminal.
bounded() {
  local secs=${FLEET_SSH_TIMEOUT:-600} status=0
  timeout --foreground -k 10 "$secs" "$@" || status=$?
  if [ "$status" = 124 ] || [ "$status" = 137 ]; then
    echo "[timeout ${1##*/}] ${secs}s: gave up on $1 ${*: -1}" >&2
    return 124
  fi
  return "$status"
}

# ssh_to <ssh arguments...>: ssh with SSH_OPTS and the deadline. Its stdin
# is /dev/null unless the caller pipes something in: ssh reads its stdin
# even when the remote command doesn't, and inside a `while read` loop it
# eats the rest of the list, so only the first item is ever checked.
ssh_to() {
  if [ -t 0 ] || [ "${FLEET_SSH_STDIN:-}" != pipe ]; then
    bounded ssh "${SSH_OPTS[@]}" "$@" </dev/null
  else
    bounded ssh "${SSH_OPTS[@]}" "$@"
  fi
}

# ssh_pipe <ssh arguments...>: ssh_to, with the caller's stdin as the
# remote command's input (a script for `bash -s`).
ssh_pipe() {
  FLEET_SSH_STDIN=pipe ssh_to "$@"
}

# wait_for <id> <seconds> <command...>: runs the command every
# FLEET_WAIT_INTERVAL seconds (15) until it succeeds or <seconds> pass,
# printing its last line when it changes and at least every minute:
#   [wait <id>] <elapsed>s/<limit>s <what it sees>
#   [ok <id>] <elapsed>s <what it saw>
#   [timeout <id>] <elapsed>s/<limit>s <what it saw last>
# Returns 0, or 124 at the deadline (what it waited for may still happen).
wait_for() {
  local id=$1 limit=$2 interval=${FLEET_WAIT_INTERVAL:-15} start elapsed out last="" said=-60
  shift 2
  start=$(date +%s)
  while true; do
    if out=$("$@" 2>&1); then
      echo "[ok $id] $(($(date +%s) - start))s $(tail -n 1 <<<"$out")"
      return 0
    fi
    out=$(tail -n 1 <<<"$out")
    elapsed=$(($(date +%s) - start))
    if [ "$elapsed" -ge "$limit" ]; then
      echo "[timeout $id] ${elapsed}s/${limit}s ${out:-no output}" >&2
      return 124
    fi
    if [ "$out" != "$last" ] || [ $((elapsed - said)) -ge 60 ]; then
      echo "[wait $id] ${elapsed}s/${limit}s ${out:-no output}"
      last=$out
      said=$elapsed
    fi
    sleep "$interval"
  done
}

# gh_json <gh api arguments...>: the response, only when gh exits 0 and the
# response parses as JSON. On an HTTP error gh still prints the error body
# to stdout, --jq or not, so its output is never evidence on its own.
gh_json() {
  local out
  out=$(gh api "$@") || {
    echo "gh api $1 failed: $(head -c 300 <<<"$out")" >&2
    return 1
  }
  jq -e . <<<"$out" >/dev/null 2>&1 || {
    echo "gh api $1 didn't return JSON: $(head -c 300 <<<"$out")" >&2
    return 1
  }
  printf '%s\n' "$out"
}

# confirm_token <word>...: what a person's go for a write is bound to. The
# words name the write (the host, the commit, the target), so a go given
# for one doesn't carry over to another.
confirm_token() {
  printf '%s-%s\n' "$1" "$(printf '%s\n' "$@" | sha256sum | cut -c1-6)"
}

# confirm <token> <what>: a person's go for <what>, before a write outside
# this checkout (GitHub, another repository, a host). From a terminal, typing the
# token; otherwise FLEET_CONFIRM holding it (space-separated, for a run with
# several writes). Without it, exits 4 with the token for the person whose
# go it needs. Agents never set FLEET_CONFIRM themselves (AGENTS.md).
confirm() {
  local token=$1 what=$2 answer
  case " ${FLEET_CONFIRM:-} " in *" $token "*)
    echo "go given (FLEET_CONFIRM $token): $what"
    return 0
    ;;
  esac
  if [ -z "${FLEET_CONFIRM:-}" ] && [ -t 0 ]; then
    printf '%s\nType %s to go on: ' "$what" "$token" >/dev/tty
    read -r answer </dev/tty
    if [ "$answer" = "$token" ]; then
      echo "go given: $what"
      return 0
    fi
    echo "no go: nothing more is done" >&2
    exit 2
  fi
  echo "NEEDS A PERSON'S GO: $what"
  echo "A person who agrees runs it again with FLEET_CONFIRM=$token"
  exit 4
}

# run <command...>: runs it with APPLY=1, prints it otherwise.
run() {
  if [ "${APPLY:-0}" = 1 ]; then
    printf '+ %s\n' "$*"
    "$@"
  else
    printf 'would run: %s\n' "$*"
  fi
}

# timestamps: stdin to stdout, each line prefixed with the UTC time.
timestamps() {
  local line
  export TZ=UTC
  while IFS= read -r line || [ -n "$line" ]; do
    printf '%(%H:%M:%S)TZ %s\n' -1 "$line"
  done
}

# redact: stdin to stdout with what looks like a secret replaced: private
# key blocks, age secret keys, Discord webhook tokens, and the value of any
# key or flag named like a token, secret, password or private key. Records
# go through it before they're pushed.
redact() {
  sed -E \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/c\[redacted private key]' \
    -e 's/(AGE-SECRET-KEY-)[0-9A-Z]+/\1[redacted]/g' \
    -e 's#(discord(app)?\.com/api/webhooks/[0-9]+/)[A-Za-z0-9_-]+#\1[redacted]#g' \
    -e 's/((^|[^a-z])(token|authkey|auth-key|secret|password|passwd|private[-_ ]?key|deploy[-_ ]?key)["]?[ ]*[:=][ ]*)[^ ,]+/\1[redacted]/Ig' \
    -e 's/(--(token|auth-key|authkey|password)[= ])[^ ]+/\1[redacted]/g'
}

# discord_webhook_form <url>: the plain Discord webhook form,
# https://discord.com/api/webhooks/<id>/<token>, and nothing else: no /slack
# suffix (the fleet's webhooks are plain), no query, no other host.
discord_webhook_form() {
  [[ $1 =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]{15,22}/[A-Za-z0-9_-]{40,100}$ ]]
}

# discord_webhook_name <url>: the webhook's name as Discord has it, read
# with a GET, which posts nothing. Fails when Discord doesn't answer with
# the webhook (deleted, a typo, no network).
discord_webhook_name() {
  local out
  out=$(printf 'url = "%s"\n' "$1" | curl -fsS --max-time 20 --config -) || {
    echo "Discord didn't return the webhook (deleted, mistyped, or no network)" >&2
    return 1
  }
  jq -er '.name | select(type == "string" and length > 0)' <<<"$out" || {
    echo "Discord's answer has no webhook name" >&2
    return 1
  }
}

# lock_take <name>: one run of a script for a host at a time, on this
# machine (logs/<name>.lock). Exits 3 while a live run holds it; takes over
# a lock whose run is gone. The caller's EXIT trap calls lock_release.
lock_take() {
  local dir=logs/$1.lock owner pid host
  mkdir -p logs
  if ! mkdir "$dir" 2>/dev/null; then
    owner=$dir/owner
    pid=$(sed -n 's/^pid=//p' "$owner" 2>/dev/null)
    host=$(sed -n 's/^host=//p' "$owner" 2>/dev/null)
    if [ -z "$pid" ]; then
      echo "$dir has no owner: another run is taking it now. If none is (ps), remove $dir." >&2
      exit 3
    fi
    if [ "$host" = "$(hostname)" ] && kill -0 "$pid" 2>/dev/null; then
      echo "another run holds $1 ($(tr '\n' ' ' <"$owner"))" >&2
      exit 3
    fi
    rm -rf "$dir"
    mkdir "$dir"
  fi
  printf 'pid=%s\nhost=%s\nstarted=%s\n' "$$" "$(hostname)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$dir/owner"
  FLEET_LOCKED=$1
}

lock_release() {
  [ -z "${FLEET_LOCKED:-}" ] || rm -rf "logs/$FLEET_LOCKED.lock"
  FLEET_LOCKED=""
}

# checkout_clean: nothing staged, modified or untracked; prints what's there
# otherwise. Scripts that commit, or that act on what a commit holds, need it.
checkout_clean() {
  [ -n "$(git status --porcelain)" ] || return 0
  echo "$PWD isn't clean:" >&2
  git status --short >&2
  return 1
}

# encrypted <file>: whether a sops file is encrypted (it has sops metadata).
encrypted() {
  [ -f "$1" ] && grep -q '^sops:' "$1"
}

# placeholder_values <file> <key>...: which of the keys the encrypted file
# holds a placeholder for, one per line: a value that's empty or blank, or
# that says REPLACE or PENDING anywhere. A key the file doesn't hold isn't
# listed (that's a missing key, which the callers check for themselves).
# The file is decrypted once, with your key, into a pipe; only key names
# come out. Returns 0 when there are none, 1 when it lists some, and 2 when
# the file couldn't be decrypted or read: a value nobody could see isn't
# one that's ready.
placeholder_values() {
  local file=$1 out
  shift
  # pipefail: a sops that fails makes jq read nothing and succeed, so only
  # the pipeline's status says the file was read at all.
  out=$(
    set -o pipefail
    sops decrypt --output-type json "$file" 2>/dev/null |
      jq -r '. as $d | $ARGS.positional[] | . as $k | select($d | has($k)) | $d[$k] |
        select(. == null or (tostring | test("^\\s*$") or test("REPLACE|PENDING"))) | $k' --args "$@"
  ) || return 2
  [ -n "$out" ] || return 0
  printf '%s\n' "$out"
  return 1
}

# record_self <config> <kind> <script> <args...>: runs the script again
# with its output timestamped into a new record of the attempt
# (fleet record), pushes the record with the outcome however the
# script ended, and exits with the script's status. The script sees the
# record as FLEET_RECORD_DIR, and writes its own one-line outcome there
# (record_outcome) when it knows better than its status. A run whose
# terminal goes away carries on; Ctrl-C stops it.
record_self() {
  local cfg=$1 kind=$2 script=$3 status
  shift 3
  FLEET_RECORD_DIR=$(fleet-record start "$cfg" "$kind" "$@") || die "couldn't start a record of this attempt"
  export FLEET_RECORD_DIR
  echo "recording this attempt in $FLEET_RECORD_DIR"
  trap '' HUP
  trap 'echo "interrupted" >&2' INT TERM
  set +e
  "$script" "$@" 2>&1 | timestamps | tee -a "$FLEET_RECORD_DIR/run.log"
  status=${PIPESTATUS[0]}
  fleet-record finish "$FLEET_RECORD_DIR" "$status"
  echo
  head -n 1 "$FLEET_RECORD_DIR/outcome"
  # A command that failed under set -e, or a signal, is a stop.
  case "$status" in 0 | 2 | 3 | 4) ;; *) status=1 ;; esac
  exit "$status"
}

# record_outcome <line>: this run's one-line outcome, into its record.
record_outcome() {
  [ -z "${FLEET_RECORD_DIR:-}" ] || printf '%s\n' "$1" >"$FLEET_RECORD_DIR/outcome"
}

# read_lines <array name> <command...>: the command's non-empty output
# lines into the array, failing when the command fails. `mapfile < <(cmd)`
# hides the command's failure and leaves an empty list, which a loop then
# checks nothing in.
read_lines() {
  local -n _lines=$1
  local _out
  shift
  _out=$("$@") || return 1
  _lines=()
  [ -z "$_out" ] || mapfile -t _lines < <(sed '/^$/d' <<<"$_out")
}
