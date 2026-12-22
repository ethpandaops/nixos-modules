# The fleet tests' harness. Source it from a suite (tests/fleet/test-*.sh), which then
# calls `case_` before each case and the expect_* functions, and ends with
# `finish`. A suite that runs no case fails: a test file that checks nothing
# passes nothing.
# shellcheck shell=bash

# shellcheck disable=SC2034 # the suites use it
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=$(mktemp -d)
# Copies of store files are read-only; make them removable first.
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
BIN=$WORK/bin
mkdir -p "$BIN"
export PATH="$BIN:$PATH"
# Each command as fleet/default.nix packages it (lib.sh, gate.sh, the
# command; doctor.py for fleet-doctor) and each CI script as ci/default.nix
# does (ci/lib.sh, the script), run by this bash: a build sandbox has no
# /usr/bin/env.
deploy_keys=$(cat "$ROOT/fleet/deploy-keys.nix")
for f in "$ROOT"/fleet/*.sh; do
  name=$(basename "$f" .sh)
  case "$name" in lib | gate | fleet) continue ;; esac
  text=$(cat "$f")
  { echo "#!$BASH"; cat "$ROOT/fleet/lib.sh" "$ROOT/fleet/gate.sh"; echo "${text//@deployKeys@/"$deploy_keys"}"; } >"$BIN/fleet-$name"
  chmod +x "$BIN/fleet-$name"
done
{ echo "#!$BASH"; printf 'exec python3 %q "$@"\n' "$ROOT/fleet/doctor.py"; } >"$BIN/fleet-doctor"
chmod +x "$BIN/fleet-doctor"
for name in fleet-plan fleet-deploy-plan workflows-read-only host-check; do
  { echo "#!$BASH"; echo "set -euo pipefail"; cat "$ROOT/ci/lib.sh" "$ROOT/ci/$name.sh"; } >"$BIN/$name"
  chmod +x "$BIN/$name"
done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.org GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.org
CASES=0
FAILURES=0
CASE=""

case_() {
  CASE=$1
  CASES=$((CASES + 1))
}

fail_case() {
  FAILURES=$((FAILURES + 1))
  echo "FAIL [$CASE] $*"
}

# expect_exit <status|nonzero> <command...>: runs it, its output in $OUT.
expect_exit() {
  local want=$1 status=0
  shift
  OUT=$("$@" 2>&1 </dev/null) || status=$?
  if [ "$want" = nonzero ] && [ "$status" != 0 ]; then
    return 0
  fi
  if [ "$status" != "$want" ]; then
    fail_case "exit $status, want $want: $(cut -c1-200 <<<"$*")"
    sed 's/^/    | /' <<<"$OUT" | tail -n 20
    return 1
  fi
}

# expect_out <regex>: $OUT matches it.
expect_out() {
  grep -qE -- "$1" <<<"$OUT" || {
    fail_case "output doesn't match /$1/"
    sed 's/^/    | /' <<<"$OUT" | tail -n 20
  }
}

# expect_no_out <regex>: $OUT doesn't match it.
expect_no_out() {
  ! grep -qE -- "$1" <<<"$OUT" || {
    fail_case "output matches /$1/, and mustn't"
    sed 's/^/    | /' <<<"$OUT" | tail -n 20
  }
}

# stub <name> <script body>: an executable on PATH, run by this bash (a
# build sandbox has no /usr/bin/env).
stub() {
  printf '#!%s\n%s\n' "$BASH" "$2" >"$BIN/$1"
  chmod +x "$BIN/$1"
}

finish() {
  local suite
  suite=$(basename "$0" .sh)
  if [ "$CASES" = 0 ]; then
    echo "$suite: ran no cases"
    exit 1
  fi
  echo "$suite: $CASES cases, $FAILURES failed"
  [ "$FAILURES" = 0 ]
}
