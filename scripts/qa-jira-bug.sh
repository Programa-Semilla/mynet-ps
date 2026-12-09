#!/usr/bin/env bash
# Refleja un defecto de QA de caja negra (qa/defects/<ID>.md) como bug en Jira (constitución XIX) y mueve ese bug según
# la regresión.
#
#   scripts/qa-jira-bug.sh <qa/defects/BUG-….md> [--commit <sha>] [--branch <rama>] [--dry-run]
#   scripts/qa-jira-bug.sh --transition <Done|"In Progress"> --comment <texto> <qa/defects/BUG-….md>
#   scripts/qa-jira-bug.sh --mirror-state <qa/defects/BUG-….md>
#
# Proyecto RS (programasemilla.atlassian.net), tipo Bug (10010, sin padre): summary «<ID>: <title>», descripción ADF
# (severidad, funcionalidad, precondiciones, pasos, esperado, obtenido, evidencias y la ruta del defecto en su rama),
# Product «MyNet», Product Version «<product_version_base de qa/config/target.yml>+<sha corto de la
# compilación probada>», prioridad según la severidad (Critical→Highest, High→High, Medium→Medium, Low→Low; Info nunca
# se refleja) y etiquetas `qa-blackbox`, el slug de la funcionalidad y `mynet`.
#   --commit      la compilación probada; sin él se toma del «commit under test» del frontmatter del defecto o de los
#                 registros de ejecución/informe que cita. Falla si no la encuentra.
#   --branch      la rama donde vive el defecto (por defecto, la rama actual de su checkout).
#   --dry-run     imprime el JSON que se enviaría; no usa la red ni credenciales ni toca el defecto.
#   --transition  mueve el bug de `jira_issue` a Done (ya no se reproduce) o In Progress (sigue reproduciéndose) con la
#                 transición cuyo destino se llama exactamente así, y añade --comment como comentario. Si ya está en
#                 ese estado, solo comenta. Imprime «<clave> <estado>». Sin `jira_issue` sale con 1.
#   --mirror-state  sin red ni credenciales: imprime «mirrored <clave>» (jira_issue con valor), «info» (severidad Info
#                 sin clave: nunca se refleja) o «pending» (por reflejar). Vacío = la misma regla que usa el reflejo:
#                 sin el campo, «», "", '', ~ o null (cualquier caja). Defecto ilegible → 1.
# Idempotente: si el frontmatter ya tiene `jira_issue`, no llama a Jira; si no, busca en RS (JQL summary ~ "<ID>",
# luego filtra el prefijo exacto «<ID>: ») antes de crear. Escribe la clave en `jira_issue: "RS-123"` (entre comillas)
# e imprime solo «<clave> <url>».
# Credenciales: variables JIRA_BASE_URL, JIRA_EMAIL y JIRA_API_TOKEN; si falta alguna, el archivo
# ${QA_JIRA_ENV_FILE:-~/.config/jira-programasemilla.env} (modo 600, nunca en el repositorio). Sin ellas avisa
# «Jira: sin credenciales; defecto no reflejado (<ID>)» por stderr, sale con 0 y no toca el defecto (la compuerta de
# publicación lo sigue señalando). El token nunca se imprime ni va en la línea de órdenes.
# Salida: 0 bien (o defecto Info, o sin credenciales); 1 error; 2 argumentos.
set -euo pipefail

PROJECT_KEY="RS"
BUG_TYPE_ID="10010"
PRODUCT_FIELD="customfield_10044"   # «Product» (opción)
PRODUCT_VALUE="MyNet"
REPO_LABEL="mynet"
VERSION_FIELD="customfield_10045"   # «Product Version» (texto)
ENV_FILE="${QA_JIRA_ENV_FILE:-$HOME/.config/jira-programasemilla.env}"

usage() { sed -n '5,7p' "${BASH_SOURCE[0]}" | sed 's/^# *//' >&2; exit 2; }
die() { printf 'qa-jira-bug: %s\n' "$*" >&2; exit 1; }

defect=""; commit=""; branch=""; dry_run=0; transition=""; comment=""; has_comment=0; mirror_state=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mirror-state) mirror_state=1; shift ;;
    --transition) [ $# -ge 2 ] || usage; transition="$2"; shift 2 ;;
    --comment) [ $# -ge 2 ] || usage; comment="$2"; has_comment=1; shift 2 ;;
    --commit) [ $# -ge 2 ] || usage; commit="$2"; shift 2 ;;
    --branch) [ $# -ge 2 ] || usage; branch="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -h | --help) sed -n '2,31p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) usage ;;
    *) [ -z "$defect" ] || usage; defect="$1"; shift ;;
  esac
done
[ -n "$defect" ] || usage
if [ "$mirror_state" = 1 ]; then
  # shellcheck disable=SC2015 # usage exits
  [ -z "$transition" ] && [ "$has_comment" = 0 ] && [ -z "$commit" ] && [ -z "$branch" ] && [ "$dry_run" = 0 ] || usage
fi
if [ -n "$transition" ] || [ "$has_comment" = 1 ]; then
  case "$transition" in Done | "In Progress") ;; *) usage ;; esac
  # shellcheck disable=SC2015 # usage exits
  [ "$has_comment" = 1 ] && [ -n "$comment" ] || usage
  # shellcheck disable=SC2015 # usage exits
  [ -z "$commit" ] && [ -z "$branch" ] && [ "$dry_run" = 0 ] || usage
fi
[ -f "$defect" ] || die "no existe el defecto $defect"
command -v jq >/dev/null 2>&1 || die "falta jq"

defect_abs="$(cd "$(dirname "$defect")" && pwd)/$(basename "$defect")"
case "$defect_abs" in
  */qa/defects/*.md) root="${defect_abs%/qa/defects/*}" ;;
  *) die "el defecto debe estar en <repositorio>/qa/defects/: $defect" ;;
esac
rel="qa/defects/$(basename "$defect_abs")"

# --- Lectura del defecto -----------------------------------------------------------------------------------------
frontmatter() { # prints the frontmatter block (without the --- lines), or nothing
  awk '{ sub(/\r$/, "") } NR == 1 { if ($0 != "---") exit; next } $0 == "---" { exit } { print }' "$1"
}
fm_value() { # <file> <key>: the value of <key>, unquoted, without a trailing «# comment»
  frontmatter "$1" | awk -v key="$2" -v q="'" '
    match(tolower($0), "^[ \t]*" key "[ \t]*:") {
      v = substr($0, RLENGTH + 1)
      sub(/[ \t]+#.*$/, "", v); gsub(/^[ \t]+|[ \t]+$/, "", v)
      if (v ~ /^".*"$/ || v ~ ("^" q ".*" q "$")) v = substr(v, 2, length(v) - 2)
      print v; exit
    }'
}
section() { # <file> <heading>: the body of «## <heading>» up to the next «## », without surrounding blank lines
  awk -v h="$2" '
    { sub(/\r$/, "") }
    /^## / { if (on) exit; t = substr($0, 4); gsub(/[ \t]+$/, "", t); if (tolower(t) == tolower(h)) on = 1; next }
    on { buf[++n] = $0 }
    END {
      s = 1; while (s <= n && buf[s] ~ /^[ \t]*$/) s++
      e = n; while (e >= s && buf[e] ~ /^[ \t]*$/) e--
      for (i = s; i <= e; i++) print buf[i]
    }' "$1"
}
empty_value() { case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in "" | "~" | null) return 0 ;; esac; return 1; }

[ -n "$(frontmatter "$defect_abs")" ] || die "$rel no tiene frontmatter («---» en la primera línea; qa/CLAUDE.md, «Defect format»)"
id="$(fm_value "$defect_abs" id)"; id="${id:-$(basename "$defect_abs" .md)}"
title="$(fm_value "$defect_abs" title)"
severity="$(fm_value "$defect_abs" severity)"
qa_priority="$(fm_value "$defect_abs" priority)"
feature="$(fm_value "$defect_abs" feature)"
test_case="$(fm_value "$defect_abs" related_test_case)"
reproducibility="$(fm_value "$defect_abs" reproducibility)"
environment="$(fm_value "$defect_abs" environment)"
qa_status="$(fm_value "$defect_abs" status)"
existing="$(fm_value "$defect_abs" jira_issue)"

if [ "$mirror_state" = 1 ]; then # the register skill's «still to mirror?» check: the same reading as below
  if ! empty_value "$existing"; then printf 'mirrored %s\n' "$existing"
  elif [ "$(printf '%s' "$severity" | tr '[:upper:]' '[:lower:]')" = info ]; then echo info
  else echo pending
  fi
  exit 0
fi

[[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "id no válido en $rel: «$id»"

# --- Jira: credenciales y llamadas ----------------------------------------------------------------------------------
load_credentials() { # environment first, then the env file; none → notice on stderr, exit 0, defect untouched
  if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
    # shellcheck disable=SC1090
    if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
  fi
  if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
    printf 'Jira: sin credenciales; defecto no reflejado (%s)\n' "$id" >&2
    exit 0
  fi
  command -v curl >/dev/null 2>&1 || die "falta curl"
  base_url="${JIRA_BASE_URL%/}"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  chmod 700 "$tmp"
  # The credentials go to curl in a private config file, never on its command line (visible in ps) or in any output.
  printf 'header = "Authorization: Basic %s"\n' "$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')" > "$tmp/auth"
  chmod 600 "$tmp/auth"
  unset JIRA_API_TOKEN
}
http_code=""
jira() { # <method> <path> [<json body file>]: body in $tmp/resp, status in $http_code
  local args=(-sS -K "$tmp/auth" -o "$tmp/resp" -w '%{http_code}' -X "$1" -H 'Accept: application/json')
  if [ -n "${3:-}" ]; then args+=(-H 'Content-Type: application/json' --data-binary "@$3"); fi
  http_code="$(curl "${args[@]}" "${base_url}$2")" || die "no se pudo conectar con ${base_url} ($1 $2)"
}
jira_error() { jq -r '[(.errorMessages // [])[], ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' "$tmp/resp" 2>/dev/null || true; }

# --- --transition: mover el bug reflejado y comentar ------------------------------------------------------------------
if [ -n "$transition" ]; then
  empty_value "$existing" && die "$rel no tiene jira_issue: refléjalo primero (scripts/qa-jira-bug.sh $rel)"
  [[ "$existing" =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || die "jira_issue no válido en $rel: «$existing»"
  load_credentials
  jira GET "/rest/api/3/issue/${existing}?fields=status"
  [ "$http_code" = 200 ] || die "no se pudo leer ${existing} (HTTP $http_code): $(jira_error)"
  current="$(jq -r '.fields.status.name // empty' "$tmp/resp")"
  if [ "$current" != "$transition" ]; then
    jira GET "/rest/api/3/issue/${existing}/transitions"
    [ "$http_code" = 200 ] || die "no se pudieron leer las transiciones de ${existing} (HTTP $http_code): $(jira_error)"
    tid="$(jq -r --arg n "$transition" '[.transitions[]? | select(.to.name == $n) | .id][0] // empty' "$tmp/resp")"
    [ -n "$tid" ] || die "${existing} (${current:-?}) no tiene una transición a «${transition}»"
    jq -nc --arg id "$tid" '{transition: {id: $id}}' > "$tmp/transition.json"
    jira POST "/rest/api/3/issue/${existing}/transitions" "$tmp/transition.json"
    [ "$http_code" = 204 ] || die "Jira rechazó mover ${existing} a «${transition}» (HTTP $http_code): $(jira_error)"
  fi
  jq -n --arg c "$comment" '{body: {type: "doc", version: 1, content: [
      $c | split("\n")[] | select(test("\\S")) | {type: "paragraph", content: [{type: "text", text: .}]}]}}' > "$tmp/comment.json"
  jira POST "/rest/api/3/issue/${existing}/comment" "$tmp/comment.json"
  [ "$http_code" = 201 ] || die "Jira rechazó el comentario en ${existing} (HTTP $http_code): $(jira_error)"
  printf '%s %s\n' "$existing" "$transition"
  exit 0
fi

[ -n "$title" ] || die "$rel no tiene title"
case "$(printf '%s' "$severity" | tr '[:upper:]' '[:lower:]')" in
  critical) priority="Highest" ;;
  high) priority="High" ;;
  medium) priority="Medium" ;;
  low) priority="Low" ;;
  info) echo "qa-jira-bug: ${id} es Info (observación sin confirmar): no se refleja en Jira." >&2; exit 0 ;;
  *) die "severity no válida en $rel: «$severity» (Critical | High | Medium | Low | Info)" ;;
esac

if ! empty_value "$existing" && [ "$dry_run" = 0 ]; then
  # Already mirrored: no network. The base URL is read from the env file without loading the token.
  site="${JIRA_BASE_URL:-}"
  # A missing env file is fine here (deep review C2): the default site is used.
  if [ -z "$site" ] && [ -f "$ENV_FILE" ]; then
    site="$(sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}JIRA_BASE_URL=//p' "$ENV_FILE" 2>/dev/null | head -1 | tr -d "\"'" || true)"
  fi
  site="${site:-https://programasemilla.atlassian.net}"
  printf '%s %s\n' "$existing" "${site%/}/browse/${existing}"
  exit 0
fi
empty_value "$existing" || echo "qa-jira-bug: ${id} ya está reflejado como ${existing} (jira_issue); --dry-run muestra el payload igualmente." >&2

# --- Versión del producto: <base>+<sha corto> ----------------------------------------------------------------------
target="$root/qa/config/target.yml"
[ -f "$target" ] || die "no existe $target"
base="$(sed -n 's/^[[:space:]]*product_version_base:[[:space:]]*//p' "$target" | head -1 | sed -e 's/[[:space:]]#.*$//' -e "s/^[\"']//" -e "s/[\"'][[:space:]]*$//" -e 's/[[:space:]]*$//')"
[ -n "$base" ] || die "falta product_version_base en qa/config/target.yml"

find_commit() { # stdin: text; prints the first hex sha (7–40, with a digit) that follows the word «commit»
  grep -oiE 'commit[a-z ()_:=`*"-]{0,40}[0-9a-f]{7,40}' | grep -oiE '[0-9a-f]{7,40}$' | grep -E '[0-9]' | head -1 || true
}
if [ -z "$commit" ]; then
  commit="$(frontmatter "$defect_abs" | find_commit)"
fi
if [ -z "$commit" ]; then
  while IFS= read -r ref; do
    [ -f "$root/$ref" ] || continue
    commit="$(find_commit < "$root/$ref")"
    [ -z "$commit" ] || break
  done < <(grep -oE 'qa/(executions|reports)/[^] )`"'"'"'>]+\.md' "$defect_abs" | awk '!seen[$0]++')
fi
[ -n "$commit" ] || die "no encuentro el commit probado en $rel ni en los registros que cita; pásalo con --commit <sha>"
commit="$(printf '%s' "$commit" | tr '[:upper:]' '[:lower:]')"
[[ "$commit" =~ ^[0-9a-f]{7,40}$ ]] || die "--commit no es un sha: «$commit»"
product_version="${base}+${commit:0:7}"

# --- Rama y enlace del defecto -------------------------------------------------------------------------------------
if [ -z "$branch" ]; then
  branch="$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
fi
link=""
if [ -n "$branch" ] && [ "$branch" != "HEAD" ]; then
  origin="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
  if [[ "$origin" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
    link="https://github.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}/blob/${branch}/${rel}"
  fi
fi

summary="${id}: ${title}"
[ "${#summary}" -le 255 ] || summary="${summary:0:254}…"
labels=("qa-blackbox")
if [ -n "$feature" ]; then labels+=("$(printf '%s' "$feature" | tr -c 'A-Za-z0-9._-' '-')"); fi
labels+=("$REPO_LABEL")

payload="$(jq -n \
  --arg project "$PROJECT_KEY" --arg itype "$BUG_TYPE_ID" --arg summary "$summary" --arg priority "$priority" \
  --arg pfield "$PRODUCT_FIELD" --arg product "$PRODUCT_VALUE" --arg vfield "$VERSION_FIELD" --arg version "$product_version" \
  --arg severity "$severity" --arg qa_priority "$qa_priority" --arg feature "$feature" --arg test_case "$test_case" \
  --arg reproducibility "$reproducibility" --arg environment "$environment" --arg qa_status "$qa_status" \
  --arg path "$rel" --arg branch "$branch" --arg link "$link" \
  --arg pre "$(section "$defect_abs" 'Preconditions')" --arg steps "$(section "$defect_abs" 'Steps to Reproduce')" \
  --arg expected "$(section "$defect_abs" 'Expected Result')" --arg actual "$(section "$defect_abs" 'Actual Result')" \
  --arg evidence "$(section "$defect_abs" 'Evidence')" \
  --args '
  def strip: sub("^\\s+"; "") | sub("\\s+$"; "");
  def txt(s): {type: "text", text: s};
  def heading(s): {type: "heading", attrs: {level: 3}, content: [txt(s)]};
  def kind: if test("^\\s*[-*+]\\s+\\S") then "b" elif test("^\\s*[0-9]+[.)]\\s+\\S") then "o" else "p" end;
  def unmark: sub("^\\s*([-*+]|[0-9]+[.)])\\s+"; "");
  # Markdown section -> ADF blocks: blank-line separated blocks; runs of «- x» / «1. x» lines become lists, other
  # lines paragraphs (line breaks kept). Inline markdown stays as text.
  def blocks(md):
    if (md | strip) == "" then [{type: "paragraph", content: [txt("(sin contenido)")]}]
    else [ md | splits("\\n[ \\t]*\\n") | select(strip != "")
           | [ split("\n")[] | select(test("\\S")) | {k: kind, t: .} ]
           | reduce .[] as $l ([]; if length > 0 and .[-1].k == $l.k then .[-1].items += [$l.t]
                                    else . + [{k: $l.k, items: [$l.t]}] end)
           | .[]
           | if .k == "p" then
               {type: "paragraph",
                content: [.items | to_entries[] | (if .key > 0 then {type: "hardBreak"} else empty end), txt(.value | strip)]}
             else
               {type: (if .k == "b" then "bulletList" else "orderedList" end),
                content: [.items[] | {type: "listItem", content: [{type: "paragraph", content: [txt(unmark | strip)]}]}]}
             end ]
    end;
  def item(lbl; value): if value == "" then empty
    else {type: "listItem", content: [{type: "paragraph", content: [{type: "text", text: (lbl + ": "), marks: [{type: "strong"}]}, txt(value)]}]} end;
  {fields: {
    project: {key: $project},
    issuetype: {id: $itype},
    summary: $summary,
    priority: {name: $priority},
    labels: $ARGS.positional,
    ($pfield): {value: $product},
    ($vfield): $version,
    description: {type: "doc", version: 1, content: ([
      {type: "paragraph", content: ([txt("Defecto de QA de caja negra reflejado desde ")]
        + [if $link != "" then {type: "text", text: $path, marks: [{type: "link", attrs: {href: $link}}]}
           else {type: "text", text: $path, marks: [{type: "code"}]} end]
        + (if $branch != "" and $branch != "HEAD" then [txt(" (rama "), {type: "text", text: $branch, marks: [{type: "code"}]}, txt(")")] else [] end)
        + [txt(". El archivo del defecto es el registro permanente; este bug lo refleja.")])},
      {type: "bulletList", content: [
        item("Severidad"; $severity), item("Prioridad de QA"; $qa_priority), item("Funcionalidad"; $feature),
        item("Caso de prueba"; $test_case), item("Reproducibilidad"; $reproducibility),
        item("Versión probada"; $version), item("Entorno"; $environment), item("Estado en QA"; $qa_status)]},
      heading("Precondiciones")] + blocks($pre)
      + [heading("Pasos para reproducir")] + blocks($steps)
      + [heading("Resultado esperado")] + blocks($expected)
      + [heading("Resultado obtenido")] + blocks($actual)
      + [heading("Evidencia")] + blocks($evidence))}
  }}' "${labels[@]}")"

if [ "$dry_run" = 1 ]; then
  printf '%s\n' "$payload"
  exit 0
fi

# --- Jira -----------------------------------------------------------------------------------------------------------
load_credentials

# Re-run safety: Jira text search (~) is tokenized and fuzzy, so filter for the exact «<ID>: » prefix
# (BUG-X-001 must not match BUG-X-0010). The search index is eventually consistent: jira_issue in the frontmatter is
# the first guard, this search the second. RS holds several products, so only a MyNet Bug this script could have
# written counts: issue type Bug and label qa-blackbox (in the JQL) and Product «MyNet» (checked on the result, like
# the rest): the same «<ID>: » in another product is never reused nor later moved to Done. The «mynet» label is not
# required: bugs mirrored before it existed lack it.
jql="project = ${PROJECT_KEY} AND summary ~ \"${id}\" AND issuetype = ${BUG_TYPE_ID} AND labels = \"qa-blackbox\" ORDER BY created ASC"
jira GET "/rest/api/3/search/jql?jql=$(jq -rn --arg q "$jql" '$q | @uri')&fields=summary,issuetype,labels,${PRODUCT_FIELD}&maxResults=100"
[ "$http_code" = 200 ] || die "la búsqueda en Jira falló (HTTP $http_code): $(jira_error)"
key="$(jq -r --arg p "${id}: " --arg t "$BUG_TYPE_ID" --arg pf "$PRODUCT_FIELD" --arg pv "$PRODUCT_VALUE" '
  [.issues[]? | select((.fields.summary // "") | startswith($p))
     | select(.fields.issuetype.id == $t)
     | select((.fields.labels // []) | index("qa-blackbox"))
     | select(.fields[$pf].value == $pv) | .key][0] // empty' "$tmp/resp")"

if [ -z "$key" ]; then
  # Priority is only sent when the RS Bug create screen has the field (Jira rejects a field that is not on it).
  jira GET "/rest/api/3/issue/createmeta/${PROJECT_KEY}/issuetypes/${BUG_TYPE_ID}?maxResults=200"
  [ "$http_code" = 200 ] || die "no se pudo leer createmeta de ${PROJECT_KEY}/Bug (HTTP $http_code): $(jira_error)"
  if ! jq -e '[.fields[]? | .fieldId] | index("priority")' "$tmp/resp" >/dev/null; then
    echo "qa-jira-bug: el tipo Bug de ${PROJECT_KEY} no tiene el campo Priority en su pantalla: se crea sin prioridad (severidad ${severity} en la descripción)." >&2
    payload="$(jq 'del(.fields.priority)' <<< "$payload")"
  fi
  printf '%s' "$payload" > "$tmp/payload.json"
  jira POST "/rest/api/3/issue" "$tmp/payload.json"
  [ "$http_code" = 201 ] || die "Jira rechazó el bug de ${id} (HTTP $http_code): $(jira_error)"
  key="$(jq -r '.key // empty' "$tmp/resp")"
  [ -n "$key" ] || die "Jira respondió 201 sin clave para ${id}"
fi
[[ "$key" =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || die "clave de Jira inesperada: «$key»"

# --- jira_issue en el frontmatter (replaces the line, or adds it before the closing ---) -------------------------
awk -v key="$key" '
  NR == 1 { eol = ($0 ~ /\r$/) ? "\r" : ""; infm = 1; print; next }
  infm && /^---\r?$/ { if (!done) print "jira_issue: \"" key "\"" eol; done = 1; infm = 0; print; next }
  infm && /^[ \t]*jira_issue[ \t]*:/ { if (!done) print "jira_issue: \"" key "\"" eol; done = 1; next }
  { print }
' "$defect_abs" > "$tmp/defect.md"
cat "$tmp/defect.md" > "$defect_abs"

printf '%s %s\n' "$key" "${base_url}/browse/${key}"
