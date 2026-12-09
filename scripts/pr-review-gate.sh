#!/usr/bin/env bash
# Review gate before `gh pr merge` (CLAUDE.md, git workflow): the Codex code review of the PR's head commit has
# finished, and every review thread Codex opened is resolved or answered by someone else.
#   scripts/pr-review-gate.sh <pr> [--wait <seconds>] [--request]
#   --wait <s>   poll every 30 s (PR_MERGE_POLL overrides, for tests), up to <s> seconds,
#                while the review is pending or stale (default 0: check once).
#   --request    if the last completed review is for an older commit, comment «@codex review» once (Codex reviews
#                on open, on ready-for-review and on that comment, not on later pushes).
# Exit: 0 pass; 1 unanswered Codex findings (listed); 2 review missing, running, or for an older commit; 3 usage/gh.
# Sources (GitHub API only, through `gh api`, so tests can fake `gh`): the summary comment Codex keeps updated
# (marker `codex-pull-request-review-summary`, state line `codex-review-state:v1 {json}`: code_review.commit_sha and
# .status), and the PR's review threads (GraphQL: isResolved and the comment authors). The state's
# `has_unresolved_findings` is not used: whether it follows thread resolution is not documented.
set -euo pipefail

bot="${CODEX_BOT:-chatgpt-codex-connector}" # GraphQL login; the REST login is "$bot[bot]"
usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 3; }

pr="${1:-}"; [[ "$pr" =~ ^[0-9]+$ ]] || usage; shift
wait_s=0 request=false
while [ $# -gt 0 ]; do
  case "$1" in
    --wait) [[ "${2:-}" =~ ^[0-9]+$ ]] || usage; wait_s="$2"; shift 2 ;;
    --request) request=true; shift ;;
    *) usage ;;
  esac
done

repo="${GH_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}" || exit 3
owner="${repo%%/*}" name="${repo#*/}"
poll="${PR_MERGE_POLL:-30}"

# Prints «<status> <commit_sha>» of the latest Codex code review, or «missing -».
review_state() {
  gh api "repos/$repo/issues/$pr/comments" --paginate | jq -rs --arg login "${bot}[bot]" '
    [.[][] | select(.user.login == $login and (.body | contains("codex-pull-request-review-summary")))]
    | last | .body // ""
    | (capture("codex-review-state:v1 (?<s>\\{.*\\}) -->").s // "{}") | fromjson
    | "\(.code_review.status // "missing") \(.code_review.commit_sha // "-")"'
}

# Lists «path:line  first line of the finding» for each Codex thread neither resolved nor answered by someone else.
# Every page of threads (gh api graphql --paginate needs $endCursor and pageInfo); the first 100 comments of each.
open_findings() {
  # shellcheck disable=SC2016 # GraphQL variables, expanded by GitHub, not by the shell
  gh api graphql --paginate -F owner="$owner" -F name="$name" -F pr="$pr" -f query='
    query($owner: String!, $name: String!, $pr: Int!, $endCursor: String) {
      repository(owner: $owner, name: $name) { pullRequest(number: $pr) {
        reviewThreads(first: 100, after: $endCursor) { pageInfo { hasNextPage endCursor } nodes {
          isResolved path line originalLine
          comments(first: 100) { nodes { author { login } body } } } } } } }' |
    jq -rs --arg bot "$bot" '
      .[].data.repository.pullRequest.reviewThreads.nodes[]
      | select(.comments.nodes[0].author.login == $bot and (.isResolved | not))
      | select([.comments.nodes[].author.login | select(. != $bot)] | length == 0)
      | "\(.path):\(.line // .originalLine // "?")  \(.comments.nodes[0].body | split("\n") | map(select(test("\\S"))) | first // "" | gsub("!\\[[^]]*\\]\\([^)]*\\)"; "") | gsub("<[^>]*>"; "") | gsub("\\*\\*"; "") | gsub("^\\s+|\\s+$"; ""))"'
}

pr_head() { gh api "repos/$repo/pulls/$pr" | jq -r .head.sha; }

deadline=$(( $(date +%s) + wait_s ))
requested=false
while :; do
  head="$(pr_head)" || exit 3 # re-read each time: a push while waiting changes what must be reviewed
  state="$(review_state)" || exit 3 # a gh failure must not read as «no review yet»
  read -r status reviewed <<<"$state"
  if [ "$status" = completed ] && [ "$reviewed" = "$head" ]; then
    break
  fi
  if [ "$status" = completed ] && $request && ! $requested; then
    gh api "repos/$repo/issues/$pr/comments" -f body='@codex review' >/dev/null || exit 3
    requested=true
    echo "pr-review-gate: last review is for ${reviewed:0:7}, head is ${head:0:7}: requested «@codex review»." >&2
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    case "$status" in
      missing) echo "pr-review-gate: #$pr has no Codex review yet (head ${head:0:7})." >&2 ;;
      completed) echo "pr-review-gate: #$pr was reviewed at ${reviewed:0:7}, not at head ${head:0:7} (use --request)." >&2 ;;
      *) echo "pr-review-gate: #$pr Codex review is «$status» (head ${head:0:7})." >&2 ;;
    esac
    exit 2
  fi
  sleep "$poll"
done

findings="$(open_findings)" || exit 3
if [ -n "$findings" ]; then
  echo "pr-review-gate: #$pr has Codex findings neither resolved nor answered:" >&2
  while IFS= read -r line; do printf '  %s\n' "$line" >&2; done <<<"$findings"
  echo "Fix each one, or reply on its thread with the reason, before merging." >&2
  exit 1
fi
now="$(pr_head)" || exit 3
if [ "$now" != "$reviewed" ]; then
  echo "pr-review-gate: #$pr head moved to ${now:0:7} after the review of ${reviewed:0:7}: run the gate again." >&2
  exit 2
fi
echo "pr-review-gate: #$pr Codex review of ${head:0:7} completed; no unanswered findings."
