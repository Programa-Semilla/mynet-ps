#!/usr/bin/env bash
# Areas of one run of .github/workflows/verify.yml (job `changes`): decides WHAT CHANGED for this event and classifies
# it with scripts/ci-changes.sh. Which jobs then run is scripts/ci-verdict.sh --plan (constitution 8.0.0, VII.1).
# Ported from the `changes` step of mentoory's ci.yml and its scripts/ci-push-areas.sh.
#
#   scripts/ci-areas.sh       run from the checkout (see the fetch depth per event below)
# Environment: EVENT (github.event_name), REF (github.ref), SHA (github.sha), COMPLETO (workflow_dispatch input:
#   true|false|empty), GITHUB_REPOSITORY, and GH_TOKEN for `gh api` (the job needs `actions: read`).
# Prints the ci-changes.sh lines, then:
#   base=<sha>|all       what the diff was taken from (`all`: no diff, every area)
#   skip=true|false      true only on a nightly whose develop commit equals the last green nightly's: nothing runs
#   tested=<sha>         the commit this run tests, every job checks it out (on schedule the develop HEAD, which is NOT
#                        github.sha: a scheduled run starts on the default branch, main); empty = the event's own commit
# The changed paths go to stderr for the log.
#
#   pull_request        HEAD is the merge commit GitHub builds (checkout fetch-depth 2): HEAD^1..HEAD is exactly what
#                       the PR changes against its current base. A HEAD without two parents -> every area.
#                       (Phase 2 hook: «only what changed since this PR's own last green verify» narrows `base` here.)
#   push to develop     since the head of the last successful verify run of a push to develop (fetch-depth 0). Not
#                       `github.event.before`: a red or cancelled previous run would lose its changes. No usable green
#                       run (API error, none, not an ancestor: a force push) -> every area.
#                       (Phase 2 hook: reuse of the merged PR's green verify when the trees are equal.)
#   push to main        every area (the release; phase 2 hook: reuse of a green develop run with the same tree).
#   schedule            the nightly: HEAD is develop (checkout ref develop). Every area, unless the last successful
#                       scheduled run carries the artifact `nightly-develop-<this sha>`: then skip=true.
#   workflow_dispatch   completo=true -> every area. On develop: as a push to develop. On main: every area. On another
#                       branch: since its merge base with origin/develop (fetch-depth 0); none -> every area.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
event="${EVENT:?EVENT is required}" ref="${REF:-}" sha="${SHA:-}" completo="${COMPLETO:-false}"
repo="${GITHUB_REPOSITORY:-}"
[ -n "$sha" ] || sha="$(git rev-parse HEAD)"

zero=0000000000000000000000000000000000000000
usable() { # <candidate> <tip>: a full sha that exists here and is an ancestor of <tip>
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] && [ "$1" != "$zero" ] &&
    git cat-file -e "$1^{commit}" 2>/dev/null && git merge-base --is-ancestor "$1" "$2" 2>/dev/null
}
everything() { # <reason>
  echo "ci-areas: $1: every area" >&2
  bash "$here/ci-changes.sh" --all
  echo "base=all"
}
diff_from() { # <base> <tip>
  local changed
  # --no-renames: a move lists its old path too (a file moved out of apps/ still counts there).
  changed="$(git diff --no-renames --name-only "$1" "$2")"
  printf '%s\n' "$changed" >&2
  printf '%s\n' "$changed" | bash "$here/ci-changes.sh"
  echo "base=$1"
}
# Newest successful run of verify.yml for <query>, by run_number (the API does not document its order). Prints the
# run's `<id> <head_sha>`, nothing when there is none; fails when gh fails.
last_green() { # <query string>
  local out
  out="$(gh api "repos/$repo/actions/workflows/verify.yml/runs?$1&status=success&per_page=100")" || return 1
  jq -r '[.workflow_runs[]? | select(.conclusion == "success")] | sort_by(.run_number) | last
    | if . == null then empty else "\(.id) \(.head_sha)" end' <<<"$out"
}
since_last_green_develop() {
  local g green
  if ! g="$(last_green 'branch=develop&event=push')"; then everything "could not read the last green develop run"; return; fi
  green="${g#* }"
  if usable "$green" "$sha"; then diff_from "$green" "$sha"
  else everything "no usable last green develop run («${green}»)"; fi
}

skip=false tested=""
case "$event" in
  pull_request)
    if git rev-parse -q --verify "HEAD^2" >/dev/null 2>&1 && git rev-parse -q --verify "HEAD^1" >/dev/null; then
      diff_from "$(git rev-parse HEAD^1)" "$(git rev-parse HEAD)"
    else everything "the pull_request checkout is not a merge commit"; fi ;;
  push)
    case "$ref" in
      refs/heads/develop) since_last_green_develop ;;
      *) everything "push to ${ref}" ;;
    esac ;;
  schedule)
    tested="$(git rev-parse HEAD)"
    prev=""
    if g="$(last_green 'event=schedule')" && [ -n "$g" ]; then
      if names="$(gh api "repos/$repo/actions/runs/${g%% *}/artifacts?per_page=100" --jq '.artifacts[]?.name')"; then
        prev="$(grep -xE 'nightly-develop-[0-9a-f]{40}' <<<"$names" | head -1 | sed 's/^nightly-develop-//')" || true
      fi
    fi
    if [ -n "$prev" ] && [ "$prev" = "$tested" ]; then
      echo "ci-areas: develop ${tested} already passed the nightly (run ${g%% *}): nothing to run" >&2
      skip=true
      bash "$here/ci-changes.sh" </dev/null
      echo "base=$tested"
    else
      everything "nightly of develop ${tested} (last green nightly: ${prev:-none})"
    fi ;;
  workflow_dispatch)
    if [ "$completo" = true ]; then everything "manual run, completo=true"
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
