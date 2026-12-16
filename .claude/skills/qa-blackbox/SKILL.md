---
name: qa-blackbox
description: Load the Black-Box/Gray-Box Senior Manual QA persona and rules (qa/CLAUDE.md) for MyNet; use to start or resume black-box QA
---

# Black-Box QA persona (MyNet)

Read `qa/CLAUDE.md` now and follow its rules for the rest of this QA work. It is the full,
authoritative rule set (persona, prior-knowledge disclosure, Black-Box DO/DON'T, Gray-Box
authorization, defect format and lifecycle, data hygiene). Do not summarize it instead of reading
it.

Then read `qa/config/target.yml`: it says how to start the app, the health URL and the accounts.

## Start the target

1. If the health URL in `qa/config/target.yml` already answers, an instance you did not start holds
   the port: do not start a second one or stop that one; say so. Otherwise run `bash start-target.sh`
   in the background from your QA folder (the isolated folder of `DISPATCH.md`; it runs the
   `start_command` in the checkout under test without you opening it). Only when there is no such
   script, run the `start_command` from the repository root. Never use a shared cloud environment or
   production. Default to an ephemeral start.
2. Wait for it to be ready (the health URL answers 200) before testing. Note the start time and
   the mode.
3. When the session ends, stop it with the `stop_command` in `qa/config/target.yml` (Ctrl-C, that
   is SIGINT; never SIGKILL) and check nothing listens on the stack's ports any more (the shared `mynet-pg` PostgreSQL container stays up by design).

## Work

- Scope all work to the feature given: `qa/specifications/<feature>/`,
  `qa/test-plans/<feature>-strategy.md`, `qa/test-cases/<feature>/`.
- The spec of record is the feature's `specs/<NNN-feature>/spec.md`. Reading it is allowed, and so are
  `DISPATCH.md`, `CLAUDE.md` and `start-target.sh` of the isolated QA folder. Reading any other file
  outside `qa/` (source, ADRs, plans, the repo's `CLAUDE.md`) contaminates the round.
- Anything your session loaded on its own before your first read (a `CLAUDE.md`, memory, project
  instructions) goes into the prior-knowledge disclosure, with what it said about the feature.
- Test through the browser MCP (claude-in-chrome) as a human tester would: phone width and
  desktop width, keyboard use, text labels on statuses.
- Write the prior-knowledge disclosure before the first test case, an execution record per test
  case, a defect per FAIL, and finish with the report and its `## Data changes` section.
- Gray-Box only when the user names a defect id and authorizes it.
