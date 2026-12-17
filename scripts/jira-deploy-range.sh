#!/usr/bin/env bash
# Prints the git range whose RS keys the GCP deploy moves to «en-main» and «produccion» (scripts/jira-sync.sh --range,
# job `jira` of .github/workflows/deploy-gcp.yml): what main gained since the last SUCCESSFUL production deploy
# (maintenance off) whose commit is <previous deployed sha>. Mentoory uses a release tag for this
# (its scripts/jira-deploy-range.sh); mynet has no tags, so the workflow passes the head of that previous run.
#   scripts/jira-deploy-range.sh [<previous deployed sha>]   (from the repository, full history; prints one line)
#   - a full sha that exists here and is an ancestor of HEAD: «<sha>..HEAD»; the same commit as HEAD: an EMPTY line
#     (a redeploy, or the maintenance page toggled: nothing new to move);
#   - otherwise (none: the first deploy; unknown or not an ancestor: a force push), only what this release merged:
#     «HEAD^1..HEAD», or «HEAD» when HEAD has no parent. Never all of main by accident (mentoory: ~375 keys, > 5 min).
set -euo pipefail
prev="${1:-}"
head="$(git rev-parse HEAD)"
if [[ "$prev" =~ ^[0-9a-f]{40}$ ]] && git cat-file -e "${prev}^{commit}" 2>/dev/null &&
  git merge-base --is-ancestor "$prev" HEAD 2>/dev/null; then
  if [ "$prev" = "$head" ]; then echo ""; else echo "${prev}..HEAD"; fi
elif git rev-parse -q --verify 'HEAD^1^{commit}' >/dev/null; then
  echo "HEAD^1..HEAD"
else
  echo "HEAD"
fi
