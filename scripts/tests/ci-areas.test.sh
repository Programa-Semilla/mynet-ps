#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-areas.sh on a throwaway git repository with a fake `gh`: the PR merge-commit diff, the push to
# develop since the last green run (newest by run_number, not by list order; a non-ancestor = everything; an API error =
# everything), the release, the nightly (Sunday: everything; Monday to Saturday: since the last nightly that reached a
# verdict when it was green, a skip on its very commit, everything after a red one; cancelled, in-progress, manual, push
# and other-branch runs ignored) and the manual run (completo, develop, another branch).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-areas.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$work/bin" "$work/repo" "$work/fix"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$FIX/calls"
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
a=(); for x in "$@"; do [ "$x" = --paginate ] || a+=("$x"); done; set -- "${a[@]}" # --paginate: pages are concatenated
case "$2" in
  *"/actions/workflows/verify.yml/runs?branch=develop&event=push"*) cat "$FIX/develop-runs.json" ;;
  *"/actions/workflows/verify.yml/runs?branch=develop&event=workflow_dispatch"*) cat "$FIX/nightly-runs.json" ;;
  *"/actions/runs/"*"/artifacts"*)
    id="$(sed -E 's#.*/actions/runs/([0-9]+)/artifacts.*#\1#' <<<"$2")"
    if [ "$3" = --jq ]; then jq -r "$4" "$FIX/artifacts-$id.json"; else cat "$FIX/artifacts-$id.json"; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
export FIX="$work/fix" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r

cd "$work/repo"
git init -q -b develop .
git config user.email t@x.test; git config user.name t
commit() { mkdir -p "$(dirname "$1")"; echo "$RANDOM" >> "$1"; git add -A; git commit -qm "$1"; git rev-parse HEAD; }
c0="$(commit README.md)"
c1="$(commit docs/a.md)"
c2="$(commit apps/web/src/x.ts)"
c3="$(commit scripts/x.sh)"
git branch feature "$c1"; git checkout -q feature; f1="$(commit specs/001/spec.md)"; git checkout -q develop
git update-ref refs/remotes/origin/develop "$c3"

runs() { # <file> <run_number:sha:conclusion[:event[:branch[:display title[:status]]]]>… (default push, develop, completed)
  local f="$1"; shift
  printf '%s\n' "$@" | jq -Rn '{workflow_runs: [inputs | select(length > 0) | split(":") | {id: (.[0] | tonumber + 1000),
    run_number: (.[0] | tonumber), head_sha: .[1], conclusion: (if .[2] == "null" then null else .[2] end),
    event: (.[3] // "push"), head_branch: (.[4] // "develop"), display_title: (.[5] // "x"), status: (.[6] // "completed")}]}' > "$FIX/$f"
}
areas() { # -> the true areas, then base/skip/tested lines
  bash "$script" 2>"$work/err" | awk -F= '$2 == "true" && $1 != "skip" {a = a $1 " "} $1 ~ /^(base|skip|tested)$/ {o = o $0 " "} END {print a "| " o}'
}
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2» ($(tr '\n' ' ' < "$work/err"))"; }
ALL="typecheck lint unit component contract migrations build integration accessibility e2e scripts"

# push to develop: the newest green run by run_number is c1 (the list puts an older one first)
runs develop-runs.json "5:$c0:success" "7:$c1:success" "8:$c2:failure"
eq 'push develop: since the newest green run (run_number), not before nor the red one' \
  "$(EVENT=push REF=refs/heads/develop SHA="$c3" areas)" \
  "typecheck lint unit component build accessibility e2e scripts | base=$c1 skip=false tested= "
runs develop-runs.json "9:$f1:success"
eq 'push develop: a green run that is not an ancestor (force push) runs everything' \
  "$(EVENT=push REF=refs/heads/develop SHA="$c3" areas)" "$ALL | base=all skip=false tested= "
runs develop-runs.json
eq 'push develop: no green run, everything' "$(EVENT=push REF=refs/heads/develop SHA="$c3" areas)" "$ALL | base=all skip=false tested= "
touch "$FIX/fail"
eq 'push develop: gh fails, everything' "$(EVENT=push REF=refs/heads/develop SHA="$c3" areas)" "$ALL | base=all skip=false tested= "
rm "$FIX/fail"
eq 'push main: everything' "$(EVENT=push REF=refs/heads/main SHA="$c3" areas)" "$ALL | base=all skip=false tested= "

# pull_request: a merge commit of feature into develop
git checkout -q --detach "$c3"; git merge -q --no-edit feature -m merge; m="$(git rev-parse HEAD)"
eq 'pull_request: HEAD^1..HEAD of the merge commit (specs only: nothing)' "$(EVENT=pull_request SHA="$m" areas)" "| base=$c3 skip=false tested= "
git checkout -q "$c2"
eq 'pull_request: not a merge commit, everything' "$(EVENT=pull_request SHA="$c2" areas)" "$ALL | base=all skip=false tested= "

# the nightly: a workflow_dispatch on develop with NIGHTLY=true (the schedule only dispatches it). CI_WEEKDAY 1 = Monday.
git checkout -q develop
NT='verify (nightly, develop)'
nightly() { EVENT=workflow_dispatch REF="${1:-refs/heads/develop}" NIGHTLY=true SHA="$c3" CI_WEEKDAY="${2:-1}" areas; }
noise=("7:$c3:success:workflow_dispatch:develop:verify (manual): x" "8:$c3:success:push:develop:$NT"
  "9:$c3:success:workflow_dispatch:feature:$NT" "10:$c3:cancelled:workflow_dispatch:develop:$NT"
  "11:$c3:null:workflow_dispatch:develop:$NT:in_progress" "5:$c3:skipped:workflow_dispatch:develop:$NT")
runs nightly-runs.json "3:$c1:success:workflow_dispatch:develop:$NT" "4:$c2:success:workflow_dispatch:develop:$NT" "${noise[@]}"
eq 'weekday nightly: scoped since the last green nightly (manual, push, other branch, cancelled, in-progress, skipped ignored)' \
  "$(nightly)" "lint scripts | base=$c2 skip=false tested=$c3 "
eq 'Sunday nightly: everything, whatever the last nightly' "$(nightly refs/heads/develop 7)" "$ALL | base=all skip=false tested=$c3 "
eq 'near miss: Saturday (6) is still scoped' "$(nightly refs/heads/develop 6)" "lint scripts | base=$c2 skip=false tested=$c3 "
runs nightly-runs.json "4:$c2:success:workflow_dispatch:develop:$NT" "6:$c3:success:workflow_dispatch:develop:$NT" "${noise[@]}"
eq 'weekday nightly: the last nightly was green on this very commit: skip' "$(nightly)" "| base=$c3 skip=true tested=$c3 "
eq 'Sunday nightly on that same commit: everything, never a skip' "$(nightly refs/heads/develop 7)" "$ALL | base=all skip=false tested=$c3 "
runs nightly-runs.json "4:$c3:success:workflow_dispatch:develop:$NT" "6:$c2:failure:workflow_dispatch:develop:$NT" "${noise[@]}"
eq 'weekday nightly: the last nightly was red (an older green one on this commit does not count): everything' \
  "$(nightly)" "$ALL | base=all skip=false tested=$c3 "
runs nightly-runs.json "4:$f1:success:workflow_dispatch:develop:$NT"
eq 'weekday nightly: the last green commit is not an ancestor: everything' "$(nightly)" "$ALL | base=all skip=false tested=$c3 "
runs nightly-runs.json "${noise[@]}"
eq 'weekday nightly: no previous nightly with a verdict: everything' "$(nightly)" "$ALL | base=all skip=false tested=$c3 "
runs nightly-runs.json "6:$c3:success:workflow_dispatch:develop:$NT"
touch "$FIX/fail"
eq 'nightly: gh fails: everything, never a skip' "$(nightly)" "$ALL | base=all skip=false tested=$c3 "
rm "$FIX/fail"
eq 'nightly off develop: everything, never a skip' "$(nightly refs/heads/feature)" "$ALL | base=all skip=false tested=$c3 "
runs develop-runs.json "5:$c0:success" "7:$c1:success:workflow_dispatch" "8:$c2:success:push:main"
eq 'last green develop run: a dispatch or another branch in the answer is filtered out' \
  "$(EVENT=push REF=refs/heads/develop SHA="$c3" areas)" \
  "typecheck lint unit component build accessibility e2e scripts | base=$c0 skip=false tested= "

# workflow_dispatch
eq 'dispatch completo: everything' "$(EVENT=workflow_dispatch REF=refs/heads/develop COMPLETO=true SHA="$c3" areas)" "$ALL | base=all skip=false tested= "
runs develop-runs.json "7:$c2:success"
eq 'dispatch on develop: since the last green develop run' "$(EVENT=workflow_dispatch REF=refs/heads/develop COMPLETO=false SHA="$c3" areas)" \
  "lint scripts | base=$c2 skip=false tested= "
eq 'dispatch on another branch: since its merge base with origin/develop' \
  "$(EVENT=workflow_dispatch REF=refs/heads/feature SHA="$f1" areas)" "| base=$c1 skip=false tested= "
eq 'dispatch on main: everything' "$(EVENT=workflow_dispatch REF=refs/heads/main SHA="$c3" areas)" "$ALL | base=all skip=false tested= "

# --- reuse wiring: ci-areas.sh with fake decisions next to it (the decisions have their own tests) ---
mkdir -p "$work/s"
mkdir -p "$work/s/lib"
cp "$here/../ci-areas.sh" "$here/../ci-changes.sh" "$here/../ci-pr-areas.sh" "$work/s/"
cp "$here/../lib/ci-nightly-runs.sh" "$work/s/lib/"
printf '#!/usr/bin/env bash\necho "$*" > "$FIX/reuse-args"\n[ -z "${FAKE_SLEEP:-}" ] || sleep "$FAKE_SLEEP"\nprintf "%%b" "$FAKE_OUT"\nexit "${FAKE_CODE:-0}"\n' > "$work/s/ci-reuse-pr.sh"
cp "$work/s/ci-reuse-pr.sh" "$work/s/ci-reuse-develop.sh"
reuse() { # -> reused=… | reuse_from=…
  bash "$work/s/ci-areas.sh" 2>"$work/err" | awk -F= '$1 == "reused" || $1 == "reuse_from" {o = o $0 " | "} END {print o}'
}
H=0123456789abcdef0123456789abcdef01234567
runs develop-runs.json "7:$c2:success"
rm -f "$FIX/reuse-args"
eq 'develop push: the PR decision says reused=true: reused=pr' \
  "$(EVENT=push REF=refs/heads/develop SHA="$c3" FAKE_OUT='reused=true\n' reuse)" "reused=pr | reuse_from=the merged pull request of $c3 (its green verify) | "
eq '… and it was asked with the sha and the last green base' "$(cat "$FIX/reuse-args")" "$c3 $c2"
eq 'develop push: reused=false: no reuse' "$(EVENT=push REF=refs/heads/develop SHA="$c3" FAKE_OUT='reused=false\n' reuse)" "reused=false | reuse_from= | "
eq 'develop push: near miss reused=True: no reuse' "$(EVENT=push REF=refs/heads/develop SHA="$c3" FAKE_OUT='reused=True\n' reuse)" "reused=false | reuse_from= | "
runs develop-runs.json
rm -f "$FIX/reuse-args"
eq 'develop push without a green base: never asked, no reuse' "$(EVENT=push REF=refs/heads/develop SHA="$c3" FAKE_OUT='reused=true\n' reuse)" "reused=false | reuse_from= | "
[ ! -f "$FIX/reuse-args" ] && ok '… the PR decision was not called' || ko 'the PR decision was called without a base'
OKD="reused=true\nreuse_commit=$H\nreuse_run=42\n"
eq 'release: the develop decision says yes: reused=develop' "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="$OKD" reuse)" "reused=develop | reuse_from=develop $H (run 42) | "
eq 'release: lines in another order still count' "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="reuse_run=42\nreuse_commit=$H\nreused=true" reuse)" "reused=develop | reuse_from=develop $H (run 42) | "
for bad in "${OKD}extra=1\n" "${OKD}reused=true\n" "reused=true\nreuse_commit=${H:0:39}\nreuse_run=42\n" "reused=true\nreuse_commit=$H\nreuse_run=4x2\n" "reused=true\n" "${OKD}garbage\n"; do
  eq "release: a doubtful answer («$(printf '%b' "$bad" | tr '\n' ' ' | cut -c1-40)…») is no reuse" \
    "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="$bad" reuse)" "reused=false | reuse_from= | "
done
eq 'release: the decision exits 1 after saying yes: no reuse' "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="$OKD" FAKE_CODE=1 reuse)" "reused=false | reuse_from= | "
eq 'release: the decision hangs past CI_REUSE_TIMEOUT: no reuse' "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="$OKD" FAKE_SLEEP=5 CI_REUSE_TIMEOUT=1 reuse)" "reused=false | reuse_from= | "
eq 'release areas are still every area under reuse (the verdict decides the skips)' \
  "$(EVENT=push REF=refs/heads/main SHA="$c3" FAKE_OUT="$OKD" bash "$work/s/ci-areas.sh" 2>/dev/null | grep -c '=true$')" 11
eq 'schedule and dispatch never reuse' "$(EVENT=workflow_dispatch REF=refs/heads/main SHA="$c3" FAKE_OUT="$OKD" reuse)" "reused=false | reuse_from= | "

[ "$fails" = 0 ] || { echo "ci-areas.test: $fails failed"; exit 1; }
echo "ci-areas.test: all passed"
