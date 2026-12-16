#!/usr/bin/env bash
# Areas of one run of .github/workflows/verify.yml (job `changes`): decides WHAT CHANGED for this event and classifies
# it with scripts/ci-changes.sh. Which jobs then run is scripts/ci-verdict.sh --plan (constitution 8.0.0, VII.1).
# Ported from the `changes` step of mentoory's ci.yml and its scripts/ci-push-areas.sh.
#
#   scripts/ci-areas.sh       run from the checkout (see the fetch depth per event below)
# Environment: EVENT (github.event_name), REF (github.ref), SHA (github.sha), COMPLETO and NIGHTLY (workflow_dispatch
#   inputs: true|false|empty), GITHUB_REPOSITORY, and GH_TOKEN for `gh api` (the job needs `actions: read`).
# Prints the ci-changes.sh lines, then:
#   base=<sha>|all       what the diff was taken from (`all`: no diff, every area)
#   skip=true|false      true only on a weekday nightly whose develop commit is the last nightly's, and that one was
#                        green: nothing runs
#   tested=<sha>         the commit this run tests, every job checks it out; the nightly pins github.sha (so its
#                        artifact `nightly-develop-<sha>` names exactly what ran); empty = the event's own commit
#   reused=false|pr|develop  the reuse decision (scripts/ci-verdict.sh REUSED): `pr` on a push to develop whose merged PR
#                        had the same tree and a green verify (scripts/ci-reuse-pr.sh); `develop` on a push to main whose
#                        tree a green develop verify-push run had (scripts/ci-reuse-develop.sh); false otherwise
#   reuse_from=<text>    what was reused, for the summary (empty unless reused)
#   pr_since=<sha>|all   pull_request only: the previous green head diffed from (scripts/ci-pr-areas.sh)
# The changed paths go to stderr for the log.
#
#   pull_request        HEAD is the merge commit GitHub builds (checkout fetch-depth 2). scripts/ci-pr-areas.sh: only
#                       what changed since this PR's own last green verify (env PR_NUMBER, PR_HEAD, HEAD_REF, BASE_REF),
#                       else HEAD^1..HEAD, exactly what the PR changes against its current base. A HEAD without two
#                       parents -> every area.
#   push to develop     since the head of the last successful verify run of a push to develop (fetch-depth 0). Not
#                       `github.event.before`: a red or cancelled previous run would lose its changes. No usable green
#                       run (API error, none, not an ancestor: a force push) -> every area.
#                       Then scripts/ci-reuse-pr.sh: reused=pr when the merged PR's head has this tree and a green
#                       verify, and the last green develop run is the only parent (the fast lane is then skipped).
#   push to main        every area (the release; fetch-depth 0). Then scripts/ci-reuse-develop.sh: reused=develop when a
#                       green develop verify-push run had this tree and no later run with it went red (the fast lane,
#                       integration and accessibility are then skipped; e2e always runs). Any doubt: reused=false.
#   the nightly         a workflow_dispatch on develop with nightly=true (the `schedule` run only dispatches it, so the
#                       nightly runs develop's own workflow and scripts). Sunday (UTC; CI_WEEKDAY overrides `date -u +%u`
#                       for the tests): every area, never a skip. Monday to Saturday: scoped to what changed since the
#                       last nightly, read from scripts/lib/ci-nightly-runs.sh (the newest nightly that reached a verdict):
#                       when it was green on this very commit, skip=true; when it was green on an ancestor, only the areas
#                       changed since that commit; when it was red, none exists, it is not an ancestor or the API fails,
#                       every area. A nightly off develop runs every area and never skips (scripts/ci-verdict.sh rejects it).
#   workflow_dispatch   completo=true -> every area. On develop: as a push to develop. On main: every area. On another
#                       branch: since its merge base with origin/develop (fetch-depth 0); none -> every area.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/ci-nightly-runs.sh
. "$here/lib/ci-nightly-runs.sh"
event="${EVENT:?EVENT is required}" ref="${REF:-}" sha="${SHA:-}" completo="${COMPLETO:-false}" nightly="${NIGHTLY:-false}"
repo="${GITHUB_REPOSITORY:-}"
[ -n "$sha" ] || sha="$(git rev-parse HEAD)"

zero=0000000000000000000000000000000000000000
used_base="" reused=false reuse_from="" pr_since=""
# Bound on each reuse decision (the job has 5 minutes); a hang or a kill is a doubt: no reuse.
reuse_timeout="${CI_REUSE_TIMEOUT:-120}"
usable() { # <candidate> <tip>: a full sha that exists here and is an ancestor of <tip>
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] && [ "$1" != "$zero" ] &&
    git cat-file -e "$1^{commit}" 2>/dev/null && git merge-base --is-ancestor "$1" "$2" 2>/dev/null
}
everything() { # <reason>
  echo "ci-areas: $1: every area" >&2
  bash "$here/ci-changes.sh" --all
  echo "base=all"
  used_base=all
}
diff_from() { # <base> <tip>
  local changed
  # --no-renames: a move lists its old path too (a file moved out of apps/ still counts there).
  changed="$(git diff --no-renames --name-only "$1" "$2")"
  printf '%s\n' "$changed" >&2
  printf '%s\n' "$changed" | bash "$here/ci-changes.sh"
  echo "base=$1"
  used_base="$1"
}
# reuse_pr: after since_last_green_develop, whether the merged PR's green verify covers this exact tree.
reuse_pr() {
  local out
  [ "$used_base" != all ] || { echo "ci-areas: no reuse: no green develop base" >&2; return; }
  out="$(timeout --kill-after=5 "$reuse_timeout" bash "$here/ci-reuse-pr.sh" "$sha" "$used_base")" || out=""
  if [ "$out" = reused=true ]; then reused=pr reuse_from="the merged pull request of $sha (its green verify)"; fi
}
# reuse_develop: on a release, whether a green develop run covers this exact tree. Only the exact three lines
# reused=true, reuse_commit=<40 hex>, reuse_run=<digits> (any order, nothing else) count; anything else is a doubt.
reuse_develop() {
  local out code=0 line key value seen=" " r="" c="" n=""
  out="$(timeout --kill-after=5 "$reuse_timeout" bash "$here/ci-reuse-develop.sh" "$sha")" || code=$?
  [ "$code" = 0 ] || { echo "ci-areas: no reuse: the decision exited $code" >&2; return; }
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}" value="${line#*=}"
    if [ "$key" = "$line" ]; then echo "ci-areas: no reuse: unreadable line «$line»" >&2; return; fi
    case "$seen" in *" $key "*) echo "ci-areas: no reuse: repeated key «$key»" >&2; return ;; esac
    seen+="$key "
    case "$key" in
      reused) r="$value" ;; reuse_commit) c="$value" ;; reuse_run) n="$value" ;;
      *) echo "ci-areas: no reuse: unexpected key «$key»" >&2; return ;;
    esac
  done <<<"$out"
  [ "$r" = true ] && [[ "$c" =~ ^[0-9a-f]{40}$ ]] && [[ "$n" =~ ^[0-9]+$ ]] || return 0
  reused=develop reuse_from="develop $c (run $n)"
}
# Newest successful run of verify.yml of <event> on branch <branch> (and, when given, with run name <title>), by
# run_number (the API does not document its order). The query filters are re-applied here: the query string is not
# trusted. Prints the run's `<id> <head_sha>`, nothing when there is none; fails when gh fails.
last_green() { # <event> <branch> [<display title>]
  local out
  out="$(gh api "repos/$repo/actions/workflows/verify.yml/runs?branch=$2&event=$1&status=success&per_page=100")" || return 1
  jq -r --arg e "$1" --arg b "$2" --arg t "${3:-}" '[.workflow_runs[]? | select(.conclusion == "success" and .event == $e
      and .head_branch == $b and ($t == "" or .display_title == $t))] | sort_by(.run_number) | last
    | if . == null then empty else "\(.id) \(.head_sha)" end' <<<"$out"
}
since_last_green_develop() {
  local g green
  if ! g="$(last_green push develop)"; then everything "could not read the last green develop run"; return; fi
  green="${g#* }"
  if usable "$green" "$sha"; then diff_from "$green" "$sha"
  else everything "no usable last green develop run («${green}»)"; fi
}

skip=false tested=""
case "$event" in
  pull_request)
    out="$(bash "$here/ci-pr-areas.sh" "$(git rev-parse HEAD)" "${PR_NUMBER:-}" "${PR_HEAD:-}" "${HEAD_REF:-}" "${BASE_REF:-}")"
    printf '%s\n' "$out" | grep -v '^pr_since='
    pr_since="$(sed -n 's/^pr_since=//p' <<<"$out")" ;;
  push)
    case "$ref" in
      refs/heads/develop) since_last_green_develop; reuse_pr ;;
      refs/heads/main) everything "push to main (the release)"; reuse_develop ;;
      *) everything "push to ${ref}" ;;
    esac ;;
  workflow_dispatch)
    if [ "$nightly" = true ]; then
      tested="$sha" last=""
      weekday="${CI_WEEKDAY:-$(date -u +%u)}"
      if [ "$ref" != refs/heads/develop ]; then everything "a nightly off develop (${ref}) never skips"
      elif [ "$weekday" = 7 ]; then everything "Sunday nightly: the full suite"
      elif ! last="$(ci_nightly_last_verdict "$repo")"; then everything "could not read the previous nightlies"
      elif [ -z "$last" ]; then everything "no previous nightly reached a verdict"
      else
        read -r lid lconc lsha <<<"$last"
        if [ "$lconc" != success ]; then everything "the last nightly (run ${lid}) was red"
        elif [ "$lsha" = "$tested" ]; then
          echo "ci-areas: develop ${tested} already passed the nightly (run ${lid}): nothing to run" >&2
          skip=true
          bash "$here/ci-changes.sh" </dev/null
          echo "base=$tested"
        elif usable "$lsha" "$tested"; then
          echo "ci-areas: scoped nightly: since the last green nightly ${lsha} (run ${lid})" >&2
          diff_from "$lsha" "$tested"
        else everything "the last green nightly's commit «${lsha}» is not an ancestor of ${tested}"
        fi
      fi
    elif [ "$completo" = true ]; then everything "manual run, completo=true"
    else
      case "$ref" in
        refs/heads/develop) since_last_green_develop ;;
        refs/heads/main) everything "manual run on main" ;;
        *)
          if mb="$(git merge-base origin/develop "$sha" 2>/dev/null)" && usable "$mb" "$sha"; then diff_from "$mb" "$sha"
          else everything "manual run on ${ref}: no merge base with origin/develop"; fi ;;
      esac
    fi ;;
  *) everything "event ${event}" ;;
esac
echo "skip=$skip"
echo "tested=$tested"
echo "reused=$reused"
echo "reuse_from=$reuse_from"
[ "$event" != pull_request ] || echo "pr_since=${pr_since:-all}"
