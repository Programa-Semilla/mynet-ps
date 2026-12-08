#!/usr/bin/env bash
# Runs every script test (scripts/tests/*.test.sh) for the job «infra» of .github/workflows/ci.yml, so a new test file
# runs in CI without editing ci.yml (any ci.yml change turns every CI area on, integration and E2E included: one added
# step line cost a full 31-minute develop run, PR #170). Every test runs even when an earlier one fails; the exit code
# is 1 when any failed, and the summary names them.
# Not run here (listed in SKIP, each with its reason):
#   ci-select-tests.test.sh   the always-on job «changes» runs it (it guards the test map on every event)
#   fotos-variantes.test.sh   run by hand: needs ImageMagick 7 with WebP and exiftool (spec 012)
#   run-all.test.sh           is not skipped: it runs this script on a temporary folder, never on scripts/tests itself
# Usage: bash scripts/tests/run-all.sh [--list]   (--list prints the tests it would run and exits)
# RUN_ALL_DIR=<dir> runs the tests of another folder (scripts/tests/run-all.test.sh uses it with planted tests).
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
