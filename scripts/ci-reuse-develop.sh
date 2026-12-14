#!/usr/bin/env bash
# Whether a release (push to main) can skip the fast lane, integration and accessibility because a green develop run
# already checked the SAME TREE (job `changes` of .github/workflows/verify.yml, through scripts/ci-areas.sh). End-to-end
# never reuses: it always runs on main and gates deploy-prod. Ported from mentoory's scripts/ci-reuse-develop.sh (#202),
# adapted: mynet's develop verdict is the job `verify-push` of workflow `verify`, and a release PR develop -> main puts a
# SKIPPED `verify-push` (from its pull_request run) on the same develop commit, so only `verify-push` check runs of
# develop PUSH runs are read.
#   scripts/ci-reuse-develop.sh <sha>   run from the repository (fetch-depth 0); GH_TOKEN, GITHUB_REPOSITORY
#   (the job needs `actions: read` and `checks: read`). CI_NOW (UTC `YYYY-MM-DDTHH:MM:SSZ`) overrides «now» for tests.
# Prints exactly `reused=false`, or `reused=true`, `reuse_commit=<40 hex>` and `reuse_run=<id>`; the reason goes to
# stderr. `reused=true` only when ALL of these hold:
#   1. <sha> is a full sha whose commit exists (fetched from origin if missing).
#   2. Every page of the verify.yml runs on develop created in the last 45 days is read (`--paginate`); the pages must
#      add up to their total_count. Runs of event push or workflow_dispatch on head_branch develop are kept (filtered
#      here: the query string is not trusted). Every kept run's commit must be readable (fetched if missing), or the
#      tree of a run is unknown: no reuse.
#   3. Among them, the newest (created_at, then id) completed push run that concluded success, created in the last 14
#      days (so the 31-day re-run window of rule 4 lies inside what was read), whose commit has the tree of <sha>.
#      The run's conclusion is its latest attempt's and covers deploy-uat too: a run whose deploy failed is not green.
#   4. No run with that tree (push or manual) is NEWER than the chosen one and ended red, cancelled or otherwise not
#      green. Newer: created after it, or a re-run (run_attempt > 1 or missing) whose updated_at (missing: late) is at or
#      after the chosen run's created_at (GitHub re-runs a run only up to 30 days after its first run). Queued or running
#      runs do not count.
#   5. No NIGHTLY that tested that tree is newer than the chosen run and ended not green. A scheduled run has head_branch
#      main and main's sha (GitHub runs `schedule` from the default branch); the develop commit it tested is only in its
#      artifact `nightly-develop-<sha>` (exact name). Every completed non-green scheduled run created (or re-run) at or
#      after the chosen run's creation is read; a missing artifact, an unfetchable commit or an API error is a doubt.
#   6. The `verify-push` check runs (exact name, GitHub Actions app, every attempt: filter=all, every page) of the
#      chosen commit that belong to develop push runs (run id from details_url) include one of the chosen run, and ALL
#      of them are completed and succeeded: a red attempt re-run to green still voids the reuse (conservative).
# Any API or git error, an interruption or a stray failure prints reused=false: a doubt always runs everything.
# Exit code is always 0. The result is printed once, at the end.
set -uo pipefail
printed=0
emit() { [ "$printed" = 1 ] || { printed=1; printf '%s\n' "$1"; }; }
trap 'emit reused=false; exit 0' EXIT
trap 'echo "ci-reuse-develop: no reuse: interrupted" >&2; exit 0' TERM INT HUP

sha="${1:-}"
repo="${GITHUB_REPOSITORY:-}"
stamp='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
no() { echo "ci-reuse-develop: no reuse: $1" >&2; emit reused=false; exit 0; }
hex() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
present() { # <sha>: the commit is here, fetched from origin if needed (never turning a full clone shallow)
  git cat-file -e "$1^{commit}" 2>/dev/null && return 0
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
    git fetch --quiet --no-tags --depth=1 origin "$1" </dev/null >/dev/null 2>&1 || return 1
  else
    git fetch --quiet --no-tags origin "$1" </dev/null >/dev/null 2>&1 || return 1
  fi
  git cat-file -e "$1^{commit}" 2>/dev/null
}
tree_of() { git rev-parse --verify --quiet "$1^{tree}" 2>/dev/null; }

hex "$sha" || no "sha «$sha» is not a full sha"
[ -n "$repo" ] || no "GITHUB_REPOSITORY is empty"
now="${CI_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
[[ "$now" =~ $stamp ]] || no "CI_NOW «$now» is not a UTC timestamp"
since="$(date -u -d "$now - 45 days" +%Y-%m-%d 2>/dev/null)" || no "cannot compute 45 days before $now"
window="$(date -u -d "$now - 14 days" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || no "cannot compute 14 days before $now"
present "$sha" || no "commit $sha not found"
tree="$(tree_of "$sha")" || tree=""
hex "$tree" || no "cannot read the tree of $sha"

work="$(mktemp -d)" || no "cannot create a temporary directory"
trap 'rm -rf "$work"; emit reused=false; exit 0' EXIT
gh api --paginate "repos/$repo/actions/workflows/verify.yml/runs?branch=develop&created=%3E%3D$since&per_page=100" \
  > "$work/pages" 2>/dev/null || no "cannot list the develop runs created since $since"
# One line per kept run: id head_sha event status conclusion created_at run_attempt updated_at; or «incomplete».
jq -rs '[.[] | .total_count] as $t | [.[].workflow_runs[]?] as $all
  | if ($t | length) == 0 or any($t[]; type != "number") or ($t | unique | length) != 1
      or ($all | map(.id) | unique | length) < $t[0] then "incomplete"
    else $all | unique_by(.id)[] | select(.head_branch == "develop" and (.event == "push" or .event == "workflow_dispatch"))
      | "\(.id) \(.head_sha) \(.event) \(.status) \(.conclusion // "none") \(.created_at) \(.run_attempt // "none") \(.updated_at // "none")"
    end' "$work/pages" > "$work/runs" 2>/dev/null || no "cannot read the develop runs"
[ "$(head -n 1 "$work/runs")" != incomplete ] || no "the develop runs since $since do not add up to their total_count"

# Same-tree runs, with their fields validated; an unreadable commit is a doubt.
: > "$work/same"
declare -A tree_cache=()
while read -r id head event status concl created attempt updated extra; do
  [ -n "${id:-}" ] || continue
  if ! [[ "$id" =~ ^[0-9]+$ ]] || ! hex "${head:-}" || ! [[ "${created:-}" =~ $stamp ]] || [ -n "${extra:-}" ]; then
    no "unreadable run in the list («$id ${head:-} ${created:-}»)"
  fi
  if [ -z "${tree_cache[$head]:-}" ]; then
    present "$head" || no "run $id: its commit $head cannot be fetched, its tree is unknown"
    tree_cache[$head]="$(tree_of "$head")" || no "cannot read the tree of $head"
  fi
  [ "${tree_cache[$head]}" = "$tree" ] || continue
  printf '%s %s %s %s %s %s %s %s\n' "$id" "$head" "$event" "$status" "$concl" "$created" "$attempt" "$updated" >> "$work/same"
done < "$work/runs"

chosen="$(awk -v w="$window" '$3 == "push" && $4 == "completed" && $5 == "success" && $6 >= w {print $6, $1, $2}' "$work/same" |
  sort -k1,1 -k2,2n | tail -n 1)"
[ -n "$chosen" ] || no "no green develop push run of the last 14 days has the tree of $sha"
read -r c_created c_id c_head <<<"$chosen"

blocker="$(awk -v cc="$c_created" -v ci="$c_id" '$4 == "completed" && $5 != "success" && $1 != ci &&
  ($6 > cc || ($6 == cc && $1 + 0 > ci + 0) || (($7 == "none" || $7 + 0 > 1) && ($8 == "none" || $8 >= cc))) {print $1, $2, $5; exit}' "$work/same")"
[ -z "$blocker" ] || no "a newer develop run with the same tree ended red: $blocker (chosen: run $c_id of $c_head)"

# Rule 5: red nightlies of the same tree.
gh api --paginate "repos/$repo/actions/workflows/verify.yml/runs?event=schedule&created=%3E%3D$since&per_page=100" \
  > "$work/nightly-pages" 2>/dev/null || no "cannot list the nightly runs since $since"
nightly="$(jq -rs --arg cc "$c_created" '[.[] | .total_count] as $t | [.[].workflow_runs[]?] as $all
  | if ($t | length) == 0 or any($t[]; type != "number") or ($t | unique | length) != 1
      or ($all | map(.id) | unique | length) < $t[0] then "incomplete"
    else $all | unique_by(.id)[] | select(.event == "schedule" and .status == "completed" and .conclusion != "success"
        and (.created_at >= $cc or (((.run_attempt // 2) > 1) and ((.updated_at // "9999") >= $cc)))) | .id
    end' "$work/nightly-pages" 2>/dev/null)" || no "cannot read the nightly runs"
[ "$(head -n 1 <<<"$nightly")" != incomplete ] || no "the nightly runs since $since do not add up to their total_count"
for nid in $nightly; do
  [[ "$nid" =~ ^[0-9]+$ ]] || no "unreadable nightly run id «$nid»"
  tested="$(gh api --paginate "repos/$repo/actions/runs/$nid/artifacts?per_page=100" 2>/dev/null |
    jq -rs '[.[].artifacts[]?.name | select(test("^nightly-develop-[0-9a-f]{40}$"))] | unique | .[]' 2>/dev/null)" ||
    no "cannot read the artifacts of nightly run $nid"
  [ "$(grep -c . <<<"$tested")" = 1 ] || no "nightly run $nid (red) has no single nightly-develop-<sha> artifact: its tree is unknown"
  tested="${tested#nightly-develop-}"
  present "$tested" || no "nightly run $nid tested $tested, which cannot be fetched: its tree is unknown"
  [ "$(tree_of "$tested")" != "$tree" ] || no "nightly run $nid tested the same tree ($tested) and was not green"
done

push_ids="$(awk '$3 == "push" {print $1}' "$work/runs" | paste -sd, -)"
gh api --paginate "repos/$repo/commits/$c_head/check-runs?filter=all&per_page=100" > "$work/checks" 2>/dev/null ||
  no "cannot read the check runs of $c_head"
verdict="$(jq -rs --arg ids "$push_ids" --arg chosen "$c_id" '
  def rid: ((.details_url // "") | capture("/actions/runs/(?<id>[0-9]+)(/|$)")? | .id // "");
  ($ids | split(",")) as $push
  | [.[] | .total_count] as $t | [.[].check_runs[]?] as $all
  | if ($t | length) == 0 or any($t[]; type != "number") or ($t | unique | length) != 1
      or ($all | map(.id) | unique | length) < $t[0] then "incomplete"
    else [$all | unique_by(.id)[] | select(.name == "verify-push" and .app.slug == "github-actions")
          | select(rid as $r | $push | index($r) != null)] as $c
    | if all($c[]; rid != $chosen) then "missing"
      elif any($c[]; .status != "completed") then "pending"
      elif any($c[]; .conclusion != "success") then "red"
      else "success" end
    end' "$work/checks" 2>/dev/null)" || verdict=error
[ "$verdict" = success ] || no "verify-push of $c_head (develop push runs) is «$verdict», not success"

echo "ci-reuse-develop: reuse run $c_id of $c_head (same tree as $sha, verify-push green)" >&2
[ "$printed" = 1 ] || { printed=1; printf 'reused=true\nreuse_commit=%s\nreuse_run=%s\n' "$c_head" "$c_id"; }
exit 0
