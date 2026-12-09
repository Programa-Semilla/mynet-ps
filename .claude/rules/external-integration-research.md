## Researching external tools and APIs before integrating them (all projects)

Before designing or delegating an integration with an external tool, service or library (mail capture,
auth provider, queue, SDK, container image, CLI), **research its behaviour at the edges, not only what it
can do**. Reading "it supports X" is not enough: the rework comes from semantics nobody asked about.

**Why:** in another project's walking skeleton, Mailpit's `to:` search was chosen after a context7 query. The returned
source showed a SQL `LIKE '%…%'` (substring match), but it was summarized as "searches by recipient".
The implementation agent's stub matched exactly, and the integration test used non-overlapping addresses,
so `ana@x.test` also matched `banana@x.test` until an independent review caught it, costing a rework cycle.

How to apply:

- **Ask semantics, not features** (context7 / vendor docs): how filters and searches match (exact vs
  substring vs prefix, case, whitespace), ordering and tie-breaking, pagination and size limits, defaults,
  timeouts, idempotency, error shapes, what is deleted or cleared by a bulk call. Read any source or schema
  snippet the docs return; do not paraphrase past it.
- **Write an `external-facts.md`** (scratchpad or the feature's brief folder) with the verified semantics and
  their source URLs, and have every implementation and review agent read it first. Do not tell an agent only
  "use context7 for current facts": name the semantics to check.
- **Spike first** for anything non-trivial: ten minutes against the real service with edge inputs
  (near-miss data, same-timestamp items, empty and huge inputs) before the design is fixed. Runtime-only
  failures (a framework rewriting a Request, a Docker context dropping files) are found by running the real
  thing, not by reading docs.
- **Test doubles must be at least as permissive as the real system.** A stub stricter than the real one (exact
  match where the service does substring) hides bugs. Prefer the real service in a container for integration
  tests, and include at least one near-miss case: overlapping identifiers, mixed case, ties in ordering.
- **Review lens:** add "does the code or its tests rely on behaviour the docs don't state?" to the
  correctness and test-quality review prompts for any change that touches an external system.
- Pin image and package versions, and record the pin and why; check the changelog between the pinned and
  latest version for behaviour changes in the areas you rely on.
