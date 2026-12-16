# Regression-sweep guide (orchestrator-facing)

For a feature that already has a Done row in `qa/execution-roadmap.md`. For a first pass, ignore
this file.

**Deep sweep**: fresh, newly designed test cases plus full disclosure, summary and report. Use it
for a feature's first pass, a major reshipping, or a periodic full audit.

**Smoke sweep**: 5 to 8 highest-signal existing cases per feature, reused, not re-authored. Use it
for routine regression, confirming a fix did not break something else, or a light health check.

## Reuse existing cases

1. Read the feature's roadmap row for its prior result and defects.
2. Read `qa/test-cases/<feature>/*.md`. For a smoke sweep pick the cases that most directly
   exercise the core acceptance criteria and the cases tied to defects being re-tested.
3. Execute each one live in the browser.
4. Write a NEW record under `qa/executions/<TEST-ID>/<timestamp>.md`; never overwrite a prior one.

## Compare against the case's OWN prior verdict

- **Still PASS**: nothing beyond the new execution record.
- **New FAIL on a case that passed**: a genuine regression. File a new defect now.
- **Still FAIL**: if the defect is filed, do not re-file; note in the record that it is still open.
- **New PASS on a case that failed**: if the defect is `Fixed`, append a dated regression-pass
  note under its `## Resolution`. If it was not marked fixed, flag it for investigation instead
  of treating it as good news.

Start each pass from a clean instance (restart the target) and record its start time.
