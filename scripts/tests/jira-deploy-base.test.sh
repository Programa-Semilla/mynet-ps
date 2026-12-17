#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/jira-deploy-base.sh with a fake `gh`: the newest live deploy whose «en producción» step succeeded is the
# base; passed over: this run, a deploy with maintenance=on, one whose Jira step failed or was skipped, one with no Jira
# job; an API error prints nothing and exits 3.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../jira-deploy-base.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
args=(); for a in "$@"; do [ "$a" = --paginate ] || args+=("$a"); done; set -- "${args[@]}"
case "$2" in
  *"/workflows/deploy-gcp.yml/runs"*) f="$FIX/runs.json" ;;
  *"/actions/runs/"*"/jobs"*) id="$(sed -E 's#.*/actions/runs/([0-9]+)/jobs.*#\1#' <<<"$2")"; f="$FIX/jobs-$id.json" ;;
  *) exit 9 ;;
esac
jq -r "$4" "$f"
STUB
chmod +x "$work/bin/gh"
export FIX="$work" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r
cd "$work"; git init -q -b main repo; cd repo; git config user.email t@x.test; git config user.name t
for i in 1 2 3; do echo "$i" > f; git add f; git commit -qm "c$i"; done
g1="$(git rev-parse HEAD~2)" g2="$(git rev-parse HEAD~1)" g3="$(git rev-parse HEAD)"
OFF='Deploy (GCP) maintenance=off'
runs() { # <id|sha|title>…
  printf '%s\n' "$@" | jq -Rn '{workflow_runs: [inputs | select(length > 0) | split("|") | {id: (.[0] | tonumber), head_sha: .[1],
    display_title: .[2], conclusion: "success", head_branch: "main"}]}' > "$FIX/runs.json"
}
jobs() { # <id> <conclusion of «en producción», or none for no Jira job>
  if [ "$2" = none ]; then echo '{"jobs":[{"name":"deploy","steps":[]}]}' > "$FIX/jobs-$1.json"
  else jq -n --arg c "$2" '{jobs: [{name: "deploy", steps: []}, {name: "Jira", steps: [{name: "en main", conclusion: "success"}, {name: "en producción", conclusion: $c}]}]}' > "$FIX/jobs-$1.json"; fi
}
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2»"; }
runs "9|s9|$OFF" "8|s8|Deploy (GCP) maintenance=on" "7|s7|$OFF" "6|s6|$OFF" "5|s5|$OFF" "4|s4|$OFF"
jobs 7 failure; jobs 6 skipped; jobs 5 none; jobs 4 success
eq 'the newest live deploy whose Jira sync succeeded (this run, maintenance=on, failed, skipped, no Jira job passed over)' \
  "$(bash "$script" 9 2>/dev/null)" "s4"
jobs 7 success
eq 'a newer one that succeeded wins' "$(bash "$script" 9 2>/dev/null)" "s7"
args=("9|s9|$OFF"); for i in $(seq 100 75); do args+=("$i|s$i|$OFF"); jobs "$i" failure; done; args+=("50|s50|$OFF"); jobs 50 success
runs "${args[@]}"
eq 'past 25 unsynced deploys: still the real synced base (no cap)' "$(bash "$script" 9 2>/dev/null)" "s50"
runs "9|s9|$OFF" "7|$g3|$OFF" "6|$g2|$OFF"
jobs 7 failure; jobs 6 none
eq 'live deploys but none synced: the first parent of the oldest one' "$(bash "$script" 9 2>/dev/null)" "$g1"
runs "9|s9|$OFF" "6|0123456789abcdef0123456789abcdef01234567|$OFF"
eq '… whose commit is unknown here: nothing, exit 3' "$(bash "$script" 9 2>/dev/null; echo "rc=$?")" "rc=3"
runs "9|s9|$OFF"
eq 'only this run: nothing' "$(bash "$script" 9 2>/dev/null)" ""
touch "$FIX/fail"
eq 'gh fails: nothing, exit 3' "$(bash "$script" 9 2>/dev/null; echo "rc=$?")" "rc=3"
{ bash "$script" 9 2>&1 >/dev/null || true; } | grep -q '::warning' && ok '… with a warning' || ko 'warning missing'
[ "$fails" = 0 ] || { echo "jira-deploy-base.test: $fails failed"; exit 1; }
echo "jira-deploy-base.test: all passed"
