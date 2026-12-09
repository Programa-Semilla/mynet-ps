#!/usr/bin/env bash
# Prueba de scripts/qa-release-gate.sh contra fixtures temporales (sin bats): cada caso arma un qa/ mínimo, ejecuta
# la compuerta con --root y comprueba el código de salida y, cuando falla, que nombra al infractor.
# Demuestra que la compuerta puede fallar (violación plantada) y que pasa con un qa/ limpio.
# Uso: bash scripts/tests/qa-release-gate.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
set -euo pipefail

gate="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/qa-release-gate.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0

# A fake `gh` that answers the two calls the gate makes: `repo view` (the repository) and `api --paginate repos/<r>/pulls…`.
# $GH_STUB_BRANCHES holds «number branch» lines; the stub builds the REST JSON (two pages when $GH_STUB_PAGES=2, the
# branches split between them, so pagination is exercised) and runs the script's own --jq filter with the real jq: the
# filter itself is under test. $GH_STUB_FAIL makes every call fail.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ -z "${GH_STUB_FAIL:-}" ] || { echo "gh: HTTP 502" >&2; exit 1; }
if [ "$1 $2" = "repo view" ]; then echo "o/r"; exit 0; fi
[ "$1" = api ] || exit 2
jq_filter=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[$i]}" = --jq ] && jq_filter="${args[$((i + 1))]}"; done
pages=${GH_STUB_PAGES:-1}
# Like the real gh: without --paginate only the first page comes back, so dropping the flag fails the two-page case.
has_paginate=0; for a in "$@"; do [ "$a" = --paginate ] && has_paginate=1; done
[ "$has_paginate" = 1 ] || pages_served=1
pages_served=${pages_served:-$pages}
mapfile -t lines < <(printf '%s\n' "${GH_STUB_BRANCHES:-}" | sed '/^$/d')
for ((p = 0; p < pages_served; p++)); do
  json="["; sep=""
  for ((i = 0; i < ${#lines[@]}; i++)); do
    [ $((i % pages)) = "$p" ] || continue
    read -r n b <<< "${lines[$i]}"
    json+="$sep{\"number\":$n,\"head\":{\"ref\":\"$b\"}}"; sep=","
  done
  json+="]"
  printf '%s' "$json" | jq -r "$jq_filter"
done
STUB
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"

header='| # | Feature | Status | Orchestrator notes |
|---|---|---|---|'

# fixture <name> <roadmap rows> : creates $work/<name>/qa with the roadmap table and a defects README
fixture() {
  local dir="$work/$1"
  mkdir -p "$dir/qa/defects"
  {
    printf '# Execution roadmap\n\n%s\n%s\n\n## Status legend\n\n' "$header" "$2"
    # A legend table naming the statuses must never count as roadmap rows.
    printf '| Status | Meaning |\n|---|---|\n| Not started | Registered, no pass yet. |\n| In progress | A pass is running. |\n'
  } > "$dir/qa/execution-roadmap.md"
  printf '# Defects\n\nseverity: Critical\nstatus: Open\n' > "$dir/qa/defects/README.md"
  printf '%s' "$dir"
}

# defect <dir> <file> <severity> <status> [jira_issue] [line-end] [key, default jira_issue]
defect() {
  local eol="${6:-}"
  {
    printf -- '---%s\n' "$eol"
    printf 'id: %s%s\n' "${2%.md}" "$eol"
    printf 'title: Something visible is wrong%s\n' "$eol"
    printf 'severity: %s%s\n' "$3" "$eol"
    printf 'priority: P2%s\n' "$eol"
    printf 'feature: 001-esqueleto-instrumentos%s\n' "$eol"
    printf '%s: %s%s\n' "${7:-jira_issue}" "${5:-}" "$eol"
    printf 'status: %s%s\n' "$4" "$eol"
    printf -- '---%s\n\n## Preconditions\n\nstatus: Fixed\n' "$eol"
  } > "$1/qa/defects/$2"
}

indent() { while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$1"; }

# expect <name> <dir> <exit code> [text the output must contain]
expect() {
  cases=$((cases + 1))
  local out code=0
  # shellcheck disable=SC2086 # GATE_ARGS is a flag word on purpose
  out="$(bash "$gate" --root "$2" ${GATE_ARGS:-} 2>&1)" || code=$?
  if [ "$code" != "$3" ]; then
    echo "FAIL $1: exit $code, expected $3"; indent "$out"; failures=$((failures + 1)); return
  fi
  if [ -n "${4:-}" ] && ! grep -qF -- "$4" <<< "$out"; then
    echo "FAIL $1: output lacks «$4»"; indent "$out"; failures=$((failures + 1)); return
  fi
  echo "ok   $1"
}

# --- Passing -----------------------------------------------------------------------------------------------------
d="$(fixture empty '| (none yet) | | | |')"
expect "sin filas (none yet) pasa con nota" "$d" 0 "no tiene filas todavía"

d="$(fixture clean '| 1 | 001-esqueleto-instrumentos | **Done — 20 cases, 18 PASS / 2 FAIL, 2 defects** | Report qa/reports/x.md \| Jira RS-10, RS-11 |
| — | 002-docs-only | Skipped (no observable behaviour) | |
| 3 | 003-algo | Blocked — the inbox was down | |')"
defect "$d" BUG-ESQ-001.md Medium Open '"RS-10"'
defect "$d" BUG-ESQ-002.md High Fixed '"RS-11"'
defect "$d" BUG-ESQ-003.md Critical NotADefect ''
defect "$d" BUG-ESQ-004.md Info Open ''
defect "$d" BUG-ESQ-005.md Low Open RS-12
defect "$d" BUG-ESQ-006.md Low InProgress '"https://github.com/o/r/issues/9"' '' github_issue
expect "limpio: Done/Skipped/Blocked, High Fixed, reflejados en Jira (con o sin comillas) o con github_issue heredado, Info sin bug" "$d" 0 "3 fila(s)"

# --- Failing (planted violations) --------------------------------------------------------------------------------
d="$(fixture not-started '| 1 | 001-esqueleto-instrumentos | Done — 0 defects | |
| 2 | 002-otra | Not started | |')"
expect "fila Not started falla" "$d" 1 "fila #2 (002-otra) con estado «Not started»"

d="$(fixture in-progress '| 1 | 001-esqueleto-instrumentos | **In progress** since 2026-11-11 | first pass \| running |')"
expect "fila In progress (en negrita, pipe escapado) falla" "$d" 1 "fila #1 (001-esqueleto-instrumentos) con estado «In progress since 2026-11-11»"

d="$(fixture lower '| 1 | 001-x | in progress | |')"
expect "estado en minúsculas falla" "$d" 1 "fila #1 (001-x)"

d="$(fixture high-open '| 1 | 001-x | Done — 1 defect | |')"
defect "$d" BUG-X-001.md High Open '"RS-5"'
expect "defecto High Open falla" "$d" 1 "defecto BUG-X-001 (qa/defects/BUG-X-001.md): High, Open"

d="$(fixture critical-quoted-crlf '| 1 | 001-x | Done — 1 defect | |')"
defect "$d" BUG-X-002.md '"critical"  # triage pending' "'InProgress'" "'RS-6'" $'\r'
expect "defecto Critical InProgress entre comillas, comentario y CRLF falla" "$d" 1 "defecto BUG-X-002"

d="$(fixture unmirrored '| 1 | 001-x | Done — 1 defect | |')"
defect "$d" BUG-X-003.md Low Open ''
expect "defecto abierto sin bug en Jira falla" "$d" 1 "sin bug en Jira (jira_issue vacío)"

# In YAML an unquoted «# RS-12» after a space is a comment, and «null» or «~» is no value: all read as empty.
d="$(fixture unquoted-issue '| 1 | 001-x | Done — 1 defect | |')"
defect "$d" BUG-X-004.md Medium Open '# RS-12'
defect "$d" BUG-X-005.md Low Open 'null'
defect "$d" BUG-X-006.md Low Open '~' '' github_issue
expect "jira_issue comentado (# RS-12) falla" "$d" 1 "defecto BUG-X-004"
expect "jira_issue null falla" "$d" 1 "defecto BUG-X-005"
expect "github_issue heredado ~ falla" "$d" 1 "defecto BUG-X-006"

d="$(fixture other-prefix '| 1 | 001-x | Done — 1 defect | |')"
defect "$d" ESQ-007.md High Open '"RS-7"'
expect "defecto con otro prefijo también cuenta" "$d" 1 "defecto ESQ-007"

d="$(fixture malformed '| 1 | 001-x | Done — 1 defect | |')"
printf '# BUG-X-009\n\nseverity: High\nstatus: Open\n' > "$d/qa/defects/BUG-X-009.md"
expect "defecto sin frontmatter falla cerrado" "$d" 1 "frontmatter sin severity o status"

d="$(fixture no-table '')"
sed -i '/^| # | Feature/,/^|---|---|---|---|$/d' "$d/qa/execution-roadmap.md"
expect "roadmap sin la tabla falla cerrado" "$d" 1 "no se encontró la tabla"

# --- QA work still in an open pull request (check 4) -------------------------------------------------------------
d="$(fixture open-prs '| 1 | 001-x | Done — 0 defects | |')"
GH_STUB_BRANCHES=$'41 qa/register-018-algo' expect "PR abierto qa/register-* falla aunque el roadmap esté limpio" "$d" 1 "#41 qa/register-018-algo"
GH_STUB_BRANCHES=$'42 qa/pass-018-algo-2026-12-09' expect "PR abierto qa/pass-* falla" "$d" 1 "#42 qa/pass-018-algo-2026-12-09"
GH_STUB_BRANCHES=$'43 qa/regression-pr9-2026-12-09' expect "PR abierto qa/regression-* falla" "$d" 1 "#43 qa/regression-pr9-2026-12-09"
GH_STUB_BRANCHES=$'44 feat/018-algo\n45 docs/qa-notes\n46 qa-register-x' expect "ramas parecidas pero no de QA no bloquean" "$d" 0
GH_STUB_PAGES=2 GH_STUB_BRANCHES=$'41 feat/a\n42 qa/register-018-algo' expect "paginado: un PR de QA en la segunda página también cuenta" "$d" 1 "#42 qa/register-018-algo"
GH_STUB_FAIL=1 expect "gh no responde: falla cerrado" "$d" 1 "no se pudo consultar los PR abiertos de QA"
GH_STUB_FAIL=1 GATE_ARGS=--no-open-prs expect "--no-open-prs omite la consulta aunque gh falle" "$d" 0
GH_STUB_BRANCHES=$'41 qa/register-018-algo' GATE_ARGS=--no-open-prs expect "--no-open-prs no mira los PR abiertos" "$d" 0

# --open-prs-only (pr-merge.sh, right before merging a release): only check 4, so a planted roadmap or defect violation
# (already judged by the release's CI) and even a missing roadmap do not matter.
d="$(fixture only-prs '| 1 | 001-x | Not started | |')"
GATE_ARGS=--open-prs-only expect "--open-prs-only ignora el roadmap (ya lo juzgó el CI)" "$d" 0 "ningún PR de QA"
GH_STUB_BRANCHES=$'41 qa/register-018-algo' GATE_ARGS=--open-prs-only expect "--open-prs-only falla con un PR de QA abierto" "$d" 1 "#41 qa/register-018-algo"
GH_STUB_FAIL=1 GATE_ARGS=--open-prs-only expect "--open-prs-only falla cerrado si gh no responde" "$d" 1 "no se pudo consultar"

mkdir -p "$work/missing/qa"
expect "sin qa/execution-roadmap.md sale con 2" "$work/missing" 2

echo "${cases} casos, ${failures} fallo(s)"
[ "$failures" -eq 0 ]
