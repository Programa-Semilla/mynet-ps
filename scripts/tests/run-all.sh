#!/usr/bin/env bash
# Runs every script test (scripts/tests/*.test.sh) for the required check «test-scripts» of
# .github/workflows/verify.yml (constitution VII.1, 7.1.0), so a new test file runs in CI without editing the
# workflow. Every test runs even when an earlier one fails; the exit code is 1 when any failed, and the summary
# names them. SKIP lists any test that must not run here, each with its reason; it is empty today.
# Usage: bash scripts/tests/run-all.sh [--list]   (--list prints the tests it would run and exits)
# RUN_ALL_DIR=<dir> runs the tests of another folder instead (for trying this script on planted tests).
set -uo pipefail
shopt -s nullglob
here="${RUN_ALL_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SKIP=()

tests=()
for f in "$here"/*.test.sh; do
  name="$(basename "$f")"
  skip=false
  for s in "${SKIP[@]}"; do [ "$name" = "$s" ] && skip=true; done
  $skip || tests+=("$name")
done

if [ "${1:-}" = "--list" ]; then
  printf '%s\n' "${tests[@]}"
  exit 0
fi

[ "${#tests[@]}" -gt 0 ] || { echo "run-all: no tests found in $here"; exit 1; }
gha="${GITHUB_ACTIONS:-}"
failed=()
for t in "${tests[@]}"; do
  [ "$gha" = true ] && echo "::group::$t"
  echo "== $t"
  if bash "$here/$t"; then status=0; else status=$?; fi
  [ "$gha" = true ] && echo "::endgroup::"
  if [ "$status" -ne 0 ]; then
    failed+=("$t")
    [ "$gha" = true ] && echo "::error title=Prueba de script::$t falló (código $status)"
  fi
done

echo "run-all: ${#tests[@]} tests, ${#failed[@]} failed"
if [ "${#failed[@]}" -gt 0 ]; then
  printf 'FAIL %s\n' "${failed[@]}"
  exit 1
fi
