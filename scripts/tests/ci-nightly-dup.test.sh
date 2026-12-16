#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-nightly-dup.sh with a fake `gh`: a nightly created today (any state, red included) makes the cron stand
# down; near misses: yesterday's nightly, a cancelled one today, a manual (non-nightly) run today, a nightly of another
# branch; any gh failure dispatches.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-nightly-dup.sh"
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
export FIX="$work" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r CI_NIGHTLY_TODAY=2026-12-17
NT='verify (nightly, develop)'
runs() { # <id|created|conclusion|title[|branch]>…
  printf '%s\n' "$@" | jq -Rn '{workflow_runs: [inputs | select(length > 0) | split("|") | {id: (.[0] | tonumber), created_at: .[1],
    conclusion: (if .[2] == "null" then null else .[2] end), display_title: .[3], status: "completed",
    event: "workflow_dispatch", head_branch: (.[4] // "develop")}]}' > "$FIX/runs.json"
}
dup() { bash "$script" 2>/dev/null | tr '\n' ' '; }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2»"; }
runs "10|2026-12-16T08:30:00Z|success|$NT" "11|2026-12-17T08:31:00Z|failure|$NT" "12|2026-12-17T10:50:00Z|null|$NT"
eq 'a nightly today (red included): stand down, the first of the day named' "$(dup)" "dup=true dup_of=11 "
runs "10|2026-12-16T23:59:00Z|success|$NT" "11|2026-12-17T08:31:00Z|cancelled|$NT" \
  "12|2026-12-17T09:00:00Z|success|verify (manual): x" "13|2026-12-17T09:10:00Z|success|$NT|feature"
eq 'near misses (yesterday, cancelled, manual, other branch): dispatch' "$(dup)" "dup=false "
touch "$FIX/fail"
eq 'gh fails: dispatch' "$(dup)" "dup=false "
[ "$fails" = 0 ] || { echo "ci-nightly-dup.test: $fails failed"; exit 1; }
echo "ci-nightly-dup.test: all passed"
