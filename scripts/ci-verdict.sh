#!/usr/bin/env bash
# shellcheck disable=SC2154 # the areas (typecheck, lint, …) come from the environment and are validated below
# The single CI verdict of .github/workflows/verify.yml (jobs `verify` on pull requests and `verify-push` on every other
# event), and the one table of which job must run for which areas and event (constitution 8.0.0, VII.1/VII.3). Ported
# from mentoory's scripts/ci-verdict.sh. A job skipped by its `if:` reports «skipped» in `needs` and success-like in
# `gh pr checks`, and a failed `needs` skips its dependants: so the verdict recomputes what MUST have succeeded and
# compares it with what each job reported. Only a job this table does not expect may be skipped.
#
#   scripts/ci-verdict.sh           prints one line per job (ok | FALLA | OMITIDO-INDEBIDO) and a summary; exit 0 green, 1 red
#   scripts/ci-verdict.sh --plan    prints `run_<job>=true|false` for every job (job `changes` writes it to its outputs and
#                                   each job's `if:` reads it), from the same table; needs no NEEDS_JSON
#   scripts/ci-verdict.sh --expected  prints the names of the expected jobs (tests)
# Inputs (environment):
#   typecheck lint unit component contract migrations build integration accessibility e2e scripts pipeline
#                 areas from scripts/ci-changes.sh (outputs of `changes`): true|false, required. `pipeline` is not a job:
#                 the CI definition changed, so a pull request also runs e2e.
#   EVENT         github.event_name (pull_request | push | workflow_dispatch), required. `schedule` is invalid: the
#                 scheduled run only dispatches the nightly (NIGHTLY) and runs no check.
#   REF           github.ref (refs/heads/main decides the release push)
#   E2E_INPUT     workflow_dispatch input `e2e`: true|false|empty (empty = false)
#   NIGHTLY       workflow_dispatch input `nightly`: true only on a workflow_dispatch of develop (else exit 2); the
#                 nightly runs end-to-end when its `e2e` area is true, whatever E2E_INPUT says (empty = false)
#   SKIP          true when the nightly found develop unchanged since its last green run: nothing but `changes` is
#                 expected; valid only with NIGHTLY=true (else exit 2) (empty = false)
#   REUSED        false|pr|develop (empty = false): output `reused` of `changes`, the reuse decision of this run.
#                 pr       only on a push to develop (scripts/ci-reuse-pr.sh): the merged PR's head had the same tree
#                          and a green `verify`, so the fast lane is not expected; integration/accessibility still are.
#                 develop  only on a push to main (scripts/ci-reuse-develop.sh): a green develop `verify-push` run had
#                          the same tree, so the fast lane, integration and accessibility are not expected; e2e (and the
#                          migrations it needs) still is: it gates deploy-prod.
#                 Any other combination of REUSED and event is invalid (exit 2): a reuse is legitimate only where the
#                 table says so.
#   REUSE_FROM    free text for the summary (what was reused), optional
#   NEEDS_JSON    toJSON(needs) of the verdict job (not for --plan / --expected)
# Event policy (the table below):
#   fast lane     typecheck lint test-unit test-component contract build test-scripts: when their area is touched, on
#                 every event, unless REUSED (pr or develop) says a green run already checked this exact tree.
#   integration, accessibility: their area, never on a pull_request, nor on a release reusing develop (REUSED=develop).
#   e2e           on the nightly by its area (scoped Monday to Saturday, everything on Sunday); otherwise not by area: on a push to main (the release, gates deploy-prod), on a manual run with
#                 e2e=true, and on a pull_request that changes the CI definition (pipeline=true), so a broken e2e job
#                 is seen before main. Never on a push to develop.
#   migrations    its area (fast lane: not under reuse), or whenever integration, accessibility or e2e run (they `need` it: a skipped migrations
#                 would skip them).
# Exit: 0 green; 1 red; 2 invalid input (never green by error).
# Every job's `if:` in verify.yml must read `needs.changes.outputs.run_<job>`: scripts/tests/ci-verdict.test.sh checks it.
set -euo pipefail

known_jobs=(changes typecheck lint test-unit test-component contract migrations build test-integration
  test-accessibility test-e2e test-scripts)
areas=(typecheck lint unit component contract migrations build integration accessibility e2e scripts pipeline)

for a in "${areas[@]}"; do
  v="${!a:-}"
  case "$v" in true | false) ;; *) echo "ci-verdict: area «$a» must be true or false, got «$v»" >&2; exit 2 ;; esac
done
event="${EVENT:-}"
case "$event" in pull_request | push | workflow_dispatch) ;;
  *) echo "ci-verdict: EVENT must be pull_request, push or workflow_dispatch, got «$event»" >&2; exit 2 ;; esac
ref="${REF:-}"
e2e_input="${E2E_INPUT:-false}"
case "$e2e_input" in true | false) ;; *) echo "ci-verdict: E2E_INPUT must be true, false or empty, got «$e2e_input»" >&2; exit 2 ;; esac
nightly="${NIGHTLY:-false}"
case "$nightly" in true | false) ;; *) echo "ci-verdict: NIGHTLY must be true, false or empty, got «$nightly»" >&2; exit 2 ;; esac
if [ "$nightly" = true ] && { [ "$event" != workflow_dispatch ] || [ "$ref" != refs/heads/develop ]; }; then
  echo "ci-verdict: NIGHTLY=true is only valid on a workflow_dispatch of develop (EVENT=$event, REF=${ref:-})" >&2; exit 2
fi
skip="${SKIP:-false}"
case "$skip" in true | false) ;; *) echo "ci-verdict: SKIP must be true, false or empty, got «$skip»" >&2; exit 2 ;; esac
if [ "$skip" = true ] && [ "$nightly" != true ]; then
  echo "ci-verdict: SKIP=true is only valid on the nightly (NIGHTLY=true)" >&2; exit 2
fi
reused="${REUSED:-false}"
case "$reused" in
  false) ;;
  pr) if [ "$event" != push ] || [ "$ref" != refs/heads/develop ]; then
      echo "ci-verdict: REUSED=pr is only valid on a push to develop (EVENT=$event, REF=${ref:-})" >&2; exit 2; fi ;;
  develop) if [ "$event" != push ] || [ "$ref" != refs/heads/main ]; then
      echo "ci-verdict: REUSED=develop is only valid on a push to main (EVENT=$event, REF=${ref:-})" >&2; exit 2; fi ;;
  *) echo "ci-verdict: REUSED must be false, pr, develop or empty, got «$reused»" >&2; exit 2 ;;
esac
reuse_from="${REUSE_FROM:-}"

fast_ok() { [ "$reused" = false ]; }                                  # the fast lane, unless reused
slow_ok() { [ "$event" != pull_request ] && [ "$reused" != develop ]; } # integration, accessibility
e2e_event() {
  # The nightly runs e2e by area: its areas are already scoped (scripts/ci-areas.sh: Monday to Saturday what changed since
  # the last green nightly, Sunday everything). Its dispatch also passes e2e=true, which must not make it unconditional.
  if [ "$nightly" = true ]; then [ "$e2e" = true ]; return; fi
  { [ "$event" = push ] && [ "$ref" = refs/heads/main ]; } ||
    { [ "$event" = workflow_dispatch ] && [ "$e2e_input" = true ]; } ||
    { [ "$event" = pull_request ] && [ "$pipeline" = true ]; }
}
expected_for() { # <job> -> 0 when the job must succeed
  [ "$1" = changes ] && return 0
  [ "$skip" = false ] || return 1
  case "$1" in
    typecheck) [ "$typecheck" = true ] && fast_ok ;;
    lint) [ "$lint" = true ] && fast_ok ;;
    test-unit) [ "$unit" = true ] && fast_ok ;;
    test-component) [ "$component" = true ] && fast_ok ;;
    contract) [ "$contract" = true ] && fast_ok ;;
    build) [ "$build" = true ] && fast_ok ;;
    test-scripts) [ "$scripts" = true ] && fast_ok ;;
    test-integration) [ "$integration" = true ] && slow_ok ;;
    test-accessibility) [ "$accessibility" = true ] && slow_ok ;;
    test-e2e) e2e_event ;;
    migrations) { [ "$migrations" = true ] && fast_ok; } || expected_for test-integration || expected_for test-accessibility ||
      expected_for test-e2e ;;
    *) return 1 ;; # a job outside the table is not required (but its failure is still red)
  esac
}

case "${1:-}" in
  --plan)
    for j in "${known_jobs[@]}"; do
      [ "$j" = changes ] && continue
      v=false; expected_for "$j" && v=true
      echo "run_${j//-/_}=$v"
    done
    exit 0 ;;
  --expected)
    for j in "${known_jobs[@]}"; do ! expected_for "$j" || echo "$j"; done
    exit 0 ;;
  "") ;;
  *) echo "usage: ci-verdict.sh [--plan|--expected]" >&2; exit 2 ;;
esac

needs="${NEEDS_JSON:-}"
[ -n "$needs" ] || { echo "ci-verdict: NEEDS_JSON is empty" >&2; exit 2; }
bad="$(jq -r 'if type != "object" then "not an object"
  else [to_entries[] | select((.value.result // "") as $r | ["success","failure","cancelled","skipped"] | index($r) | not)
        | "\(.key)=\(.value.result // "none")"] | join(", ") end' <<<"$needs" 2>/dev/null)" ||
  { echo "ci-verdict: NEEDS_JSON is not valid JSON" >&2; exit 2; }
[ -z "$bad" ] || { echo "ci-verdict: unknown job results: $bad" >&2; exit 2; }

result_of() { jq -r --arg j "$1" '.[$j].result // "absent"' <<<"$needs"; }

red=0 lines=()
check() { # <job>
  local j="$1" r want=false
  r="$(result_of "$j")"
  expected_for "$j" && want=true
  case "$r" in
    failure | cancelled) lines+=("FALLA            $j ($r)"); red=1 ;;
    success) lines+=("ok               $j") ;;
    *) if $want; then lines+=("OMITIDO-INDEBIDO $j ($r, esperado para estas áreas y este evento)"); red=1
       else lines+=("ok               $j (no esperado: $r)"); fi ;;
  esac
}
for j in "${known_jobs[@]}"; do check "$j"; done
while IFS= read -r j; do
  [ -n "$j" ] || continue
  case " ${known_jobs[*]} " in *" $j "*) continue ;; esac
  check "$j"
done < <(jq -r 'keys[]' <<<"$needs")

verdict="VERDE"; [ "$red" = 0 ] || verdict="ROJO"
area_line=""; for a in "${areas[@]}"; do area_line+="$a=${!a} "; done
{
  echo "### Veredicto de CI: $verdict"
  echo "Evento=$event · ref=${ref:-n/a} · e2e manual=$e2e_input · nocturno=$nightly · nocturno sin cambios=$skip · reutilizado=$reused"
  [ -z "$reuse_from" ] || echo "Reutilizado de: $reuse_from"
  echo "Áreas: ${area_line% }"
  echo
  printf '%s\n' "${lines[@]}" | sed 's/^/    /'
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
[ "$red" = 0 ]
