#!/usr/bin/env bash
# Proves scripts/pr-merge.sh (contracts/pr-merge.md) without network: a fake `gh` answers from fixtures (PR, check-runs)
# and logs every call; a fake pr-review-gate.sh sits next to a copy of the script. Near misses: ci-ok of another SHA,
# `ci-ok-borrador`, `ci-ok-x`, tied completed_at, a re-run (old red then new green, old green then new red), a push while
# waiting, a merge rejected by --match-head-commit.
set -euo pipefail
export CI_WORKFLOW_NAME=CI CI_VERDICT_CHECK=ci-ok # fixtures use the reference names; the scripts default to MyNet's (verify)
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/scripts"
cp "$here/../pr-merge.sh" "$work/scripts/pr-merge.sh" 2>/dev/null || true
mkdir -p "$work/scripts/lib"; cp "$here/../lib/ci-ok-runs.sh" "$work/scripts/lib/" 2>/dev/null || true
cat > "$work/scripts/pr-review-gate.sh" <<'STUB'
#!/usr/bin/env bash
echo "gate $*" >> "$FIX/calls"
# a CI re-run of the same head may change ci-ok while the review gate waits
[ ! -f "$FIX/checks-after-gate.json" ] || cp "$FIX/checks-after-gate.json" "$FIX/checks.json"
exit "$(cat "$FIX/gate-code" 2>/dev/null || echo 0)"
STUB
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$FIX/calls"
case "$1 $2" in
  "api repos/o/r/pulls/7") # the head may advance after the first read (pull2.json)
    n=$(( $(cat "$FIX/pull-reads" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/pull-reads"
    # pulls-fail-after N: reads after the Nth fail (gh unavailable mid-run)
    if [ -f "$FIX/pulls-fail-after" ] && [ "$n" -gt "$(cat "$FIX/pulls-fail-after")" ]; then echo "gh: HTTP 502" >&2; exit 1; fi
    if [ "$n" -gt 1 ] && [ -f "$FIX/pull2.json" ]; then cat "$FIX/pull2.json"; else cat "$FIX/pull.json"; fi ;;
  "api repos/o/r/commits/"*) # check-runs of a commit; successive reads may advance (checks2.json)
    n=$(( $(cat "$FIX/check-reads" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/check-reads"
    if [ "$n" -gt 1 ] && [ -f "$FIX/checks2.json" ]; then f="$FIX/checks2.json"; else f="$FIX/checks.json"; fi
    # filter=latest (the API default) keeps only the newest check per name + workflow run; filter=all keeps every attempt
    case "$2" in
      *filter=all*) cat "$f" ;;
      *) jq '.check_runs |= (group_by([.name, (.details_url | capture("/runs/(?<i>[0-9]+)").i)]) | map(sort_by(.completed_at // "9") | last))' "$f" ;;
    esac ;;
  "api repos/o/r/actions/runs"*) cat "$FIX/runs.json" ;;
  "pr merge") if [ -f "$FIX/merge-fails" ]; then echo "gh: head commit changed" >&2; exit 1; fi; echo merged ;;
  *) exit 9 ;;
esac
STUB
chmod +x "$work/bin/gh" "$work/scripts/pr-review-gate.sh"

head=1111111111111111111111111111111111111111
old=2222222222222222222222222222222222222222
cr() { # <name> <status> <conclusion> <completed_at> [sha] [workflow run id, default 100 = the PR run] [app slug]
  jq -n --arg n "$1" --arg s "$2" --arg c "$3" --arg t "$4" --arg sha "${5:-$head}" --arg run "${6:-100}" --arg app "${7:-github-actions}" \
    '{name: $n, status: $s, conclusion: (if $c == "" then null else $c end), completed_at: (if $t == "" then null else $t end), head_sha: $sha,
      app: {slug: $app}, details_url: "https://github.com/o/r/actions/runs/\($run)/job/1"}'
}
checks() { jq -n --args '{total_count: ($ARGS.positional | length), check_runs: ($ARGS.positional | map(fromjson))}' "$@"; }
t1=2026-11-14T10:00:00Z t2=2026-11-14T10:05:00Z

wr() { # <id> <name> <event> <pr number|none> [attempt] [base the run was created for, default: the PR base of the case]
  jq -n --argjson id "$1" --arg n "$2" --arg e "$3" --arg pr "$4" --argjson at "${5:-1}" --arg h "$head" --arg b "${6:-${base:-develop}}" \
    '{workflow_runs: [{id: $id, name: $n, event: $e, run_attempt: $at, head_sha: $h, pull_requests: (if $pr == "none" then [] else [{number: ($pr | tonumber), base: {ref: $b}}] end)}]}'
}

# run <name> <expected exit> <state> <draft> <base> <checks json> [script args…]
run() {
  local name="$1" expected="$2" state="$3" draft="$4" base="$5" cj="$6"; shift 6
  local fix="$work/$name"; mkdir -p "$fix"
  jq -n --arg st "$state" --argjson d "$draft" --arg b "$base" --arg h "$head" \
    '{state: $st, draft: $d, base: {ref: $b}, head: {sha: $h}}' > "$fix/pull.json"
  echo "$cj" > "$fix/checks.json"
  wr 100 CI pull_request 7 > "$fix/runs.json"
  [ -z "${EXTRA_SETUP:-}" ] || "$EXTRA_SETUP"
  : > "$fix/calls"
  local code=0
  FIX="$fix" GH_REPO=o/r PR_MERGE_POLL=0 PATH="$work/bin:$PATH" bash "$work/scripts/pr-merge.sh" 7 "$@" > "$fix/out" 2>&1 || code=$?
  if [ "$code" = "$expected" ]; then echo "ok   $name"; else
    echo "FAIL $name: expected exit $expected, got $code"; sed 's/^/     /' "$fix/out"; fails=$((fails + 1)); fi
}
merged() { grep -q '^gh pr merge' "$work/$1/calls"; }
expect_merged() { if merged "$1"; then echo "ok   $1: merged"; else echo "FAIL $1: should have merged"; fails=$((fails + 1)); fi; }
expect_not_merged() { if merged "$1"; then echo "FAIL $1: merged but must not"; fails=$((fails + 1)); else echo "ok   $1: not merged"; fi; }

green="$(checks "$(cr ci-ok completed success $t1)")"

run 'ci-ok green on head merges' 0 open false develop "$green"
expect_merged 'ci-ok green on head merges'
if grep -q '^gh pr merge 7 --squash --match-head-commit '"$head"'$' "$work/ci-ok green on head merges/calls"; then echo "ok   merge uses --squash --match-head-commit <head>"
else echo "FAIL merge command: $(grep '^gh pr merge' "$work/ci-ok green on head merges/calls")"; fails=$((fails + 1)); fi
if grep -Eq -- '--(admin|auto)' "$work/ci-ok green on head merges/calls"; then echo "FAIL evasion flag passed to gh"; fails=$((fails + 1)); else echo "ok   no --admin/--auto passed"; fi
run 'merge into main' 0 open false main "$green"
# A release (PR into main) is a merge commit, never a squash: a squash would break the ancestry develop -> main (every later
# release would conflict with its own earlier content); PRs into develop stay squashed.
if grep -q '^gh pr merge 7 --merge --match-head-commit '"$head"'$' "$work/merge into main/calls" && ! grep -q -- '--squash' "$work/merge into main/calls"; then echo "ok   merge into main uses --merge, not --squash"
else echo "FAIL merge into main: $(grep '^gh pr merge' "$work/merge into main/calls")"; fails=$((fails + 1)); fi

# A release into main re-reads the QA gate's live part (open QA PRs) right before merging (Codex on mentoory-ps#205): the
# list can change after the release's CI passed. A stub qa-release-gate.sh sits next to the script copy for these cases.
cat > "$work/scripts/qa-release-gate.sh" <<'STUB'
#!/usr/bin/env bash
echo "qa-gate $*" >> "$FIX/calls"
if [ "$(cat "$QA_GATE_CODE_FILE" 2>/dev/null || echo 0)" != 0 ]; then echo "✖ Compuerta de QA: #41 qa/register-018-algo"; exit 1; fi
STUB
export QA_GATE_CODE_FILE="$work/qa-gate-code"
echo 0 > "$QA_GATE_CODE_FILE"
run 'main: QA gate sees no open QA PR merges' 0 open false main "$green"
expect_merged 'main: QA gate sees no open QA PR merges'
if grep -q '^qa-gate --open-prs-only$' "$work/main: QA gate sees no open QA PR merges/calls"; then echo "ok   main: the gate is asked for --open-prs-only"; else echo "FAIL main: gate call"; fails=$((fails + 1)); fi
echo 1 > "$QA_GATE_CODE_FILE"
run 'main: open QA PR blocks the merge even with ci-ok green' 1 open false main "$green"
expect_not_merged 'main: open QA PR blocks the merge even with ci-ok green'
if grep -q 'qa/register-018-algo' "$work/main: open QA PR blocks the merge even with ci-ok green/out"; then echo "ok   main: the offender is shown"; else echo "FAIL main: offender not shown"; fails=$((fails + 1)); fi
run 'main: dry-run also stops on open QA work' 1 open false main "$green" --dry-run
run 'develop: the QA gate is not consulted' 0 open false develop "$green"
if grep -q '^qa-gate' "$work/develop: the QA gate is not consulted/calls"; then echo "FAIL develop consulted the QA gate"; fails=$((fails + 1)); else echo "ok   develop: no QA gate call"; fi
rm -f "$work/scripts/qa-release-gate.sh"; unset QA_GATE_CODE_FILE

# A release into main also needs the nightly gate (constitution VII.10, scripts/ci-nightly-gate.sh; its own test covers
# the rule). A stub sits next to the script copy for these cases.
cat > "$work/scripts/ci-nightly-gate.sh" <<'STUB'
#!/usr/bin/env bash
echo "nightly-gate $* repo=$GITHUB_REPOSITORY" >> "$FIX/calls"
if [ "$(cat "$NIGHTLY_GATE_CODE_FILE")" != 0 ]; then echo "ci-nightly-gate: the last nightly (run 9) is red"; exit 1; fi
STUB
export NIGHTLY_GATE_CODE_FILE="$work/nightly-gate-code"
echo 0 > "$NIGHTLY_GATE_CODE_FILE"
run 'main: nightly gate passes: merges' 0 open false main "$green"
expect_merged 'main: nightly gate passes: merges'
if grep -q "^nightly-gate $head repo=o/r$" "$work/main: nightly gate passes: merges/calls"; then echo "ok   main: the nightly gate is asked about the head"; else echo "FAIL main: nightly gate call"; fails=$((fails + 1)); fi
echo 1 > "$NIGHTLY_GATE_CODE_FILE"
run 'main: red nightly blocks the release even with ci-ok green' 1 open false main "$green"
expect_not_merged 'main: red nightly blocks the release even with ci-ok green'
if grep -q 'is red' "$work/main: red nightly blocks the release even with ci-ok green/out"; then echo "ok   main: the nightly reason is shown"; else echo "FAIL main: nightly reason not shown"; fails=$((fails + 1)); fi
run 'main: dry-run also stops on a red nightly' 1 open false main "$green" --dry-run
run 'develop: the nightly gate is not consulted' 0 open false develop "$green"
if grep -q '^nightly-gate' "$work/develop: the nightly gate is not consulted/calls"; then echo "FAIL develop consulted the nightly gate"; fails=$((fails + 1)); else echo "ok   develop: no nightly gate call"; fi
rm -f "$work/scripts/ci-nightly-gate.sh"; unset NIGHTLY_GATE_CODE_FILE

run 'ci-ok red' 1 open false develop "$(checks "$(cr ci-ok completed failure $t1)")"
expect_not_merged 'ci-ok red'
run 'ci-ok cancelled' 1 open false develop "$(checks "$(cr ci-ok completed cancelled $t1)")"
run 'ci-ok pending' 1 open false develop "$(checks "$(cr ci-ok in_progress '' '')")"
expect_not_merged 'ci-ok pending'
run 'ci-ok absent' 1 open false develop "$(checks "$(cr Lint completed success $t1)")"
run 'near miss: ci-ok of another SHA' 1 open false develop "$(checks "$(cr ci-ok completed success $t1 $old)")"
run 'near miss: ci-ok-borrador' 1 open false develop "$(checks "$(cr ci-ok-borrador completed success $t1)")"
run 'near miss: ci-ok-x' 1 open false develop "$(checks "$(cr ci-ok-x completed success $t1)")"
run 'near miss: CI / ci-ok is not the check name on a PR' 1 open false develop "$(checks "$(cr 'CI / ci-ok' completed success $t1)")"
expect_not_merged 'near miss: ci-ok-x'
run 'tie on completed_at, red and green' 1 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok completed failure $t1)")"
run 'tie on completed_at, both green' 0 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok completed success $t1)")"
run 're-run: old red then new green' 0 open false develop "$(checks "$(cr ci-ok completed failure $t1)" "$(cr ci-ok completed success $t2)")"
run 're-run: old green then new red' 1 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok completed failure $t2)")"
run 're-run: old green, new one still running' 1 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok in_progress '' '')")"
run 'ci-ok green but also a ci-ok-borrador red' 0 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok-borrador completed failure $t2)")"

# Spec 007 US8 (T048): the draft lane. A draft's CI run is named ci-ok-borrador and never counts; a PR just marked ready is
# mergeable only with a complete `ci-ok` of the same head (the ready_for_review run), not with the draft lane's check.
run 'draft lane green (ci-ok-borrador) on a draft PR' 3 open true develop "$(checks "$(cr ci-ok-borrador completed success $t1)")"
expect_not_merged 'draft lane green (ci-ok-borrador) on a draft PR'
run 'ready PR, only the draft lane check on its head' 1 open false develop "$(checks "$(cr ci-ok-borrador completed success $t1)")"
expect_not_merged 'ready PR, only the draft lane check on its head'
# the ready_for_review run is a second CI run (id 101) of the same PR and head
# shellcheck disable=SC2317,SC2329 # invoked indirectly through EXTRA_SETUP
two_runs() { { cat "$fix/runs.json"; wr 101 CI pull_request 7; } | jq -s '{workflow_runs: [.[].workflow_runs[]]}' > "$fix/runs2.json"; mv "$fix/runs2.json" "$fix/runs.json"; }
EXTRA_SETUP=two_runs run 'ready PR, draft lane green and full ci-ok still running' 1 open false develop "$(checks "$(cr ci-ok-borrador completed success $t1)" "$(cr ci-ok in_progress '' '' $head 101)")"
expect_not_merged 'ready PR, draft lane green and full ci-ok still running'
EXTRA_SETUP=two_runs run 'ready PR, draft lane green and full ci-ok red' 1 open false develop "$(checks "$(cr ci-ok-borrador completed success $t1)" "$(cr ci-ok completed failure $t2 $head 101)")"
EXTRA_SETUP=two_runs run 'ready PR, draft lane green then full ci-ok green merges' 0 open false develop "$(checks "$(cr ci-ok-borrador completed success $t1)" "$(cr ci-ok completed success $t2 $head 101)")"

# A PR with many reruns returns hundreds of KB of check-runs: that must not travel through jq's argv (E2BIG, seen on a real PR).
big="$(jq -n --argjson g "$green" --arg h "$head" '$g | .check_runs += [range(0; 1500) | {name: "filler-\(.)", status: "completed", conclusion: "success", completed_at: "2026-11-14T09:00:00Z", head_sha: $h, app: {slug: "github-actions"}, details_url: "https://github.com/o/r/actions/runs/100/job/1"}]')"
run 'huge check-runs payload still merges' 0 open false develop "$big"
expect_merged 'huge check-runs payload still merges'

run 'draft PR' 3 open true develop "$green"
expect_not_merged 'draft PR'
run 'closed PR' 3 closed false develop "$green"
run 'base is neither develop nor main' 3 open false feature/x "$green"
expect_not_merged 'base is neither develop nor main'

gate_fails() { echo 2 > "$fix/gate-code"; }
EXTRA_SETUP=gate_fails run 'Codex review fails: propagates 2' 2 open false develop "$green"
expect_not_merged 'Codex review fails: propagates 2'
gate_fails1() { echo 1 > "$fix/gate-code"; }
EXTRA_SETUP=gate_fails1 run 'Codex findings: propagates 1 from the gate as 2' 2 open false develop "$green"
if grep -q '^gate 7 .*--request' "$work/ci-ok green on head merges/calls"; then echo "ok   gate called with --request"
else echo "FAIL gate call: $(grep '^gate' "$work/ci-ok green on head merges/calls")"; fails=$((fails + 1)); fi
run 'ci-ok is checked before the Codex gate' 1 open false develop "$(checks "$(cr ci-ok completed failure $t1)")"
if grep -q '^gate' "$work/ci-ok is checked before the Codex gate/calls"; then echo "FAIL gate ran after a red ci-ok"; fails=$((fails + 1)); else echo "ok   gate not reached after a red ci-ok"; fi

# The head moves while waiting for ci-ok: the first poll is pending, the head then changes (and ci-ok turns green on the old SHA).
head_moves() { jq -n --arg h "$old" '{state: "open", draft: false, base: {ref: "develop"}, head: {sha: $h}}' > "$fix/pull2.json"; }
EXTRA_SETUP=head_moves run 'push during --wait' 4 open false develop "$(checks "$(cr ci-ok in_progress '' '')")" --wait 3
expect_not_merged 'push during --wait'
# ci-ok turns green after one poll: --wait succeeds.
turns_green() { checks "$(cr ci-ok completed success $t1)" > "$fix/checks2.json"; }
EXTRA_SETUP=turns_green run '--wait: pending then green' 0 open false develop "$(checks "$(cr ci-ok in_progress '' '')")" --wait 5
expect_merged '--wait: pending then green'
run '--wait expires while pending' 1 open false develop "$(checks "$(cr ci-ok in_progress '' '')")" --wait 1

# gh rejects the merge because the head moved after the verification (--match-head-commit).
merge_rejected() { touch "$fix/merge-fails"; jq -n --arg h "$old" '{state: "open", draft: false, base: {ref: "develop"}, head: {sha: $h}}' > "$fix/pull2.json"; }
EXTRA_SETUP=merge_rejected run '--match-head-commit rejected' 4 open false develop "$green"
merge_fails_same() { touch "$fix/merge-fails"; }
EXTRA_SETUP=merge_fails_same run 'merge fails with the head unchanged' 3 open false develop "$green"

run '--dry-run does not merge' 0 open false develop "$green" --dry-run
expect_not_merged '--dry-run does not merge'
if grep -q -- '--request' "$work/--dry-run does not merge/calls"; then echo "FAIL --dry-run posts a review request"; fails=$((fails + 1)); else echo "ok   --dry-run never requests a review"; fi
run '--dry-run with red ci-ok still rejects' 1 open false develop "$(checks "$(cr ci-ok completed failure $t1)")" --dry-run

run 'usage: --admin is not accepted' 3 open false develop "$green" --admin
expect_not_merged 'usage: --admin is not accepted'
run 'usage: --auto is not accepted' 3 open false develop "$green" --auto
run 'usage: --wait needs a number' 3 open false develop "$green" --wait soon
code=0; FIX="$work/x" PATH="$work/bin:$PATH" GH_REPO=o/r bash "$work/scripts/pr-merge.sh" > /dev/null 2>&1 || code=$?
if [ "$code" = 3 ]; then echo "ok   usage: no PR number"; else echo "FAIL no PR number: exit $code"; fails=$((fails + 1)); fi


# Finding 1: only a ci-ok of the `CI` pull_request run of THIS PR counts (a workflow_dispatch run never ran qa-release-gate).
two_runs() { jq -s '{workflow_runs: (map(.workflow_runs) | add)}' <(wr 100 CI pull_request 7) <(wr 200 CI workflow_dispatch none) > "$fix/runs.json"; }
mixed="$(checks "$(cr ci-ok completed failure $t1 "$head" 100)" "$(cr ci-ok completed success $t2 "$head" 200)")"
EXTRA_SETUP=two_runs run 'dispatch: green dispatch run after a red PR run stays red' 1 open false main "$mixed"
expect_not_merged 'dispatch: green dispatch run after a red PR run stays red'
only_dispatch="$(checks "$(cr ci-ok completed success $t1 "$head" 200)")"
EXTRA_SETUP=two_runs run 'dispatch: green dispatch run alone is absent' 1 open false main "$only_dispatch"
expect_not_merged 'dispatch: green dispatch run alone is absent'
if grep -q 'absent\|is absent' "$work/dispatch: green dispatch run alone is absent/out"; then echo "ok   dispatch-only reported as absent"; else echo "FAIL dispatch-only not reported absent"; fails=$((fails + 1)); fi
EXTRA_SETUP=two_runs run 'dispatch: green PR run, red dispatch run still merges' 0 open false develop "$(checks "$(cr ci-ok completed success $t1 "$head" 100)" "$(cr ci-ok completed failure $t2 "$head" 200)")"
other_pr() { wr 100 CI pull_request 99 > "$fix/runs.json"; }
EXTRA_SETUP=other_pr run 'near miss: pull_request run of another PR number' 1 open false develop "$green"
expect_not_merged 'near miss: pull_request run of another PR number'
other_name() { wr 100 Jira pull_request 7 > "$fix/runs.json"; }
EXTRA_SETUP=other_name run 'near miss: pull_request run of another workflow' 1 open false develop "$green"
no_runs() { echo '{"workflow_runs":[]}' > "$fix/runs.json"; }
EXTRA_SETUP=no_runs run 'no workflow runs at all' 1 open false develop "$green"
attempt2() { wr 100 CI pull_request 7 2 > "$fix/runs.json"; }
EXTRA_SETUP=attempt2 run 're-run attempt 2 of the PR run still counts' 0 open false develop "$green"
run 'check-run without a run id in details_url is ignored' 1 open false develop "$(checks "$(cr ci-ok completed success $t1 | jq '.details_url = "https://example.test/x"')")"

# Codex P1: the run must have been created for the PR's CURRENT base (retarget develop -> main keeps the head, no new CI).
run_for() { local rb="$1"; eval "run_for_setup() { wr 100 CI pull_request 7 1 $rb > \"\$fix/runs.json\"; }"; EXTRA_SETUP=run_for_setup; }
run_for develop; run 'retarget: green run created for develop, PR now targets main' 1 open false main "$green"
expect_not_merged 'retarget: green run created for develop, PR now targets main'
if grep -q 'CI ran against develop; the PR now targets main: close and reopen the PR (or push)' "$work/retarget: green run created for develop, PR now targets main/out"; then echo "ok   retarget message is actionable"; else echo "FAIL retarget message"; fails=$((fails + 1)); fi
run_for develop; run 'same run, PR still targets develop' 0 open false develop "$green"
run_for main; run 'near miss: run for main, PR targets main' 0 open false main "$green"
run_for main; run 'retarget the other way: run for main, PR now targets develop' 1 open false develop "$green"
both_bases() { jq -s '{workflow_runs: (map(.workflow_runs) | add)}' <(wr 100 CI pull_request 7 1 develop) <(wr 300 CI pull_request 7 1 main) > "$fix/runs.json"; }
EXTRA_SETUP=both_bases run 'runs for develop and main: the main one counts (green on it)' 0 open false main "$(checks "$(cr ci-ok completed failure $t1 "$head" 100)" "$(cr ci-ok completed success $t2 "$head" 300)")"
EXTRA_SETUP=both_bases run 'runs for develop and main: a green develop run does not rescue a red main one' 1 open false main "$(checks "$(cr ci-ok completed success $t2 "$head" 100)" "$(cr ci-ok completed failure $t1 "$head" 300)")"
EXTRA_SETUP=

# Codex finding: ci-ok is re-read after the review gate; a re-run that turns red or pending during the wait blocks the merge.
red_in_gate() { checks "$(cr ci-ok completed failure $t2)" > "$fix/checks-after-gate.json"; }
EXTRA_SETUP=red_in_gate run 'ci-ok turns red during the review gate' 1 open false develop "$green" --wait 5
expect_not_merged 'ci-ok turns red during the review gate'
if grep -q 'after the Codex review' "$work/ci-ok turns red during the review gate/out"; then echo "ok   red-after-gate logged"; else echo "FAIL red-after-gate log"; fails=$((fails + 1)); fi
pending_in_gate() { checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok in_progress '' '')" > "$fix/checks-after-gate.json"; }
EXTRA_SETUP=pending_in_gate run 'ci-ok turns pending during the review gate' 1 open false develop "$green" --wait 5
expect_not_merged 'ci-ok turns pending during the review gate'
EXTRA_SETUP=red_in_gate run 'ci-ok turns red during the gate, dry-run' 1 open false develop "$green" --dry-run
green_in_gate() { checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok completed success $t2)" > "$fix/checks-after-gate.json"; }
EXTRA_SETUP=green_in_gate run 'near miss: ci-ok re-run stays green during the gate' 0 open false develop "$green" --wait 5
expect_merged 'near miss: ci-ok re-run stays green during the gate'

# Review defect 1: the base is re-read right before merging (a retarget triggers no CI): a changed base, a closed or a draft PR do not merge.
pull2() { jq -n --arg st "$1" --argjson d "$2" --arg b "$3" --arg h "$4" '{state: $st, draft: $d, base: {ref: $b}, head: {sha: $h}}' > "$fix/pull2.json"; }
retarget_main() { pull2 open false main "$head"; }
EXTRA_SETUP=retarget_main run 'base retargeted to main during the wait: not merged, exit 4' 4 open false develop "$green" --wait 5
expect_not_merged 'base retargeted to main during the wait: not merged, exit 4'
if grep -q 'base changed.*develop.*main' "$work/base retargeted to main during the wait: not merged, exit 4/out"; then echo "ok   retarget message names both bases"; else echo "FAIL retarget message"; fails=$((fails + 1)); fi
EXTRA_SETUP=retarget_main run 'base retargeted, dry-run' 4 open false develop "$green" --dry-run
retarget_dev() { pull2 open false develop "$head"; }
EXTRA_SETUP=retarget_dev run 'main to develop retarget is also caught' 4 open false main "$green"
same_base() { pull2 open false develop "$head"; }
EXTRA_SETUP=same_base run 'near miss: same base and head on the recheck merges' 0 open false develop "$green"
expect_merged 'near miss: same base and head on the recheck merges'
closed_late() { pull2 closed false develop "$head"; }
EXTRA_SETUP=closed_late run 'closed before the merge: exit 3' 3 open false develop "$green"
expect_not_merged 'closed before the merge: exit 3'
draft_late() { pull2 open true develop "$head"; }
EXTRA_SETUP=draft_late run 'turned draft before the merge: exit 3' 3 open false develop "$green"
EXTRA_SETUP=draft_late run 'turned draft before the merge, dry-run' 3 open false develop "$green" --dry-run

# Review defect 4: a gh failure while polling or before merging is exit 3, never «head moved» (4).
pulls_fail_mid_wait() { echo 1 > "$fix/pulls-fail-after"; }
EXTRA_SETUP=pulls_fail_mid_wait run 'gh fails reading the PR mid-wait: exit 3' 3 open false develop "$(checks "$(cr ci-ok in_progress '' '')")" --wait 3
expect_not_merged 'gh fails reading the PR mid-wait: exit 3'
if grep -q 'head moved' "$work/gh fails reading the PR mid-wait: exit 3/out"; then echo "FAIL gh failure reported as head moved"; fails=$((fails + 1)); else echo "ok   gh failure not reported as head moved"; fi
EXTRA_SETUP=pulls_fail_mid_wait run 'gh fails reading the PR before the merge: exit 3' 3 open false develop "$green"
expect_not_merged 'gh fails reading the PR before the merge: exit 3'
merge_fails_then_pulls_fail() { touch "$fix/merge-fails"; echo 2 > "$fix/pulls-fail-after"; }
EXTRA_SETUP=merge_fails_then_pulls_fail run 'merge fails and the PR cannot be re-read: exit 3' 3 open false develop "$green"

# Review defect 2: filter=all, so an earlier green attempt stays visible after a later re-run (the default filter=latest hides it).
if grep -q 'filter=all' "$work/ci-ok green on head merges/calls"; then echo "ok   check-runs read with filter=all"; else echo "FAIL check-runs not read with filter=all"; fails=$((fails + 1)); fi
run 'attempt 1 green, attempt 2 later red: red' 1 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok completed failure $t2)")"
run 'attempt 1 green, attempt 2 later still running: pending' 1 open false develop "$(checks "$(cr ci-ok completed success $t1)" "$(cr ci-ok in_progress '' '')")"
run 'attempt 1 red, attempt 2 later green: green' 0 open false develop "$(checks "$(cr ci-ok completed failure $t1)" "$(cr ci-ok completed success $t2)")"

# Review defect 3: only a check-run of the GitHub Actions app counts.
forged="$(checks "$(cr ci-ok completed success $t1 "$head" 100 evil-app)")"
run 'forged ci-ok from another app with a valid-looking details_url' 1 open false develop "$forged"
expect_not_merged 'forged ci-ok from another app with a valid-looking details_url'
run 'forged green does not rescue a red real ci-ok' 1 open false develop "$(checks "$(cr ci-ok completed failure $t1)" "$(cr ci-ok completed success $t2 "$head" 100 evil-app)")"
run 'near miss: github-actions-like slug is not github-actions' 1 open false develop "$(checks "$(cr ci-ok completed success $t1 "$head" 100 github-actions-bot)")"

if [ "$fails" -ne 0 ]; then echo "pr-merge: $fails failed"; exit 1; fi
echo "pr-merge: all checks passed"
