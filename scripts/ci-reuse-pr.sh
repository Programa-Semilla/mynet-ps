#!/usr/bin/env bash
# Whether a push to develop can skip the fast lane (typecheck, lint, test-unit, test-component, contract, migrations by
# area, build, test-scripts) because the pull request it merged already passed it on the SAME TREE (job `changes` of
# .github/workflows/verify.yml, through scripts/ci-areas.sh). Integration and accessibility never reuse: they do not run
# on pull requests. Ported from mentoory's scripts/ci-reuse-pr.sh (#173).
#   scripts/ci-reuse-pr.sh <sha> <base>   run from the repository (full history: fetch-depth 0); GH_TOKEN, GITHUB_REPOSITORY
#   (the job needs `pull-requests: read` for commits/<sha>/pulls, `checks: read` and `actions: read` for scripts/lib/ci-ok-runs.sh)
# Prints `reused=true` only when ALL of these hold, else `reused=false` (the reason goes to stderr):
#   1. <base> (the last green develop push run, from scripts/ci-areas.sh) is the ONLY parent of <sha>: the push changes
#      exactly what one squash-merged PR changed. A base further back (a red or cancelled run in between) carries other
#      merges whose fast lane never ran together with this one.
#   2. <sha> is the merge commit of a merged PR into develop, that PR's head (refs/pull/N/head, still the merged head) has
#      the SAME TREE as <sha>, and <base> is an ancestor of the head. The develop a PR run merged with is then an ancestor
#      of the head, so that run's merge ref had the head's tree. A PR whose branch did not contain the latest develop
#      (PR #39: head tree differs from the squash) never reuses: reuse only fires for up-to-date PRs.
#   3. The `verify` check runs of that head that belong to `pull_request` runs of THAT PR against develop
#      (scripts/lib/ci-ok-runs.sh, with the head branch: after the merge GitHub empties a run's `pull_requests`) are all
#      completed and every one at the latest completed_at succeeded (a re-run adds a second `verify`; a tie with a failure
#      is not green). None, or a red latest, never reuses.
# Any API or git error prints reused=false: a doubt always runs the fast lane. Exit code is always 0.
set -uo pipefail
sha="${1:-}" base="${2:-}"
repo="${GITHUB_REPOSITORY:-}"

no() { echo "ci-reuse-pr: no reuse: $1" >&2; echo "reused=false"; exit 0; }
hex() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
# shellcheck source=scripts/lib/ci-ok-runs.sh
if ! { . "$(dirname "${BASH_SOURCE[0]}")/lib/ci-ok-runs.sh" && declare -F ci_ok_runs >/dev/null; } 2>/dev/null; then
  no "cannot load scripts/lib/ci-ok-runs.sh"
fi

hex "$sha" || no "sha «$sha» is not a full sha"
hex "$base" || no "base «$base» is not a full sha (no green develop run to compare with)"
[ -n "$repo" ] || no "GITHUB_REPOSITORY is empty"

parents="$(git rev-list --parents -n 1 "$sha" 2>/dev/null)" || no "cannot read the parents of $sha"
read -r _ p1 p2 <<<"$parents"
[ -z "${p2:-}" ] || no "$sha is a merge commit (two parents), not a squash"
[ "${p1:-}" = "$base" ] || no "the last green run ($base) is not the parent of $sha (${p1:-none}): other merges are untested together"

pr="$(gh api "repos/$repo/commits/$sha/pulls" \
  --jq "[.[] | select(.merge_commit_sha == \"$sha\" and .merged_at != null and .base.ref == \"develop\")][0]
    | \"\\(.number) \\(.head.sha) \\(.head.ref)\"" 2>/dev/null)" || no "cannot list the pull requests of $sha"
read -r number head head_ref <<<"$pr"
if ! [[ "${number:-}" =~ ^[0-9]+$ ]] || ! hex "${head:-}" || [ -z "${head_ref:-}" ]; then
  no "$sha is not the merge commit of a merged pull request into develop («$pr»)"
fi

git fetch --quiet --no-tags origin "+refs/pull/$number/head:refs/ci/pr-head" 2>/dev/null || no "cannot fetch the head of #$number"
[ "$(git rev-parse refs/ci/pr-head 2>/dev/null)" = "$head" ] || no "refs/pull/$number/head is not the merged head $head"
tree_push="$(git rev-parse "$sha^{tree}" 2>/dev/null)" || no "cannot read the tree of $sha"
tree_head="$(git rev-parse "$head^{tree}" 2>/dev/null)" || no "cannot read the tree of $head"
git merge-base --is-ancestor "$base" "$head" 2>/dev/null ||
  no "the parent $base is not an ancestor of the head of #$number ($head): the PR run may have tested another merge tree"
[ "$tree_push" = "$tree_head" ] || no "the tree of $sha differs from the head of #$number ($head): it did not contain the develop it merged into"

checks="$(ci_ok_runs "$repo" "$head" "$number" develop "$head_ref" 2>/dev/null)" || no "cannot read the verify checks of $head"
verdict="$(jq -r 'if type != "array" then "error"
  elif length == 0 then "missing"
  elif any(.[]; .status != "completed" or .completed_at == null) then "pending"
  else (map(.completed_at) | max) as $m
    | if all(.[] | select(.completed_at == $m); .conclusion == "success") then "success" else "not green at the latest" end
  end' <<<"$checks" 2>/dev/null)" || verdict=error
[ "$verdict" = success ] || no "verify of the head of #$number ($head) is «$verdict», not success"

echo "ci-reuse-pr: reuse the fast lane of #$number (head $head, same tree, verify green)" >&2
echo "reused=true"
