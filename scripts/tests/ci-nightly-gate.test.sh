#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-nightly-gate.sh (constitution VII.10) with a fake `gh`: a red last nightly blocks even with an older
# green one that contains the head; a green nightly or a green manual run WITH a successful test-e2e job that contains the
# head passes; near misses: a manual run whose test-e2e was skipped, a green nightly behind the head, cancelled and
# in-progress nightlies, a «verify (manual)» run on another branch; any gh failure is exit 3 (fail closed).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-nightly-gate.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }
mkdir -p "$work/bin" "$work/fix"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/fail" ] || { echo "gh: HTTP 502" >&2; exit 1; }
out() { if [ "${4:-}" = --jq ]; then jq -r "$5" "$1"; else cat "$1"; fi; } # <file> <gh args…>
a=(); for x in "$@"; do [ "$x" = --paginate ] || a+=("$x"); done; set -- "${a[@]}" # --paginate: pages are concatenated
case "$2" in
  *"/actions/workflows/verify.yml/runs?"*"status=success"*) out "$FIX/manual.json" "$@" ;;
  *"/actions/workflows/verify.yml/runs?"*) out "$FIX/nightly.json" "$@"; [ ! -f "$FIX/nightly-page2.json" ] || cat "$FIX/nightly-page2.json" ;;
  *"/compare/"*) s="${2##*...}"; if [ -f "$FIX/compare-$s" ]; then cat "$FIX/compare-$s"; else echo behind; fi ;;
  *"/actions/runs/"*"/jobs"*) id="$(sed -E 's#.*/actions/runs/([0-9]+)/jobs.*#\1#' <<<"$2")"; out "$FIX/jobs-$id.json" "$@" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$work/bin/gh"
export FIX="$work/fix" PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r
NT='verify (nightly, develop)'
H=1111111111111111111111111111111111111111
A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
runs() { # <file> <id:sha:conclusion:title[:status[:branch]]>… (titles without colons)
  local f="$1"; shift
  printf '%s\n' "$@" | jq -Rn '{workflow_runs: [inputs | select(length > 0) | split(":") | {id: (.[0] | tonumber), head_sha: .[1],
    conclusion: (if .[2] == "null" then null else .[2] end), display_title: .[3], status: (.[4] // "completed"),
    event: "workflow_dispatch", head_branch: (.[5] // "develop")}]}' > "$FIX/$f"
}
jobs() { jq -n --arg c "$2" '{jobs: [{name: "test-unit", conclusion: "success"}, {name: "test-e2e", conclusion: $c}]}' > "$FIX/jobs-$1.json"; }
gate() { code=0; bash "$script" "${1:-$H}" > "$work/out" 2>&1 || code=$?; echo "$code"; }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2» ($(tr '\n' ' ' < "$work/out"))"; }

echo identical > "$FIX/compare-$A"; echo ahead > "$FIX/compare-$B"
runs manual.json
runs nightly.json "5:$A:success:$NT"
eq 'green nightly on the head: passes' "$(gate)" 0
runs nightly.json "5:$A:success:$NT" "6:$B:failure:$NT"
eq 'red last nightly blocks, even with an older green one on the head' "$(gate)" 1
grep -q 'is red' "$work/out" && ok '… and says so' || ko 'red reason missing'
runs nightly.json "5:$A:failure:$NT" "6:$B:success:$NT"
eq 'a red nightly cleared by a newer green one (ahead of the head): passes' "$(gate)" 0
runs nightly.json "5:$A:success:$NT" "7:$B:failure:$NT:completed" "8:$B:cancelled:$NT" "9:$B:null:$NT:in_progress"
eq 'cancelled and in-progress nightlies do not hide the red one' "$(gate)" 1
runs nightly.json "5:$A:success:$NT" "8:$B:failure:verify (manual) x"
eq 'a red manual run is not a nightly: passes' "$(gate)" 0
rm "$FIX/compare-$A"; rm "$FIX/compare-$B"
runs nightly.json "5:$A:success:$NT"
eq 'green nightly behind the head and no manual run: blocked' "$(gate)" 1
grep -q 'gh workflow run verify.yml --ref develop' "$work/out" && ok '… with the command that unblocks it' || ko 'command missing'
echo identical > "$FIX/compare-$B"
runs manual.json "12:$B:success:verify (manual) pre-release"
jobs 12 success
eq 'green manual run with test-e2e on the head: passes' "$(gate)" 0
jobs 12 skipped
eq 'near miss: green manual run whose test-e2e was skipped: blocked' "$(gate)" 1
runs manual.json "12:$B:success:verify (manual) pre-release:completed:feature"
jobs 12 success
eq 'near miss: a manual run on another branch: blocked' "$(gate)" 1
runs nightly.json "$(for i in $(seq 100 199); do printf '%s:%s:success:verify (manual) x\n' "$i" "$B"; done)"
runs nightly-page2.json "5:$B:failure:$NT"
eq 'a red nightly on the second page (behind 100 manual runs) still blocks' "$(gate)" 1
rm "$FIX/nightly-page2.json"
runs nightly.json
runs manual.json
eq 'no nightly and no manual run: blocked' "$(gate)" 1
touch "$FIX/fail"
eq 'gh fails: exit 3 (fail closed)' "$(gate)" 3
rm "$FIX/fail"
eq 'a short sha is a usage error' "$(gate 1234567)" 2

[ "$fails" = 0 ] || { echo "ci-nightly-gate.test: $fails failed"; exit 1; }
echo "ci-nightly-gate.test: all passed"
