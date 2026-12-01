#!/usr/bin/env bash
# Runs every suite in tests/fleet and fails unless each ran cases and
# passed. checks.fleet-scripts runs it; run it locally from the repository
# root with bash tests/fleet/run.sh.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
mapfile -t suites < <(find tests/fleet -name 'test-*.sh' | sort)
[ "${#suites[@]}" -gt 0 ] || {
  echo "no test suites in tests/fleet: nothing would be tested"
  exit 1
}
failed=()
for s in "${suites[@]}"; do
  out=$(bash "$s" 2>&1)
  status=$?
  echo "$out" | tail -n 30
  last=$(tail -n 1 <<<"$out")
  # A suite that died before its summary line ran fewer cases than it has.
  if [ "$status" != 0 ] || ! [[ $last =~ ^test-.*:\ [1-9][0-9]*\ cases,\ 0\ failed$ ]]; then
    failed+=("$s")
  fi
done
echo
if [ "${#failed[@]}" -gt 0 ]; then
  echo "FAILED: ${failed[*]}"
  exit 1
fi
echo "${#suites[@]} suites passed"
