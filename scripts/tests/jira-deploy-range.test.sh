#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/jira-deploy-range.sh on throwaway git histories (no network): since the previous deploy when it is an
# ancestor; empty on a redeploy of the same commit; HEAD^1..HEAD without a usable previous deploy (none, a short sha, an
# unknown sha, a commit off the history); HEAD alone on a single-commit history.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../jira-deploy-range.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1: expected «$3», got «$2»"; }
cd "$work"; git init -q -b main .; git config user.email t@x.test; git config user.name t
c() { echo "$RANDOM" >> f; git add f; git commit -qm "$1"; git rev-parse HEAD; }
c1="$(c 'one RS-1')"
eq 'single commit, no previous deploy: HEAD' "$(bash "$script")" "HEAD"
c 'two RS-2' >/dev/null; c3="$(c 'three RS-3')"
eq 'previous deploy is an ancestor: since it' "$(bash "$script" "$c1")" "$c1..HEAD"
eq 'redeploy of the same commit: empty' "$(bash "$script" "$c3")" ""
eq 'no previous deploy: HEAD^1..HEAD' "$(bash "$script")" "HEAD^1..HEAD"
eq 'a short sha: HEAD^1..HEAD' "$(bash "$script" "${c1:0:7}")" "HEAD^1..HEAD"
eq 'an unknown sha: HEAD^1..HEAD' "$(bash "$script" 0123456789abcdef0123456789abcdef01234567)" "HEAD^1..HEAD"
git checkout -q -b side "$c1"; s1="$(c 'side')"; git checkout -q main
eq 'a commit off the history (force push): HEAD^1..HEAD' "$(bash "$script" "$s1")" "HEAD^1..HEAD"
eq '… and the range really lists RS-2 and RS-3 since c1' "$(git log --format=%s "$(bash "$script" "$c1")" | tr '\n' ' ')" "three RS-3 two RS-2 "
[ "$fails" = 0 ] || { echo "jira-deploy-range.test: $fails failed"; exit 1; }
echo "jira-deploy-range.test: all passed"
