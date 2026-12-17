#!/usr/bin/env bash
# Prints the commit of the last production deploy whose Jira sync COMPLETED, the base of scripts/jira-deploy-range.sh in
# job `jira` of .github/workflows/deploy-gcp.yml: the newest successful run of deploy-gcp.yml on main named
# «Deploy (GCP) maintenance=off» (not this run) whose job «Jira» has its step «en producción» concluded success (the step
# runs jira-sync.sh --strict, so any Jira warning fails it). A deploy whose sync failed, was skipped (nothing new) or
# never ran is passed over, so its keys come again with the next deploy (Codex review). When none of them synced, the
# first parent of the oldest one (all of them unsynced). Run from the checkout (full history).
#   scripts/jira-deploy-base.sh <this run id>   (GITHUB_REPOSITORY, gh with actions: read; prints a sha or nothing)
# Walks the whole history of candidate runs, newest first (no cap: a cap would hide the real base after a long Jira
# outage, Codex review). Exit 0: a sha, or nothing when no such deploy exists. Exit 3 on any API error
# (prints nothing and a ::warning::): the caller then syncs only what this release merged AND must not let this run
# become a base, or the keys of an earlier unsynced deploy would be skipped for good (Codex review).
set -uo pipefail
self="${1:-0}"
repo="${GITHUB_REPOSITORY:-}"
none() { echo "::warning title=Jira::$1: syncing only what this release merged." >&2; exit 3; }
[ -n "$repo" ] || none "GITHUB_REPOSITORY is empty"
[[ "$self" =~ ^[0-9]+$ ]] || none "run id «$self» is not a number"
runs="$(gh api --paginate "repos/$repo/actions/workflows/deploy-gcp.yml/runs?branch=main&status=success&per_page=100" \
  --jq "[.workflow_runs[] | select(.id != $self and .conclusion == \"success\" and .head_branch == \"main\"
    and .display_title == \"Deploy (GCP) maintenance=off\")] | sort_by(-.id) | .[] | \"\(.id) \(.head_sha)\"")" ||
  none "cannot list the previous deploys"
oldest=""
while read -r id sha; do
  [ -n "${id:-}" ] || continue
  step="$(gh api "repos/$repo/actions/runs/$id/jobs?per_page=100" \
    --jq '[.jobs[]? | select(.name == "Jira") | .steps[]? | select(.name == "en producción") | .conclusion][0] // ""')" ||
    none "cannot read the jobs of run $id"
  if [ "$step" = success ]; then echo "$sha"; exit 0; fi
  oldest="$sha"
done < <(sort -k1,1nr <<<"$runs")
# Live deploys exist but none synced (the first syncs failed, or they predate the Jira job): start before the OLDEST of
# them, its first parent, so none of their keys is dropped (Codex review). Needs the full history (fetch-depth 0).
if [ -n "$oldest" ]; then
  parent="$(git rev-parse -q --verify "${oldest}^1^{commit}" 2>/dev/null)" || none "cannot resolve the parent of ${oldest}"
  echo "$parent"
fi
exit 0
