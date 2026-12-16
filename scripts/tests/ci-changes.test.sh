#!/usr/bin/env bash
# Proves scripts/ci-changes.sh: each rule, the fail-open catch-all and the near misses (docs/ vs docsite/, apps/web vs
# apps/web-admin, docs/record vs docs/recordings, specs/012-launch-readiness vs other specs, CLAUDE.md vs CLAUDE.mdx).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-changes.sh"
fails=0

# expect <name> <expected areas, space-separated, or "-"> <path>…
expect() {
  local name="$1" want="$2"; shift 2
  local got
  got="$(printf '%s\n' "$@" | bash "$script" | sed -n 's/=true$//p' | tr '\n' ' ')"
  got="${got% }"; [ -n "$got" ] || got="-"
  if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name: expected «$want», got «$got»"; fails=$((fails + 1)); fi
}
ALL="typecheck lint unit component contract migrations build integration accessibility e2e scripts"
APP="typecheck lint unit component contract migrations build integration accessibility e2e"
WEB="typecheck lint unit component build accessibility e2e"

expect 'nothing changed: nothing' - ''
expect 'specs, brainstorm, docs/record, .specify, CLAUDE.md: nothing' - specs/020-x/spec.md brainstorm/a.md \
  docs/record/constitution-history.md .specify/memory/constitution.md CLAUDE.md qa/CLAUDE.md
expect 'docs/ (prettier-checked) and qa/: lint only' lint docs/governance/decisions.md qa/execution-roadmap.md
expect 'README.md: lint only' lint README.md
expect 'near miss: docsite/ is not docs/ (unknown: everything)' "$ALL" docsite/index.md
expect 'near miss: docs/recordings is not docs/record (lint, not nothing)' lint docs/recordings/a.md
expect 'near miss: CLAUDE.mdx is not CLAUDE.md' "$ALL" CLAUDE.mdx
expect 'walk-record audit inputs: build' build specs/012-launch-readiness/walk-record.md
expect 'any file of spec 012 (its captures too): build' build specs/012-launch-readiness/spec.md specs/012-launch-readiness/captures/d1.png
expect 'near miss: spec 0120: nothing' - specs/0120-launch-readiness/walk-record.md
expect 'apps/web: the web set' "$WEB" apps/web/src/main.tsx
expect 'apps/admin: the web set' "$WEB" apps/admin/src/main.tsx
expect 'near miss: apps/web-admin is not apps/web (app)' "$APP" apps/web-admin/src/x.ts
expect 'apps/api: every app job' "$APP" apps/api/src/app.ts
expect 'packages/: every app job' "$APP" packages/data/src/index.ts
expect 'contracts/: every app job' "$APP" contracts/openapi.json
expect 'e2e/: typecheck, lint, unit (mirror tests import e2e/support), accessibility, e2e' 'typecheck lint unit accessibility e2e' e2e/support/destinations.ts
expect 'deploy/: lint, unit, integration' 'lint unit integration' deploy/vm/README.md
expect 'shell scripts and their tests: scripts and lint' 'lint scripts' scripts/pr-merge.sh scripts/tests/x.test.sh scripts/lib/x.sh
expect 'node scripts: every app job' "$APP" scripts/asset-budget.mjs
expect 'scripts/local: every app job' "$APP" scripts/local/instance.mjs
expect '.githooks: scripts and lint' 'lint scripts' .githooks/pre-push
expect 'other workflows: scripts and lint' 'lint scripts' .github/workflows/jira-pr.yml
expect 'verify.yml: everything, and pipeline' "$ALL pipeline" .github/workflows/verify.yml
expect 'CI scripts: scripts, lint and pipeline' 'lint scripts pipeline' scripts/ci-verdict.sh scripts/lib/ci-ok-runs.sh scripts/lib/ci-nightly-runs.sh
expect 'near miss: scripts/cix.sh and a ci- test are not CI scripts' 'lint scripts' scripts/cix.sh scripts/tests/ci-verdict.test.sh
expect 'near miss: another workflow is not pipeline' 'lint scripts' .github/workflows/jira-pr.yml
expect 'skills and settings the script tests read: scripts and lint' 'lint scripts' .claude/skills/qa-watch-bugfix/scripts/poll-bugfix-pr.sh .claude/settings.json
expect '.specify extensions: scripts and lint' 'lint scripts' .specify/extensions.yml
expect '.claude rules: lint' lint .claude/rules/context7.md
expect 'GroundZero and assets: every app job' "$APP" GroundZero/prototype/a.png assets/brand/logo.png
expect 'root manifests: every app job' "$APP" pnpm-lock.yaml
expect 'unknown root file: everything' "$ALL" Dockerfile
expect 'a markdown inside apps/ follows apps/' "$WEB" apps/web/README.md
expect 'union: docs plus scripts' 'lint scripts' docs/a.md scripts/x.sh
expect 'CRLF input' 'lint scripts' $'scripts/x.sh\r'

got="$(bash "$script" --all | grep -c '=true$')"
[ "$got" = 11 ] && bash "$script" --all | grep -qx 'pipeline=false' && echo "ok   --all: eleven areas true, pipeline false" ||
  { echo "FAIL --all: $got"; fails=$((fails + 1)); }

[ "$fails" = 0 ] || { echo "ci-changes.test: $fails failed"; exit 1; }
echo "ci-changes.test: all passed"
