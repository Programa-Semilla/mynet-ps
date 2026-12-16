#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-reuse-pr.sh on a throwaway repository with a local «origin» (refs/pull/N/head) and a fake `gh` that
# ignores query filters (so the script's own filtering is what is tested). Near misses: a run of another PR or another
# base, a run whose pull_requests was emptied after the merge (matched by head branch), a re-run red→green and
# green→red, a tie with a failure, a `verify` of another app, a pending one, a page-2-only run (pagination), a parent
# that is not the last green run, a head that did not contain develop (same as PR #39), a PR merged into main, a moved
# refs/pull/N/head, a merge commit, and gh failing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-reuse-pr.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$work/bin" "$work/fix"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
[ "$1" = api ] || exit 1
jqx="" ; [ "${3:-}" = --jq ] && jqx="$4"
out() { if [ -n "$jqx" ]; then jq -r "$jqx" "$1"; else cat "$1"; fi; }
case "$2" in
  *"/commits/"*"/pulls"*) out "$FIX/pulls.json" ;;
  *"/actions/runs?head_sha="*) cat "$FIX/runs.json" ;;          # --paginate: pages concatenated
  *"/commits/"*"/check-runs"*) cat "$FIX/checks.json" ;;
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
c0="$(commit README.md)"
git checkout -q -b feat; h1="$(commit apps/web/x.ts)"
git checkout -q develop
squash() { git commit-tree "$1^{tree}" -p "$2" -m squash; } # <tree source> <parent>
s="$(squash "$h1" "$c0")"
other="$(commit docs/other.md)"                              # a develop commit the head of feat does not contain
s_stale="$(git commit-tree "$(git merge-tree --write-tree "$other" "$h1")" -p "$other" -m squash-stale)"
s_diff="$(git commit-tree "$other^{tree}" -p "$c0" -m squash-other-tree)" # parent c0, a tree that is not the head's
m2="$(git commit-tree "$h1^{tree}" -p "$c0" -p "$h1" -m merge)"
git push -q origin "$h1:refs/pull/7/head" "$other:refs/heads/develop"

pulls() { # <number> <merge sha> <head sha> <head ref> <base ref>
  jq -n --argjson n "$1" --arg m "$2" --arg h "$3" --arg r "$4" --arg b "$5" \
    '[{number: 99, merge_commit_sha: $m, merged_at: null, head: {sha: $h, ref: $r}, base: {ref: $b}},
      {number: $n, merge_commit_sha: $m, merged_at: "2026-12-01T00:00:00Z", head: {sha: $h, ref: $r}, base: {ref: $b}}]' > "$FIX/pulls.json"
}
run_obj() { # <id> <pr number|-> <base ref> <head branch> [name] [event]
  local prs='[]'
  [ "$2" = - ] || prs="[{\"number\": $2, \"base\": {\"ref\": \"$3\"}}]"
  echo "{\"id\": $1, \"name\": \"${5:-verify}\", \"event\": \"${6:-pull_request}\", \"head_sha\": \"$h1\", \"head_branch\": \"$4\", \"pull_requests\": $prs}"
}
runs() { echo "{\"total_count\": $#, \"workflow_runs\": [$(IFS=,; echo "$*")]}" > "$FIX/runs.json"; }
chk() { # <run id> <status> <conclusion> <completed_at> [name] [app]
  echo "{\"name\": \"${5:-verify}\", \"head_sha\": \"$h1\", \"status\": \"$2\", \"conclusion\": \"$3\", \"completed_at\": \"$4\", \"app\": {\"slug\": \"${6:-github-actions}\"}, \"details_url\": \"https://github.com/o/r/actions/runs/$1/job/5\"}"
}
checks() { echo "{\"total_count\": $#, \"check_runs\": [$(IFS=,; echo "$*")]}" > "$FIX/checks.json"; }
decide() { bash "$script" "$1" "$2" 2>"$work/err"; }
is() { # <name> <expected> <sha> <base>
  local got; got="$(decide "$3" "$4")"
  [ "$got" = "reused=$2" ] && ok "$1" || ko "$1: expected reused=$2, got «$got» ($(tr '\n' ' ' < "$work/err"))"
}
T1=2026-12-01T10:00:00Z T2=2026-12-01T11:00:00Z

pulls 7 "$s" "$h1" feat develop
runs "$(run_obj 100 - develop feat)"
checks "$(chk 100 completed success $T1)"
is 'merged PR, branch deleted (pull_requests empty, head branch matches), same tree, verify green: reuse' true "$s" "$c0"
runs "$(run_obj 100 7 develop feat)"
is 'pull_requests populated with this PR and base develop: reuse' true "$s" "$c0"
runs "$(run_obj 100 8 develop feat)"
is 'near miss: the run belongs to another PR (#8): no reuse' false "$s" "$c0"
runs "$(run_obj 100 7 main feat)"
is 'near miss: the run was for base main (retargeted): no reuse' false "$s" "$c0"
runs "$(run_obj 100 - develop feat-2)"
is 'near miss: empty pull_requests but another head branch (feat-2): no reuse' false "$s" "$c0"
runs "$(run_obj 100 - develop feat verify push)"
is 'near miss: a push run of the same head does not count' false "$s" "$c0"
printf '%s\n' "{\"total_count\": 2, \"workflow_runs\": [$(run_obj 90 8 develop feat)]}" \
  "{\"total_count\": 2, \"workflow_runs\": [$(run_obj 100 7 develop feat)]}" > "$FIX/runs.json"
is 'pagination: the PR run is only on page 2: reuse' true "$s" "$c0"

runs "$(run_obj 100 - develop feat)"
checks "$(chk 100 completed failure $T1)" "$(chk 100 completed success $T2)"
is 're-run: red attempt then green attempt (latest green): reuse' true "$s" "$c0"
checks "$(chk 100 completed success $T1)" "$(chk 100 completed failure $T2)"
is 're-run: green attempt then red attempt: no reuse' false "$s" "$c0"
checks "$(chk 100 completed success $T2)" "$(chk 100 completed failure $T2)"
is 'tie at the latest completed_at with a failure: no reuse' false "$s" "$c0"
checks "$(chk 100 completed success $T1)" "$(chk 100 in_progress null null)"
is 'a pending verify: no reuse' false "$s" "$c0"
checks "$(chk 100 completed success $T1 verify other-app)"
is 'a verify of another app does not count: no reuse' false "$s" "$c0"
checks "$(chk 100 completed success $T1 verify-push)" "$(chk 100 completed success $T1 verifyx)"
is 'near miss check names (verify-push, verifyx): no reuse' false "$s" "$c0"
checks "$(chk 101 completed success $T1)"
is 'a green verify of another run id: no reuse' false "$s" "$c0"

checks "$(chk 100 completed success $T1)"
is 'the parent is not the last green run: no reuse' false "$s" "$other"
pulls 7 "$s_stale" "$h1" feat develop
is 'head did not contain develop (tree differs from the squash, as PR #39): no reuse' false "$s_stale" "$other"
pulls 7 "$s_diff" "$h1" feat develop
is 'parent is the green base and an ancestor of the head, but the tree differs: no reuse' false "$s_diff" "$c0"
grep -q 'tree of' "$work/err" && ok '… and it says so (tree)' || ko "tree reason: $(cat "$work/err")"
pulls 7 "$s" "$h1" feat main
is 'a PR merged into main: no reuse' false "$s" "$c0"
pulls 7 "$s" "$other" feat develop
is 'refs/pull/7/head is not the merged head: no reuse' false "$s" "$c0"
pulls 7 "$m2" "$h1" feat develop
is 'a merge commit (two parents): no reuse' false "$m2" "$c0"
pulls 7 "$s" "$h1" feat develop
is 'not a full sha: no reuse' false "${s:0:12}" "$c0"
is 'empty base: no reuse' false "$s" ""
touch "$FIX/fail"
is 'gh fails: no reuse' false "$s" "$c0"
rm "$FIX/fail"
is 'sanity: the positive case again' true "$s" "$c0"

[ "$fails" = 0 ] || { echo "ci-reuse-pr.test: $fails failed"; exit 1; }
echo "ci-reuse-pr.test: all passed"
