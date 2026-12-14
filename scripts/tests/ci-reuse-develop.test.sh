#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-reuse-develop.sh on a throwaway repository with a local «origin» and a fake `gh` that ignores query
# filters (the script's own filtering is what is tested). Near misses: the release PR's skipped `verify-push` on the same
# commit, a red run with the same tree (same or another commit), an older red run re-run after the chosen one, a manual
# red run, a run still in progress, a red attempt re-run to green, a check of another app or a longer name, a run older
# than the window, runs of other branches/events, pagination (a run only on page 2, a total_count that does not add up),
# an unfetchable commit, and gh failing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-reuse-develop.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$work/bin" "$work/fix"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
args="$*"
case "$args" in
  *"/actions/workflows/verify.yml/runs?event=schedule"*) if [ -f "$FIX/nightly.json" ]; then cat "$FIX/nightly.json"; else echo '{"total_count": 0, "workflow_runs": []}'; fi ;;
  *"/actions/workflows/verify.yml/runs?"*) cat "$FIX/runs.json" ;;     # --paginate: pages concatenated
  *"/actions/runs/"*"/artifacts"*) id="$(sed -E 's#.*/actions/runs/([0-9]+)/artifacts.*#\1#' <<<"$args")"; cat "$FIX/artifacts-$id.json" ;;
  *"/check-runs?"*) cat "$FIX/checks.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
export FIX="$work/fix" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r CI_NOW=2026-12-14T12:00:00Z

git init -q --bare -b develop "$work/origin.git"
git init -q -b develop "$work/repo"; cd "$work/repo"
git config user.email t@x.test; git config user.name t
git remote add origin "$work/origin.git"
commit() { mkdir -p "$(dirname "$1")"; echo "$RANDOM$RANDOM" >> "$1"; git add -A; git commit -qm "$1"; git rev-parse HEAD; }
d1="$(commit apps/api/a.ts)"
d2="$(commit apps/web/b.ts)"
d2b="$(git commit-tree "$d2^{tree}" -p "$d2" -m 'same tree, another commit')"
git checkout -q --orphan main; git rm -rqf . ; m0="$(commit main.txt)"
rel="$(git commit-tree "$d2^{tree}" -p "$m0" -p "$d2" -m 'release')"          # the push to main, tree of d2
git push -q origin "$d2b:refs/heads/develop" "$rel:refs/heads/main"
ghost=1111111111111111111111111111111111111111

run() { # <id> <sha> <event> <status> <conclusion> <created> [attempt] [updated] [branch]
  echo "{\"id\": $1, \"head_sha\": \"$2\", \"event\": \"$3\", \"status\": \"$4\", \"conclusion\": $( [ "$5" = null ] && echo null || echo "\"$5\""),
    \"created_at\": \"$6\", \"run_attempt\": ${7:-1}, \"updated_at\": \"${8:-$6}\", \"head_branch\": \"${9:-develop}\"}"
}
page() { local t="$1"; shift; echo "{\"total_count\": $t, \"workflow_runs\": [$(IFS=,; echo "$*")]}"; }
runs() { page "$#" "$@" > "$FIX/runs.json"; }
chk() { # <id> <run id> <conclusion|null> [status] [name] [app]
  echo "{\"id\": $1, \"name\": \"${5:-verify-push}\", \"status\": \"${4:-completed}\", \"conclusion\": $( [ "$3" = null ] && echo null || echo "\"$3\""),
    \"app\": {\"slug\": \"${6:-github-actions}\"}, \"details_url\": \"https://github.com/o/r/actions/runs/$2/job/9$1\"}"
}
checks() { echo "{\"total_count\": $#, \"check_runs\": [$(IFS=,; echo "$*")]}" > "$FIX/checks.json"; }
decide() { bash "$script" "$1" 2>"$work/err"; }
is() { # <name> <expected first line> [sha]
  local got; got="$(decide "${3:-$rel}" | tr '\n' ' ' | sed 's/ $//')"
  [ "$got" = "$2" ] && ok "$1" || ko "$1: expected «$2», got «$got» ($(tr '\n' ' ' < "$work/err"))"
}
YES="reused=true reuse_commit=$d2 reuse_run=10"
T0=2026-12-12T10:00:00Z T1=2026-12-13T10:00:00Z T2=2026-12-13T11:00:00Z

# The release PR develop -> main: its pull_request run (head_branch develop) leaves a SKIPPED verify-push on d2.
GREEN="$(run 10 "$d2" push completed success $T1)"
PRRUN="$(run 50 "$d2" pull_request completed success $T2)"
runs "$GREEN" "$PRRUN"
checks "$(chk 1 10 success)" "$(chk 2 50 skipped)"
is 'green develop push run with the same tree; the release PR skipped verify-push is ignored: reuse' "$YES"
runs "$GREEN" "$(run 11 "$d2" push completed failure $T2)"
checks "$(chk 1 10 success)" "$(chk 3 11 failure)"
is 'a newer red push run of the same commit: no reuse' reused=false
runs "$(run 10 "$d2" push completed failure $T1)"
checks "$(chk 1 10 failure)"
is 'same tree but the run is red (deploy-uat or a check): no reuse' reused=false
checks "$(chk 1 10 success)"
runs "$GREEN" "$(run 11 "$d2b" push completed failure $T2)"
is 'a newer red run of ANOTHER commit with the same tree: no reuse' reused=false
runs "$GREEN" "$(run 11 "$d2b" workflow_dispatch completed failure $T2)"
is 'a newer red manual run with the same tree: no reuse' reused=false
runs "$GREEN" "$(run 11 "$d2b" push in_progress null $T2)"
is 'a newer run still in progress does not count: reuse' "$YES"
runs "$GREEN" "$(run 9 "$d2b" push completed failure $T0)"
is 'an OLDER red run with the same tree: reuse' "$YES"
runs "$GREEN" "$(run 9 "$d2b" push completed failure $T0 2 $T2)"
is 'an older run re-run red after the chosen one was created: no reuse' reused=false
runs "$GREEN" "$(run 9 "$d2b" push completed failure $T0 2 2026-12-13T09:00:00Z)"
is 'an older run re-run red BEFORE the chosen one: reuse' "$YES"
runs "$GREEN" "$(run 11 "$d1" push completed failure $T2)"
is 'a newer red run of another tree: reuse' "$YES"
runs "$GREEN" "$(run 11 "$d2b" push completed failure $T2 1 $T2 develop-x)"
is 'near miss: a red run of branch develop-x is not a develop run: reuse' "$YES"

# Nightlies: head_branch main and main's sha; the develop commit they tested is in the artifact name.
nightly() { page "$#" "$@" > "$FIX/nightly.json"; }
art() { printf '{"total_count": %s, "artifacts": [%s]}\n' "$(($# - 1))" "$(shift; for n in "$@"; do printf '{"name": "%s"},' "$n"; done | sed 's/,$//')" > "$FIX/artifacts-$1.json"; }
runs "$GREEN"
nightly "$(run 70 "$m0" schedule completed failure $T2 1 $T2 main)"
art 70 "nightly-develop-$d2b" e2e-results
is 'a red nightly newer than the chosen run tested the same tree: no reuse' reused=false
art 70 "nightly-develop-$d1"
is 'a red nightly of another tree: reuse' "$YES"
art 70 e2e-results
is 'a red nightly without its nightly-develop artifact (tree unknown): no reuse' reused=false
art 70 "nightly-develop-${d2b}x" "nightly-develop-$d1"
is 'near miss: nightly-develop-<sha>x is not the tested commit (the other tree counts): reuse' "$YES"
art 70 "nightly-develop-$ghost"
is 'a red nightly whose tested commit cannot be fetched: no reuse' reused=false
nightly "$(run 70 "$m0" schedule completed success $T2 1 $T2 main)"
art 70 "nightly-develop-$d2b"
is 'a GREEN nightly of the same tree: reuse' "$YES"
nightly "$(run 70 "$m0" schedule completed failure $T0 1 $T0 main)"
is 'a red nightly OLDER than the chosen run: reuse' "$YES"
nightly "$(run 70 "$m0" schedule completed failure $T2 1 $T2 main)"
art 70 "nightly-develop-$d2b"
page 2 "$(run 70 "$m0" schedule completed failure $T2 1 $T2 main)" > "$FIX/nightly.json"
is 'nightly runs that do not add up to total_count: no reuse' reused=false
rm "$FIX/nightly.json"
runs "$(run 10 "$d2" push completed success 2026-11-29T10:00:00Z)"
is 'the only green run is older than 14 days: no reuse' reused=false
runs "$GREEN" "$(run 12 "$d2" workflow_dispatch completed success $T2)"
checks "$(chk 1 10 success)"
is 'a newer green MANUAL run is not a candidate; the push run is chosen: reuse' "$YES"

runs "$GREEN"
checks "$(chk 1 10 failure)" "$(chk 4 10 success)"
is 're-run: a red verify-push attempt then a green one: no reuse' reused=false
checks "$(chk 1 10 success)" "$(chk 4 10 null in_progress)"
is 'a verify-push still running (re-run): no reuse' reused=false
checks "$(chk 1 10 success completed verify-push other-app)"
is 'only a verify-push of another app: no reuse' reused=false
checks "$(chk 1 10 success completed verify-pushx)" "$(chk 2 10 success completed verify)"
is 'near-miss check names (verify-pushx, verify): no reuse' reused=false
checks "$(chk 1 11 success)"
is 'a green verify-push of another run (not in the list): no reuse' reused=false
printf '%s\n' "{\"total_count\": 2, \"check_runs\": [$(chk 2 50 skipped)]}" "{\"total_count\": 2, \"check_runs\": [$(chk 1 10 success)]}" > "$FIX/checks.json"
is 'check runs paginated: the chosen one on page 2: reuse' "$YES"
echo "{\"total_count\": 3, \"check_runs\": [$(chk 1 10 success), $(chk 2 50 skipped)]}" > "$FIX/checks.json"
is 'check runs that do not add up to total_count: no reuse' reused=false

checks "$(chk 1 10 success)"
{ page 2 "$PRRUN"; page 2 "$GREEN"; } > "$FIX/runs.json"
is 'runs paginated: the green run only on page 2: reuse' "$YES"
page 3 "$GREEN" "$PRRUN" > "$FIX/runs.json"
is 'runs that do not add up to total_count: no reuse' reused=false
runs "$GREEN" "$(run 13 $ghost push completed success $T0)"
is 'a run whose commit cannot be fetched (unknown tree): no reuse' reused=false
runs "$GREEN"
is 'the release tree differs from every green run: no reuse' reused=false "$m0"
is 'not a full sha: no reuse' reused=false "${rel:0:10}"
touch "$FIX/fail"
is 'gh fails: no reuse' reused=false
rm "$FIX/fail"
CI_NOW=yesterday is 'CI_NOW not a timestamp: no reuse' reused=false
is 'sanity: the positive case again' "$YES"
grep -q "reuse run 10 of $d2" "$work/err" && ok 'the reason names the reused run' || ko "reason: $(cat "$work/err")"

[ "$fails" = 0 ] || { echo "ci-reuse-develop.test: $fails failed"; exit 1; }
echo "ci-reuse-develop.test: all passed"
