#!/usr/bin/env bash
# Prueba de scripts/jira-plan.sh sin red: un `curl` falso en el PATH hace de Jira (guarda lo que se crea y lo devuelve en
# la búsqueda por etiqueta, como el real) y registra cada llamada. Cubre: lectura de spec.md y tasks.md (historia por
# encabezado, por [USn] de las tareas, fases transversales bajo «Fundaciones y cierre», nada por T###), jerarquía y
# etiquetas de lo creado, --dry-run (por defecto) sin escrituras ni cambios de archivo, escritura de claves sin duplicados,
# idempotencia (re-ejecución, claves ya escritas, claves perdidas pero existentes en Jira), fase añadida después, spec
# sin tasks.md, credenciales ausentes, fallos de Jira y que el token no se imprime.
# Uso: bash scripts/tests/jira-plan.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# The conditions passed to check are single-quoted on purpose (check evaluates them later).
# shellcheck disable=SC2016,SC2034
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/jira-plan.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0
TOKEN="tok-SECRETO-no-imprimir-123"

mkdir -p "$work/bin" "$work/stub"
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl: Jira in a directory ($STUB_DIR/issues.jsonl); logs «METHOD path BODY» for every call.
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
touch "$STUB_DIR/issues.jsonl"
code=200
case "$method $path" in
  "GET /rest/api/3/search/jql"*)
    if [ -f "$STUB_DIR/search-500" ]; then echo '{"errorMessages":["boom"]}' > "$out"; code=500
    else
      # Every «labels = "x"» clause of the JQL, ANDed as Jira does (exact label names).
      labs="$(grep -oE 'labels%20%3D%20%22[^%]*%22' <<< "$path" | sed -E 's/labels%20%3D%20%22(.*)%22/\1/' | jq -R . | jq -sc .)"
      jq -s --argjson ls "$labs" '{issues: map(select(.fields.labels as $have | all($ls[]; . as $l | $have | index($l))))}' "$STUB_DIR/issues.jsonl" > "$out"
    fi ;;
  "POST /rest/api/3/issue")
    if [ -f "$STUB_DIR/create-400" ]; then echo '{"errors":{"summary":"nope"}}' > "$out"; code=400
    else
      n=$(( $(wc -l < "$STUB_DIR/issues.jsonl") + 201 )); key="RS-$n"
      jq -c --arg k "$key" '{key: $k, fields: {summary: .fields.summary, labels: .fields.labels,
        issuetype: {name: ({"10006":"Epic","10009":"Story","10007":"Subtask"}[.fields.issuetype.id])}, parent: (.fields.parent // null)}}' <<< "$body" >> "$STUB_DIR/issues.jsonl"
      printf '{"key":"%s"}' "$key" > "$out"; code=201
    fi ;;
  *) echo '{"errorMessages":["stub: ruta inesperada"]}' > "$out"; code=404 ;;
esac
printf '%s' "$code"
STUB
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH" STUB_DIR="$work/stub" JIRA_SYNC_ENV_FILE="$work/jira.env"
printf 'JIRA_BASE_URL=https://example.atlassian.net\nJIRA_EMAIL=ci@example.test\nJIRA_API_TOKEN=%s\n' "$TOKEN" > "$work/jira.env"
unset JIRA_BASE_URL JIRA_EMAIL JIRA_API_TOKEN JIRA_PLAN_ENV_FILE

check() { # <nombre> <condición evaluada con eval>
  cases=$((cases + 1))
  if eval "$2"; then return 0; fi
  failures=$((failures + 1)); printf 'FALLA: %s\n' "$1" >&2
  printf '  salida: %s\n  errores: %s\n  llamadas:\n%s\n' "${out:-}" "${err:-}" "$(cut -c1-110 "$STUB_DIR/calls" 2> /dev/null | sed 's/^/    /')" >&2
}
reset() { rm -rf "${STUB_DIR:?}"/* "$work/specs"; : > "$STUB_DIR/calls"; : > "$STUB_DIR/issues.jsonl"; }
runc() { code=0; out="$("$script" "$@" 2> "$work/err")" || code=$?; err="$(cat "$work/err")"; }
posts() { grep -c '^POST /rest/api/3/issue ' "$STUB_DIR/calls" || true; }
created() { jq -r --arg t "$1" 'select(.fields.issuetype.name == $t) | .key' "$STUB_DIR/issues.jsonl" | wc -l; }
sum() { find "$work/specs" -type f -exec md5sum {} + | sort; }

mkspec() { # crea $work/specs/003-prueba con spec.md y (si $1 != sin-tasks) tasks.md
  local d="$work/specs/003-prueba"; mkdir -p "$d"
  cat > "$d/spec.md" <<'SPEC'
# Feature Specification: Cuestionario de prueba (M3b)

**Feature Branch**: `003-prueba`

**Created**: 2026-11-13

**Status**: Draft

## User Scenarios & Testing _(mandatory)_

### User Story 1 - Responder el cuestionario (Priority: P1)

Una persona con identidad verificada responde las preguntas del proceso.
Avanza y retrocede entre bloques.

**Why this priority**: sin preguntas no hay nada.

### User Story 2 - Adjuntar archivos 📎 (Priority: P2)

La persona adjunta hasta cinco archivos de apoyo.

```
### User Story 9 - Dentro de un bloque de código (Priority: P3)
```

## Requirements
SPEC
  [ "${1:-}" = sin-tasks ] && return 0
  cat > "$d/tasks.md" <<'TASKS'
# Tasks: Cuestionario de prueba

## Phase 0: Preparación de la coordinación

- [ ] T000 Crear el brief

## Phase 1: Setup y spikes (constitución XII)

- [ ] T001 [P] Spike de algo
- [ ] T002 Otro spike

## Phase 2: Foundational (bloquea todas las historias)

- [ ] T003 Tabla base

## Phase 3: User Story 1 — Responder el cuestionario (P1) 🎯 MVP

- [ ] T010 [US1] Prueba primero
- [ ] T011 [US1] Implementación

## Phase 4: Los archivos adjuntos

- [ ] T020 [P] [US2] Subida
- [ ] T021 [US2] Revisión

## Phase 5: Mezcla sin historia única

- [ ] T030 [US1] Algo
- [ ] T031 [US2] Otro

## Phase 6: Polish y cierre transversal

- [ ] T090 Documentación

## Dependencies & Execution Order

- [ ] T999 esto no es una fase
TASKS
}

# --- lectura y simulación ---------------------------------------------------------------------------------------------
reset; mkspec; rm -rf "$work/orig"; cp -r "$work/specs/003-prueba" "$work/orig"; before="$(sum)"
runc "$work/specs/003-prueba"
check "por defecto es simulación: sale 0, no escribe en Jira ni toca los archivos" '[ "$code" = 0 ] && [ "$(posts)" = 0 ] && [ "$(sum)" = "$before" ] && grep -q "modo simulación" <<< "$out"'
check "simulación: lee Jira (búsqueda por etiqueta spec-003)" 'grep -q "^GET /rest/api/3/search/jql.*labels%20%3D%20%22spec-003%22" "$STUB_DIR/calls"'
check "simulación: 1 épica, 3 historias (2 del spec + Fundaciones y cierre), 7 subtareas (una por fase, ninguna por T###)" 'grep -q "épica 1 a crear + 0 existente; historias 3 a crear + 0 existentes; subtareas 7 a crear + 0 existentes" <<< "$out"'
check "simulación: el resumen de la épica es «003 <nombre>» y los títulos van limpios" 'grep -q "SE CREARÍA: Epic «003 Cuestionario de prueba (M3b)»" <<< "$out" && grep -q "Story «Adjuntar archivos»" <<< "$out" && grep -q "Subtask «Fase 3: Responder el cuestionario»" <<< "$out" && grep -q "Subtask «Fase 4: Los archivos adjuntos»" <<< "$out"'
check "una historia dentro de un bloque de código no cuenta" '! grep -q "bloque de código" <<< "$out"'
runc "$work/specs/003-prueba" --apply --dry-run
check "--apply junto con --dry-run gana la simulación" '[ "$(posts)" = 0 ] && [ "$(sum)" = "$before" ]'

# --- aplicar ---------------------------------------------------------------------------------------------------------
reset; mkspec
runc "$work/specs/003-prueba" --apply
check "apply: crea 1 épica, 3 historias y 7 subtareas" '[ "$code" = 0 ] && [ "$(created Epic)" = 1 ] && [ "$(created Story)" = 3 ] && [ "$(created Subtask)" = 7 ] && [ "$(posts)" = 11 ]'
check "apply: la épica lleva Product y Product Version; todas llevan Product" '[ "$(grep -c "customfield_10044\":{\"value\":\"MyNet\"" "$STUB_DIR/calls")" = 11 ] && [ "$(grep -c "customfield_10045\":\"Sin versión definida\"" "$STUB_DIR/calls")" = 1 ]'
check "apply: etiquetas spec-003, el directorio y mynet; prioridad p1/p2 en las historias" 'grep -q "\"labels\":\[\"spec-003\",\"003-prueba\",\"mynet\",\"p1\"\]" "$STUB_DIR/calls" && grep -q "\"labels\":\[\"spec-003\",\"003-prueba\",\"mynet\",\"p2\"\]" "$STUB_DIR/calls"'
check "apply: descripción en español con la prioridad y el párrafo de la historia" 'grep -q "Historia 1 del spec specs/003-prueba/spec.md (prioridad P1)" "$STUB_DIR/calls" && grep -q "Una persona con identidad verificada responde las preguntas del proceso. Avanza y retrocede entre bloques." "$STUB_DIR/calls"'
epic="$(jq -r 'select(.fields.issuetype.name=="Epic").key' "$STUB_DIR/issues.jsonl")"
s1="$(jq -r 'select(.fields.summary=="Responder el cuestionario").key' "$STUB_DIR/issues.jsonl")"
s2="$(jq -r 'select(.fields.summary=="Adjuntar archivos").key' "$STUB_DIR/issues.jsonl")"
sf="$(jq -r 'select(.fields.summary=="Fundaciones y cierre").key' "$STUB_DIR/issues.jsonl")"
parent_of() { jq -r --arg s "$1" 'select(.fields.summary==$s).fields.parent.key' "$STUB_DIR/issues.jsonl"; }
check "jerarquía: las historias cuelgan de la épica" '[ "$(parent_of "Responder el cuestionario")" = "$epic" ] && [ "$(parent_of "Fundaciones y cierre")" = "$epic" ]'
check "fase de historia (encabezado «User Story 1») cuelga de esa historia" '[ "$(parent_of "Fase 3: Responder el cuestionario")" = "$s1" ]'
check "fase cuyas tareas llevan todas [US2] cuelga de la historia 2" '[ "$(parent_of "Fase 4: Los archivos adjuntos")" = "$s2" ]'
check "fases transversales (0, Setup, Foundational, Polish) y la mezclada cuelgan de Fundaciones y cierre" 'for f in "Fase 0: Preparación de la coordinación" "Fase 1: Setup y spikes (constitución XII)" "Fase 2: Foundational (bloquea todas las historias)" "Fase 6: Polish y cierre transversal" "Fase 5: Mezcla sin historia única"; do [ "$(parent_of "$f")" = "$sf" ] || { echo "$f"; false; }; done'
check "ninguna incidencia por tarea T###" '! grep -q "\"summary\":\"T0" "$STUB_DIR/calls"'
check "claves en spec.md: **Jira** bajo la rama (una vez) y [RS-n] al final de cada historia" '[ "$(grep -c "^\*\*Jira\*\*: $epic\$" "$work/specs/003-prueba/spec.md")" = 1 ] && grep -qx "### User Story 1 - Responder el cuestionario (Priority: P1) \[$s1\]" "$work/specs/003-prueba/spec.md" && grep -q "^### User Story 2 - Adjuntar archivos .* (Priority: P2) \[$s2\]\$" "$work/specs/003-prueba/spec.md"'
check "la clave de la épica queda justo bajo **Feature Branch**" '[ "$(sed -n 4,6p "$work/specs/003-prueba/spec.md" | tr "\n" "|")" = "|**Jira**: $epic||" ] && [ "$(sed -n 3p "$work/specs/003-prueba/spec.md")" = "**Feature Branch**: \`003-prueba\`" ]'
check "la historia dentro del bloque de código no recibe clave" 'grep -qx "### User Story 9 - Dentro de un bloque de código (Priority: P3)" "$work/specs/003-prueba/spec.md"'
check "claves en tasks.md: [RS-n] al final de cada encabezado de fase, ninguna en las tareas" '[ "$(grep -cE "^## Phase [0-9]+:.* \[RS-[0-9]+\]\$" "$work/specs/003-prueba/tasks.md")" = 7 ] && ! grep -E "^- \[ \] T" "$work/specs/003-prueba/tasks.md" | grep -q "RS-" && grep -q "^## Dependencies & Execution Order\$" "$work/specs/003-prueba/tasks.md"'
check "tasks.md recibe una sección ## Jira con la épica, fundaciones y los comandos exactos" 't="$work/specs/003-prueba/tasks.md"; [ "$(grep -c "^## Jira\$" "$t")" = 1 ] && grep -q "Épica: \`$epic\`" "$t" && grep -q "^\*\*Fundaciones y cierre\*\*: $sf\$" "$t" && grep -q "scripts/jira-sync.sh stage in-progress RS-n" "$t" && grep -q "stage in-review RS-n" "$t" && grep -q "stage en-develop RS-n" "$t" && grep -q "stage qa-ok RS-n" "$t" && grep -q "El título del PR lleva las claves RS-n" "$t"'
check "el resumen lista las claves" 'grep -q "  $epic  Epic  003 Cuestionario de prueba (M3b)" <<< "$out" && grep -q "  $s1  Story  Responder el cuestionario" <<< "$out"'
check "el token no se imprime" '! grep -qF "$TOKEN" <<< "$out$err"'

# --- idempotencia ---------------------------------------------------------------------------------------------------
after="$(sum)"; : > "$STUB_DIR/calls"
runc "$work/specs/003-prueba" --apply
check "re-ejecutar no crea nada ni cambia los archivos (sin claves duplicadas)" '[ "$(posts)" = 0 ] && [ "$(sum)" = "$after" ] && grep -q "épica 0 creadas + 1 existente; historias 0 creadas + 3 existentes; subtareas 0 creadas + 7 existentes" <<< "$out"'
runc "$work/specs/003-prueba" --apply
check "tres ejecuciones: todavía una sola línea **Jira**, una sección ## Jira y una clave por encabezado" '[ "$(grep -c "^\*\*Jira\*\*:" "$work/specs/003-prueba/spec.md")" = 1 ] && [ "$(grep -c "^## Jira\$" "$work/specs/003-prueba/tasks.md")" = 1 ] && ! grep -qE "\[RS-[0-9]+\] \[RS-" "$work/specs/003-prueba/"*.md'

# Claves perdidas de los archivos pero existentes en Jira: se reconocen por etiqueta + resumen, sin crear y recuperando las claves
rm -rf "$work/specs"; mkspec; : > "$STUB_DIR/calls"
runc "$work/specs/003-prueba" --apply
check "archivos sin claves + incidencias en Jira: no crea nada y las vuelve a escribir" '[ "$(posts)" = 0 ] && [ "$(created Subtask)" = 7 ] && grep -q "^\*\*Jira\*\*: $epic\$" "$work/specs/003-prueba/spec.md" && [ "$(grep -cE "^## Phase [0-9]+:.* \[RS-[0-9]+\]\$" "$work/specs/003-prueba/tasks.md")" = 7 ] && grep -q "^\*\*Fundaciones y cierre\*\*: $sf\$" "$work/specs/003-prueba/tasks.md"'

# Claves en los archivos pero Jira sin nada (p. ej. otra instancia): se confía en las claves
: > "$STUB_DIR/issues.jsonl"; : > "$STUB_DIR/calls"; after="$(sum)"
runc "$work/specs/003-prueba" --apply
check "claves ya escritas: no se crea nada aunque la búsqueda no las vea" '[ "$(posts)" = 0 ] && [ "$(sum)" = "$after" ]'

# Una fase añadida después solo crea la subtarea nueva
reset; mkspec; runc "$work/specs/003-prueba" --apply
printf '\n## Phase 7: Corrección tardía\n\n- [ ] T100 [US2] Arreglo\n' >> "$work/specs/003-prueba/tasks.md"
: > "$STUB_DIR/calls"; runc "$work/specs/003-prueba" --apply
check "fase nueva: solo se crea esa subtarea (bajo la historia 2) y recibe su clave" '[ "$(posts)" = 1 ] && [ "$(parent_of "Fase 7: Corrección tardía")" = "$(jq -r "select(.fields.summary==\"Adjuntar archivos\").key" "$STUB_DIR/issues.jsonl")" ] && grep -qE "^## Phase 7: Corrección tardía \[RS-[0-9]+\]\$" "$work/specs/003-prueba/tasks.md" && [ "$(grep -c "^## Jira\$" "$work/specs/003-prueba/tasks.md")" = 1 ]'

# Una sección ## Jira existente sin la clave de fundaciones la recibe sin duplicar la sección
reset; mkspec; printf '\n## Jira\n\nTexto propio.\n' >> "$work/specs/003-prueba/tasks.md"; runc "$work/specs/003-prueba" --apply
check "sección ## Jira preexistente: no se duplica y recibe la clave de fundaciones" '[ "$(grep -c "^## Jira\$" "$work/specs/003-prueba/tasks.md")" = 1 ] && grep -q "^\*\*Fundaciones y cierre\*\*: RS-" "$work/specs/003-prueba/tasks.md" && grep -q "Texto propio." "$work/specs/003-prueba/tasks.md"'

# Los números de spec se repiten entre productos del proyecto RS (appointment-hub f1c2b53: spec-004 adoptó una épica de
# MyNet): la búsqueda exige también la etiqueta mynet y nunca adopta la épica de otro producto.
reset; mkspec
printf '%s\n' '{"key":"RS-900","fields":{"summary":"003 Otro producto","labels":["spec-003","003-otro","appointment-hub"],"issuetype":{"name":"Epic"},"parent":null}}' >> "$STUB_DIR/issues.jsonl"
runc "$work/specs/003-prueba" --apply
check "búsqueda por spec-003 Y mynet" 'grep -q "^GET /rest/api/3/search/jql.*labels%20%3D%20%22spec-003%22.*labels%20%3D%20%22mynet%22" "$STUB_DIR/calls"'
check "casi igual: la épica spec-003 de otro producto no se adopta; se crea la de MyNet" '[ "$code" = 0 ] && [ "$(created Epic)" = 2 ] && ! grep -q "RS-900" "$work/specs/003-prueba/spec.md" && grep -qE "^\*\*Jira\*\*: RS-[0-9]+\$" "$work/specs/003-prueba/spec.md"'

# --- sin tasks.md -----------------------------------------------------------------------------------------------------
reset; mkspec sin-tasks; runc "$work/specs/003-prueba" --apply
check "sin tasks.md: solo épica e historias del spec (sin Fundaciones), no crea tasks.md" '[ "$code" = 0 ] && [ "$(created Epic)" = 1 ] && [ "$(created Story)" = 2 ] && [ "$(created Subtask)" = 0 ] && [ ! -e "$work/specs/003-prueba/tasks.md" ] && grep -q "no tiene tasks.md todavía" <<< "$out" && grep -qE "^### User Story 1 .* \[RS-[0-9]+\]\$" "$work/specs/003-prueba/spec.md"'
mkspec >/dev/null; : > "$STUB_DIR/calls"
# mkspec reescribe spec.md sin claves: se restauran con la ejecución siguiente
runc "$work/specs/003-prueba" --apply
check "tasks.md llega después: la re-ejecución crea la fundación y las 7 subtareas, nada repetido" '[ "$(created Epic)" = 1 ] && [ "$(created Story)" = 3 ] && [ "$(created Subtask)" = 7 ]'

# --- credenciales y fallos --------------------------------------------------------------------------------------------
reset; mkspec; before="$(sum)"
JIRA_SYNC_ENV_FILE="$work/no-existe.env" runc "$work/specs/003-prueba" --apply
check "sin credenciales: advierte, sale 0, no llama a Jira ni toca archivos" '[ "$code" = 0 ] && grep -q "sin credenciales" <<< "$err" && [ ! -s "$STUB_DIR/calls" ] && [ "$(sum)" = "$before" ]'
JIRA_BASE_URL=https://example.atlassian.net JIRA_EMAIL=a@b.c JIRA_API_TOKEN=$TOKEN JIRA_SYNC_ENV_FILE="$work/no-existe.env" runc "$work/specs/003-prueba"
check "credenciales por variables de entorno también valen" '[ "$code" = 0 ] && grep -q "modo simulación" <<< "$out"'
touch "$STUB_DIR/search-500"; runc "$work/specs/003-prueba" --apply
check "Jira 500 al consultar: advierte, sale 0, no escribe nada" '[ "$code" = 0 ] && grep -q "HTTP 500" <<< "$err" && [ "$(posts)" = 0 ] && [ "$(sum)" = "$before" ]'
rm "$STUB_DIR/search-500"; touch "$STUB_DIR/offline"; runc "$work/specs/003-prueba" --apply
check "sin conexión: advierte, sale 0" '[ "$code" = 0 ] && grep -q "HTTP 000" <<< "$err" && [ "$(sum)" = "$before" ]'
rm "$STUB_DIR/offline"; touch "$STUB_DIR/create-400"; runc "$work/specs/003-prueba" --apply
check "fallo al crear la épica: advierte, sale 0, nada cuelga de ella y los archivos no cambian" '[ "$code" = 0 ] && grep -q "no se pudo crear Epic" <<< "$err" && [ "$(posts)" = 1 ] && [ "$(sum)" = "$before" ] && grep -q "1 con error" <<< "$out"'
check "el token no se imprime ni con fallos" '! grep -qF "$TOKEN" <<< "$out$err"'
rm "$STUB_DIR/create-400"

# --- argumentos inválidos ---------------------------------------------------------------------------------------------
reset; mkspec
for args in "" "$work/no-existe" "$work/specs/003-prueba --rara" "$work/specs/003-prueba otro"; do
  # shellcheck disable=SC2086
  rc="$("$script" $args > /dev/null 2>&1; echo $?)"
  check "argumentos inválidos («$args») salen con 2" '[ "$rc" = 2 ]'
done
mkdir -p "$work/specs/004-vacio"; rc="$("$script" "$work/specs/004-vacio" > /dev/null 2>&1; echo $?)"
check "directorio sin spec.md sale con 2" '[ "$rc" = 2 ]'
mkdir -p "$work/specs/sin-numero"; : > "$work/specs/sin-numero/spec.md"; rc="$("$script" "$work/specs/sin-numero" > /dev/null 2>&1; echo $?)"
check "directorio sin número de spec sale con 2" '[ "$rc" = 2 ]'
check "--help imprime solo la cabecera (sin código)" '[ "$("$script" --help 2>&1 | grep -c "^set -uo")" = 0 ]'

if [ "$failures" -gt 0 ]; then printf '%d de %d comprobaciones fallaron\n' "$failures" "$cases" >&2; exit 1; fi
printf 'jira-plan: %d comprobaciones correctas\n' "$cases"
