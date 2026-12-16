#!/usr/bin/env bash
# Waits for the next bug-fix PR merged into develop and prints it.
#
# Usage: bash poll-bugfix-pr.sh [--since <ISO-8601 | PR#[,PR#…]>] [--interval <seconds>] [--once]
#   --since     only PRs merged after this time (any ISO-8601 offset; compared as an instant), or after these PRs
#               (default: the latest merge into develop right now, by mergedAt). With PR numbers (one, or a comma
#               list of the PRs already handled, e.g. 43,42) every listed PR is seen and the baseline is the latest
#               mergedAt among them. mergedAt has one-second granularity: any other PR merged in the baseline's
#               second counts (an unlisted lower number too), except, without PR numbers, those merged in that second
#               when the watch starts.
#   --interval  seconds between checks (default 600)
#   --once      check once; exit 0 with matches, 1 without, 3 when the listing fails or cannot be parsed (never
#               taken for «none»); without --once such a failure is logged on stderr and retried next interval
#
# A bug fix is a title starting with "fix" (except fix(ci|deps|build)), or a non-docs title
# naming a BUG- id. Output on a match: "FOUND:" then one "#<n> <mergedAt> <title>" line per PR.
set -euo pipefail

since="" interval=600 once=0
while [ $# -gt 0 ]; do
  case "$1" in
    --since) since="$2"; shift 2 ;;
    --interval) interval="$2"; shift 2 ;;
    --once) once=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

cd "$(git rev-parse --show-toplevel)"

to_utc() { # <ISO-8601 with any offset or fraction> → YYYY-MM-DDTHH:MM:SSZ, or fails
  # Portable first (BSD/macOS date has no -d): an explicit Z or ±hh[:]mm offset is parsed with jq (a required tool);
  # anything else (no offset, other spellings) is left to GNU date when present.
  local re='^([0-9]{4}-[0-9]{2}-[0-9]{2})[Tt]([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?([Zz]|([+-])([0-9]{2}):?([0-9]{2}))$'
  if [[ "$1" =~ $re ]]; then
    local off=0
    if [ -n "${BASH_REMATCH[5]}" ]; then
      off=$((10#${BASH_REMATCH[6]} * 3600 + 10#${BASH_REMATCH[7]} * 60)) # local = UTC + offset
      [ "${BASH_REMATCH[5]}" = "-" ] || off=$((-off))
    fi
    jq -nr --arg t "${BASH_REMATCH[1]}T${BASH_REMATCH[2]}Z" --argjson o "$off" '($t | fromdateiso8601) + $o | todate' \
      2> /dev/null
    return
  fi
  local out
  out="$(date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null)" && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] \
    && echo "$out"
}
pr_list_re='^[0-9]+(,[0-9]+)*$' # --since 43 or --since 43,42: the PRs already handled (restart-stable)
if [ -n "$since" ] && ! [[ "$since" =~ $pr_list_re ]]; then
  since="$(to_utc "$since")" || { echo "--since is neither a PR number nor an ISO-8601 time" >&2; exit 2; }
fi

# gh fails transiently ("error connecting to api.github.com"); retry the baseline lookup.
# gh pr list orders by creation date, not merge date: the baseline is the latest mergedAt among the PRs updated last
# (a merge updates the PR, so the latest merge is among them).
# Prints "<baseline mergedAt> <PR numbers already seen in that second…>".
resolve_since() {
  if [ -z "$since" ]; then
    # shellcheck disable=SC2016 # jq variables, not shell ones
    gh pr list --base develop --state merged --search "sort:updated-desc" --limit 100 --json number,mergedAt \
      --jq '(map(.mergedAt | fromdateiso8601) | max) as $m | select($m != null)
            | [($m | todate)] + [.[] | select((.mergedAt | fromdateiso8601) == $m) | .number | tostring] | join(" ")'
  elif [[ "$since" =~ $pr_list_re ]]; then
    # Every listed PR is seen; the baseline is the latest mergedAt among them (UTC-normalized: sorts as text).
    local n t u latest=""
    for n in ${since//,/ }; do
      t="$(gh pr view "$n" --json mergedAt --jq '.mergedAt // empty')" && [ -n "$t" ] || return 1
      u="$(to_utc "$t")" || return 1
      [[ "$u" > "$latest" ]] && latest="$u"
    done
    echo "$latest ${since//,/ }"
  else
    # $since is already normalized (to_utc): safe inside the jq text.
    gh pr list --base develop --state merged --search "merged:>=${since}" --limit 200 --json number,mergedAt \
      --jq "[\"$since\"] + [.[] | select((.mergedAt | fromdateiso8601) == (\"$since\" | fromdateiso8601))
            | .number | tostring] | join(\" \")"
  fi
}
for _ in 1 2 3 4 5; do
  resolved=$(resolve_since) && [ -n "$resolved" ] && break
  sleep 30
done
[ -n "${resolved:-}" ] || { echo "could not resolve --since from GitHub" >&2; exit 2; }
read -r base_time seen_numbers <<< "$resolved"
since="$(to_utc "$base_time")" || { echo "GitHub returned an unreadable mergedAt: $base_time" >&2; exit 2; }
# shellcheck disable=SC2086 # one argument per PR number
seen="$(jq -nc '[$ARGS.positional[] | tonumber]' --args ${seen_numbers:-})"
echo "watching develop for bug-fix PRs merged after $since (every ${interval}s)"

# Compares instants (fromdateiso8601), never text; same second as the baseline counts unless already seen (listed at
# the start, or listed in --since); sorted by merge time, then number.
# shellcheck disable=SC2016 # jq variables, not shell ones
filter='($base | fromdateiso8601) as $b
  | map(select((.mergedAt | fromdateiso8601) as $m | .number as $n
      | $m >= $b and ($seen | any(. == $n) | not)))
  | sort_by([(.mergedAt | fromdateiso8601), .number])
  | .[] | .title as $t
  | select((($t|test("^fix";"i")) and ($t|test("^fix\\((ci|deps|build)\\)")|not))
           or (($t|test("BUG-")) and ($t|test("^docs")|not)))
  | "#\(.number) \(.mergedAt) \(.title)"'

while true; do
  # GitHub's merged:>= qualifier takes a UTC timestamp (inclusive); the jq filter drops the PRs already seen.
  # A failed listing or an answer jq cannot read is an error, not «none» (it would skip a fix's regression).
  if ! listing=$(gh pr list --base develop --state merged --search "merged:>=${since}" --limit 200 \
        --json number,title,mergedAt 2>&1) \
    || ! hit=$(jq -r --arg base "$since" --argjson seen "$seen" "$filter" <<< "$listing" 2>&1); then
    if [ "$once" = 1 ]; then echo "GitHub listing failed or was unreadable: ${listing:0:300}" >&2; exit 3; fi
    echo "$(date -Is) GitHub listing failed or was unreadable; retrying in ${interval}s: ${listing:0:300}" >&2
    sleep "$interval"; continue
  fi
  if [ -n "$hit" ]; then echo "FOUND:"; echo "$hit"; exit 0; fi
  [ "$once" = 1 ] && { echo "none"; exit 1; }
  echo "$(date -Is) none yet"
  sleep "$interval"
done
