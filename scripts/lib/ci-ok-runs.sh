#!/usr/bin/env bash
# MyNet adaptation: the PR verdict is the aggregate job `verify` of the workflow `verify` (.github/workflows/verify.yml), not
# a job `ci-ok` of a workflow `CI` as in the reference pipeline. Both names are variables so the scripts and their tests
# share one definition: CI_WORKFLOW_NAME (default verify) and CI_VERDICT_CHECK (default verify). Wherever the comments
# below say `ci-ok` / «CI», read the verdict check / workflow named here.
CI_WORKFLOW_NAME="${CI_WORKFLOW_NAME:-verify}"
CI_VERDICT_CHECK="${CI_VERDICT_CHECK:-verify}"
# Sourced by scripts/pr-merge.sh and scripts/ci-merge-audit.sh. Defines:
#   ci_ok_runs <owner/repo> <head sha> <pr number> <base>   prints a JSON array of the check-runs named exactly `ci-ok` of that
#   head that belong to a workflow run named «CI» of event `pull_request` for THAT PR (`pull_requests[].number`).
# The run must also have been created for the PR's CURRENT base (`pull_requests[].base.ref` == <base>, external-facts F20): a CI
# run against develop skipped `qa-release-gate`, so after a retarget to main (same head, no new CI: the bare `pull_request`
# trigger ignores `edited`) it is no evidence. A `ci-ok` of a workflow_dispatch/workflow_call/other-event run, or of another PR, is ignored: only the pull_request run
# also runs `qa-release-gate` for a PR to main. A check-run is tied to its run by the id in details_url
# (`.../actions/runs/<id>/job/<job>`); a re-run keeps the run id (attempt 2), so it still counts (external-facts F19).
# Check-runs are read with filter=all (every attempt, not only the latest: after a later re-run the earlier green would vanish and
# the merge audit would flag a legitimate merge) and only those of the GitHub Actions app count (a check named `ci-ok` created
# by another app with a forged details_url is no evidence). External-facts F21, F22.
# Returns non-zero when gh fails.
#   ci_run_bases <owner/repo> <head sha> <pr number>   prints the distinct base refs those runs were created for, one per line
#   (to explain an «absent» after a retarget).
ci_run_bases() {
  local repo="$1" sha="$2" prn="$3" runs
  runs="$(gh api "repos/$repo/actions/runs?head_sha=$sha&event=pull_request&per_page=100" --paginate)" || return 1
  jq -s -r --arg wf "$CI_WORKFLOW_NAME" --arg h "$sha" --argjson pr "$prn" '[.[].workflow_runs[]? | select(.name == $wf and .event == "pull_request" and .head_sha == $h)
    | .pull_requests[]? | select(.number == $pr) | .base.ref // empty] | unique[]' <<<"$runs"
}
# Optional 5th argument <head branch> (used by the merge audit only): once a PR is merged and its branch deleted, GitHub empties
# `pull_requests` of its runs, so a run with an EMPTY list also counts when its head_branch is that branch (same head sha,
# event pull_request, workflow CI). The base can no longer be read from those runs, so for a PR into main the run must also show a
# SUCCESSFUL `qa-release-gate` job (it runs only on PRs into main): a run created for develop and retargeted later is no evidence.
ci_ok_runs() {
  local repo="$1" sha="$2" prn="$3" base="$4" hb="${5:-}" tmp rc=0
  tmp="$(mktemp -d)" || return 1
  # Through files, never argv: a PR with many re-runs returns more than the 128 KB a single argument may carry (E2BIG).
  if gh api "repos/$repo/actions/runs?head_sha=$sha&event=pull_request&per_page=100" --paginate > "$tmp/runs" &&
    gh api "repos/$repo/commits/$sha/check-runs?filter=all&per_page=100" --paginate > "$tmp/checks"; then
    jq -n --arg wf "$CI_WORKFLOW_NAME" --arg chk "$CI_VERDICT_CHECK" --arg h "$sha" --argjson pr "$prn" --arg base "$base" --arg hb "$hb" --slurpfile runs "$tmp/runs" --slurpfile checks "$tmp/checks" '
      def rid: ((.details_url // "") | capture("/actions/runs/(?<id>[0-9]+)(/|$)")? | .id // "");
      [$checks[].check_runs[]? | select(.name == "Compuerta de QA de caja negra (PR a main)" and .conclusion == "success"
                                         and .head_sha == $h and .app.slug == "github-actions") | rid] as $qa
      | [$runs[].workflow_runs[]? | select(.name == $wf and .event == "pull_request" and .head_sha == $h
                        and (any(.pull_requests[]?; .number == $pr and .base.ref == $base)
                             or ($hb != "" and (.pull_requests | length) == 0 and .head_branch == $hb
                                 and ($base != "main" or ((.id | tostring) as $i | ($qa | index($i)) != null))))) | .id | tostring] as $ids
      | [$checks[].check_runs[]? | select(.name == $chk and .head_sha == $h and .app.slug == "github-actions")
         | select((rid) as $id | ($ids | index($id)) != null)]' || rc=1
  else rc=1; fi
  rm -rf "$tmp"
  return "$rc"
}
