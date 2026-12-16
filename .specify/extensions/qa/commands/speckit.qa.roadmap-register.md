---
name: speckit-qa-roadmap-register
description: Add a "Not started" row to qa/execution-roadmap.md for the feature that just finished (through a qa/ branch and a PR into develop), then hand its first Black-Box pass to a new session in an isolated folder outside the repository, mirror its defects as Jira bugs (project RS) and merge the QA PR, so no shipped feature skips QA (constitution XIX)
compatibility: Requires spec-kit project structure with .specify/ directory
metadata:
  author: mynet-ps
  source: .specify/extensions/qa/commands/speckit.qa.roadmap-register.md
---

# Register the just-finished feature in the Black-Box QA backlog and run its first pass

Hook run from `/speckit-spex-finish`'s `after_finish` slot (it acts only when the finished branch was merged into
`develop`, Step 2); it implements constitution XIX. It (1) makes sure `qa/execution-roadmap.md` has a row for
the feature that just shipped, (2) hands the first Black-Box pass to a **new session** that works in an
isolated folder outside the repository (this session knows the implementation, so it never runs `qa-blackbox`
in its own context, and never through a subagent, which would inherit that context), and (3) when that session
ends, collects its files, mirrors each confirmed defect as a Jira bug (project RS, `scripts/qa-jira-bug.sh`),
opens the QA PR and merges it with `scripts/pr-merge.sh`. Ported from bds-ps (its `speckit.qa.roadmap-register`), with two changes: here `develop` is
guarded by `.githooks/`, so everything lands through `qa/…` branches and PRs, never a direct commit (same rule
as `qa-watch-bugfix`); and defects go to Jira, not GitHub issues (user decision 2026-11-11).

Every edit of a roadmap row goes through `scripts/qa-roadmap.sh` (`register`, `status`, `set-status`,
`append-note`), never inline `awk`: when this file runs as a skill, the harness replaces every dollar sign
followed by a digit in its body with an argument, which broke the inline programs (awk's whole-record variable
was rendered as the feature slug). Keep such tokens out of this file; Step 1's argument list is the only intended
substitution.

Run by hand: `/speckit-qa-roadmap-register [<NNN-feature>] [--no-qa-pass]`. Re-running it is safe:
an existing row is not added again, and the pass is handed off only while the row is `Not started`.

**`--no-qa-pass`** (explicit only): register the row but do not dispatch the pass. Never skip the
pass for any other reason without saying so in the output. A skipped pass leaves the row
`Not started`, so the release gate (`scripts/qa-release-gate.sh`, CI on PRs into `main`) keeps
blocking until a pass runs.

## Step 1: Arguments and skip conditions

```bash
[ -f "qa/execution-roadmap.md" ] || exit 0   # Project doesn't use the qa/ methodology (silent).
NO_QA_PASS=0; FEATURE_ARG=""
for a in $ARGUMENTS; do
  case "$a" in --no-qa-pass) NO_QA_PASS=1 ;; *) FEATURE_ARG="$a" ;; esac
done
```

## Step 2: Identify the feature (and, from the hook, check that it landed)

**With `FEATURE_ARG`** (a run by hand): if `specs/<NNN-feature>/spec.md` exists, use it (`SLUG=$FEATURE_ARG`) and go
to Step 3; otherwise print `No spec specs/<NNN-feature>/spec.md: nothing registered.` and stop.

**Without `FEATURE_ARG`** (the `after_finish` hook): register only the branch `/speckit-spex-finish` just finished,
and only if it landed in `develop`. Never fall back to "the latest spec merged into develop": after a «Keep branch
as-is» that would register and dispatch an older, unrelated feature.

1. **Finish outcome.** Read in this conversation what `/speckit-spex-finish` just reported: the option chosen
   (`ACTION_TAKEN`) and the branch it finished (its `CURRENT_BRANCH`: «Merged `<branch>` …», «Branch <branch> is
   squashed and ready …»). Set `FINISHED_BRANCH` to that branch. If the finish output is not in this conversation,
   use the current branch only when it is a feature branch (`git branch --show-current` matches `^[0-9]{3}-`);
   otherwise print the skip line below with the reason «finished branch unknown» and stop.
2. **Not landed → skip.** If the outcome was «Keep branch as-is» (`ACTION_TAKEN=keep`), «Push clean PR branch»
   (`push-pr-branch`), an abort, or a merge that `scripts/pr-merge.sh` refused, nothing reached `develop`: print the
   skip line and stop (no row, no pass).
3. **Confirm on GitHub (read-only)** — the source of truth even when the outcome says merged (the PR may have merged
   server-side after a local error, or not at all):
   ```bash
   MERGED_PR=$(gh pr list --state merged --base develop --head "$FINISHED_BRANCH" --json number --jq '.[0].number // empty')
   ```
   `gh` failing (offline, not logged in) counts as unconfirmed. Empty or unconfirmed → print the skip line with the
   reason «no merged PR from ${FINISHED_BRANCH} into develop» (or the `gh` error) and stop.
4. **Feature directory.** The branch need not carry the spec's name (`feat/calendar-sync` ships
   `specs/020-calendarios-google-microsoft`), so resolve `SLUG` from, in order: (a) the single `specs/NNN-*` directory
   the merged PR changed, when its file listing succeeded; (b) the branch's final segment (`${FINISHED_BRANCH##*/}`).
   Never `.specify/feature.json`: it is local state (finish may run from the main worktree, where it names an older
   feature) and nothing ties it to the merged PR. The first candidate whose `spec.md` is on `develop` wins:
   ```bash
   git fetch -q origin develop
   PR_LOOKUP=ok
   PR_FILES=$(gh api --paginate "repos/{owner}/{repo}/pulls/${MERGED_PR}/files" --jq '.[].filename') \
     || { echo "gh could not list the files of PR #${MERGED_PR}"; PR_LOOKUP=failed; PR_FILES=""; }
   PR_SPECS=$(sed -nE 's#^specs/([0-9]{3}-[^/]+)/.*#\1#p' <<< "$PR_FILES" | sort -u)
   CANDIDATES=""
   [ "$PR_LOOKUP" = ok ] && [ "$(grep -c . <<< "$PR_SPECS")" = 1 ] && CANDIDATES="$PR_SPECS"
   CANDIDATES="$CANDIDATES ${FINISHED_BRANCH##*/}"
   SLUG=""
   for c in $CANDIDATES; do
     [[ "$c" =~ ^[0-9]{3}-[^/]+$ ]] && git cat-file -e "origin/develop:specs/${c}/spec.md" 2>/dev/null && { SLUG="$c"; break; }
   done
   ```
   A `gh` failure leaves only the branch as a candidate (it never invents one).
   If `SLUG` is empty, print the skip line with the reason «could not resolve the feature of ${FINISHED_BRANCH} to a
   specs/NNN-*/spec.md on develop (PR #${MERGED_PR} files: <PR_SPECS or none, or «lookup failed»>)» and stop: never
   skip silently, never guess among several changed spec directories.

The skip line (one line, never silent; nothing is registered or dispatched):

```
Black-Box QA registration skipped for ${FINISHED_BRANCH}: <reason, e.g. branch kept as-is / not merged into develop>. Once it is merged, run /speckit-qa-roadmap-register <NNN-feature>.
```

## Step 3: Already registered? (idempotent)

Check the roadmap on `origin/develop` **and** any open `qa/register-*` PR, so a re-run never adds a
second row. A registered feature skips Steps 4–6 and goes straight to Step 7 (the pass may still be
due):

```bash
REGISTERED=0; ROW_BASE=""; REG_CODE=0
ROW_BASE=$(bash scripts/qa-pass.sh registered "$SLUG") || REG_CODE=$?
case "$REG_CODE" in
  0) REGISTERED=1 ;;                 # row on origin/develop, or an open qa/register-${SLUG} PR (fetched)
  1) ROW_BASE="" ;;                  # not registered: Steps 4–6 write the row
  *) echo "Black-Box QA registration of ${SLUG} stopped: could not check GitHub (see the gh/git error above). Fix gh (gh auth status) and re-run /speckit-qa-roadmap-register ${SLUG}." ;;
esac
```

Exit 3 (or any code but 0 and 1) means `gh` or `git fetch` failed: print that line and **stop** (no row, no PR, no
pass). A `gh` failure is never read as «already registered». The open PR is matched by its exact head branch
(`--head qa/register-${SLUG}`), so `007-x` never matches `007-xy`.

`qa-roadmap.sh status` matches the exact slug cell only, never a number-only prefix (two specs may share a number).

## Step 4: Notes cell

Default to an **empty** notes cell. Don't guess supersession or triage notes — those belong to
whoever dispatches the tester. Only if the spec itself says it is docs-only / no behaviour change,
use `—` for the number and `Skipped (no observable behaviour)` as the status.

## Step 5: Write the row on a qa/ branch

Work in a throwaway worktree from `origin/develop`, so the caller's checkout is untouched (under the
main checkout's `.claude/worktrees/`, even when the caller is itself a worktree):

```bash
MAIN_ROOT=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
WT="${MAIN_ROOT}/.claude/worktrees/qa-register-${SLUG}"
git worktree add -q -b "qa/register-${SLUG}" "$WT" origin/develop
cd "$WT" && git config core.hooksPath .githooks
# Replaces the «(none yet)» placeholder, or appends after the last row of the campaign table (the legend and any
# other table are left alone); prints the row number. For a docs-only spec (Step 4) add
# `--skipped "no observable behaviour"` (number «—»).
NEXT_NUM=$(bash scripts/qa-roadmap.sh register "$SLUG")
```

## Step 6: Commit, push, PR

```bash
git add qa/execution-roadmap.md
git commit -q -m "docs(qa): registra ${SLUG} en el backlog de QA Black-Box

Añadido por el hook after_finish (speckit.qa.roadmap-register): la fila queda
'Not started' hasta que cierre la primera pasada (constitución XIX).

<attribution lines from the session's commit rules>"
git push -q -u origin "qa/register-${SLUG}"
gh pr create --base develop --head "qa/register-${SLUG}" \
  --title "docs(qa): registra ${SLUG} en el backlog de QA Black-Box" \
  --body "Fila 'Not started' para \`${SLUG}\` en \`qa/execution-roadmap.md\`, añadida por el hook \`after_finish\`. La primera pasada Black-Box se lanza automáticamente en una rama \`qa/pass-${SLUG}-<fecha>\` con su propio PR (constitución XIX)."
cd - >/dev/null && git worktree remove "$WT"   # the local branch qa/register-${SLUG} stays: Step 7 starts from it
ROW_BASE="qa/register-${SLUG}"
```

The pre-push hook runs lint/typecheck/unit tests; if the push fails, keep the branch, report one
warning line with the reason, and do NOT fail `/speckit-spex-finish` (Step 7 still runs from the
local branch). Never use `--no-verify`. Do not merge this PR: the pass branch of Step 7 starts from it and adds the
same row, so merging it first (a squash into `develop`) would make the pass PR conflict on that row. It stays open,
visible, until Step 8 merges the pass PR (which carries the register commit) and closes it.

## Step 7: Dispatch the first Black-Box pass

**7a. Skip only with a stated reason.** Each skip prints exactly one line naming the reason and how to
run the pass later; nothing is skipped silently.

```bash
ROW_STATUS=$(git show "${ROW_BASE}:qa/execution-roadmap.md" | bash scripts/qa-roadmap.sh --file - status "$SLUG")
HEALTH=$(sed -n 's/^[[:space:]]*health:[[:space:]]*//p' qa/config/target.yml | head -1)
```

- `NO_QA_PASS=1` → `First Black-Box pass NOT dispatched for ${SLUG} (--no-qa-pass): the row stays Not started and the release gate blocks PRs into main until a pass runs (/speckit-qa-roadmap-register ${SLUG}).`
- `ROW_STATUS` starts with `Skipped` → `No Black-Box pass for ${SLUG}: ${ROW_STATUS}.`
- `ROW_STATUS` is not `Not started` (a pass ran or is running) → `First pass for ${SLUG} not dispatched: the row is already «${ROW_STATUS}».`
- A pass branch exists (`git ls-remote --heads origin "qa/pass-${SLUG}-*"` or `git branch --list "qa/pass-${SLUG}-*"`
  prints anything): classify each with `bash scripts/qa-pass.sh branch-state "<branch>" "$ROW_BASE" "$SLUG"` and print
  the line for the first one found:
  - `report` (the pass wrote its report) → `A pass branch for ${SLUG} already exists (<branch>): finish it with Step 8, do not start another.`
  - `unused` (local, no commits beyond its base, no upstream, never pushed: an earlier failed `pnpm install` or an
    interrupted start) → `A leftover pass branch for ${SLUG} (<branch>) holds no work: remove its worktree if one is left (git worktree list), delete it with bash scripts/qa-pass.sh discard-branch <branch> ${ROW_BASE}, and re-run /speckit-qa-roadmap-register ${SLUG}.`
  - `work` (commits or pushed, but no report on the branch): the tester writes only into its isolated folder, so look
    there first: `MAIN_ROOT=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")` and
    `QADIR="$(dirname "$MAIN_ROOT")/mynet-qa/qa-${branch#qa/}"` (branch `qa/pass-<slug>-<date>`,
    folder `qa-pass-<slug>-<date>`, Step 7c).
    - `${QADIR}/qa/reports/${SLUG}-first-pass-*.md` exists (the pass finished, nobody collected it) → `The isolated pass of ${SLUG} in ${QADIR} finished but was not collected: run Step 8 from the worktree of <branch>, do not start another.` Then run Step 8 with that `QADIR` and `PWT` (`git worktree list`; recreate it with `git worktree add "$PWT" <branch>` if it is gone).
    - `${QADIR}` exists without that report → `The isolated pass of ${SLUG} in ${QADIR} has no report yet: let its session finish (or re-open a session there with «Read DISPATCH.md in this folder and follow it.»), then run Step 8; do not start another.`
    - No `${QADIR}` → `Pass branch <branch> for ${SLUG} has work but no report and no tester folder: review git log ${ROW_BASE}..<branch> and remove the branch by hand if its work is not wanted (bash scripts/qa-pass.sh discard-branch only takes unused branches); then re-run /speckit-qa-roadmap-register ${SLUG}.`
- The health URL already answers (`curl -fsS -m 5 -o /dev/null "$HEALTH"`): an instance this pass did not start holds the port (perhaps the user's) → `First pass for ${SLUG} not dispatched: ${HEALTH} already answers; stop that instance and re-run /speckit-qa-roadmap-register ${SLUG}.` Never stop an instance you did not start.

**7b. Prepare the pass branch** in its own worktree (the tester needs installed dependencies to run
`pnpm qa:up`, so install them first), and mark the row `In progress`:

```bash
DATE=$(date -u +%F)
PASS_BRANCH="qa/pass-${SLUG}-${DATE}"
MAIN_ROOT=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
PWT="${MAIN_ROOT}/.claude/worktrees/qa-pass-${SLUG}"
BUILD_LOG="${MAIN_ROOT}/.claude/worktrees/qa-pass-${SLUG}-install.log"
bash scripts/qa-pass.sh prepare-pass "$SLUG" "$ROW_BASE" "$PASS_BRANCH" "$PWT" "$BUILD_LOG" \
  && (cd "$PWT" \
      && bash scripts/qa-roadmap.sh set-status "$SLUG" "In progress" --note "First pass dispatched ${DATE} on \`${PASS_BRANCH}\`." \
      && git add qa/execution-roadmap.md && git commit -q -m "docs(qa): primera pasada Black-Box de ${SLUG} en curso

<attribution lines from the session's commit rules>")
```

Check the exit status of this block. `prepare-pass` creates the worktree, sets its git hooks, runs
`pnpm install --frozen-lockfile` there with the full output in `$BUILD_LOG`, and only then does the row change. If
the install fails it prints the last lines of the log and `pnpm install falló en ${PASS_BRANCH} (log completo: …)`,
removes the worktree and deletes the unused pass branch itself (`qa-pass.sh discard-branch`; it adds the reason when
it keeps the branch), and exits 1 with the row still `Not started` and nothing committed. Then do not dispatch: print
`Primera pasada Black-Box de ${SLUG} no ejecutada: pnpm install falló en ${PASS_BRANCH} (log: ${BUILD_LOG}).` and stop.

Do not push yet: Step 8 pushes once, after mirroring.

**7c. Prepare the tester's isolated folder.** The tester never works inside the repository: any session or
subagent started there loads the root `CLAUDE.md`, the repository's memory and a git-status snapshot whose recent
commit subjects name the fixes (spec 018 leaked through all three). `scripts/qa-tester-folder.sh prepare` builds a
folder **outside** the repository, without git, holding only `qa/`, `specs/${SLUG}/spec.md`, the `qa-blackbox` skill,
`tools/qa-roadmap.sh`, a `start-target.sh` that runs `pnpm qa:up` in `${PWT}`, and a short `CLAUDE.md` that points to
`DISPATCH.md`. It refuses a folder under any `.git` or `CLAUDE.md`.

```bash
QADIR="$(dirname "$MAIN_ROOT")/mynet-qa/qa-pass-${SLUG}-${DATE}"
bash scripts/qa-tester-folder.sh prepare "$PWT" "$QADIR" "$SLUG"
COMMIT=$(git -C "$PWT" rev-parse --short HEAD)
```

Write `${QADIR}/DISPATCH.md` with the prompt below, every `${…}` replaced by its value. Add nothing else to it: no
plan, handoff, PR titles, fix names or commit subjects; the slug, the spec and `qa/` are all the tester gets.

```text
Black-Box QA, FIRST PASS of feature ${SLUG}. You are a fresh tester with no knowledge of how it was built; keep it so.

1. First invoke the `qa-blackbox` skill (in this folder's `.claude/skills/`) and follow it and `qa/CLAUDE.md` for the
   whole task. This is a first (deep) pass: design fresh test cases; `qa/regression-sweep-guide.md` does not apply.
2. Work only in this folder (${QADIR}). It is not a git repository: do not run git, never push, open a PR, file Jira
   bugs or GitHub issues; the orchestrator collects and commits your files.
3. Reads: only this file, `CLAUDE.md` and `start-target.sh` of this folder, files under `qa/`, and
   `specs/${SLUG}/spec.md` (the spec of record). Never open a path outside this folder (the repository the target is
   built from included): that contaminates the round. In the prior-knowledge disclosure, list every context your
   session loaded on its own before your first read (any CLAUDE.md, memory or project instructions), with one line on
   what it said about this feature, or «nothing about this feature».
4. Target: the local stack of `qa/config/target.yml`, started with `bash start-target.sh` from this folder, in the
   background (`QA_LIMITES_REALES=1 bash start-target.sh` for the shipped limits). Never a shared cloud environment,
   staging or production. Before starting, check whether the health URL in target.yml (`target.health`) already
   answers: if it does, do not start a second instance and do not use or stop that one; set the row to
   `Blocked — an instance not started by this pass held the health URL` and return. Otherwise wait until the health URL
   answers 200 and record the start time. The commit under test is ${COMMIT}. When you finish, stop what you started
   (SIGINT, never SIGKILL) and confirm nothing listens on the stack's ports any more (the shared `mynet-pg` PostgreSQL container stays up by design) and the health URL no longer
   answers. Never edit config or the application.
5. Write the prior-knowledge disclosure, the test plan and cases, one execution record per executed case, one
   defect file per FAIL in the canonical format of `qa/CLAUDE.md` (status Open, jira_issue empty, the commit under
   test in `environment`; check `qa/defects/` for existing ids and duplicates first), evidence under
   `qa/evidence/${SLUG}/`, and the report `qa/reports/${SLUG}-first-pass-${DATE}.md` ending with its `## Data changes`
   section. A prerequisite that cannot be met without editing config makes that case BLOCKED, naming the
   prerequisite; never fake it. Security-style checks (forged requests, another organization's addresses) only
   through the UI; anything beyond that goes under "Not walked" in the report.
6. Last, update the `${SLUG}` row with `bash tools/qa-roadmap.sh set-status ${SLUG} "<status>" --note "<note>"` (Status
   legend in `qa/execution-roadmap.md`): status
   `Done — <N> cases, <P> PASS / <F> FAIL / <B> BLOCKED / <X> NOT_EXECUTED, <D> defects (<count per severity>)`, or
   `Blocked — <reason>` if the pass could not run or finish; note
   `First pass ${DATE}: report qa/reports/${SLUG}-first-pass-${DATE}.md; defects <ids or none>.`
7. End with at most 15 lines: the counts, each defect id with severity and title, what was not walked, data left
   behind (Not reverted), and whether anything still listens on the stack's ports.
```

**7d. Hand the pass to a NEW session** whose working folder is `${QADIR}` and whose whole brief is one line:
`Read DISPATCH.md in this folder and follow it.` Never run the pass as a subagent (Agent tool) of this session, nor
in this session: both carry this session's context. Use the first that applies:

- In a Claude project thread: ask the coordinator to start a new thread in `${QADIR}` with exactly that line, and
  nothing about the feature, its PRs or fixes. The folder is new, so the person may be asked once to allow it.
- Where this session can start sessions itself (the desktop app's `start_session`): a `fresh` session with `cwd`
  `${QADIR}` and that line.
- Otherwise print `Start the first Black-Box pass of ${SLUG}: open a new Claude session in ${QADIR} and send «Read
  DISPATCH.md in this folder and follow it.»`.

The hook ends here for now; do not wait or poll in the foreground. Step 8 runs when the tester's session reports
that it ended.

## Step 8 (final): Collect, mirror defects as Jira bugs, open and merge the QA PR

Run by the orchestrating session when the tester's session ends (if this session ended first, any session that
did not test runs it from `${PWT}`; until then the row is `Not started` on `develop` and the release gate blocks).
**The row is only `Done` after this step**: the tester's results never leave the machine before its defects are
mirrored. The tester never runs this step.

1. Collect and check the tester's work, from `${PWT}`:
   ```bash
   bash scripts/qa-tester-folder.sh collect "$QADIR" "$PWT"   # prints the qa/ files the pass added or changed
   ```
   The report exists, the row is updated, nothing outside `qa/` changed (`git status`), nothing listens on the stack's ports any more (the shared `mynet-pg` PostgreSQL container stays up by design) and `curl -fsS -m 5 "$HEALTH"` fails. Anything left running is reported to the
   user, not killed blindly. Commit the pass as the tester's work
   (`docs(qa): primera pasada de caja negra de ${SLUG}`, with the attribution lines).
2. Mirror each defect file the pass added (`git -C "$PWT" diff --name-only --diff-filter=A "${ROW_BASE}..HEAD" -- qa/defects/`)
   with `scripts/qa-jira-bug.sh`, from `${PWT}`:
   ```bash
   KEYS=""; PENDING=""
   for FILE in $(git diff --name-only --diff-filter=A "${ROW_BASE}..HEAD" -- qa/defects/); do
     OUT=$(bash scripts/qa-jira-bug.sh "$FILE" --branch "$PASS_BRANCH") || { PENDING="${PENDING:+$PENDING, }${FILE##*/}"; continue; }
     [ -z "$OUT" ] || KEYS="${KEYS:+$KEYS, }${OUT%% *}"
     # Without Jira credentials the script exits 0, prints «Jira: sin credenciales; defecto no reflejado (<ID>)»
     # on stderr and leaves the file unchanged. --mirror-state reads jira_issue exactly as the mirroring does (absent,
     # blank, "", '', ~ or null = empty) and prints pending, info or «mirrored <key>»; unreadable counts as pending.
     STATE=$(bash scripts/qa-jira-bug.sh --mirror-state "$FILE") || STATE=pending
     [ "$STATE" != pending ] || PENDING="${PENDING:+$PENDING, }${FILE##*/}"
   done
   ```
   The script creates a bug in Jira project RS (Product «MyNet», Product Version
   `<product_version_base of qa/config/target.yml>+<short sha of the commit under test>`, priority from the severity,
   labels `qa-blackbox`, the feature slug and `mynet`, the defect's steps, expected and actual results and evidence
   paths in the description), writes the key quoted into the defect's `jira_issue` and prints `<key> <url>`. It skips
   `Info` defects (no output), reuses a MyNet Bug (type Bug, label `qa-blackbox`, Product «MyNet») whose summary
   starts with `<ID>: ` (re-run safety; the same summary in another RS product is never reused) and does nothing when
   `jira_issue` is already set. It takes the commit under test from the defect's `environment` or the execution
   records it cites; if it cannot find it, it fails and asks for `--commit <sha>` (take it from the report).
   Credentials come from the environment (`JIRA_BASE_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN`) or else
   `~/.config/jira-programasemilla.env` (mode 600, never committed, never printed); without them the defect stays
   pending (above) and the row is not Done. Preview with `--dry-run`.
3. Note the result on the row: `bash scripts/qa-roadmap.sh append-note "$SLUG" "Jira ${KEYS}."` (`Jira RS-a, RS-b.`,
   or `No defects.`). If any mirroring is pending (`PENDING` not empty), instead
   `bash scripts/qa-pass.sh mirror-pending "$SLUG" "$PENDING"` and skip the Jira stage below: a Done row becomes
   `In progress — pass finished, mirroring pending (<files>)` and keeps the tester's verdict in its notes
   (`Verdict before mirroring: «Done — …».`); a Blocked (or any other) row keeps its status and only gets a note.
   When nothing is pending (the first run, or a retry of this step after restoring the credentials), first
   `bash scripts/qa-pass.sh restore-done "$SLUG" || true`: a row left in the pending form by an earlier run goes back
   to the recorded Done verdict (with a note), a Done row is left as it is, and it never promotes a Blocked row or a
   pending row without a recorded Done verdict (it says why; the `qa-ok-ready` check below then reports it).
   **Jira stage `qa-ok`** (best effort, never blocks), only when the row is Done and nothing is pending. A tester
   that returned `Blocked — …` (or any status but Done) leaves the feature where it is in Jira. From `${PWT}`:
   ```bash
   if ! WHY=$(bash scripts/qa-pass.sh qa-ok-ready "$SLUG" --pending "$PENDING"); then
     echo "Jira qa-ok not advanced for ${SLUG}: ${WHY}."; SKIP_QA_OK=1
   fi
   ```
   With `SKIP_QA_OK=1` skip the rest of this item. Otherwise mirror the Done row on the feature's tickets, the
   RS keys written at the end of the user-story headings of `specs/${SLUG}/spec.md` and the phase headings of
   `specs/${SLUG}/tasks.md` (`/speckit-jira-plan`); if the feature has none, use the RS keys in the titles of its merged PRs
   (`git log --format=%s origin/develop -- specs/${SLUG}` then `bash scripts/jira-sync.sh keys -`):
   ```bash
   JIRA_KEYS=$(grep -hE '^#{2,3} .*\[RS-[0-9]+\][[:space:]]*$' "specs/${SLUG}/spec.md" "specs/${SLUG}/tasks.md" 2>/dev/null | grep -oE 'RS-[0-9]+' | sort -u)
   [ -z "$JIRA_KEYS" ] || bash scripts/jira-sync.sh stage qa-ok $JIRA_KEYS --comment "Primera pasada de QA de caja negra terminada (${SLUG})." || true
   ```
   It only moves forward, rolls up to the stories and the epic, and warns without failing when Jira is unreachable
   (`docs/runbooks/jira-delivery.md`). Defects found stay as Bugs; they do not undo `qa-ok`.
4. Commit (`docs(qa): primera pasada Black-Box de ${SLUG} y defectos reflejados en Jira`, with the
   attribution lines), `git push -u origin "$PASS_BRANCH"` (pre-push runs; never `--no-verify`), and
   `gh pr create --base develop --head "$PASS_BRANCH"` titled `docs(qa): primera pasada Black-Box de ${SLUG}`,
   whose body lists the counts, each defect with its Jira key, what was not walked and the data left behind,
   and notes that it contains the register commit (merging it also lands the row).
5. **Merge it yourself** (maintainer's standing instruction: QA PRs merge without asking):
   `bash scripts/pr-merge.sh <n> --wait 900`. It requires `ci-ok` green and the Codex review gate; answer or fix each
   Codex finding on its thread (a finding about a defect's content is fixed in the defect file, never by changing an
   observed result), push once, and run it again. Never `gh pr merge`. Then close the register PR of Step 6 with a
   comment naming this PR (it is superseded: its commit landed with this one). After the merge: `git push origin --delete
   "$PASS_BRANCH"`, `git worktree remove "$PWT"`, `git branch -D "$PASS_BRANCH"`, and `rm -rf "$QADIR"`.

## Output

Silent when Step 1 skips; the Step 2 skip line when the finished branch did not land. Otherwise one line per step
that acted:

```
Registered ${SLUG} in qa/execution-roadmap.md (row #${NEXT_NUM}, Not started) — PR <url>.
First Black-Box pass of ${SLUG} handed to a new session in ${QADIR} on ${PASS_BRANCH}.   (or the Step 7a skip line)
```

and, after Step 8:

```
First pass of ${SLUG}: <counts>, <D> defects mirrored as Jira bugs <RS-a, RS-b> — PR <url>, merged. Row Done.
First pass of ${SLUG}: <row status>, <D> defects (<mirrored or pending>) — PR <url>. Jira qa-ok not advanced for ${SLUG}: <reason>.
```
