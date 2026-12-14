#!/usr/bin/env bash
# Areas of a pull_request run of .github/workflows/verify.yml (job `changes`, through scripts/ci-areas.sh): only what
# changed since the last GREEN `verify` of the same PR, so a fix-loop push (Codex, review) does not re-run jobs whose
# inputs did not change. Without a usable previous green run it classifies the whole PR (HEAD^1..HEAD, as before).
# Ported from mentoory's scripts/ci-pr-areas.sh (#175).
#   scripts/ci-pr-areas.sh <merge sha> <pr number> <head sha> <head ref> <base ref>
#   run from the checkout of the merge commit (fetch-depth 2); GH_TOKEN, GITHUB_REPOSITORY (the job needs
#   `actions: read` for runs and jobs, `checks: read` for annotations, `contents: read` for compare)
# Prints the scripts/ci-changes.sh lines, `base=<sha>` (the merge's first parent, or the green tree diffed from) or
# `base=all`, and `pr_since=<H0|all>` (the previous green head it diffed from, or all). On stderr, and in
# $CI_PR_MARKER_FILE when set, the marker `head=<H> base=<B> mergebase=<M> tree=<T>` of THIS run: verify.yml publishes
# it as a `ci-pr-tested` notice annotation of the `changes` job, which the next run of the PR reads.
#
# How. A PR run tests the merge ref, whose tree T is what its jobs saw. The next run takes the newest completed
# pull_request run of the same PR (pull_requests[].number) AGAINST THE SAME BASE (pull_requests[].base.ref: a retarget
# starts over) whose job named exactly `verify` succeeded in its latest attempt, reads its marker (H0, B0, M0, T0),
# rebuilds the merge with `git merge-tree --write-tree --merge-base=M0 B0 H0`, and uses it only if that tree IS T0.
# Areas = ci-changes.sh(paths that differ between T0 and this run's tree, rename detection off). Each green run
# certifies its whole tree this way, by induction from the first full one, so scripts/ci-reuse-pr.sh (the develop push
# reusing the PR's verify) still rests on a tree that passed every fast-lane job. If the diff (narrowed or whole) touches
# CI itself (.github/workflows/, scripts/ci-*.sh, scripts/lib/ci-ok-runs.sh) every area runs. Any doubt (API or git error,
# missing marker, a merge that does not rebuild to T0) classifies the whole PR: never fewer checks by error.
set -uo pipefail
merge="${1:-}" pr="${2:-}" head="${3:-}" head_ref="${4:-}" base_ref="${5:-}"
repo="${GITHUB_REPOSITORY:-}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hex() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
tmp="$(mktemp -d)"

base="$(git rev-parse --verify --quiet "$merge^1" 2>/dev/null || true)"
tree="$(git rev-parse --verify --quiet "$merge^{tree}" 2>/dev/null || true)"
mergebase=""
if hex "$head" && hex "$base" && [ -n "$repo" ]; then
  mergebase="$(gh api "repos/$repo/compare/$base...$head" --jq '.merge_base_commit.sha // ""' 2>/dev/null || true)"
fi

finish() { # <pr_since>
  local line="head=${head:-?} base=${base:-?} mergebase=${mergebase:-?} tree=${tree:-?}"
  echo "ci-pr-tested $line" >&2
  if [ -n "${CI_PR_MARKER_FILE:-}" ]; then echo "$line" > "$CI_PR_MARKER_FILE"; fi
  echo "pr_since=$1"
  rm -rf "$tmp"
  exit 0
}
# classify: the areas of $tmp/changed; a change to CI itself (another workflow, a CI script) runs every area, since the
# classifier rules alone would send it to lint and test-scripts.
classify() {
  cat "$tmp/changed" >&2
  if grep -qE '^(\.github/workflows/|scripts/ci-[^/]*\.sh$|scripts/lib/ci-ok-runs\.sh$)' "$tmp/changed"; then
    echo "ci-pr-areas: CI itself changed: every area" >&2
    # `--all` leaves pipeline=false; keep what the paths say (verify.yml or a CI script: the PR also runs e2e).
    local pipeline
    pipeline="$(bash "$here/ci-changes.sh" < "$tmp/changed" | sed -n 's/^pipeline=//p')"
    bash "$here/ci-changes.sh" --all | sed "s/^pipeline=false\$/pipeline=${pipeline:-true}/"
  else
    bash "$here/ci-changes.sh" < "$tmp/changed"
  fi
}
whole() { # <reason>: classify the whole PR (HEAD^1..HEAD of the merge commit)
  echo "ci-pr-areas: whole PR: $1" >&2
  if hex "$base" && git rev-parse -q --verify "$merge^2" >/dev/null 2>&1 &&
    git diff --no-renames --name-only "$base" "$merge" > "$tmp/changed" 2>/dev/null; then
    classify
    echo "base=$base"
  else
    echo "ci-pr-areas: the checkout is not a usable merge commit: every area" >&2
    bash "$here/ci-changes.sh" --all
    echo "base=all"
  fi
  finish all
}

hex "$merge" || whole "merge sha «$merge» is not a full sha"
[[ "$pr" =~ ^[0-9]+$ ]] || whole "PR number «$pr» is not a number"
hex "$head" || whole "head sha «$head» is not a full sha"
hex "$base" || whole "cannot read the base (first parent of $merge)"
git rev-parse -q --verify "$merge^2" >/dev/null 2>&1 || whole "$merge is not a merge commit"
hex "$mergebase" || whole "cannot read the merge base of $head and $base"
[ -n "$head_ref" ] || whole "empty head ref"
[ -n "$base_ref" ] || whole "empty base ref"
[ -n "$repo" ] || whole "GITHUB_REPOSITORY is empty"
hex "$tree" || whole "cannot read the tree of $merge"

# Runs of this PR's branch, every page; filtered here (the query string is not trusted): event pull_request, completed,
# this PR number and this base ref; newest first by run_number, then id.
gh api --paginate "repos/$repo/actions/workflows/verify.yml/runs?event=pull_request&branch=$(jq -rn --arg b "$head_ref" '$b | @uri')&status=completed&per_page=100" \
  > "$tmp/pages" 2>/dev/null || whole "cannot list the runs of #$pr"
runs="$(jq -rs --argjson pr "$pr" --arg b "$base_ref" --arg hr "$head_ref" '[.[].workflow_runs[]?
    | select(.event == "pull_request" and .status == "completed" and .head_branch == $hr
             and any(.pull_requests[]?; .number == $pr and .base.ref == $b))]
  | unique_by(.id) | sort_by(.run_number, .id) | reverse | .[].id' "$tmp/pages" 2>/dev/null)" ||
  whole "cannot read the runs of #$pr"
marker=""
for run in $runs; do
  [[ "$run" =~ ^[0-9]+$ ]] || whole "unreadable run id «$run»"
  # filter=latest (the default): the jobs of the run's latest attempt; a re-run to red is not green.
  jobs="$(gh api --paginate "repos/$repo/actions/runs/$run/jobs?per_page=100" 2>/dev/null |
    jq -s '[.[].jobs[]? | {name, conclusion, id}]' 2>/dev/null)" || whole "cannot read the jobs of run $run"
  jq -e 'any(.[]; .name == "verify" and .conclusion == "success")' <<<"$jobs" > /dev/null 2>&1 || continue
  changes_job="$(jq -r '[.[] | select(.name == "changes")][0].id // ""' <<<"$jobs")"
  [[ "$changes_job" =~ ^[0-9]+$ ]] || whole "run $run has no «changes» job"
  # The marker: the job's `ci-pr-tested` annotation (a job id is its check run id).
  marker="$(gh api --paginate "repos/$repo/check-runs/$changes_job/annotations?per_page=100" 2>/dev/null |
    jq -rs '[.[][]? | select(.title == "ci-pr-tested") | .message] | .[]' 2>/dev/null |
    grep -oE '^head=[0-9a-f]{40} base=[0-9a-f]{40} mergebase=[0-9a-f]{40} tree=[0-9a-f]{40}$' | tail -n 1)" ||
    whole "the last green run ($run) has no ci-pr-tested annotation"
  break
done
[ -n "$marker" ] || whole "no green verify run of #$pr against $base_ref yet"
read -r h0 b0 m0 t0 < <(sed -E 's/head=([0-9a-f]+) base=([0-9a-f]+) mergebase=([0-9a-f]+) tree=([0-9a-f]+)/\1 \2 \3 \4/' <<<"$marker")

for c in "$h0" "$b0" "$m0"; do
  git cat-file -e "$c^{commit}" 2>/dev/null || git fetch --quiet --no-tags --depth=1 origin "$c" 2>/dev/null ||
    whole "cannot fetch $c"
done
rebuilt="$(git merge-tree --write-tree --merge-base="$m0" "$b0" "$h0" 2>/dev/null | head -n 1)" ||
  whole "cannot rebuild the merge of $h0 into $b0"
[ "$rebuilt" = "$t0" ] || whole "the rebuilt merge ($rebuilt) is not the tree the green run tested ($t0)"
git diff --no-renames --name-only "$t0" "$tree" > "$tmp/changed" 2>/dev/null || whole "cannot diff $t0..$tree"
echo "ci-pr-areas: since the last green run of #$pr (head $h0, tree $t0):" >&2
classify
echo "base=$t0"
finish "$h0"
