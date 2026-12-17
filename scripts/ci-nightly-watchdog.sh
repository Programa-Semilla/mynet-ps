#!/usr/bin/env bash
# Watchdog for the nightly of .github/workflows/verify.yml: whether a nightly (scripts/lib/ci-nightly-runs.sh) finished
# recently. .github/workflows/nightly-watchdog.yml runs it on every develop push and every PR, events GitHub delivers at
# once, so it does not share the failure mode of what it watches (GitHub's best-effort `schedule`,
# docs/record/ci-external-facts.md F26). When it prints stale=true, that workflow goes red (GitHub notifies) and, on a
# develop push, files or comments the Jira bug «E2E nocturno: no corrió en las últimas horas»
# (scripts/ci-nightly-jira.sh --missing). It never touches verify's verdict. Ported from bds-ps (#1164).
#   scripts/ci-nightly-watchdog.sh   prints «stale=true|false» and «last=<updated_at of the newest finished nightly|never|?>»
# A nightly counts when it completed with success or failure (a red one already files its own bugs; one that skipped on
# an unchanged develop is a real, green one). NIGHTLY_MAX_AGE_H (default 30: one missed night plus slack) is the allowed
# age; CI_NIGHTLY_NOW (epoch seconds) overrides the clock, for the tests. An API error or a malformed answer prints
# stale=false and a ::warning:: (one push cannot tell; the next one checks again). Exit code is always 0.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/ci-nightly-runs.sh
. "$here/lib/ci-nightly-runs.sh"
repo="${GITHUB_REPOSITORY:-}"
max_h="${NIGHTLY_MAX_AGE_H:-30}"
now="${CI_NIGHTLY_NOW:-$(date -u +%s)}"
doubt() { echo "::warning title=Nightly watchdog::$1: could not check the nightly."; echo "stale=false"; echo "last=?"; exit 0; }
[ -n "$repo" ] || doubt "GITHUB_REPOSITORY is empty"
[[ "$max_h" =~ ^[0-9]+$ ]] || doubt "NIGHTLY_MAX_AGE_H «$max_h» is not a number"
runs="$(ci_nightly_runs "$repo" 2>/dev/null)" || doubt "the runs API failed"
# The most recently FINISHED one (max updated_at), not the newest id: a re-run of an older nightly keeps its id
# (Codex review). ISO-8601 UTC strings sort as times.
last="$(jq -r '[.[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure"))
  | .updated_at // ""] | max // "never" | if . == "" then "?" else . end' <<<"$runs" 2>/dev/null)" || doubt "unreadable answer"
if [ "$last" = never ]; then echo "stale=true"; echo "last=never"; exit 0; fi
t="$(date -u -d "$last" +%s 2>/dev/null)" || doubt "unreadable date «$last»"
if [ $((now - t)) -gt $((max_h * 3600)) ]; then echo "stale=true"; else echo "stale=false"; fi
echo "last=$last"
