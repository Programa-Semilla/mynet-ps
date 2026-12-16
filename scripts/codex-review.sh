#!/usr/bin/env bash
# Local Codex review before pushing (shift-left of the PR review). Same reviewer the GitHub app runs on the PR,
# but on the local diff against develop, with the user's ChatGPT login, so it catches findings before the push
# that restarts CI. Usage: scripts/codex-review.sh [--base <branch>] [--uncommitted] [--log <file>]
# Exit: 0 reviewed (read the findings in the output: Codex reports P1/P2 findings in prose), 3 usage/codex missing,
# 4 Codex failed or timed out (never silently treated as clean). Full log goes to the file; the tail is printed.
# A ChatGPT usage limit is also exit 4 (callers check 4), with its own message and the reset time: do not retry
# before then; a fresh read-only review agent stands in for the phase (spec 009 handoff, phases 5–9).
set -euo pipefail
base=develop mode=base log="" timeout_s="${CODEX_REVIEW_TIMEOUT:-900}"
while [ $# -gt 0 ]; do
  case "$1" in
    --base) base="${2:?}"; mode=base; shift 2 ;;
    --uncommitted) mode=uncommitted; shift ;;
    --log) log="${2:?}"; shift 2 ;;
    *) echo "usage: $0 [--base <branch>] [--uncommitted] [--log <file>]" >&2; exit 3 ;;
  esac
done
command -v codex >/dev/null || { echo "codex CLI not installed" >&2; exit 3; }
codex login status >/dev/null 2>&1 || { echo "codex not logged in (codex login)" >&2; exit 3; }
log="${log:-$(mktemp -t codex-review.XXXXXX.log)}"
args=(review --base "$base"); [ "$mode" = uncommitted ] && args=(review --uncommitted)
echo "codex ${args[*]} (log: $log)" >&2
if ! timeout "$timeout_s" codex "${args[@]}" >"$log" 2>&1; then
  if limit="$(grep -m1 -iE "hit your usage limit" "$log")"; then
    echo "codex review: ChatGPT usage limit reached, no review ran. Do not retry before the reset time;" \
      "a fresh read-only review agent stands in. Reset: try again${limit#*try again}" >&2
    exit 4
  fi
  echo "codex review failed or timed out after ${timeout_s}s; last lines:" >&2; tail -15 "$log" >&2; exit 4
fi
# Codex ends with its verdict; print only that part, the log keeps the test runs it triggered.
tail -40 "$log"
