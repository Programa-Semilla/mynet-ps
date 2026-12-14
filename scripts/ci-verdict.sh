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
#   typecheck lint unit component contract migrations build integration accessibility e2e scripts
#                 areas from scripts/ci-changes.sh (outputs of `changes`): true|false, required
#   EVENT         github.event_name (pull_request | push | schedule | workflow_dispatch), required
#   REF           github.ref (refs/heads/main decides the release push)
#   E2E_INPUT     workflow_dispatch input `e2e`: true|false|empty (empty = false)
#   SKIP          true when the nightly found develop unchanged since its last green run: nothing but `changes` is
#                 expected (empty = false)
#   NEEDS_JSON    toJSON(needs) of the verdict job (not for --plan / --expected)
# Event policy (the table below):
#   fast lane     typecheck lint test-unit test-component contract build test-scripts: when their area is touched, on
#                 every event.
#   integration, accessibility: their area, never on a pull_request.
#   e2e           not by area: on schedule (the nightly), on a push to main (the release, gates deploy-prod) and on a
#                 manual run with e2e=true. Never on a pull_request or a push to develop.
#   migrations    its area, or whenever integration, accessibility or e2e run (they `need` it: a skipped migrations
#                 would skip them).
# Exit: 0 green; 1 red; 2 invalid input (never green by error).
# Every job's `if:` in verify.yml must read `needs.changes.outputs.run_<job>`: scripts/tests/ci-verdict.test.sh checks it.
set -euo pipefail

known_jobs=(changes typecheck lint test-unit test-component contract migrations build test-integration
  test-accessibility test-e2e test-scripts)
areas=(typecheck lint unit component contract migrations build integration accessibility e2e scripts)

for a in "${areas[@]}"; do
  v="${!a:-}"
  case "$v" in true | false) ;; *) echo "ci-verdict: area «$a» must be true or false, got «$v»" >&2; exit 2 ;; esac
done
event="${EVENT:-}"
case "$event" in pull_request | push | schedule | workflow_dispatch) ;;
  *) echo "ci-verdict: EVENT must be pull_request, push, schedule or workflow_dispatch, got «$event»" >&2; exit 2 ;; esac
ref="${REF:-}"
e2e_input="${E2E_INPUT:-false}"
case "$e2e_input" in true | false) ;; *) echo "ci-verdict: E2E_INPUT must be true, false or empty, got «$e2e_input»" >&2; exit 2 ;; esac
skip="${SKIP:-false}"
case "$skip" in true | false) ;; *) echo "ci-verdict: SKIP must be true, false or empty, got «$skip»" >&2; exit 2 ;; esac

slow_ok() { [ "$event" != pull_request ]; }
e2e_event() {
  [ "$event" = schedule ] || { [ "$event" = push ] && [ "$ref" = refs/heads/main ]; } ||
    { [ "$event" = workflow_dispatch ] && [ "$e2e_input" = true ]; }
}
expected_for() { # <job> -> 0 when the job must succeed
  [ "$1" = changes ] && return 0
  [ "$skip" = false ] || return 1
  case "$1" in
    typecheck) [ "$typecheck" = true ] ;;
    lint) [ "$lint" = true ] ;;
    test-unit) [ "$unit" = true ] ;;
    test-component) [ "$component" = true ] ;;
    contract) [ "$contract" = true ] ;;
    build) [ "$build" = true ] ;;
    test-scripts) [ "$scripts" = true ] ;;
    test-integration) [ "$integration" = true ] && slow_ok ;;
    test-accessibility) [ "$accessibility" = true ] && slow_ok ;;
    test-e2e) e2e_event ;;
    migrations) [ "$migrations" = true ] || expected_for test-integration || expected_for test-accessibility ||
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
  echo "Evento=$event · ref=${ref:-n/a} · e2e manual=$e2e_input · nocturno sin cambios=$skip"
  echo "Áreas: ${area_line% }"
  echo
  printf '%s\n' "${lines[@]}" | sed 's/^/    /'
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
[ "$red" = 0 ]
