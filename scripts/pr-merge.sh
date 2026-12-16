#!/usr/bin/env bash
# The only way to merge a PR (CLAUDE.md; contract: specs/007-mejora-continua-ci-cd/contracts/pr-merge.md). GitHub branch
# protection is not available on this plan (external-facts F7), so the guard is this script: it verifies, in order, and
# stops at the first failure, then merges with --match-head-commit so a push in between is rejected by GitHub.
#   scripts/pr-merge.sh <pr> [--wait <seconds>] [--dry-run]
#   --wait <s>   poll every 30 s (PR_MERGE_POLL overrides, for tests) while `ci-ok` is pending/absent and while the
#                Codex review is pending, up to <s> seconds in total (default 0: check once).
#   --dry-run    run every verification, never request a review and never merge.
# Checks: 1 the PR is open, not a draft, base develop or main; 2 the head SHA is read once (H); 3 a check-run named
# exactly `ci-ok` of H, from the `CI` run of event pull_request of THIS PR (a workflow_dispatch run does not count), is
# completed and success (latest completed wins; a tie needs every tied run green);
# 4 scripts/pr-review-gate.sh <pr> --request passes (for a PR into main, scripts/qa-release-gate.sh --open-prs-only and scripts/ci-nightly-gate.sh also pass right before merging), then ci-ok is re-read (a re-run during the wait may turn it red or
# pending; exit 1), then state, draft, base and head are re-read (changed base or head: exit 4; closed or draft: exit 3); 5 `gh pr merge --squash --match-head-commit H`
# (`--merge` when the base is main: a squash would break the ancestry develop → main).
# Exit: 0 merged (or dry-run would merge); 1 ci-ok absent, pending or red; 2 Codex review does not pass;
#       3 usage, gh unavailable (also mid-run), or the PR is not mergeable by this tool (closed, draft, other base, merge error);
#       4 the head changed during the verification.
# No --admin or --auto: they are neither accepted nor passed to gh.
set -euo pipefail

usage() { sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 3; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ci-ok-runs.sh disable=SC1091
. "$here/lib/ci-ok-runs.sh"

pr="${1:-}"; [[ "$pr" =~ ^[0-9]+$ ]] || usage; shift
wait_s=0 dry=false
while [ $# -gt 0 ]; do
  case "$1" in
    --wait) [[ "${2:-}" =~ ^[0-9]+$ ]] || usage; wait_s="$2"; shift 2 ;;
    --dry-run) dry=true; shift ;;
    *) usage ;;
  esac
done
poll="${PR_MERGE_POLL:-30}"

repo="${GH_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}" || exit 3
log() { echo "pr-merge: $*" >&2; }

# Both return non-zero on a gh failure; the callers turn that into exit 3 (an `exit` inside $(…) would only end the
# subshell and leave an empty value to be misread as «the head moved»).
pull_json() { gh api "repos/$repo/pulls/$pr" || { log "cannot read #$pr through gh"; return 1; }; }
pull_info() { local j; j="$(pull_json)" || return 1; jq -r '[.state, (.draft | tostring), .base.ref, .head.sha] | join(" ")' <<<"$j"; }
pr_head() { local i; i="$(pull_info)" || return 1; echo "${i##* }"; }

# 1 + 2: state, draft, base, and the head SHA read once.
info="$(pull_info)" || exit 3
read -r state draft base H <<<"$info"
[ "$state" = open ] || { log "#$pr is not open ($state)."; exit 3; }
[ "$draft" = false ] || { log "#$pr is a draft."; exit 3; }
case "$base" in develop | main) ;; *) log "#$pr targets «$base», not develop or main."; exit 3 ;; esac

# 3: ci-ok of H. Prints green | red | pending | absent.
ci_ok_state() {
  local r; r="$(ci_ok_runs "$repo" "$H" "$pr" "$base")" || return 1
  jq -r '
    . as $r
    | if ($r | length) == 0 then "absent"
      elif ($r | any(.status != "completed")) then "pending"
      else ($r | map(.completed_at // "") | max) as $last
        | if [$r[] | select((.completed_at // "") == $last)] | all(.conclusion == "success") then "green" else "red" end
      end' <<<"$r"
}

deadline=$(( $(date +%s) + wait_s ))
while :; do
  s="$(ci_ok_state)" || exit 3
  [ "$s" = green ] && break
  if [ "$s" = red ]; then log "ci-ok is red for ${H:0:7}."; exit 1; fi
  h="$(pr_head)" || exit 3
  [ "$h" = "$H" ] || { log "the head moved while waiting (was ${H:0:7})."; exit 4; }
  if [ "$s" = absent ] && [ "$(date +%s)" -ge "$deadline" ]; then
    old="$(ci_run_bases "$repo" "$H" "$pr" | grep -vx "$base" | paste -sd, -)" || old=""
    [ -z "$old" ] || log "CI ran against $old; the PR now targets $base: close and reopen the PR (or push) to get a fresh CI run."
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then log "ci-ok is $s for ${H:0:7} (only a completed success of that exact commit counts)."; exit 1; fi
  sleep "$poll"
done
log "ci-ok is green for ${H:0:7}."

# 4: Codex review of the head commit.
gate=("$here/pr-review-gate.sh" "$pr" --wait "$(( deadline - $(date +%s) > 0 ? deadline - $(date +%s) : 0 ))")
$dry || gate+=(--request)
rc=0; bash "${gate[@]}" || rc=$?
case "$rc" in 0) ;; 3) exit 3 ;; *) log "the Codex review does not pass (gate exit $rc)."; exit 2 ;; esac

# 4b: a CI re-run of the same head may have finished (or restarted) while the gate waited: re-read ci-ok.
s="$(ci_ok_state)" || exit 3
if [ "$s" != green ]; then log "ci-ok is $s for ${H:0:7} after the Codex review wait: not merged."; exit 1; fi

# 4c: a retarget triggers no CI (F20), so re-read state, draft, base and head right before merging: the verified base
# must still be the PR's base (else the ci-ok above is no evidence for it), and the PR must still be open and not draft.
info2="$(pull_info)" || exit 3
read -r state2 draft2 base2 head2 <<<"$info2"
[ "$state2" = open ] || { log "#$pr is no longer open ($state2): not merged."; exit 3; }
[ "$draft2" = false ] || { log "#$pr became a draft: not merged."; exit 3; }
[ "$head2" = "$H" ] || { log "the head changed during the verification (was ${H:0:7}): not merged."; exit 4; }
[ "$base2" = "$base" ] || { log "the base changed from $base to $base2 during the verification: ci-ok and the QA gate were verified for $base; not merged."; exit 4; }

# 4d: a release into main also needs the QA gate's live part: the open-QA-PR inventory can change after the release's CI
# passed (a qa/register-* or qa/regression-* PR opened later runs CI against develop, so it never re-runs the release's
# gate). Roadmap and defects (gate checks 1 to 3) were verified by that CI on the head; only the PR list is re-read.
if [ "$base" = main ] && [ -f "$here/qa-release-gate.sh" ]; then
  rc=0; out="$(GH_REPO="$repo" bash "$here/qa-release-gate.sh" --open-prs-only 2>&1)" || rc=$?
  if [ "$rc" != 0 ]; then printf '%s\n' "$out" >&2; log "the QA gate sees open QA work: not merged."; exit 1; fi
fi

# 4e: a release into main also needs the nightly (constitution VII.10, scripts/ci-nightly-gate.sh): the last nightly is
# not red, and a green nightly or manual end-to-end run contains the head. Read live: a nightly may end after the CI.
if [ "$base" = main ] && [ -f "$here/ci-nightly-gate.sh" ]; then
  rc=0; out="$(GITHUB_REPOSITORY="$repo" bash "$here/ci-nightly-gate.sh" "$H" 2>&1)" || rc=$?
  printf '%s\n' "$out" >&2
  if [ "$rc" != 0 ]; then log "the nightly gate does not pass (exit $rc): not merged."; exit 1; fi
fi

if $dry; then log "dry-run: #$pr would be merged at ${H:0:7}."; exit 0; fi

# 5: merge; GitHub rejects it if the head is no longer H.
# A release into main keeps the ancestry of develop (merge commit); a PR into develop is squashed.
strategy=--squash; [ "$base" != main ] || strategy=--merge
if ! gh pr merge "$pr" "$strategy" --match-head-commit "$H"; then
  h="$(pr_head)" || exit 3
  if [ "$h" != "$H" ]; then log "the head changed during the verification: not merged."; exit 4; fi
  log "gh could not merge #$pr."; exit 3
fi
log "#$pr merged at ${H:0:7}. Next: git push origin --delete <branch>, git worktree remove, git branch -D."
