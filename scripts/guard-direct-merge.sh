#!/usr/bin/env bash
# Claude Code PreToolUse hook on Bash (.claude/settings.json): refuses a command that merges a PR without
# scripts/pr-merge.sh, the only merge path (CLAUDE.md «Git workflow», constitution). GitHub branch protection is not
# available on this plan, so nothing else stops `gh pr merge` typed by an agent.
# Blocks, as a command word (start of the command or after ; & | ( ` { ! newline, a keyword or wrapper listed in `wrap`
# with its options, `bash -c`/`eval`, or VAR=x), and fail closed on any unquoted gh [flags] pr [flags] merge:
#   gh pr merge …                      (any flags: --auto, --admin, --squash)
#   gh api … pulls/<n>/merge …          (the REST merge endpoint)
#   gh api … graphql … mergePullRequest / enablePullRequestAutoMerge  (options and endpoint in any order)
# `bash scripts/pr-merge.sh <n>` passes: the hook sees only the command typed, not what the script runs. Text that only
# mentions the words (grep "gh pr merge" file, an echo) passes too.
# Quoted text is not parsed: a quoted argument with a separator before a merge example (`printf '…; gh pr merge 7'`, a
# multiline -m message) is blocked. That errs on the safe side; write such text with a heredoc or the Write tool.
# Flags may sit between the command words (`gh -R o/r pr merge`).
# Known limits (a safety net for agent mistakes, not a sandbox): a `<<WORD` written inside quotes is taken as a heredoc
# opener (if no later line is exactly WORD, the skipped lines are checked as commands anyway), and a command
# substitution split over several lines inside an unquoted heredoc, and a wrapper outside its list (`$wrap`: an alias,
# a function, a command assembled at run time) are not parsed; pr-merge.sh and CI stay the gates.
# Input: the hook JSON on stdin (.tool_input.command). Exit 2 blocks (stderr is the reason); 0 lets the normal flow go on.
# Without jq the hook fails closed on any mention of a merge.
set -uo pipefail
input="$(cat)"
reason="Blocked: merge PRs only with \`bash scripts/pr-merge.sh <n> --wait 900\` (CLAUDE.md, Git workflow): it checks ci-ok and the Codex review gate first. To see whether a PR is ready, run \`bash scripts/pr-merge.sh <n> --dry-run\`."

if ! command -v jq >/dev/null 2>&1; then
  if grep -Eq 'gh[[:space:]].*pr[[:space:]].*merge|pulls/[^[:space:]"]*/merge|mergePullRequest|enablePullRequestAutoMerge' <<<"$input"; then
    echo "$reason (jq missing: the guard fails closed)" >&2; exit 2
  fi
  exit 0
fi

cmd="$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null)"
[ -n "$cmd" ] || exit 0

# A command word: start, a separator, or a wrapper that runs the next word (`env -u X`, `sudo -u bot`, `timeout 60`,
# `command --`: its dash options, each with at most one value word, and a duration), then VAR=value assignments.
wrap='(then|do|else|if|elif|while|until|\{|!|xargs|exec|command|builtin|env|sudo|time|nice|nohup|timeout|setsid|stdbuf)'
# A shell or eval that runs its quoted argument as commands (`bash -c 'gh pr merge 7'`, `sh -ec "…"`, `eval "…"`).
shellc='(^|[^A-Za-z0-9_./-])((ba|z|da|k)?sh([[:space:]]+-[A-Za-z]+)*[[:space:]]+-[A-Za-z]*c[A-Za-z]*|eval)[[:space:]]+[\"'"'"']?'
wopts='([[:space:]]+-[^[:space:]]*([[:space:]]+[^-[:space:];&|][^[:space:];&|]*)?)*([[:space:]]+[0-9][0-9.]*[smhd]?)?'
lead="(^|${shellc}|[;&|(\`]|\\\$\\(|[[:space:]]${wrap}${wopts})[[:space:]]*(${wrap}${wopts}[[:space:]]+)*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*"
# Flags may sit between the command words (`gh -R o/r pr merge`, `gh pr --repo o/r merge`): each is a dash word with at
# most one value word after it.
flags='([[:space:]]+-[^[:space:]]*([[:space:]]+[^-[:space:];&|][^[:space:];&|]*)?)*'
block() { echo "$reason" >&2; exit 2; }

# Logical commands: a backslash-newline pair is removed, as Bash does (`g\<newline>h` is `gh`).
cmd="${cmd//$'\\\n'/}"
# `gh api` is judged coarsely, on the safe side: any `gh … api` command blocks when the whole command (heredoc bodies
# included) names the REST merge endpoint or a GraphQL merge mutation anywhere. Its options and the endpoint come in any
# order (`gh api -f query=… graphql`), and a query may be read from a heredoc (-F query=@-).
api_merge=0
grep -Eq 'pulls/[^[:space:]]*/merge([^A-Za-z0-9_-]|$)|mergePullRequest|enablePullRequestAutoMerge' <<<"$cmd" && api_merge=1

runs_merge() { # runs_merge <command-word prefix regex> <line>
  grep -Eq "${1}([^[:space:];&|]*/)?gh${flags}[[:space:]]+pr${flags}[[:space:]]+merge([[:space:];&|)\`]|$)" <<<"$2" && return 0
  [ "$api_merge" = 1 ] && grep -Eq "${1}([^[:space:];&|]*/)?gh${flags}[[:space:]]+api([[:space:];&|)\`]|$)" <<<"$2"
}

# Fail closed, on a command line (not a heredoc body): outside quotes, gh [flags] pr [flags] merge blocks whatever comes
# before gh (redirections, wrappers or keywords not listed above). Quoted text (commit messages, echo "…") is removed
# first, so mentioning the command there is still allowed; an unquoted mention is blocked.
bare_merge() { # bare_merge <line>
  local bare
  # A double-quoted string that holds a `$(` or a backtick runs it (`x="$(gh pr merge)"`): only plain ones are removed.
  local plain_dq='s/"([^"\\$`]|\\.|\$[^("])*"/_q_/g'
  # A quoted single word is unquoted first (`'gh' pr merge`, `g"h" pr "merge"` run gh pr merge); quoted text with
  # blanks then becomes the word _q_ (kept, so a quoted redirection target stays a target).
  bare="$(sed -E "s/'([^'[:space:]]*)'/\\1/g; s/\"([^\"\\\\\$\`[:space:]]*)\"/\\1/g; s/'[^']*'/_q_/g; $plain_dq" <<<"$1")"
  # Redirections are not words: `gh>/dev/null pr merge` runs gh pr merge. Each one becomes a blank.
  bare="$(sed -E 's/[0-9]*(&>>?|>>?&?|<<?&?|>\|)[[:space:]]*[^[:space:];|&<>()]*/ /g' <<<"$bare")"
  grep -Eq "(^|[^A-Za-z0-9_.-])gh${flags}[[:space:]]+pr${flags}[[:space:]]+merge([[:space:];&|)\`]|$)" <<<"$bare" && return 0
  [ "$api_merge" = 1 ] && grep -Eq "(^|[^A-Za-z0-9_.-])gh${flags}[[:space:]]+api([[:space:];&|)\`]|$)" <<<"$bare"
}

# Line by line so ^ also matches after a newline. A heredoc body is text, not commands: skipped until its terminator,
# except command substitutions in an unquoted one (they run).
doc="" doc_quoted=0 skipped=""
heredoc_re="(^|[^<])<<-?[[:space:]]*(('[^']*'|\"[^\"]*\"|\\\\.|[^[:space:];|&<>()'\"\\\\])+)"
while IFS= read -r line; do
  if [ -n "$doc" ]; then
    if [ "${line#"${line%%[!$'\t']*}"}" = "$doc" ]; then doc="" skipped=""; continue; fi
    skipped+="$line"$'\n'
    # In an unquoted body, from the first `$(` or backtick on, the line is judged as commands (any separator inside the
    # substitution counts: `$(true; gh pr merge 7)`); text after it may be over-blocked, on the safe side.
    # shellcheck disable=SC2016 # literal `$(` pattern, not an expansion
    if [ "$doc_quoted" = 0 ] && [[ $line == *'$('* || $line == *'`'* ]]; then
      pre="${line%%\$(*}"; pre2="${line%%\`*}"; [ "${#pre2}" -lt "${#pre}" ] && pre="$pre2"
      rest="${line:${#pre}}"
      runs_merge "$lead" "$rest" && block
    fi
    continue
  fi
  runs_merge "$lead" "$line" && block
  bare_merge "$line" && block
  # A heredoc starts after this line (`<<WORD`, `<<-WORD`, `<<'WORD'`, `<<"WORD"`; not a `<<<` here-string). The
  # delimiter is the whole shell word, as Bash reads it: any characters but blanks and `;|&<>()`, quotes removed
  # (`<<'PR-BODY'` ends at `PR-BODY`, `<<"A"'B'` at `AB`); any quote or backslash makes the body literal text.
  if [[ $line =~ $heredoc_re ]]; then
    word="${BASH_REMATCH[2]}"
    case "$word" in *[\'\"\\]*) doc_quoted=1 ;; *) doc_quoted=0 ;; esac
    doc="$(sed -E "s/'([^']*)'/\\1/g; s/\"([^\"]*)\"/\\1/g; s/\\\\(.)/\\1/g" <<<"$word")"
  fi
done <<<"$cmd"
# Fail closed: a heredoc never terminated was probably a `<<` inside quotes or a comment, not a real opener; the lines
# skipped as its body are checked as commands.
if [ -n "$doc" ]; then
  while IFS= read -r line; do { runs_merge "$lead" "$line" || bare_merge "$line"; } && block; done <<<"$skipped"
fi
exit 0
