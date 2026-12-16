#!/usr/bin/env bash
# Prueba de scripts/qa-roadmap.sh contra roadmaps temporales: registro sobre la fila «(none yet)», registro tras la
# última fila con una tabla de leyenda debajo, idempotencia, Skipped, status (también desde stdin), notes, set-status que
# conserva las notas (con «\|» escapado), append-note y los errores sin tabla o sin fila.
# Uso: bash scripts/tests/qa-roadmap.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# Expected rows quote markdown backticks literally.
# shellcheck disable=SC2016
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/qa-roadmap.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0

# roadmap <name> <rows>: a roadmap with the campaign table, a legend TABLE and a closing paragraph
roadmap() {
  local f="$work/$1.md"
  {
    printf '# Execution roadmap\n\nIntro.\n\n| # | Feature | Status | Orchestrator notes |\n|---|---|---|---|\n%s\n\n' "$2"
    printf '## Status legend\n\n| Status | Meaning |\n|---|---|\n| Not started | Registered. |\n| In progress | Running. |\n\nRelease gate text.\n'
  } > "$f"
  printf '%s' "$f"
}

indent() { while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$1"; }
# expect <name> <actual> <expected>
expect() {
  cases=$((cases + 1))
  if [ "$2" = "$3" ]; then echo "ok   $1"; else
    echo "FAIL $1"; echo "  esperado:"; indent "$3"; echo "  obtenido:"; indent "$2"; failures=$((failures + 1))
  fi
}
table() { awk '/^\| # \| Feature/ { on = 1 } on && !/^\|/ { exit } on { print }' "$1"; }
legend() { sed -n '/^## Status legend/,$p' "$1"; }

# --- register -----------------------------------------------------------------------------------------------------
f="$(roadmap placeholder '| (none yet) | | | |')"
legend_before="$(legend "$f")"
expect "register sobre (none yet): imprime 1" "$(bash "$script" --file "$f" register 001-esqueleto-instrumentos)" "1"
expect "register sobre (none yet): sustituye la fila" "$(table "$f")" '| # | Feature | Status | Orchestrator notes |
|---|---|---|---|
| 1 | 001-esqueleto-instrumentos | Not started | |'
expect "register: la leyenda (otra tabla) intacta" "$(legend "$f")" "$legend_before"

f="$(roadmap append '| 1 | 001-a | **Done — 3 cases** | report x \| issues RS-1 |
| — | 002-docs | Skipped (no observable behaviour) | |
| 7 | 003-b | Blocked — inbox down | |')"
legend_before="$(legend "$f")"
expect "register tras la última fila: número = mayor + 1" "$(bash "$script" --file "$f" register 004-c)" "8"
expect "register tras la última fila: añadida al final de la tabla" "$(table "$f")" '| # | Feature | Status | Orchestrator notes |
|---|---|---|---|
| 1 | 001-a | **Done — 3 cases** | report x \| issues RS-1 |
| — | 002-docs | Skipped (no observable behaviour) | |
| 7 | 003-b | Blocked — inbox down | |
| 8 | 004-c | Not started | |'
expect "register tras la última fila: la leyenda intacta" "$(legend "$f")" "$legend_before"
before="$(cat "$f")"
expect "register de nuevo: imprime el número existente" "$(bash "$script" --file "$f" register 004-c 2>/dev/null)" "8"
expect "register de nuevo: sin cambios" "$(cat "$f")" "$before"
expect "register --skipped: número —" "$(bash "$script" --file "$f" register 005-docs --skipped 'no observable behaviour')" "—"
expect "register --skipped: fila Skipped" "$(table "$f" | tail -1)" '| — | 005-docs | Skipped (no observable behaviour) | |'
expect "register de un prefijo numérico no confunde filas" "$(bash "$script" --file "$f" register 004-c-bis)" "9"

f="$(roadmap empty-table '')"
sed -i '/^$/{N;/^\n$/d}' "$f"
expect "register en una tabla sin filas" "$(bash "$script" --file "$f" register 001-a)" "1"
expect "register en una tabla sin filas: tras el separador" "$(table "$f")" '| # | Feature | Status | Orchestrator notes |
|---|---|---|---|
| 1 | 001-a | Not started | |'

# --- status ---------------------------------------------------------------------------------------------------------
f="$(roadmap status '| 1 | 001-a | **In progress** | n |
| 2 | 001-a-b | Not started | |')"
expect "status sin negritas" "$(bash "$script" --file "$f" status 001-a)" "In progress"
expect "status de la fila exacta (no el prefijo)" "$(bash "$script" --file "$f" status 001-a-b)" "Not started"
expect "status desde stdin (--file -)" "$(bash "$script" --file - status 001-a-b < "$f")" "Not started"
code=0; bash "$script" --file "$f" status 999-x 2>/dev/null || code=$?
expect "status de una fila inexistente sale 1" "$code" "1"
f="$(roadmap notes '| 1 | 001-a | Done | Supersedes 000 \| see PR #3 |
| 2 | 001-a-b | Not started | |')"
expect "notes de la fila (con | sin escapar)" "$(bash "$script" --file "$f" notes 001-a)" "Supersedes 000 | see PR #3"
expect "notes vacías" "$(bash "$script" --file "$f" notes 001-a-b)" ""
code=0; bash "$script" --file "$f" notes 999-x 2>/dev/null || code=$?
expect "notes de una fila inexistente sale 1" "$code" "1"

# --- set-status / append-note ---------------------------------------------------------------------------------------
f="$(roadmap set '| 1 | 001-a | Not started | Supersedes 000 \| see PR #3 |
| 2 | 002-b | Not started | |')"
bash "$script" --file "$f" set-status 001-a "In progress" --note 'First pass dispatched 2026-11-11 on `qa/pass-001-a-2026-11-11`.'
expect "set-status conserva las notas (con \\|) y añade la nota" "$(table "$f" | sed -n 3p)" \
  '| 1 | 001-a | In progress | Supersedes 000 \| see PR #3 First pass dispatched 2026-11-11 on `qa/pass-001-a-2026-11-11`. |'
expect "set-status no toca otras filas" "$(table "$f" | sed -n 4p)" '| 2 | 002-b | Not started | |'
bash "$script" --file "$f" set-status 002-b "Done — 1 defect"
expect "set-status sin nota deja las notas vacías" "$(table "$f" | sed -n 4p)" '| 2 | 002-b | Done — 1 defect | |'
bash "$script" --file "$f" append-note 002-b 'Jira RS-12 | RS-13.'
expect "append-note escapa | y conserva el estado" "$(table "$f" | sed -n 4p)" '| 2 | 002-b | Done — 1 defect | Jira RS-12 \| RS-13. |'
expect "set-status: el roadmap sigue siendo legible por status" "$(bash "$script" --file "$f" status 001-a)" "In progress"
code=0; bash "$script" --file "$f" set-status 999-x Done 2>/dev/null || code=$?
expect "set-status de una fila inexistente sale 1" "$code" "1"

printf '# Roadmap\n\nNo table here.\n' > "$work/notable.md"
code=0; bash "$script" --file "$work/notable.md" register 001-a 2>/dev/null || code=$?
expect "register sin la tabla sale 1" "$code" "1"
expect "register sin la tabla no cambia el archivo" "$(cat "$work/notable.md")" "$(printf '# Roadmap\n\nNo table here.')"

code=0; bash "$script" register 2>/dev/null || code=$?
expect "sin slug sale 2" "$code" "2"

echo "${cases} casos, ${failures} fallo(s)"
[ "$failures" -eq 0 ]
