#!/usr/bin/env bash
# Refleja en Jira (proyecto RS, programasemilla.atlassian.net) en qué etapa de entrega está el trabajo.
#
#   scripts/jira-sync.sh stage <etapa> <RS-n>... [--range <rango git>] [--comment <texto>] [--version <nombre>]
#                        [--no-rollup] [--dry-run] [--strict]
#   scripts/jira-sync.sh keys <rango git | ->      # claves RS-n citadas en los mensajes del rango (o en stdin)
#
# Etapas (solo avanzan, nunca retroceden; Closed no se toca):
#   in-progress  In Progress            se implementa (rama o fase en curso)
#   in-review    In Review              PR abierto hacia develop
#   en-develop   In Review + en-develop fusionado en develop (QA de caja negra en curso)
#   qa-ok        In Review + qa-ok      la fila de QA quedó Done y sus defectos reflejados
#   en-main      Resolved + en-main     fusionado en main (despliegue en curso o fallido)
#   produccion   Done + en-produccion   desplegado con smoke correcto; añade la Fix Version «MyNet AAAA-MM-DD»
# Cada etapa tiene un rango (1..6); el estado de una incidencia es el mayor entre su estado (To Do 0, In Progress 1,
# In Review 2, Resolved 5, Done 6) y sus etiquetas (en-develop 3, qa-ok 4, en-main 5; en-produccion no cuenta por sí sola: se escribe antes de la transición a Done). Una etapa de
# rango menor o igual que el actual no retrocede nada (repetirla es inocua). El flujo de RS permite saltar entre
# cualquier par de estados, así que el avance solo lo garantiza este script.
# Rollup: tras aplicar las claves, cada padre (historia, épica) toma la etapa mínima de sus hijos (ignora Closed); si
# alguno ya empezó y otro no, queda In Progress.
# Mejor esfuerzo: un fallo de Jira o credenciales ausentes advierten por stderr y salen con 0 (nunca bloquean un
# despliegue ni una sesión). Solo los argumentos inválidos salen con 2.
# --dry-run lee Jira pero no escribe: imprime «SE HARÍA …» por cada escritura.
# --strict: sale con 1 si hubo cualquier aviso (sin credenciales, una lectura o escritura fallida, una transición que no
# existe). Sin él, todo aviso sale con 0 (mejor esfuerzo). El job `jira` de deploy-gcp.yml lo usa para saber si un
# despliegue quedó reflejado y puede servir de base al siguiente (scripts/jira-deploy-range.sh).
# Credenciales: variables JIRA_BASE_URL, JIRA_EMAIL y JIRA_API_TOKEN, o el archivo ${JIRA_SYNC_ENV_FILE:-~/.config/
# jira-programasemilla.env} (modo 600, nunca en el repositorio). El token nunca se imprime.
set -uo pipefail

PROJECT_KEY="RS"
VERSION_PREFIX="MyNet"
ENV_FILE="${JIRA_SYNC_ENV_FILE:-${QA_JIRA_ENV_FILE:-$HOME/.config/jira-programasemilla.env}}"

strict=0
# A warning is recorded in a file, not a variable: many warn calls run inside $(…) subshells (Codex review).
warn_flag="$(mktemp)"; rm -f "$warn_flag"
warn() { printf 'jira-sync: %s\n' "$*" >&2; : > "$warn_flag"; }
# Every exit after the options are read goes through here: --strict turns any warning into exit 1.
finish() { local w=0; [ ! -e "$warn_flag" ] || w=1; rm -f "$warn_flag"; if [ "$strict" = 1 ] && [ "$w" = 1 ]; then exit 1; fi; exit 0; }
usage() { sed -n '3,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { warn "$*"; rm -f "$warn_flag"; exit 2; }

status_rank() { case "$1" in "To Do") echo 0 ;; "In Progress") echo 1 ;; "In Review") echo 2 ;; Resolved) echo 5 ;; Done) echo 6 ;; Closed) echo 99 ;; *) echo 0 ;; esac; }
label_rank() { case "$1" in en-develop) echo 3 ;; qa-ok) echo 4 ;; en-main) echo 5 ;; *) echo 0 ;; esac; }  # en-produccion no puntúa: es solo la marca; Done lo decide el estado
stage_info() { # <etapa> → «rango|estado|etiqueta»
  case "$1" in
    in-progress) echo "1|In Progress|" ;;
    in-review) echo "2|In Review|" ;;
    en-develop) echo "3|In Review|en-develop" ;;
    qa-ok) echo "4|In Review|qa-ok" ;;
    en-main) echo "5|Resolved|en-main" ;;
    produccion) echo "6|Done|en-produccion" ;;
    *) return 1 ;;
  esac
}
rank_stage() { case "$1" in 1) echo in-progress ;; 2) echo in-review ;; 3) echo en-develop ;; 4) echo qa-ok ;; 5) echo en-main ;; 6) echo produccion ;; esac; }

# Claves RS-n completas: ni «PRS-7», ni «RS-12abc», ni «RS-1» dentro de «RS-10».
extract_keys() { grep -oP "(?<![A-Za-z0-9_-])${PROJECT_KEY}-[0-9]+(?![0-9A-Za-z_-])" | sort -u -t- -k2,2n; }

# --- Argumentos -------------------------------------------------------------------------------------------------
cmd="${1:-}"
[ -n "$cmd" ] || usage
shift
case "$cmd" in
  -h | --help) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  keys)
    [ $# -eq 1 ] || usage
    if [ "$1" = "-" ]; then extract_keys; else git log --format=%B "$1" | extract_keys; fi
    exit 0 ;;
  stage) ;;
  *) usage ;;
esac

[ $# -ge 1 ] || usage
stage="$1"; shift
stage_info "$stage" > /dev/null || die "etapa desconocida: $stage"

keys=(); range=""; comment=""; version="${VERSION_PREFIX} $(date -u +%F)"; rollup=1; dry_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --range) [ $# -ge 2 ] || usage; range="$2"; shift 2 ;;
    --comment) [ $# -ge 2 ] || usage; comment="$2"; shift 2 ;;
    --version) [ $# -ge 2 ] || usage; version="$2"; shift 2 ;;
    --no-rollup) rollup=0; shift ;;
    --dry-run) dry_run=1; shift ;;
    --strict) strict=1; shift ;;
    RS-[0-9]*) [[ "$1" =~ ^RS-[0-9]+$ ]] || die "clave inválida: $1"; keys+=("$1"); shift ;;
    *) usage ;;
  esac
done
if [ -n "$range" ]; then
  while IFS= read -r k; do [ -n "$k" ] && keys+=("$k"); done < <(git log --format=%B "$range" | extract_keys)
fi
if [ "${#keys[@]}" -eq 0 ]; then echo "jira-sync: sin claves ${PROJECT_KEY}-n, nada que hacer"; exit 0; fi
mapfile -t keys < <(printf '%s\n' "${keys[@]}" | sort -u -t- -k2,2n)

# --- Credenciales y cliente -------------------------------------------------------------------------------------
if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
  # shellcheck disable=SC1090
  if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
fi
if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
  warn "sin credenciales de Jira (JIRA_BASE_URL, JIRA_EMAIL, JIRA_API_TOKEN o $ENV_FILE): se omite"
  finish
fi
for tool in curl jq; do command -v "$tool" > /dev/null 2>&1 || { warn "falta $tool: se omite"; finish; }; done
base_url="${JIRA_BASE_URL%/}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp" "$warn_flag"' EXIT
chmod 700 "$tmp"
# Las credenciales van a curl en un archivo privado, nunca en su línea de comandos ni en ninguna salida.
printf 'header = "Authorization: Basic %s"\n' "$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')" > "$tmp/auth"
chmod 600 "$tmp/auth"
unset JIRA_API_TOKEN

http_code=""
jira() { # <método> <ruta> [<archivo json>]: cuerpo en $tmp/resp, estado en $http_code (000 si no hubo conexión)
  local args=(-sS --connect-timeout 10 --max-time 30 -K "$tmp/auth" -o "$tmp/resp" -w '%{http_code}' -X "$1" -H 'Accept: application/json')
  if [ -n "${3:-}" ]; then args+=(-H 'Content-Type: application/json' --data-binary "@$3"); fi
  http_code="$(curl "${args[@]}" "${base_url}$2" 2> "$tmp/err")" || { http_code=000; : > "$tmp/resp"; }
}
jira_error() { jq -r '[(.errorMessages // [])[], ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' "$tmp/resp" 2> /dev/null || true; }
jwrite() { # <descripción> <método> <ruta> <json> <código esperado>: respeta --dry-run; devuelve 1 si falla
  if [ "$dry_run" = 1 ]; then echo "SE HARÍA: $1"; return 0; fi
  printf '%s' "$4" > "$tmp/body.json"
  jira "$2" "$3" "$tmp/body.json"
  if [ "$http_code" != "$5" ]; then warn "$1 falló (HTTP $http_code): $(jira_error)"; return 1; fi
}

S_STATUS=""; S_LABELS=""; S_PARENT=""; S_FIXV=0
fetch_issue() { # <clave>: llena S_STATUS, S_LABELS, S_PARENT y S_FIXV (cuántas Fix Versions tiene)
  S_STATUS=""; S_LABELS=""; S_PARENT=""; S_FIXV=0
  jira GET "/rest/api/3/issue/$1?fields=status,labels,parent,fixVersions"
  if [ "$http_code" != 200 ]; then warn "$1: no se pudo leer (HTTP $http_code)"; return 1; fi
  S_STATUS="$(jq -r '.fields.status.name' "$tmp/resp")"
  S_LABELS="$(jq -r '(.fields.labels // []) | join(" ")' "$tmp/resp")"
  S_PARENT="$(jq -r '.fields.parent.key // empty' "$tmp/resp")"
  S_FIXV="$(jq -r '(.fields.fixVersions // []) | length' "$tmp/resp")"
}
rank_of() { # <estado> <etiquetas>: el mayor entre el estado y sus etiquetas de etapa
  local r l lr; r="$(status_rank "$1")"
  for l in $2; do lr="$(label_rank "$l")"; [ "$lr" -gt "$r" ] && r="$lr"; done
  echo "$r"
}

version_ready=0
ensure_version() {
  [ "$version_ready" = 1 ] && return 0
  jira GET "/rest/api/3/project/${PROJECT_KEY}/versions"
  if [ "$http_code" != 200 ]; then warn "no se pudieron leer las versiones (HTTP $http_code)"; return 1; fi
  if ! jq -e --arg n "$version" 'map(select(.name == $n)) | length > 0' "$tmp/resp" > /dev/null; then
    jwrite "crear la versión «$version»" POST "/rest/api/3/version" \
      "$(jq -nc --arg n "$version" --arg p "$PROJECT_KEY" --arg d "$(date -u +%F)" '{name: $n, project: $p, released: true, releaseDate: $d}')" 201 || return 1
  fi
  version_ready=1
}

add_label() { # <clave> <etiqueta>: añade la etiqueta si falta; 1 si no escribió nada o falló
  [ -n "$2" ] || return 1
  if grep -qwF -- "$2" <<< "$S_LABELS"; then return 1; fi
  jwrite "$1: etiqueta $2" PUT "/rest/api/3/issue/$1" "$(jq -nc --arg l "$2" '{update: {labels: [{add: $l}]}}')" 204
}

apply_stage() { # <clave> <etapa> [<comentario>]: avanza una incidencia; llena S_PARENT
  local key="$1" st="$2" note="${3:-}" info r s l cur from changed=0 repair=0
  info="$(stage_info "$st")"; IFS='|' read -r r s l <<< "$info"
  fetch_issue "$key" || return 0
  cur="$(rank_of "$S_STATUS" "$S_LABELS")"; from="$S_STATUS"
  # Done y Closed son definitivos: un Done puesto a mano (sin nuestra etiqueta) no se reetiqueta ni recibe una Fix
  # Version con la fecha de hoy cada vez que su clave reaparece en el historial de main. Excepción: un Done con
  # nuestra etiqueta en-produccion pero sin ninguna Fix Version es una publicación a medias; se completa (solo si no
  # tiene ninguna, para no asignarle un lanzamiento posterior).
  if [ "$S_STATUS" = Done ] && [ "$st" = produccion ] && grep -qwF en-produccion <<< "$S_LABELS" && [ "$S_FIXV" = 0 ]; then
    repair=1
  elif [ "$cur" -gt "$r" ] || [ "$S_STATUS" = Done ] || [ "$S_STATUS" = Closed ]; then
    echo "$key: omitido (ya está más adelante: $from)"; return 0
  fi
  # En producción la etiqueta va antes de la transición: si algo falla a medias queda un rastro propio y el reintento
  # puede completar lo que falte.
  if [ "$st" = produccion ]; then add_label "$key" "$l" && changed=1; fi
  if [ "$repair" = 0 ] && [ "$S_STATUS" != "$s" ] && [ "$(status_rank "$S_STATUS")" -lt "$(status_rank "$s")" ]; then
    jira GET "/rest/api/3/issue/$key/transitions"
    local tid; tid="$(jq -r --arg n "$s" '[.transitions[]? | select(.to.name == $n) | .id][0] // empty' "$tmp/resp")"
    if [ -z "$tid" ]; then warn "$key: no hay transición hacia «$s» desde «$from»"; return 0; fi
    jwrite "$key: $from → $s" POST "/rest/api/3/issue/$key/transitions" "$(jq -nc --arg id "$tid" '{transition: {id: $id}}')" 204 || return 0
    changed=1
  fi
  if [ "$st" != produccion ]; then add_label "$key" "$l" && changed=1; fi
  if { [ "$changed" = 1 ] || [ "$repair" = 1 ]; } && [ "$st" = produccion ] && ensure_version; then
    jwrite "$key: Fix Version «$version»" PUT "/rest/api/3/issue/$key" \
      "$(jq -nc --arg v "$version" '{update: {fixVersions: [{add: {name: $v}}]}}')" 204 || true
  fi
  if [ "$changed" = 1 ] && [ "$repair" = 0 ] && [ -n "$note" ]; then
    jwrite "$key: comentario" POST "/rest/api/3/issue/$key/comment" \
      "$(jq -nc --arg t "$note" '{body: {type: "doc", version: 1, content: [{type: "paragraph", content: [{type: "text", text: $t}]}]}}')" 201 || true
  fi
  if [ "$repair" = 1 ]; then echo "$key: completada la publicación a producción"
  elif [ "$changed" = 1 ]; then echo "$key: $from → $st"; else echo "$key: sin cambios ($from)"; fi
}

rollup_parent() { # <padre>: lleva al padre a la etapa mínima de sus hijos; llena S_PARENT con el abuelo
  local p="$1" jql min=99 max=-1 n=0 status labels r
  jql="parent = $p"
  local token="" rows=""
  while :; do
    jira GET "/rest/api/3/search/jql?jql=$(jq -rn --arg q "$jql" '$q | @uri')&fields=status,labels&maxResults=100${token:+&nextPageToken=$token}"
    if [ "$http_code" != 200 ]; then warn "$p: no se pudieron leer sus hijos (HTTP $http_code)"; S_PARENT=""; return 0; fi
    rows+="$(jq -r '.issues[]? | [.fields.status.name, ((.fields.labels // []) | join(" "))] | @tsv' "$tmp/resp")"$'\n'
    token="$(jq -r 'if .isLast == true then empty else (.nextPageToken // empty) end' "$tmp/resp")"
    [ -n "$token" ] || break
  done
  while IFS=$'\t' read -r status labels; do
    [ -n "$status" ] || continue
    [ "$status" = Closed ] && continue
    r="$(rank_of "$status" "$labels")"; n=$((n + 1))
    [ "$r" -lt "$min" ] && min="$r"; [ "$r" -gt "$max" ] && max="$r"
  done <<< "$rows"
  S_PARENT=""
  [ "$n" -gt 0 ] || return 0
  [ "$min" -eq 0 ] && [ "$max" -ge 1 ] && min=1
  if [ "$min" -ge 1 ]; then apply_stage "$p" "$(rank_stage "$min")" ""; else fetch_issue "$p" || true; fi
}

has_children() { # <clave>: yes | no | error (una consulta fallida no se confunde con «sin hijos»)
  jira GET "/rest/api/3/search/jql?jql=$(jq -rn --arg q "parent = $1" '$q | @uri')&fields=status&maxResults=1"
  if [ "$http_code" != 200 ]; then warn "$1: no se pudieron leer sus hijos (HTTP $http_code)"; echo error; return 0; fi
  if [ "$(jq -r '(.issues // []) | length' "$tmp/resp")" -gt 0 ]; then echo yes; else echo no; fi
}

# --- Aplicación -------------------------------------------------------------------------------------------------
# Con rollup, la etapa de una historia o una épica (una clave con hijos) NO se aplica directamente aunque su clave venga
# en el título del PR: se deriva del mínimo de sus hijos, como cualquier otro padre. Un PR que lleva la clave de su fase
# y la de su historia no puede adelantar la historia mientras otra fase sigue en To Do (apply_stage nunca retrocede, así
# que un adelanto indebido no se corregiría después). Si no se pueden leer sus hijos, no se toca.
parents=()
for k in "${keys[@]}"; do
  S_PARENT=""
  if [ "$rollup" = 1 ]; then
    kids="$(has_children "$k")"
    case "$kids" in
      yes) echo "$k: tiene hijos; su etapa se deriva de ellos"; parents+=("$k"); continue ;;
      error) echo "$k: omitido (no se pudo comprobar si tiene hijos)"; continue ;;
    esac
  fi
  apply_stage "$k" "$stage" "$comment"
  [ -n "$S_PARENT" ] && parents+=("$S_PARENT")
done

if [ "$rollup" = 1 ]; then
  # Un ancestro se reevalúa cada vez que un descendiente suyo avanza (puede estar ya procesado): solo se evita
  # duplicarlo mientras sigue pendiente en la cola. La jerarquía es un árbol, así que termina.
  queue=()
  for p in ${parents[@]+"${parents[@]}"}; do
    [[ " ${queue[*]-} " == *" $p "* ]] || queue+=("$p")
  done
  while [ "${#queue[@]}" -gt 0 ]; do
    p="${queue[0]}"; queue=("${queue[@]:1}")
    rollup_parent "$p"
    if [ -n "$S_PARENT" ] && [[ " ${queue[*]-} " != *" $S_PARENT "* ]]; then queue+=("$S_PARENT"); fi
  done
fi
finish
