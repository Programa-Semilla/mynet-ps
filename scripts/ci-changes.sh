#!/usr/bin/env bash
# Classifies changed paths (stdin, one per line) into the jobs of .github/workflows/verify.yml they can affect, so a run
# only executes the checks its files need (constitution 8.0.0, VII.1). Ported from mentoory's scripts/ci-changes.sh and
# adapted to this workspace: every job here is workspace-wide (`pnpm -r typecheck`, `eslint .`, `prettier --check .`,
# one vitest project per layer), so the areas are coarse and name JOBS, not packages.
# Prints one `<area>=true|false` line per job, ready for $GITHUB_OUTPUT:
#   typecheck lint unit component contract migrations build integration accessibility e2e scripts
# and then `pipeline=true|false`: the CI definition itself changed (verify.yml, scripts/ci-*.sh,
# scripts/lib/ci-ok-runs.sh, scripts/lib/ci-nightly-runs.sh). Not a job: it makes a pull request also run test-e2e, so a broken e2e job is seen on the PR
# and not first on main (scripts/ci-verdict.sh). `--all` leaves it false (it means "every check", not "CI changed").
# These are AREAS (what the files can affect). Whether a job then runs on this event (integration/accessibility never on
# a PR, e2e only on the nightly, a release, a manual run or a PR with pipeline=true) is decided by scripts/ci-verdict.sh
# --plan, the one table.
#
# Rules, first match wins (a test that starts reading another non-code file adds it here, ABOVE the catch-alls):
#   all         .github/workflows/verify.yml (CI itself changed: also pipeline), and anything not listed below (fail
#               open: an unknown path never skips a check).
#   build       specs/012-launch-readiness/ (all of it: scripts/walk-record-audit.mjs in the build job reads
#               quickstart.md and walk-record.md and checks that every capture they name exists in captures/).
#   scripts     .claude/skills/, .claude/settings.json, .specify/extensions/, .specify/extensions.yml, .specify/scripts/:
#               read by script tests (poll-bugfix-pr, register-project-hooks), plus lint (prettier checks .claude/).
#   none        specs/, brainstorm/, docs/record/, .specify/ (rest), any CLAUDE.md: no check reads them and prettier
#               ignores them (.prettierignore).
#   deploy      deploy/: lint (shellcheck of deploy/), unit (deployment-config, deploy-guards, seed-target-guard,
#               mail-sink-production read deploy/vm/) and integration (security-headers reads deploy/vm/deploy.sh).
#   scripts     scripts/*.sh, scripts/lib/, scripts/tests/, .githooks/, .github/ (other workflows): test-scripts and lint
#               (shellcheck of .githooks/, prettier of yaml/json/md fixtures). scripts/ci-*.sh and
#               scripts/lib/ci-ok-runs.sh and scripts/lib/ci-nightly-runs.sh also set pipeline.
#   app         apps/api/, packages/, contracts/, GroundZero/ (seed and unit read the prototype), assets/ (brand
#               pipelines), scripts/*.mjs and scripts/local/ (unit runs scripts/**/*.test.mjs, build runs the audits),
#               root manifests and configs: every job except test-scripts.
#   web         apps/web/, apps/admin/: typecheck, lint, unit, component, build, accessibility, e2e (no contract,
#               migrations or integration: the API, its contract and its database are untouched).
#   e2e         e2e/: typecheck, lint, unit (apps/web/tests/unit/navigation-mirror.test.ts and
#               apps/admin/tests/unit/admin-destinations-mirror.test.ts import e2e/support/destinations), accessibility, e2e.
#   lint        docs/ (rest), qa/, README.md, .claude/ (rest): prettier --check reads them.
# `--all` prints every area as true without reading stdin.
set -euo pipefail

typecheck=false lint=false unit=false component=false contract=false migrations=false build=false
integration=false accessibility=false e2e=false scripts=false pipeline=false
app() { typecheck=true lint=true unit=true component=true contract=true migrations=true build=true
  integration=true accessibility=true e2e=true; }
all() { app; scripts=true; }

if [ "${1:-}" = "--all" ]; then
  all
else
  while IFS= read -r path || [ -n "$path" ]; do
    path="${path%$'\r'}"
    [ -n "$path" ] || continue
    case "$path" in
      .github/workflows/verify.yml) all; pipeline=true ;;
      specs/012-launch-readiness/*) build=true ;;
      .claude/skills/* | .claude/settings.json | .specify/extensions/* | .specify/extensions.yml | .specify/scripts/*)
        scripts=true lint=true ;;
      specs/* | brainstorm/* | docs/record/* | .specify/* | CLAUDE.md | */CLAUDE.md) ;;
      deploy/*) lint=true unit=true integration=true ;;
      scripts/*.mjs | scripts/local/*) app ;;
      scripts/ci-*.sh | scripts/lib/ci-ok-runs.sh | scripts/lib/ci-nightly-runs.sh) scripts=true lint=true pipeline=true ;;
      scripts/* | .githooks/* | .github/*) scripts=true lint=true ;;
      apps/web/* | apps/admin/*)
        typecheck=true lint=true unit=true component=true build=true accessibility=true e2e=true ;;
      e2e/*) typecheck=true lint=true unit=true accessibility=true e2e=true ;;
      apps/* | packages/* | contracts/* | GroundZero/* | assets/*) app ;;
      package.json | pnpm-lock.yaml | pnpm-workspace.yaml | .npmrc | tsconfig*.json | eslint.config.js \
        | vitest.config.ts | playwright.config.ts | .prettierrc.json | .prettierignore | .env.example \
        | .dockerignore | .gitignore) app ;;
      docs/* | qa/* | README.md | .claude/*) lint=true ;;
      *) all ;;
    esac
  done
fi

echo "typecheck=$typecheck"
echo "lint=$lint"
echo "unit=$unit"
echo "component=$component"
echo "contract=$contract"
echo "migrations=$migrations"
echo "build=$build"
echo "integration=$integration"
echo "accessibility=$accessibility"
echo "e2e=$e2e"
echo "scripts=$scripts"
echo "pipeline=$pipeline"
