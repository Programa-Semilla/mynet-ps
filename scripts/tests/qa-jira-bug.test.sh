#!/usr/bin/env bash
# Prueba de scripts/qa-jira-bug.sh sin red: fixtures temporales (qa/config/target.yml y un defecto) y un `curl` falso
# en el PATH que responde como Jira (búsqueda, createmeta, creación, estado, transiciones, comentario) y registra cada
# llamada. Cubre el payload (--dry-run), la versión del producto, Info, credenciales (entorno antes que archivo;
# ausentes → aviso, sale 0 y no toca el defecto), la creación con la escritura de `jira_issue`, la reutilización por
# prefijo exacto (con un casi-igual BUG-X-0010), la idempotencia sin red, --transition Done|"In Progress" --comment
# (id de la transición por nombre exacto, comentario ADF, sin credenciales se omite) y que el token no se imprime.
# Uso: bash scripts/tests/qa-jira-bug.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# The conditions passed to check/checkjq are single-quoted on purpose (check evaluates them later), and the
# variables they read ($code, $out, $err, $before) are therefore only used inside those strings.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/qa-jira-bug.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0
TOKEN="tok-SECRETO-no-imprimir-123"

# --- curl falso ---------------------------------------------------------------------------------------------------
mkdir -p "$work/bin" "$work/stub"
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl: answers from $STUB_DIR by URL and logs «METHOD URL» to $STUB_DIR/calls.
out=""; method="GET"; data=""; url=""; cfg=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -K) cfg="$2"; shift 2 ;;
    --data-binary) data="${2#@}"; shift 2 ;;
    -w | -H) shift 2 ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s %s\n' "$method" "$url" >> "$STUB_DIR/calls"
grep -q '^header = "Authorization: Basic ' "$cfg" || { echo "stub: sin cabecera de autorización" >&2; exit 7; }
cp "$cfg" "$STUB_DIR/auth.seen"
code=200
case "$method $url" in
  "GET "*/rest/api/3/search/jql*) cp "$STUB_DIR/search.json" "$out" ;;
  "GET "*/createmeta/*) cp "$STUB_DIR/createmeta.json" "$out" ;;
  "POST "*/rest/api/3/issue) cp "$data" "$STUB_DIR/posted.json"; cp "$STUB_DIR/create.json" "$out"; code="$(cat "$STUB_DIR/create.code")" ;;
  "GET "*/rest/api/3/issue/*/transitions) cp "$STUB_DIR/transitions.json" "$out" ;;
  "POST "*/rest/api/3/issue/*/transitions) cp "$data" "$STUB_DIR/transition.json"; : > "$out"; code=204 ;;
  "POST "*/rest/api/3/issue/*/comment) cp "$data" "$STUB_DIR/comment.json"; echo '{"id":"9001"}' > "$out"; code=201 ;;
  "GET "*/rest/api/3/issue/*) cp "$STUB_DIR/issue.json" "$out" ;;
  *) echo '{"errorMessages":["stub: ruta inesperada"]}' > "$out"; code=404 ;;
esac
printf '%s' "$code"
STUB
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH" STUB_DIR="$work/stub"
# Hermetic: credentials in the caller's environment (a developer shell, CI) must not leak into the cases.
unset JIRA_BASE_URL JIRA_EMAIL JIRA_API_TOKEN
printf 'JIRA_BASE_URL=https://example.atlassian.net\nJIRA_EMAIL=qa@example.test\nJIRA_API_TOKEN=%s\n' "$TOKEN" > "$work/jira.env"
export QA_JIRA_ENV_FILE="$work/jira.env"

stub_reset() { # <search issues JSON array> [<createmeta has priority: 0|1>] [<create code>]
  rm -f "$STUB_DIR/calls" "$STUB_DIR/posted.json" "$STUB_DIR/transition.json" "$STUB_DIR/comment.json"
  printf '{"issues":%s,"isLast":true}' "$1" > "$STUB_DIR/search.json"
  if [ "${2:-0}" = 1 ]; then
    echo '{"fields":[{"fieldId":"summary"},{"fieldId":"priority"},{"fieldId":"customfield_10044"},{"fieldId":"customfield_10045"}]}'
  else
    echo '{"fields":[{"fieldId":"summary"},{"fieldId":"customfield_10044"},{"fieldId":"customfield_10045"}]}'
  fi > "$STUB_DIR/createmeta.json"
  printf '%s' "${3:-201}" > "$STUB_DIR/create.code"
  if [ "${3:-201}" = 201 ]; then echo '{"id":"10500","key":"RS-123","self":"x"}'; else echo '{"errorMessages":[],"errors":{"customfield_10044":"Opción no válida"}}'; fi > "$STUB_DIR/create.json"
  # Near-miss transition names: only the exact «Done» / «In Progress» target counts.
  echo '{"transitions":[{"id":"11","name":"Reabrir","to":{"name":"In Progress (bloqueado)"}},{"id":"21","name":"Empezar","to":{"name":"In Progress"}},{"id":"31","name":"Archivar","to":{"name":"Done (archivado)"}},{"id":"41","name":"Terminar","to":{"name":"Done"}}]}' > "$STUB_DIR/transitions.json"
  printf '{"key":"RS-77","fields":{"status":{"name":"%s"}}}' "${4:-In Review}" > "$STUB_DIR/issue.json"
}
calls() { if [ -f "$STUB_DIR/calls" ]; then cat "$STUB_DIR/calls"; fi; }

# --- Fixtures -----------------------------------------------------------------------------------------------------
# repo <name> [<environment line>] [<jira_issue line or "-" to omit it>] [<severity>] [<eol>]: a qa/ tree with one defect
repo() {
  local dir="$work/$1" env="${2-environment: 'http://localhost:5180, pnpm qa:up 2026-11-11 10:00Z, commit under test 7059501, ephemeral'}"
  local jira="${3-jira_issue: }" sev="${4:-High}" eol="${5:-}"
  mkdir -p "$dir/qa/config" "$dir/qa/defects" "$dir/qa/executions/TC-ESQ-007"
  printf "target:\n  url: http://localhost:5180\n  product_version_base: '0.1.0-dev'   # base\n" > "$dir/qa/config/target.yml"
  {
    printf -- '---\n'
    printf 'id: BUG-X-001\n'
    printf 'title: El botón «Guardar» no guarda el nombre\n'
    printf 'severity: %s\n' "$sev"
    printf 'priority: P2\n'
    printf 'feature: 001-esqueleto-instrumentos\n'
    printf 'related_test_case: TC-ESQ-007\n'
    [ -z "$env" ] || printf '%s\n' "$env"
    printf 'reproducibility: Always\n'
    [ "$jira" = "-" ] || printf '%s\n' "$jira"
    printf 'status: Open\n'
    printf -- '---\n\n# BUG-X-001\n\n## Preconditions\n\nUna organización con un administrador.\n\n'
    printf '## Steps to Reproduce\n\n1. Abrir «Cuentas».\n2. Cambiar el nombre y pulsar «Guardar».\n\n'
    printf '## Expected Result\n\nEl nombre nuevo queda guardado (FR-012).\n\n## Actual Result\n\nAparece «Error inesperado».\nEl nombre no cambia.\n\n'
    printf '## Reproducibility\n\nAlways.\n\n## Impact\n\nNadie puede renombrar.\n\n'
    printf '## Evidence\n\n- qa/evidence/001-esqueleto-instrumentos/bug-x-001.png\n- qa/executions/TC-ESQ-007/20261111-1000Z.md\n\n## Notes\n\nNinguna.\n'
  } | sed "s/\$/$eol/" > "$dir/qa/defects/BUG-X-001.md"
  printf '# TC-ESQ-007\n\nApp start 10:00Z, commit under test: abcdef0123456789\n' > "$dir/qa/executions/TC-ESQ-007/20261111-1000Z.md"
  printf '%s' "$dir"
}

indent() { while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$1"; }
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1: $2"; [ -z "${3:-}" ] || indent "$3"; failures=$((failures + 1)); }

# run <args…>: sets $out (stdout), $err (stderr), $code
run() {
  code=0
  out="$(bash "$script" "$@" 2> "$work/stderr")" || code=$?
  err="$(cat "$work/stderr")"
  case "$out$err" in *"$TOKEN"*) fail "token" "el token apareció en la salida" "$out$err" ;; esac
}
# check <name> <condition>: evaluates the condition (shell code, single-quoted at the call) and records the result
check() {
  cases=$((cases + 1))
  if eval "$2"; then ok "$1"; else fail "$1" "no se cumple: $2" "out: $out
err: $err
calls: $(calls)"; fi
}
# checkjq <name> <jq filter>: the filter must be true on the dry-run payload ($out)
checkjq() { check "$1" "jq -e '$2' <<< \"\$out\" >/dev/null 2>&1"; }

# --- Dry run: payload --------------------------------------------------------------------------------------------
d="$(repo dry)"
before="$(cat "$d/qa/defects/BUG-X-001.md")"
stub_reset '[]'
run "$d/qa/defects/BUG-X-001.md" --dry-run --branch qa/pass-x
check "dry-run sale con 0" '[ "$code" = 0 ]'
check "dry-run no llama a la red" '[ -z "$(calls)" ]'
check "dry-run no toca el defecto" '[ "$before" = "$(cat "$d/qa/defects/BUG-X-001.md")" ]'
checkjq "summary «<ID>: <title>»" '.fields.summary == "BUG-X-001: El botón «Guardar» no guarda el nombre"'
checkjq "proyecto RS y tipo Bug 10010 sin padre" '.fields.project.key == "RS" and .fields.issuetype.id == "10010" and (.fields | has("parent") | not)'
checkjq "Product «MyNet»" '.fields.customfield_10044 == {"value": "MyNet"}'
checkjq "Product Version base+sha del frontmatter" '.fields.customfield_10045 == "0.1.0-dev+7059501"'
checkjq "High → prioridad High" '.fields.priority.name == "High"'
checkjq "etiquetas qa-blackbox, el slug y mynet" '.fields.labels == ["qa-blackbox", "001-esqueleto-instrumentos", "mynet"]'
checkjq "descripción ADF válida (doc v1)" '.fields.description.type == "doc" and .fields.description.version == 1'
checkjq "descripción: pasos como lista ordenada" '[.. | objects | select(.type == "orderedList") | .. | .text? // empty] | index("Cambiar el nombre y pulsar «Guardar».")'
checkjq "descripción: esperado, obtenido y evidencias" '[.. | .text? // empty] as $t | ($t | index("El nombre nuevo queda guardado (FR-012).")) and ($t | index("Aparece «Error inesperado».")) and ($t | index("qa/evidence/001-esqueleto-instrumentos/bug-x-001.png"))'
checkjq "descripción: severidad, ruta y rama del defecto" '[.. | .text? // empty] as $t | ($t | index("High")) and ($t | index("qa/defects/BUG-X-001.md")) and ($t | index("qa/pass-x"))'
checkjq "descripción: sin nodos de texto vacíos" '[.. | objects | select(.type == "text") | select(.text == "")] | length == 0'

stub_reset '[]'
run "$d/qa/defects/BUG-X-001.md" --dry-run --commit 0123456789ABCDEF0123456789abcdef01234567
checkjq "--commit manda y se acorta a 7" '.fields.customfield_10045 == "0.1.0-dev+0123456"'

d="$(repo from-record "environment: 'http://localhost:5180, ephemeral'" '' Critical)"
run "$d/qa/defects/BUG-X-001.md" --dry-run
checkjq "sin commit en el frontmatter: lo toma del registro citado" '.fields.customfield_10045 == "0.1.0-dev+abcdef0"'
checkjq "Critical → Highest" '.fields.priority.name == "Highest"'

d="$(repo no-commit "environment: 'http://localhost:5180'")"
rm -r "$d/qa/executions"
run "$d/qa/defects/BUG-X-001.md" --dry-run
check "sin commit en ningún sitio falla y pide --commit" '[ "$code" = 1 ] && [ -n "$(grep -F -- '\''--commit'\'' <<< "$err")" ]'

d="$(repo info '' '' Info)"
stub_reset '[]'
run "$d/qa/defects/BUG-X-001.md"
check "Info no se refleja (sale 0, sin salida ni red)" '[ "$code" = 0 ] && [ -z "$out" ] && [ -z "$(calls)" ]'

# --- Credenciales ---------------------------------------------------------------------------------------------------
d="$(repo noenv)"
stub_reset '[]'
before="$(cat "$d/qa/defects/BUG-X-001.md")"
code=0; out="$(QA_JIRA_ENV_FILE="$work/no-existe.env" bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?; err="$(cat "$work/stderr")"
check "sin credenciales: avisa, sale 0, sin red ni salida" '[ "$code" = 0 ] && [ -z "$out" ] && [ -z "$(calls)" ] && [ "$err" = "Jira: sin credenciales; defecto no reflejado (BUG-X-001)" ]'
check "sin credenciales: el defecto no cambia" '[ "$before" = "$(cat "$d/qa/defects/BUG-X-001.md")" ]'

printf 'JIRA_BASE_URL=https://example.atlassian.net\nJIRA_EMAIL=qa@example.test\n' > "$work/partial.env"
code=0; out="$(QA_JIRA_ENV_FILE="$work/partial.env" bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?; err="$(cat "$work/stderr")"
check "archivo sin token: el mismo aviso, sale 0, sin red" '[ "$code" = 0 ] && [ -z "$(calls)" ] && [ "$err" = "Jira: sin credenciales; defecto no reflejado (BUG-X-001)" ]'

d="$(repo fromenv)"
stub_reset '[]'
code=0
out="$(JIRA_BASE_URL=https://entorno.atlassian.net JIRA_EMAIL=qa@example.test JIRA_API_TOKEN="$TOKEN" QA_JIRA_ENV_FILE="$work/no-existe.env" \
  bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?; err="$(cat "$work/stderr")"
case "$out$err" in *"$TOKEN"*) fail "token" "el token apareció en la salida" "$out$err" ;; esac
check "credenciales del entorno sin archivo: crea" '[ "$code" = 0 ] && [ "$out" = "RS-123 https://entorno.atlassian.net/browse/RS-123" ]'

d="$(repo envfirst)"
stub_reset '[]'
code=0
out="$(JIRA_BASE_URL=https://entorno.atlassian.net JIRA_EMAIL=qa@example.test JIRA_API_TOKEN="$TOKEN" \
  bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?; err="$(cat "$work/stderr")"
check "el entorno manda sobre el archivo" '[ "$code" = 0 ] && grep -q "^GET https://entorno.atlassian.net/" "$STUB_DIR/calls" && ! grep -q "example.atlassian.net" "$STUB_DIR/calls"'

# --- Creación ------------------------------------------------------------------------------------------------------
d="$(repo create)"
cp "$d/qa/defects/BUG-X-001.md" "$work/create-before.md"
stub_reset '[{"key":"RS-50","fields":{"summary":"BUG-X-0010: otro defecto"}},{"key":"RS-51","fields":{"summary":"Ver BUG-X-001: duplicado citado"}}]'
run "$d/qa/defects/BUG-X-001.md" --branch qa/pass-x
check "crea: imprime solo «clave url»" '[ "$code" = 0 ] && [ "$out" = "RS-123 https://example.atlassian.net/browse/RS-123" ]'
check "crea: busca, lee createmeta y crea (3 llamadas)" '[ "$(calls | awk '\''{print $1}'\'' | tr '\''\n'\'' '\'' '\'')" = "GET GET POST " ]'
check 'crea: JQL summary ~ "<ID>" en RS' 'grep -qF "project%20%3D%20RS%20AND%20summary%20~%20%22BUG-X-001%22" "$STUB_DIR/calls"'
check "crea: el casi-igual BUG-X-0010 y la cita no cuentan" '[ -f "$STUB_DIR/posted.json" ]'
check "crea: sin Priority en la pantalla, no la envía y avisa" '[ -n "$(grep -F '\''Priority'\'' <<< "$err")" ] && [ "$(jq -r '\''.fields | has("priority")'\'' "$STUB_DIR/posted.json")" = false ]'
check "crea: el resto del payload intacto" '[ "$(jq -r '\''.fields.customfield_10045'\'' "$STUB_DIR/posted.json")" = "0.1.0-dev+7059501" ]'
check "crea: jira_issue entre comillas en el frontmatter" 'grep -qx '\''jira_issue: "RS-123"'\'' "$d/qa/defects/BUG-X-001.md"'
check "crea: solo cambia esa línea" '[ "$(diff "$work/create-before.md" "$d/qa/defects/BUG-X-001.md" | grep -c "^[<>]")" = 2 ]'
check "crea: el token no se escribe en el defecto" '[ -z "$(grep -F "$TOKEN" "$d/qa/defects/BUG-X-001.md")" ]'

d="$(repo create-prio)"
stub_reset '[]' 1
run "$d/qa/defects/BUG-X-001.md"
check "crea: con Priority en la pantalla, la envía" '[ "$(jq -r '\''.fields.priority.name'\'' "$STUB_DIR/posted.json")" = High ]'

d="$(repo insert-key '' '-' Medium $'\r')"
stub_reset '[]'
run "$d/qa/defects/BUG-X-001.md"
check "sin campo jira_issue (CRLF): lo añade antes del cierre con CRLF" '[ "$(awk '\''NR > 1 && /^---/ { print prev; exit } { prev = $0 }'\'' "$d/qa/defects/BUG-X-001.md")" = $'\''jira_issue: "RS-123"\r'\'' ]'

d="$(repo rejected)"
before="$(cat "$d/qa/defects/BUG-X-001.md")"
stub_reset '[]' 0 400
run "$d/qa/defects/BUG-X-001.md"
check "Jira rechaza: sale 1 con su error y no toca el defecto" '[ "$code" = 1 ] && [ -n "$(grep -F '\''Opción no válida'\'' <<< "$err")" ] && [ "$before" = "$(cat "$d/qa/defects/BUG-X-001.md")" ]'

# --- Idempotencia ---------------------------------------------------------------------------------------------------
d="$(repo reuse)"
# Default labels are those of a bug mirrored before the «mynet» label existed: it must still be reused.
bug_hit() { # <key> <summary> [<product>] [<issuetype id>] [<labels JSON>]: a search hit with the fields the match reads
  jq -nc --arg k "$1" --arg s "$2" --arg p "${3:-MyNet}" --arg t "${4:-10010}" --argjson l "${5:-[\"qa-blackbox\",\"007-x\"]}" \
    '{key: $k, fields: {summary: $s, issuetype: {id: $t}, labels: $l, customfield_10044: {value: $p}}}'
}
summary1="BUG-X-001: El botón «Guardar» no guarda el nombre"
stub_reset "[$(bug_hit RS-50 "BUG-X-0010: otro"),$(bug_hit RS-77 "$summary1")]"
run "$d/qa/defects/BUG-X-001.md"
check "reutiliza el bug con el prefijo exacto, sin crear" '[ "$out" = "RS-77 https://example.atlassian.net/browse/RS-77" ] && [ ! -f "$STUB_DIR/posted.json" ]'
check "reutiliza: escribe RS-77" 'grep -qx '\''jira_issue: "RS-77"'\'' "$d/qa/defects/BUG-X-001.md"'
check "reutiliza: la búsqueda se limita a Bugs de QA (tipo y etiqueta en el JQL)" 'grep -qF "issuetype%20%3D%2010010%20AND%20labels%20%3D%20%22qa-blackbox%22" "$STUB_DIR/calls"'

# Pre-push Codex P2: the same «<ID>: » summary in another product, another issue type or without the qa-blackbox label
# is not reused (its key would be transitioned to Done later); a missing «mynet» label does not matter (older bugs).
reused="$d"; d="$(repo foreign)"
stub_reset "[$(bug_hit RS-90 "$summary1" AppointmentHub),$(bug_hit RS-91 "$summary1" MyNet 10001),$(bug_hit RS-92 "$summary1" MyNet 10010 '["007-x","mynet"]'),$(bug_hit RS-93 "$summary1" "MyNet Admin")]"
run "$d/qa/defects/BUG-X-001.md"
check "no reutiliza el mismo resumen de otro producto, tipo o sin las etiquetas: crea uno nuevo" '[ "$code" = 0 ] && [ "$out" = "RS-123 https://example.atlassian.net/browse/RS-123" ] && [ -f "$STUB_DIR/posted.json" ] && grep -qx '\''jira_issue: "RS-123"'\'' "$d/qa/defects/BUG-X-001.md"'
d="$reused"

stub_reset '[]'
run "$d/qa/defects/BUG-X-001.md"
check "ya reflejado: sin red, imprime la clave" '[ "$code" = 0 ] && [ "$out" = "RS-77 https://example.atlassian.net/browse/RS-77" ] && [ -z "$(calls)" ]'
# Codex (revisión profunda C2): ya reflejado, sin JIRA_BASE_URL y sin archivo de credenciales (HOME limpio): devuelve su
# clave con la URL por defecto; nunca falla (el bucle de reflejo lo daría por pendiente).
mkdir -p "$work/empty-home"
code=0
out="$(HOME="$work/empty-home" QA_JIRA_ENV_FILE="$work/no-existe.env" bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?
err="$(cat "$work/stderr")"
check "ya reflejado sin entorno ni archivo de credenciales: sale 0 con la clave" '[ "$code" = 0 ] && [ "$out" = "RS-77 https://programasemilla.atlassian.net/browse/RS-77" ]'
code=0
out="$(env -u QA_JIRA_ENV_FILE HOME="$work/empty-home" bash "$script" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?
err="$(cat "$work/stderr")"
check "ya reflejado con el archivo por defecto ausente (HOME limpio): sale 0 con la clave" '[ "$code" = 0 ] && [ "$out" = "RS-77 https://programasemilla.atlassian.net/browse/RS-77" ]'

# --- --transition Done|"In Progress" --comment ----------------------------------------------------------------------
d="$(repo move "" 'jira_issue: "RS-77"')"
before="$(cat "$d/qa/defects/BUG-X-001.md")"
stub_reset '[]' 0 201 'In Review'
run --transition Done --comment "Ya no se reproduce: PR #42, informe qa/reports/regression-pr42-2026-11-20.md" "$d/qa/defects/BUG-X-001.md"
check "transition Done: sale 0" '[ "$code" = 0 ]'
check "transition Done: busca la transición de RS-77 y la aplica" 'grep -q "^GET .*/rest/api/3/issue/RS-77/transitions" "$STUB_DIR/calls" && grep -q "^POST .*/rest/api/3/issue/RS-77/transitions" "$STUB_DIR/calls"'
check "transition Done: id por nombre exacto (no «Done (archivado)»)" '[ "$(jq -r .transition.id "$STUB_DIR/transition.json")" = 41 ]'
check "transition Done: comentario ADF con el texto" 'grep -q "^POST .*/rest/api/3/issue/RS-77/comment" "$STUB_DIR/calls" && [ "$(jq -r ".body.type, .body.version, ([.. | .text? // empty] | join(\" \"))" "$STUB_DIR/comment.json" | tr "\n" "|")" = "doc|1|Ya no se reproduce: PR #42, informe qa/reports/regression-pr42-2026-11-20.md|" ]'
check "transition Done: imprime «clave estado»" '[ "$out" = "RS-77 Done" ]'
check "transition: el defecto no cambia" '[ "$before" = "$(cat "$d/qa/defects/BUG-X-001.md")" ]'

stub_reset '[]' 0 201 'Done'
run --transition "In Progress" --comment "Sigue reproduciéndose en la regresión del PR #43." "$d/qa/defects/BUG-X-001.md"
check "transition In Progress: id 21 (no «In Progress (bloqueado)»)" '[ "$code" = 0 ] && [ "$(jq -r .transition.id "$STUB_DIR/transition.json")" = 21 ] && [ -f "$STUB_DIR/comment.json" ]'

stub_reset '[]' 0 201 'Done'
run --transition Done --comment "Confirmado otra vez." "$d/qa/defects/BUG-X-001.md"
check "transition al estado actual: no transiciona, comenta" '[ "$code" = 0 ] && [ ! -f "$STUB_DIR/transition.json" ] && [ -f "$STUB_DIR/comment.json" ] && [ "$out" = "RS-77 Done" ]'

stub_reset '[]'
code=0; out="$(QA_JIRA_ENV_FILE="$work/no-existe.env" bash "$script" --transition Done --comment "x" "$d/qa/defects/BUG-X-001.md" 2> "$work/stderr")" || code=$?; err="$(cat "$work/stderr")"
check "transition sin credenciales: avisa, sale 0, sin red" '[ "$code" = 0 ] && [ -z "$(calls)" ] && [ "$err" = "Jira: sin credenciales; defecto no reflejado (BUG-X-001)" ]'

d="$(repo move-unmirrored)"
stub_reset '[]'
run --transition Done --comment "x" "$d/qa/defects/BUG-X-001.md"
check "transition sin jira_issue: sale 1, sin red" '[ "$code" = 1 ] && [ -z "$(calls)" ] && [ -n "$(grep -F jira_issue <<< "$err")" ]'

run --transition Cerrado --comment "x" "$d/qa/defects/BUG-X-001.md"
check "transition a un estado no admitido: sale 2" '[ "$code" = 2 ] && [ -z "$(calls)" ]'
run --transition Done "$d/qa/defects/BUG-X-001.md"
check "transition sin --comment: sale 2" '[ "$code" = 2 ] && [ -z "$(calls)" ]'

# --- --mirror-state: the one rule for «is this defect still to mirror?» (register skill, Step 8) -----------------
# Every YAML spelling of an empty jira_issue counts as empty, exactly as the mirroring itself treats it (Codex T060 r2).
for spelling in 'jira_issue:' 'jira_issue: ' 'jira_issue: ""' "jira_issue: ''" 'jira_issue: null' 'jira_issue: Null' \
  'jira_issue: NULL' 'jira_issue: ~' 'jira_issue: ~   # sin reflejar' '  jira_issue:   ""  ' -; do
  d="$(repo "state-$cases" "" "$spelling")"
  stub_reset '[]'
  run --mirror-state "$d/qa/defects/BUG-X-001.md"
  check "mirror-state «$spelling»: pending, sin red" '[ "$code" = 0 ] && [ "$out" = pending ] && [ -z "$(calls)" ]'
done
for spelling in 'jira_issue: "RS-12"' "jira_issue: 'RS-12'" 'jira_issue: RS-12' 'jira_issue: RS-12  # reflejado'; do
  d="$(repo "state-$cases" "" "$spelling")"
  stub_reset '[]'
  run --mirror-state "$d/qa/defects/BUG-X-001.md"
  check "mirror-state «$spelling»: mirrored RS-12, sin red" '[ "$code" = 0 ] && [ "$out" = "mirrored RS-12" ] && [ -z "$(calls)" ]'
done
for sev in Info info INFO; do
  d="$(repo "state-$cases" "" 'jira_issue: null' "$sev")"
  run --mirror-state "$d/qa/defects/BUG-X-001.md"
  check "mirror-state severidad $sev sin clave: info" '[ "$code" = 0 ] && [ "$out" = info ]'
done
d="$(repo "state-$cases" "" 'jira_issue: ""' "Informativa")"
run --mirror-state "$d/qa/defects/BUG-X-001.md"
check "mirror-state casi-Info (Informativa) sin clave: pending" '[ "$code" = 0 ] && [ "$out" = pending ]'
d="$(repo "state-$cases" "" 'jira_issue: ""' "" $'\r')"
run --mirror-state "$d/qa/defects/BUG-X-001.md"
check "mirror-state CRLF vacío: pending" '[ "$code" = 0 ] && [ "$out" = pending ]'
printf 'sin frontmatter\n' > "$d/qa/defects/BUG-X-001.md"
run --mirror-state "$d/qa/defects/BUG-X-001.md"
check "mirror-state sin frontmatter: sale 1" '[ "$code" = 1 ] && [ -z "$out" ]'
run --mirror-state --dry-run "$d/qa/defects/BUG-X-001.md"
check "mirror-state con otra opción: sale 2" '[ "$code" = 2 ]'

echo "${cases} casos, ${failures} fallo(s)"
[ "$failures" -eq 0 ]
