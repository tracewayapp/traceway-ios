#!/bin/bash
# CI/red-on-main.sh: runs the branch's new tests (CI/red-on-main.txt) against
# main's SDK sources, in a worktree of origin/main. Passes when every test
# listed fails there; fails when one passes, or when they do not build.
# SWIFT_SCRATCH: a build directory to use (a local run).
# RED_BASE, RED_LIST: another commit to run against (one in the branch's
# history, such as the one a benchmark measured) and its list.
set -uo pipefail
cd "$(dirname "$0")/.."
git config --global --add safe.directory "$PWD"
LIST=${RED_LIST:-CI/red-on-main.txt}
BASE=${RED_BASE:-main}
git fetch -q origin main
RED=$(mktemp -d)/red
if [ "$BASE" = main ]; then
  git worktree add -q --detach "$RED" origin/main
else
  git worktree add -q --detach "$RED" "$BASE"
fi
echo "$BASE: $(git -C "$RED" log --oneline -1)"
TESTS=()
while read -r kind a b; do
  case "$kind" in
    file)
      git show "$a:$b" > "$RED/$b" || { echo "cannot read $b at $a"; exit 1; }
      echo "test file $b as of $a" ;;
    test) TESTS+=("$a") ;;
  esac
done < <(grep -v '^#' "$LIST" | grep -v '^[[:space:]]*$')
METHODS=("${TESTS[@]#*.}")
FILTER=$(IFS='|'; echo "${METHODS[*]}")
LOG=$(mktemp)
(cd "$RED" && swift test ${SWIFT_SCRATCH:+--scratch-path "$SWIFT_SCRATCH"} --filter "$FILTER" 2>&1) | tee "$LOG" | grep -E "error:|Test Case .*(passed|failed)|Executed" || true
STATUS=0
for test in "${TESTS[@]}"; do
  if grep -q "Test Case '$test' failed" "$LOG"; then
    echo "red on $BASE, as it must be: $test"
  elif grep -q "Test Case '$test' passed" "$LOG"; then
    echo "::error::passes on $BASE: $test"; STATUS=1
  else
    echo "::error::did not run on $BASE (does it build?): $test"; STATUS=1
  fi
done
exit $STATUS
