#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-pr-areas.sh on a throwaway repository with a fake `gh` that ignores query filters (the script's own
# filtering is what is tested): narrowing to what changed since the PR's last green `verify` (marker rebuilt with
# git merge-tree), and every fallback to the whole PR. Near misses: a run of another PR, a run against another base
# (retarget), a newer red run, a re-run whose latest attempt is red, run order (newest by run_number, not list order),
# pagination, a `verify-push` job standing in for `verify`, an annotation with a longer title, a marker whose tree does
# not rebuild, a CI file changed since the green run (and scripts/cix.sh, which is not one), an unfetchable commit, gh failing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-pr-areas.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$work/bin" "$work/fix"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
args="$*"
echo "$args" >> "$FIX/calls"
case "$args" in
  *"/compare/"*) jq -r '.merge_base_commit.sha // ""' "$FIX/compare.json" ;;
  *"/actions/workflows/verify.yml/runs?"*) cat "$FIX/runs.json" ;;
  *"/actions/runs/"*"/jobs"*) id="$(sed -E 's#.*/actions/runs/([0-9]+)/jobs.*#\1#' <<<"$args")"; cat "$FIX/jobs-$id.json" ;;
  *"/check-runs/"*"/annotations"*) id="$(sed -E 's#.*/check-runs/([0-9]+)/annotations.*#\1#' <<<"$args")"; cat "$FIX/ann-$id.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
export FIX="$work/fix" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r

git init -q --bare -b develop "$work/origin.git"
git init -q -b develop "$work/repo"; cd "$work/repo"
git config user.email t@x.test; git config user.name t
git remote add origin "$work/origin.git"
commit() { mkdir -p "$(dirname "$1")"; echo "$RANDOM$RANDOM" >> "$1"; git add -A; git commit -qm "$1"; git rev-parse HEAD; }
mergeof() { git commit-tree "$(git merge-tree --write-tree "$1" "$2")" -p "$1" -p "$2" -m merge; } # <base> <head>
c0="$(commit README.md)"
git checkout -q -b feat
f1="$(commit apps/web/x.ts)"
f2="$(commit docs/guide.md)"
m1="$(mergeof "$c0" "$f1")"; t1="$(git rev-parse "$m1^{tree}")"
m2="$(mergeof "$c0" "$f2")"; t2="$(git rev-parse "$m2^{tree}")"
git push -q origin "$c0:refs/heads/develop" "$f2:refs/heads/feat"
echo "{\"merge_base_commit\": {\"sha\": \"$c0\"}}" > "$FIX/compare.json"

run() { # <id> <run_number> <pr> <base ref> [head branch]
  echo "{\"id\": $1, \"run_number\": $2, \"event\": \"pull_request\", \"status\": \"completed\", \"head_branch\": \"${5:-feat}\",
    \"pull_requests\": [{\"number\": $3, \"base\": {\"ref\": \"$4\"}}]}"
}
runs() { echo "{\"total_count\": $#, \"workflow_runs\": [$(IFS=,; echo "$*")]}" > "$FIX/runs.json"; }
jobs() { # <run id> <verify conclusion> [verify job name]
  echo "{\"jobs\": [{\"name\": \"changes\", \"conclusion\": \"success\", \"id\": $(($1 * 10))},
    {\"name\": \"${3:-verify}\", \"conclusion\": \"$2\", \"id\": $(($1 * 10 + 1))}]}" > "$FIX/jobs-$1.json"
}
ann() { # <run id> <head> <base> <mergebase> <tree> [title]
  echo "[{\"title\": \"${6:-ci-pr-tested}\", \"message\": \"head=$2 base=$3 mergebase=$4 tree=$5\"}]" > "$FIX/ann-$(($1 * 10)).json"
}
# areas <merge> <head> [base ref]: the true areas, then base= and pr_since=
areas() {
  CI_PR_MARKER_FILE="$work/marker" bash "$script" "$1" 100 "$2" feat "${3-develop}" 2>"$work/err" |
    awk -F= '$2 == "true" {a = a $1 " "} $1 ~ /^(base|pr_since)$/ {o = o $0 " "} END {print a "| " o}'
}
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2» ($(tr '\n' ' ' < "$work/err" | cut -c1-400))"; }
WHOLE="typecheck lint unit component build accessibility e2e | base=$c0 pr_since=all "
SINCE="lint | base=$t1 pr_since=$f1 "
ALL="typecheck lint unit component contract migrations build integration accessibility e2e scripts"

git checkout -q --detach "$m2"
runs "$(run 7 1 100 develop)"; jobs 7 success; ann 7 "$f1" "$c0" "$c0" "$t1"
eq 'green run of this PR: only what changed since its tree (docs: lint)' "$(areas "$m2" "$f2")" "$SINCE"
eq 'the marker of this run is written' "$(cat "$work/marker")" "head=$f2 base=$c0 mergebase=$c0 tree=$t2"
runs
eq 'no run yet: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
runs "$(run 7 1 101 develop)"
eq 'near miss: the green run belongs to PR #101: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
runs "$(run 7 1 100 main)"
eq 'retarget: the green run was against main, this one develop: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
runs "$(run 7 1 100 develop feat-old)"
eq 'near miss: a run of another head branch: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
runs "$(run 7 1 100 develop)"; jobs 7 failure
eq 'the only run is red (or its latest attempt is): the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
jobs 7 success verify-push
eq 'near miss: a green verify-push job is not verify: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
jobs 7 success; ann 7 "$f1" "$c0" "$c0" "$t1" ci-pr-tested-x
eq 'near miss: an annotation titled ci-pr-tested-x: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
ann 7 "$f1" "$c0" "$c0" "$t2"
eq 'a marker whose merge does not rebuild to its tree: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
ann 7 1111111111111111111111111111111111111111 "$c0" "$c0" "$t1"
eq 'a marker head that cannot be fetched: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
ann 7 "$f1" "$c0" "$c0" "$t1"

# newest green by run_number, not list order; a newer red run is passed over
runs "$(run 7 1 100 develop)" "$(run 9 3 100 develop)" "$(run 8 2 100 develop)"
jobs 9 failure; ann 9 "$f2" "$c0" "$c0" "$t2"
jobs 8 success; ann 8 "$f2" "$c0" "$c0" "$t2"
eq 'newest GREEN run by run_number (8, listed last) wins over 7; red 9 is passed over: nothing changed' \
  "$(areas "$m2" "$f2")" "| base=$t2 pr_since=$f2 "
printf '%s\n' "{\"total_count\": 2, \"workflow_runs\": [$(run 7 1 101 develop)]}" \
  "{\"total_count\": 2, \"workflow_runs\": [$(run 7 1 100 develop)]}" > "$FIX/runs.json"
eq 'pagination: the green run only on page 2' "$(areas "$m2" "$f2")" "$SINCE"

# CI itself changed since the green run: every area; scripts/cix.sh is not CI
git checkout -q feat
f3="$(commit scripts/ci-changes.sh)"; m3="$(mergeof "$c0" "$f3")"
git checkout -q feat; git reset -q --hard "$f2"; f4="$(commit scripts/cix.sh)"; m4="$(mergeof "$c0" "$f4")"
git checkout -q feat; git reset -q --hard "$f2"; f5="$(commit .github/workflows/other.yml)"; m5="$(mergeof "$c0" "$f5")"
runs "$(run 7 1 100 develop)"
ann 7 "$f2" "$c0" "$c0" "$t2"
git checkout -q --detach "$m3"
eq 'scripts/ci-changes.sh changed since the green run: every area, and pipeline (the PR runs e2e)' "$(areas "$m3" "$f3")" "$ALL pipeline | base=$t2 pr_since=$f2 "
git checkout -q --detach "$m4"
eq 'near miss: scripts/cix.sh is not a CI file: scripts and lint' "$(areas "$m4" "$f4")" "lint scripts | base=$t2 pr_since=$f2 "
git checkout -q --detach "$m5"
eq 'another workflow changed since the green run: every area, pipeline false (no e2e on the PR)' "$(areas "$m5" "$f5")" "$ALL | base=$t2 pr_since=$f2 "

runs
git checkout -q --detach "$m3"
eq 'first run (whole PR) touching scripts/ci-changes.sh: every area and pipeline' "$(areas "$m3" "$f3")" "$ALL pipeline | base=$c0 pr_since=all "
git checkout -q --detach "$m4"
eq 'first run (whole PR), near miss scripts/cix.sh: the PR areas plus scripts, not every area' "$(areas "$m4" "$f4")" "typecheck lint unit component build accessibility e2e scripts | base=$c0 pr_since=all "
runs "$(run 7 1 100 develop)"
git checkout -q --detach "$m2"
touch "$FIX/fail"
eq 'gh fails: the whole PR' "$(areas "$m2" "$f2")" "$WHOLE"
rm "$FIX/fail"
eq 'not a merge commit: every area' "$(areas "$f2" "$f2")" "$ALL | base=all pr_since=all "
eq 'empty base ref: the whole PR' "$(areas "$m2" "$f2" '')" "$WHOLE"

: > "$FIX/calls"
bash "$script" "$m2" 100 "$f2" 'feat/a&b+c d' develop >/dev/null 2>&1 || true
grep -qF 'runs?event=pull_request&branch=feat%2Fa%26b%2Bc%20d&status=completed' "$FIX/calls" &&
  ok 'the head branch is URL-encoded in the runs query' || ko "branch not encoded: $(grep -F 'runs?' "$FIX/calls")"

[ "$fails" = 0 ] || { echo "ci-pr-areas.test: $fails failed"; exit 1; }
echo "ci-pr-areas.test: all passed"
