#!/usr/bin/env bash
# fleet/gate.sh: a gate passes only when it ran checks and every one
# passed with something to show for it. Each way a check can fail to look
# (no output, can't read, no checks at all, a loop whose body eats its list)
# has to come out as a FAIL.
set -uo pipefail
# shellcheck source=tests/fleet/harness.sh
source "$(dirname "$0")/harness.sh"
cd "$WORK" || exit 1
# shellcheck source=fleet/lib.sh
source "$ROOT/fleet/lib.sh"
# shellcheck source=fleet/gate.sh
source "$ROOT/fleet/gate.sh"

ok_with_evidence() { echo "saw 3 hosts"; }
ok_silent() { return 0; }
ok_only_notes() {
  echo "note: looked at nothing"
  echo "fix: nothing to fix"
}
found_problem() {
  echo "host-b is missing"
  echo "fix: add it"
  return 1
}
unreadable() {
  echo "couldn't reach the API"
  return 2
}
crashed() { return 7; }
overridden() {
  echo "drive S123 kept on purpose"
  return "$OVERRIDDEN"
}
reads_stdin() {
  # A check whose command reads stdin (ssh does) must not eat the caller's list.
  cat >/dev/null
  echo "read stdin to its end"
}

run_gate() { # <check function>...
  gate_start test subject
  local f
  for f in "$@"; do check "$f" "verifies $f" "$f"; done
  gate_end
}

case_ "a check that passes and says what it saw passes the gate"
expect_exit 0 run_gate ok_with_evidence && expect_out '^PASS  ok_with_evidence' && expect_out 'RESULT test subject: PASS, 1 checks'

case_ "a check that returns 0 and says nothing fails: it may not have looked"
expect_exit 1 run_gate ok_silent && expect_out 'passed without evidence' && expect_out '^FAIL  subject ok_silent'

case_ "notes and fixes alone aren't evidence"
expect_exit 1 run_gate ok_only_notes && expect_out 'passed without evidence'

case_ "a problem found fails the gate, with its fix"
expect_exit 1 run_gate ok_with_evidence found_problem && expect_out 'fix: add it' && expect_out '1 of 2 checks failed: found_problem'

case_ "a check that couldn't read what it checks fails, marked unread"
expect_exit 1 run_gate unreadable && expect_out "couldn't read it"
jq -e 'select(.check == "unreadable") | .unread == true and .status == "fail"' logs/subject.test.jsonl >/dev/null ||
  fail_case "the JSON result doesn't say unread"

case_ "any other status fails, with the status"
expect_exit 1 run_gate crashed && expect_out 'exited 7'

case_ "an override passes and is named in the verdict"
expect_exit 0 run_gate overridden && expect_out 'OVERRIDDEN: overridden'

case_ "a gate that ran no check fails"
expect_exit 1 run_gate && expect_out 'no check ran'
jq -e 'select(.summary) | .status == "empty"' logs/subject.test.jsonl >/dev/null || fail_case "the summary doesn't say empty"

case_ "a check inside a while-read loop doesn't eat the loop's list"
loop() {
  gate_start loop subject
  while read -r item; do
    check "item-$item" "item $item" reads_stdin
  done < <(printf '%s\n' a b c)
  gate_end
}
expect_exit 0 loop && expect_out 'PASS, 3 checks'

case_ "every result line and the summary are JSON"
run_gate ok_with_evidence found_problem >/dev/null 2>&1
[ "$(jq -s length logs/subject.test.jsonl)" = 3 ] || fail_case "want 2 results and a summary"
jq -e -s '.[-1] | .summary and .status == "fail" and .failed == ["found_problem"]' logs/subject.test.jsonl >/dev/null ||
  fail_case "the summary is wrong"

finish
