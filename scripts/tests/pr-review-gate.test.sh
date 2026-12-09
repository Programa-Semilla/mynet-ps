#!/usr/bin/env bash
# Proves scripts/pr-review-gate.sh without network: a fake `gh` on the PATH answers from fixtures (PR head, issue
# comments, review threads) and logs every call. Near misses: a summary-like comment from another user, a Codex thread
# answered only by Codex, a thread a person opened, a review of an older commit.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../pr-review-gate.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Fake gh: `gh api <path>` and `gh api graphql` answer from $FIX; a POST (-f body=…) is logged.
echo "$*" >> "$FIX/calls"
[ "$1" = api ] || exit 9
case "$2" in
  graphql)
    if [[ " $* " == *" --paginate "* ]]; then cat "$FIX"/threads*.json; else cat "$FIX/threads.json"; fi ;;
  repos/o/r/pulls/7) # the head may advance after the first read (pull2.json)
    n=$(( $(cat "$FIX/pull-reads" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FIX/pull-reads"
    if [ "$n" -gt 1 ] && [ -f "$FIX/pull2.json" ]; then cat "$FIX/pull2.json"; else cat "$FIX/pull.json"; fi ;;
  repos/o/r/issues/7/comments) # fail-get / fail-post make that call fail like a gh outage
    if [ "${3:-}" = -f ]; then [ ! -f "$FIX/fail-post" ] || exit 1; echo '{}'
    else [ ! -f "$FIX/fail-get" ] || exit 1; cat "$FIX/comments.json"; fi ;;
  *) exit 9 ;;
esac
STUB
chmod +x "$work/bin/gh"

head=1111111111111111111111111111111111111111
old=2222222222222222222222222222222222222222
summary() { # <login> <status> <sha>
  jq -n --arg l "$1" --arg st "$2" --arg sha "$3" '{user: {login: $l}, body: ("<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 {\"code_review\":{\"commit_sha\":\"" + $sha + "\",\"has_any_findings\":true,\"has_unresolved_findings\":true,\"status\":\"" + $st + "\"},\"security_review\":{\"commit_sha\":null}} -->\n<details>…</details>")}'
}
thread() { # <resolved> <author>... (first author opens the thread)
  local resolved="$1"; shift
  jq -n --argjson r "$resolved" --args '{isResolved: $r, path: "scripts/x.sh", line: 28, originalLine: 28,
    comments: {nodes: [$ARGS.positional[] | {author: {login: .}, body: "**<sub><sub>![P2 Badge](https://x/y.svg)</sub></sub>  Run isolation checks**\n\nDetail."}]}}' "$@"
}

run() { # <name> <expected exit> <comments json> <threads json array> [args…]
  local name="$1" expected="$2" comments="$3" threads="$4"; shift 4
  local fix="$work/$name"; mkdir -p "$fix"
  echo "{\"head\":{\"sha\":\"$head\"}}" > "$fix/pull.json"
  echo "$comments" > "$fix/comments.json"
  jq -n --argjson t "$threads" '{data: {repository: {pullRequest: {reviewThreads: {nodes: $t, pageInfo: {hasNextPage: false, endCursor: null}}}}}}' > "$fix/threads.json"
  [ -z "${EXTRA_SETUP:-}" ] || "$EXTRA_SETUP" # sees this function's $fix (bash dynamic scope)
  : > "$fix/calls"
  local code=0
  FIX="$fix" GH_REPO=o/r PATH="$work/bin:$PATH" bash "$script" 7 "$@" > "$fix/out" 2>&1 || code=$?
  if [ "$code" = "$expected" ]; then echo "ok   $name"; else
    echo "FAIL $name: expected exit $expected, got $code"; sed 's/^/     /' "$fix/out"; fails=$((fails + 1)); fi
}

done_head="[$(summary 'chatgpt-codex-connector[bot]' completed $head)]"
codex=chatgpt-codex-connector

run 'completed on head, no threads' 0 "$done_head" '[]'
run 'unanswered finding' 1 "$done_head" "[$(thread false $codex)]"
if grep -q 'scripts/x.sh:28  Run isolation checks$' "$work/unanswered finding/out"; then echo "ok   finding listed with path, line and title"
else echo "FAIL finding not listed: $(cat "$work/unanswered finding/out")"; fails=$((fails + 1)); fi
run 'resolved finding' 0 "$done_head" "[$(thread true $codex)]"
run 'finding answered by a person' 0 "$done_head" "[$(thread false $codex dannyp)]"
run 'near miss: thread answered only by Codex' 1 "$done_head" "[$(thread false $codex $codex)]"
run 'near miss: thread opened by a person' 0 "$done_head" "[$(thread false dannyp)]"
run 'one of two findings open' 1 "$done_head" "[$(thread true $codex),$(thread false $codex)]"
run 'no review yet' 2 '[]' '[]'
run 'review running' 2 "[$(summary 'chatgpt-codex-connector[bot]' in_progress $head)]" '[]'
run 'near miss: summary-like comment from another user' 2 "[$(summary 'mallory' completed $head)]" '[]'
run 'review of an older commit' 2 "[$(summary 'chatgpt-codex-connector[bot]' completed $old)]" '[]'
if grep -q -- '-f body=@codex review' "$work/review of an older commit/calls"; then
  echo "FAIL posted a review request without --request"; fails=$((fails + 1)); else echo "ok   no request without --request"; fi
run 'older commit with --request' 2 "[$(summary 'chatgpt-codex-connector[bot]' completed $old)]" '[]' --request
if grep -q -- '-f body=@codex review' "$work/older commit with --request/calls"; then echo "ok   --request posts «@codex review»"
else echo "FAIL --request did not post"; fails=$((fails + 1)); fi
run 'latest summary wins' 0 "[$(summary 'chatgpt-codex-connector[bot]' completed $old),$(summary 'chatgpt-codex-connector[bot]' completed $head)]" '[]'
run 'usage: no PR number' 3 '[]' '[]' --oops

# Codex review of PR #25: the head moved while the gate waited, so a review of the old head must not pass.
head_moves() { echo "{\"head\":{\"sha\":\"$old\"}}" > "$fix/pull2.json"; }
second_page() { # one more page of threads, holding an open Codex finding
  jq -n --argjson t "[$(thread false $codex)]" \
    '{data: {repository: {pullRequest: {reviewThreads: {nodes: $t, pageInfo: {hasNextPage: false, endCursor: null}}}}}}' \
    > "$fix/threads2.json"
}
EXTRA_SETUP=head_moves run 'near miss: head moved after the first read' 2 "$done_head" '[]'
# …and threads past the first GraphQL page count (gh api graphql --paginate with $endCursor).
EXTRA_SETUP=second_page run 'open finding on the second page of threads' 1 "$done_head" "[$(thread true $codex)]"
if grep -q -- '--paginate' "$work/open finding on the second page of threads/calls" &&
  grep -q 'endCursor' "$work/open finding on the second page of threads/calls"; then
  echo "ok   threads read with --paginate and \$endCursor"; else echo "FAIL threads not paginated"; fails=$((fails + 1)); fi
EXTRA_SETUP=second_page run 'two open findings' 1 "$done_head" "[$(thread false $codex)]"
if [ "$(grep -c '^  scripts/x.sh:28  Run isolation checks$' "$work/two open findings/out")" = 2 ]; then echo "ok   every finding line indented"
else echo "FAIL finding lines: $(cat "$work/two open findings/out")"; fails=$((fails + 1)); fi

# A gh failure is exit 3 (usage/gh), never read as «review missing» (2) or «findings» (1).
fail_get() { : > "$fix/fail-get"; }
fail_post() { : > "$fix/fail-post"; }
EXTRA_SETUP=fail_get run 'gh fails reading the review summary' 3 "$done_head" '[]'
EXTRA_SETUP=fail_post run 'gh fails posting «@codex review»' 3 "[$(summary 'chatgpt-codex-connector[bot]' completed $old)]" '[]' --request

if [ "$fails" -ne 0 ]; then echo "pr-review-gate: $fails failed"; exit 1; fi
echo "pr-review-gate: all checks passed"
