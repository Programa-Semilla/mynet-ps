#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-verdict.sh: the event policy (--plan/--expected), red/cancelled/unjustified skips/absent results,
# near-miss job names, invalid input, and its coherence with .github/workflows/verify.yml (every gated job reads its
# run_<job> output, both verdict jobs need exactly the table's jobs).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-verdict.sh"
workflow="$here/../../.github/workflows/verify.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

AREAS=(typecheck lint unit component contract migrations build integration accessibility e2e scripts pipeline)
JOBS=(changes typecheck lint test-unit test-component contract migrations build test-integration test-accessibility test-e2e test-scripts)
# areas <true areas…>: exports every area, those named true, the rest false
areas() { local a; for a in "${AREAS[@]}"; do export "$a=false"; done; for a in "$@"; do export "$a=true"; done; }
all_areas() { areas "${AREAS[@]:0:11}"; } # every job area; pipeline (CI changed) stays false
needs_json() { # <job=result>…
  local a
  for a in "$@"; do echo "${a%%=*} ${a#*=}"; done |
    jq -Rn '[inputs | split(" ") | {key: .[0], value: {result: .[1], outputs: {}}}] | from_entries'
}
# results <default result> [<job=result>…]: every job of the table with the default, overridden by the pairs
results() {
  local d="$1" j; shift
  local -A r=()
  for j in "${JOBS[@]}"; do r[$j]="$d"; done
  r[changes]=success
  for j in "$@"; do r[${j%%=*}]="${j#*=}"; done
  for j in "${!r[@]}"; do echo "$j=${r[$j]}"; done
}
# run <name> <expected exit> <job=result>… (areas and EVENT/REF/E2E_INPUT/NIGHTLY/SKIP from the environment)
run() {
  local name="$1" want="$2"; shift 2
  local code=0
  NEEDS_JSON="$(needs_json "$@")" GITHUB_STEP_SUMMARY="$work/summary" bash "$script" > "$work/out" 2>&1 || code=$?
  [ "$code" = "$want" ] && ok "$name" || { ko "$name: expected exit $want, got $code"; sed 's/^/     /' "$work/out"; }
}
has() { grep -q -- "$2" "$work/out" && ok "$1" || { ko "$1: «$2» not in output"; sed 's/^/     /' "$work/out"; }; }
expected() { bash "$script" --expected | tr '\n' ' ' | sed 's/ $//'; }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2»"; }

# --- the event policy ---
export REF=refs/heads/develop E2E_INPUT='' SKIP='' NIGHTLY=''
all_areas
EVENT=pull_request; export EVENT
eq 'PR, every area: fast lane only (no integration, accessibility, e2e; no migrations needed beyond its area)' "$(expected)" \
  'changes typecheck lint test-unit test-component contract migrations build test-scripts'
EVENT=push; eq 'push to develop: integration and accessibility, no e2e' "$(expected)" \
  'changes typecheck lint test-unit test-component contract migrations build test-integration test-accessibility test-scripts'
REF=refs/heads/main; eq 'push to main: everything, e2e included' "$(expected)" "${JOBS[*]}"
REF=refs/heads/mainline; eq 'near miss: refs/heads/mainline is not main (no e2e)' "$(expected | grep -c test-e2e || true)" 0
REF=refs/heads/develop EVENT=workflow_dispatch NIGHTLY=true; eq 'the nightly (dispatch of develop): everything' "$(expected)" "${JOBS[*]}"
SKIP=true; eq 'nightly with develop unchanged: only changes' "$(expected)" changes
SKIP='' E2E_INPUT=true e2e=false; eq 'scoped nightly without the e2e area: no e2e, even with the dispatch'"'"'s e2e=true' \
  "$(expected | grep -c test-e2e || true)" 0
e2e=true; eq 'scoped nightly with the e2e area: e2e' "$(expected | grep -c test-e2e)" 1
E2E_INPUT=''
SKIP='' NIGHTLY='' EVENT=workflow_dispatch REF=refs/heads/develop
eq 'manual without e2e: no e2e' "$(expected | grep -c test-e2e || true)" 0
E2E_INPUT=true; eq 'manual with e2e=true: e2e' "$(expected | grep -c test-e2e)" 1
areas; eq 'manual e2e=true with no area: e2e and its migrations' "$(expected)" 'changes migrations test-e2e'
E2E_INPUT='' EVENT=push REF=refs/heads/develop
areas e2e accessibility typecheck lint
eq 'push to develop, e2e/ only: accessibility pulls migrations in, e2e still not' "$(expected)" \
  'changes typecheck lint migrations test-accessibility'
EVENT=pull_request
eq 'PR, e2e/ only: no slow suite, no migrations' "$(expected)" 'changes typecheck lint'
areas
eq 'PR, docs only: nothing but changes' "$(expected)" changes
all_areas; EVENT=push
plan="$(bash "$script" --plan)"
eq '--plan prints one run_ line per gated job' "$(grep -c '^run_[a-z0-9_]*=\(true\|false\)$' <<<"$plan")" 11
grep -qx 'run_test_e2e=false' <<<"$plan" && grep -qx 'run_test_integration=true' <<<"$plan" && ok '--plan uses underscores and the table' || ko "plan: $plan"

# --- verdicts ---
EVENT=pull_request REF=refs/heads/develop
areas
mapfile -t R < <(results skipped); run 'docs-only PR: everything skipped is green' 0 "${R[@]}"
[ -s "$work/summary" ] && ok 'GITHUB_STEP_SUMMARY written' || ko 'no step summary'
areas scripts lint
mapfile -t R < <(results skipped lint=success test-scripts=success); run 'scripts PR: lint and test-scripts green' 0 "${R[@]}"
mapfile -t R < <(results skipped lint=success); run 'scripts PR: test-scripts skipped is red' 1 "${R[@]}"
has 'unjustified skip is named' 'OMITIDO-INDEBIDO test-scripts'
mapfile -t R < <(results skipped lint=success test-scripts=success test-e2e=failure); run 'a failure of a job not expected is still red' 1 "${R[@]}"
has 'failure is named' 'FALLA *test-e2e'
mapfile -t R < <(results skipped lint=success test-scripts=cancelled); run 'cancelled is red' 1 "${R[@]}"
mapfile -t R < <(results skipped lint=success | grep -v '^test-scripts=')
run 'expected job absent from needs is red' 1 "${R[@]}"
mapfile -t R < <(results skipped lint=success test-scripts=success test-scriptsx=skipped)
run 'near miss job name test-scriptsx does not stand in for test-scripts' 0 "${R[@]}"
mapfile -t R < <(results skipped lint=success test-scripts=skipped test-scriptsx=success)
run 'near miss: test-scriptsx success does not cover a skipped test-scripts' 1 "${R[@]}"
mapfile -t R < <(results skipped lint=success test-scripts=success deploy-x=failure); run 'unknown job failing is red' 1 "${R[@]}"
mapfile -t R < <(results skipped changes=failure); run 'changes failed: red even with nothing expected' 1 "${R[@]}"
all_areas; EVENT=push REF=refs/heads/main
mapfile -t R < <(results success); run 'release: all green' 0 "${R[@]}"
mapfile -t R < <(results success test-e2e=skipped); run 'release: e2e skipped is red (deploy-prod must not go)' 1 "${R[@]}"
REF=refs/heads/develop
mapfile -t R < <(results success test-e2e=skipped); run 'develop push: e2e skipped is green' 0 "${R[@]}"
mapfile -t R < <(results success test-integration=skipped); run 'develop push: integration skipped is red' 1 "${R[@]}"
EVENT=workflow_dispatch NIGHTLY=true SKIP=true
mapfile -t R < <(results skipped); run 'nightly with develop unchanged: green with everything skipped' 0 "${R[@]}"
SKIP=''
mapfile -t R < <(results skipped); run 'nightly with changes: skipped jobs are red' 1 "${R[@]}"
mapfile -t R < <(results success test-e2e=skipped); run 'nightly: e2e skipped is red' 1 "${R[@]}"
NIGHTLY='' EVENT=push

# --- a pull request that changes the CI definition also runs e2e ---
EVENT=pull_request REF=refs/heads/develop
all_areas; export pipeline=true
eq 'PR changing CI: fast lane plus e2e and its migrations, no integration/accessibility' "$(expected)" \
  'changes typecheck lint test-unit test-component contract migrations build test-e2e test-scripts'
mapfile -t R < <(results success test-integration=skipped test-accessibility=skipped test-e2e=skipped)
run 'PR changing CI: e2e skipped is red' 1 "${R[@]}"
areas; export pipeline=false
eq 'PR not changing CI: no e2e' "$(expected | grep -c test-e2e || true)" 0
EVENT=push REF=refs/heads/develop; all_areas; export pipeline=true
eq 'push to develop changing CI: still no e2e' "$(expected | grep -c test-e2e || true)" 0
export pipeline=false

# --- reuse (REUSED): legitimate skips only where the table says so ---
all_areas; EVENT=push REF=refs/heads/develop REUSED=pr; export REUSED
eq 'develop push reusing the PR: only integration, accessibility and their migrations' "$(expected)" \
  'changes migrations test-integration test-accessibility'
areas lint scripts
eq 'develop push reusing the PR, scripts only: nothing but changes (migrations by area is fast lane)' "$(expected)" changes
mapfile -t R < <(results skipped); run 'develop push reused, scripts only: everything skipped is green' 0 "${R[@]}"
all_areas
mapfile -t R < <(results skipped migrations=success test-integration=success test-accessibility=success)
run 'develop push reused: fast lane skipped, slow green: green' 0 "${R[@]}"
mapfile -t R < <(results skipped migrations=success test-integration=success)
run 'develop push reused: accessibility skipped is still red' 1 "${R[@]}"
mapfile -t R < <(results skipped migrations=success test-integration=success test-accessibility=success lint=failure)
run 'develop push reused: a fast-lane job that ran and failed is still red' 1 "${R[@]}"
REF=refs/heads/main REUSED=develop
eq 'release reusing develop: e2e and its migrations only' "$(expected)" 'changes migrations test-e2e'
plan="$(bash "$script" --plan)"
grep -qx 'run_test_e2e=true' <<<"$plan" && grep -qx 'run_build=false' <<<"$plan" && grep -qx 'run_test_integration=false' <<<"$plan" &&
  ok '--plan under reuse: e2e runs, build and integration do not' || ko "plan under reuse: $plan"
mapfile -t R < <(results skipped migrations=success test-e2e=success); run 'release reused: e2e green is green' 0 "${R[@]}"
mapfile -t R < <(results skipped migrations=success test-e2e=skipped); run 'release reused: e2e skipped is red' 1 "${R[@]}"
mapfile -t R < <(results skipped test-e2e=success); run 'release reused: migrations skipped is red (e2e needs it)' 1 "${R[@]}"
REUSED=''
mapfile -t R < <(results skipped migrations=success test-e2e=success); run 'release NOT reused: same skips are red' 1 "${R[@]}"
for bad in 'pull_request refs/heads/develop pr' 'push refs/heads/main pr' 'push refs/heads/develop develop' \
  'workflow_dispatch refs/heads/main develop' 'workflow_dispatch refs/heads/develop pr' 'push refs/heads/develop true' \
  'push refs/heads/developx pr'; do
  read -r e r u <<<"$bad"
  code=0; EVENT=$e REF=$r REUSED=$u bash "$script" --plan >/dev/null 2>&1 || code=$?
  eq "REUSED=$u on $e $r is invalid (exit 2)" "$code" 2
done
unset REUSED

# --- invalid input never green ---
code=0; NEEDS_JSON='{"changes":{"result":"neutral"}}' bash "$script" >/dev/null 2>&1 || code=$?; eq 'unknown result: exit 2' "$code" 2
code=0; NEEDS_JSON='not json' bash "$script" >/dev/null 2>&1 || code=$?; eq 'invalid JSON: exit 2' "$code" 2
code=0; NEEDS_JSON='' bash "$script" >/dev/null 2>&1 || code=$?; eq 'empty NEEDS_JSON: exit 2' "$code" 2
code=0; lint=yes NEEDS_JSON='{}' bash "$script" >/dev/null 2>&1 || code=$?; eq 'area not a boolean: exit 2' "$code" 2
code=0; EVENT=release NEEDS_JSON='{}' bash "$script" >/dev/null 2>&1 || code=$?; eq 'unknown event: exit 2' "$code" 2
code=0; E2E_INPUT=yes bash "$script" --plan >/dev/null 2>&1 || code=$?; eq 'E2E_INPUT not a boolean: exit 2' "$code" 2
for bad in 'push refs/heads/develop' 'pull_request refs/heads/develop' 'workflow_dispatch refs/heads/main' \
  'workflow_dispatch refs/heads/developx'; do
  read -r e r <<<"$bad"
  code=0; EVENT=$e REF=$r NIGHTLY=true bash "$script" --plan >/dev/null 2>&1 || code=$?
  eq "NIGHTLY=true on $e $r is invalid (exit 2)" "$code" 2
  code=0; EVENT=$e REF=$r SKIP=true bash "$script" --plan >/dev/null 2>&1 || code=$?
  eq "SKIP=true without the nightly on $e $r is invalid (exit 2)" "$code" 2
done
code=0; EVENT=workflow_dispatch REF=refs/heads/develop SKIP=true bash "$script" --plan >/dev/null 2>&1 || code=$?
eq 'SKIP=true on a manual (non-nightly) develop run is invalid (exit 2)' "$code" 2
code=0; EVENT=schedule bash "$script" --plan >/dev/null 2>&1 || code=$?; eq 'schedule is not a verdict event (exit 2)' "$code" 2
code=0; NIGHTLY=yes bash "$script" --plan >/dev/null 2>&1 || code=$?; eq 'NIGHTLY not a boolean: exit 2' "$code" 2

# --- coherence with verify.yml ---
# job_block <job>: the lines of that job, from «  <job>:» to the next top-level job.
job_block() { awk -v j="  $1:" '$0 == j {on=1; print; next} on && /^  [a-z0-9-]+:$/ {exit} on {print}' "$workflow"; }
for j in "${JOBS[@]}"; do
  [ "$j" = changes ] && continue
  b="$(job_block "$j")"
  [ -n "$b" ] || { ko "coherence: job $j not found in verify.yml"; continue; }
  grep -q "needs.changes.outputs.run_${j//-/_} == 'true'" <<<"$b" && ok "coherence: $j is gated by run_${j//-/_}" ||
    ko "coherence: $j's if: does not read needs.changes.outputs.run_${j//-/_}"
  grep -qE "needs: \[?.*\bchanges\b" <<<"$b" && ok "coherence: $j needs changes" || ko "coherence: $j does not need changes"
done
for v in verify verify-push; do
  got="$(job_block "$v" | awk '/^    needs:/ {on=1; next} on && /^      - / {sub(/^      - /, ""); print; next} on {exit}' | sort | tr '\n' ' ')"
  want="$(printf '%s\n' "${JOBS[@]}" | sort | tr '\n' ' ')"
  eq "coherence: $v needs exactly the table's jobs" "$got" "$want"
done

# The deploy jobs: an implicit success() skips a job when ANY transitive ancestor was skipped (actions/runner#491), and
# policy skips are normal now, so each deploy must gate on verify-push's own result under !cancelled().
for d in 'deploy-uat develop' 'deploy-prod main'; do
  read -r j r <<<"$d"
  want="    if: \${{ !cancelled() && needs.verify-push.result == 'success' && github.event_name == 'push' && github.ref == 'refs/heads/$r' }}"
  b="$(job_block "$j")"
  grep -qxF "$want" <<<"$b" && grep -qx '    needs: \[verify-push\]' <<<"$b" &&
    ok "coherence: $j gates on needs.verify-push.result under !cancelled() (refs/heads/$r)" || ko "coherence: $j's if: is not «${want# *}»"
done
# The scheduled run only dispatches the nightly; no check job, no verdict runs on it.
grep -qx "    if: github.event_name != 'schedule'" <<<"$(job_block changes)" && ok 'coherence: changes never runs on schedule' ||
  ko 'coherence: changes must have if: github.event_name != '"'"'schedule'"'"''
grep -q "github.event_name != 'schedule'" <<<"$(job_block verify-push | grep '^    if:')" && ok 'coherence: verify-push never runs on schedule' ||
  ko 'coherence: verify-push runs on schedule'
b="$(job_block nightly)"
grep -qx "    if: github.event_name == 'schedule'" <<<"$b" && grep -q 'actions: write' <<<"$b" &&
  grep -q 'gh workflow run verify.yml --repo "$GITHUB_REPOSITORY" --ref develop' <<<"$b" && grep -q -- '-f nightly=true' <<<"$b" &&
  grep -q -- '-f e2e=true' <<<"$b" && ok 'coherence: the nightly job only dispatches verify.yml on develop (nightly, e2e)' ||
  ko "coherence: nightly job: $b"

[ "$fails" = 0 ] || { echo "ci-verdict.test: $fails failed"; exit 1; }
echo "ci-verdict.test: all passed"
