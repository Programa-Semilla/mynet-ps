#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-nightly-watchdog.sh with a fake `gh` and a fixed clock: a nightly that finished within 30 h is fresh
# (red included); older, none, or only cancelled / in-progress / manual / skipped runs are stale; the boundary is exact;
# an API error or a bad NIGHTLY_MAX_AGE_H is a doubt (stale=false with a warning).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-nightly-watchdog.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
cat "$FIX/runs.json"
STUB
chmod +x "$work/bin/gh"
export FIX="$work" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r
NOW="$(date -u -d 2026-12-17T12:00:00Z +%s)"; export CI_NIGHTLY_NOW="$NOW"
NT='verify (nightly, develop)'
runs() { # <id|updated_at|conclusion|title[|status]>…
  printf '%s\n' "$@" | jq -Rn '{workflow_runs: [inputs | select(length > 0) | split("|") | {id: (.[0] | tonumber), updated_at: .[1],
    conclusion: (if .[2] == "null" then null else .[2] end), display_title: .[3], status: (.[4] // "completed"),
    event: "workflow_dispatch", head_branch: "develop"}]}' > "$FIX/runs.json"
}
wd() { bash "$script" 2>/dev/null | grep -v '^::' | tr '\n' ' '; }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2»"; }
runs "5|2026-12-16T08:40:00Z|failure|$NT"
eq 'a red nightly 27 h ago: fresh' "$(wd)" "stale=false last=2026-12-16T08:40:00Z "
runs "5|2026-12-16T06:00:00Z|success|$NT"
eq 'exactly 30 h: fresh' "$(wd)" "stale=false last=2026-12-16T06:00:00Z "
runs "5|2026-12-16T05:59:59Z|success|$NT"
eq '30 h and 1 s: stale' "$(wd)" "stale=true last=2026-12-16T05:59:59Z "
runs "4|2026-12-15T08:00:00Z|success|$NT" "6|2026-12-17T08:30:00Z|cancelled|$NT" "7|2026-12-17T09:00:00Z|null|$NT|in_progress" \
  "8|2026-12-17T09:00:00Z|success|verify (manual): x" "9|2026-12-17T09:00:00Z|skipped|$NT"
eq 'only cancelled, in-progress, manual and skipped runs are recent: stale' "$(wd)" "stale=true last=2026-12-15T08:00:00Z "
runs "9|2026-12-14T08:00:00Z|success|$NT" "3|2026-12-17T07:00:00Z|success|$NT"
eq 'an older nightly re-run recently (lower id, newer finish): fresh' "$(wd)" "stale=false last=2026-12-17T07:00:00Z "
runs
eq 'no nightly ever: stale' "$(wd)" "stale=true last=never "
touch "$FIX/fail"
eq 'gh fails: a doubt, not stale' "$(wd)" "stale=false last=? "
bash "$script" 2>/dev/null | grep -q '^::warning' && ok '… with a warning' || ko 'warning missing'
rm "$FIX/fail"
eq 'a bad NIGHTLY_MAX_AGE_H: a doubt' "$(NIGHTLY_MAX_AGE_H=x wd)" "stale=false last=? "
[ "$fails" = 0 ] || { echo "ci-nightly-watchdog.test: $fails failed"; exit 1; }
echo "ci-nightly-watchdog.test: all passed"
