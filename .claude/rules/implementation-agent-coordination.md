## Coordinating implementation subagents (all projects)

Before delegating any implementation (`/speckit-implement`, ship pipelines, plan execution, or any
multi-task build), **first size the work** — count the tasks, their phases/stories, how many touch the
same files, and how much test output each produces — **then design the coordination**. Never hand a
large task list (roughly > 10–15 tasks, or several stories, or heavy E2E) to one long-running agent:
its context fills with file reads and test logs, auto-summarization drops the details later tasks depend
on, and drift follows.

**Why:** the user caught a 50-task implementation handed to a single agent with only the review
checkpoints isolated; context protection matters as much for the implementer as for reviewers.

How to apply:

- Split into one fresh agent per phase / user story (smaller slices if a phase is big). Run them
  sequentially when they share files; parallel only when truly independent.
- Write one shared brief file (scratchpad) every phase agent reads first: read order, repo rules,
  context-hygiene rules, return format — so prompts stay short and consistent.
- Carry state between agents in a short committed handoff file (built names, decisions, gotchas,
  test results with attribution), plus tasks.md checkboxes and commits — not in the orchestrator's head.
- Each agent filters build/test output (`grep` for failures/summary; full log to a file), reads only the
  sections its tasks cite, and delegates broad searches to an Explore agent.
- Each agent commits/pushes at its phase end and returns a ≤ 15-line summary; the orchestrator keeps
  only those summaries.
- Run review/correctness checkpoints as separate fresh agents from the orchestrator between phases,
  not nested inside the implementer.
- Before stopping or replacing a running agent, check what it has actually done (git status, tasks
  marked) instead of assuming — and save its work first.
