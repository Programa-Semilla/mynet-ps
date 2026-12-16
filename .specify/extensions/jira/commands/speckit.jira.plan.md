---
name: speckit-jira-plan
description: Create the Jira (project RS) epic, user-story tickets and phase subtasks of the feature from its spec.md and tasks.md (scripts/jira-plan.sh --apply), report the keys and commit the key write-back to the feature branch as "docs(jira): claves de Jira del spec NNN"; best effort, never fails the flow
compatibility: Requires spec-kit project structure with .specify/ directory
metadata:
  author: mynet-ps
  source: .specify/extensions/jira/commands/speckit.jira.plan.md
---

# Create the feature's Jira tickets and write their keys back

Hook run from `/speckit-tasks`'s `after_tasks` slot (after `tasks.md` is generated and the plan gate ran), and by
hand with `/speckit-jira-plan [<specs/NNN-feature>]`. It applies the convention of `CLAUDE.md` «Jira (proyecto RS)»:
Epic = the spec, Story = each user story (`spec.md`), Subtask = each phase of `tasks.md`, plus one extra story
«Fundaciones y cierre» for the cross-cutting phases; never a ticket per `T###`. The work is done by
`scripts/jira-plan.sh` (idempotent: running it again creates nothing twice and only adds what is new); this skill
only locates the feature, runs it, reports and commits. Detail: `docs/runbooks/jira-delivery.md`.

**Best effort, always.** Missing credentials, Jira down, a rejected create: say so in one line and carry on. This hook
never fails `/speckit-tasks`, never blocks the next step, and never asks the user anything.

## Step 1: Locate the feature

```bash
[ -x scripts/jira-plan.sh ] || exit 0   # project without the Jira mirror (silent)
FEATURE_DIR=""
for a in $ARGUMENTS; do case "$a" in -*) ;; *) FEATURE_DIR="${a%/}" ;; esac; done
if [ -z "$FEATURE_DIR" ] && [ -f .specify/feature.json ]; then
  FEATURE_DIR="$(jq -r '.feature_directory // empty' .specify/feature.json)"
fi
if [ -z "$FEATURE_DIR" ]; then
  BRANCH="$(git branch --show-current)"
  [ -d "specs/${BRANCH}" ] && FEATURE_DIR="specs/${BRANCH}"
fi
[ -n "$FEATURE_DIR" ] && [ -f "$FEATURE_DIR/spec.md" ] || { echo "speckit.jira.plan: no encuentro el spec de la funcionalidad; se omite"; exit 0; }
echo "Spec: $FEATURE_DIR"
```

## Step 2: Create the tickets and write the keys

```bash
bash scripts/jira-plan.sh "$FEATURE_DIR" --apply 2>&1 || true
```

The script exits 0 even when Jira cannot be reached (it warns). Read its output:

- Lines `RS-n <tipo> <resumen>` are the keys (epic, stories, subtasks). Report the epic key and the counts in one or two
  lines; do not paste the whole table unless the user asks.
- A warning such as «sin credenciales de Jira» or «no se pudo …»: report «Jira no actualizado: <motivo>. Reintente con
  `bash scripts/jira-plan.sh <spec> --apply` (docs/runbooks/jira-delivery.md)» and go to Step 4. Phase agents then
  work without keys (no mirror) until the script has run.

## Step 3: Commit the key write-back

The script edits only `spec.md` (the `**Jira**: RS-n` line and a `[RS-n]` at the end of each user-story heading) and
`tasks.md` (a `[RS-n]` at the end of each phase heading and a `## Jira` section). Commit exactly those two files on
the feature branch, only when they changed:

```bash
BRANCH="$(git branch --show-current)"
case "$BRANCH" in develop | main | "") echo "En $BRANCH no se confirma (hooks); deje las claves sin confirmar"; exit 0 ;; esac
if [ -n "$(git status --porcelain -- "$FEATURE_DIR/spec.md" "$FEATURE_DIR/tasks.md")" ]; then
  NNN="$(basename "$FEATURE_DIR" | cut -d- -f1)"
  git add -- "$FEATURE_DIR/spec.md" "$FEATURE_DIR/tasks.md"
  git commit -m "docs(jira): claves de Jira del spec ${NNN}" <attribution trailer lines, see below> -- "$FEATURE_DIR/spec.md" "$FEATURE_DIR/tasks.md"
fi
```

- The message is `docs(jira): claves de Jira del spec <NNN>` and ends with the attribution lines this session was given
  for commits (`Co-Authored-By` and `Claude-Session`), like every other commit of the repo.
- Never `--no-verify`. If the commit is refused (a hook), report it and leave the files modified; do not retry in a loop.
- Do not push: the feature branch is pushed with the rest of the work (one push per phase).

## Step 4: Report

```
Jira (RS) del spec <NNN>: épica <RS-n>; <h> historias, <s> subtareas (<creadas> nuevas). Claves confirmadas en <sha>.
```

Or the one-line «Jira no actualizado» of Step 2. Then return control to the flow: the next step is
`/speckit-implement`, whose phase agents read the keys from the phase headings and `tasks.md` «## Jira».
