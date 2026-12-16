#!/usr/bin/env bash
# shellcheck disable=SC2016 # literal $ in single-quoted commands under test
# Proves scripts/guard-direct-merge.sh (the PreToolUse hook that keeps every merge on scripts/pr-merge.sh): each
# direct merge form is blocked with exit 2 and the reason on stderr; near misses (the script itself, read-only gh, text
# that only mentions the words) pass with exit 0.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
hook="$here/../guard-direct-merge.sh"
fails=0

run() { # run <command> → exit code of the hook
  jq -n --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}' | bash "$hook" 2>/dev/null
}
expect() { # expect <code> <command>
  local got=0
  run "$2" || got=$?
  if [ "$got" != "$1" ]; then echo "FAIL (want $1, got $got): $2"; fails=$((fails + 1)); fi
}

# Blocked.
expect 2 'gh pr merge 151 --squash'
expect 2 'gh pr merge --admin 7'
expect 2 'gh  pr   merge 7 --auto'
expect 2 'cd /repo && gh pr merge 7'
expect 2 'git fetch; gh pr merge 7'
expect 2 'echo ok | xargs gh pr merge'
expect 2 'GH_REPO=o/r gh pr merge 7'
expect 2 'command gh pr merge 7 --squash'
expect 2 'exec gh pr merge 7 --squash'
expect 2 'env GH_REPO=o/r gh pr merge 7 --squash'
expect 2 'sudo gh pr merge 7'
# shellcheck disable=SC2016 # the $( is the input under test
expect 2 'out=$(gh pr merge 7)'
expect 2 'if true; then gh pr merge 7; fi'
expect 2 $'git status\ngh pr merge 7'
expect 2 'gh api -X PUT repos/o/r/pulls/7/merge -f merge_method=squash'
expect 2 'gh api --method PUT /repos/o/r/pulls/7/merge'
expect 2 "gh api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }'"
expect 2 "gh api graphql -f query='mutation { enablePullRequestAutoMerge(input:{pullRequestId:\"x\"}) { clientMutationId } }'"

expect 2 $'gh pr \\\n  merge 7 --squash'
expect 2 $'gh api \\\n  -X PUT repos/o/r/pulls/7/merge'
expect 2 $'gh api graphql -f query=\'\nmutation {\n  mergePullRequest(input:{pullRequestId:"x"}) { clientMutationId }\n}\''
expect 2 $'gh api graphql -F query=@- <<\'EOF\'\nmutation { mergePullRequest(input:{pullRequestId:"x"}) { clientMutationId } }\nEOF'
expect 2 $'cat <<EOF\n$(gh pr merge 7)\nEOF'
expect 2 $'cat <<\'EOF\' > notes.md\ngh pr merge 7\nEOF\ngh pr merge 7'
expect 2 $'cat <<-EOF\n\tdocs\n\tEOF\ngh pr merge 7'
expect 2 'grep x <<< "y"; gh pr merge 7'
# Codex finding: the whole delimiter word counts (punctuation, quotes in the middle, backslash); a merge after its
# terminator still blocks, and one inside the body of such a quoted heredoc is text.
expect 2 $'gh pr create --body-file - <<\'PR-BODY\'\nbody\nPR-BODY\ngh pr merge 7 --squash'
expect 2 $'cat <<"END.1" > x\nbody\nEND.1\ngh pr merge 7'
expect 2 $'cat <<\\EOF-2 > x\nbody\nEOF-2\ngh pr merge 7'
expect 2 $'cat <<EOF-3 > x\nbody\nEOF-3\ngh pr merge 7'
expect 2 $'cat <<"A"\'B\' > x\nbody\nAB\ngh pr merge 7'
expect 2 $'cat <<\'PR\'\nPR-BODY\nPR\ngh pr merge 7'
# Codex finding: options (and their values) on a wrapper before the command.
expect 2 'env -u GH_TOKEN gh pr merge 7 --squash'
expect 2 'env -i PATH=/usr/bin gh pr merge 7'
expect 2 'command -- gh pr merge 7 --squash'
expect 2 'sudo -u bot gh pr merge 7'
expect 2 'xargs -I{} gh pr merge {} --squash < prs'
expect 2 'timeout 60 gh pr merge 7'
expect 2 'timeout -k 5 60s gh pr merge 7'
expect 2 'nice -n 10 gh pr merge 7'
expect 2 'nohup gh pr merge 7 &'
expect 2 'time -p env -u X gh pr merge 7'
# Codex finding: every command inside a substitution of an unquoted heredoc counts, not only the first.
expect 2 $'cat <<EOF\n$(true; gh pr merge 7 --squash)\nEOF'
expect 2 $'cat <<EOF\nx $(echo a && gh pr merge 7)\nEOF'
expect 2 $'cat <<EOF\n`true | gh pr merge 7`\nEOF'
expect 0 $'cat <<EOF\n$(date) we never run gh pr merge by hand\nEOF'
# Codex finding: brace groups, keywords and shells that run a quoted argument.
expect 2 '{ gh pr merge 7 --squash; }'
expect 2 'x=1;{ gh pr merge 7; }'
expect 2 '! gh pr merge 7'
expect 2 'if gh pr merge 7; then echo ok; fi'
expect 2 'while ! gh pr merge 7; do sleep 1; done'
expect 2 "bash -c 'gh pr merge 7 --squash'"
expect 2 'sh -ec "gh pr merge 7"'
expect 2 "eval 'gh pr merge 7'"
expect 2 'eval gh pr merge 7'
expect 0 "bash -c 'gh pr view 7'"
expect 0 'echo "{ gh pr merge }" > notes.txt'
# Codex finding: a backslash-newline pair joins words without a space, as Bash does.
expect 2 $'g\\\nh pr merge 7 --squash'
expect 2 $'gh pr mer\\\nge 7'
expect 2 $'gh pr merge \\\n  7 --squash'
# Codex finding: whatever precedes gh outside quotes (redirections, unknown wrappers) blocks: fail closed.
expect 2 '>/dev/null gh pr merge 7 --squash'
expect 2 '2>&1 gh pr merge 7'
expect 2 '</dev/null gh -R o/r pr merge 7'
expect 2 'caffeinate gh pr merge 7'
expect 2 'GH_DEBUG=1 >log gh pr merge 7'
expect 0 'gh pr view 7 && echo "merge later"'
expect 0 'git log --grep "gh pr merge"'
# Codex finding: a merge without arguments closed by `)` or a backtick, also inside double quotes.
expect 2 'result="$(gh pr merge)"'
expect 2 'x=$(gh pr merge)'
expect 2 'echo "done: $(gh pr merge)"'
expect 2 'x="`gh pr merge`"'
expect 2 $'cat <<EOF\n$(gh pr merge)\nEOF'
expect 2 'x="$(gh api -X PUT repos/o/r/pulls/7/merge)"'
expect 0 'echo "costs $5 to gh pr merge"'
# Codex finding: gh through an explicit path.
expect 2 '/usr/bin/gh pr merge 7 --squash'
expect 2 './bin/gh pr merge 7'
expect 2 'env /opt/gh/bin/gh pr merge 7'
expect 2 $'cat <<EOF\n$(/usr/bin/gh pr merge)\nEOF'
expect 0 '/usr/bin/gh pr view 7'
expect 2 "'gh' pr merge 7"
expect 2 'g"h" pr "merge" 7'
expect 2 '\gh pr merge 7'
# Codex finding: redirections between the command words.
expect 2 'gh>/dev/null pr merge 7 --squash'
expect 2 'gh pr>/dev/null merge 7 --squash'
expect 2 'gh pr 2>&1 merge 7'
expect 2 'gh pr merge>out 7'
expect 0 'gh pr view 7 >/dev/null'
expect 2 'gh >"merge output.log" pr merge 7 --squash'
expect 2 "gh pr >'merge output.log' merge 7"
# A `<<` that opens no real heredoc (inside quotes) never hides the commands after it.
expect 2 $'echo "a <<b"\ngh pr merge 7'
expect 2 $'echo \'see <<EOF\'\ngh pr merge 7 --squash'

expect 2 'gh -R o/r pr merge 7 --squash'
expect 2 'gh pr -R o/r merge 7 --squash'
expect 2 'gh --repo o/r pr --repo o/r merge 7'
expect 2 'gh -R o/r api -X PUT repos/o/r/pulls/7/merge'
expect 2 $'cat <<EOF\n$(gh -R o/r pr merge 7)\nEOF'

expect 2 "gh api -f 'query=mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }' graphql"
expect 2 "gh api --method POST -F query=@q.graphql graphql # mergePullRequest"
expect 2 $'cat <<EOF\n$(gh api -X PUT repos/o/r/pulls/7/merge -f merge_method=squash)\nEOF'
expect 2 $'cat <<EOF\n`gh api graphql -f query=\'mutation { enablePullRequestAutoMerge(input:{}) { clientMutationId } }\'`\nEOF'

# Allowed (near misses).
expect 0 'gh api graphql -f query="{ viewer { login } }"'
expect 0 $'cat <<\'EOF\'\n$(gh api -X PUT repos/o/r/pulls/7/merge)\nEOF'
expect 0 'gh api repos/o/r/pulls/7/merges-summary'
expect 0 'gh pr view merge'
expect 0 'gh -R o/r pr view 7'
expect 0 'gh pr -R o/r list --search merge'
expect 0 $'cat <<\'EOF\' > docs/merge.md\nNever run gh pr merge 7 --squash by hand.\nEOF'
expect 0 $'cat <<"EOF" > fixture.sh\ngh pr merge 7\ngh api -X PUT repos/o/r/pulls/7/merge\nEOF'
expect 0 $'cat <<EOF > notes.md\ngh pr merge 7\nEOF'
expect 0 $'cat <<-EOF > notes.md\n\tgh pr merge 7\n\tEOF'
expect 0 'env -u GH_TOKEN gh pr view 7'
expect 0 'timeout 60 gh pr checks 7'
expect 0 $'git commit -F - <<\'EOF\'\nchore: block gh pr merge\nEOF'
expect 0 $'gh pr create --body-file - <<\'PR-BODY\'\nNever gh pr merge 7 by hand.\nPR-BODY'
expect 0 'bash scripts/pr-merge.sh 151 --wait 900'
expect 0 'bash scripts/pr-merge.sh 151 --dry-run'
expect 0 'gh pr view 151 --json state'
expect 0 'gh pr list --state merged'
expect 0 'gh pr mergeable 7'
expect 0 'grep -n "gh pr merge" CLAUDE.md'
expect 0 'echo never run gh-pr-merge by hand'
expect 0 'gh api repos/o/r/pulls/7/comments'
expect 0 'gh api repos/o/r/pulls/7/merged-check'
expect 0 'git merge --ff-only origin/develop'
expect 0 'bash scripts/ci-merge-audit.sh --since 2026-12-01'

# Input without a command (another tool's shape) passes.
got=0; echo '{"tool_name":"Read","tool_input":{"file_path":"x"}}' | bash "$hook" 2>/dev/null || got=$?
[ "$got" = 0 ] || { echo "FAIL: input without a command blocked ($got)"; fails=$((fails + 1)); }

# The reason names the only merge path.
err="$(jq -n '{tool_input:{command:"gh pr merge 7"}}' | bash "$hook" 2>&1 >/dev/null || true)"
grep -q 'scripts/pr-merge.sh' <<<"$err" || { echo "FAIL: reason does not name scripts/pr-merge.sh: $err"; fails=$((fails + 1)); }

# Without jq the guard fails closed on a mention and lets anything else through.
nojq="$(mktemp -d)"; trap 'rm -rf "$nojq"' EXIT
for t in bash cat grep; do ln -s "$(command -v "$t")" "$nojq/$t"; done
got=0; echo '{"tool_input":{"command":"gh pr merge 7"}}' | PATH="$nojq" bash "$hook" 2>/dev/null || got=$?
[ "$got" = 2 ] || { echo "FAIL: without jq a merge is not blocked ($got)"; fails=$((fails + 1)); }
for c in 'gh -R o/r pr merge 7 --squash' 'gh pr -R o/r merge 7 --squash'; do
  got=0; printf '{"tool_input":{"command":"%s"}}' "$c" | PATH="$nojq" bash "$hook" 2>/dev/null || got=$?
  [ "$got" = 2 ] || { echo "FAIL: without jq «$c» is not blocked ($got)"; fails=$((fails + 1)); }
done
got=0; echo '{"tool_input":{"command":"gh pr view 7"}}' | PATH="$nojq" bash "$hook" 2>/dev/null || got=$?
[ "$got" = 0 ] || { echo "FAIL: without jq a read is blocked ($got)"; fails=$((fails + 1)); }

if [ "$fails" -gt 0 ]; then echo "guard-direct-merge: $fails failure(s)"; exit 1; fi
echo "guard-direct-merge: all cases pass"
