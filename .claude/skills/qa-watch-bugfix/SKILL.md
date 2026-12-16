---
name: qa-watch-bugfix
description: Use when asked to watch, wait or poll for the next bug-fix PR merged into develop and run Black-Box QA on it automatically, or to "check every N minutes and trigger qa-blackbox" once a fix lands.
---

# Watch for a bug-fix PR, then run Black-Box QA (MyNet)

Polls GitHub for the next bug-fix PR merged into `develop`. When one lands, you register the
pending regression in `qa/execution-roadmap.md`, have a new session run `qa-blackbox` as a
regression pass from an isolated folder outside the repository, move the Jira bugs by the outcome, then open and
merge the QA PR. You are the
**orchestrator**: you know the implementation history, so you never run the Black-Box pass in your own context
nor through a subagent (qa/ isolation rule).

## 1. Start the poller

Run in the background (`run_in_background: true`). Don't loop or sleep in the foreground.

```bash
bash .claude/skills/qa-watch-bugfix/scripts/poll-bugfix-pr.sh [--since <PR#[,PR#…] | ISO time>] [--interval 600]
```

- Default baseline: the latest merge into develop now (by `mergedAt`, not by creation). `--since` accepts PR numbers
  (one, or a comma list such as `43,42`) or an ISO-8601 time with any offset (compared as an instant; with `Z` or `±hh:mm` it is read by jq, so it works with
  macOS's BSD `date` too; an offset-less time needs GNU `date`). Default interval 600 s (use the user's).
- The script exits with `FOUND:` and one `#<n> <mergedAt> <title>` line per PR; you are re-invoked.
  Sanity check: `--since <PR#> --once` (exit 0 with matches, 1 without, 2 bad arguments or baseline not resolved,
  3 the GitHub listing failed or was unreadable: never «none», check `gh auth status` and retry). Without `--once` a
  failed listing is logged on stderr («GitHub listing failed…») and retried at the next interval.
- A bug fix is a title starting with `fix` (`fix(ci|deps|build)` excluded), or a non-`docs` title
  naming a `BUG-` id (here `BUG-<FEAT>-…`). Adjust the jq filter in the script for anything else.
- On a restart, always pass `--since <handled PRs>`: the last handled PR plus every other PR you handled (or skipped
  as covered) that was merged in the same second, e.g. `--since 43,42`; the default baseline would skip a fix
  merged in between. Each poll asks GitHub for the PRs merged since the baseline (`merged:>=`), so a fix PR
  created long ago is still seen, and lists the matches in merge order (number order within one second; handle them
  in that order). `mergedAt` is second-granular: the baseline is the latest `mergedAt` among the listed PRs, and every
  other PR merged in that second or later counts (a lower number too, unless listed), except, without PR numbers,
  those already merged when the watch started. List every PR you handled in the baseline's second, or a restart
  brings one back; never rely on number order to mark a PR seen.
  Tests: `bash scripts/tests/poll-bugfix-pr.test.sh`.
- The poller only lives as long as this session.

## 2. Register the pending regression

The inbox is the feature row in `qa/execution-roadmap.md`. Every pass appends a dated
`Regression …` note to the last cell (Orchestrator notes) of each affected row.

1. `git fetch`. **Skip a PR already covered**: `origin/develop` has `qa/reports/regression-pr<N>-*`,
   or a roadmap row mentions `PR #<N>`. Tell the user and restart the poller with `--since <N>`
   (plus the other handled PRs of `<N>`'s merge second, comma-separated).
2. Branch from `origin/develop` as `qa/regression-pr<N>-<YYYY-MM-DD>` (PR merge date, UTC) in its own worktree,
   `git worktree add -b <branch> <main checkout>/.claude/worktrees/qa-regression-pr<N> origin/develop`. Reuse
   the date for the report name. Never commit to develop (`.githooks/` blocks it).
3. Read `gh pr view <N> --json body,files,title`. Every `qa/defects/BUG-*.md` the PR touches, or that the
   PR body/title names (by `BUG-` id or by its `jira_issue` key), is in scope whatever its new status. A `NotADefect`/`WontFix` defect gets
   the check "confirm it does not reproduce". Its `feature:` frontmatter names the roadmap row.
4. On each row append `**Regression pending: PR #<N> (BUG-…).**` with
   `bash scripts/qa-roadmap.sh append-note <feature> "<text>"` (it keeps the existing notes and escapes `|`). If the
   QA PR that filed the defect left no note on the row, add `<pass name> <date> (PR #<M>): BUG-… filed, report <path>`
   (`git log --format='%h %s' -- qa/defects/BUG-<id>.md`, oldest commit).
5. Commit on the step-2 worktree (no `--no-verify`). Do not push yet: step 4 pushes once (each push restarts CI).

## 3. Hand the Black-Box pass to a new session

The tester never works inside the repository, and never as a subagent of yours: either way it loads the root
`CLAUDE.md`, the repository's memory and a git-status snapshot whose commit subjects name the fixes. Run
`pnpm install --frozen-lockfile` in the step-2 worktree and build the tester's folder outside the repository with every feature in scope:

```bash
QADIR="$(dirname "$MAIN_ROOT")/mynet-qa/qa-regression-pr<N>-<date>"   # MAIN_ROOT: the main checkout
bash scripts/qa-tester-folder.sh prepare "<worktree>" "$QADIR" <feature> [<feature>...]
```

Write `$QADIR/DISPATCH.md` with the prompt below and nothing else (no fix PR title, diff, commit subjects or
handoff; the defect files say what to check):

- First invoke the `qa-blackbox` skill (this folder's `.claude/skills/`), then read `qa/regression-sweep-guide.md`.
  Regression pass.
- Work only in this folder; it is not a git repository: no git, no push, no PR, no Jira bugs or GitHub issues.
- Scope: each fixed defect ID with its feature. Read only this folder's `DISPATCH.md`, `CLAUDE.md` and
  `start-target.sh`, the defect files, prior execution records and `specs/<feature>/spec.md`. Never open a path
  outside this folder. In the prior-knowledge disclosure, list every context the session loaded on its own before
  the first read (any CLAUDE.md, memory or project instructions) and what it said about these fixes, or «nothing».
- The target is `qa/config/target.yml`, started with `bash start-target.sh` from this folder in the background
  (local only; never a shared cloud environment or prod). The commit under test is `<short sha of the worktree>`.
  Check whether its health URL (`target.health`) already answers before starting one; stop what it started
  (SIGINT, never SIGKILL) and confirm nothing listens on the stack's ports any more (the shared `mynet-pg` PostgreSQL container stays up by design). Never edit config.
- Prerequisites: read each defect's `reproducibility` and `environment`. If one can't be met
  without editing config, mark that check BLOCKED and name the prerequisite. Never fake it.
- Security-style checks (forged requests, another person's ids): there is no standing
  authorization file in this repo. Gray-Box/security checks run only if `qa/CLAUDE.md` allows it
  for the named defect; otherwise the UI only, and list them under "Not walked".
- Write new timestamped `qa/executions/` records and `qa/reports/regression-pr<N>-<date>.md`
  (with `## Data changes`), and replace each pending note with
  `Regression <date>: <outcome>, report …` (`bash tools/qa-roadmap.sh`).
- New defects carry `jira_issue` empty and the commit under test in `environment`.
- End with at most 15 lines: a verdict per defect, new defects, what was not walked.

Then hand it off with the one-line brief `Read DISPATCH.md in this folder and follow it.`, to a NEW session whose
folder is `$QADIR`: in a Claude project thread, ask the coordinator to start that thread (nothing else about the
fix); where you can start sessions (`start_session`), a `fresh` one with `cwd` `$QADIR`; otherwise tell the user to
open one there. Wait for that session to end (no polling), then collect its files on the step-2 worktree:
`bash scripts/qa-tester-folder.sh collect "$QADIR" "<worktree>"` (only `qa/` comes back) and commit them.

## 4. Finish

1. Check the branch: no pending notes remain, nothing stray staged. Mirror every new defect as a
   Jira bug (project RS) with `bash scripts/qa-jira-bug.sh qa/defects/<ID>.md --branch <step-2 branch>`
   (it skips `Info`, reuses an existing `<ID>: ` bug, writes the key quoted into `jira_issue` and
   prints `<key> <url>`; preview with `--dry-run`). Credentials come from the environment
   (`JIRA_BASE_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN`) or else `~/.config/jira-programasemilla.env`
   (mode 600, never committed, never printed). Without them it prints
   «Jira: sin credenciales; defecto no reflejado (<ID>)» and exits 0 with `jira_issue` still empty
   (`bash scripts/qa-jira-bug.sh --mirror-state qa/defects/<ID>.md` prints `pending`): report mirroring as
   pending; the release gate keeps listing that defect.
   Add `Jira RS-a, RS-b.` to the row notes with `bash scripts/qa-roadmap.sh append-note <feature> "…"`:
   a row is Done only after mirroring (`qa/execution-roadmap.md`, Status legend).
2. Close what the pass confirmed (constitution XIX; `qa/CLAUDE.md` «Defect lifecycle»), on the same
   branch before the PR:
   - Verdict «no longer reproduces»: append `## Resolution` (status `Fixed`, the fix PR and merge
     commit, one paragraph, the guarding tests named in the fix PR) and set the frontmatter
     `status: Fixed`. Move its Jira bug to Done:
     `bash scripts/qa-jira-bug.sh --transition Done --comment "Ya no se reproduce en la regresión del PR #<N>: qa/reports/regression-pr<N>-<date>.md" qa/defects/<ID>.md`
   - Verdict «still reproduces»: the defect stays Open and its bug goes back to In Progress:
     `bash scripts/qa-jira-bug.sh --transition "In Progress" --comment "Sigue reproduciéndose en la regresión del PR #<N>: qa/reports/regression-pr<N>-<date>.md" qa/defects/<ID>.md`
     The script looks up the transition whose target is exactly that status, comments, and prints
     `<key> <status>`; a defect without `jira_issue` exits 1 (mirror it first). Never call the Jira
     REST API by hand.
     When this finish leaves the feature's roadmap row `Done` (first pass or regression), also run the Jira stage
     `qa-ok` (best effort, never blocks) with the RS keys at the end of the headings of
     `specs/<feature>/spec.md` and `specs/<feature>/tasks.md`, or, if there are none, the keys in the titles of the
     feature's PRs: `bash scripts/jira-sync.sh stage qa-ok <keys> --comment "QA de caja negra terminada."` (it only
     advances, rolls up to the stories and the epic; the Bugs mirrored above are not part of it). Skip it while any
     mirroring is pending.
3. Commit, push the step-2 branch once, and open a PR to `develop` listing verdicts, Jira keys and moves, and
   "Not walked".
   Merge it yourself (maintainer's standing instruction: QA PRs merge without asking) with
   `bash scripts/pr-merge.sh <n> --wait 900`: it requires `ci-ok` green and the Codex review gate; answer or fix each
   Codex finding (never by changing an observed result), push once, run it again. Never `gh pr merge`. After the
   merge: `git push origin --delete <branch>`, `git worktree remove <worktree>`, `git branch -D <branch>`,
   `rm -rf "$QADIR"`.
4. Report: verdicts, new defects and their Jira keys, Jira moves, and anything left on the machine
   (running app/PID, containers, data created).
5. To keep watching, restart step 1 with `--since <N>[,<M>…]`: `<N>` plus every PR handled in this watch whose
   `mergedAt` is the same second as `<N>`'s (the `FOUND:` lines show it).

## Common mistakes

| Mistake                                                 | Fix                                                                                        |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| Running `qa-blackbox` in your own context or a subagent | Hand it to a new session in the isolated folder (step 3).                                  |
| Foreground `sleep` loop                                 | Use the background script; you're notified on exit.                                        |
| Committing the pending note to develop                  | Use a `qa/…` branch and a PR.                                                              |
| Reporting a skipped step as passed                      | List it under "Not walked".                                                                |
| Moving a bug with curl or the Jira UI                   | `scripts/qa-jira-bug.sh --transition`, so the comment and the exact target are consistent. |
| Treating «sin credenciales» as mirrored                 | `jira_issue` is still empty: mirroring pending, the row is not Done.                       |
