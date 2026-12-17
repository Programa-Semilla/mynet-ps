#!/usr/bin/env bash
# Prueba de scripts/jira-sync.sh sin red: un `curl` falso en el PATH responde como Jira desde fixtures (incidencias,
# transiciones, hijos, versiones) y registra cada escritura. Cubre: extracción de claves con casi-iguales (PRS-7,
# RS-1 dentro de RS-10), avance con transición y etiqueta, no retroceso (Done, Closed, etapa menor), idempotencia,
# rollup (mínimo de los hijos, Closed ignorado, mezcla → In Progress), Fix Version creada una sola vez, --dry-run,
# credenciales ausentes, fallos de Jira (500, 404, sin conexión) sin bloquear y que el token no se imprime.
# Uso: bash scripts/tests/jira-sync.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# The conditions passed to check are single-quoted on purpose (check evaluates them later).
# shellcheck disable=SC2016,SC2034
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/jira-sync.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0
TOKEN="tok-SECRETO-no-imprimir-123"

mkdir -p "$work/bin" "$work/stub"
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl: answers from $STUB_DIR by method and URL; logs «METHOD path BODY» for every call.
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
path="${url#https://example.atlassian.net}"
body=""; [ -n "$data" ] && body="$(cat "$data")"
printf '%s %s %s\n' "$method" "$path" "$body" >> "$STUB_DIR/calls"
grep -q '^header = "Authorization: Basic ' "$cfg" || { echo "stub: sin cabecera de autorización" >&2; exit 7; }
[ -f "$STUB_DIR/offline" ] && exit 6
code=200
reply() { cp "$1" "$out"; }
case "$method $path" in
  "GET /rest/api/3/issue/"*/transitions) reply "$STUB_DIR/transitions.json" ;;
  "GET /rest/api/3/issue/"*)
    key="${path#/rest/api/3/issue/}"; key="${key%%\?*}"
    if [ -f "$STUB_DIR/http500-$key" ]; then echo '{"errorMessages":["boom"]}' > "$out"; code=500
    elif [ -f "$STUB_DIR/issue-$key.json" ]; then reply "$STUB_DIR/issue-$key.json"
    else echo '{"errorMessages":["Issue does not exist"]}' > "$out"; code=404; fi ;;
  "POST /rest/api/3/issue/"*/transitions) echo -n > "$out"; code=204 ;;
  "PUT /rest/api/3/issue/"*) echo -n > "$out"; code=204 ;;
  "POST /rest/api/3/issue/"*/comment) echo '{}' > "$out"; code=201 ;;
  "GET /rest/api/3/search/jql"*)
    parent="$(sed -E 's/.*parent%20%3D%20(RS-[0-9]+).*/\1/' <<< "$path")"
    if [[ "$path" == *nextPageToken=PAG2* ]] && [ -f "$STUB_DIR/children-$parent-p2.json" ]; then reply "$STUB_DIR/children-$parent-p2.json"
    elif [ -f "$STUB_DIR/children-$parent.json" ]; then reply "$STUB_DIR/children-$parent.json"; else echo '{"issues":[]}' > "$out"; fi ;;
  "GET /rest/api/3/project/RS/versions") reply "$STUB_DIR/versions.json" ;;
  "POST /rest/api/3/version") echo '{}' > "$out"; code=201 ;;
  *) echo '{"errorMessages":["stub: ruta inesperada"]}' > "$out"; code=404 ;;
esac
printf '%s' "$code"
STUB
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH" STUB_DIR="$work/stub" JIRA_SYNC_ENV_FILE="$work/jira.env"
printf 'JIRA_BASE_URL=https://example.atlassian.net\nJIRA_EMAIL=ci@example.test\nJIRA_API_TOKEN=%s\n' "$TOKEN" > "$work/jira.env"
unset JIRA_BASE_URL JIRA_EMAIL JIRA_API_TOKEN

check() { # <nombre> <condición evaluada con eval>
  cases=$((cases + 1))
  if eval "$2"; then return 0; fi
  failures=$((failures + 1)); printf 'FALLA: %s\n' "$1" >&2
  printf '  salida: %s\n  errores: %s\n  llamadas:\n%s\n' "${out:-}" "${err:-}" "$(sed 's/^/    /' "$STUB_DIR/calls" 2> /dev/null)" >&2
}
reset() { rm -f "$STUB_DIR"/*; : > "$STUB_DIR/calls"; echo '[]' > "$STUB_DIR/versions.json"
  echo '{"transitions":[{"id":"2","to":{"name":"Resolved"}},{"id":"3","to":{"name":"Closed"}},{"id":"11","to":{"name":"To Do"}},{"id":"21","to":{"name":"In Progress"}},{"id":"31","to":{"name":"In Review"}},{"id":"41","to":{"name":"Done"}}]}' > "$STUB_DIR/transitions.json"; }
issue() { # <clave> <estado> [etiquetas separadas por coma] [padre] [versiones separadas por coma]
  jq -n --arg s "$2" --arg l "${3:-}" --arg p "${4:-}" --arg v "${5:-}" \
    '{fields: {fixVersions: ($v | split(",") | map(select(. != "") | {name: .})), status: {name: $s}, labels: ($l | split(",") | map(select(. != ""))), parent: (if $p == "" then null else {key: $p} end)}}' > "$STUB_DIR/issue-$1.json"
}
children() { # <padre> <estado:etiquetas>...
  local p="$1"; shift
  printf '%s\n' "$@" | jq -R 'split(":") | {fields: {status: {name: .[0]}, labels: ((.[1] // "") | split(",") | map(select(. != "")))}}' | jq -s '{issues: .}' > "$STUB_DIR/children-$p.json"
}
run() { out="$("$script" "$@" 2> "$work/err")" || true; code=0; err="$(cat "$work/err")"; }
writes() { grep -cE '^(POST|PUT) ' "$STUB_DIR/calls" || true; }

# --- claves ---------------------------------------------------------------------------------------------------------
reset
out="$(printf 'feat (RS-132, RS-10) y RS-1\nPRS-7 ARS-12 RS-12abc rs-5 RS-132 RS-100,RS-3.\n' | "$script" keys - | tr '\n' ' ')"
check "keys: solo claves completas, sin duplicados, en orden numérico" '[ "$out" = "RS-1 RS-3 RS-10 RS-100 RS-132 " ]'
repo="$work/repo"; git init -q "$repo"; git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "base"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "feat: algo (RS-141) (#9)"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "fix: otro RS-142"
out="$(cd "$repo" && "$script" keys HEAD~2..HEAD | tr '\n' ' ')"
check "keys: lee un rango de git" '[ "$out" = "RS-141 RS-142 " ]'

# --- avance ---------------------------------------------------------------------------------------------------------
reset; issue RS-1 "To Do"
run stage en-develop RS-1 --no-rollup
check "To Do → en-develop: transición a In Review y etiqueta" 'grep -q "^POST /rest/api/3/issue/RS-1/transitions {\"transition\":{\"id\":\"31\"}}" "$STUB_DIR/calls" && grep -q "^PUT /rest/api/3/issue/RS-1 .*\"add\":\"en-develop\"" "$STUB_DIR/calls" && [ "$(writes)" = 2 ]'
check "avance: informa el cambio" 'grep -q "RS-1: To Do → en-develop" <<< "$out"'

reset; issue RS-1 "In Review" "en-develop"
run stage en-develop RS-1 --no-rollup
check "repetir una etapa no escribe nada" '[ "$(writes)" = 0 ] && grep -q "sin cambios" <<< "$out"'

reset; issue RS-1 "In Review" "en-develop,qa-ok"
run stage en-develop RS-1 --no-rollup
check "etapa menor que la actual (qa-ok) no retrocede" '[ "$(writes)" = 0 ] && grep -q "omitido" <<< "$out"'

reset; issue RS-1 "Done"; issue RS-2 "Closed"
run stage in-review RS-1 RS-2 --no-rollup
check "Done y Closed no retroceden" '[ "$(writes)" = 0 ]'

reset; issue RS-1 "Done"
run stage produccion RS-1 --no-rollup
check "un Done puesto a mano no se reetiqueta ni recibe Fix Version" '[ "$(writes)" = 0 ] && grep -q "omitido" <<< "$out"'

reset; issue RS-1 "In Progress"
run stage en-main RS-1 --no-rollup
check "In Progress → en-main salta directo a Resolved" 'grep -q "transitions {\"transition\":{\"id\":\"2\"}}" "$STUB_DIR/calls"'

reset; issue RS-1 "In Review" "en-main"; issue RS-10 "To Do"
run stage in-progress RS-10 RS-1 --no-rollup
check "casi-igual: RS-10 avanza sin tocar RS-1" 'grep -q "^POST /rest/api/3/issue/RS-10/transitions" "$STUB_DIR/calls" && ! grep -q "RS-1/transitions" "$STUB_DIR/calls"'

# --- producción y versión -------------------------------------------------------------------------------------------
reset; issue RS-1 "Resolved" "en-main"; issue RS-2 "In Review" "qa-ok"
run stage produccion RS-1 RS-2 --version "MyNet 2026-11-12" --no-rollup
check "producción: Done, etiqueta y Fix Version" '[ "$(grep -c "transitions {\"transition\":{\"id\":\"41\"}}" "$STUB_DIR/calls")" = 2 ] && [ "$(grep -c "^PUT .*fixVersions" "$STUB_DIR/calls")" = 2 ] && grep -q "en-produccion" "$STUB_DIR/calls"'
check "producción: la versión se crea una sola vez y liberada" '[ "$(grep -c "^POST /rest/api/3/version" "$STUB_DIR/calls")" = 1 ] && grep -q "\"released\":true" "$STUB_DIR/calls"'

reset; issue RS-1 "Resolved" "en-main"; echo '[{"name":"MyNet 2026-11-12"}]' > "$STUB_DIR/versions.json"
run stage produccion RS-1 --version "MyNet 2026-11-12" --no-rollup
check "versión existente: no se vuelve a crear" '! grep -q "^POST /rest/api/3/version" "$STUB_DIR/calls" && grep -q "^PUT .*fixVersions" "$STUB_DIR/calls"'

reset; issue RS-1 "To Do"
run stage in-progress RS-1 --comment "Fase 1 en curso" --no-rollup
check "comentario ADF al cambiar" 'grep -q "^POST /rest/api/3/issue/RS-1/comment .*Fase 1 en curso" "$STUB_DIR/calls"'
reset; issue RS-1 "In Progress"
run stage in-progress RS-1 --comment "no debe aparecer" --no-rollup
check "sin cambio no comenta" '! grep -q "/comment" "$STUB_DIR/calls"'

# --- rollup ---------------------------------------------------------------------------------------------------------
reset; issue RS-5 "Resolved" "en-main" "RS-4"; issue RS-4 "In Progress" "" "RS-3"; issue RS-3 "In Progress"
children RS-4 "Resolved:en-main" "Resolved:en-main" "Closed"
children RS-3 "Resolved:en-main"
run stage en-main RS-5
check "rollup: todos los hijos en main (Closed ignorado) → historia y épica Resolved" 'grep -q "RS-4/transitions {\"transition\":{\"id\":\"2\"}}" "$STUB_DIR/calls" && grep -q "RS-3/transitions {\"transition\":{\"id\":\"2\"}}" "$STUB_DIR/calls"'

reset; issue RS-5 "In Review" "en-develop" "RS-4"; issue RS-4 "To Do"
children RS-4 "In Review:en-develop" "To Do"
run stage en-develop RS-5
check "rollup: mezcla de To Do y avanzado → padre In Progress" 'grep -q "RS-4/transitions {\"transition\":{\"id\":\"21\"}}" "$STUB_DIR/calls" && ! grep -q "RS-4 .*en-develop" "$STUB_DIR/calls"'

reset; issue RS-5 "In Review" "en-develop" "RS-4"; issue RS-4 "In Review" "en-develop,qa-ok"
children RS-4 "In Review:en-develop,qa-ok" "In Review:en-develop"
run stage en-develop RS-5
check "rollup: el padre nunca retrocede aunque el mínimo de sus hijos sea menor" '[ "$(writes)" = 0 ]'

reset; issue RS-5 "To Do" "" "RS-4"; issue RS-4 "To Do"
children RS-4 "To Do" "To Do"
run stage in-progress RS-5 --no-rollup
check "--no-rollup no consulta los hijos" '! grep -q "search/jql" "$STUB_DIR/calls"'

# Un PR que lleva la clave de su fase Y la de su historia (como pide el tasks.md generado): la historia se deriva de sus
# hijos, no se adelanta directamente mientras otra fase sigue en To Do (Codex en mynet-ps#34).
reset; issue RS-4 "To Do" "" "RS-3"; issue RS-5 "To Do" "" "RS-4"; issue RS-6 "To Do" "" "RS-4"; issue RS-3 "To Do"
children RS-4 "In Review:en-develop" "To Do"
children RS-3 "In Progress"
run stage en-develop RS-4 RS-5
check "rollup: clave de la historia junto a la de su fase → la historia no salta a la etapa pedida" '! grep -q "RS-4 .*en-develop" "$STUB_DIR/calls" && ! grep -q "RS-4/transitions {\"transition\":{\"id\":\"[^2]*3[0-9]*\"}}" "$STUB_DIR/calls" && grep -q "RS-4/transitions {\"transition\":{\"id\":\"21\"}}" "$STUB_DIR/calls"'
check "rollup: la fase explícita sí avanza y la historia dice que se deriva de sus hijos" 'grep -q "RS-5/transitions" "$STUB_DIR/calls" && grep -q "RS-4: tiene hijos" <<< "$out"'

reset; issue RS-4 "To Do" "" "RS-3"; issue RS-5 "To Do" "" "RS-4"; issue RS-3 "To Do"
children RS-4 "In Review:en-develop" "In Review:en-develop"
run stage en-develop RS-4 RS-5
check "rollup: con todas las fases avanzadas, la historia llega a la etapa y la derivación no depende del orden de las claves" 'grep -q "RS-4/transitions" "$STUB_DIR/calls" && grep -q "RS-4 .*en-develop" "$STUB_DIR/calls"'

reset; issue RS-4 "To Do" "" ""; children RS-4 "To Do"
run stage en-develop RS-4 --no-rollup
check "--no-rollup: la clave de una historia se aplica directamente, como antes" 'grep -q "RS-4/transitions" "$STUB_DIR/calls"'

# --- dry-run, credenciales y fallos ---------------------------------------------------------------------------------
reset; issue RS-1 "To Do"
run stage produccion RS-1 --dry-run --no-rollup
check "--dry-run lee pero no escribe y lo dice" '[ "$(writes)" = 0 ] && grep -q "SE HARÍA" <<< "$out"'

reset; issue RS-1 "To Do"
JIRA_SYNC_ENV_FILE="$work/no-existe.env" run stage in-progress RS-1
check "sin credenciales: advierte, sale 0 y no llama a Jira" '[ "$code" = 0 ] && grep -q "sin credenciales" <<< "$err" && [ ! -s "$STUB_DIR/calls" ]'

reset; run stage in-progress RS-99 --no-rollup
check "incidencia inexistente: advierte y sale 0" '[ "$code" = 0 ] && grep -q "RS-99: no se pudo leer (HTTP 404)" <<< "$err"'
check "--strict: un aviso dentro de una subshell (hijos ilegibles de RS-99, con rollup) también sale 1" \
  '[ "$("$script" stage in-progress RS-99 --strict > /dev/null 2>&1; echo $?)" = 1 ]'

reset; issue RS-1 "To Do"; touch "$STUB_DIR/http500-RS-1"
run stage in-progress RS-1 --no-rollup
check "Jira 500: advierte y sale 0" '[ "$code" = 0 ] && grep -q "HTTP 500" <<< "$err"'
check "Jira 500 sin --strict: el código de salida real es 0" '[ "$("$script" stage in-progress RS-1 --no-rollup > /dev/null 2>&1; echo $?)" = 0 ]'
check "Jira 500 con --strict: sale 1" '[ "$("$script" stage in-progress RS-1 --no-rollup --strict > /dev/null 2>&1; echo $?)" = 1 ]'
rm "$STUB_DIR/http500-RS-1"
check "--strict sin avisos: sale 0" '[ "$("$script" stage in-progress RS-1 --no-rollup --strict > /dev/null 2>&1; echo $?)" = 0 ]'
check "--strict sin credenciales: sale 1" '[ "$(env -u JIRA_BASE_URL JIRA_SYNC_ENV_FILE=/nonexistent "$script" stage in-progress RS-1 --strict > /dev/null 2>&1; echo $?)" = 1 ]'

reset; issue RS-1 "To Do"; touch "$STUB_DIR/offline"
run stage in-progress RS-1 --no-rollup
check "sin conexión: advierte y sale 0" '[ "$code" = 0 ] && grep -q "HTTP 000" <<< "$err"'

reset; issue RS-1 "To Do"
run stage in-progress RS-1 --no-rollup
check "el token no se imprime" '! grep -qF "$TOKEN" <<< "$out$err"'

reset
run stage etapa-rara RS-1
check "etapa desconocida: sale 2" '[ "$("$script" stage etapa-rara RS-1 > /dev/null 2>&1; echo $?)" = 2 ]'
check "clave mal formada: sale 2" '[ "$("$script" stage in-progress RS-1x > /dev/null 2>&1; echo $?)" = 2 ]'
run stage in-progress
check "sin claves: no hace nada y sale 0" '[ "$code" = 0 ] && grep -q "sin claves" <<< "$out"'

# --- reintentos de una publicación a medias (hallazgo de revisión) ----------------------------------------------------
reset; issue RS-1 "Done" "en-produccion"; echo '[{"name":"MyNet 2026-11-12"}]' > "$STUB_DIR/versions.json"
run stage produccion RS-1 --version "MyNet 2026-11-12" --no-rollup
check "reintento: Done con nuestra etiqueta y sin Fix Version la recibe" 'grep -q "^PUT /rest/api/3/issue/RS-1 .*fixVersions" "$STUB_DIR/calls" && ! grep -q "/transitions" "$STUB_DIR/calls" && [ "$(writes)" = 1 ]'
reset; issue RS-1 "Done" "en-produccion" "" "MyNet 2026-11-01"
run stage produccion RS-1 --version "MyNet 2026-11-12" --no-rollup
check "reintento: con Fix Version ya asignada no se añade otra (no pisa un lanzamiento anterior)" '[ "$(writes)" = 0 ]'
reset; issue RS-1 "Resolved" "en-main"
run stage produccion RS-1 --no-rollup
check "producción: la etiqueta se escribe antes de la transición (un fallo a medias deja rastro propio)" '[ "$(grep -E "^(PUT|POST) " "$STUB_DIR/calls" | head -1 | cut -d" " -f1,2)" = "PUT /rest/api/3/issue/RS-1" ]'
reset; issue RS-1 "In Review" "en-produccion"
run stage produccion RS-1 --no-rollup
check "reintento: etiqueta puesta pero transición pendiente: transiciona a Done" 'grep -q "RS-1/transitions {\"transition\":{\"id\":\"41\"}}" "$STUB_DIR/calls"'

# --- paginación de hijos -----------------------------------------------------------------------------------------------
reset; issue RS-5 "Resolved" "en-main" "RS-4"; issue RS-4 "In Progress"
children RS-4 "Resolved:en-main"; jq '. + {nextPageToken: "PAG2"}' "$STUB_DIR/children-RS-4.json" > "$work/p.json"; mv "$work/p.json" "$STUB_DIR/children-RS-4.json"
children RS-4 "To Do" && mv "$STUB_DIR/children-RS-4.json" "$STUB_DIR/children-RS-4-p2.json"
children RS-4 "Resolved:en-main"; jq '. + {nextPageToken: "PAG2"}' "$STUB_DIR/children-RS-4.json" > "$work/p.json"; mv "$work/p.json" "$STUB_DIR/children-RS-4.json"
run stage en-main RS-5
check "rollup: un hijo sin empezar en la segunda página impide avanzar al padre a Resolved" '! grep -q "RS-4/transitions {\"transition\":{\"id\":\"2\"}}" "$STUB_DIR/calls" && grep -q "nextPageToken=PAG2" "$STUB_DIR/calls"'

# --- ancestros que se revisitan (hallazgo de revisión) ----------------------------------------------------------------
reset; issue RS-1 "In Progress" "" "RS-10"; issue RS-5 "In Progress" "" "RS-4"; issue RS-4 "In Progress" "" "RS-10"; issue RS-10 "In Progress"
children RS-4 "Resolved:en-main"; children RS-10 "Resolved:en-main" "In Progress"
run stage en-main RS-1 RS-5
check "rollup: el abuelo se reevalúa después de que avance su otro hijo" '[ "$(grep -c "search/jql.*parent%20%3D%20RS-10" "$STUB_DIR/calls")" = 2 ]'

# --- marca de producción pendiente (hallazgo de revisión) -------------------------------------------------------------
reset; issue RS-5 "Resolved" "en-main,en-produccion" "RS-4"; issue RS-4 "Resolved" "en-main"
children RS-4 "Resolved:en-main,en-produccion"
run stage en-main RS-5
check "rollup: un hijo con en-produccion pero aún Resolved (transición fallida) no completa al padre" '! grep -q "RS-4/transitions {\"transition\":{\"id\":\"41\"}}" "$STUB_DIR/calls"'

check "--help imprime solo la cabecera (sin código)" '[ "$("$script" --help 2>&1 | grep -c "^set -uo")" = 0 ]'

if [ "$failures" -gt 0 ]; then printf '%d de %d comprobaciones fallaron\n' "$failures" "$cases" >&2; exit 1; fi
printf 'jira-sync: %d comprobaciones correctas\n' "$cases"
