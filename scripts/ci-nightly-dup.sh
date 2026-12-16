#!/usr/bin/env bash
# Whether the scheduled dispatch of .github/workflows/verify.yml (job `nightly`) can stand down because a nightly already
# exists today. GitHub's `schedule` is best-effort (it may delay or drop a run; bds-ps got no run at all on 2026-12-15/16
# and sibling repos' crons ran ~19 h late), so two crons aim at the same night and only the first that finds no nightly
# today dispatches one. A nightly run by hand the same day also counts. Ported from bds-ps scripts/ci-nightly-dup.sh;
# here the check is made BEFORE dispatching (the scheduled run only dispatches), so no run ever has to cancel itself.
#   scripts/ci-nightly-dup.sh   prints «dup=true» and «dup_of=<run id>», or «dup=false»
# dup=true when a nightly (scripts/lib/ci-nightly-runs.sh: not cancelled, any state, red included) was created today
# (UTC). Any API error or malformed answer prints dup=false: a doubt dispatches (a duplicate costs minutes, a missing
# nightly costs a day). CI_NIGHTLY_TODAY overrides today's date (YYYY-MM-DD), for the tests. Exit code is always 0.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/ci-nightly-runs.sh
. "$here/lib/ci-nightly-runs.sh"
repo="${GITHUB_REPOSITORY:-}"
today="${CI_NIGHTLY_TODAY:-$(date -u +%F)}"
no() { echo "ci-nightly-dup: dispatches the nightly: $1" >&2; echo "dup=false"; exit 0; }
[ -n "$repo" ] || no "GITHUB_REPOSITORY is empty"
runs="$(ci_nightly_runs "$repo" 2>/dev/null)" || no "cannot list the nightlies"
other="$(jq -r --arg d "$today" '[.[] | select((.created_at // "") | startswith($d))] | min_by(.id) | .id // ""' <<<"$runs" 2>/dev/null)" ||
  no "unreadable answer"
[ -n "$other" ] || no "no nightly today ($today)"
[[ "$other" =~ ^[0-9]+$ ]] || no "unreadable run id («$other»)"
echo "ci-nightly-dup: a nightly already exists today (run $other): this cron stands down" >&2
echo "dup=true"
echo "dup_of=$other"
