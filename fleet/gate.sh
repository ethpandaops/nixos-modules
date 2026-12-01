# The gate runner: a list of checks that decides whether something may go
# ahead (fleet doctor, fleet install). It follows lib.sh in each command.
# shellcheck shell=bash
#
# Each check prints a line for a person and appends a JSON line for scripts
# to logs/<subject>.<gate>.jsonl:
#
#   PASS  <check>  <what it verified>
#         <what it saw: at least one line>
#   FAIL  <subject> <check>  <what it verified>
#         <what it found>
#         fix: <what to do>
#
# A check function returns:
#   0   pass. It must print what it saw (a count, a value, a name): a pass
#       that prints nothing is a FAIL ("passed without evidence"), because a
#       function that returns 0 without looking (a loop over an empty list,
#       a skipped branch) prints nothing too.
#   1   it found a problem.
#   2   it couldn't read what it checks (unreachable, unparsed, missing,
#       no credentials). That's a FAIL as well, marked unread: nothing passes
#       because it couldn't be checked.
#   11  OVERRIDDEN: a person let a known failure through with a flag the
#       script documents. It doesn't block, and the summary names it.
# Any other status is a FAIL. Lines starting "fix: " become the result's
# fix and "note: " its notes (shown on a pass too). The gate's verdict is
# PASS only when it ran at least one check and every check passed;
# gate_end returns 1 otherwise, and that status is the only stop: nothing
# written to the results changes it.

OVERRIDDEN=11

# json_list <words...>: a JSON array of them.
json_list() {
  jq -cn '$ARGS.positional' --args "$@"
}

# gate_start <gate> <subject>: a new results file, and the counters.
gate_start() {
  GATE=$1
  GATE_SUBJECT=$2
  GATE_RESULTS=logs/$GATE_SUBJECT.$GATE.jsonl
  GATE_CHECKS=()
  GATE_FAILED=()
  GATE_OVERRIDDEN=()
  mkdir -p logs
  : >"$GATE_RESULTS"
}

# check <id> <what it verifies> <function> [args...]
check() {
  local id=$1 verified=$2 out status=0 word unread=false evidence
  shift 2
  # The function's stdin is /dev/null: a check never reads the caller's
  # list (an ssh inside it would eat the rest of a `while read` loop).
  out=$("$@" 2>&1 </dev/null) || status=$?
  GATE_CHECKS+=("$id")
  evidence=$(grep -v -e '^fix: ' -e '^note: ' -e '^[[:space:]]*$' <<<"$out" || true)
  case "$status" in
  0)
    if [ -z "$evidence" ]; then
      word=FAIL
      out="passed without evidence: the check returned 0 and said nothing it saw${out:+$'\n'$out}"
      GATE_FAILED+=("$id")
    else
      word=PASS
    fi
    ;;
  "$OVERRIDDEN")
    word=PASS
    GATE_OVERRIDDEN+=("$id")
    ;;
  1)
    word=FAIL
    GATE_FAILED+=("$id")
    ;;
  *)
    word=FAIL
    unread=true
    GATE_FAILED+=("$id")
    [ "$status" = 2 ] || out="exited $status${out:+$'\n'$out}"
    ;;
  esac
  case "$word" in
  PASS)
    printf '%-5s %s  %s\n' "$word" "$id" "$verified"
    [ "$status" != "$OVERRIDDEN" ] || echo "      OVERRIDDEN"
    sed 's/^/      /' <<<"$out"
    ;;
  *)
    printf '%-5s %s %s  %s%s\n' "$word" "$GATE_SUBJECT" "$id" "$verified" "$([ "$unread" = true ] && echo "  (couldn't read it)")"
    [ -z "$out" ] || sed 's/^/      /' <<<"$out"
    ;;
  esac
  # The output reaches jq through a file: a check's output can outgrow the
  # kernel's limit on one argument.
  jq -cn --arg gate "$GATE" --arg subject "$GATE_SUBJECT" --arg check "$id" --arg verified "$verified" \
    --arg word "$word" --argjson unread "$unread" --argjson overridden "$([ "$status" = "$OVERRIDDEN" ] && echo true || echo false)" \
    --rawfile out <(printf '%s' "$out") --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    ($out | split("\n") | map(select(. != ""))) as $lines
    | {gate: $gate, subject: $subject, check: $check, verified: $verified,
       status: ($word | ascii_downcase), unread: $unread, overridden: $overridden,
       detail: [$lines[] | select(startswith("fix: ") or startswith("note: ") | not)],
       notes: [$lines[] | select(startswith("note: ")) | ltrimstr("note: ")],
       fix: ([$lines[] | select(startswith("fix: ")) | ltrimstr("fix: ")] | join(" ")),
       at: $at}' >>"$GATE_RESULTS"
}

# gate_end: the verdict line and the summary record; returns 1 unless at
# least one check ran and every one passed.
gate_end() {
  local status=pass
  [ "${#GATE_FAILED[@]}" = 0 ] || status=fail
  [ "${#GATE_CHECKS[@]}" -gt 0 ] || status=empty
  jq -cn --arg gate "$GATE" --arg subject "$GATE_SUBJECT" --arg status "$status" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson checks "${#GATE_CHECKS[@]}" --argjson failed "$(json_list "${GATE_FAILED[@]}")" \
    --argjson overridden "$(json_list "${GATE_OVERRIDDEN[@]}")" \
    '{gate: $gate, subject: $subject, summary: true, status: $status, checks: $checks,
      failed: $failed, overridden: $overridden, at: $at}' >>"$GATE_RESULTS"
  echo
  case "$status" in
  pass) printf 'RESULT %s %s: PASS, %s checks' "$GATE" "$GATE_SUBJECT" "${#GATE_CHECKS[@]}" ;;
  empty) printf 'RESULT %s %s: FAIL, no check ran' "$GATE" "$GATE_SUBJECT" ;;
  *) printf 'RESULT %s %s: FAIL, %s of %s checks failed: %s' "$GATE" "$GATE_SUBJECT" "${#GATE_FAILED[@]}" "${#GATE_CHECKS[@]}" "${GATE_FAILED[*]}" ;;
  esac
  [ "${#GATE_OVERRIDDEN[@]}" = 0 ] || printf '; OVERRIDDEN: %s' "${GATE_OVERRIDDEN[*]}"
  printf ' (%s)\n' "$GATE_RESULTS"
  [ ! -d "${FLEET_RECORD_DIR:-}" ] || cp "$GATE_RESULTS" "$FLEET_RECORD_DIR/"
  [ "$status" = pass ]
}
