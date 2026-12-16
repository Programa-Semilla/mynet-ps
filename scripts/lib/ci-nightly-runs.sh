#!/usr/bin/env bash
# The nightly runs of .github/workflows/verify.yml, one definition for scripts/ci-areas.sh (scoped nightly and skip),
# scripts/ci-nightly-dup.sh (one nightly a day) and scripts/ci-nightly-gate.sh (the release gate, constitution VII.10),
# so they cannot disagree about what a nightly is and what its verdict was. Ported from bds-ps scripts/lib/ci-nightly-runs.sh.
#
# A nightly is a workflow_dispatch run of verify.yml on develop named «verify (nightly, develop)» (the run-name of
# nightly=true): the scheduled dispatch and a nightly run by hand (`gh workflow run verify.yml --ref develop -f
# motivo=nightly -f e2e=true -f nightly=true`) alike. A cancelled one never counts.
#
#   ci_nightly_runs <owner/repo>          JSON array of the non-cancelled nightlies, newest first (runs API fields: id,
#                                         status, conclusion, head_sha, created_at, …); in-progress ones included.
#   ci_nightly_last_verdict <owner/repo>  «<id> <success|failure> <head_sha>» of the newest COMPLETED nightly that reached
#                                         a verdict (success or failure; skipped and others are passed over); nothing
#                                         when there is none.
# Both return non-zero on an API error or a malformed answer. Every page of develop's dispatch runs is read.
CI_NIGHTLY_TITLE='verify (nightly, develop)'
ci_nightly_runs() {
  local out
  # Every page (--paginate): only dispatch runs of develop are listed (about one a day), and a window cut at 100 could
  # hide a red nightly behind newer manual runs and let the release gate pass (Codex review).
  out="$(gh api --paginate "repos/$1/actions/workflows/verify.yml/runs?branch=develop&event=workflow_dispatch&per_page=100")" || return 1
  # The query filters are re-applied: the query string is not trusted. The pages are concatenated JSON objects.
  jq -sc --arg t "$CI_NIGHTLY_TITLE" '[.[].workflow_runs[]? | select(.event == "workflow_dispatch" and .head_branch == "develop"
      and .display_title == $t and .conclusion != "cancelled")] | sort_by(-.id)' <<<"$out"
}
ci_nightly_last_verdict() {
  local runs
  runs="$(ci_nightly_runs "$1")" || return 1
  jq -r '[.[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))][0]
    | if . == null then empty else "\(.id) \(.conclusion) \(.head_sha)" end' <<<"$runs"
}
