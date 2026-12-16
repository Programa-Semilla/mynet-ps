#!/usr/bin/env bash
# The release gate of constitution VII.10, read live by scripts/pr-merge.sh right before it merges a release into main:
# a release does not merge while the last nightly is red, nor without a green end-to-end run on a develop commit that
# contains everything being released.
#
#   scripts/ci-nightly-gate.sh <release head sha>   (GITHUB_REPOSITORY or GH_REPO = owner/repo; gh with read access)
#
#   1. The newest nightly that reached a verdict (scripts/lib/ci-nightly-runs.sh: «verify (nightly, develop)», not
#      cancelled, completed with success or failure) must not be red. A red nightly filed its Jira bugs
#      (scripts/ci-nightly-jira.sh) and is fixed first; a nightly run by hand that ends green clears it.
#   2. Some green run must contain the release head (GitHub compare <head>...<run head> is «identical» or «ahead»):
#      a green nightly, or a green manual run of develop («verify (manual): …») whose test-e2e job succeeded.
#      Nightlies are tried first, newest first; then the newest 20 manual runs.
# Exit: 0 passes; 1 blocked (the reason and the command that unblocks it on stderr); 2 usage; 3 GitHub could not be read
# (fail closed: retry). Ported from bds-ps's «release needs a green nightly» rule (VII.10 there).
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/ci-nightly-runs.sh
. "$here/lib/ci-nightly-runs.sh"
H="${1:-}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
log() { echo "ci-nightly-gate: $*" >&2; }
[[ "$H" =~ ^[0-9a-f]{40}$ ]] || { log "usage: ci-nightly-gate.sh <full release head sha>"; exit 2; }
[ -n "$repo" ] || { log "GITHUB_REPOSITORY (or GH_REPO) is empty"; exit 2; }
run_it='gh workflow run verify.yml --ref develop -f motivo="nightly before release" -f e2e=true -f nightly=true'

runs="$(ci_nightly_runs "$repo")" || { log "cannot list the nightlies"; exit 3; }
last="$(ci_nightly_last_verdict "$repo")" || { log "cannot read the last nightly"; exit 3; }
if [ -n "$last" ]; then
  read -r lid lconc lsha <<<"$last"
  if [ "$lconc" != success ]; then
    log "the last nightly (run $lid, develop ${lsha:0:7}) is red: fix it (its Jira bugs, label e2e-nightly) and get a green nightly first: $run_it"
    exit 1
  fi
fi

contains() { # <run head sha>: the release head is that commit or one of its ancestors
  local st
  st="$(gh api "repos/$repo/compare/$H...$1" --jq '.status')" || return 2
  [ "$st" = identical ] || [ "$st" = ahead ]
}
mapfile -t green < <(jq -r '.[] | select(.status == "completed" and .conclusion == "success") | "\(.id) \(.head_sha)"' <<<"$runs")
for g in "${green[@]}"; do
  rc=0; contains "${g#* }" || rc=$?
  [ "$rc" != 2 ] || { log "cannot compare ${H:0:7} with ${g#* }"; exit 3; }
  if [ "$rc" = 0 ]; then log "green nightly run ${g%% *} (develop ${g#* }) contains ${H:0:7}."; exit 0; fi
done

manual="$(gh api "repos/$repo/actions/workflows/verify.yml/runs?branch=develop&event=workflow_dispatch&status=success&per_page=100")" ||
  { log "cannot list the manual runs"; exit 3; }
mapfile -t man < <(jq -r '[.workflow_runs[]? | select(.event == "workflow_dispatch" and .head_branch == "develop"
    and .conclusion == "success" and ((.display_title // "") | startswith("verify (manual)")))] | sort_by(-.id) | .[:20][]
  | "\(.id) \(.head_sha)"' <<<"$manual")
for m in "${man[@]}"; do
  rc=0; contains "${m#* }" || rc=$?
  [ "$rc" != 2 ] || { log "cannot compare ${H:0:7} with ${m#* }"; exit 3; }
  [ "$rc" = 0 ] || continue
  e2e="$(gh api "repos/$repo/actions/runs/${m%% *}/jobs?per_page=100" --jq '[.jobs[]? | select(.name == "test-e2e")][0].conclusion // ""')" ||
    { log "cannot read the jobs of run ${m%% *}"; exit 3; }
  if [ "$e2e" = success ]; then log "green manual run ${m%% *} with end-to-end (develop ${m#* }) contains ${H:0:7}."; exit 0; fi
done

log "no green nightly or manual end-to-end run contains ${H:0:7} (constitution VII.10): $run_it"
exit 1
