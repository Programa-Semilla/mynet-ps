#!/usr/bin/env bash
# Crea en Jira (proyecto RS, programasemilla.atlassian.net) la estructura de entrega de un spec (convención de
# CLAUDE.md «Jira (proyecto RS)») y escribe las claves en sus archivos.
#
#   scripts/jira-plan.sh <directorio del spec> [--apply] [--dry-run]
#
# Lee <spec>/spec.md y <spec>/tasks.md (si ya existe):
#   Épica   = el spec (resumen «<NNN> <nombre de la funcionalidad>», NNN = prefijo numérico del directorio).
#   Historia = cada «### User Story N - Título (Priority: Pn)» de spec.md (título en español, lenguaje del cliente).
#   Subtarea = cada «## Phase N: …» de tasks.md. Una subtarea necesita una historia padre: la fase que lleva una
#              historia (en su encabezado «User Story N» / «[USN]», o cuyas tareas llevan todas el mismo [USN]) cuelga de
#              esa historia; las transversales (Phase 0, Setup, Foundational, Polish, cierre) y las que no se pueden
#              asignar cuelgan de una historia extra «Fundaciones y cierre» de la épica.
#   Nunca un ticket por tarea T### ni por chore.
# Idempotente: una incidencia ya conocida no se vuelve a crear. Se reconoce por la clave que ya está escrita en los
# archivos (`**Jira**: RS-n` bajo el encabezado de spec.md, `[RS-n]` al final del encabezado de cada historia y de cada
# fase, `**Fundaciones y cierre**: RS-n` en la sección «## Jira» de tasks.md) o, si falta, por las etiquetas `spec-<NNN>` y `mynet`
# más el resumen exacto (y el padre) en Jira. Re-ejecutarlo tras añadir una fase solo crea lo nuevo.
# Escritura de claves (solo con --apply): `**Jira**: RS-n` bajo `**Feature Branch**` en spec.md; ` [RS-n]` al final
# de cada encabezado de historia (spec.md) y de fase (tasks.md); y, si falta, una sección «## Jira» al final de tasks.md
# con los comandos de etapa para los agentes de fase. Sin tasks.md solo se crean la épica y las historias.
# --dry-run (el valor por defecto) lee Jira pero no escribe nada: imprime «SE CREARÍA …». Solo --apply escribe
# (si se dan ambos gana --dry-run). Salida: una línea «RS-n <tipo> <resumen>» por incidencia conocida o a crear.
# Mejor esfuerzo: credenciales ausentes o un fallo de Jira advierten por stderr y salen con 0 (nunca bloquean el flujo
# de spec-kit); un fallo al crear deja sin crear lo que cuelga de ello y se reintenta al re-ejecutar. Solo los
# argumentos inválidos (sin directorio, sin spec.md, opción desconocida) salen con 2.
# Credenciales: variables JIRA_BASE_URL, JIRA_EMAIL y JIRA_API_TOKEN, o el archivo ${JIRA_PLAN_ENV_FILE:-
# ${JIRA_SYNC_ENV_FILE:-~/.config/jira-programasemilla.env}} (modo 600, nunca en el repositorio). El token nunca se
# imprime ni va en la línea de comandos de curl.
#
# Lo que RS usa de verdad (leído de la API, solo lectura, 2026-11-13):
#   tipos: Epic 10006 (nivel 1), Story 10009 y Task 10008 (nivel 0), Subtask 10007 (nivel -1), Bug 10010.
#   padre: el campo estándar `parent` en los tres niveles (Story → Epic, Subtask → Story; Subtask lo exige).
#   Product (customfield_10044, opción «MyNet») está en todas las pantallas; Product Version (customfield_10045,
#   texto) es obligatorio solo en la épica («Sin versión definida», como las demás épicas).
#   RS no tiene el campo Priority en las pantallas de creación: P1/P2/P3 va en la descripción y en la etiqueta p1/p2/p3.
#   Etiquetas de cada incidencia: spec-<NNN>, <directorio del spec> y mynet (las de los tickets del spec 002).
set -uo pipefail

PROJECT_KEY="RS"
EPIC_TYPE_ID="10006"; STORY_TYPE_ID="10009"; SUBTASK_TYPE_ID="10007"
PRODUCT_FIELD="customfield_10044"; PRODUCT_VALUE="MyNet"
VERSION_FIELD="customfield_10045"; VERSION_VALUE="Sin versión definida"
FOUNDATION_TITLE="Fundaciones y cierre"
SEP=$'\x1f'   # separador de campos de las líneas leídas de los archivos (no es espacio: los campos vacíos se conservan)
ENV_FILE="${JIRA_PLAN_ENV_FILE:-${JIRA_SYNC_ENV_FILE:-${QA_JIRA_ENV_FILE:-$HOME/.config/jira-programasemilla.env}}}"

warn() { printf 'jira-plan: %s\n' "$*" >&2; }
usage() { sed -n '3,3p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { warn "$*"; exit 2; }

# --- Argumentos -------------------------------------------------------------------------------------------------
spec_dir=""; apply=0; dry_flag=0
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1; shift ;;
    --dry-run) dry_flag=1; shift ;;
    -h | --help) sed -n '/^set -uo/q;2,$p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) usage ;;
    *) [ -z "$spec_dir" ] || usage; spec_dir="$1"; shift ;;
  esac
done
[ -n "$spec_dir" ] || usage
[ -d "$spec_dir" ] || die "no existe el directorio $spec_dir"
spec_dir="$(cd "$spec_dir" && pwd)"
spec_file="$spec_dir/spec.md"; tasks_file="$spec_dir/tasks.md"
[ -f "$spec_file" ] || die "no existe $spec_file"
dry_run=1; { [ "$apply" = 1 ] && [ "$dry_flag" = 0 ]; } && dry_run=0
spec_slug="$(basename "$spec_dir")"
nnn="${spec_slug%%-*}"
[[ "$nnn" =~ ^[0-9]+$ ]] || die "el directorio del spec debe empezar por su número (NNN-nombre): $spec_slug"
command -v perl > /dev/null 2>&1 || { warn "falta perl: se omite"; exit 0; }

# --- Lectura de los archivos ------------------------------------------------------------------------------------
# Salida en líneas con campos separados por \x1f; los títulos ya vienen limpios (sin clave, prioridad ni emojis).
parse_spec() { # H nombre épica rama ; S n Pn título clave línea párrafo
  perl -CSDA -Mutf8 -e '
    my ($fence, $name, $epic, $branch, $collect, $ln) = (0, "", "", "", undef, 0);
    my @out;
    sub clean { my $t = shift; $t =~ s/\s*\[(RS-\d+)\]\s*$//; $t =~ s/[\p{So}\x{FE0F}\x{200D}]+//g; $t =~ s/\s+/ /g; $t =~ s/^\s+|\s+$//g; $t }
    while (<>) {
      $ln++; s/\r?\n$//;
      if (/^\s*```/) { $fence = !$fence; undef $collect; next }
      next if $fence;
      if (defined $collect) {
        if (/^#/) { undef $collect }
        elsif (/^\s*$/) { undef $collect if $collect->{text} ne ""; next }
        else { $collect->{text} .= ($collect->{text} eq "" ? "" : " ") . $_; next }
      }
      if ($name eq "" && /^# (.*)$/) { ($name = $1) =~ s/^Feature Specification:\s*//i; $name = clean($name); next }
      if (/^\*\*Jira\*\*:\s*\[?(RS-\d+)/) { $epic = $1; next }
      if ($branch eq "" && /^\*\*Feature Branch\*\*:\s*`?([^`\s]+)/) { $branch = $1; next }
      if (/^###\s+User Story\s+(\d+)\s*[-\x{2013}\x{2014}:]\s*(.*?)\s*$/) {
        my ($n, $raw) = ($1, $2); my $key = ""; $key = $1 if $raw =~ /\[(RS-\d+)\]\s*$/;
        my $prio = ""; $prio = $1 if $raw =~ /\(Priority:\s*(P\d)\)/i; $raw =~ s/\s*\(Priority:[^)]*\)//i;
        $collect = { n => $n, prio => uc $prio, title => clean($raw), key => $key, line => $ln, text => "" };
        push @out, $collect;
      }
    }
    my $s = "\x1f";
    print "H$s$name$s$epic$s$branch\n";
    for (@out) { my $t = substr($_->{text}, 0, 500); print join($s, "S", $_->{n}, $_->{prio}, $_->{title}, $_->{key}, $_->{line}, $t), "\n" }
  ' "$1"
}
parse_tasks() { # F clave de fundaciones ; P número título clave historia tareas línea c|e (c = transversal)
  perl -CSDA -Mutf8 -e '
    my ($fence, $cur, $ln, $found) = (0, undef, 0, "");
    my @phases;
    sub clean { my $t = shift; $t =~ s/\s*\[(RS-\d+)\]\s*$//; $t =~ s/^User Story\s+\d+\s*[-\x{2013}\x{2014}:]*\s*//i; $t =~ s/\s*\(P\d\).*$//; $t =~ s/[\p{So}\x{FE0F}\x{200D}]+//g; $t =~ s/\s+MVP\s*$//; $t =~ s/\s+/ /g; $t =~ s/^\s+|\s+$//g; $t }
    while (<>) {
      $ln++; s/\r?\n$//;
      if (/^\s*```/) { $fence = !$fence; next }
      next if $fence;
      if (/^\*\*Fundaciones y cierre\*\*:\s*\[?(RS-\d+)/) { $found = $1; next }
      if (/^##\s+Phase\s+(\d+)\s*[:.\x{2013}\x{2014}-]?\s*(.*?)\s*$/i) {
        my ($num, $raw) = ($1, $2);
        my $key = ""; $key = $1 if $raw =~ /\[(RS-\d+)\]\s*$/;
        my $us = ""; $us = $1 if $raw =~ /User Story\s+(\d+)/i || $raw =~ /\[US(\d+)\]/;
        my $cross = ($num == 0 || $raw =~ /\b(Setup|Foundational|Polish)\b|Preparaci|Cierre transversal/i) ? 1 : 0;
        $cur = { num => $num, title => clean($raw), key => $key, us => $us, cross => $cross, n => 0, line => $ln, set => {} };
        push @phases, $cur; next;
      }
      if (/^##\s/) { undef $cur; next }
      if ($cur && /^\s*-\s+\[[ xX]\]\s+T\d+/) { $cur->{n}++; $cur->{set}{$1} = 1 while /\[US(\d+)\]/g; }
    }
    my $s = "\x1f";
    print "F$s$found\n";
    for my $p (@phases) {
      my $us = $p->{us};
      if ($us eq "" && !$p->{cross}) { my @k = keys %{$p->{set}}; $us = $k[0] if @k == 1; }
      print join($s, "P", $p->{num}, $p->{title}, $p->{key}, $us, $p->{n}, $p->{line}, $p->{cross} ? "c" : "e"), "\n";
    }
  ' "$1"
}

header="$(parse_spec "$spec_file")"
IFS="$SEP" read -r _ feature_name epic_file_key branch_name <<< "$(grep -m1 '^H' <<< "$header")"
[ -n "$feature_name" ] || die "$spec_file no tiene encabezado de nivel 1 con el nombre de la funcionalidad"
epic_summary="${nnn} ${feature_name}"
branch_name="${branch_name:-$spec_slug}"

story_n=(); story_prio=(); story_title=(); story_key=(); story_line=(); story_text=()
while IFS="$SEP" read -r _ n prio title key line text; do
  story_n+=("$n"); story_prio+=("$prio"); story_title+=("$title"); story_key+=("$key"); story_line+=("$line"); story_text+=("$text")
done < <(grep '^S' <<< "$header")

has_tasks=0; found_key=""
phase_num=(); phase_title=(); phase_key=(); phase_us=(); phase_tasks=(); phase_line=()
if [ -f "$tasks_file" ]; then
  has_tasks=1
  tparse="$(parse_tasks "$tasks_file")"
  found_key="$(grep -m1 '^F' <<< "$tparse" | cut -d "$SEP" -f2)"
  while IFS="$SEP" read -r _ num title key us n line _; do
    phase_num+=("$num"); phase_title+=("$title"); phase_key+=("$key"); phase_us+=("$us"); phase_tasks+=("$n"); phase_line+=("$line")
  done < <(grep '^P' <<< "$tparse")
fi

story_index() { # <n de historia> → posición en story_n
  local i; for i in "${!story_n[@]}"; do [ "${story_n[$i]}" = "$1" ] && { echo "$i"; return 0; }; done; return 1
}
# Una fase que cita una historia inexistente pasa a transversal, avisando.
for i in "${!phase_num[@]}"; do
  if [ -n "${phase_us[$i]}" ] && ! story_index "${phase_us[$i]}" > /dev/null; then
    warn "la fase ${phase_num[$i]} cita la historia ${phase_us[$i]}, que no está en spec.md: va a «$FOUNDATION_TITLE»"
    phase_us[i]=""
  fi
done
need_foundation=0
for i in "${!phase_num[@]}"; do [ -z "${phase_us[$i]}" ] && need_foundation=1; done

# --- Credenciales y cliente -------------------------------------------------------------------------------------
if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
  # shellcheck disable=SC1090
  if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi
fi
if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
  warn "sin credenciales de Jira (JIRA_BASE_URL, JIRA_EMAIL, JIRA_API_TOKEN o $ENV_FILE): se omite"
  exit 0
fi
for tool in curl jq; do command -v "$tool" > /dev/null 2>&1 || { warn "falta $tool: se omite"; exit 0; }; done
base_url="${JIRA_BASE_URL%/}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
# Las credenciales van a curl en un archivo privado, nunca en su línea de comandos ni en ninguna salida.
printf 'header = "Authorization: Basic %s"\n' "$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')" > "$tmp/auth"
chmod 600 "$tmp/auth"
unset JIRA_API_TOKEN

http_code=""
jira() { # <método> <ruta> [<archivo json>]: cuerpo en $tmp/resp, estado en $http_code (000 si no hubo conexión)
  local args=(-sS -K "$tmp/auth" -o "$tmp/resp" -w '%{http_code}' -X "$1" -H 'Accept: application/json')
  if [ -n "${3:-}" ]; then args+=(-H 'Content-Type: application/json' --data-binary "@$3"); fi
  http_code="$(curl "${args[@]}" "${base_url}$2" 2> "$tmp/err")" || { http_code=000; : > "$tmp/resp"; }
}
jira_error() { jq -r '[(.errorMessages // [])[], ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' "$tmp/resp" 2> /dev/null || true; }

# --- Lo que ya existe en Jira (etiqueta spec-NNN Y mynet: los números de spec se repiten entre productos) --------
label="spec-${nnn}"
existing="$tmp/existing.tsv"; : > "$existing"   # clave<TAB>tipo<TAB>padre<TAB>resumen
token=""
while :; do
  jira GET "/rest/api/3/search/jql?jql=$(jq -rn --arg q "project = ${PROJECT_KEY} AND labels = \"${label}\" AND labels = \"mynet\" ORDER BY key ASC" '$q | @uri')&fields=summary,issuetype,parent&maxResults=100${token:+&nextPageToken=$token}"
  if [ "$http_code" != 200 ]; then warn "no se pudo consultar Jira (HTTP $http_code): $(jira_error); se omite"; exit 0; fi
  jq -r '.issues[]? | [.key, .fields.issuetype.name, (.fields.parent.key // ""), (.fields.summary | gsub("[\t\n]"; " "))] | @tsv' "$tmp/resp" >> "$existing"
  token="$(jq -r 'if .isLast == true then empty else (.nextPageToken // empty) end' "$tmp/resp")"
  [ -n "$token" ] || break
done

find_existing() { # <tipo> <padre|""> <resumen>: la clave de la incidencia con ese resumen exacto (y ese padre, si se da)
  F_TYPE="$1" F_PARENT="$2" F_SUM="$3" awk -F'\t' '$2 == ENVIRON["F_TYPE"] && $4 == ENVIRON["F_SUM"] && (ENVIRON["F_PARENT"] == "" || $3 == ENVIRON["F_PARENT"]) { print $1; exit }' "$existing"
}
find_epic() { # la épica de ese resumen, o la única con la etiqueta
  local by_sum; by_sum="$(find_existing Epic "" "$epic_summary")"
  if [ -n "$by_sum" ]; then echo "$by_sum"; return; fi
  awk -F'\t' '$2 == "Epic" { print $1; exit }' "$existing"
}

# --- Creación ---------------------------------------------------------------------------------------------------
created_epic=0; created_story=0; created_sub=0; known_epic=0; known_story=0; known_sub=0; failed=0
report="$tmp/report.txt"; : > "$report"
NEW_KEY=""
adf() { jq -nc '{type: "doc", version: 1, content: ($ARGS.positional | map({type: "paragraph", content: [{type: "text", text: .}]}))}' --args "$@"; }

create_issue() { # <idTipo> <nombreTipo> <resumen> <padre|""> <etiquetas extra csv> <párrafo>...: llena NEW_KEY ("" si no creó)
  local tid="$1" tname="$2" summary="$3" parent="$4" extra="$5"; shift 5
  local labels="${label},${spec_slug},mynet${extra:+,$extra}" body vv=""
  NEW_KEY=""
  summary="${summary:0:250}"
  if [ "$dry_run" = 1 ]; then
    echo "SE CREARÍA: $tname «$summary»${parent:+ bajo ${parent}}"
    return 0
  fi
  [ "$tname" = Epic ] && vv="$VERSION_VALUE"
  body="$(jq -nc --arg t "$tid" --arg s "$summary" --arg p "$parent" --arg l "$labels" --argjson d "$(adf "$@")" \
    --arg pf "$PRODUCT_FIELD" --arg pv "$PRODUCT_VALUE" --arg vf "$VERSION_FIELD" --arg vv "$vv" --arg pk "$PROJECT_KEY" \
    '{fields: ({project: {key: $pk}, issuetype: {id: $t}, summary: $s, labels: ($l | split(",")), description: $d, ($pf): {value: $pv}}
      + (if $p == "" then {} else {parent: {key: $p}} end) + (if $vv == "" then {} else {($vf): $vv} end))}')"
  printf '%s' "$body" > "$tmp/body.json"
  jira POST "/rest/api/3/issue" "$tmp/body.json"
  if [ "$http_code" != 201 ]; then
    warn "no se pudo crear $tname «$summary» (HTTP $http_code): $(jira_error)"; failed=$((failed + 1)); return 1
  fi
  NEW_KEY="$(jq -r '.key // empty' "$tmp/resp")"
  [ -n "$NEW_KEY" ] || { warn "Jira no devolvió la clave de $tname «$summary»"; failed=$((failed + 1)); return 1; }
}
note() { printf '%s\t%s\t%s\n' "${1:-RS-?}" "$2" "$3" >> "$report"; }

spec_rel="specs/${spec_slug}"
conv="Convención: el título de cada PR lleva las claves RS-n que entrega; las etapas se reflejan con scripts/jira-sync.sh (CLAUDE.md, «Jira (proyecto RS)»)."

# Épica
epic_key="$epic_file_key"
[ -n "$epic_key" ] || epic_key="$(find_epic)"
if [ -n "$epic_key" ]; then
  known_epic=1; note "$epic_key" Epic "$epic_summary"
elif create_issue "$EPIC_TYPE_ID" Epic "$epic_summary" "" "" \
  "Épica del spec ${spec_rel}/ (rama ${branch_name}): ${feature_name}." \
  "Agrupa las historias de usuario del spec y, por cada una, las fases de implementación de tasks.md. Detalle funcional en ${spec_rel}/spec.md; el plan por fases en ${spec_rel}/tasks.md." \
  "$conv"; then
  created_epic=1; epic_key="$NEW_KEY"; note "$epic_key" Epic "$epic_summary"
fi

# Historias del spec
declare -A story_final=()
for i in "${!story_n[@]}"; do
  n="${story_n[$i]}"; ssum="${story_title[$i]}"; k="${story_key[$i]}"
  [ -n "$k" ] || k="$(find_existing Story "$epic_key" "$ssum")"
  if [ -n "$k" ]; then known_story=$((known_story + 1)); story_final[$n]="$k"; note "$k" Story "$ssum"; continue; fi
  if [ "$dry_run" = 0 ] && [ -z "$epic_key" ]; then continue; fi
  prio="${story_prio[$i]}"
  if create_issue "$STORY_TYPE_ID" Story "$ssum" "$epic_key" "$(printf '%s' "$prio" | tr '[:upper:]' '[:lower:]')" \
    "Historia ${n} del spec ${spec_rel}/spec.md${prio:+ (prioridad ${prio})}." \
    "${story_text[$i]:-Ver el detalle en el spec.}" \
    "$conv"; then
    created_story=$((created_story + 1)); story_final[$n]="$NEW_KEY"; note "$NEW_KEY" Story "$ssum"
  fi
done

# Historia de fundaciones y cierre (solo si hay fases transversales)
foundation_key=""
if [ "$need_foundation" = 1 ]; then
  foundation_key="$found_key"
  [ -n "$foundation_key" ] || foundation_key="$(find_existing Story "$epic_key" "$FOUNDATION_TITLE")"
  if [ -n "$foundation_key" ]; then
    known_story=$((known_story + 1)); note "$foundation_key" Story "$FOUNDATION_TITLE"
  elif [ "$dry_run" = 1 ] || [ -n "$epic_key" ]; then
    if create_issue "$STORY_TYPE_ID" Story "$FOUNDATION_TITLE" "$epic_key" "" \
      "Historia de apoyo del spec ${spec_rel}/: agrupa las fases transversales de tasks.md (preparación, cimientos compartidos y cierre) que no pertenecen a una sola historia de usuario." \
      "$conv"; then
      created_story=$((created_story + 1)); foundation_key="$NEW_KEY"; note "$NEW_KEY" Story "$FOUNDATION_TITLE"
    fi
  fi
fi

# Subtareas: una por fase de tasks.md
declare -A phase_final=()
for i in "${!phase_num[@]}"; do
  num="${phase_num[$i]}"; us="${phase_us[$i]}"
  parent="$foundation_key"; pname="«$FOUNDATION_TITLE»"
  if [ -n "$us" ]; then parent="${story_final[$us]:-}"; pname="la historia $us"; fi
  ssum="Fase ${num}: ${phase_title[$i]}"
  k="${phase_key[$i]}"
  [ -n "$k" ] || k="$(find_existing Subtask "$parent" "$ssum")"
  if [ -n "$k" ]; then known_sub=$((known_sub + 1)); phase_final[$num]="$k"; note "$k" Subtask "$ssum"; continue; fi
  if [ "$dry_run" = 0 ] && [ -z "$parent" ]; then [ "$failed" = 0 ] && warn "fase ${num}: su historia aún no existe en Jira; se creará al re-ejecutar"; continue; fi
  prio_line=""
  if [ -n "$us" ] && idx="$(story_index "$us")" && [ -n "${story_prio[$idx]}" ]; then prio_line=" Prioridad de la historia: ${story_prio[$idx]}."; fi
  if create_issue "$SUBTASK_TYPE_ID" Subtask "$ssum" "$parent" "" \
    "Fase ${num} de ${spec_rel}/tasks.md (${phase_tasks[$i]} tareas), bajo ${pname}.${prio_line}" \
    "El detalle de las tareas T### vive en tasks.md, no aquí: el avance de la fase se refleja con scripts/jira-sync.sh y con comentarios de esta subtarea." \
    "$conv"; then
    created_sub=$((created_sub + 1)); phase_final[$num]="$NEW_KEY"; note "$NEW_KEY" Subtask "$ssum"
  fi
done

# --- Escritura de claves en los archivos --------------------------------------------------------------------------
append_heading_key() { # <archivo> <línea> <clave>: añade « [RS-n]» al final del encabezado si no lleva ya una clave
  perl -i -pe 'BEGIN { $n = shift; $k = shift } if ($. == $n && !/\[RS-\d+\]\s*$/) { s/\s+$//; $_ .= " [$k]\n" }' "$2" "$3" "$1"
}
write_epic_line() { # <clave> <archivo>: `**Jira**: RS-n` bajo `**Feature Branch**` (o bajo el encabezado) si falta
  perl -i -0777 -e '
    my $k = shift; my $t = <>;
    if ($t !~ /^\*\*Jira\*\*:/m) {
      $t =~ s/(^\*\*Feature Branch\*\*:[^\n]*\n)(\n?)/$1$2**Jira**: $k\n$2/m
        or $t =~ s/(^# [^\n]*\n)(\n?)/$1\n**Jira**: $k\n$2/m;
    }
    print $t;' "$1" "$2"
}
jira_section() { # <clave de la épica> <clave de fundaciones o vacío>
  cat <<EOF

## Jira

Reflejo de la entrega en Jira (proyecto RS). Épica: \`${1}\` (también bajo el encabezado de \`spec.md\`). Convención y comandos de mano: \`CLAUDE.md\` «Jira (proyecto RS)» y \`docs/runbooks/jira-delivery.md\`. Nunca se crea un ticket por tarea \`T###\`.
${2:+
**Fundaciones y cierre**: ${2}
}
Cada agente de fase usa las claves \`[RS-n]\` del encabezado de su fase y de su historia:

- Al empezar la fase: \`scripts/jira-sync.sh stage in-progress RS-n\`
- El título del PR lleva las claves RS-n de las fases e historias que entrega (el squash las propaga a \`develop\` y \`main\`; sin la clave no hay reflejo).
- Al abrir el PR hacia \`develop\`: \`scripts/jira-sync.sh stage in-review RS-n\` (también lo hace \`.github/workflows/jira-pr.yml\`).
- Al fusionarlo en \`develop\`: \`scripts/jira-sync.sh stage en-develop RS-n\` (idem).
- Cuando la fila de QA de la funcionalidad queda Done: \`scripts/jira-sync.sh stage qa-ok RS-n\` con las claves de sus fases e historias.
- \`en-main\` y \`produccion\` los marca el job \`jira\` de \`deploy.yml\`.
- Un solo \`push\` por fase: cada push reinicia y cancela la CI en curso; agrupe las correcciones antes de empujar.
EOF
}

if [ "$dry_run" = 1 ]; then
  echo "SE ESCRIBIRÍA: claves en spec.md y tasks.md (no se toca ningún archivo)"
elif [ -n "$epic_key" ]; then
  # Primero los encabezados (sus números de línea vienen de la lectura) y al final la línea de la épica, que desplaza las demás.
  for i in "${!story_n[@]}"; do
    k="${story_final[${story_n[$i]}]:-}"; [ -n "$k" ] && append_heading_key "$spec_file" "${story_line[$i]}" "$k"
  done
  write_epic_line "$epic_key" "$spec_file"
  if [ "$has_tasks" = 1 ]; then
    for i in "${!phase_num[@]}"; do
      k="${phase_final[${phase_num[$i]}]:-}"; [ -n "$k" ] && append_heading_key "$tasks_file" "${phase_line[$i]}" "$k"
    done
    if ! grep -q '^## Jira[[:space:]]*$' "$tasks_file"; then
      [ -n "$(tail -c1 "$tasks_file")" ] && echo >> "$tasks_file"
      jira_section "$epic_key" "$foundation_key" >> "$tasks_file"
    elif [ -n "$foundation_key" ] && ! grep -q '^\*\*Fundaciones y cierre\*\*:' "$tasks_file"; then
      perl -i -0777 -e 'my $k = shift; my $t = <>; $t =~ s/(^## Jira[ \t]*\n\n?)/$1**Fundaciones y cierre**: $k\n\n/m; print $t;' "$foundation_key" "$tasks_file"
    fi
  fi
fi

# --- Resumen ----------------------------------------------------------------------------------------------------
verbo="creadas"; [ "$dry_run" = 1 ] && verbo="a crear"
if [ -s "$report" ]; then   # en simulación solo lo que ya existe (lo demás ya salió como «SE CREARÍA»)
  rows="$(sort -t$'\t' -k2,2 -s "$report" | awk -F'\t' -v dry="$dry_run" 'dry == 0 || $1 != "RS-?" { printf "  %s  %s  %s\n", $1, $2, $3 }')"
  [ -z "$rows" ] || printf 'Estructura de %s:\n%s\n' "$spec_slug" "$rows"
fi
[ "$has_tasks" = 1 ] || echo "jira-plan: $spec_slug no tiene tasks.md todavía: solo épica e historias; vuelva a ejecutarlo tras /speckit-tasks"
printf 'jira-plan: %s: épica %d %s + %d existente; historias %d %s + %d existentes; subtareas %d %s + %d existentes%s\n' \
  "$spec_slug" "$created_epic" "$verbo" "$known_epic" "$created_story" "$verbo" "$known_story" "$created_sub" "$verbo" "$known_sub" \
  "$([ "$failed" -gt 0 ] && echo "; $failed con error (se reintentan al re-ejecutar)")"
[ "$dry_run" = 1 ] && echo "jira-plan: modo simulación (no se escribió nada); use --apply para crear y escribir las claves"
exit 0
